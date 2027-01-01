// History page cards: waterfall post card, list row, all-media card and
// creator card, plus the shared local-thumbnail widget and badge helpers.
// Thumbnails read the local album (via GalleryLocatorService) and never hit
// the CDN, so signed-URL expiry can't break them.

import 'dart:async';

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:photo_manager/photo_manager.dart';

import '../core/models.dart';
import '../pages/download_queue_page.dart';
import '../models/history_selection_model.dart';
import '../services/auth.dart' show platformLabel;
import '../services/download_status_display.dart';
import '../services/drive_backup_state.dart';
import '../services/drive_upload_service.dart';
import '../services/gallery_locator_service.dart';
import '../services/history_db.dart';
import '../services/history_search.dart';
import '../services/site_registry.dart';
import 'favorite_star.dart';
import 'history_search_widgets.dart';
import '../services/frame_timing_log.dart';
import '../services/live_pairs.dart';
import '../services/local_thumbnail_tiers.dart';
import '../theme/app_theme.dart';
import 'ai_label_badge.dart';
import 'cloud_thumbnail.dart';
import 'drive_backup_badge.dart';
import 'shared.dart';
import 'verified_asset_image.dart';

/// Short saved-time label, e.g. "今天 18:24", "昨天 09:10", "10-12 09:10".
String formatSavedAt(DateTime time) {
  final now = DateTime.now();
  final today = DateTime(now.year, now.month, now.day);
  final date = DateTime(time.year, time.month, time.day);
  final hm =
      '${time.hour.toString().padLeft(2, '0')}:${time.minute.toString().padLeft(2, '0')}';
  final diff = today.difference(date).inDays;
  if (diff == 0) return '今天 $hm';
  if (diff == 1) return '昨天 $hm';
  if (time.year == now.year) {
    return '${time.month.toString().padLeft(2, '0')}-${time.day.toString().padLeft(2, '0')} $hm';
  }
  return '${time.year}-${time.month.toString().padLeft(2, '0')}-${time.day.toString().padLeft(2, '0')}';
}

/// The representative (cover) media item of a post: the item matching the
/// lowest-index saved file, else the first parsed item.
///
/// Built from the rows the browser may show, so a post whose first file left
/// the device still points at that same item (its placeholder) instead of
/// silently jumping to another one.
final _coverItems = Expando<({MediaItem? item})>();
final _allMediaItems = Expando<Map<int, MediaItem?>>();
final _parsedPosts = Expando<ParsedPost>();

ParsedPost _parsedPost(HistoryRecord record) =>
    _parsedPosts[record] ??= record.toPost();

MediaItem? coverItemFor(HistoryRecord record) =>
    (_coverItems[record] ??= (item: _buildCoverItem(record))).item;

MediaItem? _buildCoverItem(HistoryRecord record) {
  final entries = pairSavedMedia(record.catalogFiles);
  final isCoverLive = entries.isNotEmpty && entries.first.isLive;
  final post = _parsedPost(record);
  if (post.items.isEmpty) {
    if (entries.isNotEmpty) {
      final first = entries.first;
      return MediaItem(
        type: isCoverLive ? 'live' : (first.cover.isImage ? 'image' : 'video'),
        url: first.cover.filename,
      );
    }
    return null;
  }
  final visible = record.visibleFiles;
  MediaItem base;
  if (visible.isNotEmpty) {
    final idx = visible.first.itemIndex;
    final is1Based = visible.every((f) => f.itemIndex > 0);
    final zeroBased = is1Based ? idx - 1 : idx;
    if (zeroBased >= 0 && zeroBased < post.items.length) {
      base = post.items[zeroBased];
    } else {
      base =
          post.items
              .where((item) => item.cacheItemIndex == zeroBased)
              .firstOrNull ??
          post.items.first;
    }
  } else {
    base = post.items.first;
  }
  if (isCoverLive && base.type != 'live') {
    return MediaItem(
      type: 'live',
      url: base.url,
      videoUrl: base.videoUrl,
      posterUrl: base.posterUrl,
      thumbnailUrl: base.thumbnailUrl,
      width: base.width,
      height: base.height,
      duration: base.duration,
      isGif: base.isGif,
      fallbacks: base.fallbacks,
      requestResources: base.requestResources,
      localFilename: base.localFilename,
      localVideoFilename: base.localVideoFilename,
    );
  }
  return base;
}

/// Human type bucket used for badges and "按类型" grouping.
String mediaKindLabel(MediaItem? item) {
  if (item == null) return '图片';
  if (item.type == 'video') return item.isGif == true ? 'GIF' : '视频';
  if (item.type == 'live') return 'Live 图';
  return '图片';
}

/// A post's type bucket (by its cover), used to group the 帖子 view by type.
String postKindLabel(HistoryRecord record) =>
    mediaKindLabel(coverItemFor(record));

double aspectRatioFor(MediaItem? item) {
  final w = item?.width?.toDouble();
  final h = item?.height?.toDouble();
  if (w != null && h != null && w > 0 && h > 0) {
    return (w / h).clamp(0.5, 2.0);
  }
  return 0.75;
}

/// Padding the waterfall card keeps inside its column cell (back layer peek).
const double kWaterfallCardInset = 5;

/// Exact height of a [WaterfallPostCard] in a column [width] wide.
///
/// The card is a [AspectRatio] on the cover's own size, inset by
/// [kWaterfallCardInset] on the right and bottom, so its height is known from
/// the record before the card exists. The waterfall uses this instead of
/// building a card to measure it (v1.11 batch 2: measuring off-screen cards
/// flooded the local thumbnail pipeline).
double waterfallCardHeight(HistoryRecord record, double width) {
  final inner = (width - kWaterfallCardInset).clamp(0.0, double.infinity);
  return inner / aspectRatioFor(coverItemFor(record)) + kWaterfallCardInset;
}

/// Exact height of an [AllMediaCard] in a column [width] wide.
double allMediaCardHeight(MediaItem? item, double width) =>
    width / aspectRatioFor(item);

/// Whether the cards of [a] and [b], two versions of one post, are equally
/// tall in both waterfalls. A height never depends on a loaded picture, only on
/// the sizes in the record and on which files are shown.
bool sameCardHeights(HistoryRecord a, HistoryRecord b) {
  if (identical(a, b)) return true;
  List<int> shown(HistoryRecord record) => [
    for (final file in record.visibleFiles) file.itemIndex,
  ];
  final indexes = shown(a);
  if (a.itemsJson == b.itemsJson && listEquals(indexes, shown(b))) return true;
  return aspectRatioFor(coverItemFor(a)) == aspectRatioFor(coverItemFor(b)) &&
      indexes.toSet().every(
        (index) =>
            aspectRatioFor(allMediaItemFor(a, index)) ==
            aspectRatioFor(allMediaItemFor(b, index)),
      );
}

/// [read] with the object from [shown] in place of every record whose content
/// did not change. What was worked out from a record (its parsed items, its
/// entries) is kept per object, so an unchanged post costs nothing again.
List<HistoryRecord> keepUnchangedRecords(
  List<HistoryRecord> shown,
  List<HistoryRecord> read,
) {
  if (shown.isEmpty) return read;
  final byKey = {for (final r in shown) (r.platform, r.postId): r};
  return [
    for (final record in read)
      if (byKey[(record.platform, record.postId)] case final old?
          when old.sameContent(record))
        old
      else
        record,
  ];
}

/// The media item an [AllMediaCard] shows for [itemIndex].
MediaItem? allMediaItemFor(HistoryRecord record, int itemIndex) =>
    (_allMediaItems[record] ??= {}).putIfAbsent(
      itemIndex,
      () => _buildAllMediaItem(record, itemIndex),
    );

