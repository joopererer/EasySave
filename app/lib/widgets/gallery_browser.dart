// Unified fullscreen browser component for both PreviewPage (remote mode)
// and HistoryPage / Recent list (local album mode).
// Adheres strictly to docs/design/ui-spec.md and docs/design/gallery-prototype/.

import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/widget_previews.dart';
import 'package:http/http.dart' as http;
import 'package:photo_manager/photo_manager.dart';
import 'package:share_plus/share_plus.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:video_player/video_player.dart';

import '../core/models.dart';
import '../core/dev_log.dart';
import 'cloud_video.dart';
import 'gallery_video_controls.dart';
import 'metered_preview.dart';
import '../core/media_request.dart';
import '../models/history_selection_model.dart';
import '../pages/login_page.dart';
import '../services/drive_upload_service.dart';
import '../services/drive_backup_state.dart';
import '../services/download_manager.dart';
import '../services/gallery_locator_service.dart';
import '../services/history_db.dart';
import '../services/host_bridge.dart';
import '../services/live_pairs.dart';
import '../services/media_delete_service.dart';
import '../services/preview_files.dart';
import '../services/preview_hd_cache.dart';
import '../services/preview_stream.dart';
import '../services/preview_video.dart';
import '../services/media_request_policy.dart' show MediaPolicyException;
import '../services/network_status.dart';
import '../services/local_thumbnail_tiers.dart';
import '../services/perf_trace.dart';
import '../theme/app_theme.dart';
import 'redownload_confirmation.dart';
import 'shared.dart';
import 'decoded_image_keeper.dart';
import 'staged_photo.dart';
import 'verified_asset_image.dart';
import 'viewer_gestures.dart';
import 'ai_label_badge.dart';
import 'drive_backup_badge.dart';
import 'cloud_thumbnail.dart';
import 'favorite_star.dart';
import 'tag_batch_sheet.dart';

/// How many live photos started their motion clip (v1.11 batch 3).
///
/// Test seam only: a widget test cannot create a real video player, and "长按
/// 播放" versus "长按选中" is exactly what has to be asserted. Production never
/// reads it.
@visibleForTesting
int liveMotionStartsForTesting = 0;

/// How long a live photo has to rest in view before its motion clip is
/// prepared (v1.11 build 57).
///
/// A remote clip is fetched in full before a player can start it, which took
/// long enough that a long press looked broken ("长按要等动态视频下载完才播放").
/// Half a second of dwell is long enough to mean "this is the photo the user is
/// looking at" and short enough to be ready before the press.
const Duration kLiveMotionPreloadDelay = Duration(milliseconds: 500);

/// The key of the small spinner shown in the LIVE badge while a pressed clip is
/// still being prepared.
const Key kLiveMotionLoadingKey = Key('viewer_live_motion_loading');

/// A live photo's motion clip, prepared for playback.
///
/// Production wraps a [VideoPlayerController] ([PlayerLiveMotion]); a widget
/// test substitutes its own implementation through
/// [liveMotionLoaderForTesting], because a real player needs the platform
/// plugin.
abstract class LiveMotion {
  /// Whether the clip can be shown right now.
  bool get ready;

  /// Frame aspect ratio, 1 when the player does not know it.
  double get aspectRatio;

  /// The picture to show in the viewer.
  Widget buildView();

  Future<void> play();

  Future<void> dispose();
}

/// The production [LiveMotion]: an initialized [VideoPlayerController].
class PlayerLiveMotion implements LiveMotion {
  PlayerLiveMotion(this._controller);

  final VideoPlayerController _controller;

  @override
  bool get ready => _controller.value.isInitialized;

  @override
  double get aspectRatio {
    final ratio = _controller.value.aspectRatio;
    return ratio == 0 ? 1 : ratio;
  }

  @override
  Widget buildView() => previewVideoView(_controller);

  @override
  Future<void> play() async {
    await _controller.setLooping(true);
    await _controller.setVolume(0);
    await _controller.play();
    final controller = _controller;
    if (controller is StreamPreviewController) {
      await controller.shown;
    } else {
      await _moving(controller);
    }
  }

  /// A local player says that it is ready, not that a picture is on screen: its
  /// texture stays empty until the clip moves.
  static Future<void> _moving(VideoPlayerController controller) async {
    final moved = Completer<void>();
    void check() {
      final value = controller.value;
      if (!moved.isCompleted && (value.position > Duration.zero || value.hasError)) {
        moved.complete();
      }
    }

    controller.addListener(check);
    check();
    await moved.future.timeout(const Duration(seconds: 1), onTimeout: () {});
    controller.removeListener(check);
  }

  @override
  Future<void> dispose() => _controller.dispose();
}

/// Prepares the motion clip of one live photo — the local album clip when the
/// still is local, the clip fetched through the request policy when it is not.
///
/// Test seam only (see [LiveMotion]).
@visibleForTesting
Future<LiveMotion> Function(GalleryBrowserItem item, String platform)?
liveMotionLoaderForTesting;

class GalleryBrowserItem {
  GalleryBrowserItem({
    required this.index,
    required this.type,
    required this.url,
    this.videoUrl,
    this.posterUrl,
    this.thumbnailUrl,
    this.fallbacks = const [],
    this.downloadOrder = const [],
    this.requestResources,
    this.isGif = false,
    this.asset,
    this.liveVideoAsset,
    this.fromSavedPost = false,
    this.status = FileStatus.found,
    this.missing = false,
    this.filename,
    this.cachePostId,
    this.cacheItemIndex,
    this.mediaId,
    this.undecodable = false,
    this.width,
    this.height,
    this.locateBy = 'none',
    this.typeSource = 'postItem',
    this.rowVer = 'unknown',
    this.isDeleted = false,
    this.canRecover = false,
    this.itemIndex = 0,
    this.isImage = true,
    this.cloudAssetId,
    this.cloudDriveFileId,
    this.cloudMotionAsset,
    this.cloudMotionFile,
    this.ambiguousMotion = false,
    this.sizeBytes,
    this.mimeType,
  });

  factory GalleryBrowserItem.fromMediaItem(
    MediaItem item, {
    required int index,
    int? itemIndex,
    String? cachePostId,
    AssetEntity? asset,
    AssetEntity? liveVideoAsset,
    bool fromSavedPost = false,
    FileStatus status = FileStatus.found,
    bool missing = false,
    String? filename,
  }) => GalleryBrowserItem(
    index: index,
    itemIndex: itemIndex ?? (index + 1),
    type: item.type,
    url: item.url,
    videoUrl: item.videoUrl,
    posterUrl: item.posterUrl,
    thumbnailUrl: item.thumbnailUrl,
    fallbacks: item.fallbacks,
    downloadOrder: item.downloadOrder,
    requestResources: item.requestResources,
    isGif: item.isGif ?? false,
    cachePostId: cachePostId ?? item.cachePostId,
    cacheItemIndex: item.cacheItemIndex ?? index,
    asset: asset,
    liveVideoAsset: liveVideoAsset,
    fromSavedPost: fromSavedPost,
    status: status,
    missing: missing,
    filename: filename ?? item.localFilename,
    width: item.width?.toDouble(),
    height: item.height?.toDouble(),
  );

  final int index;
  final String type; // 'image', 'video', 'live'
  final String url;
  final String? videoUrl;
  final String? posterUrl;
  final String? thumbnailUrl;

  /// Alternative image URLs (mirrors [MediaItem.fallbacks]); without these the
  /// fullscreen viewer and bottom strip fall back to a single URL and show a
  /// broken image whenever the primary CDN host drops the request.
  final List<String> fallbacks;
  final List<String> downloadOrder;
  final List<MediaRequestResource>? requestResources;
  final bool isGif;
  final AssetEntity? asset;
  final AssetEntity? liveVideoAsset;
  final bool fromSavedPost;

  bool get localPlaybackOnly =>
      fromSavedPost || status == FileStatus.cloudOnly ||
      cloudAssetId != null || cloudDriveFileId != null;

  bool get hasMotion => type == 'video' || type == 'live' || isGif;

  final FileStatus status;

  /// The album answered and this item is not on the device any more ("不在本机").
  ///
  /// A separate flag on purpose: the post may still carry a network URL for the
  /// item, and a missing file must show the placeholder instead of quietly
  /// falling back to the CDN (v1.11 batch 4).
  final bool missing;
  final String? filename;
  final String? cachePostId;
  final int? cacheItemIndex;
  final String? mediaId;
  final String locateBy;
  final String typeSource;
  final String rowVer;
  final bool isDeleted;
  final bool canRecover;
  final String? cloudAssetId;
  final String? cloudDriveFileId;
  final String? cloudMotionAsset;
  final String? cloudMotionFile;
  final bool ambiguousMotion;
  final int? sizeBytes;
  final String? mimeType;
  bool get hasPreview =>
      asset != null ||
      url.startsWith('http') ||
      thumbnailUrl?.isNotEmpty == true ||
      posterUrl?.isNotEmpty == true;
  final int itemIndex;
  final bool isImage;

  /// This device cannot decode the saved still (a HEIC with an alpha
  /// auxiliary image on Android 12). The page then offers a replacement
  /// instead of trying to draw a file the platform rejects.
  final bool undecodable;

  /// Declared size of the still in the post, when it is known. The viewer uses
  /// it to give the placeholder and the full-resolution image one display box
  /// (v1.11 batch 3).
  final double? width;
  final double? height;

  /// Build the [MediaItem] that drives [CoverImage] with the full URL set.
  MediaItem toMediaItem() =>
      MediaItem(
          type: type,
          url: url,
          videoUrl: videoUrl,
          posterUrl: posterUrl,
          thumbnailUrl: thumbnailUrl,
          isGif: isGif,
          fallbacks: fallbacks,
          downloadOrder: downloadOrder,
          requestResources: requestResources,
        )
        ..cachePostId = cachePostId
        ..cacheItemIndex = cacheItemIndex ?? index;
}

class MediaInfoData {
  const MediaInfoData({
    this.width,
    this.height,
    this.format,
    this.sizeBytes,
    this.isEstimatedSize = false,
    this.durationSeconds,
    this.isLive = false,
    this.isVideo = false,
    this.isCloudOnly = false,
    this.filename,
    this.path,
    this.url,
    this.title,
    this.author,
  });

  final int? width;
  final int? height;
  final String? format;
  final int? sizeBytes;
  final bool isEstimatedSize;
  final int? durationSeconds;
  final bool isLive;
  final bool isVideo;
  final bool isCloudOnly;
  final String? filename;
  final String? path;
  final String? url;
  final String? title;
  final String? author;

  MediaInfoData copyWith({
    int? width,
    int? height,
    String? format,
    int? sizeBytes,
    bool? isEstimatedSize,
    int? durationSeconds,
    bool? isLive,
    bool? isVideo,
    bool? isCloudOnly,
    String? filename,
    String? path,
    String? url,
    String? title,
    String? author,
  }) => MediaInfoData(
    width: width ?? this.width,
    height: height ?? this.height,
    format: format ?? this.format,
    sizeBytes: sizeBytes ?? this.sizeBytes,
    isEstimatedSize: isEstimatedSize ?? this.isEstimatedSize,
    durationSeconds: durationSeconds ?? this.durationSeconds,
    isLive: isLive ?? this.isLive,
    isVideo: isVideo ?? this.isVideo,
    isCloudOnly: isCloudOnly ?? this.isCloudOnly,
    filename: filename ?? this.filename,
    path: path ?? this.path,
    url: url ?? this.url,
    title: title ?? this.title,
    author: author ?? this.author,
  );

  String formatSize() {
    if (sizeBytes == null || sizeBytes! <= 0) return '';
    final mb = sizeBytes! / (1024 * 1024);
    final str = mb >= 100
        ? '${mb.toStringAsFixed(0)} MB'
        : (mb >= 1
              ? '${mb.toStringAsFixed(1)} MB'
              : '${(sizeBytes! / 1024).toStringAsFixed(0)} KB');
    return isEstimatedSize ? '预计 $str' : str;
  }

  String formatDuration() {
    if (durationSeconds == null || durationSeconds! <= 0) return '';
    final m = durationSeconds! ~/ 60;
    final s = durationSeconds! % 60;
    return '${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
  }

  String summaryText() {
    final parts = <String>[];
    if (isCloudOnly) {
      parts.add('云端');
    }
    if (width != null && height != null && width! > 0 && height! > 0) {
      parts.add('$width×$height');
    }
    if (format != null && format!.isNotEmpty) {
      parts.add(format!.toUpperCase());
    }
    final size = formatSize();
    if (size.isNotEmpty) {
      parts.add(size);
    }
    if (isVideo && durationSeconds != null && durationSeconds! > 0) {
      parts.add(formatDuration());
    }
    if (isLive) {
      parts.add('实况');
    }
    return parts.join(' · ');
  }
}

class _MediaDetailsSheet extends StatelessWidget {
  const _MediaDetailsSheet({required this.info});
  final MediaInfoData info;

  Widget _buildRow(BuildContext context, String label, String value) {
    if (value.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 80,
            child: Text(
              label,
              style: const TextStyle(color: Colors.white54, fontSize: 14),
            ),
          ),
          Expanded(
            child: SelectableText(
              value,
              style: const TextStyle(color: Colors.white, fontSize: 14),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final typeText = info.isLive ? '实况照片' : (info.isVideo ? '视频' : '图片');
    final resText =
        (info.width != null &&
            info.height != null &&
            info.width! > 0 &&
            info.height! > 0)
        ? '${info.width} × ${info.height}'
        : '';
    final sizeText = info.formatSize();
    final durText =
        (info.isVideo &&
            info.durationSeconds != null &&
            info.durationSeconds! > 0)
        ? info.formatDuration()
        : '';

    return SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 16, 20, 32),
        child: SingleChildScrollView(
          physics: const BouncingScrollPhysics(),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  const Text(
                    '媒体详情',
                    style: TextStyle(
                      color: Colors.white,
                      fontSize: 18,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                  IconButton(
                    icon: const Icon(Icons.close, color: Colors.white70),
                    onPressed: () => Navigator.of(context).pop(),
                  ),
                ],
              ),
              const Divider(color: Colors.white24, height: 16),
              if (info.title != null && info.title!.isNotEmpty)
                _buildRow(context, '标题', info.title!),
              if (info.author != null && info.author!.isNotEmpty)
                _buildRow(context, '作者', info.author!),
              _buildRow(context, '类型', typeText),
              if (resText.isNotEmpty) _buildRow(context, '分辨率', resText),
              if (info.format != null && info.format!.isNotEmpty)
                _buildRow(context, '格式', info.format!.toUpperCase()),
              if (sizeText.isNotEmpty) _buildRow(context, '大小', sizeText),
              if (durText.isNotEmpty) _buildRow(context, '时长', durText),
              if (info.filename != null && info.filename!.isNotEmpty)
                _buildRow(context, '文件名', info.filename!),
              if (info.path != null && info.path!.isNotEmpty)
                _buildRow(context, '存储路径', info.path!),
              if (info.url != null && info.url!.isNotEmpty)
                _buildRow(context, '来源链接', info.url!),
              const SizedBox(height: 12),
            ],
          ),
        ),
      ),
    );
  }
}

/// Initial selection of the browser. [selectedIndices] holds original post
/// item indices ([GalleryBrowserItem.index]); null means nothing is selected.
Set<int> initialGallerySelection(Set<int>? selectedIndices) =>
    Set<int>.from(selectedIndices ?? const <int>{});

/// Where the page in view sits: inside this browser, and inside the post.
///
/// The browser's own numbering counts what it shows — items on this device and
/// the "不在本机" placeholders — so a delete shrinks it at once. The post's
/// numbering never moves: it is where the item sits in the original post, which
/// is what makes `1 / 3  2 / 8` useful after the first picture was deleted.
/// Both are always shown, even when they agree: the post's place is what the
/// user came for, so hiding it would only make the two numbers appear and
/// disappear as pages change.
class BrowserPosition {
  const BrowserPosition({
    required this.position,
    required this.total,
    required this.postPosition,
    required this.postTotal,
  });

  /// 1-based place of the page in this browser.
  final int position;

  /// How many items this browser shows.
  final int total;

  /// 1-based place of the item in the post; null when the post no longer has
  /// that place (a re-parse came back with fewer items than the stored index).
  final int? postPosition;

  /// The post's item total as last parsed.
  final int postTotal;

  /// The post's numbering is always shown: the pill on the right of the
  /// counter reads `2 / 8`, or `— / 8` when the post no longer reaches the
  /// item's place.
  String get label => '$position / $total';

  String get originLabel => '${postPosition?.toString() ?? '—'} / $postTotal';

  /// Both numbers as one string (semantics only), e.g. `1 / 3  2 / 8`.
  String get fullLabel => '$label  $originLabel';
}

/// The two numbering systems of one viewer page (v1.11 batch 6).
///
/// [listIndex] and [listLength] are the page's place and the browser's item
/// count; [itemIndex] is the item's own 0-based index in the post and
/// [postTotal] the post's item total (a Live photo counts once). A stored index
/// the post no longer reaches keeps the place empty instead of guessing.
BrowserPosition browserPositionFor({
  required int listIndex,
  required int listLength,
  required int itemIndex,
  required int postTotal,
}) {
  final total = listLength < 1 ? 1 : listLength;
  var position = listIndex + 1;
  if (position < 1) position = 1;
  if (position > total) position = total;

  final origin = postTotal < 1 ? 1 : postTotal;
  final postPosition = itemIndex >= 0 && itemIndex < origin
      ? itemIndex + 1
      : null;
  return BrowserPosition(
    position: position,
    total: total,
    postPosition: postPosition,
    postTotal: origin,
  );
}

/// What a re-download changed: what the viewer shows now, and — when the post
/// was parsed again — its new total, so the counter's post numbering follows.
class GalleryBrowserRefresh {
  const GalleryBrowserRefresh({required this.items, this.postTotal});

  final List<GalleryBrowserItem> items;
  final int? postTotal;
}

/// What deleting one item of a post did, so the viewer can say it and offer the
/// undo that "仅删除记录" supports.
class GalleryBrowserItemDeletion {
  const GalleryBrowserItemDeletion({required this.ok, this.message, this.undo});

  /// The change was written (or the album deletion was confirmed).
  final bool ok;

  /// Short user-facing sentence (e.g. that the album file was kept).
  final String? message;

  /// Restores the records the deletion removed. Null when the deletion cannot
  /// be undone (an album file already went to the system trash).
  final Future<void> Function()? undo;
}

/// What deleting multiple items of a post did in a single batch.
class BatchGalleryBrowserItemDeletion {
  const BatchGalleryBrowserItemDeletion({
    required this.ok,
    this.cancelled = false,
    this.succeededIndices = const {},
    this.failedCount = 0,
    this.message,
    this.undo,
  });

  final bool ok;
  final bool cancelled;
  final Set<int> succeededIndices;
  final int failedCount;
  final String? message;
  final Future<void> Function()? undo;
}

/// Locates the album asset behind one stored history row.
typedef HistoryAssetLocator = Future<AssetEntity?> Function(HistoryFile file);

String _viewerUriScheme(String? rawUrl) {
  final u = rawUrl?.trim();
  if (u == null || u.isEmpty) return 'none';
  final scheme = Uri.tryParse(u)?.scheme.toLowerCase();
  if (scheme == 'content' || scheme == 'file') return scheme!;
  return 'none';
}

void _logViewerNotLocal({
  required String postId,
  required int index,
  required String reason,
  required String by,
  required bool hasMediaId,
  required String uriScheme,
  required String type,
  required String typeSource,
  required String rowVer,
  String? rowMediaId,
}) {
  unawaited(
    DevLog.write(
      'HIST',
      'viewer_not_local post=${DevLog.shortHash(postId)} index=$index reason=$reason '
          'by=$by has_media_id=${hasMediaId ? 'y' : 'n'} '
          'uri_scheme=$uriScheme type=$type type_source=$typeSource '
          'row_ver=$rowVer',
    ),
  );
  if (postId.isNotEmpty && postId != '-') {
    unawaited(
      GalleryLocatorService.instance.diagnoseMediaDupOnce(
        postId,
        rowMediaId: rowMediaId,
      ),
    );
  }
}

/// Logs diagnostic lines when opening a record finds no viewable items, and
/// triggers a one-shot read-only MediaStore duplicate check.
void logOpenNoViewable(HistoryRecord record) {
  final locator = GalleryLocatorService.instance;
  unawaited(
    DevLog.write(
      'HIST',
      'open_no_viewable post=${DevLog.shortHash(record.postId)} files=${record.files.length}',
    ),
  );
  for (var i = 0; i < record.files.length; i++) {
    final f = record.files[i];
    final hasMediaId = f.mediaId?.isNotEmpty == true;
    final relDir = GalleryLocatorService.diagnosticDirectory(f.relativePath);
    final isHidden = GalleryLocatorService.isHiddenPath(f.relativePath);
    final presentReason = locator.lastIsPresentFalseReason(f.mediaId);
    final String reason;
    if (f.status == FileStatus.deleted) {
      reason = 'status_deleted';
    } else if (f.status == FileStatus.notFound) {
      reason = 'status_not_found';
    } else if (isHidden ||
        (f.relativePath != null &&
            f.relativePath!.isNotEmpty &&
            !GalleryLocatorService.isAllowedPublishPath(f.relativePath, const [
              'EasySave',
            ]))) {
      reason = 'not_allowed_path';
    } else if (presentReason != null) {
      reason = 'is_present_false:$presentReason';
    } else if (!isShowableHistoryFile(f)) {
      reason = 'candidate_unusable';
    } else {
      reason = 'resolver_null';
    }
    unawaited(
      DevLog.write(
        'HIST',
        'open_file_filtered post=${DevLog.shortHash(record.postId)} index=$i reason=$reason '
            'has_media_id=${hasMediaId ? 'y' : 'n'} rel_dir=$relDir '
            'is_hidden=${isHidden ? 'y' : 'n'}',
      ),
    );
  }
  if (record.postId.isNotEmpty) {
    unawaited(locator.diagnoseMediaDupOnce(record.postId));
  }
}