MediaItem? _buildAllMediaItem(HistoryRecord record, int itemIndex) {
  final entries = pairSavedMedia(record.catalogFiles);
  final matchingEntry = entries
      .where((e) => e.itemIndex == itemIndex)
      .firstOrNull;
  final post = _parsedPost(record);
  final visible = record.visibleFiles;
  final is1Based = visible.isNotEmpty && visible.every((f) => f.itemIndex > 0);
  final zeroBased = is1Based ? itemIndex - 1 : itemIndex;
  MediaItem? base;
  if (zeroBased >= 0 && zeroBased < post.items.length) {
    base = post.items[zeroBased];
  } else if (itemIndex >= 0 && itemIndex < post.items.length) {
    base = post.items[itemIndex];
  } else if (matchingEntry != null) {
    base = MediaItem(
      type: matchingEntry.isLive
          ? 'live'
          : (matchingEntry.cover.isImage ? 'image' : 'video'),
      url: matchingEntry.cover.filename,
    );
  }
  if (base != null && matchingEntry?.isLive == true && base.type != 'live') {
    return MediaItem(
      type: 'live',
      url: base.url,
      videoUrl: base.videoUrl,
      posterUrl: base.posterUrl,
      thumbnailUrl: base.thumbnailUrl,
      width: base.width,
      height: base.height,
      duration: base.duration,
      isGif: base.isGif,
      fallbacks: base.fallbacks,
      requestResources: base.requestResources,
      localFilename: base.localFilename,
      localVideoFilename: base.localVideoFilename,
    );
  }
  return base;
}

/// Local-album thumbnail for a record (optionally a specific file). Falls back
/// to a shimmer while locating, a "deleted" placeholder when fully authorized
/// and missing, or a neutral placeholder otherwise. Never uses the CDN.
/// The title of a post in the release lists; without one its author. The
/// platform has its own capsule and is never repeated here.
String autoFreeTitle(HistoryRecord record) {
  final title = record.title?.trim() ?? '';
  if (title.isNotEmpty) return title;
  final author = record.authorName?.trim() ?? '';
  return author.isNotEmpty ? author : '无标题';
}

/// The one-line title of a row in the release lists.
class AutoFreeRowTitle extends StatelessWidget {
  const AutoFreeRowTitle({super.key, required this.record});
  final HistoryRecord record;

  @override
  Widget build(BuildContext context) => Text(
    // A line break in the title would end the only line early.
    autoFreeTitle(record).replaceAll(RegExp(r'\s+'), ' '),
    maxLines: 1,
    overflow: TextOverflow.ellipsis,
    style: const TextStyle(fontSize: 15),
  );
}

/// The second line of such a row: the platform, then kinds and size.
class AutoFreeRowSummary extends StatelessWidget {
  const AutoFreeRowSummary({
    super.key,
    required this.record,
    required this.text,
  });
  final HistoryRecord record;
  final String text;

  @override
  Widget build(BuildContext context) => Row(
    children: [
      PlatformTag(
        platform: record.platform,
        savedDisplayName: record.platformDisplayName,
      ),
      const SizedBox(width: 6),
      Expanded(child: Text(text)),
    ],
  );
}

class HistoryThumb extends StatelessWidget {
  const HistoryThumb({
    super.key,
    required this.record,
    this.itemIndex,
    this.fit = BoxFit.cover,
    this.width,
    this.height,
    this.brokenIconSize = 24,
    this.thumbnailSize = LocalThumbnailTiers.medium,
    this.showDeleted = false,
  });

  final HistoryRecord record;
  final int? itemIndex;
  final BoxFit fit;
  final double? width;
  final double? height;
  final double brokenIconSize;

  /// Which of the two local thumbnail tiers this thumb asks for (v1.11 batch
  /// 3). The default is the history cover; a cell in the creator card's 2×2
  /// grid asks for [LocalThumbnailTiers.small].
  final ThumbnailSize thumbnailSize;
  final bool showDeleted;

  static final _durationAttempts = <String, DateTime>{};
  static const _playback = MethodChannel('easysave/playback');

  Future<void> _recoverDuration(HistoryFile video, String file, String asset) async {
    final now = DateTime.now();
    final last = _durationAttempts[file];
    if (last != null && now.difference(last) < const Duration(minutes: 2)) return;
    if (_durationAttempts.length >= 512) {
      _durationAttempts.remove(_durationAttempts.keys.first);
    }
    _durationAttempts[file] = now;
    try {
      final ms = await _playback.invokeMethod<int>('videoDuration', {
        'asset': asset, 'file': file,
      });
      if (ms == null || ms <= 0) return;
      await (await HistoryDb.instance()).saveVideoDuration(record, video, ms);
    } catch (_) {
      // Keep the existing thumbnail when Drive cannot supply metadata.
    }
  }

  @override
  Widget build(BuildContext context) {
    final locator = GalleryLocatorService.instance;
    final items = _parsedPost(record).items;
    final visible = record.visibleFiles;
    final candidates = showDeleted ? record.visibleFilesWithDeleted : visible;
    final index = itemIndex == null
        ? 0
        : (visible.every((f) => f.itemIndex > 0) ? itemIndex! - 1 : itemIndex!);
    final remote = itemIndex == null
        ? coverItemFor(record)
        : items.where((item) => item.cacheItemIndex == index).firstOrNull ??
              (index >= 0 && index < items.length ? items[index] : null);

    AssetEntity? asset;
    HistoryFile? matched;
    for (final f in candidates) {
      if (itemIndex != null && f.itemIndex != itemIndex) continue;
      matched ??= f;
      asset =
          locator.getAssetById(f.mediaId) ??
          locator.locateAsset(f, record.postId);
      if (asset != null) break;
    }

    // A still this device cannot show is never handed to the platform decoder:
    // its thumbnail would stall the shared decode channel (build 46). The card
    // shows the post's own cover instead, with the warning strip.
    final undecodable = matched?.undecodable == true;

    // The album already answered that this item is not on the device: the card
    // keeps its broken-file icon and never falls back to the network cover
    // (v1.11 batch 4). A lookup that merely failed produces no such row.
    final coverMissing =
        asset == null && matched != null && isMissingHistoryFile(matched);

    final allNotFound =
        visible.isNotEmpty &&
        visible.every((f) => f.status == FileStatus.notFound);
    final missing =
        coverMissing ||
        (locator.isFullyAuthorized && locator.scanned && allNotFound);

    final isVideo = remote?.type == 'video' || matched?.isImage == false;
    final neutralPlaceholder = ColoredBox(
      color: missing
          ? (Theme.of(context).brightness == Brightness.dark
                ? Colors.white10
                : Colors.grey.shade200)
          : SecondaryBg.thumbPlaceholder(context),
      child: Center(
        child: Icon(
          isVideo ? Icons.videocam_outlined : Icons.photo_outlined,
          size: brokenIconSize,
          color: AppTokens.textSecondary,
        ),
      ),
    );

    final hasRemoteCover =
        remote != null &&
        (urlsFor(remote).isNotEmpty ||
            (remote.thumbnailUrl?.isNotEmpty ?? false));
    final fallbackCover = (!coverMissing && hasRemoteCover)
        ? CoverImage(
            item: remote,
            platform: record.platform,
            fit: fit,
            width: width,
            height: height,
            placeholder: neutralPlaceholder,
            errorPlaceholder: neutralPlaceholder,
          )
        : neutralPlaceholder;

    if (asset == null &&
        matched != null &&
        (isCloudOnlyHistoryFile(matched) || isDeletedHistoryFile(matched))) {
      final coordinator = DriveBackupCoordinator.instance;
      final id = coordinator.cloudFileId(record, matched);
      if (id != null) {
        final assetId = DriveBackupCoordinator.assetIdForFile(record, matched);
        if (!matched.isImage && isCloudOnlyHistoryFile(matched) &&
            assetId.endsWith(':main') && (remote?.duration ?? 0) <= 0 &&
            record.id != null && matched.driveFileId == id) {
          unawaited(_recoverDuration(matched, id, assetId));
        }
        return CloudThumbnail(
          assetId: assetId,
          driveFileId: id,
          fit: fit,
          placeholder: neutralPlaceholder,
        );
      }
    }

    if (asset != null && !undecodable) {
      return _withDecodeWarning(
        VerifiedAssetImage(
          asset,
          fallback: fallbackCover,
          placeholder: neutralPlaceholder,
          isOriginal: false,
          thumbnailSize: thumbnailSize,
          fit: fit,
          width: width,
          height: height,
          // Slot identity for the scroll-to-top first-screen probe; records
          // that are not in the DB yet (no id) cannot be matched (build 139).
          diagnosticsKey: record.id != null ? '${record.id}|${asset.id}' : null,
        ),
        record: record,
        itemIndex: itemIndex,
        width: width,
        height: height,
      );
    }

    if (!coverMissing && hasRemoteCover) {
      return _withDecodeWarning(
        fallbackCover,
        record: record,
        itemIndex: itemIndex,
        width: width,
        height: height,
      );
    }

    final isUnlocated = visible.any(
      (f) =>
          f.status == FileStatus.unknown &&
          (f.mediaId == null || f.mediaId!.isEmpty),
    );
    if (!coverMissing &&
        isUnlocated &&
        (locator.isScanning || !locator.scanned)) {
      return ShimmerBox(width: width, height: height);
    }

    return _withDecodeWarning(
      neutralPlaceholder,
      record: record,
      itemIndex: itemIndex,
      width: width,
      height: height,
    );
  }