/// Fullscreen browser items for one saved post, plus the page to open.
///
/// The history page and the "最近保存" list both build from here: a Live
/// photo's still and motion clip are one entry ([pairSavedMedia]), shown as one
/// page with the LIVE badge and long-press playback, never as two duplicates.
Future<({List<GalleryBrowserItem> items, int initial})> savedBrowserItems({
  required HistoryRecord record,
  required List<HistoryFile> files,
  required ParsedPost post,
  int? highlightItemIndex,
  HistoryAssetLocator? locate,
  bool? albumScanned,
  bool allowRemoteFallback = false,
}) async {
  final entries = pairSavedMedia(files);
  if (entries.isEmpty) {
    if (allowRemoteFallback && post.items.isNotEmpty) {
      final items = <GalleryBrowserItem>[
        for (var i = 0; i < post.items.length; i++)
          GalleryBrowserItem.fromMediaItem(
            post.items[i],
            index: i,
            cachePostId: record.postId,
            fromSavedPost: true,
          ),
      ];
      return (items: items, initial: 0);
    }
    return (items: <GalleryBrowserItem>[], initial: 0);
  }

  final locator = GalleryLocatorService.instance;
  var lastLocateBy = 'none';
  final resolver =
      locate ??
      (HistoryFile file) async {
        lastLocateBy = 'none';
        var asset =
            locator.getAssetById(file.mediaId) ??
            locator.locateAsset(file, record.postId);
        if (asset != null) {
          lastLocateBy = 'cache';
          unawaited(
            DevLog.write(
              'HIST',
              'viewer_locate post=${DevLog.shortHash(record.postId)} by=cache result=ok',
            ),
          );
          return asset;
        }
        if (file.mediaId != null && file.mediaId!.isNotEmpty) {
          asset = await locator.getAssetByIdAsync(file.mediaId);
          if (asset != null) {
            lastLocateBy = 'mediaId';
            unawaited(
              DevLog.write(
                'HIST',
                'viewer_locate post=${DevLog.shortHash(record.postId)} by=mediaId result=ok',
              ),
            );
            return asset;
          }
        }
        if (locator.hasAccess) {
          asset = await locator.locateAssetAsync(
            file,
            record.postId,
            platform: record.platform,
          );
          if (asset != null) {
            lastLocateBy = 'path';
          }
        }
        unawaited(
          DevLog.write(
            'HIST',
            'viewer_locate post=${DevLog.shortHash(record.postId)} by=scan result=${asset != null ? 'ok' : 'fail'}',
          ),
        );
        return asset;
      };
  final scanned = albumScanned ?? (locate == null && locator.scanned);
  final is1Based = files.every((f) => f.itemIndex > 0);

  final items = <GalleryBrowserItem>[];
  var initial = 0;
  for (final entry in entries) {
    final rawIndex = entry.itemIndex;
    final zeroBased = is1Based ? rawIndex - 1 : rawIndex;
    MediaItem? postItem;
    if (zeroBased >= 0 && zeroBased < post.items.length) {
      postItem = post.items[zeroBased];
    } else if (rawIndex >= 0 && rawIndex < post.items.length) {
      postItem = post.items[rawIndex];
    }

    final imageAsset = entry.image == null
        ? null
        : await resolver(entry.image!);
    final imageBy = entry.image == null ? 'none' : lastLocateBy;
    final videoAsset = entry.video == null
        ? null
        : await resolver(entry.video!);
    final videoBy = entry.video == null ? 'none' : lastLocateBy;

    // "不在本机" is only ever read from a row the album already confirmed as
    // gone. A row whose lookup merely failed (no permission, no scan) keeps its
    // status, so an unanswered album never turns an item into a missing one.
    // A Live photo counts as missing when **either** half is: the pair cannot
    // be viewed or re-downloaded by halves.
    final imageMissing =
        entry.image != null &&
        imageAsset == null &&
        (isMissingHistoryFile(entry.image!) || (scanned && locator.hasAccess));
    final videoMissing =
        entry.video != null &&
        videoAsset == null &&
        (isMissingHistoryFile(entry.video!) || (scanned && locator.hasAccess));
    final missing = imageMissing || videoMissing;

    if (rawIndex == highlightItemIndex) {
      initial = items.length;
    }

    final coverAsset = entry.isLive
        ? imageAsset
        : (entry.image == null ? videoAsset : imageAsset);
    final coverFile = entry.cover;
    final coverBy = entry.isLive
        ? imageBy
        : (entry.image == null ? videoBy : imageBy);
    final fallbackType = coverFile.isImage
        ? 'image'
        : (postItem?.isGif == true ? 'gif' : 'video');
    // A video row (!coverFile.isImage) must never be misclassified as 'image'
    // by postItem.type unless it is a Live photo pair.
    final usePostItemType =
        !entry.isLive &&
        coverFile.isImage &&
        postItem != null &&
        postItem.type != 'live';
    final typeSource = usePostItemType ? 'postItem' : 'isImage';
    final itemType = entry.isLive
        ? 'live'
        : (usePostItemType ? postItem.type : fallbackType);
    final rowVer = coverFile.rowVer ?? 'unknown';
    final uriScheme = _viewerUriScheme(postItem?.videoUrl ?? postItem?.url);
    if (missing) {
      final reason = entry.isLive
          ? (imageMissing && videoMissing
                ? 'live_both_missing'
                : (imageMissing ? 'live_image_missing' : 'live_video_missing'))
          : 'db_not_found_and_locate_failed';
      _logViewerNotLocal(
        postId: record.postId,
        index: zeroBased,
        reason: reason,
        by: coverBy,
        hasMediaId: coverFile.mediaId?.isNotEmpty == true,
        uriScheme: uriScheme,
        type: itemType,
        typeSource: typeSource,
        rowVer: rowVer,
      );
    }

    final deleted = isDeletedHistoryFile(coverFile);
    final cloudMotion = entry.isLive && videoAsset == null && entry.video != null &&
        !deleted && !isDeletedHistoryFile(entry.video!) &&
        (isCloudOnlyHistoryFile(entry.video!) || isCloudOnlyHistoryFile(coverFile) ||
            DriveBackupCoordinator.instance.cloudFileId(record, entry.video!) != null);
    final motionAsset = cloudMotion
        ? DriveBackupCoordinator.badgeKey(record.platform, record.postId, rawIndex, 'live_video')
        : null;
    final motionFile = cloudMotion
        ? DriveBackupCoordinator.instance.cloudFileId(record, entry.video!)
        : null;
    final cloudId =
        coverAsset == null &&
            (deleted || missing || isCloudOnlyHistoryFile(coverFile))
        ? DriveBackupCoordinator.instance.cloudFileId(record, coverFile)
        : null;
    items.add(
      GalleryBrowserItem(
        index: zeroBased,
        fromSavedPost: true,
        cachePostId: record.postId,
        mediaId: coverFile.mediaId,
        type: itemType,
        url: postItem?.url ?? '',
        videoUrl: postItem?.videoUrl,
        posterUrl: postItem?.posterUrl,
        thumbnailUrl: postItem?.thumbnailUrl,
        fallbacks: postItem?.fallbacks ?? const [],
        requestResources: postItem?.requestResources,
        isGif: postItem?.isGif ?? false,
        asset: coverAsset,
        liveVideoAsset: entry.isLive ? videoAsset : null,
        status: deleted
            ? FileStatus.deleted
            : (cloudId != null || isCloudOnlyHistoryFile(coverFile)
                  ? FileStatus.cloudOnly
                  : missing
                  ? FileStatus.notFound
                  : (coverAsset != null
                        ? FileStatus.found
                        : (scanned ? coverFile.status : FileStatus.unknown))),
        missing:
            !deleted &&
            cloudId == null &&
            !isCloudOnlyHistoryFile(coverFile) &&
            missing,
        filename: coverFile.filename,
        undecodable: coverFile.undecodable == true,
        locateBy: coverBy,
        typeSource: typeSource,
        rowVer: rowVer,
        isDeleted: deleted,
        canRecover: HistoryDb.canRecoverFile(
          record,
          coverFile,
          localPresent: coverAsset != null,
        ),
        itemIndex: rawIndex,
        isImage: coverFile.isImage,
        cloudAssetId: cloudId == null && !isCloudOnlyHistoryFile(coverFile)
            ? null
            : DriveBackupCoordinator.assetIdForFile(record, coverFile),
        cloudDriveFileId: cloudId,
        cloudMotionAsset: motionAsset,
        cloudMotionFile: motionFile,
        ambiguousMotion: cloudMotion &&
            (DriveBackupCoordinator.restoreKind(record, rawIndex) != RestoreKind.live ||
                (motionFile != null && motionFile == cloudId)),
        sizeBytes:
            coverFile.size ??
            DriveBackupCoordinator.instance
                .jobForFile(record, coverFile)
                ?.expectedSize,
        mimeType:
            coverFile.mimeType ??
            DriveBackupCoordinator.instance
                .jobForFile(record, coverFile)
                ?.mimeType,
      ),
    );
  }
  final cardLive = isSavedMediaCoverLive(record.savedFiles);
  final viewerLive = items.any((it) => it.type == 'live');
  DevLog.write(
    'LiveBadge',
    'post=${DevLog.shortHash(record.postId)} card=${cardLive ? "yes" : "no"} viewer=${viewerLive ? "yes" : "no"}',
  );
  return (items: items, initial: initial);
}

/// Placeholder for a saved still this device cannot decode.
///
/// The file stays in the album until the user agrees to replace it: the dialog
/// names the file and the reason, and only then is the album deletion asked
/// for. Declining leaves everything untouched.
class _UndecodableView extends StatelessWidget {
  const _UndecodableView({
    required this.item,
    required this.redownloading,
    required this.onRedownload,
  });

  final GalleryBrowserItem item;
  final bool redownloading;
  final Future<void> Function()? onRedownload;

  Future<void> _confirmAndReplace(BuildContext context) async {
    final name = item.filename ?? '该文件';
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('本机无法显示此格式'),
        content: Text(
          '相册中的 $name 是这台手机无法解码的图片格式。\n'
          '重新下载会按新规则保存为 JPG 原图，并删除相册里的旧文件。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('删除并重新下载'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    final asset = item.asset;
    if (asset != null) {
      final outcome = await MediaDeleteService.instance.deleteMedia([
        MediaRef(mediaId: asset.id, isImage: true),
      ]);
      if (!outcome.deletedAll && context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('${outcome.problem ?? '未删除相册中的旧文件'}，仍会下载新文件')),
        );
      }
    }
    await onRedownload?.call();
  }

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            padding: const EdgeInsets.all(20),
            decoration: BoxDecoration(
              color: Colors.white10,
              borderRadius: BorderRadius.circular(20),
            ),
            child: const Icon(
              Icons.image_not_supported_outlined,
              color: Colors.white60,
              size: 64,
            ),
          ),
          const SizedBox(height: 16),
          const Text(
            '本机无法显示此格式',
            style: TextStyle(
              color: Colors.white,
              fontSize: 16,
              fontWeight: FontWeight.bold,
            ),
          ),
          const SizedBox(height: 8),
          const Text(
            '文件已保存在相册，但这台手机的相册无法预览它',
            textAlign: TextAlign.center,
            style: TextStyle(color: Colors.white54, fontSize: 13),
          ),
          if (onRedownload != null) ...[
            const SizedBox(height: 20),
            ElevatedButton.icon(
              style: ElevatedButton.styleFrom(
                backgroundColor: const Color(0xFFFF2442),
                foregroundColor: Colors.white,
                shape: const StadiumBorder(),
                padding: const EdgeInsets.symmetric(
                  horizontal: 20,
                  vertical: 10,
                ),
              ),
              onPressed: redownloading
                  ? null
                  : () => _confirmAndReplace(context),
              icon: redownloading
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: Colors.white,
                      ),
                    )
                  : const Icon(Icons.download, size: 18),
              label: Text(redownloading ? '下载中...' : '重新下载'),
            ),
          ],
        ],
      ),
    );
  }
}

class GalleryBrowserPage extends StatefulWidget {
  const GalleryBrowserPage({
    super.key,
    required this.items,
    this.initialIndex = 0,
    this.playInitialVideo = false,
    required this.authorName,
    required this.title,
    required this.platform,
    required this.postUrl,
    this.originalTotal,
    this.deletedIndices = const <int>{},
    this.selectedIndices,
    this.onSelectionChanged,
    this.onRedownload,
    this.onRedownloadItems,
    this.onDeleteItem,
    this.onDeleteItems,
    this.onDeletePost,
    this.onReparse,
    this.showSave = false,
    this.aiLabel,
    this.aiLabelSource,
    this.driveBackupState,
    this.onBackupPost,
    this.onRebackupMissing,
    this.canFreeItem,
    this.onFreeItem,
    this.loadDriveOriginalOverride,
    this.cancelDriveOriginalOverride,
    this.hasDriveBackup = false,
    this.onDeleteDriveItems,
    this.onDeleteDrivePost,
    this.onRecoverItem,
    this.onRestoreRefresh,
    this.onCheckDeletedSource,
    this.onRedownloadDeletedItem,
    this.tagPost,
  });

  final List<GalleryBrowserItem> items;
  final int initialIndex;
  final bool playInitialVideo;
  final String authorName;
  final String title;
  final String platform;
  final String postUrl;
  final HistoryRecord? tagPost;
  final String? aiLabel;
  final String? aiLabelSource;
  final DriveBackupState? driveBackupState;
  final Future<void> Function()? onBackupPost;
  final Future<void> Function()? onRebackupMissing;
  final bool Function(GalleryBrowserItem item)? canFreeItem;
  final Future<void> Function(GalleryBrowserItem item)? onFreeItem;
  final Future<DriveOriginalResult> Function({
    required String assetId,
    required String driveFileId,
    bool allowMobile,
  })?
  loadDriveOriginalOverride;
  final Future<void> Function(String driveFileId)? cancelDriveOriginalOverride;
  final bool hasDriveBackup;

  /// build 111 fix 4: called after a single-item delete when the post has a
  /// Drive backup. [deleteDriveBackup] reflects the user's checkbox — checked
  /// removes the Drive copies, unchecked keeps them but asks the host to mark
  /// them `localDeleted` in the rebuilt post JSON.
  final Future<void> Function(
    List<GalleryBrowserItem> items, {
    required bool deleteDriveBackup,
  })?
  onDeleteDriveItems;
  final Future<void> Function()? onDeleteDrivePost;
  final Future<FileStatus?> Function(GalleryBrowserItem item)? onRecoverItem;
  final Future<GalleryBrowserRefresh?> Function()? onRestoreRefresh;

  /// How many media items the post had when it was parsed. The counter reads
  /// "position / total" — the item's own place in the post, not its place in
  /// this list — minus the items the user deleted ([deletedIndices]).
  /// Null keeps the number of [items] (a remote preview shows them all).
  final int? originalTotal;

  /// Original post item indices the user already deleted in the app, so the
  /// counter opens with the shrunk total instead of the post's old one.
  final Set<int> deletedIndices;
  final Set<int>? selectedIndices;
  final ValueChanged<Set<int>>? onSelectionChanged;

  /// Legacy single-item re-download, addressed by the item's original index.
  final Future<void> Function(int index)? onRedownload;

  /// Preferred re-download entry: asks the caller to re-parse the post and open
  /// the selection panel with exactly these items preselected. Returning a new
  /// item list replaces what the viewer shows, so the state updates in place.
  final Future<GalleryBrowserRefresh?> Function(Set<int> indices)?
  onRedownloadItems;
  final Future<String?> Function(GalleryBrowserItem)? onCheckDeletedSource;
  final Future<GalleryBrowserRefresh?> Function(int)? onRedownloadDeletedItem;

  /// Deletes one item of the post (v1.11 batch 4). Null hides the action.
  final Future<GalleryBrowserItemDeletion?> Function(
    GalleryBrowserItem item, {
    required bool deleteAlbumFiles,
  })?
  onDeleteItem;

  /// Deletes multiple items of the post in a single batch.
  final Future<BatchGalleryBrowserItemDeletion> Function(
    List<GalleryBrowserItem> items, {
    required bool deleteAlbumFiles,
  })?
  onDeleteItems;

  /// Called when every remaining item of the post has been deleted and the user
  /// agrees to drop the post record as well.
  final Future<void> Function()? onDeletePost;
  final VoidCallback? onReparse;

  /// When opened from the parse-preview flow, shows a 保存 button that closes
  /// the viewer with `true` so the caller can start the save.
  final bool showSave;

  /// Test seam for remote size fetcher (v1.12 build 75).
  @visibleForTesting
  static Future<int?> Function(String url)? remoteSizeFetcherForTesting;

  @override
  State<GalleryBrowserPage> createState() => _GalleryBrowserPageState();
}

class _GalleryBrowserPageState extends State<GalleryBrowserPage> {
  Timer? _collapseTimer;
  bool _infoCollapsed = false;
  Timer? _cloudPillTimer;
  bool _cloudPillCollapsed = false;
  final Map<String, int> _waitingWifiBytesByDriveId = {};
  final Map<String, VoidCallback> _manualLoadOriginalByDriveId = {};
  final Set<int> _pendingRecoverItems = {};
  final Set<int> _sawQueueActiveItems = {};
  final Map<String, MediaInfoData> _mediaInfoCache = {};
  final Set<int> _remoteSizeRequested = {};

  void _resetCollapseTimer() {
    _collapseTimer?.cancel();
    _collapseTimer = Timer(const Duration(seconds: 4), () {
      if (mounted && !_infoCollapsed) {
        setState(() => _infoCollapsed = true);
      }
    });
  }

  void _resetCloudPillTimer({Duration duration = const Duration(seconds: 2)}) {
    _cloudPillTimer?.cancel();
    _cloudPillTimer = Timer(duration, () {
      if (mounted && !_cloudPillCollapsed) {
        setState(() => _cloudPillCollapsed = true);
      }
    });
  }

  void _collapseCloudPillNow() {
    _cloudPillTimer?.cancel();
    if (!_cloudPillCollapsed && mounted) {
      setState(() => _cloudPillCollapsed = true);
    }
  }

  Future<void> _triggerRecover(int idx, GalleryBrowserItem item) async {
    if (item.type == 'video' && item.status == FileStatus.cloudOnly) {
      await CloudVideo.stop();
      if (!mounted) return;
    }
    final onRecover = widget.onRecoverItem;
    if (onRecover == null) return;
    if (_pendingRecoverItems.contains(item.itemIndex)) return;
    setState(() {
      _pendingRecoverItems.add(item.itemIndex);
      _sawQueueActiveItems.remove(item.itemIndex);
    });
    FileStatus? nextStatus;
    try {
      nextStatus = await onRecover(item);
    } catch (_) {
      if (mounted) {
        setState(() {
          _pendingRecoverItems.remove(item.itemIndex);
          _sawQueueActiveItems.remove(item.itemIndex);
        });
      }
      return;
    }
    if (!mounted) return;
    if (nextStatus == null &&
        !DriveBackupCoordinator.instance.isRestoringAsset(item.cloudAssetId)) {
      setState(() {
        _pendingRecoverItems.remove(item.itemIndex);
        _sawQueueActiveItems.remove(item.itemIndex);
      });
    }
    if (nextStatus != null) {
      setState(() {
        if (nextStatus == FileStatus.found) {
          _pendingRecoverItems.remove(item.itemIndex);
          _sawQueueActiveItems.remove(item.itemIndex);
        }
        if (idx >= 0 && idx < _items.length) {
          _items[idx] = GalleryBrowserItem(
            index: item.index,
            type: item.type,
            url: item.url,
            videoUrl: item.videoUrl,
            posterUrl: item.posterUrl,
            thumbnailUrl: item.thumbnailUrl,
            fallbacks: item.fallbacks,
            requestResources: item.requestResources,
            isGif: item.isGif,
            asset: item.asset,
            liveVideoAsset: item.liveVideoAsset,
            fromSavedPost: item.fromSavedPost,
            status: nextStatus!,
            missing: false,
            filename: item.filename,
            cachePostId: item.cachePostId,
            cacheItemIndex: item.cacheItemIndex,
            mediaId: item.mediaId,
            undecodable: item.undecodable,
            width: item.width,
            height: item.height,
            locateBy: item.locateBy,
            typeSource: item.typeSource,
            rowVer: item.rowVer,
            isDeleted: false,
            canRecover: item.canRecover,
            itemIndex: item.itemIndex,
            isImage: item.isImage,
            cloudAssetId: item.cloudAssetId,
            cloudDriveFileId: item.cloudDriveFileId,
            cloudMotionAsset: item.cloudMotionAsset,
            cloudMotionFile: item.cloudMotionFile,
            ambiguousMotion: item.ambiguousMotion,
            sizeBytes: item.sizeBytes,
            mimeType: item.mimeType,
          );
        }
      });
    }
  }

  bool _isRecoverInProgress(
    GalleryBrowserItem it,
    DriveBackupCoordinator drive, {
    required bool downloading,
  }) {
    final assetId = it.cloudAssetId;
    final missing = drive.isCloudMissingForAsset(assetId);
    final waitingWifi = drive.isRestoreWaitingWifi(assetId);
    final waitingNetwork = drive.isRestoreWaitingNetwork(assetId);
    final queueRestoring = drive.isRestoringAsset(assetId) || downloading;
    final pending = _pendingRecoverItems.contains(it.itemIndex);
    if (pending) {
      if (queueRestoring) {
        _sawQueueActiveItems.add(it.itemIndex);
      }
      if (missing ||
          waitingWifi ||
          waitingNetwork ||
          it.asset != null ||
          it.status == FileStatus.found ||
          (_sawQueueActiveItems.contains(it.itemIndex) && !queueRestoring)) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) {
            setState(() {
              _pendingRecoverItems.remove(it.itemIndex);
              _sawQueueActiveItems.remove(it.itemIndex);
            });
          }
        });
        return queueRestoring;
      }
      return true;
    }
    return queueRestoring;
  }

  Widget _buildExpandedCloudPill(int idx, GalleryBrowserItem it) {
    return ListenableBuilder(
      listenable: Listenable.merge([
        DriveBackupCoordinator.instance,
        DownloadManager.instance,
      ]),
      builder: (context, _) {
        final drive = DriveBackupCoordinator.instance;
        final missing = drive.isCloudMissingForAsset(it.cloudAssetId);
        final waitingWifi = drive.isRestoreWaitingWifi(it.cloudAssetId);
        final waitingNetwork = drive.isRestoreWaitingNetwork(it.cloudAssetId);
        final restoring = _isRecoverInProgress(it, drive, downloading: false);
        final disabled = restoring;
        final pillLabel = missing
            ? '☁ 暂时无法访问 · 重试'
            : waitingWifi
            ? '☁ 等待 Wi-Fi'
            : waitingNetwork
            ? '☁ 等待网络'
            : restoring
            ? '☁ 下载中…'
            : '☁ 仅在云端 · 下载到本机';
        final driveId = it.cloudDriveFileId ?? '';
        final waitingWifiOriginalBytes = driveId.isNotEmpty
            ? _waitingWifiBytesByDriveId[driveId]
            : null;
        final viewOriginalLabel = (waitingWifiOriginalBytes ?? 0) > 0
            ? '查看原图（${(waitingWifiOriginalBytes! / (1024 * 1024)).toStringAsFixed(2)} MB）'
            : '查看原图';
        return Wrap(
          alignment: WrapAlignment.end,
          runAlignment: WrapAlignment.end,
          spacing: 8,
          runSpacing: 8,
          children: [
            if (waitingWifiOriginalBytes != null && it.type != 'video')
              _CloudPillButton(
                key: const Key('cloud_only_view_original_pill'),
                label: viewOriginalLabel,
                onTap: () => _manualLoadOriginalByDriveId[driveId]?.call(),
              ),
            _CloudPillButton(
              key: const Key('cloud_only_download_pill'),
              label: pillLabel,
              onTap: disabled ? null : () => _triggerRecover(idx, it),
            ),
          ],
        );
      },
    );
  }

  Widget _buildCollapsedCloudIcon(GalleryBrowserItem it) {
    return ListenableBuilder(
      listenable: Listenable.merge([
        DriveBackupCoordinator.instance,
        DownloadManager.instance,
      ]),
      builder: (context, _) {
        final drive = DriveBackupCoordinator.instance;
        final restoring = _isRecoverInProgress(it, drive, downloading: false);
        return Semantics(
          button: true,
          label: '展开仅在云端操作',
          child: GestureDetector(
            key: const Key('cloud_only_collapsed_icon'),
            onTap: () {
              setState(() => _cloudPillCollapsed = false);
              _resetCloudPillTimer(duration: const Duration(seconds: 4));
            },
            child: Container(
              padding: const EdgeInsets.all(6),
              decoration: BoxDecoration(
                color: Colors.black.withValues(alpha: 0.45),
                shape: BoxShape.circle,
                border: Border.all(color: Colors.white24, width: 0.5),
              ),
              child: restoring
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: Colors.white,
                      ),
                    )
                  : const Icon(
                      Icons.cloud_outlined,
                      color: Colors.white,
                      size: 16,
                    ),
            ),
          ),
        );
      },
    );
  }

  static String? _formatFromMime(String? mime) {
    final m = mime?.trim().toLowerCase() ?? '';
    if (m.isEmpty) return null;
    return switch (m) {
      'image/jpeg' || 'image/jpg' => 'JPG',
      'image/png' => 'PNG',
      'image/webp' => 'WEBP',
      'image/gif' => 'GIF',
      'image/heic' => 'HEIC',
      'image/heif' => 'HEIF',
      'video/mp4' => 'MP4',
      'video/quicktime' => 'MOV',
      _ => m.contains('/') ? m.split('/').last.toUpperCase() : null,
    };
  }

  MediaInfoData _getOrComputeInfo(GalleryBrowserItem item) {
    final key =
        '${item.index}_${item.asset?.id ?? item.cloudDriveFileId ?? item.url}';
    final cached = _mediaInfoCache[key];
    if (cached != null) return cached;

    String? format;
    final urlOrTitle =
        item.filename ?? item.asset?.title ?? item.videoUrl ?? item.url;
    if (urlOrTitle.isNotEmpty) {
      final dot = urlOrTitle.lastIndexOf('.');
      if (dot != -1 && dot < urlOrTitle.length - 1) {
        final ext = urlOrTitle
            .substring(dot + 1)
            .split('?')
            .first
            .split('#')
            .first;
        if (ext.length <= 5) format = ext;
      }
    }
    format ??= _formatFromMime(item.mimeType);

    final isLive = item.type == 'live';
    final isVideo = item.type == 'video' || item.isGif;
    final isCloudOnly = !item.isDeleted && item.status == FileStatus.cloudOnly;

    int? width = item.width?.toInt();
    int? height = item.height?.toInt();
    int? duration;
    int? size = (item.sizeBytes != null && item.sizeBytes! > 0)
        ? item.sizeBytes
        : null;

    if (item.asset != null) {
      final a = item.asset!;
      if (width == null || width <= 0) width = a.width;
      if (height == null || height <= 0) height = a.height;
      duration = a.videoDuration.inSeconds;
      _loadLocalFileSize(key, a);
    } else if (size == null && (item.videoUrl ?? item.url).isNotEmpty) {
      _loadRemoteFileSize(key, item);
    }

    final created = MediaInfoData(
      width: width,
      height: height,
      format: format,
      sizeBytes: size,
      durationSeconds: duration,
      isLive: isLive,
      isVideo: isVideo,
      isCloudOnly: isCloudOnly,
      filename: item.filename ?? item.asset?.title,
      url: widget.postUrl,
    );
    _mediaInfoCache[key] = created;
    return created;
  }

  Future<void> _onCloudOriginalLoaded(
    GalleryBrowserItem item,
    String path,
    int bytes,
  ) async {
    final key =
        '${item.index}_${item.asset?.id ?? item.cloudDriveFileId ?? item.url}';
    int? decodedW;
    int? decodedH;
    try {
      final file = File(path);
      if (await file.exists()) {
        final data = await file.readAsBytes();
        final codec = await ui.instantiateImageCodec(data);
        final frame = await codec.getNextFrame();
        decodedW = frame.image.width;
        decodedH = frame.image.height;
        frame.image.dispose();
        codec.dispose();
      }
    } catch (_) {}
    if (!mounted) return;
    final current = _mediaInfoCache[key] ?? _getOrComputeInfo(item);
    setState(() {
      _mediaInfoCache[key] = current.copyWith(
        width: (decodedW != null && decodedW > 0) ? decodedW : current.width,
        height: (decodedH != null && decodedH > 0) ? decodedH : current.height,
        sizeBytes:
            (bytes > 0 &&
                (current.sizeBytes == null || current.sizeBytes! <= 0))
            ? bytes
            : current.sizeBytes,
      );
    });
  }

  Future<void> _loadLocalFileSize(String key, AssetEntity asset) async {
    try {
      final f = await asset.file;
      if (f != null && await f.exists()) {
        final length = await f.length();
        if (mounted) {
          final current = _mediaInfoCache[key];
          if (current != null) {
            setState(() {
              _mediaInfoCache[key] = current.copyWith(
                sizeBytes: length,
                path: f.path,
                filename: f.path.split(Platform.pathSeparator).last,
              );
            });
          }
        }
      }
    } catch (_) {}
  }

  Future<void> _loadRemoteFileSize(String key, GalleryBrowserItem item) async {
    if (item.localPlaybackOnly && item.hasMotion) return;
    if (item.index != _currentItem?.index) return;
    if (_remoteSizeRequested.contains(item.index)) return;
    _remoteSizeRequested.add(item.index);

    final targetUrl = item.videoUrl ?? item.url;
    try {
      int? size;
      if (GalleryBrowserPage.remoteSizeFetcherForTesting != null) {
        size = await GalleryBrowserPage.remoteSizeFetcherForTesting!(targetUrl);
      } else {
        final uri = Uri.tryParse(targetUrl);
        if (uri != null) {
          final client = http.Client();
          try {
            final headResp = await client
                .head(uri)
                .timeout(const Duration(seconds: 3));
            if (headResp.statusCode == 200 && headResp.contentLength != null) {
              size = headResp.contentLength;
            } else {
              final rangeResp = await client
                  .get(uri, headers: {'Range': 'bytes=0-0'})
                  .timeout(const Duration(seconds: 3));
              final rangeHeader = rangeResp.headers['content-range'];
              if (rangeHeader != null) {
                final match = RegExp(r'/(\d+)').firstMatch(rangeHeader);
                if (match != null) {
                  size = int.tryParse(match.group(1)!);
                }
              }
            }
          } finally {
            client.close();
          }
        }
      }
      if (size != null && size > 0 && mounted) {
        final current = _mediaInfoCache[key];
        if (current != null) {
          setState(() {
            _mediaInfoCache[key] = current.copyWith(
              sizeBytes: size,
              isEstimatedSize: true,
            );
          });
        }
      }
    } catch (_) {}
  }

  void _showMediaDetailsSheet(BuildContext context, MediaInfoData info) {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: const Color(0xFF1E1E1E),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (ctx) => ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.of(ctx).size.height * 0.85,
        ),
        child: _MediaDetailsSheet(info: info),
      ),
    );
  }

  Widget _buildCollapsedInfoIcon() => Semantics(
    button: true,
    label: '显示媒体信息',
    child: GestureDetector(
      key: const Key('browser_info_toggle'),
      onTap: () {
        setState(() => _infoCollapsed = false);
        _resetCollapseTimer();
      },
      child: Container(
        padding: const EdgeInsets.all(6),
        decoration: BoxDecoration(
          color: Colors.black.withValues(alpha: 0.5),
          shape: BoxShape.circle,
          border: Border.all(color: Colors.white24, width: 0.5),
        ),
        child: const Icon(Icons.info_outline, color: Colors.white70, size: 16),
      ),
    ),
  );

  Widget _buildExpandedInfoStrip(String summary, MediaInfoData info) =>
      Semantics(
        button: true,
        label: '媒体信息详情：$summary',
        child: GestureDetector(
          key: const Key('browser_info_strip'),
          onTap: () => _showMediaDetailsSheet(context, info),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
            decoration: BoxDecoration(
              color: Colors.black.withValues(alpha: 0.5),
              borderRadius: BorderRadius.circular(16),
              border: Border.all(color: Colors.white24, width: 0.5),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Flexible(
                  child: Text(
                    summary,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: Colors.white70,
                      fontSize: 12,
                      letterSpacing: 0.2,
                    ),
                  ),
                ),
                const SizedBox(width: 4),
                const Icon(
                  Icons.chevron_right,
                  color: Colors.white38,
                  size: 14,
                ),
              ],
            ),
          ),
        ),
      );

  /// The pages shown right now. A delete or a re-download replaces this, so the
  /// viewer updates in place instead of asking the user to open the post again.
  late List<GalleryBrowserItem> _items = List<GalleryBrowserItem>.of(
    widget.items,
  );
  late bool _playInitial = widget.playInitialVideo;
  late int _currentIndex = widget.initialIndex;
  late final PageController _pageController = PageController(
    initialPage: widget.initialIndex,
  );
  late final ScrollController _thumbController = ScrollController();
  // Selection is keyed by GalleryBrowserItem.index (the original post item
  // index), never by list position. Viewers that do not drive a selection
  // (history) start with nothing selected.
  late final Set<int> _selected = initialGallerySelection(
    widget.showSave && widget.items.length == 1
        ? {widget.items.single.index}
        : widget.selectedIndices,
  );

  /// A re-download or a delete is running; the buttons stay disabled.
  bool _busy = false;

  /// Original post item indices the current post lost to the user's deletes.
  /// Kept apart from [_items] because a deleted item leaves the viewer: the
  /// post's fallback total only stays right if we remember what is no longer
  /// there.
  late final Set<int> _deleted = {
    for (final index in widget.deletedIndices)
      if (index >= 0) index,
  };

  /// The post's item total a re-parse reported, null until one succeeds.
  int? _parsedPostTotal;

  /// Original post item index of the page in view.
  int? get _currentItemIndex {
    if (_items.isEmpty) return null;
    final i = _currentIndex.clamp(0, _items.length - 1);
    return _items[i].index;
  }

  GalleryBrowserItem? get _currentItem {
    if (_items.isEmpty) return null;
    return _items[_currentIndex.clamp(0, _items.length - 1)];
  }

  /// Items the album confirmed as gone. A Live photo whose still or motion clip
  /// is gone counts once, because the pair is re-downloaded whole.
  List<int> get _missingIndices => [
    for (final item in _items)
      if (item.missing) item.index,
  ];

  /// The post's item total as last known: the total a re-parse reported, else
  /// the record's, else — for a record written before it was stored — what the
  /// viewer holds plus what was deleted from it (the old fallback, unchanged).
  int get _postTotal {
    final parsed = _parsedPostTotal;
    if (parsed != null && parsed > 0) return parsed;
    final declared = widget.originalTotal;
    if (declared != null && declared > 0) return declared;
    final living = _items.length + _deleted.length;
    return living == 0 ? 1 : living;
  }

  /// "1/3 (2/8)": the page's place in this browser, then its place in the post.
  BrowserPosition get _position => browserPositionFor(
    listIndex: _items.isEmpty ? 0 : _currentIndex.clamp(0, _items.length - 1),
    listLength: _items.length,
    itemIndex: _currentItemIndex ?? 0,
    postTotal: _postTotal,
  );

  /// Re-download [indices]: the caller re-parses the post and opens the preview
  /// selection with exactly those items ticked. The refreshed items replace what
  /// this viewer shows, so the counts and placeholders update in place.
  Future<void> _redownload(Set<int> indices) async {
    if (indices.isEmpty || _busy) return;
    setState(() => _busy = true);
    try {
      final refresh = widget.onRedownloadItems;
      if (refresh != null) {
        final rebuilt = await refresh(indices);
        if (rebuilt != null && mounted) _replaceItems(rebuilt);
        return;
      }
      for (final index in indices) {
        await widget.onRedownload?.call(index);
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// Ask how the current item should be deleted. Returns false for "仅删除
  /// 记录" (the default), true for "同时删除相册文件", null when cancelled.
  Future<({bool deleteAlbumFiles, bool deleteDriveBackup})?> _askDeleteMode(
    String title,
  ) {
    var deleteDrive = false;
    return showModalBottomSheet<
      ({bool deleteAlbumFiles, bool deleteDriveBackup})
    >(
      context: context,
      builder: (sheetContext) => StatefulBuilder(
        builder: (sheetContext, setSheetState) => SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 16, 20, 8),
                child: Text(
                  '删除「$title」',
                  style: const TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              if (widget.hasDriveBackup)
                CheckboxListTile(
                  key: const Key('viewer_delete_drive_backup_checkbox'),
                  value: deleteDrive,
                  onChanged: (v) =>
                      setSheetState(() => deleteDrive = v ?? false),
                  title: const Text(
                    '同时删除 Google Drive 上的备份',
                    style: TextStyle(fontSize: 14),
                  ),
                  controlAffinity: ListTileControlAffinity.leading,
                ),
              ListTile(
                leading: const Icon(Icons.delete_outline),
                title: const Text('仅删除记录'),
                subtitle: const Text('相册中的文件保留，可撤销'),
                onTap: () => Navigator.of(sheetContext).pop((
                  deleteAlbumFiles: false,
                  deleteDriveBackup: deleteDrive,
                )),
              ),
              ListTile(
                leading: const Icon(Icons.delete_forever),
                title: const Text('同时删除相册文件'),
                subtitle: const Text('会先请求系统确认，删除后无法撤销'),
                onTap: () => Navigator.of(
                  sheetContext,
                ).pop((deleteAlbumFiles: true, deleteDriveBackup: deleteDrive)),
              ),
              const SizedBox(height: 8),
            ],
          ),
        ),
      ),
    );
  }

  /// Delete what the bar acts on — the page in view, or every selected item.
  ///
  /// One dialog asks how (record only / album file too) for the whole batch,
  /// then each item goes through the same single-item deletion, so "仅删除记录"
  /// stays undoable and the system dialog for the album files is the same one.
  Future<void> _deleteTargets() async {
    final remove = widget.onDeleteItem;
    final removeBatch = widget.onDeleteItems;
    if (_targets.isEmpty || (remove == null && removeBatch == null) || _busy)
      return;
    // Remember where every item sits before the first one leaves, so an undo
    // can put each of them back exactly where it was.
    final items = [
      for (final item in _targets)
        (item: item, at: _items.indexWhere((it) => it.index == item.index)),
    ];
    final counts = deletionCountsForGalleryItems(items.map((e) => e.item));
    final title = items.length == 1
        ? (counts.livePhotos > 0 ? '实况（共 2 个文件）' : '第 ${_position.position} 项')
        : counts.format(nonLiveFallback: '已选的 ${items.length} 项');
    final choice = await _askDeleteMode(title);
    if (choice == null || !mounted) return;
    final withFile = choice.deleteAlbumFiles;
    setState(() => _busy = true);
    final messenger = ScaffoldMessenger.of(context);

    try {
      if (removeBatch != null) {
        final result = await removeBatch(
          items.map((e) => e.item).toList(),
          deleteAlbumFiles: withFile,
        );
        if (result.cancelled) {
          if (mounted) {
            messenger.hideCurrentSnackBar();
            messenger.showSnackBar(const SnackBar(content: Text('已取消删除')));
          }
          return;
        }
        if (!result.ok || result.succeededIndices.isEmpty) {
          if (mounted) {
            messenger.hideCurrentSnackBar();
            messenger.showSnackBar(const SnackBar(content: Text('删除失败，请重试')));
          }
          return;
        }
        // build 111 fix 4: with a checkbox shown the user decided for every
        // item (delete from Drive vs keep + mark localDeleted). Without a
        // Drive backup there is nothing to do — checked or not.
        if (widget.hasDriveBackup) {
          final succeededItems = items
              .map((e) => e.item)
              .where((it) => result.succeededIndices.contains(it.index))
              .toList();
          final wholePost =
              choice.deleteDriveBackup &&
              _deleted.isEmpty &&
              _items.every(
                (item) => result.succeededIndices.contains(item.index),
              );
          if (wholePost && widget.onDeleteDrivePost != null) {
            await widget.onDeleteDrivePost!();
          } else if (succeededItems.isNotEmpty) {
            unawaited(
              widget.onDeleteDriveItems?.call(
                succeededItems,
                deleteDriveBackup: choice.deleteDriveBackup,
              ),
            );
          }
        }

        for (final index in result.succeededIndices) {
          _removeItem(index);
        }

        if (mounted) {
          setState(() {
            _selected.removeWhere(
              (idx) => result.succeededIndices.contains(idx),
            );
          });
          widget.onSelectionChanged?.call(_selected);

          messenger.hideCurrentSnackBar();
          final String message;
          if (result.failedCount > 0) {
            message =
                '已删除 ${result.succeededIndices.length} 项，${result.failedCount} 项失败';
          } else if (result.succeededIndices.length == 1) {
            final summary = counts.format(nonLiveFallback: '这张');
            message = withFile ? '已删除 $summary，并删除相册文件' : '已删除 $summary';
          } else {
            final summary = counts.format(
              nonLiveFallback: '${result.succeededIndices.length} 项',
            );
            message = withFile ? '已删除 $summary，并删除相册文件' : '已删除 $summary';
          }
          messenger.showSnackBar(
            SnackBar(
              content: Text(message),
              duration: const Duration(seconds: 4),
              action: result.undo == null
                  ? null
                  : SnackBarAction(
                      label: '撤销',
                      onPressed: () async {
                        await result.undo!();
                      },
                    ),
            ),
          );
        }
      } else if (remove != null) {
        final removed =
            <
              ({
                GalleryBrowserItem item,
                int at,
                GalleryBrowserItemDeletion result,
              })
            >[];
        var failed = 0;
        for (final entry in items) {
          if (!mounted) break;
          GalleryBrowserItemDeletion? result;
          try {
            result = await remove(entry.item, deleteAlbumFiles: withFile);
          } catch (_) {
            result = null;
          }
          if (result == null || !result.ok) {
            failed++;
            continue;
          }
          _removeItem(entry.item.index);
          removed.add((item: entry.item, at: entry.at, result: result));
        }

        if (!mounted) return;
        setState(
          () => _selected.removeWhere(
            (index) => !_items.any((item) => item.index == index),
          ),
        );
        widget.onSelectionChanged?.call(_selected);

        messenger.hideCurrentSnackBar();
        if (removed.isEmpty) {
          messenger.showSnackBar(const SnackBar(content: Text('删除失败，请重试')));
          return;
        }
        final undos = [
          for (final entry in removed)
            if (entry.result.undo != null) entry.result.undo!,
        ];
        final undoAll = undos.length == removed.length && undos.isNotEmpty
            ? () async {
                for (final undo in undos) {
                  await undo();
                }
              }
            : null;
        final message = removed.length == 1
            ? (removed.single.result.message ?? '已删除这张')
            : (failed > 0
                  ? '已删除 ${removed.length} 项，$failed 项删除失败'
                  : '已删除 ${removed.length} 项');
        messenger.showSnackBar(
          SnackBar(
            content: Text(message),
            duration: const Duration(seconds: 4),
            action: undoAll == null
                ? null
                : SnackBarAction(
                    label: '撤销',
                    onPressed: () async {
                      await undoAll();
                      if (!mounted) return;
                      for (final entry in removed) {
                        _insertItem(entry.item, entry.at);
                      }
                    },
                  ),
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }

    if (!mounted) return;
    if (_items.isEmpty) {
      Navigator.of(context).pop();
    }
  }

  void _removeItem(int index) {
    final at = _items.indexWhere((it) => it.index == index);
    if (at < 0) return;
    setState(() {
      _deleted.add(index);
      _items.removeAt(at);
      _currentIndex = _items.isEmpty
          ? 0
          : (at >= _items.length ? _items.length - 1 : at);
      _resetHdWindow();
    });
    if (_items.isNotEmpty && _pageController.hasClients) {
      _pageController.jumpToPage(_currentIndex);
    }
  }

  void _insertItem(GalleryBrowserItem item, int at) {
    if (_items.any((it) => it.index == item.index)) return;
    setState(() {
      _deleted.remove(item.index);
      final position = at < 0 || at > _items.length ? _items.length : at;
      _items.insert(position, item);
      _currentIndex = position;
      _resetHdWindow();
    });
    if (_pageController.hasClients) _pageController.jumpToPage(_currentIndex);
  }

  /// Swap the visible pages, keeping the page the user was looking at.
  void _replaceItems(GalleryBrowserRefresh rebuilt) {
    final keep = _currentItemIndex;
    final keepSelection = Set<int>.of(_selected);
    setState(() {
      _items = List<GalleryBrowserItem>.of(rebuilt.items);
      final parsed = rebuilt.postTotal;
      if (parsed != null && parsed > 0) _parsedPostTotal = parsed;
      final at = keep == null
          ? -1
          : _items.indexWhere((item) => item.index == keep);
      _currentIndex = at >= 0
          ? at
          : (_currentIndex.clamp(0, _items.isEmpty ? 0 : _items.length - 1));
      _selected
        ..clear()
        ..addAll(keepSelection.where((i) => _items.any((it) => it.index == i)));
      _resetHdWindow();
    });
    if (_pageController.hasClients && _items.isNotEmpty) {
      _pageController.jumpToPage(_currentIndex);
    }
  }

  double _dragOffset = 0.0;

  /// Pages whose picture is zoomed in. Only the page in view matters, but a page
  /// turn that springs back must find its picture's state again.
  final _zoomedPages = <int>{};
  bool get _isZoomed => _zoomedPages.contains(_currentIndex);
  late final ViewerPaging _paging = ViewerPaging(_pageController)
    ..isZoomed = (() => _isZoomed)
    ..isPullingDown = (() => _isPullDownActive);

  String _previewKeyAt(int index) {
    final item = _items[index];
    return PreviewFiles.keyOf(widget.platform, item.videoUrl ?? item.url);
  }

  /// The item in view changed for good: other videos' files are not needed.
  void _dropOtherPreviews() => PreviewFiles.instance.keepOnly(
    _items.isEmpty
        ? null
        : _previewKeyAt(_currentIndex.clamp(0, _items.length - 1)),
  );

  Offset? _dragStart;
  bool _isPullDownActive = false;

  /// Decoded local originals of this session: the current page, its
  /// neighbours and the last pages seen.
  final _decoded = DecodedImageKeeper(capacity: 5);

  /// Cached high-definition preview images keyed by page index.
  final Map<int, PreviewHdEntry> _hdEntries = {};
  final Map<int, PreviewHdCancelToken> _hdCancelTokens = {};
  final Set<int> _hdFailed = {};

  void _resetHdWindow() {
    for (final token in _hdCancelTokens.values) {
      token.cancel();
    }
    _hdCancelTokens.clear();
    _hdEntries.clear();
    _hdFailed.clear();
    _scheduleHdWindow(_currentIndex);
  }

  void _retryHd(int idx, GalleryBrowserItem item) {
    if (idx != _currentIndex ||
        idx >= _items.length ||
        !identical(item, _items[idx]) ||
        _hdCancelTokens.containsKey(idx)) {
      return;
    }
    setState(() {
      _hdEntries.remove(idx);
      _hdFailed.remove(idx);
      _scheduleHdWindow(idx);
    });
  }

  bool _isRemotePreviewHdEligible(GalleryBrowserItem it) {
    return it.asset == null &&
        it.cloudDriveFileId == null &&
        !it.missing &&
        !it.isDeleted &&
        !it.undecodable &&
        it.status != FileStatus.notFound &&
        it.status != FileStatus.deleted &&
        it.status != FileStatus.cloudOnly &&
        it.type != 'video' &&
        !it.isGif &&
        (it.cachePostId?.isNotEmpty ?? false);
  }

  void _scheduleHdWindow(int centerIdx) {
    if (_items.isEmpty) return;
    final targets = <int>{centerIdx};
    if (centerIdx + 1 < _items.length) {
      targets.add(centerIdx + 1);
    } else if (centerIdx - 1 >= 0) {
      targets.add(centerIdx - 1);
    }

    for (final entry in _hdCancelTokens.entries.toList()) {
      if (!targets.contains(entry.key)) {
        entry.value.cancel();
        _hdCancelTokens.remove(entry.key);
      }
    }

    final ordered = <int>[
      centerIdx,
      for (final t in targets)
        if (t != centerIdx) t,
    ];
    for (final idx in ordered) {
      if (idx < 0 || idx >= _items.length) continue;
      if (_hdEntries.containsKey(idx) ||
          _hdCancelTokens.containsKey(idx) ||
          _hdFailed.contains(idx)) {
        continue;
      }
      final it = _items[idx];
      if (!_isRemotePreviewHdEligible(it)) continue;

      final token = PreviewHdCancelToken();
      _hdCancelTokens[idx] = token;
      final expectedPostId = it.cachePostId!;
      final expectedIndex = it.itemIndex > 0 ? it.itemIndex : (it.index + 1);

      PreviewHdCache.instance
          .loadHdImage(
            platform: widget.platform,
            postId: expectedPostId,
            itemIndex: expectedIndex,
            item: it.toMediaItem(),
            cancelToken: token,
          )
          .catchError((Object _) => const PreviewHdLoadResult(failed: true))
          .then((res) {
            // A late completion must never clear a replacement request.
            if (!mounted || !identical(_hdCancelTokens[idx], token)) return;
            _hdCancelTokens.remove(idx);
            if (idx >= _items.length || !identical(_items[idx], it)) return;
            final current = _items[idx];
            if (res.cancelled) {
              // Rapid return to a page may have joined its cancelled in-flight load.
              setState(() => _scheduleHdWindow(_currentIndex));
              return;
            }
            if (res.entry != null) {
              setState(() {
                _hdEntries[idx] = res.entry!;
                final infoKey =
                    '${current.index}_${current.asset?.id ?? current.url}';
                final existing = _mediaInfoCache[infoKey];
                if (existing != null) {
                  _mediaInfoCache[infoKey] = existing.copyWith(
                    width: res.entry!.width ?? existing.width,
                    height: res.entry!.height ?? existing.height,
                    sizeBytes: res.entry!.bytes,
                    isEstimatedSize: false,
                  );
                }
              });
            } else {
              setState(() => _hdFailed.add(idx));
            }
          });
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _keepDecodedAround(_currentIndex);
  }

  /// Decode the current local image and the one or two next to it, and keep
  /// them, so swiping back and forth never decodes a seen image again.
  void _keepDecodedAround(int index) {
    final configuration = createLocalImageConfiguration(context);
    for (final i in [index, index + 1, index - 1]) {
      if (i < 0 || i >= _items.length) continue;
      final item = _items[i];
      final asset = item.asset;
      if (asset == null || item.type == 'video' || item.isGif) continue;
      _decoded.keep(
        VerifiedAssetImage.providerFor(asset, isOriginal: true),
        configuration,
      );
    }
  }

  int _tagCount = 0;
  bool _favorite = false;

  Future<void> _refreshTagCount() async {
    final post = widget.tagPost;
    if (post == null) return;
    try {
      final catalog = await (await HistoryDb.instance()).readTagCatalog();
      if (mounted && widget.tagPost?.postKey == post.postKey) {
        setState(() {
          _tagCount = catalog.shownTags(post.postKey).length;
          _favorite = catalog.isFavorite(post.postKey);
        });
      }
    } catch (error) {
      DevLog.write('HIST', 'read gallery tag count: $error');
    }
  }

  bool _changingFavorite = false;

  Future<void> _toggleFavorite(HistoryRecord post) async {
    if (_changingFavorite) return;
    _changingFavorite = true;
    try {
      await changeFavorite(
        context,
        {post.postKey},
        favorite: !_favorite,
        onChanged: () {
          if (mounted) unawaited(_refreshTagCount());
        },
      );
    } finally {
      _changingFavorite = false;
    }
  }

  @override
  void initState() {
    super.initState();
    PreviewFiles.instance.openSession();
    _dropOtherPreviews();
    unawaited(_refreshTagCount());
    if (widget.onRestoreRefresh != null) {
      HostBridge.historyRevision.addListener(_refreshRestoredItems);
    }
    _resetCollapseTimer();
    _resetCloudPillTimer();
    _scheduleHdWindow(_currentIndex);
  }

  Future<void> _freeCurrentItem(GalleryBrowserItem item) async {
    if (_busy) return;
    final onFree = widget.onFreeItem;
    if (onFree == null) return;
    await onFree(item);
    if (mounted && widget.onRestoreRefresh != null) {
      await _refreshRestoredItems();
    }
  }

  Future<void> _refreshRestoredItems() async {
    try {
      final refreshed = await widget.onRestoreRefresh?.call();
      if (mounted && refreshed != null && refreshed.items.isNotEmpty) {
        _replaceItems(refreshed);
      }
    } catch (error) {
      debugPrint('Restore viewer refresh failed: ${error.runtimeType}');
    }
  }

  @override
  void dispose() {
    HostBridge.historyRevision.removeListener(_refreshRestoredItems);
    _collapseTimer?.cancel();
    _cloudPillTimer?.cancel();
    for (final token in _hdCancelTokens.values) {
      token.cancel();
    }
    _hdCancelTokens.clear();
    _decoded.dispose();
    PreviewFiles.instance.closeSession();
    _pageController.dispose();
    _thumbController.dispose();
    super.dispose();
  }

  void _toggleSelect(int index) {
    if (widget.showSave && _items.length == 1) return;
    setState(() {
      if (_selected.contains(index)) {
        _selected.remove(index);
      } else {
        _selected.add(index);
      }
    });
    widget.onSelectionChanged?.call(_selected);
  }

  /// A selection turns every action into "this, for all of them" (v1.11 batch
  /// 6): the bar never needs a second row of buttons.
  bool get _selectionMode => _selected.isNotEmpty;

  /// What the bar acts on: the selected items, or the page in view.
  List<GalleryBrowserItem> get _targets {
    if (_selected.isEmpty) {
      final item = _currentItem;
      return item == null ? const <GalleryBrowserItem>[] : [item];
    }
    return [
      for (final item in _items)
        if (_selected.contains(item.index)) item,
    ];
  }

  void _selectAll() {
    setState(() {
      _selected
        ..clear()
        ..addAll([for (final item in _items) item.index]);
    });
    widget.onSelectionChanged?.call(_selected);
  }

  void _clearSelection() {
    if (widget.showSave && _items.length == 1) return;
    if (_selected.isEmpty) return;
    setState(_selected.clear);
    widget.onSelectionChanged?.call(_selected);
  }

  /// A compact top-bar tool (全选 / 取消选择): 40 dp wide so the two of them and
  /// the selection circle still fit beside the title on a 320 dp screen.
  Widget _topTool({
    required Key key,
    required String label,
    required IconData icon,
    required VoidCallback onPressed,
  }) => IconButton(
    key: key,
    tooltip: label,
    onPressed: onPressed,
    iconSize: 20,
    padding: EdgeInsets.zero,
    constraints: const BoxConstraints.tightFor(width: 40, height: 40),
    style: IconButton.styleFrom(
      foregroundColor: Colors.white,
      backgroundColor: Colors.white.withValues(alpha: 0.12),
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
    ),
    icon: Icon(icon, semanticLabel: label),
  );

  /// 重新下载: with a selection, only the selected items are ticked in the
  /// preview that re-parses the post; without one, the post is parsed again
  /// with everything selected, exactly like the old 「重新解析」.
  Future<void> _redownloadFromBar() async {
    if (_busy) return;
    final selected = _selectionMode ? Set<int>.of(_selected) : null;
    if (_targets.any((item) =>
        !item.missing &&
        (item.asset != null || item.status == FileStatus.found))) {
      final ok = await confirmLocalRedownload(context);
      if (!ok || !mounted) return;
    }
    if (selected != null) {
      await _redownload(selected);
    } else if (widget.onReparse != null) {
      widget.onReparse!();
    } else if (_currentItem != null) {
      await _redownload({_currentItem!.index});
    }
  }

  /// Share what the bar acts on: the page in view, or every selected item that
  /// is actually on this device ("不在本机" 的项 cannot leave the phone).
  Future<void> _shareTargets() async {
    final items = _targets;
    if (items.isEmpty) return;
    final messenger = ScaffoldMessenger.of(context);
    final shareable = <XFile>[];
    var offline = 0;
    for (final item in items) {
      final asset = item.asset;
      if (item.missing || asset == null) {
        offline++;
        continue;
      }
      try {
        final file = await asset.file;
        if (file != null && await file.exists()) {
          shareable.add(XFile(file.path));
        } else {
          offline++;
        }
      } catch (_) {
        offline++;
      }
    }
    if (items.length > 1 && offline > 0) {
      messenger.showSnackBar(
        SnackBar(
          content: Text(
            shareable.isEmpty
                ? '$offline 项不在本机，没有可分享的内容'
                : '$offline 项不在本机，只分享还在的 ${shareable.length} 项',
          ),
        ),
      );
    }
    if (shareable.isEmpty) {
      // Only the network post itself can travel then.
      await SharePlus.instance.share(ShareParams(text: widget.postUrl));
      return;
    }
    await SharePlus.instance.share(
      ShareParams(text: widget.postUrl, files: shareable),
    );
  }

  Future<void> _openOriginal() async {
    final uri = Uri.tryParse(widget.postUrl);
    if (uri != null) {
      await launchUrl(uri, mode: LaunchMode.externalApplication);
    }
  }

  @override
  Widget build(BuildContext context) {
    final currentItem = _items.isNotEmpty
        ? _items[_currentIndex.clamp(0, _items.length - 1)]
        : null;
    final isSelected =
        currentItem != null && _selected.contains(currentItem.index);

    final opacity = (1.0 - (_dragOffset.abs() / 300)).clamp(0.0, 1.0);

    return Scaffold(
      backgroundColor: Colors.black.withValues(alpha: opacity),
      body: SafeArea(
        child: Listener(
          onPointerDown: (event) {
            _paging.pointerDown(event);
            if (_paging.fingers == 1) {
              if (!_isZoomed) {
                _dragStart = event.position;
                _isPullDownActive = false;
              }
            } else {
              _dragStart = null;
              _isPullDownActive = false;
              if (_dragOffset > 0) {
                setState(() => _dragOffset = 0.0);
              }
            }
          },
          onPointerMove: (event) {
            _paging.pointerMove(event);
            if (_paging.multiTouch || _isZoomed || _dragStart == null) return;
            final dy = event.position.dy - _dragStart!.dy;
            final dx = event.position.dx - _dragStart!.dx;

            if (!_isPullDownActive) {
              // Initiate downward pull only when dragging straight down
              if (dy > 18 && dy > dx.abs() * 1.5) {
                _isPullDownActive = true;
              } else if (dx.abs() > 18 || dy < -18) {
                // Horizontal swipe (for PageView) or upward swipe
                _dragStart = null;
                return;
              }
            }

            if (_isPullDownActive) {
              final offset = (dy - 18).clamp(0.0, 400.0);
              setState(() {
                _dragOffset = offset;
              });
            }
          },
          onPointerUp: (event) {
            _paging.pointerUp(event);
            if (_paging.fingers == 0) {
              if (_isPullDownActive && _dragOffset > 150.0) {
                Navigator.of(context).pop();
              } else if (_dragOffset > 0) {
                setState(() {
                  _dragOffset = 0.0;
                  _isPullDownActive = false;
                  _dragStart = null;
                });
              } else {
                _isPullDownActive = false;
                _dragStart = null;
              }
            }
          },
          onPointerCancel: (event) {
            _paging.pointerUp(event);
            if (_paging.fingers == 0) {
              _isPullDownActive = false;
              _dragStart = null;
              if (_dragOffset > 0) {
                setState(() => _dragOffset = 0.0);
              }
            }
          },
          child: Transform.translate(
            offset: Offset(0, _dragOffset),
            child: Stack(
              children: [
                // 1. Horizontal PageView
                ViewerPageSwipe(
                  paging: _paging,
                  child: NotificationListener<ScrollEndNotification>(
                  onNotification: (notification) {
                    if (notification.depth == 0) _dropOtherPreviews();
                    return false;
                  },
                  child: PageView.builder(
                  controller: _pageController,
                  physics: const ViewerPagePhysics(),
                  itemCount: _items.length,
                  onPageChanged: (idx) {
                    setState(() {
                      _playInitial = false;
                      _currentIndex = idx;
                      _cloudPillCollapsed = false;
                    });
                    _keepDecodedAround(idx);
                    _scheduleHdWindow(idx);
                    _resetCollapseTimer();
                    _resetCloudPillTimer();
                    final item = _currentItem;
                    if (item != null && item.asset == null) {
                      final key = '${item.index}_${item.url}';
                      _loadRemoteFileSize(key, item);
                    }
                    // Scroll thumbnail into view
                    if (_thumbController.hasClients) {
                      _thumbController.animateTo(
                        idx * 56.0,
                        duration: const Duration(milliseconds: 250),
                        curve: Curves.easeOut,
                      );
                    }
                  },
                  itemBuilder: (context, idx) {
                    final item = _items[idx];
                    return _BrowserItemView(
                      // A replaced list must rebuild the page state, not reuse
                      // the state of whatever item used to sit at this index.
                      key: ValueKey<String>(
                        '${item.index}:${item.asset?.id ?? (item.missing ? 'missing' : 'remote')}',
                      ),
                      item: item,
                      platform: widget.platform,
                      onZoomChanged: (zoomed) {
                        if (!mounted || zoomed == _zoomedPages.contains(idx)) {
                          return;
                        }
                        setState(
                          () => zoomed
                              ? _zoomedPages.add(idx)
                              : _zoomedPages.remove(idx),
                        );
                      },
                      onRedownload:
                          widget.onRedownload != null ||
                              widget.onRedownloadItems != null
                          ? () => _redownload({item.index})
                          : null,
                      onToggleSelect: widget.showSave
                          ? null
                          : () => _toggleSelect(item.index),
                      onCheckDeletedSource: widget.onCheckDeletedSource == null
                          ? null
                          : () => widget.onCheckDeletedSource!(item),
                      onRedownloadDeleted:
                          widget.onRedownloadDeletedItem == null
                          ? null
                          : () async {
                              final result = await widget
                                  .onRedownloadDeletedItem!(item.index);
                              if (mounted && result != null)
                                _replaceItems(result);
                            },
                      onRecover: widget.onRecoverItem == null
                          ? null
                          : () => _triggerRecover(idx, item),
                      selectionMode: !widget.showSave && _selectionMode,
                      // Only the page in view prepares a live photo's motion
                      // clip, so the viewer never fetches two clips at once
                      // (v1.11 build 57).
                      playOnLoad: _playInitial && idx == widget.initialIndex,
                      isCurrentPage: idx == _currentIndex,
                      pageDistance: (idx - _currentIndex).abs(),
                      hasThumbStrip: _items.length > 1,
                      hdEntry: _hdEntries[idx],
                      hdLoading: _hdCancelTokens.containsKey(idx),
                      hdFailed: _hdFailed.contains(idx),
                      onRetryHd:
                          _isRemotePreviewHdEligible(item) &&
                              item.type != 'live'
                          ? () => _retryHd(idx, item)
                          : null,
                      loadDriveOriginalOverride:
                          widget.loadDriveOriginalOverride,
                      cancelDriveOriginalOverride:
                          widget.cancelDriveOriginalOverride,
                      onCloudInteractionStarted: _collapseCloudPillNow,
                      onCloudWaitingWifiChanged: (driveId, expectedBytes) {
                        if (!mounted) return;
                        setState(() {
                          if (expectedBytes == null) {
                            _waitingWifiBytesByDriveId.remove(driveId);
                          } else {
                            _waitingWifiBytesByDriveId[driveId] = expectedBytes;
                          }
                        });
                      },
                      onRegisterManualOriginalLoader: (driveId, loader) {
                        if (loader == null) {
                          _manualLoadOriginalByDriveId.remove(driveId);
                        } else {
                          _manualLoadOriginalByDriveId[driveId] = loader;
                        }
                      },
                      onCloudOriginalLoaded: (path, bytes) =>
                          _onCloudOriginalLoaded(item, path, bytes),
                    );
                  },
                ),
                ),
                ),

                // 2. Top Bar
                Positioned(
                  top: 0,
                  left: 0,
                  right: 0,
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 16,
                      vertical: 8,
                    ),
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.topCenter,
                        end: Alignment.bottomCenter,
                        colors: [
                          Colors.black.withValues(alpha: 0.7),
                          Colors.transparent,
                        ],
                      ),
                    ),
                    child: Row(
                      children: [
                        // Close button
                        IconButton(
                          icon: const Icon(
                            Icons.close,
                            color: Colors.white,
                            size: 24,
                          ),
                          onPressed: () => Navigator.of(context).pop(),
                        ),
                        const SizedBox(width: 8),
                        // Title / Subtitle
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.center,
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              // Both numbers, always: `1 / 3` then the post's
                              // own place in a translucent stadium pill. The
                              // pair scales down together on the narrowest
                              // screens so the top bar never overflows.
                              Semantics(
                                container: true,
                                label: _position.fullLabel,
                                child: ExcludeSemantics(
                                  child: FittedBox(
                                    fit: BoxFit.scaleDown,
                                    child: Row(
                                      key: const Key('browser_counter'),
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Text(
                                          _position.label,
                                          style: const TextStyle(
                                            color: Colors.white,
                                            fontSize: 16,
                                            fontWeight: FontWeight.bold,
                                          ),
                                        ),
                                        const SizedBox(width: 6),
                                        Container(
                                          key: const Key(
                                            'browser_counter_post',
                                          ),
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 8,
                                            vertical: 2,
                                          ),
                                          decoration: BoxDecoration(
                                            color: Colors.white.withValues(
                                              alpha: 0.12,
                                            ),
                                            borderRadius: BorderRadius.circular(
                                              999,
                                            ),
                                          ),
                                          child: Text(
                                            _position.originLabel,
                                            style: const TextStyle(
                                              color: Colors.white70,
                                              fontSize: 12,
                                              fontWeight: FontWeight.normal,
                                            ),
                                          ),
                                        ),
                                        if (widget.driveBackupState != null &&
                                            DriveBackupBadge.isVisibleState(
                                              widget.driveBackupState!,
                                            )) ...[
                                          const SizedBox(width: 6),
                                          DriveBackupBadge(
                                            state: widget.driveBackupState!,
                                          ),
                                        ],
                                      ],
                                    ),
                                  ),
                                ),
                              ),
                              if (widget.authorName.isNotEmpty ||
                                  widget.title.isNotEmpty)
                                Text(
                                  [
                                    if (widget.authorName.isNotEmpty)
                                      widget.authorName,
                                    if (widget.title.isNotEmpty) widget.title,
                                  ].join(' · '),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    color: Colors.white70,
                                    fontSize: 12,
                                  ),
                                ),
                            ],
                          ),
                        ),
                        const SizedBox(width: 8),
                        AiLabelBadge(
                          text: widget.aiLabel,
                          source: widget.aiLabelSource,
                          onMedia: true,
                        ),
                        if (widget.tagPost case final HistoryRecord post
                            when !_selectionMode)
                          FavoriteStarButton(
                            key: const ValueKey('gallery_favorite'),
                            favorite: _favorite,
                            onMedia: true,
                            onToggle: () => _toggleFavorite(post),
                          ),
                        if (widget.tagPost case final HistoryRecord post)
                          Builder(
                            builder: (_) {
                              final tagCount = _tagCount;
                              final purple = AppTokens.selectionActionColor(
                                context,
                                HistorySelectionActionKind.tag,
                              );
                              return Stack(
                                clipBehavior: Clip.none,
                                children: [
                                  IconButton(
                                    key: const ValueKey('gallery_edit_tags'),
                                    tooltip: tagCount == 0
                                        ? '标签'
                                        : '标签（$tagCount 个标签）',
                                    icon: Icon(
                                      Icons.label_outline,
                                      color: purple,
                                    ),
                                    onPressed: () async {
                                      await TagBatchSheet.show(context, [post]);
                                      if (mounted) await _refreshTagCount();
                                    },
                                  ),
                                  if (tagCount > 0)
                                    Positioned(
                                      top: 6,
                                      right: 4,
                                      child: IgnorePointer(
                                        child: Container(
                                          height: 16,
                                          constraints: const BoxConstraints(
                                            minWidth: 16,
                                          ),
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 4,
                                          ),
                                          decoration: BoxDecoration(
                                            color: purple,
                                            borderRadius: BorderRadius.circular(
                                              8,
                                            ),
                                          ),
                                          child: Center(
                                            widthFactor: 1,
                                            child: Text(
                                              '$tagCount',
                                              style: TextStyle(
                                                fontSize: 9,
                                                color: AppTokens.tagColor(
                                                  context,
                                                  AppTokens.tagOnSolid,
                                                ),
                                                fontWeight: FontWeight.w600,
                                                height: 1.0,
                                              ),
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
                                ],
                              );
                            },
                          ),
                        // Selection tools: 全选 and 取消选择 only make sense once
                        // something is selected, and they belong next to the
                        // circle that starts the selection.
                        if (_selectionMode &&
                            (!widget.showSave || _items.length > 1)) ...[
                          _topTool(
                            key: const Key('select_all'),
                            label: '全选',
                            icon: Icons.select_all,
                            onPressed: _selectAll,
                          ),
                          _topTool(
                            key: const Key('clear_selection'),
                            label: '取消选择',
                            icon: Icons.deselect,
                            onPressed: _clearSelection,
                          ),
                        ],
                        // Checkbox
                        if (!widget.showSave || _items.length > 1) Tooltip(
                          message: isSelected ? '取消选中' : '选中',
                          child: Semantics(
                            button: true,
                            label: isSelected ? '取消选中' : '选中',
                            child: GestureDetector(
                              key: const Key('browser_select_toggle'),
                              onTap: currentItem != null
                                  ? () => _toggleSelect(currentItem.index)
                                  : null,
                              child: Container(
                                width: 32,
                                height: 32,
                                decoration: BoxDecoration(
                                  shape: BoxShape.circle,
                                  color: isSelected
                                      ? const Color(0xFFFF2442)
                                      : Colors.white.withValues(alpha: 0.2),
                                  border: Border.all(
                                    color: isSelected
                                        ? Colors.transparent
                                        : Colors.white70,
                                    width: 2,
                                  ),
                                ),
                                child: isSelected
                                    ? const Icon(
                                        Icons.check,
                                        color: Colors.white,
                                        size: 18,
                                      )
                                    : null,
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),

                // Permission hint (self-hides once album access is granted).
                const Positioned(
                  top: 56,
                  left: 16,
                  right: 16,
                  child: _GalleryPermissionHint(),
                ),

                // 3. Bottom Strip + Action Bar
                Positioned(
                  bottom: 0,
                  left: 0,
                  right: 0,
                  child: _BottomScrim(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        // Cloud-only capsule / collapsed icon right-aligned above info strip
                        if (currentItem != null &&
                            !currentItem.isDeleted &&
                            currentItem.status == FileStatus.cloudOnly &&
                            widget.onRecoverItem != null)
                          Padding(
                            padding: const EdgeInsets.only(
                              left: 15,
                              right: 15,
                              bottom: 8,
                            ),
                            child: Align(
                              alignment: Alignment.centerRight,
                              child: _cloudPillCollapsed
                                  ? _buildCollapsedCloudIcon(currentItem)
                                  : _buildExpandedCloudPill(
                                      _currentIndex,
                                      currentItem,
                                    ),
                            ),
                          ),
                        // Media Info Strip (v1.12 build 75)
                        if (currentItem != null && !_isZoomed) ...[
                          Builder(
                            builder: (context) {
                              final info = _getOrComputeInfo(currentItem);
                              final summary = info.summaryText();
                              if (summary.isEmpty) {
                                return const SizedBox.shrink();
                              }
                              return Padding(
                                padding: const EdgeInsets.only(
                                  left: 15,
                                  right: 15,
                                  bottom: 6,
                                ),
                                child: Align(
                                  alignment: Alignment.centerRight,
                                  child: _infoCollapsed
                                      ? _buildCollapsedInfoIcon()
                                      : _buildExpandedInfoStrip(summary, info),
                                ),
                              );
                            },
                          ),
                        ],
                        // Expanded pills can span the whole screen. Collapsed
                        // icons fit beside the video controls in the right rail.
                        if (currentItem?.type == 'video' &&
                            (!_infoCollapsed ||
                                (currentItem?.status == FileStatus.cloudOnly &&
                                    widget.onRecoverItem != null &&
                                    !_cloudPillCollapsed)))
                          const SizedBox(height: GalleryVideoControls.barSpace),
                        // Thumbnails strip
                        if (_items.length > 1)
                          SizedBox(
                            height: GalleryVideoControls.thumbnailHeight,
                            child: ListView.builder(
                              controller: _thumbController,
                              scrollDirection: Axis.horizontal,
                              padding: const EdgeInsets.symmetric(
                                horizontal: 16,
                              ),
                              itemCount: _items.length,
                              itemBuilder: (context, idx) {
                                final it = _items[idx];
                                final isCur = idx == _currentIndex;
                                final isSel = _selected.contains(it.index);

                                return GestureDetector(
                                  key: Key('thumb_${it.index}'),
                                  onTap: () {
                                    _pageController.animateToPage(
                                      idx,
                                      duration: const Duration(
                                        milliseconds: 250,
                                      ),
                                      curve: Curves.easeInOut,
                                    );
                                  },
                                  // The strip is the fastest way to build a
                                  // selection: long-press ticks an item, and a
                                  // second long-press unticks it.
                                  onLongPress: () => _toggleSelect(it.index),
                                  child: Container(
                                    width: 44,
                                    height: 44,
                                    margin: const EdgeInsets.symmetric(
                                      horizontal: 4,
                                      vertical: 6,
                                    ),
                                    decoration: BoxDecoration(
                                      borderRadius: BorderRadius.circular(8),
                                      border: Border.all(
                                        color: isCur
                                            ? Colors.white
                                            : Colors.transparent,
                                        width: 2,
                                      ),
                                    ),
                                    clipBehavior: Clip.antiAlias,
                                    child: Stack(
                                      fit: StackFit.expand,
                                      children: [
                                        _ThumbnailImage(
                                          item: it,
                                          platform: widget.platform,
                                        ),
                                        if (isSel)
                                          Positioned(
                                            top: 2,
                                            right: 2,
                                            child: Container(
                                              width: 12,
                                              height: 12,
                                              decoration: const BoxDecoration(
                                                color: Color(0xFFFF2442),
                                                shape: BoxShape.circle,
                                              ),
                                              child: const Icon(
                                                Icons.check,
                                                color: Colors.white,
                                                size: 9,
                                              ),
                                            ),
                                          ),
                                      ],
                                    ),
                                  ),
                                );
                              },
                            ),
                          ),

                        // Bottom action bar
                        _BrowserActionBar(
                          selectionCount: _selected.length,
                          missingCount: _missingIndices.length,
                          showSave: widget.showSave,
                          busy: _busy,
                          onRedownloadMissing:
                              widget.onRedownloadItems != null ||
                                  widget.onRedownload != null
                              ? () => _redownload(_missingIndices.toSet())
                              : null,
                          onRedownload:
                              widget.onRedownloadItems != null ||
                                  widget.onRedownload != null ||
                                  widget.onReparse != null
                              ? _redownloadFromBar
                              : null,
                          onDelete:
                              (widget.onDeleteItem != null ||
                                      widget.onDeleteItems != null) &&
                                  currentItem != null
                              ? _deleteTargets
                              : null,
                          onShare: widget.showSave ? null : _shareTargets,
                          onOpenOriginal: widget.showSave
                              ? null
                              : _openOriginal,
                          // Close the viewer and let the preview page start the
                          // save with the synced selection.
                          onSave: widget.showSave
                              ? () => Navigator.of(context).pop(true)
                              : null,
                          driveBackupState: widget.driveBackupState,
                          onBackupPost: widget.onBackupPost,
                          onRebackupMissing: widget.onRebackupMissing,
                          onFreeCurrentItem:
                              currentItem != null &&
                                  widget.onFreeItem != null &&
                                  (widget.canFreeItem?.call(currentItem) ??
                                      false)
                              ? () => _freeCurrentItem(currentItem)
                              : null,
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Only the actual footer buttons should receive events above the PageView.
class _BottomScrim extends StatelessWidget {
  const _BottomScrim({required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) => Stack(
    children: [
      Positioned.fill(
        child: IgnorePointer(
          child: DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.bottomCenter,
                end: Alignment.topCenter,
                colors: [Colors.black.withValues(alpha: 0.85), Colors.transparent],
              ),
            ),
          ),
        ),
      ),
      child,
    ],
  );
}

/// What the 「更多」 menu keeps once the bar cannot fit them all.
enum _BrowserMoreAction {
  openOriginal,
  redownloadMissing,
  backupPost,
  rebackupMissing,
  freeSpace,
}

/// Bottom action bar of the fullscreen viewer.
///
/// One thing at a time: with nothing selected, every button acts on the page
/// in view; with a selection, every button acts on the whole selection. This is
/// the only row the viewer needs — 「重新下载这张」 leaves with it.
///
/// Every button is [_extent] dp high with the icon and text vertically
/// centered, so the row reads as one line. It never overflows: first the hint
/// goes, then the gaps tighten, then the missing-items button shrinks and
/// finally moves into 「更多」; 分享 is never folded away.
class _BrowserActionBar extends StatelessWidget {
  const _BrowserActionBar({
    required this.selectionCount,
    required this.missingCount,
    required this.showSave,
    required this.busy,
    required this.onRedownloadMissing,
    required this.onRedownload,
    required this.onDelete,
    required this.onShare,
    required this.onOpenOriginal,
    required this.onSave,
    this.driveBackupState,
    this.onBackupPost,
    this.onRebackupMissing,
    this.onFreeCurrentItem,
  });

  final int selectionCount;
  final int missingCount;
  final bool showSave;
  final bool busy;
  final Future<void> Function()? onRedownloadMissing;
  final Future<void> Function()? onRedownload;
  final Future<void> Function()? onDelete;
  final Future<void> Function()? onShare;
  final VoidCallback? onOpenOriginal;
  final VoidCallback? onSave;
  final DriveBackupState? driveBackupState;
  final Future<void> Function()? onBackupPost;
  final Future<void> Function()? onRebackupMissing;
  final Future<void> Function()? onFreeCurrentItem;

  /// One button slot: 48 dp high, and 48 dp wide keeps four of them side by
  /// side with the hint or the missing-items button on a 320 dp screen.
  static const double _extent = 48;
  static const double _looseGap = 8;
  static const double _tightGap = 2;

  /// The measured width is only an estimate of the rendered one; keep this much
  /// room so a rounding difference can never turn into an overflow.
  static const double _reserve = 12;

  static const TextStyle _hintStyle = TextStyle(
    color: Colors.white70,
    fontSize: 13,
  );
  static const TextStyle _missingStyle = TextStyle(fontSize: 12);
  static const TextStyle _saveStyle = TextStyle(
    color: Colors.white,
    fontSize: 13,
  );
  static const EdgeInsets _missingPadding = EdgeInsets.symmetric(
    horizontal: 10,
  );

  static double _textWidth(BuildContext context, String text, TextStyle style) {
    final painter = TextPainter(
      text: TextSpan(text: text, style: style),
      textDirection: Directionality.maybeOf(context) ?? TextDirection.ltr,
      textScaler: MediaQuery.textScalerOf(context),
      maxLines: 1,
    )..layout();
    final width = painter.width;
    painter.dispose();
    return width;
  }

  @override
  Widget build(BuildContext context) {
    if (showSave) return _saveButtonRow();

    final hintText = selectionCount > 0 ? '已选 $selectionCount 项' : '点右上角选择';
    final hintWidth = _textWidth(context, hintText, _hintStyle);
    final missingLabel = '补下缺失($missingCount)';
    final missingWidth = _textWidth(context, missingLabel, _missingStyle);
    // icon 16 + the 8 dp gap and 20 dp of padding a labelled button adds.
    final missingFullWidth = missingWidth + 44;
    final missingTextWidth = missingWidth + 16;
    final showMissing = missingCount > 0 && onRedownloadMissing != null;
    final iconCount =
        (onRedownload != null ? 1 : 0) +
        (onDelete != null ? 1 : 0) +
        (onShare != null ? 1 : 0);

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
      child: SizedBox(
        height: _extent,
        child: LayoutBuilder(
          builder: (context, constraints) {
            final available = constraints.maxWidth;

            double needed({
              required bool hint,
              required bool missingFull,
              required bool missingOnlyText,
              required double slot,
              required double gap,
            }) {
              final widths = <double>[
                if (hint) hintWidth,
                if (showMissing && missingFull) missingFullWidth,
                if (showMissing && missingOnlyText) missingTextWidth,
                ...List<double>.filled(
                  iconCount + 1, // the 「更多」 button is always here
                  slot,
                ),
              ];
              return widths.reduce((a, b) => a + b) + gap * (widths.length - 1);
            }

            bool fits(double width) => width <= available - _reserve;

            // Retreat order: the hint, then the gaps, then the width of the
            // missing-items button, and only then its place in 「更多」.
            final tier =
                fits(
                  needed(
                    hint: true,
                    missingFull: true,
                    missingOnlyText: false,
                    slot: _extent,
                    gap: _looseGap,
                  ),
                )
                ? 1
                : fits(
                    needed(
                      hint: false,
                      missingFull: true,
                      missingOnlyText: false,
                      slot: _extent,
                      gap: _looseGap,
                    ),
                  )
                ? 2
                : fits(
                    needed(
                      hint: false,
                      missingFull: true,
                      missingOnlyText: false,
                      slot: _extent,
                      gap: _tightGap,
                    ),
                  )
                ? 3
                : fits(
                    needed(
                      hint: false,
                      missingFull: true,
                      missingOnlyText: false,
                      slot: 44,
                      gap: _tightGap,
                    ),
                  )
                ? 4
                : fits(
                    needed(
                      hint: false,
                      missingFull: false,
                      missingOnlyText: true,
                      slot: 44,
                      gap: _tightGap,
                    ),
                  )
                ? 5
                : 6;
            final showHint = tier == 1;
            final missingInMenu = tier == 6;
            final gap = tier >= 5 ? 0.0 : (tier <= 2 ? _looseGap : _tightGap);
            final slot = tier >= 4 ? 44.0 : _extent;

            final trailing = <Widget>[
              if (showMissing && !missingInMenu)
                _missingButton(textOnly: tier >= 5),
              if (onRedownload != null)
                _actionButton(
                  slot: slot,
                  key: const Key('redownload'),
                  badgeKey: const Key('badge_redownload'),
                  label: selectionCount > 0 ? '重新下载选中项' : '重新下载',
                  icon: Icons.refresh,
                  onPressed: () => onRedownload?.call(),
                ),
              if (onDelete != null)
                _actionButton(
                  slot: slot,
                  key: const Key('delete_item'),
                  badgeKey: const Key('badge_delete'),
                  label: selectionCount > 0 ? '删除选中项' : '删除这张',
                  icon: Icons.delete_outline,
                  onPressed: () => onDelete?.call(),
                ),
              if (onShare != null)
                _actionButton(
                  slot: slot,
                  key: const Key('share_item'),
                  badgeKey: const Key('badge_share'),
                  label: selectionCount > 0 ? '分享选中项' : '分享',
                  icon: Icons.share,
                  onPressed: () => onShare?.call(),
                ),
              _moreButton(missingInMenu: missingInMenu),
            ];

            return Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                if (showHint)
                  Expanded(
                    child: Text(
                      hintText,
                      key: const Key('browser_hint'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: _hintStyle,
                    ),
                  )
                else
                  const Spacer(),
                for (var i = 0; i < trailing.length; i++) ...[
                  if (i > 0 && gap > 0) SizedBox(width: gap),
                  trailing[i],
                ],
              ],
            );
          },
        ),
      ),
    );
  }

  /// One round icon action, with the number of selected items in a corner badge
  /// once the button speaks for a selection.
  Widget _actionButton({
    required double slot,
    required Key key,
    required Key badgeKey,
    required String label,
    required IconData icon,
    required VoidCallback onPressed,
  }) {
    final button = IconButton(
      key: key,
      tooltip: label,
      onPressed: busy ? null : onPressed,
      iconSize: 20,
      padding: EdgeInsets.zero,
      constraints: BoxConstraints.tightFor(width: slot, height: _extent),
      style: IconButton.styleFrom(
        backgroundColor: Colors.white.withValues(alpha: 0.12),
        foregroundColor: Colors.white,
        shape: const CircleBorder(),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      ),
      icon: Icon(icon, semanticLabel: label),
    );
    if (selectionCount <= 0) return button;
    return SizedBox(
      width: slot,
      height: _extent,
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          Positioned.fill(child: button),
          Positioned(
            top: 2,
            right: 2,
            child: IgnorePointer(
              // Just the number: no plate behind it, so the button underneath
              // stays whole. A shadow keeps it readable over bright pictures.
              child: Container(
                key: badgeKey,
                constraints: const BoxConstraints(minWidth: 16),
                height: 16,
                alignment: Alignment.center,
                child: Text(
                  selectionCount.toString(),
                  maxLines: 1,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 10,
                    fontWeight: FontWeight.bold,
                    shadows: [Shadow(color: Color(0x8A000000), blurRadius: 3)],
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// The one action that keeps its words: an icon cannot say "N items are gone".
  Widget _missingButton({required bool textOnly}) => Tooltip(
    message: '补下缺失的 $missingCount 张',
    child: SizedBox(
      height: _extent,
      child: TextButton.icon(
        key: const Key('redownload_missing'),
        style: TextButton.styleFrom(
          backgroundColor: Colors.white.withValues(alpha: 0.12),
          foregroundColor: Colors.white,
          shape: const StadiumBorder(),
          padding: textOnly
              ? const EdgeInsets.symmetric(horizontal: 8)
              : _missingPadding,
          minimumSize: Size.zero,
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          alignment: Alignment.center,
        ),
        onPressed: busy ? null : () => onRedownloadMissing?.call(),
        icon: textOnly
            ? null
            : const Icon(Icons.cloud_download_outlined, size: 16),
        label: Text(
          '补下缺失($missingCount)',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: _missingStyle,
        ),
      ),
    ),
  );

  Widget _moreButton({
    required bool missingInMenu,
  }) => PopupMenuButton<_BrowserMoreAction>(
    key: const Key('browser_more'),
    tooltip: '更多操作',
    padding: EdgeInsets.zero,
    color: const Color(0xFF232323),
    // The menu hugs its entries: no 112 dp minimum width and no wide margin on
    // the right of the words.
    constraints: const BoxConstraints(minWidth: 0, maxWidth: 220),
    menuPadding: const EdgeInsets.symmetric(vertical: 4),
    onSelected: (action) {
      switch (action) {
        case _BrowserMoreAction.openOriginal:
          onOpenOriginal?.call();
        case _BrowserMoreAction.redownloadMissing:
          onRedownloadMissing?.call();
        case _BrowserMoreAction.backupPost:
          onBackupPost?.call();
        case _BrowserMoreAction.rebackupMissing:
          onRebackupMissing?.call();
        case _BrowserMoreAction.freeSpace:
          onFreeCurrentItem?.call();
      }
    },
    itemBuilder: (context) => [
      if (onOpenOriginal != null)
        _menuItem(_BrowserMoreAction.openOriginal, Icons.open_in_new, '打开原帖'),
      if (onBackupPost != null || driveBackupState != null)
        PopupMenuItem<_BrowserMoreAction>(
          enabled: false,
          height: 36,
          padding: const EdgeInsets.only(left: 12, right: 12),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.cloud_outlined,
                size: 16,
                color:
                    (driveBackupState == null ||
                        !DriveBackupBadge.isVisibleState(driveBackupState!))
                    ? Colors.white70
                    : DriveBackupBadge.colorFor(
                        driveBackupState!,
                        context,
                        onDark: true,
                      ),
              ),
              const SizedBox(width: 8),
              Text(
                '云备份：${DriveBackupBadge.labelFor(driveBackupState ?? DriveBackupState.none)}',
                style: const TextStyle(fontSize: 12, color: Colors.white70),
              ),
            ],
          ),
        ),
      if (onBackupPost != null &&
          (driveBackupState == null ||
              driveBackupState == DriveBackupState.none ||
              driveBackupState == DriveBackupState.cancelled ||
              driveBackupState == DriveBackupState.skipped ||
              driveBackupState == DriveBackupState.failed))
        _menuItem(
          _BrowserMoreAction.backupPost,
          Icons.cloud_upload_outlined,
          driveBackupState == DriveBackupState.failed ? '重试备份' : '备份此帖',
        ),
      if (onRebackupMissing != null &&
          driveBackupState == DriveBackupState.cloudMissing)
        _menuItem(
          _BrowserMoreAction.rebackupMissing,
          Icons.cloud_sync_outlined,
          '重新备份',
        ),
      if (onFreeCurrentItem != null)
        _menuItem(
          _BrowserMoreAction.freeSpace,
          Icons.cleaning_services_outlined,
          '释放此文件',
        ),
      if (missingInMenu && missingCount > 0 && onRedownloadMissing != null)
        _menuItem(
          _BrowserMoreAction.redownloadMissing,
          Icons.cloud_download_outlined,
          '补下缺失($missingCount)',
        ),
    ],
    // A bare vertical ellipsis: the disc behind the icon goes, like the one
    // behind every other icon on the bar.
    child: SizedBox(
      width: _extent / 2,
      height: _extent,
      child: Stack(
        alignment: Alignment.center,
        children: [
          const Icon(
            Icons.more_vert,
            size: 20,
            color: Colors.white,
            semanticLabel: '更多操作',
          ),
          if (missingInMenu && missingCount > 0)
            Positioned(
              top: 6,
              right: 6,
              child: Container(
                width: 8,
                height: 8,
                decoration: const BoxDecoration(
                  color: Color(0xFFFF2442),
                  shape: BoxShape.circle,
                ),
              ),
            ),
        ],
      ),
    ),
  );

  PopupMenuItem<_BrowserMoreAction> _menuItem(
    _BrowserMoreAction value,
    IconData icon,
    String label,
  ) => PopupMenuItem<_BrowserMoreAction>(
    value: value,
    height: 44,
    padding: const EdgeInsets.only(left: 12, right: 12),
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, size: 18, semanticLabel: label),
        const SizedBox(width: 8),
        Text(label, style: const TextStyle(fontSize: 13)),
      ],
    ),
  );

  /// The remote preview's bar keeps one button: 保存, carrying how many items it
  /// would download.
  Widget _saveButtonRow() {
    final label = selectionCount > 0 ? '保存 ($selectionCount)' : '保存';
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
      child: SizedBox(
        height: _extent,
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            const Spacer(),
            SizedBox(
              height: _extent,
              child: Tooltip(
                message: '保存',
                child: FilledButton.icon(
                  key: const Key('browser_primary_action'),
                  style: FilledButton.styleFrom(
                    backgroundColor: const Color(0xFFFF2442),
                    foregroundColor: Colors.white,
                    minimumSize: Size.zero,
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    shape: const StadiumBorder(),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    alignment: Alignment.center,
                  ),
                  onPressed: busy || selectionCount == 0 ? null : onSave,
                  icon: const Icon(Icons.download, size: 18),
                  label: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: _saveStyle,
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Top hint shown when the album has no read permission: local originals
/// can't be shown until access is granted. Self-hides when access is granted.
class _GalleryPermissionHint extends StatelessWidget {
  const _GalleryPermissionHint();

  @override
  Widget build(BuildContext context) {
    final locator = GalleryLocatorService.instance;
    return ListenableBuilder(
      listenable: locator,
      builder: (context, _) {
        if (locator.hasAccess) return const SizedBox.shrink();
        return Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
          decoration: BoxDecoration(
            color: Colors.white.withValues(alpha: 0.92),
            borderRadius: BorderRadius.circular(12),
          ),
          child: Row(
            children: [
              const Icon(Icons.photo_outlined, size: 20, color: Colors.black87),
              const SizedBox(width: 8),
              const Expanded(
                child: Text(
                  '授权相册访问后可显示本地原图',
                  style: TextStyle(color: Colors.black87, fontSize: 13),
                ),
              ),
              TextButton(
                onPressed: () => locator.requestPermission(),
                child: const Text('授权'),
              ),
            ],
          ),
        );
      },
    );
  }
}

class _ThumbnailImage extends StatelessWidget {
  const _ThumbnailImage({
    super.key,
    required this.item,
    required this.platform,
    this.fullScreen = false,
  });
  final GalleryBrowserItem item;
  final String platform;

  /// The whole cover on black, behind a loading video, not a cropped tile.
  final bool fullScreen;

  @override
  Widget build(BuildContext context) {
    final fit = fullScreen ? BoxFit.contain : BoxFit.cover;
    final Widget placeholder = fullScreen
        ? const ColoredBox(color: Colors.black)
        : Container(
      color: Colors.grey.shade800,
      child: Icon(
        item.type == 'video' ? Icons.videocam_outlined : Icons.photo_outlined,
        size: 18,
        color: Colors.white54,
      ),
    );
    if (item.missing || item.status == FileStatus.notFound) {
      return placeholder;
    }
    if (item.asset == null && item.cloudDriveFileId != null) {
      return CloudThumbnail(
        assetId: item.cloudAssetId!,
        driveFileId: item.cloudDriveFileId!,
        fit: fit,
        placeholder: placeholder,
      );
    }
    final media = item.toMediaItem();
    final shown = fullScreen
        ? CdnImage.lastShown(
            CdnImage(media, platform: platform, cacheWidth: 1080),
          )
        : null;
    Widget cover = CoverImage(
      item: media,
      platform: (platform),
      fit: fit,
      cacheWidth: fullScreen ? 1080 : 400,
      placeholder: shown == null ? placeholder : const SizedBox.shrink(),
      errorPlaceholder: shown == null ? placeholder : const SizedBox.shrink(),
    );
    if (shown != null) {
      // The grid's own picture is there at once, and stays if the sharper one
      // cannot be loaded.
      cover = Stack(
        fit: StackFit.expand,
        children: [
          Image(
            image: shown,
            fit: fit,
            gaplessPlayback: true,
            errorBuilder: (_, _, _) => const SizedBox.shrink(),
          ),
          cover,
        ],
      );
    }
    if (item.asset != null) {
      return VerifiedAssetImage(
        item.asset!,
        fallback: cover,
        isOriginal: false,
        thumbnailSize: LocalThumbnailTiers.small,
        fit: fit,
      );
    }
    return cover;
  }
}

typedef GalleryNetworkPreview = Future<VideoPlayerController> Function(
  String url,
  String platform, {
  MediaItem? item,
});
final GalleryNetworkPreview _defaultGalleryNetworkPreview =
    networkPreviewController;
@visibleForTesting
GalleryNetworkPreview galleryNetworkPreview = _defaultGalleryNetworkPreview;

typedef GalleryPreviewLoader = Future<VideoPlayerController> Function(
  String url,
  String platform, {
  MediaItem? item,
  PreviewTransfer? transfer,
  PreviewAsk? ask,
  void Function(PreviewTransferProgress)? onProgress,
});

/// The policy-checked loader with its progress and network questions.
GalleryPreviewLoader _previewLoader = networkPreviewController;

/// The online player. The loader above is used only where it cannot work.
PreviewStreamOpener _previewStream = openPreviewStream;

@visibleForTesting
GalleryPreviewLoader get galleryPreviewLoader => _previewLoader;

/// Replacing the loader makes a test about downloads: it also takes the online
/// player away, until [galleryPreviewStream] is set. The viewer itself never
/// looks at what has been replaced.
@visibleForTesting
set galleryPreviewLoader(GalleryPreviewLoader loader) {
  _previewLoader = loader;
  _previewStream = identical(loader, networkPreviewController)
      ? openPreviewStream
      : noPreviewStream;
}

@visibleForTesting
PreviewStreamOpener get galleryPreviewStream => _previewStream;

@visibleForTesting
set galleryPreviewStream(PreviewStreamOpener opener) => _previewStream = opener;

const _downloadToPlay = '下载到本机后可播放';

class _BrowserItemView extends StatefulWidget {
  const _BrowserItemView({
    super.key,
    required this.item,
    required this.playOnLoad,
    required this.platform,
    this.onZoomChanged,
    this.onRedownload,
    this.onToggleSelect,
    this.onRecover,
    this.onCheckDeletedSource,
    this.onRedownloadDeleted,

    /// The viewer is in multi-select mode: a short tap on the picture toggles
    /// selection instead of playback controls (a real life photo's long press
    /// still plays the motion clip).
    this.selectionMode = false,

    /// This page is the one in view. Only that page prepares a live photo's
    /// motion clip, so the viewer never loads two clips at once (v1.11 build
    /// 57).
    this.isCurrentPage = true,
    this.pageDistance = 0,
    this.hasThumbStrip = false,
    this.hdEntry,
    this.hdLoading = false,
    this.hdFailed = false,
    this.onRetryHd,
    this.loadDriveOriginalOverride,
    this.cancelDriveOriginalOverride,
    this.onCloudInteractionStarted,
    this.onCloudWaitingWifiChanged,
    this.onRegisterManualOriginalLoader,
    this.onCloudOriginalLoaded,
  });

  final GalleryBrowserItem item;
  final String platform;
  final bool playOnLoad;
  final ValueChanged<bool>? onZoomChanged;
  final Future<void> Function()? onRedownload;
  final VoidCallback? onToggleSelect;
  final Future<void> Function()? onRecover;
  final Future<String?> Function()? onCheckDeletedSource;
  final Future<void> Function()? onRedownloadDeleted;
  final bool selectionMode;
  final bool isCurrentPage;
  final int pageDistance;
  final bool hasThumbStrip;
  final PreviewHdEntry? hdEntry;
  final bool hdLoading;
  final bool hdFailed;
  final VoidCallback? onRetryHd;
  final Future<DriveOriginalResult> Function({
    required String assetId,
    required String driveFileId,
    bool allowMobile,
  })?
  loadDriveOriginalOverride;
  final Future<void> Function(String driveFileId)? cancelDriveOriginalOverride;
  final VoidCallback? onCloudInteractionStarted;
  final void Function(String driveFileId, int? expectedBytes)?
  onCloudWaitingWifiChanged;
  final void Function(String driveFileId, VoidCallback? loader)?
  onRegisterManualOriginalLoader;
  final void Function(String path, int bytes)? onCloudOriginalLoaded;

  @override
  State<_BrowserItemView> createState() => _BrowserItemViewState();
}

class _BrowserItemViewState extends State<_BrowserItemView>
    with WidgetsBindingObserver {
  VideoPlayerController? _videoController;
  bool _isPlaying = false;
  bool _isLiveHolding = false;
  bool _deletedBusy = false;
  bool _deletedSawQueueActive = false;
  String? _deletedSourceReason;
  bool _checkingDeletedSource = false;
  bool _redownloading = false;
  bool _isNotFound = false;
  String? _error;
  late bool _playOnLoad = widget.playOnLoad;
  PreviewTransfer? _transfer;
  int _generation = 0;
  bool _videoLoading = false;

  /// Leaving the page stops its download and frees its player.
  void _leaveVideo() {
    _generation++;
    _transfer?.cancel();
    _transfer = null;
    _videoLoading = false;
    _playOnLoad = false;
    _transferProgress = null;
    _error = null;
    _canRetryVideo = false;
    _idle = null;
    _resumeAt = Duration.zero;
    _hold = null;
    final answer = _holdAnswer;
    _holdAnswer = null;
    answer?.completeError(const PreviewCancelled());
    _consent.dismiss();
    final controller = _videoController;
    _videoController = null;
    controller?.removeListener(_onVideoValue);
    unawaited(controller?.dispose());
    // Still waiting for its first picture.
    final stream = _stream;
    _stream = null;
    if (!identical(stream, controller)) unawaited(stream?.dispose());
  }

  StreamPreviewController? _stream;

  /// Nothing is loaded until a tap: true on mobile data.
  bool? _idle;

  /// Where a player that was given back goes on.
  Duration _resumeAt = Duration.zero;
  bool _resumeMuted = false;

  Future<void> _awaitTap(int generation, {required bool metered}) {
    if (!mounted || generation != _generation) {
      return Future.error(const PreviewCancelled());
    }
    final answer = _holdAnswer = Completer<void>();
    _consent.dismiss();
    setState(() {
      _hold = null;
      _idle = metered;
    });
    return answer.future;
  }

  void _tapIdle() {
    if (_idle == null) return;
    _idle = null;
    _playOnLoad = true;
    _goOn();
  }

  /// Memory pressure or five minutes in the background took the player.
  void _streamReleased(int generation) {
    if (!mounted || generation != _generation) return;
    final controller = _videoController;
    final position = controller?.value.position ?? _resumeAt;
    final muted = controller?.value.volume == 0;
    _leaveVideo();
    _resumeAt = position;
    _resumeMuted = muted;
    _awaitTap(_generation, metered: false).then((_) => _initVideo()).ignore();
  }

  Future<VideoPlayerController> _networkVideo(
    int generation,
    String url,
    MediaItem item,
  ) async {
    if (!identical(galleryNetworkPreview, _defaultGalleryNetworkPreview)) {
      return galleryNetworkPreview(url, widget.platform, item: item);
    }
    bool current() =>
        mounted && generation == _generation && widget.isCurrentPage;
    // A video nobody asked for may read ahead, but is never loaded whole.
    var needsTap = false;
    late final StreamPreviewController stream;
    var opened = false;
    try {
      stream = await _previewStream(
        url,
        widget.platform,
        item: item,
        load: _playOnLoad,
        position: _resumeAt,
        muted: _resumeMuted,
        ask: (hold) => _awaitConsent(generation, hold),
        onIdle: (metered) {
          // Asked for while it was only reading ahead.
          if (_playOnLoad && !_background) return stream.load();
          _awaitTap(
            generation,
            metered: metered,
          ).then((_) => stream.load()).ignore();
        },
        onProceed: () {
          if (!current()) return;
          _consent.dismiss();
          setState(() {
            _hold = null;
            _idle = null;
          });
        },
        onReleased: () => _streamReleased(generation),
      );
      opened = true;
      if (!current()) throw const PreviewCancelled();
      _stream = stream;
      await stream.initialize();
      return stream;
    } on PreviewStreamUnavailable catch (error) {
      needsTap = error.needsCookie;
    } on PreviewStreamFailure catch (error) {
      if (opened) await stream.dispose();
      if (!current()) throw const PreviewCancelled();
      _stream = null;
      needsTap = true;
      unawaited(
        DevLog.write(
          'PreviewPlayer',
          'event=fallback from=stream to=download reason=${error.reason}',
        ),
      );
    } on PreviewCancelled {
      if (opened) await stream.dispose();
      rethrow;
    }
    if (!_playOnLoad) {
      final metered = (await NetworkStatus.instance.query()).metered != null;
      if (!_playOnLoad && (metered || (needsTap && !widget.item.isGif))) {
        await _awaitTap(generation, metered: metered);
      }
    }
    return _previewLoader(
      url,
      widget.platform,
      item: item,
      transfer: _transfer = PreviewTransfer(),
      ask: (hold) => _awaitConsent(generation, hold),
      onProgress: (progress) {
        if (current()) setState(() => _transferProgress = progress);
      },
    );
  }

  bool _canRetryVideo = false;
  PreviewTransferProgress? _transferProgress;

  /// The download waits for the user: mobile data, or a lost connection.
  PreviewHold? _hold;
  Completer<void>? _holdAnswer;
  final _consent = MeteredPreviewConsent();
  bool _background = false;

  Future<void> _awaitConsent(int generation, PreviewHold hold) {
    if (!mounted || generation != _generation || !widget.isCurrentPage) {
      return Future.error(const PreviewCancelled());
    }
    final answer = _holdAnswer = Completer<void>();
    setState(() => _hold = hold);
    // Swiping to a video is not a request to spend data on it: the question
    // waits for a tap. Playing, or a download cut short, asks at once.
    if (hold.metered &&
        (_playOnLoad || hold.receivedBytes > 0 || _videoController != null)) {
      unawaited(_askConsent());
    }
    return answer.future;
  }

  Future<void> _continueHold() async {
    final hold = _hold;
    if (hold == null) return;
    // Wi-Fi may have come back while the page was waiting.
    final free =
        !hold.metered || (await NetworkStatus.instance.query()).metered == null;
    if (!mounted || !identical(hold, _hold)) return;
    if (free) {
      _goOn();
    } else {
      await _askConsent();
    }
  }

  Future<void> _askConsent() async {
    final hold = _hold;
    if (hold == null || _background) return;
    final accepted = await _consent.ask(context, hold);
    if (!accepted || !mounted || !identical(hold, _hold)) return;
    // "仅本次播放" is a request to play.
    if (!widget.item.isGif) _playOnLoad = true;
    _goOn();
  }

  void _goOn() {
    final answer = _holdAnswer;
    _holdAnswer = null;
    setState(() => _hold = null);
    answer?.complete();
  }

  /// A motion clip prepared while this page rested (v1.11 build 57).
  LiveMotion? _liveClip;

  /// The clip being prepared right now; shared by the dwell timer and a press
  /// that arrives before it finished.
  Future<LiveMotion?>? _liveClipLoad;

  /// The clip on screen during a press.
  LiveMotion? _livePlaying;

  Timer? _livePreloadTimer;

  /// A pressed clip is still being prepared: the LIVE badge says so.
  bool _liveLoading = false;

  /// The clip has a picture: until then the still stays under it.
  bool _liveShown = false;
  final _livePress = Stopwatch();

  /// One line for every stage of a press. Fixed tokens only.
  void _logLive(String event, [String details = '']) {
    final item = widget.item;
    final source = item.liveVideoAsset != null ? 'local' : 'preview';
    unawaited(
      DevLog.write(
        'PreviewPlayer',
        'event=$event source=$source '
            'post=${DevLog.shortHash(item.cachePostId ?? '-')} '
            'index=${item.index} elapsedMs=${_livePress.elapsedMilliseconds}'
            '${details.isEmpty ? '' : ' $details'}',
      ),
    );
  }

  /// Invalidates a prepared clip when the page is left: whatever the load
  /// returns afterwards is released instead of kept.
  int _liveClipGeneration = 0;

  /// The live photo's still, measured from the page opening (v1.11 batch 3).
  late final ViewerImageProbe _trace = ViewerImageProbe(
    index: widget.item.index,
    source: widget.item.asset != null ? 'local' : 'remote',
  );

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (widget.item.cloudDriveFileId == null &&
        widget.item.status != FileStatus.deleted &&
        (widget.item.status == FileStatus.notFound ||
            (widget.item.asset == null &&
                !widget.item.url.startsWith('http')))) {
      _isNotFound = true;
      if (!widget.item.missing) {
        _logViewerNotLocal(
          postId: widget.item.cachePostId ?? '-',
          index: widget.item.index,
          reason: 'item_status_not_found',
          by: widget.item.locateBy,
          hasMediaId: widget.item.mediaId?.isNotEmpty == true,
          uriScheme: _viewerUriScheme(widget.item.videoUrl ?? widget.item.url),
          type: widget.item.type,
          typeSource: widget.item.typeSource,
          rowVer: widget.item.rowVer,
        );
      }
    } else if (widget.item.asset != null) {
      _checkAssetExistence();
    }

    if (widget.item.status == FileStatus.found ||
        widget.item.url.startsWith('http')) {
      if (widget.isCurrentPage && (widget.item.isGif || widget.item.type == 'video') &&
          (!widget.item.localPlaybackOnly || widget.item.asset != null)) {
        _initVideo();
      }
    }
    _scheduleLivePreload();
  }

  Future<void> _checkAssetExistence() async {
    final a = widget.item.asset;
    if (a != null) {
      try {
        final exists = await GalleryLocatorService.instance.isPresent(a.id);
        if (!exists && mounted) {
          _logViewerNotLocal(
            postId: widget.item.cachePostId ?? '-',
            index: widget.item.index,
            reason: 'asset_not_present',
            by: widget.item.locateBy,
            hasMediaId: widget.item.mediaId?.isNotEmpty == true,
            uriScheme: _viewerUriScheme(
              widget.item.videoUrl ?? widget.item.url,
            ),
            type: widget.item.type,
            typeSource: widget.item.typeSource,
            rowVer: widget.item.rowVer,
            rowMediaId: widget.item.mediaId,
          );
          setState(() => _isNotFound = true);
        }
      } catch (_) {}
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    if (widget.item.type == 'live') _trace.dispose();
    _livePreloadTimer?.cancel();
    _liveClipGeneration++;
    _liveTransfer?.cancel();
    unawaited(_liveStream?.dispose());
    // Leaving the page releases whatever was prepared for it: a clip is only
    // ever kept for the photo in view (v1.11 build 57).
    final prepared = _liveClip;
    final playing = _livePlaying;
    _liveClip = null;
    _livePlaying = null;
    if (prepared != null) unawaited(prepared.dispose());
    if (playing != null) unawaited(playing.dispose());
    _leaveVideo();
    super.dispose();
  }

  @override
  void didUpdateWidget(covariant _BrowserItemView oldWidget) {
    super.didUpdateWidget(oldWidget);
    final replaced =
        oldWidget.item.index != widget.item.index ||
        oldWidget.item.asset?.id != widget.item.asset?.id;
    if (replaced || oldWidget.isCurrentPage != widget.isCurrentPage) {
      _leaveVideo();
      final it = widget.item;
      if (widget.isCurrentPage && (it.isGif || it.type == 'video') &&
          (it.status == FileStatus.found || it.url.startsWith('http')) &&
          (!it.localPlaybackOnly || it.asset != null)) {
        unawaited(_initVideo());
      }
      _dropLiveClip();
      _scheduleLivePreload();
    }
  }

  /// Whether this live photo's clip has to be fetched (a remote preview): a
  /// local pair comes from the album and needs no preparation.
  bool _needsRemoteLiveClip(GalleryBrowserItem item) =>
      item.type == 'live' &&
      !item.localPlaybackOnly &&
      item.liveVideoAsset == null &&
      (item.videoUrl?.startsWith('http') ?? false);

  /// Prepare the motion clip after the page has rested for
  /// [kLiveMotionPreloadDelay]. Only the page in view does this, and a press
  /// takes over whatever was already prepared.
  void _scheduleLivePreload() {
    _livePreloadTimer?.cancel();
    if (!widget.isCurrentPage || !_needsRemoteLiveClip(widget.item)) {
      return;
    }
    if (_liveClip != null) return;
    _livePreloadTimer = Timer(kLiveMotionPreloadDelay, () {
      if (!mounted || _isLiveHolding || !widget.isCurrentPage) return;
      unawaited(_ensureLiveClip());
    });
  }

  /// Drop the prepared clip (the page is no longer in view). A load still in
  /// flight releases its clip when it arrives.
  void _dropLiveClip() {
    _livePreloadTimer?.cancel();
    _livePreloadTimer = null;
    _liveClipGeneration++;
    _liveTransfer?.cancel();
    _liveTransfer = null;
    unawaited(_liveStream?.dispose());
    _liveClipLoad = null;
    final prepared = _liveClip;
    _liveClip = null;
    if (prepared != null) unawaited(prepared.dispose());
  }

  /// The clip of this live photo: the prepared one when it is ready, otherwise
  /// the load in flight, otherwise a new load.
  Future<LiveMotion?> _ensureLiveClip() {
    final prepared = _liveClip;
    if (prepared != null) return Future<LiveMotion?>.value(prepared);
    return _liveClipLoad ??= _loadLiveClip().whenComplete(() {
      _liveClipLoad = null;
    });
  }

  Future<LiveMotion?> _loadLiveClip() async {
    final generation = _liveClipGeneration;
    LiveMotion? clip;
    try {
      final loader = liveMotionLoaderForTesting;
      clip = loader != null
          ? await loader(widget.item, widget.platform)
          : await _prepareLiveClip(widget.item);
    } on PreviewDeclined {
      return null;
    } on PreviewCancelled {
      return null;
    } catch (error) {
      // A clip that cannot be prepared leaves the long press to the still, as
      // before: nothing is reported as a download failure here.
      unawaited(
        DevLog.write(
          'PreviewPlayer',
          'event=live_preload_failed '
              'source=${widget.item.asset == null ? 'network' : 'local'} '
              'type=${playbackFailureType(error)}',
        ),
      );
      return null;
    }
    if (!mounted ||
        generation != _liveClipGeneration ||
        !widget.isCurrentPage) {
      await clip.dispose();
      return null;
    }
    _liveClip = clip;
    return clip;
  }

  /// Production loader: the album clip of a local live photo, otherwise the
  /// remote clip fetched through the request policy.
  Future<LiveMotion> _prepareLiveClip(GalleryBrowserItem item) async {
    final asset = item.liveVideoAsset;
    if (asset != null) {
      final file = await asset.file;
      if (file != null && await file.exists()) {
        final controller = VideoPlayerController.file(file);
        await controller.initialize();
        return PlayerLiveMotion(controller);
      }
    }
    final videoUrl = item.videoUrl;
    if (item.localPlaybackOnly || videoUrl == null || videoUrl.isEmpty) {
      throw const FileSystemException('LIVE_CLIP_MISSING');
    }
    final controller = await _createPlayerController(videoUrl);
    await controller.initialize();
    return PlayerLiveMotion(controller);
  }

  /// Keep the play/pause icons and the controls bar in sync with the player,
  /// whatever triggered the change (tap, video end, app pause...).
  void _attachVideoListener(VideoPlayerController controller) {
    _lastPosition = controller.value.position;
    controller.addListener(_onVideoValue);
  }

  Duration _lastPosition = Duration.zero;

  void _onVideoValue() {
    final c = _videoController;
    if (c == null || !mounted) return;
    if (c.value.hasError) {
      if (c is StreamPreviewController) {
        final error = c.value.errorDescription;
        unawaited(
          DevLog.write(
            'PreviewPlayer',
            'event=failed source=stream item_kind=${widget.item.type} type=$error',
          ),
        );
        final position = _lastPosition;
        _leaveVideo();
        _resumeAt = position;
        _playOnLoad = true;
        setState(() {
          _canRetryVideo = true;
          _error = previewPlaybackError(widget.platform);
        });
        return;
      }
      if (_error == null) {
        unawaited(
          DevLog.write(
            'PreviewPlayer',
            'event=failed source=local item_kind=${widget.item.type} '
                'type=player_state',
          ),
        );
      }
      setState(() => _error = previewPlaybackError(widget.platform));
      return;
    }
    _lastPosition = c.value.position;
    if (c.value.isPlaying != _isPlaying) {
      setState(() => _isPlaying = c.value.isPlaying);
    }
  }

  Future<void> _initVideo({bool retried = false}) async {
    if (_videoLoading || _videoController != null) return;
    final generation = ++_generation;
    bool current() => mounted && generation == _generation && widget.isCurrentPage;
    _videoLoading = true;
    if (_error != null) {
      setState(() {
        _error = null;
        _canRetryVideo = false;
        _transferProgress = null;
      });
    }
    final it = widget.item;
    var networkAttempt = false;
    VideoPlayerController? loadingController;
    try {
      VideoPlayerController controller;
      // A still can never be played as a video. The row's asset must be a
      // movie: when an older file of the same album sequence answered the
      // lookup, never hand it to the decoder. Only new post previews
      // may fetch a platform video when the local movie is unavailable.
      final playableAsset =
          it.asset != null &&
              (it.type == 'image' || it.asset!.type == AssetType.video)
          ? it.asset
          : null;
      final file = await playableAsset?.file;
      if (!current()) return;
      if (file != null && await file.exists()) {
        controller = VideoPlayerController.file(file);
      } else {
        if (it.localPlaybackOnly) {
          throw const FileSystemException('LOCAL_VIDEO_MISSING');
        }
        final targetUrl = it.videoUrl ?? it.url;
        networkAttempt = true;
        final item = it.toMediaItem();
        controller = await _networkVideo(generation, targetUrl, item);
      }

      loadingController = controller;
      if (!current()) {
        await controller.dispose();
        return;
      }
      final streamed = controller is StreamPreviewController;
      final source = streamed ? 'stream' : 'preview_file';
      if (networkAttempt) {
        unawaited(DevLog.write('PreviewPlayer', 'event=prepare source=$source'));
      }
      await controller.initialize();
      if (!current()) {
        await controller.dispose();
        return;
      }

      if (it.isGif) {
        await controller.setLooping(true);
        await controller.setVolume(0);
        if (!_background || !streamed) await controller.play();
        _isPlaying = true;
      } else if (_playOnLoad && ModalRoute.of(context)?.isCurrent != false) {
        await controller.play();
      } else {
        await controller.pause();
      }
      if (!current()) {
        await controller.dispose();
        return;
      }
      _isPlaying = controller.value.isPlaying;
      setState(() => _videoController = controller);
      _attachVideoListener(controller);
      if (networkAttempt) {
        unawaited(
          DevLog.write(
            'PreviewPlayer',
            'event=ready source=$source playing=$_isPlaying',
          ),
        );
      }
    } catch (e) {
      if (loadingController != null && loadingController != _videoController) {
        try {
          await loadingController.dispose();
        } catch (_) {}
      }
      if (!current()) return;
      final hasMediaId = it.mediaId != null && it.mediaId!.isNotEmpty;
      final hasUri = (it.videoUrl ?? it.url).isNotEmpty;
      unawaited(
        DevLog.write(
          'HIST',
          'viewer_play_fail post=${DevLog.shortHash(it.cachePostId ?? '-')} '
              'mediaId=${hasMediaId ? 'present' : 'absent'} '
              'uri=${hasUri ? 'present' : 'absent'} '
              'reason=${playbackFailureType(e)}',
        ),
      );
      if (!retried && hasMediaId) {
        try {
          final refreshed = await GalleryLocatorService.instance
              .getAssetByIdAsync(it.mediaId);
          final f = (refreshed != null && refreshed.type == AssetType.video)
              ? await refreshed.file
              : null;
          if (f != null && await f.exists()) {
            final retryController = VideoPlayerController.file(f);
            await retryController.initialize();
            if (!current()) {
              await retryController.dispose();
              return;
            }
            if (it.isGif) {
              await retryController.setLooping(true);
              await retryController.setVolume(0);
              await retryController.play();
              _isPlaying = true;
            } else {
              await retryController.pause();
              _isPlaying = false;
            }
            setState(() => _videoController = retryController);
            _attachVideoListener(retryController);
            return;
          }
        } catch (_) {}
      }
      unawaited(
        DevLog.write(
          'PreviewPlayer',
          'event=failed source=${it.asset == null ? 'network' : 'local'} '
              'asset_kind=${it.asset == null ? '-' : (it.asset!.type == AssetType.image ? 'image' : 'video')} '
              'item_kind=${it.type} type=${playbackFailureType(e)}',
        ),
      );
      if (current()) {
        setState(() {
          if (it.localPlaybackOnly && e is FileSystemException) {
            _isNotFound = true;
          } else {
            _canRetryVideo = networkAttempt && e is! MediaPolicyException;
            _error = _canRetryVideo
                ? largePreviewFailureMessage
                : previewFailureMessage(e, widget.platform);
          }
        });
      }
    } finally {
      if (current()) {
        _transfer = null;
        _videoLoading = false;
      }
    }
  }

  /// Playback stopped in the middle: the last picture stays under the question.
  Widget _heldVideo(Widget picture) => Stack(
    fit: StackFit.expand,
    children: [
      picture,
      const ColoredBox(color: Colors.black54),
      MeteredPreviewHold(hold: _hold!, onContinue: _continueHold),
    ],
  );

  Widget _videoPending() {
    final error = _error;
    final item = widget.item;
    // Exactly the rule of the grid: whatever has a thumbnail there has a cover
    // here, whichever field its parser declared it in.
    final cover =
        item.asset != null ||
        (item.thumbnailUrl?.isNotEmpty ?? false) ||
        urlsFor(item.toMediaItem()).any((url) => url.isNotEmpty);
    final hold = _hold;
    final idle = _idle;
    return Stack(
      fit: StackFit.expand,
      children: [
        if (cover) ...[
          _ThumbnailImage(
            key: const Key('viewer_video_cover'),
            item: item,
            platform: widget.platform,
            fullScreen: true,
          ),
          const ColoredBox(color: Colors.black54),
        ] else
          const ColoredBox(color: Colors.black),
        if (hold != null)
          MeteredPreviewHold(hold: hold, onContinue: _continueHold)
        else if (idle == true)
          MeteredPreviewHold(
            hold: const PreviewHold(metered: true, receivedBytes: 0),
            onContinue: _tapIdle,
          )
        else if (idle == false)
          Center(
            child: IconButton(
              tooltip: '播放',
              iconSize: 56,
              color: Colors.white,
              icon: const Icon(Icons.play_circle_outline),
              onPressed: _tapIdle,
            ),
          )
        else
          PreviewVideoLoadStatus(
            progress: _transferProgress,
            error: error == null || _canRetryVideo ? error : '播放失败：$error',
            onRetry: _canRetryVideo ? () => _initVideo() : null,
          ),
        if (hold == null &&
            idle == null &&
            error == null &&
            item.type == 'video' && !item.isGif)
          Align(
            alignment: const Alignment(0, .48),
            child: IconButton(
              tooltip: _playOnLoad ? '取消自动播放' : '加载后播放',
              color: Colors.white,
              icon: Icon(_playOnLoad ? Icons.pause : Icons.play_arrow),
              onPressed: () {
                setState(() => _playOnLoad = !_playOnLoad);
                if (_playOnLoad) _stream?.load();
              },
            ),
          ),
      ],
    );
  }

  /// A long press on a live photo plays its motion clip (v1.11 batch 3).
  ///
  /// Build 57: the clip is normally already prepared (the page rested for
  /// [kLiveMotionPreloadDelay]), so the press plays at once. If it is not ready
  /// yet, the LIVE badge shows a spinner and playback starts the moment the clip
  /// arrives — still while the finger is down; releasing cancels.
  Future<void> _startLiveMotion() async {
    if (_isLiveHolding ||
        (widget.item.localPlaybackOnly && widget.item.liveVideoAsset == null)) {
      return;
    }
    _livePreloadTimer?.cancel();
    _livePreloadTimer = null;
    final prepared = _liveClip;
    _liveClip = null;
    setState(() {
      _isLiveHolding = true;
      _liveLoading = prepared == null;
      _liveShown = false;
    });
    _livePress
      ..reset()
      ..start();
    _logLive('live_press', 'prepared=${prepared != null}');
    liveMotionStartsForTesting++;

    final clip = prepared ?? await _ensureLiveClip();
    if (!mounted) {
      if (clip != null) unawaited(clip.dispose());
      return;
    }
    if (clip == null) {
      _logLive('live_unavailable');
      if (widget.item.localPlaybackOnly) {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(
          const SnackBar(content: Text(_downloadToPlay)),
        );
      }
      setState(() {
        _isLiveHolding = false;
        _liveLoading = false;
      });
      return;
    }
    if (!_isLiveHolding) {
      // Released while it was still being prepared: keep the clip ready for the
      // next press instead of throwing the work away.
      _logLive('live_ready', 'released=true');
      _liveClip = clip;
      setState(() => _liveLoading = false);
      return;
    }
    setState(() {
      _livePlaying = clip;
      _liveLoading = !clip.ready;
    });
    _logLive('live_ready', 'released=false ratio=${clip.aspectRatio.toStringAsFixed(3)}');
    try {
      await clip.play();
    } catch (error) {
      _logLive('live_failed', 'type=${playbackFailureType(error)}');
      if (mounted && identical(_livePlaying, clip)) await _stopLiveMotion();
      return;
    }
    if (!mounted || !identical(_livePlaying, clip)) return;
    _logLive('live_first_frame');
    setState(() {
      _liveLoading = false;
      _liveShown = true;
    });
  }

  Future<VideoPlayerController> _createPlayerController(String target) async {
    if (target.startsWith('http://') || target.startsWith('https://')) {
      final item = widget.item.toMediaItem();
      if (!identical(galleryNetworkPreview, _defaultGalleryNetworkPreview)) {
        return await galleryNetworkPreview(target, widget.platform, item: item);
      }
      final stream = await _streamLiveClip(target, item);
      if (stream != null) return stream;
      // Preparing a clip by downloading it is not worth mobile data.
      if (!_isLiveHolding &&
          (await NetworkStatus.instance.query()).metered != null &&
          !_isLiveHolding) {
        throw const PreviewDeclined();
      }
      final transfer = _liveTransfer = PreviewTransfer();
      try {
        return await _previewLoader(
          target,
          widget.platform,
          item: item,
          transfer: transfer,
          ask: _askLiveConsent,
        );
      } finally {
        if (identical(_liveTransfer, transfer)) _liveTransfer = null;
      }
    } else if (target.startsWith('content://')) {
      return VideoPlayerController.contentUri(Uri.parse(target));
    } else {
      return VideoPlayerController.file(File(target));
    }
  }

  /// The clip's stream, or null when it has to be downloaded.
  Future<StreamPreviewController?> _streamLiveClip(
    String url,
    MediaItem item,
  ) async {
    final generation = _liveClipGeneration;
    late final StreamPreviewController stream;
    var opened = false;
    try {
      stream = await _previewStream(
        url,
        widget.platform,
        item: item,
        load: _isLiveHolding,
        muted: true,
        ask: _askLiveConsent,
        onIdle: (metered) {
          if (_isLiveHolding) {
            stream.load();
          } else if (metered) {
            stream.fail(const PreviewDeclined());
          } else {
            stream.settle();
          }
        },
        onReleased: () {
          if (mounted && generation == _liveClipGeneration) _dropLiveClip();
        },
      );
      opened = true;
      _liveStream = stream;
      if (!mounted || generation != _liveClipGeneration) {
        throw const PreviewCancelled();
      }
      await stream.initialize();
      return stream;
    } on PreviewStreamUnavailable catch (error) {
      if (error.needsCookie && !_isLiveHolding) throw const PreviewDeclined();
      return null;
    } on PreviewStreamFailure catch (error) {
      if (opened) await stream.dispose();
      unawaited(
        DevLog.write(
          'PreviewPlayer',
          'event=fallback from=stream to=download reason=${error.reason}',
        ),
      );
      if (!_isLiveHolding) throw const PreviewDeclined();
      return null;
    } catch (_) {
      if (opened) await stream.dispose();
      rethrow;
    } finally {
      _liveStream = null;
    }
  }

  /// A clip's stream that has no picture yet.
  StreamPreviewController? _liveStream;

  PreviewTransfer? _liveTransfer;

  /// Preparing a clip ahead of a press never uses mobile data. A press asks,
  /// and the clip then waits for the next press, as with cloud playback.
  Future<void> _askLiveConsent(PreviewHold hold) async {
    if (!mounted || !_isLiveHolding || !widget.isCurrentPage || _background) {
      throw const PreviewDeclined();
    }
    _logLive('live_consent', 'metered=${hold.metered}');
    if (!hold.metered || !await _consent.ask(context, hold) || !mounted) {
      if (mounted) _logLive('live_consent_result', 'accepted=false');
      throw const PreviewDeclined();
    }
    _logLive('live_consent_result', 'accepted=true');
    ScaffoldMessenger.maybeOf(
      context,
    )?.showSnackBar(const SnackBar(content: Text('再次长按播放')));
  }

  /// The finger lifted: playback stops and the clip is released, and the page
  /// starts preparing the next one (v1.11 build 57).
  Future<void> _stopLiveMotion() async {
    _livePreloadTimer?.cancel();
    _livePreloadTimer = null;
    if (!_isLiveHolding && !_liveLoading && _livePlaying == null) return;
    final playing = _livePlaying;
    _livePlaying = null;
    _logLive('live_end', 'shown=$_liveShown');
    setState(() {
      _isLiveHolding = false;
      _liveLoading = false;
    });
    if (playing != null) await playing.dispose();
    _scheduleLivePreload();
  }

  @override
  Widget build(BuildContext context) {
    final it = widget.item;
    if (it.isDeleted || it.status == FileStatus.deleted) {
      return Stack(
        fit: StackFit.expand,
        children: [
          if (it.hasPreview || it.cloudDriveFileId != null)
            Opacity(opacity: 0.55, child: _buildItemBody(context, it)),
          Center(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 24),
              child: ListenableBuilder(
                listenable: Listenable.merge([
                  DownloadManager.instance,
                  DriveBackupCoordinator.instance,
                ]),
                builder: (context, _) {
                  final reason = _deletedSourceReason;
                  final waitingWifi = DriveBackupCoordinator.instance
                      .isRestoreWaitingWifi(it.cloudAssetId);
                  final waitingNetwork = DriveBackupCoordinator.instance
                      .isRestoreWaitingNetwork(it.cloudAssetId);
                  final missing = DriveBackupCoordinator.instance
                      .isCloudMissingForAsset(it.cloudAssetId);
                  final canRecover =
                      it.asset != null || (it.canRecover && !missing);
                  final downloading =
                      DriveBackupCoordinator.instance.isRestoringAsset(
                        it.cloudAssetId,
                      ) ||
                      DownloadManager.instance.unfinishedBatches.any(
                        (batch) =>
                            batch.platform == widget.platform &&
                            batch.postId == it.cachePostId &&
                            batch.jobs.any(
                              (job) =>
                                  job.itemIndex == it.index + 1 &&
                                  !job.isTerminal,
                            ),
                      );
                  if (_deletedBusy) {
                    if (downloading) {
                      _deletedSawQueueActive = true;
                    }
                    if (waitingWifi ||
                        waitingNetwork ||
                        missing ||
                        it.asset != null ||
                        it.status == FileStatus.found ||
                        (_deletedSawQueueActive && !downloading)) {
                      WidgetsBinding.instance.addPostFrameCallback((_) {
                        if (mounted) {
                          setState(() {
                            _deletedBusy = false;
                            _deletedSawQueueActive = false;
                          });
                        }
                      });
                    }
                  }
                  final effectiveBusy = _deletedBusy || downloading;
                  final action = canRecover
                      ? widget.onRecover
                      : widget.onRedownloadDeleted;
                  final status = waitingWifi
                      ? '等待 Wi-Fi'
                      : waitingNetwork
                      ? '等待网络'
                      : reason ??
                            (it.asset != null
                                ? '本机有文件'
                                : canRecover
                                ? '云端有备份'
                                : '无法找回');
                  return Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      DecoratedBox(
                        decoration: BoxDecoration(
                          color: Colors.black54,
                          borderRadius: BorderRadius.circular(24),
                        ),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 14,
                            vertical: 8,
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              const Icon(
                                Icons.block,
                                color: Colors.white,
                                size: 18,
                              ),
                              const SizedBox(width: 8),
                              Flexible(
                                child: Text(
                                  '已删除 · $status',
                                  style: const TextStyle(color: Colors.white),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                      if (action != null && reason == null)
                        FilledButton(
                          key: Key('viewer_unhide_${it.itemIndex}'),
                          style: FilledButton.styleFrom(
                            backgroundColor: Colors.white,
                            foregroundColor: Colors.black,
                            disabledBackgroundColor: Colors.white70,
                            disabledForegroundColor: Colors.black54,
                          ),
                          onPressed: effectiveBusy || _checkingDeletedSource
                              ? null
                              : () async {
                                  if (effectiveBusy || _checkingDeletedSource)
                                    return;
                                  setState(() {
                                    _deletedBusy = true;
                                    _deletedSawQueueActive = false;
                                  });
                                  try {
                                    if (!canRecover &&
                                        await _checkDeletedSource() != null)
                                      return;
                                    if (!mounted) return;
                                    await action();
                                  } finally {
                                    if (mounted) {
                                      setState(() {
                                        _deletedBusy = false;
                                        _deletedSawQueueActive = false;
                                      });
                                    }
                                  }
                                },
                          child: Text(
                            canRecover
                                ? (waitingWifi
                                      ? '等待 Wi-Fi'
                                      : waitingNetwork
                                      ? '等待网络'
                                      : effectiveBusy
                                      ? '下载中…'
                                      : '找回')
                                : (_checkingDeletedSource
                                      ? '检查中…'
                                      : effectiveBusy
                                      ? '下载中…'
                                      : '重新下载'),
                          ),
                        ),
                      if (reason == '需要登录')
                        TextButton(
                          onPressed: _checkingDeletedSource
                              ? null
                              : () async {
                                  final loggedIn = await Navigator.of(context)
                                      .push<bool>(
                                        MaterialPageRoute(
                                          builder: (_) => LoginPage(
                                            platform: widget.platform,
                                          ),
                                        ),
                                      );
                                  if (mounted &&
                                      loggedIn == true &&
                                      !_checkingDeletedSource) {
                                    await _checkDeletedSource();
                                  }
                                },
                          child: const Text('登录'),
                        ),
                    ],
                  );
                },
              ),
            ),
          ),
        ],
      );
    }
    return _buildItemBody(context, it);
  }

  Future<String?> _checkDeletedSource() async {
    final check = widget.onCheckDeletedSource;
    if (check == null) return null;
    setState(() => _checkingDeletedSource = true);
    try {
      final reason = await check();
      if (mounted) setState(() => _deletedSourceReason = reason);
      return reason;
    } finally {
      if (mounted) setState(() => _checkingDeletedSource = false);
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _background = false;
    } else if (state == AppLifecycleState.hidden ||
        state == AppLifecycleState.paused) {
      _background = true;
      _consent.dismiss();
      _stream?.pauseForBackground();
    }
    if (_playOnLoad &&
        (state == AppLifecycleState.hidden ||
            state == AppLifecycleState.paused)) {
      setState(() => _playOnLoad = false);
    }
    if (state == AppLifecycleState.resumed &&
        widget.isCurrentPage &&
        _deletedSourceReason == '需要登录' &&
        !_checkingDeletedSource) {
      unawaited(_checkDeletedSource());
    }
  }

  Widget _buildItemBody(BuildContext context, GalleryBrowserItem it) {
    if (it.asset != null && it.type == 'live' && it.cloudMotionAsset != null &&
        widget.isCurrentPage && !widget.selectionMode) {
      return CloudVideo(
        key: ValueKey((it.cloudMotionAsset, it.cloudMotionFile)),
        asset: it.cloudMotionAsset!,
        file: it.cloudMotionFile ?? '',
        ambiguous: it.ambiguousMotion,
        liveCover: ViewerZoom(
          onZoomChanged: widget.onZoomChanged,
          child: Center(
            child: StagedPhoto(
              aspectRatio: stillAspectOf(it),
              placeholder: viewerStillPlaceholder(item: it, platform: widget.platform, trace: _trace),
              buildFull: (signals) => viewerFullStill(
                item: it, platform: widget.platform, fit: BoxFit.contain,
                signals: signals, hdEntry: widget.hdEntry,
                onFrame: _trace.fullShown, onFailed: _trace.failed,
              ),
            ),
          ),
        ),
      );
    }
    if (it.asset == null && it.cloudDriveFileId != null) {
      return _CloudOnlyDriveView(
        item: it,
        hasThumbStrip: widget.hasThumbStrip,
        pageDistance: widget.pageDistance,
        onZoomChanged: widget.onZoomChanged,
        onToggleSelect: widget.selectionMode ? widget.onToggleSelect : null,
        onInteractionStarted: widget.onCloudInteractionStarted,
        onWaitingWifiChanged: widget.onCloudWaitingWifiChanged,
        onRegisterManualOriginalLoader: widget.onRegisterManualOriginalLoader,
        onOriginalLoaded: widget.onCloudOriginalLoaded,
        loadOriginal:
            widget.loadDriveOriginalOverride ??
            DriveUploadService.loadDriveOriginal,
        cancelOriginal:
            widget.cancelDriveOriginalOverride ??
            DriveUploadService.cancelDriveOriginal,
      );
    }

    // 0. Saved but undecodable on this device: a HEIC the platform decoders
    //    reject. Offer the replacement the new rules would have downloaded,
    //    and ask before the old album file is deleted.
    if (it.undecodable) {
      return _UndecodableView(
        item: it,
        redownloading: _redownloading,
        onRedownload: widget.onRedownload == null
            ? null
            : () async {
                setState(() => _redownloading = true);
                try {
                  await widget.onRedownload!();
                } finally {
                  if (mounted) setState(() => _redownloading = false);
                }
              },
      );
    }

    // 1. Missing file: "不在本机" placeholder + [重新下载这张]
    final needsDownload = it.localPlaybackOnly && it.hasMotion &&
        (it.asset == null || _isNotFound || it.missing);
    if (needsDownload || it.missing || _isNotFound || it.status == FileStatus.notFound) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              padding: const EdgeInsets.all(20),
              decoration: BoxDecoration(
                color: Colors.white10,
                borderRadius: BorderRadius.circular(20),
              ),
              child: const Icon(
                Icons.broken_image_outlined,
                color: Colors.white60,
                size: 64,
              ),
            ),
            const SizedBox(height: 16),
            const Text(
              '不在本机',
              style: TextStyle(
                color: Colors.white,
                fontSize: 16,
                fontWeight: FontWeight.bold,
              ),
            ),
            const SizedBox(height: 8),
            Text(
              needsDownload ? _downloadToPlay : '相册中未找到此文件',
              style: const TextStyle(color: Colors.white54, fontSize: 13),
            ),
            if (widget.onRedownload != null) ...[
              const SizedBox(height: 20),
              ElevatedButton.icon(
                style: ElevatedButton.styleFrom(
                  backgroundColor: const Color(0xFFFF2442),
                  foregroundColor: Colors.white,
                  shape: const StadiumBorder(),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 20,
                    vertical: 10,
                  ),
                ),
                onPressed: _redownloading
                    ? null
                    : () async {
                        setState(() => _redownloading = true);
                        try {
                          await widget.onRedownload!();
                        } finally {
                          if (mounted) setState(() => _redownloading = false);
                        }
                      },
                icon: _redownloading
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: Colors.white,
                        ),
                      )
                    : const Icon(Icons.download, size: 18),
                label: Text(_redownloading ? '下载中...' : '重新下载这张'),
              ),
            ],
          ],
        ),
      );
    }

    // 2. GIF playback: auto loop, muted, tap to pause/play, GIF badge
    if (it.isGif) {
      final c = _videoController;
      return _withSelectionTap(
        GestureDetector(
          behavior: HitTestBehavior.opaque,
          // Long-press toggles selection (tap still pauses/plays).
          onLongPress: widget.onToggleSelect,
          onTap: () {
            if (c != null && c.value.isInitialized) {
              setState(() {
                if (c.value.isPlaying) {
                  c.pause();
                  _isPlaying = false;
                } else {
                  c.play();
                  _isPlaying = true;
                }
              });
            }
          },
          child: Stack(
            alignment: Alignment.center,
            children: [
              if (c != null && c.value.isInitialized && _hold != null)
                _heldVideo(
                  Center(
                    child: AspectRatio(
                      aspectRatio: c.value.aspectRatio,
                      child: previewVideoView(c),
                    ),
                  ),
                )
              else if (c != null && c.value.isInitialized)
                Center(
                  child: AspectRatio(
                    aspectRatio: c.value.aspectRatio,
                    child: previewVideoView(c),
                  ),
                )
              else
                _videoPending(),

              // "GIF" Badge top-left
              Positioned(
                top: 56,
                left: 16,
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 3,
                  ),
                  decoration: BoxDecoration(
                    color: Colors.white,
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: const Text(
                    'GIF',
                    style: TextStyle(
                      color: Colors.black,
                      fontSize: 11,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ),
              ),

              // Paused indicator
              if (c != null && c.value.isInitialized && !_isPlaying)
                Container(
                  width: 56,
                  height: 56,
                  decoration: BoxDecoration(
                    color: Colors.black.withValues(alpha: 0.5),
                    shape: BoxShape.circle,
                  ),
                  child: const Icon(
                    Icons.play_arrow,
                    color: Colors.white,
                    size: 36,
                  ),
                ),
            ],
          ),
        ),
      );
    }

    // 3. Regular video. Keep the same player and update only its controls.
    if (it.type == 'video') {
      final c = _videoController;
      if (c == null || !c.value.isInitialized) {
        return _withSelectionTap(
          GestureDetector(
            onLongPress: widget.onToggleSelect,
            child: _videoPending(),
          ),
        );
      }
      return _withSelectionTap(
        ValueListenableBuilder<VideoPlayerValue>(
          valueListenable: c,
          child: Center(
            child: AspectRatio(
              aspectRatio: c.value.aspectRatio == 0 ? 16 / 9 : c.value.aspectRatio,
              child: previewVideoView(c),
            ),
          ),
          builder: (context, value, child) => _hold != null
              ? _heldVideo(child!)
              : GalleryVideoControls(
            hasThumbStrip: widget.hasThumbStrip,
            playing: value.isPlaying,
            muted: value.volume == 0,
            position: value.position,
            duration: value.duration,
            loading: c is StreamPreviewController && value.isBuffering,
            buffered: value.buffered.isEmpty
                ? Duration.zero
                : value.buffered.last.end,
            onLongPress: widget.onToggleSelect,
            onPlay: c.play,
            onPause: c.pause,
            onMute: () => c.setVolume(value.volume == 0 ? 1 : 0),
            onSeek: c.seekTo,
            child: child!,
          ),
        ),
      );
    }

    // 4. Live Photo: static cover + "LIVE" badge + "长按播放实况" + press to play loop
    if (it.type == 'live') {
      final playing = _livePlaying;
      final showVideo = _isLiveHolding && playing != null && playing.ready;

      // A live photo's long press is the animation itself, in both viewers and
      // in multi-select mode too (v1.11 batch 3). This branch deliberately does
      // not take the transparent selection layer: a layer on top would receive
      // the press and turn "长按播放" into "长按选中", which is what the remote
      // preview did in build 55. The tap is handled here instead, so selecting
      // while multi-select is active stays one tap.
      return GestureDetector(
        behavior: HitTestBehavior.opaque,
        onLongPressStart: (_) => _startLiveMotion(),
        onLongPressEnd: (_) => _stopLiveMotion(),
        onTap: widget.selectionMode ? widget.onToggleSelect : null,
        child: Stack(
          alignment: Alignment.center,
          children: [
            if (!showVideo || !_liveShown)
              ViewerZoom(
                onZoomChanged: widget.onZoomChanged,
                child: Center(
                  child: StagedPhoto(
                    aspectRatio: stillAspectOf(it),

                    placeholder: viewerStillPlaceholder(
                      item: it,
                      platform: widget.platform,
                      trace: _trace,
                    ),
                    buildFull: (signals) => viewerFullStill(
                      item: it,
                      platform: widget.platform,
                      fit: BoxFit.contain,
                      signals: signals,
                      hdEntry: widget.hdEntry,
                      onFrame: _trace.fullShown,
                      onFailed: _trace.failed,
                    ),
                  ),
                ),
              ),

            if (showVideo)
              Center(
                child: AspectRatio(
                  aspectRatio: playing.aspectRatio,
                  child: playing.buildView(),
                ),
              ),

            // "LIVE" Badge top-left. While a pressed clip is still being
            // prepared the badge carries the spinner, so the wait is explained
            // where the LIVE mark already tells the user what will happen
            // (v1.11 build 57).
            Positioned(
              top: 56,
              left: 16,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(6),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (_liveLoading) ...[
                      const SizedBox(
                        key: kLiveMotionLoadingKey,
                        width: 10,
                        height: 10,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          valueColor: AlwaysStoppedAnimation<Color>(
                            Colors.black87,
                          ),
                        ),
                      ),
                      const SizedBox(width: 6),
                    ],
                    const Text(
                      'LIVE',
                      style: TextStyle(
                        color: Colors.black,
                        fontSize: 11,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ],
                ),
              ),
            ),

            if (widget.hdLoading && widget.hdEntry == null)
              _buildHdLoadingBadge(),

            // Bottom hint
            if (!_isLiveHolding)
              Positioned(
                bottom: 110,
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 6,
                  ),
                  decoration: BoxDecoration(
                    color: Colors.black54,
                    borderRadius: BorderRadius.circular(16),
                  ),
                  child: Text(
                    it.localPlaybackOnly && it.liveVideoAsset == null
                        ? _downloadToPlay
                        : '长按播放实况',
                    style: const TextStyle(color: Colors.white70, fontSize: 13),
                  ),
                ),
              ),
          ],
        ),
      );
    }

    // 5. Standard Image: Zoomable with double-tap zoom & pinch pan
    return _withSelectionTap(
      _ZoomableImageView(
        key: ObjectKey(it),
        item: it,
        platform: widget.platform,
        hdEntry: widget.hdEntry,
        hdFailed: widget.hdFailed,
        onRetryHd: widget.onRetryHd,
        onZoomChanged: widget.onZoomChanged,
        onLongPress: widget.onToggleSelect,
      ),
    );
  }

  static const Key kHdLoadingIndicatorKey = ValueKey('preview_hd_loading');

  Widget _buildHdLoadingBadge() {
    return Positioned(
      top: 60,
      right: 16,
      child: IgnorePointer(
        child: Container(
          key: kHdLoadingIndicatorKey,
          padding: const EdgeInsets.all(6),
          decoration: BoxDecoration(
            color: Colors.black45,
            borderRadius: BorderRadius.circular(14),
          ),
          child: const SizedBox(
            width: 14,
            height: 14,
            child: CircularProgressIndicator(
              strokeWidth: 2,
              valueColor: AlwaysStoppedAnimation<Color>(Colors.white70),
            ),
          ),
        ),
      ),
    );
  }

  /// While the viewer is in multi-select mode a tap on the picture toggles the
  /// selection of the page in view — the only thing a tap can mean then. The
  /// pictures below keep their own gestures (long press, zoom, playback), so
  /// this sits on top instead of fighting them in the gesture arena.
  ///
  /// Live photos do **not** take this layer (v1.11 batch 3): their own long
  /// press is the animation, and an opaque layer would receive the press and
  /// turn "长按播放" into "长按选中". That branch handles the tap itself.
  Widget _withSelectionTap(Widget child) {
    if (!widget.selectionMode) return child;
    return Stack(
      fit: StackFit.expand,
      children: [
        child,
        Positioned.fill(
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: widget.onToggleSelect,
          ),
        ),
      ],
    );
  }
}

/// Display frame of a still: the size the post declared, else the album file's
/// own, else unknown (v1.11 batch 3).
double? stillAspectOf(GalleryBrowserItem item) {
  final declared = stagedAspectRatio(item.width, item.height);
  if (declared != null) return declared;
  final asset = item.asset;
  if (asset == null) return null;
  return stagedAspectRatio(asset.width, asset.height);
}

// XHS includes WB_PRV/H5_PRV in both infoList and fallbacks.
// The CDN hostname alone cannot distinguish a preview from a full candidate.
bool _isXhsThumbnail(String platform, String url) {
  if (platform != 'xhs' && platform != 'xiaohongshu') return false;
  final uri = Uri.tryParse(url);
  if (uri == null ||
      !(uri.host.endsWith('.xhscdn.com') ||
          uri.host.endsWith('.xiaohongshu.com'))) {
    return false;
  }
  final path = uri.path.toLowerCase();
  if (RegExp(r'!(nd|h5|wb)_prv(?:_|$)').hasMatch(path)) return true;
  return uri.query
      .toLowerCase()
      .split('&')
      .any(
        (part) =>
            RegExp(r'^(?:imagescene=)?(?:wb|h5)_prv$').hasMatch(part) ||
            RegExp(
              r'^imageview2/(?:[^/]+/)*(?:w/\d+|h/\d+|thumbnail/[^/]+)(?:/|$)',
            ).hasMatch(part),
      );
}

/// The low-resolution layer of a still in the viewer (v1.11 batch 3).
///
/// A local file shows the same medium-tier thumbnail its card uses, so it is
/// usually already decoded — no original bytes are ever read into Dart. A
/// remote still uses only a separate thumbnail, never the HD candidate.
Widget viewerStillPlaceholder({
  required GalleryBrowserItem item,
  required String platform,
  required ViewerImageProbe trace,
}) {
  final aspect = stillAspectOf(item);

  final asset = item.asset;
  if (asset != null) {
    return ViewerThumbnail(
      provider: VerifiedAssetImage.providerFor(
        asset,
        thumbnailSize: LocalThumbnailTiers.medium,
      ),
      aspect: aspect,
      onFrame: trace.placeholderShown,
      onSkipped: trace.placeholderSkipped,
    );
  }
  final thumb = item.thumbnailUrl;
  if (thumb == null || thumb.isEmpty) {
    trace.placeholderSkipped(ViewerPlaceholderState.noThumb);
    return const SizedBox.expand();
  }
  if (thumb == item.url ||
      item.downloadOrder.contains(thumb) ||
      (item.fallbacks.contains(thumb) && !_isXhsThumbnail(platform, thumb))) {
    trace.placeholderSkipped(ViewerPlaceholderState.duplicateHd);
    return const SizedBox.expand();
  }
  return ViewerThumbnail(
    provider: CdnImage(
      item.toMediaItem(),
      platform: platform,
      cacheWidth: 400,
      thumbnailOnly: true,
    ),
    aspect: aspect,
    onFrame: trace.placeholderShown,
    onSkipped: trace.placeholderSkipped,
  );
}

/// The full-resolution layer of a still in the viewer. It reports its first
/// frame and its failures so [StagedPhoto] can fade it in or keep the
/// placeholder on screen.
Widget viewerFullStill({
  required GalleryBrowserItem item,
  required String platform,
  required BoxFit fit,
  required StagedPhotoSignals signals,
  PreviewHdEntry? hdEntry,
  VoidCallback? onFrame,
  VoidCallback? onFailed,
}) {
  final mediaItem = item.toMediaItem();
  final hasRemoteCover =
      urlsFor(mediaItem).any((u) => u.isNotEmpty) ||
      (mediaItem.thumbnailUrl?.isNotEmpty == true);
  final fallbackPlaceholder = hasRemoteCover ? null : const SizedBox.shrink();
  final asset = item.asset;
  if (asset != null) {
    return VerifiedAssetImage(
      asset,
      fallback: CoverImage(
        item: mediaItem,
        platform: platform,
        fit: fit,
        fullResolution: true,
        errorPlaceholder: fallbackPlaceholder,
      ),
      isOriginal: true,
      fit: fit,
      onFrame: () {
        onFrame?.call();
        signals.onFrame();
      },
      onFailed: () {
        onFailed?.call();
        signals.onFailure();
      },
    );
  }
  final lowRes = CoverImage(
    item: mediaItem,
    platform: platform,
    fit: fit,
    fullResolution: true,
    errorPlaceholder: fallbackPlaceholder,
    onFrame: () {
      onFrame?.call();
      signals.onFrame();
    },
    onError: () {
      onFailed?.call();
      signals.onFailure();
    },
  );
  if (hdEntry != null) {
    return _HdOverlayImage(
      lowRes: lowRes,
      entry: hdEntry,
      fit: fit,
      onHdFrame: () {
        onFrame?.call();
        signals.onFrame();
      },
    );
  }
  return lowRes;
}

class _HdOverlayImage extends StatefulWidget {
  const _HdOverlayImage({
    required this.lowRes,
    required this.entry,
    required this.fit,
    this.onHdFrame,
  });

  final Widget lowRes;
  final PreviewHdEntry entry;
  final BoxFit fit;
  final VoidCallback? onHdFrame;

  @override
  State<_HdOverlayImage> createState() => _HdOverlayImageState();
}

class _HdOverlayImageState extends State<_HdOverlayImage> {
  bool _hdReady = false;

  @override
  void didUpdateWidget(covariant _HdOverlayImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.entry.file.path != widget.entry.file.path) {
      _hdReady = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final entry = widget.entry;
    return Stack(
      fit: StackFit.expand,
      children: [
        widget.lowRes,
        AnimatedOpacity(
          opacity: _hdReady ? 1.0 : 0.0,
          duration: const Duration(milliseconds: 200),
          curve: Curves.easeOut,
          child: Image.file(
            entry.file,
            fit: widget.fit,
            gaplessPlayback: true,
            frameBuilder: (context, child, frame, wasSynchronouslyLoaded) {
              if (frame != null && !_hdReady) {
                if (wasSynchronouslyLoaded) {
                  _hdReady = true;
                  widget.onHdFrame?.call();
                } else {
                  WidgetsBinding.instance.addPostFrameCallback((_) {
                    if (!mounted || _hdReady) return;
                    setState(() => _hdReady = true);
                    widget.onHdFrame?.call();
                  });
                }
              }
              return child;
            },
            errorBuilder: (_, _, _) {
              unawaited(PreviewHdCache.instance.discardUndecodable(entry));
              return const SizedBox.shrink();
            },
          ),
        ),
      ],
    );
  }
}

class _ZoomableImageView extends StatefulWidget {
  const _ZoomableImageView({
    super.key,
    required this.hdFailed,
    required this.onRetryHd,
    required this.item,
    required this.platform,
    this.hdEntry,
    this.onZoomChanged,
    this.onLongPress,
  });
  final GalleryBrowserItem item;
  final String platform;
  final PreviewHdEntry? hdEntry;
  final ValueChanged<bool>? onZoomChanged;
  final VoidCallback? onLongPress;
  final bool hdFailed;
  final VoidCallback? onRetryHd;

  @override
  State<_ZoomableImageView> createState() => _ZoomableImageViewState();
}

class _ZoomableImageViewState extends State<_ZoomableImageView>
    with SingleTickerProviderStateMixin {
  late final TransformationController _transformationController =
      TransformationController();
  TapDownDetails? _doubleTapDetails;
  late final AnimationController _animController;

  /// `[ViewerImage] index=… placeholder_ms=… full_ms=… source=…` (v1.11 batch
  /// 3). Measurement only: nothing below waits for it.
  late final ViewerImageProbe _trace = ViewerImageProbe(
    index: widget.item.index,
    source: widget.item.asset != null ? 'local' : 'remote',
  );

  /// Display frame shared by the placeholder and the full image.
  double? get _aspect => stillAspectOf(widget.item);

  int _attempt = 0;

  Widget _managedFull(StagedPhotoSignals signals) {
    Widget retry([Future<void>? pending]) {
      _trace.failed();
      signals.onFailure();
      return Center(
        child: TextButton.icon(
          key: const ValueKey('preview_hd_retry'),
          onPressed: () async {
            final failed = widget.hdEntry;
            if (pending != null) await pending;
            if (!mounted || !identical(failed, widget.hdEntry)) return;
            setState(() => _attempt++);
            widget.onRetryHd!();
          },
          icon: const Icon(Icons.refresh),
          label: const Text('加载失败，点击重试'),
        ),
      );
    }

    if (widget.hdFailed) return retry();
    final entry = widget.hdEntry;
    if (entry == null) return const SizedBox.expand();
    return Image.file(
      entry.file,
      fit: BoxFit.contain,
      frameBuilder: (_, child, frame, _) {
        if (frame != null) {
          _trace.fullShown();
          final bitmap = child is RawImage ? child.image : null;
          signals.decoded(
            stagedAspectRatio(
              bitmap?.width ?? entry.width,
              bitmap?.height ?? entry.height,
            ),
          );
        }
        return child;
      },
      errorBuilder: (_, _, _) =>
          retry(PreviewHdCache.instance.discardUndecodable(entry)),
    );
  }

  @override
  void initState() {
    super.initState();
    _animController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 250),
    );
  }

  @override
  void dispose() {
    _trace.dispose();
    _transformationController.dispose();
    _animController.dispose();
    super.dispose();
  }

  void _onDoubleTap() {
    final currentScale = _transformationController.value.getMaxScaleOnAxis();
    final Matrix4 target;
    if (currentScale < 1.5) {
      final pos = _doubleTapDetails?.localPosition ?? Offset.zero;
      const targetScale = 2.5;
      final x = -pos.dx * (targetScale - 1);
      final y = -pos.dy * (targetScale - 1);
      target = Matrix4.identity()
        ..translateByDouble(x, y, 0.0, 1.0)
        ..scaleByDouble(targetScale, targetScale, 1.0, 1.0);
    } else {
      target = Matrix4.identity();
    }

    final animation =
        Matrix4Tween(
          begin: _transformationController.value,
          end: target,
        ).animate(
          CurvedAnimation(parent: _animController, curve: Curves.easeOutCubic),
        );

    void listener() {
      _transformationController.value = animation.value;
    }

    animation.addListener(listener);
    _animController.forward(from: 0).then((_) {
      animation.removeListener(listener);
    });
  }

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onDoubleTapDown: (details) => _doubleTapDetails = details,
      onDoubleTap: _onDoubleTap,
      onLongPress: widget.onLongPress,
      child: ViewerZoom(
        controller: _transformationController,
        onZoomChanged: widget.onZoomChanged,
        maxScale: 5,
        clipBehavior: Clip.none,
        child: Center(
          child: StagedPhoto(
            key: ValueKey(_attempt),
            aspectRatio: _aspect,
            loadingIndicator: widget.hdFailed || widget.onRetryHd == null
                ? null
                : ViewerLoadingIndicator(
                    key: widget.onRetryHd != null && widget.hdEntry == null
                        ? _BrowserItemViewState.kHdLoadingIndicatorKey
                        : null,
                  ),
            placeholder: viewerStillPlaceholder(
              item: widget.item,
              platform: widget.platform,
              trace: _trace,
            ),
            buildFull: (signals) => widget.onRetryHd != null
                ? _managedFull(signals)
                : viewerFullStill(
                    item: widget.item,
                    platform: widget.platform,
                    fit: BoxFit.contain,
                    signals: signals,
                    hdEntry: widget.hdEntry,
                    onFrame: _trace.fullShown,
                    onFailed: _trace.failed,
                  ),
          ),
        ),
      ),
    );
  }
}