  /// Adds the "this device cannot display it" strip over a card whose still the
  /// platform decoders reject. Purely presentational: the replacement path is
  /// the viewer's re-download, which asks before deleting the old file.
  Widget _withDecodeWarning(
    Widget child, {
    required HistoryRecord record,
    required int? itemIndex,
    double? width,
    double? height,
  }) {
    final flagged = record.files.any(
      (f) =>
          (itemIndex == null || f.itemIndex == itemIndex) &&
          f.undecodable == true,
    );
    if (!flagged) return child;
    return Stack(
      fit: StackFit.passthrough,
      children: [
        child,
        Positioned(
          left: 0,
          right: 0,
          bottom: 0,
          child: IgnorePointer(
            child: ColoredBox(
              color: Colors.black.withValues(alpha: 0.55),
              child: const Padding(
                padding: EdgeInsets.symmetric(horizontal: 6, vertical: 3),
                child: Text(
                  '本机无法显示此格式',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: Colors.white, fontSize: 10),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// Dark translucent capsule badge (multi count / video duration).
/// Dimmed cover with a progress ring and percent, shown on a history card
/// while its post is still being downloaded.
class DownloadingOverlay extends StatelessWidget {
  const DownloadingOverlay({
    super.key,
    required this.progress,
    this.compact = false,
    this.paused = false,
    this.userPaused,
    this.statusText,
    this.stalled = false,
    this.failed = false,
    this.waitingForNetwork = false,
    this.isFinishing = false,
    this.savingPhase,
    this.partial = false,
    this.failureReason,
    this.transferState,
    this.totalKnown,
    this.onTogglePause,
    this.onTapQueue,
    this.onCancel,
  });

  final double progress;
  final bool compact;

  /// The user paused the download: shows a play icon and "已暂停".
  final bool paused;

  /// Whether pause was initiated by user (vs network/internal interrupt).
  final bool? userPaused;

  /// Explicit status message (e.g. "下载中断 · 等待网络", "自动重试 1/5", "已中断，点继续").
  final String? statusText;

  /// No sign of life for a while: the toggle becomes "retry".
  final bool stalled;
  final bool failed;

  /// The system has no connection: the batch keeps its place in the queue and
  /// resumes by itself, so the overlay explains the wait instead of spinning
  /// silently (v1.11 batch 2). Display only — nothing here pauses anything.
  final bool waitingForNetwork;

  /// Finishing stage: fully downloaded, saving to album/embedding provenance.
  final bool isFinishing;

  /// Sub-phase during finishing (e.g. '写入来源信息' or '复制到相册').
  final String? savingPhase;

  final bool partial;

  /// Short failure reason ("存储空间不足", "空间不足", "HTTP 403", ...) shown in the label.
  final String? failureReason;

  /// Aggregated transfer-pipeline state of the download ('running', 'paused',
  /// 'storage_full', ...); non-null selects the new-pipeline status branch.
  final String? transferState;

  /// Whether the total size is known, so a running download shows a percentage.
  final bool? totalKnown;

  /// Pause / resume (retry when [stalled]); null hides the control.
  final VoidCallback? onTogglePause;

  /// Tap left area to navigate to download queue management.
  final VoidCallback? onTapQueue;

  /// Cancel and discard the download; kept for compatibility (card does not show cancel button).
  final VoidCallback? onCancel;

  @override
  Widget build(BuildContext context) {
    final pct = (progress.clamp(0.0, 1.0) * 100).round();
    final status = resolveDownloadStatus(
      progress: progress,
      statusText: statusText,
      failureReason: failureReason,
      paused: paused,
      userPaused: userPaused,
      isFinishing: isFinishing,
      savingPhase: savingPhase,
      waitingForNetwork: waitingForNetwork,
      stalled: stalled,
      failed: failed,
      partial: partial,
      transferState: transferState,
      totalKnown: totalKnown,
    );

    final String label = status.label;
    final String narrowLabel = status.kind == DownloadStatusKind.downloading
        ? ''
        : status.shortLabel;
    final isStorageFull = status.isStorageFull;

    return LayoutBuilder(
      builder: (context, constraints) {
        final isNarrow = constraints.maxWidth < 130 || compact;
        final barHeight = compact ? 28.0 : 44.0;
        final circleSize = compact ? 18.0 : 26.0;
        final showPercent =
            !isStorageFull && !failed && !waitingForNetwork && !paused;
        final percentText = '$pct%';

        Widget progressWidget;
        if (isStorageFull) {
          progressWidget = Icon(
            Icons.disc_full_outlined,
            size: circleSize,
            color: Colors.orangeAccent,
          );
        } else if (failed) {
          progressWidget = Icon(
            Icons.error_outline,
            size: circleSize,
            color: Colors.amberAccent,
          );
        } else if (waitingForNetwork) {
          progressWidget = Icon(
            Icons.wifi_off_rounded,
            size: circleSize,
            color: Colors.white70,
          );
        } else if (paused) {
          progressWidget = Icon(
            Icons.pause_circle_outline,
            size: circleSize,
            color: Colors.white70,
          );
        } else {
          progressWidget = Stack(
            alignment: Alignment.center,
            children: [
              CircularProgressIndicator(
                value: progress > 0 ? progress.clamp(0.0, 1.0) : null,
                strokeWidth: compact ? 1.5 : 2.0,
                color: Colors.white,
                backgroundColor: Colors.white24,
              ),
              if (showPercent && progress > 0)
                FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 1.5),
                    child: Text(
                      percentText,
                      style: TextStyle(
                        color: Colors.white,
                        fontSize: compact ? 7.0 : 8.5,
                        fontWeight: FontWeight.bold,
                        height: 1.0,
                      ),
                    ),
                  ),
                ),
            ],
          );
        }

        return Semantics(
          label: label,
          child: Container(
            height: barHeight,
            padding: EdgeInsets.symmetric(horizontal: compact ? 4 : 8),
            decoration: BoxDecoration(
              color: Colors.black.withValues(alpha: 0.75),
            ),
            child: Row(
              children: [
                // 4d: Left hit-test area navigates to download management
                Expanded(
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: () {
                      if (onTapQueue != null) {
                        onTapQueue!();
                      } else {
                        Navigator.push(
                          context,
                          MaterialPageRoute<void>(
                            builder: (_) => DownloadQueuePage(),
                          ),
                        );
                      }
                    },
                    child: Row(
                      children: [
                        SizedBox(
                          width: circleSize,
                          height: circleSize,
                          child: progressWidget,
                        ),
                        SizedBox(width: compact ? 4 : 6),
                        Expanded(
                          child: Text(
                            isNarrow ? narrowLabel : label,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              color: Colors.white,
                              fontSize: compact ? 9.0 : 10.5,
                              fontWeight: FontWeight.w600,
                              letterSpacing: -0.3,
                            ),
                          ),
                        ),
                        if (!isNarrow) ...[
                          const SizedBox(width: 2),
                          const Icon(
                            Icons.chevron_right,
                            size: 14,
                            color: Colors.white54,
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
                // 4a, 4b: Right independent pause / resume button (hit target >= 40x40)
                if (onTogglePause != null)
                  _OverlayToggleButton(
                    compact: compact,
                    paused: paused,
                    failed: failed,
                    stalled: stalled,
                    storageFull: isStorageFull,
                    waitingForNetwork: waitingForNetwork,
                    onTap: onTogglePause!,
                  ),
              ],
            ),
          ),
        );
      },
    );
  }
}

class _OverlayToggleButton extends StatefulWidget {
  const _OverlayToggleButton({
    required this.compact,
    required this.paused,
    required this.failed,
    required this.stalled,
    required this.storageFull,
    required this.waitingForNetwork,
    required this.onTap,
  });

  final bool compact;
  final bool paused;
  final bool failed;
  final bool stalled;
  final bool storageFull;
  final bool waitingForNetwork;
  final VoidCallback onTap;

  @override
  State<_OverlayToggleButton> createState() => _OverlayToggleButtonState();
}

class _OverlayToggleButtonState extends State<_OverlayToggleButton> {
  bool? _optimisticPaused;
  bool _busy = false;
  Timer? _fallbackTimer;

  @override
  void dispose() {
    _fallbackTimer?.cancel();
    super.dispose();
  }

  @override
  void didUpdateWidget(covariant _OverlayToggleButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.paused != oldWidget.paused ||
        widget.failed != oldWidget.failed ||
        widget.stalled != oldWidget.stalled ||
        widget.waitingForNetwork != oldWidget.waitingForNetwork) {
      _optimisticPaused = null;
      _busy = false;
      _fallbackTimer?.cancel();
    }
  }

  void _handleTap() {
    if (_busy) return;
    final isToggle = !widget.failed && !widget.stalled && !widget.storageFull;
    setState(() {
      _busy = true;
      if (isToggle) {
        _optimisticPaused = !widget.paused;
      }
    });
    try {
      widget.onTap();
    } catch (_) {
      if (mounted) {
        setState(() {
          _optimisticPaused = null;
          _busy = false;
        });
      }
      return;
    }
    // Optimistic fallback timeout: revert if neither widget updates nor success occurs
    _fallbackTimer?.cancel();
    _fallbackTimer = Timer(const Duration(milliseconds: 1500), () {
      if (mounted && _busy) {
        setState(() {
          _optimisticPaused = null;
          _busy = false;
        });
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final effectivePaused = _optimisticPaused ?? widget.paused;
    final showPlay = effectivePaused;
    final showRefresh = widget.failed || widget.stalled || widget.storageFull;
    final icon = showPlay
        ? Icons.play_arrow_rounded
        : (showRefresh ? Icons.refresh_rounded : Icons.pause_rounded);
    final tip = widget.storageFull
        ? '清理后继续'
        : (showPlay ? '继续下载' : (showRefresh ? '重试' : '暂停下载'));

    final targetSize = widget.compact ? 24.0 : 44.0;
    final iconContainerSize = widget.compact ? 22.0 : 30.0;
    final iconSize = widget.compact ? 14.0 : 18.0;

    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: _handleTap,
      child: Tooltip(
        message: tip,
        child: Container(
          width: targetSize,
          height: targetSize,
          alignment: Alignment.center,
          child: Container(
            width: iconContainerSize,
            height: iconContainerSize,
            decoration: BoxDecoration(
              color: Colors.white.withValues(alpha: 0.18),
              shape: BoxShape.circle,
            ),
            alignment: Alignment.center,
            child: Stack(
              alignment: Alignment.center,
              children: [
                Icon(icon, color: Colors.white, size: iconSize),
                if (_busy)
                  Positioned(
                    right: 0,
                    bottom: 0,
                    child: SizedBox(
                      width: widget.compact ? 6 : 8,
                      height: widget.compact ? 6 : 8,
                      child: const CircularProgressIndicator(
                        strokeWidth: 1.5,
                        color: Colors.white,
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

class DarkBadge extends StatelessWidget {
  const DarkBadge({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.6),
        borderRadius: BorderRadius.circular(8),
      ),
      child: child,
    );
  }
}

/// Multi-image count badge (build 114). One fixed geometry everywhere it is
/// used (list-row thumbnail top-right, waterfall card top-right):
///
/// * fixed height [kHeight] (18dp), never taller for longer numbers;
/// * minimum width equals the height, so a single digit is a perfect circle
///   and two digits grow into a capsule without changing the height;
/// * one fixed [kFontSize] with tabular figures, so "6" and "10" carry the
///   same font size, height and visual weight.
class CountBadge extends StatelessWidget {
  const CountBadge({super.key, required this.count, this.icon = true});

  /// Number to display. Callers skip single-item posts by convention.
  final int count;

  /// Whether the collections glyph sits before the number (waterfall style).
  final bool icon;

  /// Fixed badge height (and minimum width), spec build 114.
  static const double kHeight = 18;

  /// Fixed digit size, spec build 114.
  static const double kFontSize = 11;

  static const TextStyle _text = TextStyle(
    color: Colors.white,
    fontSize: kFontSize,
    fontWeight: FontWeight.w600,
    // Tabular figures: every digit occupies the same advance width, so the
    // badge grows by exactly one digit width from "6" to "10" and the digits
    // keep the same visual weight.
    fontFeatures: [FontFeature.tabularFigures()],
  );

  @override
  Widget build(BuildContext context) {
    final content = icon
        ? Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.collections, color: Colors.white, size: 11),
              const SizedBox(width: 3),
              Text('$count', style: _text),
            ],
          )
        : Text('$count', style: _text);
    return Container(
      height: kHeight,
      constraints: const BoxConstraints(minWidth: kHeight),
      padding: EdgeInsets.symmetric(horizontal: icon ? 6 : 4),
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.6),
        borderRadius: BorderRadius.circular(kHeight / 2),
      ),
      child: content,
    );
  }
}

/// White capsule badge (LIVE / GIF / 视频 type markers).
class WhiteBadge extends StatelessWidget {
  const WhiteBadge({super.key, required this.label});

  final String label;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(
        label,
        style: const TextStyle(
          color: Colors.black,
          fontSize: 10,
          fontWeight: FontWeight.w700,
        ),
      ),
    );
  }
}

String? videoDurationLabel(MediaItem? item) {
  final duration = item?.duration;
  if (duration == null || !duration.isFinite) return null;
  final total = duration.round();
  final mm = (total ~/ 60).toString();
  final ss = (total % 60).toString().padLeft(2, '0');
  return '$mm:$ss';
}

/// Overlays shared by the waterfall cover and the all-media card: item count
/// (top-right), video ▶/duration and LIVE/GIF (top-left).
List<Widget> coverBadges(
  BuildContext context, {
  required MediaItem? cover,
  required int itemCount,
  bool showInfo = true,
  bool notOriginal = false,
}) {
  final widgets = <Widget>[];
  if (notOriginal) {
    // A saved image smaller than the platform's declared size.
    widgets.add(
      const Positioned(
        top: 34,
        left: 8,
        child: DarkBadge(
          child: Text(
            '非原图',
            style: TextStyle(color: Colors.white, fontSize: 10),
          ),
        ),
      ),
    );
  }
  if (showInfo && cover != null) {
    final kind = mediaKindLabel(cover);
    if (kind == 'LIVE' || kind == 'Live 图') {
      widgets.add(
        const Positioned(top: 8, left: 8, child: WhiteBadge(label: 'LIVE')),
      );
    } else if (kind == 'GIF') {
      widgets.add(
        const Positioned(top: 8, left: 8, child: WhiteBadge(label: 'GIF')),
      );
    }
  }

  // Top-right badges: duration (for video) and item count (if > 1)
  final isVideo = showInfo && cover != null && mediaKindLabel(cover) == '视频';
  final videoLabel = isVideo ? videoDurationLabel(cover) : null;
  final hasDuration = isVideo;
  final hasCount = itemCount > 1;

  if (hasDuration || hasCount) {
    widgets.add(
      Positioned(
        top: 8,
        right: 8,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (hasDuration)
              DarkBadge(
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(Icons.play_arrow, color: Colors.white, size: 12),
                    if (videoLabel != null) ...[
                      const SizedBox(width: 2),
                      Text(
                        videoLabel,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 10,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            if (hasDuration && hasCount) const SizedBox(width: 4),
            // build 114: count goes through [CountBadge] so the waterfall
            // label and the list thumbnail badge share one fixed height,
            // font size and tabular-figure digit width.
            if (hasCount) CountBadge(count: itemCount),
          ],
        ),
      ),
    );
  }
  return widgets;
}

/// Small white pill used on list rows (视频 / LIVE / GIF).
String? _historyBadge(MediaItem? item, HistoryFile? file) {
  final label = listTypeBadge(item);
  if (label == '视频' && file != null && isCloudOnlyHistoryFile(file)) {
    return videoDurationLabel(item) ?? label;
  }
  return label;
}

String? listTypeBadge(MediaItem? item) {
  if (item == null) return null;
  if (item.type == 'video') return item.isGif == true ? 'GIF' : '视频';
  if (item.type == 'live') return 'LIVE';
  return null;
}

/// A (record, file) pair identifying one media item to thumbnail.
class HistThumbRef {
  const HistThumbRef(this.record, this.itemIndex);
  final HistoryRecord record;
  final int itemIndex;
}

/// Post card for the 帖子 waterfall: cover keeps its original ratio, with a
/// soft stacked shadow, multi-count / type badges and a bottom gradient label.
/// Says that part of a post is only in the cloud or deleted.
class PartialFilesBadge extends StatelessWidget {
  const PartialFilesBadge({super.key, required this.text});

  final String text;

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
    decoration: BoxDecoration(
      color: Colors.black.withValues(alpha: 0.65),
      borderRadius: BorderRadius.circular(12),
    ),
    child: Text(
      text,
      style: const TextStyle(
        color: Colors.white70,
        fontSize: 10,
        fontWeight: FontWeight.w500,
      ),
    ),
  );
}

class WaterfallPostCard extends StatelessWidget {
  const WaterfallPostCard({
    super.key,
    required this.record,
    this.tagCount = 0,
    this.favorite = false,
    this.partialBadges = const [],
    this.onToggleFavorite,
    required this.onTap,
    this.selectionMode = false,
    this.selected = false,
    this.onLongPress,
    this.onToggleSelect,
    this.downloadProgress,
    this.downloadPaused = false,
    this.downloadUserPaused = false,
    this.downloadStatusText,
    this.downloadStalled = false,
    this.downloadFailed = false,
    this.downloadWaitingForNetwork = false,
    this.downloadIsFinishing = false,
    this.downloadSavingPhase,
    this.downloadFailureReason,
    this.downloadTransferState,
    this.downloadTotalKnown,
    this.onToggleDownload,
    this.onTapQueue,
    this.onCancelDownload,
    this.driveBackupState,
    this.driveBackupProgress,
    this.showDeleted = false,
  });

  final HistoryRecord record;
  final int tagCount;
  final bool favorite;

  /// Shown above the title, never over it.
  final List<Widget> partialBadges;

  /// Null when this card offers no star.
  final VoidCallback? onToggleFavorite;
  final VoidCallback onTap;
  final bool selectionMode;
  final bool selected;
  final VoidCallback? onLongPress;
  final VoidCallback? onToggleSelect;

  /// 0..1 while a download of this post is running, null otherwise.
  final double? downloadProgress;
  final bool downloadPaused;
  final bool downloadUserPaused;
  final String? downloadStatusText;
  final bool downloadStalled;
  final bool downloadFailed;

  /// No system connection: the overlay explains the wait (display only).
  final bool downloadWaitingForNetwork;

  /// Saving to album / finishing stage.
  final bool downloadIsFinishing;
  final String? downloadSavingPhase;

  final String? downloadFailureReason;

  /// Transfer-pipeline scalars forwarded to the overlay so it can resolve the
  /// new-pipeline status (percent label, storage-full, network-wait) without
  /// holding the DownloadBatch itself.
  final String? downloadTransferState;
  final bool? downloadTotalKnown;

  /// Pause / resume (retry when stalled) and cancel of the running download.
  final VoidCallback? onToggleDownload;
  final VoidCallback? onTapQueue;
  final VoidCallback? onCancelDownload;
  final DriveBackupState? driveBackupState;
  final double? driveBackupProgress;
  final bool showDeleted;

  @override
  Widget build(BuildContext context) {
    FrameTimingLog.instance.cardBuilt();
    final probe = FrameTimingLog.instance.probe.value;
    final cover = coverItemFor(record);
    final itemCount = savedMediaEntryCount(
      showDeleted ? record.catalogFilesWithDeleted : record.catalogFiles,
    );
    final title = (record.title?.isNotEmpty == true) ? record.title! : '无标题';
    final radius = BorderRadius.circular(20);
    final toggleFavorite = selectionMode || downloadProgress != null
        ? null
        : onToggleFavorite;

    return GestureDetector(
      onTap: selectionMode ? onToggleSelect : onTap,
      onLongPress: onLongPress,
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          // Back layer: peeks 5px on the right and bottom so the card has a
          // soft stacked shadow on both edges.
          Positioned.fill(
            child: Container(
              decoration: BoxDecoration(
                color: Theme.of(context).cardColor,
                borderRadius: radius,
                boxShadow: [
                  if (probe.shadow) BoxShadow(
                    color: Colors.black.withValues(alpha: 0.14),
                    blurRadius: 10,
                    offset: const Offset(2, 5),
                  ),
                ],
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.only(right: 5, bottom: 5),
            child: ClipRRect(
              borderRadius: radius,
              clipBehavior: probe.clip ? Clip.antiAlias : Clip.none,
              child: AspectRatio(
                aspectRatio: aspectRatioFor(cover),
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    if (probe.image) HistoryThumb(
                      record: record,
                      fit: BoxFit.cover,
                      showDeleted: showDeleted,
                    ),
                    // Bottom dark gradient with platform tag + title.
                    Positioned(
                      left: 0,
                      right: 0,
                      bottom: downloadProgress != null ? 44 : 0,
                      child: Container(
                        padding: EdgeInsets.fromLTRB(
                          10,
                          22,
                          10,
                          tagCount > 0 ? 22 : 10,
                        ),
                        decoration: probe.gradient
                            ? const BoxDecoration(
                                gradient: LinearGradient(
                                  begin: Alignment.topCenter,
                                  end: Alignment.bottomCenter,
                                  colors: [Colors.transparent, Colors.black87],
                                ),
                              )
                            : const BoxDecoration(color: Colors.black54),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Wrap(
                              crossAxisAlignment: WrapCrossAlignment.center,
                              spacing: partialBadges.isEmpty ? 0 : 4,
                              runSpacing: partialBadges.isEmpty ? 0 : 4,
                              children: [
                                PlatformTag(
                                  platform: record.platform,
                                  savedDisplayName: record.platformDisplayName,
                                ),
                                AiLabelBadge(
                                  text: record.aiLabel,
                                  source: record.aiLabelSource,
                                  onMedia: true,
                                ),
                                ...partialBadges,
                              ],
                            ),
                            const SizedBox(height: 4),
                            Padding(
                              // The title never runs under the star.
                              padding: EdgeInsets.only(
                                right: toggleFavorite != null
                                    ? FavoriteStarButton.extent - 10
                                    : 0,
                              ),
                              child: Text(
                                title,
                                // A wide cover makes a low card, without room
                                // for the badges and two lines.
                                maxLines:
                                    partialBadges.isNotEmpty &&
                                        aspectRatioFor(cover) > 1
                                    ? 1
                                    : 2,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 13,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                    ...coverBadges(
                      context,
                      cover: cover,
                      itemCount: itemCount,
                      notOriginal: record.catalogFiles.any(
                        (f) => f.notOriginal,
                      ),
                    ),
                    if (tagCount > 0)
                      Positioned(
                        left: 4,
                        bottom: downloadProgress == null ? 4 : 48,
                        child: _PostTagCount(tagCount),
                      ),
                    if (toggleFavorite != null)
                      Positioned(
                        right: 0,
                        bottom: 0,
                        child: FavoriteStarButton(
                          key: ValueKey('favorite_${record.id}'),
                          favorite: favorite,
                          onMedia: true,
                          onToggle: toggleFavorite,
                        ),
                      ),
                    if (downloadProgress != null)
                      Positioned(
                        left: 0,
                        right: 0,
                        bottom: 0,
                        child: DownloadingOverlay(
                          progress: downloadProgress!,
                          paused: downloadPaused,
                          userPaused: downloadUserPaused,
                          statusText: downloadStatusText,
                          stalled: downloadStalled,
                          failed: downloadFailed,
                          waitingForNetwork: downloadWaitingForNetwork,
                          isFinishing: downloadIsFinishing,
                          savingPhase: downloadSavingPhase,
                          failureReason: downloadFailureReason,
                          transferState: downloadTransferState,
                          totalKnown: downloadTotalKnown,
                          partial: record.savedFiles.isNotEmpty,
                          // Hidden in multi-select so taps keep selecting.
                          onTogglePause: selectionMode
                              ? null
                              : onToggleDownload,
                          onTapQueue: selectionMode ? null : onTapQueue,
                          onCancel: selectionMode ? null : onCancelDownload,
                        ),
                      ),
                    if (!selectionMode &&
                        driveBackupState != null &&
                        DriveBackupBadge.isVisibleState(driveBackupState!))
                      Positioned(
                        top:
                            ((cover != null && mediaKindLabel(cover) == '视频') ||
                                itemCount > 1)
                            ? 34
                            : 8,
                        right: 8,
                        child: DriveBackupBadge(state: driveBackupState!),
                      ),
                    if (selectionMode)
                      Positioned(
                        top: 6,
                        right: 6,
                        child: _SelectionDot(selected: selected),
                      ),
                    if (selectionMode && selected)
                      Positioned.fill(
                        child: IgnorePointer(
                          child: DecoratedBox(
                            decoration: BoxDecoration(
                              borderRadius: radius,
                              border: Border.all(
                                color: AppTokens.primary,
                                width: 2.5,
                              ),
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _SelectionDot extends StatelessWidget {
  const _SelectionDot({required this.selected});
  final bool selected;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 22,
      height: 22,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: selected
            ? AppTokens.primary
            : Colors.black.withValues(alpha: 0.35),
        border: Border.all(color: Colors.white, width: 1.5),
      ),
      child: selected
          ? const Icon(Icons.check, color: Colors.white, size: 14)
          : null,
    );
  }
}

/// Semi-transparent dark format pill for the 全部 view (视频 / LIVE / GIF).
class _TranslucentBadge extends StatelessWidget {
  const _TranslucentBadge({required this.label});
  final String label;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.5),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (label == '视频') ...[
            const Icon(Icons.play_arrow, color: Colors.white, size: 11),
            const SizedBox(width: 1),
          ],
          Text(
            label,
            style: const TextStyle(
              color: Colors.white,
              fontSize: 10,
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
      ),
    );
  }
}

/// Post row for the 帖子 list layout: 76px local thumbnail, platform tag +
/// author, title, file count + saved time, and two row actions.
class ListPostRow extends StatelessWidget {
  const ListPostRow({
    super.key,
    required this.record,
    this.tagCount = 0,
    this.favorite = false,
    this.onToggleFavorite,
    this.searchMatches,
    this.searchTags = const [],
    required this.onTap,
    required this.onReparse,
    required this.onOpenOriginal,
    this.selectionMode = false,
    this.selected = false,
    this.onLongPress,
    this.onToggleSelect,
    this.downloadProgress,
    this.downloadPaused = false,
    this.downloadUserPaused = false,
    this.downloadStatusText,
    this.downloadStalled = false,
    this.downloadFailed = false,
    this.downloadIsFinishing = false,
    this.downloadSavingPhase,
    this.downloadFailureReason,
    this.downloadTransferState,
    this.downloadTotalKnown,
    this.onToggleDownload,
    this.onTapQueue,
    this.onCancelDownload,
    this.driveBackupState,
    this.driveBackupProgress,
    this.showDeleted = false,
    this.cornerBadge = false,
  });

  final HistoryRecord record;
  final int tagCount;
  final bool favorite;

  /// Null when this card offers no star.
  final VoidCallback? onToggleFavorite;
  final List<HistoryFieldMatch>? searchMatches;
  final List<HistoryTag> searchTags;
  final VoidCallback onTap;
  final VoidCallback onReparse;
  final VoidCallback onOpenOriginal;
  final bool selectionMode;
  final bool selected;
  final VoidCallback? onLongPress;
  final VoidCallback? onToggleSelect;

  /// 0..1 while a download of this post is running, null otherwise.
  final double? downloadProgress;
  final bool downloadPaused;
  final bool downloadUserPaused;
  final String? downloadStatusText;
  final bool downloadStalled;
  final bool downloadFailed;
  final bool downloadIsFinishing;
  final String? downloadSavingPhase;
  final String? downloadFailureReason;

  /// Transfer-pipeline scalars forwarded to the overlay (see WaterfallPostCard).
  final String? downloadTransferState;
  final bool? downloadTotalKnown;
  final VoidCallback? onToggleDownload;
  final VoidCallback? onTapQueue;
  final VoidCallback? onCancelDownload;
  final DriveBackupState? driveBackupState;
  final double? driveBackupProgress;
  final bool showDeleted;

  /// A badge covers the bottom right corner; the actions stay above it.
  final bool cornerBadge;

  static const _buttonExtent = 40.0;
  static const _actionsWidth = 2 * _buttonExtent;
  static const _checkboxExtent = 36.0;

  @override
  Widget build(BuildContext context) {
    FrameTimingLog.instance.cardBuilt();
    final cover = coverItemFor(record);
    // Items, never files: a Live photo's still and clip are one item, and this
    // number is what the row says (v1.11 build 59).
    final itemCount = savedMediaEntryCount(
      showDeleted ? record.catalogFilesWithDeleted : record.catalogFiles,
    );
    final title = (record.title?.isNotEmpty == true) ? record.title! : '无标题';
    final badge = _historyBadge(cover, record.visibleFiles.firstOrNull);
    final matches = searchMatches;
    final searching = matches != null;
    final radius = BorderRadius.circular(searching ? 14 : AppTokens.cardRadius);
    final thumbRadius = BorderRadius.circular(searching ? 10 : 16);
    final thumbSize = searching ? 64.0 : 76.0;
    final showStar = onToggleFavorite != null && downloadProgress == null;
    final actionsHeight =
        _buttonExtent +
        (showStar ? FavoriteStarButton.extent : 0) +
        (showStar && cornerBadge ? 14 : 0);

    return Card(
      margin: EdgeInsets.zero,
      shape: RoundedRectangleBorder(borderRadius: radius),
      child: InkWell(
        borderRadius: radius,
        onTap: selectionMode ? onToggleSelect : onTap,
        onLongPress: onLongPress,
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Row(
            crossAxisAlignment: searching
                ? CrossAxisAlignment.start
                : CrossAxisAlignment.center,
            children: [
              if (selectionMode) ...[
                _RowCheckbox(selected: selected),
                const SizedBox(width: _checkboxExtent - _RowCheckbox.size),
              ],
              ClipRRect(
                borderRadius: thumbRadius,
                child: SizedBox(
                  width: thumbSize,
                  height: thumbSize,
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      HistoryThumb(
                        record: record,
                        fit: BoxFit.cover,
                        showDeleted: showDeleted,
                      ),
                      if (downloadProgress != null)
                        Positioned(
                          left: 0,
                          right: 0,
                          bottom: 0,
                          child: DownloadingOverlay(
                            progress: downloadProgress!,
                            compact: true,
                            paused: downloadPaused,
                            userPaused: downloadUserPaused,
                            statusText: downloadStatusText,
                            stalled: downloadStalled,
                            failed: downloadFailed,
                            isFinishing: downloadIsFinishing,
                            savingPhase: downloadSavingPhase,
                            failureReason: downloadFailureReason,
                            transferState: downloadTransferState,
                            totalKnown: downloadTotalKnown,
                            partial: record.savedFiles.isNotEmpty,
                            onTogglePause: selectionMode
                                ? null
                                : onToggleDownload,
                            onTapQueue: selectionMode ? null : onTapQueue,
                            onCancel: selectionMode ? null : onCancelDownload,
                          ),
                        ),
                      if (badge != null)
                        Positioned(
                          top: 4,
                          left: 4,
                          child: WhiteBadge(label: badge),
                        ),
                      // Cloud-backup badge sits at the bottom-right corner
                      // (build 105 spec).
                      if (!searching &&
                          !selectionMode &&
                          driveBackupState != null &&
                          DriveBackupBadge.isVisibleState(driveBackupState!))
                        Positioned(
                          right: 4,
                          bottom: 4,
                          child: DriveBackupBadge(state: driveBackupState!),
                        ),
                      // build 114: item count moved from the bottom-right
                      // (where it stacked over the cloud badge) to the
                      // top-right, one fixed geometry via [CountBadge]. On the
                      // 76dp list thumbnail the corners never meet: top row
                      // (type pill vs count) and bottom row (cloud) are at
                      // least 22dp apart vertically.
                      if (!searching && tagCount > 0)
                        Positioned(
                          left: 4,
                          bottom: 4,
                          child: _PostTagCount(tagCount),
                        ),
                      if (searching && itemCount > 0)
                        Positioned(
                          right: 4,
                          bottom: 4,
                          child: _TranslucentBadge(label: '$itemCount 项'),
                        ),
                      if (!searching && itemCount > 1)
                        Positioned(
                          top: 4,
                          right: 4,
                          child: CountBadge(count: itemCount, icon: false),
                        ),
                    ],
                  ),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: searching
                    ? _searchDetails(context, title, matches)
                    : Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Row(
                            children: [
                              Wrap(
                                crossAxisAlignment: WrapCrossAlignment.center,
                                children: [
                                  PlatformTag(
                                    platform: record.platform,
                                    savedDisplayName:
                                        record.platformDisplayName,
                                  ),
                                  AiLabelBadge(
                                    text: record.aiLabel,
                                    source: record.aiLabelSource,
                                  ),
                                ],
                              ),
                              const SizedBox(width: 6),
                              Flexible(
                                child: Text(
                                  record.authorName ?? '',
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    fontSize: 12,
                                    color: AppTokens.textSecondary,
                                  ),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 4),
                          Text(
                            title,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 15,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          const SizedBox(height: 4),
                          Text(
                            '$itemCount 项 · ${formatSavedAt(record.createdAt)}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 12,
                              color: AppTokens.textSecondary,
                            ),
                          ),
                        ],
                      ),
              ),
              // Selecting must not move the list: the space of the actions stays,
              // less the width the checkbox took, so the title wraps the same
              // and the row keeps its height.
              if (selectionMode && !searching)
                SizedBox(
                  width: 4 + _actionsWidth - _checkboxExtent,
                  height: actionsHeight,
                ),
              if (!selectionMode && !searching) ...[
                const SizedBox(width: 4),
                SizedBox(
                  width: _actionsWidth,
                  height: actionsHeight,
                  child: Column(
                    children: [
                      if (showStar)
                        FavoriteStarButton(
                          key: ValueKey('favorite_${record.id}'),
                          favorite: favorite,
                          onToggle: onToggleFavorite!,
                        ),
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          IconButton(
                            visualDensity: VisualDensity.compact,
                            iconSize: 18,
                            constraints: const BoxConstraints.tightFor(
                              width: 32,
                              height: 32,
                            ),
                            padding: EdgeInsets.zero,
                            icon: const Icon(Icons.refresh),
                            tooltip: '重新解析',
                            onPressed: onReparse,
                          ),
                          IconButton(
                            visualDensity: VisualDensity.compact,
                            iconSize: 18,
                            constraints: const BoxConstraints.tightFor(
                              width: 32,
                              height: 32,
                            ),
                            padding: EdgeInsets.zero,
                            icon: const Icon(Icons.open_in_new),
                            tooltip: '打开原帖',
                            onPressed: onOpenOriginal,
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _searchDetails(
    BuildContext context,
    String title,
    List<HistoryFieldMatch> matches,
  ) {
    final colors = Theme.of(context).colorScheme;
    final author = record.authorName ?? '';
    final platform =
        record.platformDisplayName ??
        SiteRegistry.current.byId(record.platform)?.displayName ??
        record.platform;
    final filename = matches
        .where((match) => match.field == HistorySearchField.filename)
        .firstOrNull;
    final caption = record.caption ?? '';
    final hasCaptionHit = matches.any((match) => match.captionOffset != null);
    final useCaption = hasCaptionHit || filename == null;
    final summaryStyle = TextStyle(
      fontSize: 13,
      height: 1.45,
      color: colors.onSurfaceVariant,
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: 4,
      children: [
        historySearchText(
          context,
          title,
          matches.where((match) => match.field == HistorySearchField.title),
          style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
          maxLines: 2,
        ),
        historySearchText(
          context,
          author,
          matches.where((match) => match.field == HistorySearchField.author),
          suffix: author.isEmpty ? platform : ' · $platform',
          style: TextStyle(fontSize: 12, color: colors.onSurfaceVariant),
          maxLines: 1,
        ),
        if (useCaption && caption.isNotEmpty)
          HistorySearchSummary(
            platform: record.platform,
            caption: caption,
            matches: matches,
            style: summaryStyle,
          )
        else if (!useCaption)
          historySearchText(
            context,
            filename.text,
            matches.where(
              (match) => match.field == HistorySearchField.filename,
            ),
            prefix: '文件：',
            style: summaryStyle,
            maxLines: 2,
          ),
        if (searchTags.isNotEmpty || matches.isNotEmpty)
          HistorySearchTags(tags: searchTags, matches: matches),
      ],
    );
  }
}

class _PostTagCount extends StatelessWidget {
  const _PostTagCount(this.count);

  final int count;

  @override
  Widget build(BuildContext context) => Semantics(
    label: '$count 个标签',
    excludeSemantics: true,
    child: DecoratedBox(
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: .55),
        borderRadius: BorderRadius.circular(9),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          spacing: 2,
          children: [
            Icon(Icons.label_outline, size: 10, color: AppTokens.tagPurple.$2),
            Text(
              '$count',
              style: TextStyle(fontSize: 10, color: AppTokens.tagPurple.$2),
            ),
          ],
        ),
      ),
    ),
  );
}

class _RowCheckbox extends StatelessWidget {
  const _RowCheckbox({required this.selected});
  final bool selected;

  static const size = 24.0;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: selected ? AppTokens.primary : Colors.transparent,
        border: Border.all(
          color: selected ? AppTokens.primary : AppTokens.textSecondary,
          width: 1.5,
        ),
      ),
      child: selected
          ? const Icon(Icons.check, color: Colors.white, size: 16)
          : null,
    );
  }
}

/// Single-media card for the 全部 view: pure cover, no title / overlay.
class AllMediaCard extends StatelessWidget {
  const AllMediaCard({
    super.key,
    required this.record,
    required this.itemIndex,
    required this.onTap,
    this.selectionMode = false,
    this.searchLayout = false,
    this.filenameMatch = false,
    this.selected = false,
    this.favorite = false,
    this.onLongPress,
    this.onToggleSelect,
    this.isDeleted = false,
    this.canRecover = false,
    this.onRecover,
  });

  final HistoryRecord record;
  final int itemIndex;
  final VoidCallback onTap;
  final bool selectionMode;
  final bool searchLayout;
  final bool filenameMatch;
  final bool selected;
  final VoidCallback? onLongPress;
  final VoidCallback? onToggleSelect;
  final bool isDeleted;
  final bool canRecover;

  /// Shown only; the star of a single picture cannot be tapped.
  final bool favorite;
  final VoidCallback? onRecover;

  @override
  Widget build(BuildContext context) {
    FrameTimingLog.instance.cardBuilt();
    final probe = FrameTimingLog.instance.probe.value;
    final item = allMediaItemFor(record, itemIndex);
    final radius = BorderRadius.circular(searchLayout ? 8 : 16);
    final filename = record.files
        .where((file) => file.itemIndex == itemIndex)
        .firstOrNull
        ?.filename;
    final badge = _historyBadge(item,
        record.visibleFiles.where((file) => file.itemIndex == itemIndex).firstOrNull);

    return GestureDetector(
      onTap: selectionMode ? onToggleSelect : onTap,
      onLongPress: onLongPress,
      child: ClipRRect(
        borderRadius: radius,
        clipBehavior: probe.clip ? Clip.antiAlias : Clip.none,
        child: AspectRatio(
          aspectRatio: searchLayout ? 1 : aspectRatioFor(item),
          child: Stack(
            fit: StackFit.expand,
            children: [
              if (probe.image) Opacity(
                opacity: isDeleted ? 0.55 : 1.0,
                child: HistoryThumb(
                  record: record,
                  itemIndex: itemIndex,
                  fit: BoxFit.cover,
                  showDeleted: isDeleted,
                ),
              ),
              if (isDeleted)
                const Positioned(
                  top: 6,
                  right: 6,
                  child: _TranslucentBadge(label: '已删除'),
                ),
              if (isDeleted && !selectionMode && onRecover != null)
                Positioned(
                  right: 6,
                  bottom: 6,
                  child: ValueListenableBuilder<DriveBackupState>(
                    valueListenable: DriveBackupCoordinator.instance
                        .postStateListenable(record.platform, record.postId),
                    builder: (context, _, _) {
                      final label = DriveBackupCoordinator.instance
                          .restoreActionLabel(record, itemIndex: itemIndex);
                      return Material(
                        color: canRecover
                            ? Theme.of(context).colorScheme.primaryContainer
                            : Theme.of(
                                context,
                              ).colorScheme.surfaceContainerHighest,
                        borderRadius: BorderRadius.circular(12),
                        child: InkWell(
                          key: Key('unhide_media_${record.postId}_$itemIndex'),
                          borderRadius: BorderRadius.circular(12),
                          onTap: canRecover && label == null ? onRecover : null,
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 3,
                            ),
                            child: Text(
                              label ?? (canRecover ? '找回' : '无法找回'),
                              style: TextStyle(
                                fontSize: 11,
                                fontWeight: FontWeight.w600,
                                color: canRecover
                                    ? Theme.of(
                                        context,
                                      ).colorScheme.onPrimaryContainer
                                    : Theme.of(context).disabledColor,
                              ),
                            ),
                          ),
                        ),
                      );
                    },
                  ),
                ),
              if (favorite && !(isDeleted && onRecover != null))
                Positioned(
                  right: 6,
                  bottom: 6,
                  child: IgnorePointer(
                    child: Semantics(
                      label: '已收藏',
                      child: const FavoriteStar(
                        favorite: true,
                        size: 18,
                        onMedia: true,
                      ),
                    ),
                  ),
                ),
              if (badge != null)
                Positioned(
                  top: 6,
                  left: 6,
                  child: _TranslucentBadge(label: badge),
                ),
              if (record.visibleFiles.any(
                (f) => f.itemIndex == itemIndex && f.notOriginal,
              ))
                const Positioned(
                  top: 30,
                  left: 6,
                  child: _TranslucentBadge(label: '非原图'),
                ),
              if (record.aiLabel != null)
                Positioned(
                  bottom: 6,
                  left: 6,
                  child: AiLabelBadge(
                    text: record.aiLabel,
                    source: record.aiLabelSource,
                    onMedia: true,
                  ),
                ),
              if (selectionMode)
                Positioned(
                  top: 6,
                  right: 6,
                  child: _SelectionDot(selected: selected),
                ),
              if (selectionMode && selected)
                Positioned.fill(
                  child: IgnorePointer(
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        borderRadius: radius,
                        border: Border.all(
                          color: AppTokens.primary,
                          width: 2.5,
                        ),
                      ),
                    ),
                  ),
                ),
              if (searchLayout &&
                  filename != null &&
                  !isDeleted &&
                  record.aiLabel == null)
                Positioned(
                  left: 4,
                  right: favorite ? 26 : 4,
                  bottom: 4,
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 4,
                        vertical: 1,
                      ),
                      decoration: BoxDecoration(
                        color: Colors.black54,
                        borderRadius: BorderRadius.circular(4),
                      ),
                      child: Text(
                        filename,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 9,
                        ),
                      ),
                    ),
                  ),
                ),
              if (filenameMatch)
                Positioned.fill(
                  child: IgnorePointer(
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        border: Border.all(
                          color: HistorySearchMatches.amber(context),
                          width: 2,
                        ),
                        borderRadius: radius,
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Creator card for the 创作者 view: 2x2 cover grid + name + counts.
class CreatorCard extends StatelessWidget {
  const CreatorCard({
    super.key,
    required this.authorName,
    required this.platform,
    this.savedDisplayName,
    required this.postCount,
    required this.itemCount,
    required this.thumbs,
    required this.onTap,
  });

  final String authorName;
  final String platform;
  final String? savedDisplayName;
  final int postCount;

  /// Items across this creator's posts (a Live photo counts once).
  final int itemCount;
  final List<HistThumbRef> thumbs;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    FrameTimingLog.instance.cardBuilt();
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _CoverGrid(thumbs),
          const SizedBox(height: 8),
          Text(
            authorName.isEmpty ? '未知作者' : authorName,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w700),
          ),
          const SizedBox(height: 4),
          Row(
            children: [
              PlatformTag(
                platform: platform,
                savedDisplayName: savedDisplayName,
              ),
              const SizedBox(width: 6),
              Flexible(
                child: Text(
                  '$postCount 帖 · $itemCount 项',
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 12,
                    color: AppTokens.textSecondary,
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// The rounded 2x2 covers of a creator or a tag.
class _CoverGrid extends StatelessWidget {
  const _CoverGrid(this.thumbs, {this.showDeleted = false});

  final List<HistThumbRef> thumbs;
  final bool showDeleted;

  @override
  Widget build(BuildContext context) => ClipRRect(
        borderRadius: BorderRadius.circular(20),
        child: AspectRatio(
          aspectRatio: 1,
          child: Column(
            children: [
              Expanded(
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Expanded(
                      child: _CreatorCell(
                        showDeleted: showDeleted,
                        ref: thumbs.isNotEmpty ? thumbs[0] : null,
                      ),
                    ),
                    const SizedBox(width: 1),
                    Expanded(
                      child: _CreatorCell(
                        showDeleted: showDeleted,
                        ref: thumbs.length > 1 ? thumbs[1] : null,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 1),
              Expanded(
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Expanded(
                      child: _CreatorCell(
                        showDeleted: showDeleted,
                        ref: thumbs.length > 2 ? thumbs[2] : null,
                      ),
                    ),
                    const SizedBox(width: 1),
                    Expanded(
                      child: _CreatorCell(
                        showDeleted: showDeleted,
                        ref: thumbs.length > 3 ? thumbs[3] : null,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      );
}

/// Tag card for the 标签 view: covers of the newest posts, name and count.
class TagCard extends StatelessWidget {
  const TagCard({
    super.key,
    required this.name,
    required this.postCount,
    required this.thumbs,
    required this.onTap,
    this.onLongPress,
    this.favorite = false,
    this.untagged = false,
    this.showDeleted = false,
  });

  final String name;
  final int postCount;

  /// One picture per post.
  final List<HistThumbRef> thumbs;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;
  final bool favorite;
  final bool untagged;
  final bool showDeleted;

  @override
  Widget build(BuildContext context) {
    FrameTimingLog.instance.cardBuilt();
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      onLongPress: onLongPress,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _CoverGrid(thumbs, showDeleted: showDeleted),
          const SizedBox(height: 8),
          Row(
            spacing: 4,
            children: [
              if (favorite)
                const FavoriteStar(favorite: true, size: 16)
              else
                Icon(
                  untagged ? Icons.label_off_outlined : Icons.label_outline,
                  size: 16,
                  color: untagged
                      ? AppTokens.textSecondary
                      : AppTokens.selectionActionColor(
                          context,
                          HistorySelectionActionKind.tag,
                        ),
                ),
              Expanded(
                child: Text(
                  name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            '$postCount 个帖子',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              fontSize: 12,
              color: AppTokens.textSecondary,
            ),
          ),
        ],
      ),
    );
  }
}

class _CreatorCell extends StatelessWidget {
  const _CreatorCell({required this.ref, this.showDeleted = false});
  final HistThumbRef? ref;
  final bool showDeleted;

  @override
  Widget build(BuildContext context) {
    final r = ref;
    if (r == null) {
      return ColoredBox(color: SecondaryBg.beige(context));
    }
    return HistoryThumb(
      record: r.record,
      itemIndex: r.itemIndex,
      fit: BoxFit.cover,
      brokenIconSize: 16,
      showDeleted: showDeleted,
      // A cell of the 2×2 grid: the small tier, shared with the thumbnail
      // strip and the parse page (v1.11 batch 3).
      thumbnailSize: LocalThumbnailTiers.small,
    );
  }
}