@Preview(name: 'MoreButton')
Widget previewMoreButton() {
  return GalleryBrowserPage(
    items: [
      GalleryBrowserItem(
        index: 0,
        type: 'image',
        url: 'https://www.example.com/image.jpg',
      ),
    ],
    authorName: '',
    title: '',
    platform: '',
    postUrl: '',
  );
}

class _CloudOnlyDriveView extends StatefulWidget {
  const _CloudOnlyDriveView({
    required this.item,
    required this.hasThumbStrip,
    required this.pageDistance,
    required this.onZoomChanged,
    required this.onToggleSelect,
    required this.onInteractionStarted,
    required this.onWaitingWifiChanged,
    required this.onRegisterManualOriginalLoader,
    required this.onOriginalLoaded,
    required this.loadOriginal,
    required this.cancelOriginal,
  });

  final GalleryBrowserItem item;
  final bool hasThumbStrip;
  final int pageDistance;
  final ValueChanged<bool>? onZoomChanged;
  final VoidCallback? onToggleSelect;
  final VoidCallback? onInteractionStarted;
  final void Function(String driveFileId, int? expectedBytes)?
  onWaitingWifiChanged;
  final void Function(String driveFileId, VoidCallback? loader)?
  onRegisterManualOriginalLoader;
  final void Function(String path, int bytes)? onOriginalLoaded;
  final Future<DriveOriginalResult> Function({
    required String assetId,
    required String driveFileId,
    bool allowMobile,
  })
  loadOriginal;
  final Future<void> Function(String driveFileId) cancelOriginal;

  @override
  State<_CloudOnlyDriveView> createState() => _CloudOnlyDriveViewState();
}

class _CloudOnlyDriveViewState extends State<_CloudOnlyDriveView> {
  final TransformationController _transform = TransformationController();
  int _loadEpoch = 0;
  bool _loadingOriginal = false;
  bool _waitingWifi = false;
  String? _originalPath;
  double _originalOpacity = 0.0;

  bool get _isVideo => widget.item.type == 'video';

  @override
  void initState() {
    super.initState();
    _registerManualLoader();
    _syncOriginalLoad();
  }

  void _registerManualLoader() {
    final driveId = widget.item.cloudDriveFileId ?? '';
    if (driveId.isNotEmpty) {
      widget.onRegisterManualOriginalLoader?.call(
        driveId,
        () => _startLoadOriginal(allowMobile: true),
      );
    }
  }

  @override
  void didUpdateWidget(covariant _CloudOnlyDriveView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.item.cloudDriveFileId != widget.item.cloudDriveFileId ||
        oldWidget.item.cloudAssetId != widget.item.cloudAssetId) {
      final oldId = oldWidget.item.cloudDriveFileId ?? '';
      if (oldId.isNotEmpty) {
        widget.onRegisterManualOriginalLoader?.call(oldId, null);
      }
      _cancelInFlight(oldWidget.item.cloudDriveFileId);
      _originalPath = null;
      _originalOpacity = 0.0;
      _waitingWifi = false;
      _registerManualLoader();
      _syncOriginalLoad();
      return;
    }
    if (oldWidget.pageDistance != widget.pageDistance) {
      _syncOriginalLoad();
    }
  }

  @override
  void dispose() {
    final driveId = widget.item.cloudDriveFileId ?? '';
    if (driveId.isNotEmpty) {
      widget.onRegisterManualOriginalLoader?.call(driveId, null);
    }
    _cancelInFlight(widget.item.cloudDriveFileId);
    _transform.dispose();
    super.dispose();
  }

  void _cancelInFlight(String? driveFileId) {
    _loadEpoch++;
    if (_loadingOriginal && driveFileId != null && driveFileId.isNotEmpty) {
      _loadingOriginal = false;
      unawaited(widget.cancelOriginal(driveFileId));
    }
  }

  void _syncOriginalLoad() {
    if (_isVideo) return;
    final driveFileId = widget.item.cloudDriveFileId ?? '';
    if (driveFileId.isEmpty) return;
    if (widget.pageDistance > 1) {
      _cancelInFlight(driveFileId);
      return;
    }
    if (_originalPath != null || _loadingOriginal || _waitingWifi) return;
    unawaited(_startLoadOriginal(allowMobile: false));
  }

  Future<void> _startLoadOriginal({required bool allowMobile}) async {
    final driveFileId = widget.item.cloudDriveFileId ?? '';
    final assetId = widget.item.cloudAssetId ?? driveFileId;
    if (driveFileId.isEmpty || _isVideo) return;
    final epoch = ++_loadEpoch;
    setState(() {
      _loadingOriginal = true;
      if (allowMobile) _waitingWifi = false;
    });
    if (allowMobile) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) widget.onWaitingWifiChanged?.call(driveFileId, null);
      });
    }
    final res = await widget.loadOriginal(
      assetId: assetId,
      driveFileId: driveFileId,
      allowMobile: allowMobile,
    );
    if (!mounted || epoch != _loadEpoch) return;
    if (res.isOk) {
      setState(() {
        _loadingOriginal = false;
        _waitingWifi = false;
        _originalPath = res.path;
        _originalOpacity = 0.0;
      });
      widget.onWaitingWifiChanged?.call(driveFileId, null);
      if (res.path != null) {
        widget.onOriginalLoaded?.call(res.path!, res.bytes);
      }
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && epoch == _loadEpoch && _originalPath == res.path) {
          setState(() => _originalOpacity = 1.0);
        }
      });
    } else if (res.isWaitingWifi) {
      setState(() {
        _loadingOriginal = false;
        _waitingWifi = true;
      });
      widget.onWaitingWifiChanged?.call(driveFileId, res.expectedBytes);
    } else {
      setState(() {
        _loadingOriginal = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final it = widget.item;
    final baseThumb = CloudThumbnail(
      assetId: it.cloudAssetId ?? it.cloudDriveFileId!,
      driveFileId: it.cloudDriveFileId!,
      fit: BoxFit.contain,
      placeholder: const Center(
        child: Icon(Icons.cloud_outlined, color: Colors.white54, size: 48),
      ),
    );
    final mediaContent = Stack(
      fit: StackFit.expand,
      children: [
        baseThumb,
        if (_originalPath != null)
          AnimatedOpacity(
            opacity: _originalOpacity,
            duration: const Duration(milliseconds: 220),
            child: Image.file(
              File(_originalPath!),
              fit: BoxFit.contain,
              errorBuilder: (_, _, _) => const SizedBox.shrink(),
            ),
          ),
      ],
    );

    final cover = ViewerZoom(
      controller: _transform,
      onZoomChanged: widget.onZoomChanged,
      onInteractionStart: widget.onInteractionStarted,
      child: mediaContent,
    );
    if (it.type == 'live' && it.status == FileStatus.cloudOnly &&
        widget.pageDistance == 0 && widget.onToggleSelect == null &&
        it.cloudAssetId?.endsWith(':main') == true) {
      final motion = it.cloudMotionAsset ??
          it.cloudAssetId!.replaceFirst(RegExp(r':main$'), ':live_video');
      return CloudVideo(
        key: ValueKey((motion, it.cloudMotionFile)),
        asset: motion,
        file: it.cloudMotionFile ?? '',
        ambiguous: it.ambiguousMotion || it.cloudDriveFileId == it.cloudMotionFile,
        liveCover: cover,
      );
    }
    return GestureDetector(
      onTap: widget.onToggleSelect,
      child: Stack(
        fit: StackFit.expand,
        children: [
          cover,
          if (_isVideo &&
              it.status == FileStatus.cloudOnly &&
              it.cloudAssetId != null &&
              widget.pageDistance == 0 &&
              widget.onToggleSelect == null)
            CloudVideo(
              hasThumbStrip: widget.hasThumbStrip,
              key: ValueKey((it.cloudAssetId, it.cloudDriveFileId)),
              asset: it.cloudAssetId!,
              file: it.cloudDriveFileId!,
            )
          else if (it.hasMotion)
            const Positioned(
              bottom: 110,
              left: 0,
              right: 0,
              child: IgnorePointer(
                child: Center(child: _CloudPillButton(label: _downloadToPlay, onTap: null)),
              ),
            ),
        ],
      ),
    );
  }
}

class _CloudPillButton extends StatelessWidget {
  const _CloudPillButton({super.key, required this.label, required this.onTap});

  final String label;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: Colors.black.withValues(alpha: 0.45),
      shape: StadiumBorder(
        side: BorderSide(color: Colors.white.withValues(alpha: 0.28)),
      ),
      child: InkWell(
        customBorder: const StadiumBorder(),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
          child: Text(
            label,
            style: TextStyle(
              color: onTap == null ? Colors.white70 : Colors.white,
              fontSize: 12,
              fontWeight: FontWeight.w500,
              shadows: const [Shadow(color: Colors.black54, blurRadius: 4)],
            ),
          ),
        ),
      ),
    );
  }
}
