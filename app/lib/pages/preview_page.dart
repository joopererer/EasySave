// Preview page: 2-column grid, collapsible caption, ordered selection,
// fullscreen viewing, and saving through the download panel.

import 'dart:async';

import 'package:flutter/material.dart';
import '../widgets/ai_label_badge.dart';
import 'package:flutter/services.dart';
import 'package:photo_manager/photo_manager.dart';

import '../core/dev_log.dart';
import '../core/models.dart';
import '../services/download_manager.dart';
import '../services/download_claims.dart';
import '../services/gallery_locator_service.dart';
import '../services/history_db.dart';
import '../services/drive_backup_state.dart' show DriveBackupCoordinator;
import '../services/host_bridge.dart';
import '../services/preview_files.dart';
import '../services/media_request_policy.dart';
import '../services/preview_route_observer.dart';
import '../theme/app_theme.dart';
import '../widgets/download_sheet.dart';
import '../widgets/download_tags.dart';
import '../widgets/gallery_browser.dart';
import '../widgets/shared.dart';
import '../widgets/verified_asset_image.dart';

class PreviewItemCover extends StatelessWidget {
  const PreviewItemCover({
    super.key,
    required this.item,
    required this.platform,
    this.asset,
    this.verifyExistence,
  });

  final MediaItem item;
  final String platform;
  final AssetEntity? asset;
  final Future<bool> Function(String)? verifyExistence;

  @override
  Widget build(BuildContext context) {
    final remote = CoverImage(item: item, platform: platform);
    final local = asset;
    return local == null
        ? remote
        : VerifiedAssetImage(
            local,
            fallback: remote,
            verifyExistence: verifyExistence,
          );
  }
}

class PreviewPage extends StatefulWidget {
  const PreviewPage({
    super.key,
    required this.post,
    this.rawImages = const [],
    this.onSaved,
    this.initialSelection,
    this.preferMissing = false,
  });

  final ParsedPost post;
  final List<RawImageEntry> rawImages;

  /// Called once a save (or local association) succeeds, so the caller can
  /// clear the paste box.
  final VoidCallback? onSaved;

  /// Item indices to tick on open. Null (the default) ticks everything, which
  /// is what a fresh parse wants; a re-download of missing items passes only
  /// those, so the user can still adjust the selection before saving
  /// (v1.11 batch 4).
  final Set<int>? initialSelection;
  final bool preferMissing;

  /// Rebuild a post from a stored history record (shared by the history
  /// list and the home "recent" cards).
  static ParsedPost postFromRecord(HistoryRecord record) => record.toPost();

  /// The only way preview pages should be pushed: the route carries a name
  /// and the post id so [PreviewRouteObserver] can tell from the real page
  /// stack which post's preview is on screen.
  static Route<void> route({
    required ParsedPost post,
    List<RawImageEntry> rawImages = const [],
    VoidCallback? onSaved,
    Set<int>? initialSelection,
    bool preferMissing = false,
  }) {
    return MaterialPageRoute<void>(
      settings: RouteSettings(name: kPreviewRouteName, arguments: post.id),
      builder: (_) => PreviewPage(
        post: post,
        rawImages: rawImages,
        onSaved: onSaved,
        initialSelection: initialSelection,
        preferMissing: preferMissing,
      ),
    );
  }

  static Future<void> open(BuildContext context, {
    required ParsedPost post,
    List<RawImageEntry> rawImages = const [],
    VoidCallback? onSaved,
    Set<int>? initialSelection,
    bool preferMissing = false,
  }) async {
    if (PreviewRouteObserver.instance.revealPreview(post.id)) return;
    await Navigator.of(context).push(route(
      post: post,
      rawImages: rawImages,
      onSaved: onSaved,
      initialSelection: initialSelection,
      preferMissing: preferMissing,
    ));
  }

  @override
  State<PreviewPage> createState() => _PreviewPageState();
}

class _PreviewPageState extends State<PreviewPage> {
  late ParsedPost _post = widget.post;
  late final List<int> _order = _initialOrder();
  bool _selectionEdited = false;

  /// Everything is ticked by default; a re-download of missing items passes the
  /// indices to tick instead (v1.11 batch 4).
  List<int> _initialOrder() {
    final preselected = widget.initialSelection;
    final all = [for (var i = 0; i < widget.post.items.length; i++) i];
    if (preselected == null) return all;
    final wanted = <int>[
      for (final index in all)
        if (preselected.contains(index)) index,
    ];
    // An empty result would leave the 保存 button dead on a page the user just
    // asked to resave: fall back to the whole post.
    return wanted.isEmpty ? all : wanted;
  }
  Set<int> _downloaded = {};
  Map<int, AssetEntity> _localAssets = {};
  Map<int, AssetEntity> _localMotions = {};
  // Thumbnails only start fetching after the push transition settles:
  // firing N concurrent original-size downloads inside the animation
  // starves the raster thread and freezes the transition mid-way.
  bool _imagesReady = false;

  /// Unfinished (or just failed) batch of this post, from both engines.
  DownloadBatch? _activeBatch;
  Timer? _batchPoll;
  bool _batchBusy = false;

  Future<void> _refreshBatch() async {
    if (!mounted || _batchBusy) return;
    try {
      final batches = await DownloadManager.instance.liveBatches();
      final found = previewBatchForPost(batches, _post.platform, _post.id);
      if (!mounted) return;
      setState(() => _activeBatch = found);
    } catch (_) {
      // The strip is a convenience; ignore lookup errors.
    }
  }

  Future<void> _batchAction(Future<void> Function(DownloadBatch b) act) async {
    final batch = _activeBatch;
    if (batch == null || _batchBusy) return;
    setState(() => _batchBusy = true);
    try {
      await act(batch);
    } finally {
      if (mounted) setState(() => _batchBusy = false);
      await _refreshBatch();
    }
  }

  Widget _downloadStrip() {
    if (_saving) {
      return Padding(
        padding: const EdgeInsets.all(12),
        child: Column(children: [
          for (final index in _order)
            Text('第 ${index + 1} 项 · 正在准备保存'),
          const LinearProgressIndicator(),
        ]),
      );
    }
    final batch = _activeBatch;
    if (batch == null) return const SizedBox.shrink();
    final running = !batch.isTerminal;
    final stalled =
        running && batch.isStalledAt(DateTime.now().millisecondsSinceEpoch);
    final pct = (batch.progress * 100).round();
    final text = running
        ? (stalled ? '下载已停滞 · $pct%' : '下载中 · $pct%')
        : '${batch.itemFailed} 项下载失败';
    return Material(
      color: Theme.of(context).colorScheme.surfaceContainerHighest,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 8, 8),
        child: Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(text, style: const TextStyle(fontSize: 13)),
                  if (running) ...[
                    const SizedBox(height: 4),
                    LinearProgressIndicator(
                      value: batch.progress > 0 ? batch.progress : null,
                      semanticsLabel: '下载进度 $pct%',
                    ),
                  ],
                ],
              ),
            ),
            if (running || stalled)
              TextButton(
                onPressed: _batchBusy
                    ? null
                    : () => _batchAction(
                        (b) => DownloadManager.instance.removeBatch(b),
                      ),
                child: const Text('取消下载'),
              ),
            if (stalled || !running)
              TextButton(
                onPressed: _batchBusy
                    ? null
                    : () => _batchAction((b) async {
                        final owned = await DownloadManager.instance.forceAdopt(
                          b,
                        );
                        await DownloadManager.instance.retryBatch(owned);
                      }),
                child: const Text('重试'),
              ),
          ],
        ),
      ),
    );
  }

  @override
  void dispose() {
    _imageReadyTimer?.cancel();
    GalleryLocatorService.instance.removeListener(_checkDownloaded);
    _batchPoll?.cancel();
    DownloadManager.instance.removeListener(_refreshBatch);
    PreviewFiles.instance.closeSession();
    super.dispose();
  }

  @override
  void initState() {
    super.initState();
    // Reopening the same video from this page reuses its file.
    PreviewFiles.instance.openSession();
    unawaited(_loadTags());
    DownloadManager.instance.addListener(_refreshBatch);
    _batchPoll = Timer.periodic(
      const Duration(seconds: 2),
      (_) => _refreshBatch(),
    );
    _refreshBatch();
    GalleryLocatorService.instance.addListener(_checkDownloaded);
    _checkDownloaded();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _imageReadyTimer = Timer(const Duration(milliseconds: 350), () {
        if (mounted) setState(() => _imagesReady = true);
      });
    });
  }

  Timer? _imageReadyTimer;

  Future<void>? _localCheck;
  Future<void> _checkDownloaded() => _localCheck ??= _readDownloaded().whenComplete(() => _localCheck = null);

  Future<void> _readDownloaded() async {
    try {
      final db = await HistoryDb.instance();
      final merged = await db.mergeParsedPost(_post);
      if (!mounted) return;
      setState(() => _post = merged);
    } catch (_) {}

    final assets = await GalleryLocatorService.instance.matchPostItems(
      _post, includeDeleted: widget.preferMissing,
    );
    final motions = _post.items.any((item) => item.type == 'live')
        ? await GalleryLocatorService.instance.matchPostItems(
            _post,
            liveVideoOnly: true,
            includeDeleted: widget.preferMissing,
          )
        : <int, AssetEntity>{};
    if (!mounted) return;
    setState(() {
      _localAssets = assets;
      _localMotions = motions;
      _downloaded = assets.keys.toSet();
      if (_post.items.length == 1) {
        _order
          ..clear()
          ..add(0);
      } else if (widget.preferMissing && !_selectionEdited) {
        _order
          ..clear()
          ..addAll([
            for (var index = 0; index < _post.items.length; index++)
              if (!_downloaded.contains(index)) index,
          ]);
      }
    });
  }

  bool get _selected => _order.isNotEmpty;

  String _badgeFor(MediaItem item) {
    if (item.type == 'video') {
      if (item.isGif == true) return 'GIF';
      final duration = item.duration;
      if (duration != null && duration.isFinite) {
        final total = duration.round();
        final mm = (total ~/ 60).toString();
        final ss = (total % 60).toString().padLeft(2, '0');
        return '▶ $mm:$ss';
      }
      return '▶';
    }
    if (item.type == 'live') return 'LIVE';
    return '';
  }

  void _toggle(int index) {
    if (_post.items.length == 1) return;
    setState(() {
      _selectionEdited = true;
      if (_order.contains(index)) {
        _order.remove(index);
      } else {
        _order.add(index);
      }
    });
  }

  void _viewFullscreen(int index) async {
    final result = await Navigator.of(context).push<bool>(
      MaterialPageRoute<bool>(
        builder: (_) => GalleryBrowserPage(
          items: [
            for (var i = 0; i < _post.items.length; i++)
              GalleryBrowserItem.fromMediaItem(
                _post.items[i],
                index: i,
                itemIndex: i + 1,
                cachePostId: _post.id,
                asset: _localAssets[i],
                liveVideoAsset: _localMotions[i],
                filename: _post.items[i].localFilename,
                status: FileStatus.found,
              ),
          ],
          initialIndex: index,
          playInitialVideo: _post.items[index].type == 'video',
          authorName: _post.author.name ?? '',
          title: _post.title ?? _post.id,
          platform: _post.platform,
          postUrl: _post.url,
          aiLabel: _post.aiLabel?.text,
          aiLabelSource: _post.aiLabel?.source,
          showSave: true,
          selectedIndices: _order.toSet(),
          onSelectionChanged: (set) {
            if (_post.items.length == 1 || !mounted) return;
            setState(() {
              _selectionEdited = true;
              _order.removeWhere((i) => !set.contains(i));
              for (final i in set) {
                if (!_order.contains(i)) _order.add(i);
              }
            });
          },
        ),
      ),
    );
    // The viewer's 保存 button closes with true: start the save from here.
    if (result == true && mounted) {
      await _save();
    }
  }

  HistoryTagCatalog _tags = const HistoryTagCatalog();
  List<Object> _choices = [];
  String get _tagKey => DriveBackupCoordinator.postKey(_post.platform, _post.id);

  Future<void> _loadTags() async {
    try {
      final catalog = await (await HistoryDb.instance()).downloadTagCatalog(_tagKey);
      if (mounted) setState(() => _tags = catalog);
    } catch (_) {
      // Tag suggestions must not block saving media.
    }
  }

  Future<bool> _tagLocal(String token, DownloadTagDraft draft) async {
    try {
      final skipped = await (await HistoryDb.instance()).appendDownloadTags(_tagKey, token, draft);
      if (mounted) {
        setState(() => _choices = []);
        unawaited(_loadTags());
        if (skipped > 0) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(downloadTagLimitMessage(skipped))),
          );
        }
      }
      return true;
    } catch (_) {
      logDownloadTags(DownloadTagReason.failed, skipped: draft.order.length);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: const Text('标签未添加'),
          action: SnackBarAction(label: '重试添加', onPressed: () => _tagLocal(token, draft)),
        ));
      }
      return false;
    }
  }

  bool _saving = false;
  Future<void> _save() async {
    if (_order.isEmpty || _saving) return;
    setState(() => _saving = true);
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(const SnackBar(content: Text('正在处理保存请求')));
    try {
      await _saveSelection();
    } on AlreadyDownloading catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(e.toString())));
      }
    } on MediaPolicyException {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('该资源地址不在允许范围内')));
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('保存失败：$e')));
      }
    } finally {
      if (mounted) {
        setState(() => _saving = false);
        await _refreshBatch();
      }
    }
  }

  Future<void> _saveSelection() async {
    final watch = Stopwatch()..start();
    final locator = GalleryLocatorService.instance;
    // Re-check which selected items are already in the album right before
    // saving: those are associated with the history record instead of being
    // downloaded again. The album scan happens once and the result is reused
    // for the association write, so the two steps cannot disagree.
    final matches = await locator.matchPostItems(
      _post, includeDeleted: widget.preferMissing,
    );
    unawaited(DevLog.write('V16DL', 'event=prepare stage=local-match ms=${watch.elapsedMilliseconds}'));
    final draft = DownloadTagDraft.fromChoices(_choices);
    final downloaded = matches.keys.toSet();
    if (draft.order.isNotEmpty && _order.any((i) =>
        downloaded.contains(i) && _post.items[i].type == 'live')) {
      final motions = await locator.matchPostItems(_post,
          liveVideoOnly: true, includeDeleted: widget.preferMissing);
      downloaded.removeWhere((i) => _post.items[i].type == 'live' &&
          (matches[i]?.type != AssetType.image || motions[i]?.type != AssetType.video));
    }
    final toAssociate = _order.where(downloaded.contains).toList();
    final toDownload = _order.where((i) => !downloaded.contains(i)).toList();
    if (!mounted) return;

    DevLog.write(
      'V16DL', // i18n:ignore 日志
      'save plan post=${DevLog.shortHash(_post.id)} selected=${_order.length} '
          'associate=${toAssociate.length} download=${toDownload.length}',
    );

    var associated = 0;
    if (toAssociate.isNotEmpty) {
      associated = await locator.associateExisting(
        _post,
        toAssociate,
        // The user pressed "保存": the post must be back in the history, even
        // if they had deleted the record before.
        restoreDeleted: true,
        matches: matches,
      );
      unawaited(DevLog.write('V16DL', 'event=prepare stage=associate-db ms=${watch.elapsedMilliseconds}'));
    }
    if (!mounted) return;

    final localTags = associated > 0 && draft.order.isNotEmpty;
    final tagsOk = !localTags || await _tagLocal(
      'local-${DateTime.now().microsecondsSinceEpoch}', draft);
    if (!mounted) return;
    // Everything was already local: just link the records and go back.
    if (toDownload.isEmpty) {
      widget.onSaved?.call();
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('已将 $associated 项本地内容关联到历史记录')));
      // Notify history page to refresh
      HostBridge.historyRevision.value = HostBridge.historyRevision.value + 1;
      if (tagsOk) Navigator.of(context).pop(true);
      return;
    }

    final batch = await DownloadSheet.show(context, _post, toDownload,
        tags: localTags ? DownloadTagDraft.empty : draft);
    if (!mounted || batch == null) return;
    // User chose "后台下载": the batch keeps running, stay on the preview.
    if (!batch.isTerminal) return;

    // Every number in these prompts counts items, not files (v1.11 build 58):
    // a Live photo's still and clip are one saved item, and one failed half
    // fails the item — so 「已保存 N 项」 and 「N 项保存失败」 agree with the
    // bubble, the notification and the panel.
    final failed = batch.itemFailed;
    final done = batch.itemDone;
    if (failed == 0 && done > 0) {
      widget.onSaved?.call();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            associated > 0
                ? '已保存 $done 项，并关联 $associated 项本地内容'
                : '已保存 $done 项到相册',
          ),
        ),
      );
      // Notify history page to refresh
      HostBridge.historyRevision.value = HostBridge.historyRevision.value + 1;
      Navigator.of(context).pop(true);
      return;
    }

    if (failed > 0) {
      // Keep the preview open; the sheet already carries per-row retry.
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('$failed 项保存失败'),
          action: SnackBarAction(
            label: '重试',
            onPressed: () => DownloadManager.instance.retryBatch(batch),
          ),
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final post = _post;
    final captionText = [
      if ((post.title ?? '').isNotEmpty) post.title!,
      if ((post.caption ?? '').isNotEmpty) post.caption!,
    ].join('\n\n');
    return Scaffold(
      appBar: AppBar(
        title: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Flexible(child: Text(post.author.name ?? post.id)),
            const SizedBox(width: 8),
            PlatformTag(
              platform: post.platform,
              savedDisplayName: post.platformDisplayName,
            ),
            AiLabelBadge(
              text: post.aiLabel?.text,
              source: post.aiLabel?.source,
            ),
          ],
        ),
        actions: [
          if (post.items.length > 1)
            TextButton(
              onPressed: () {
                setState(() {
                  _selectionEdited = true;
                  if (_order.length == post.items.length) {
                    _order.clear();
                  } else {
                    _order
                      ..clear()
                      ..addAll([for (var i = 0; i < post.items.length; i++) i]);
                  }
                });
              },
              child: Text(_order.length == post.items.length ? '全不选' : '全选'),
            ),
        ],
      ),
      body: Column(
        children: [
          _downloadStrip(),
          if (captionText.isNotEmpty)
            ExpansionTile(
              title: Text(
                post.title?.isNotEmpty == true ? post.title! : '查看文案',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                  child: Text(post.caption ?? ''),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                  child: OutlinedButton.icon(
                    icon: const Icon(Icons.copy, size: 16),
                    label: const Text('复制文案'),
                    onPressed: () async {
                      await Clipboard.setData(ClipboardData(text: captionText));
                      if (context.mounted) {
                        ScaffoldMessenger.of(
                          context,
                        ).showSnackBar(const SnackBar(content: Text('文案已复制')));
                      }
                    },
                  ),
                ),
              ],
            ),
          Expanded(
            child: GridView.builder(
              cacheExtent: 100,
              padding: const EdgeInsets.all(16),
              gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: 2,
                crossAxisSpacing: 8,
                mainAxisSpacing: 8,
              ),
              itemCount: post.items.length,
              itemBuilder: (context, index) {
                final item = post.items[index];
                final badge = _badgeFor(item);
                final selectedIndex = _order.indexOf(index);
                final selected = selectedIndex >= 0;
                return RepaintBoundary(
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        GestureDetector(
                          key: ValueKey('preview_item_$index'),
                          behavior: HitTestBehavior.opaque,
                          onTap: () => _viewFullscreen(index),
                          child: Container(
                          decoration: BoxDecoration(
                            border: Border.all(
                              color: selected
                                  ? AppTokens.primary
                                  : Colors.transparent,
                              width: 3,
                            ),
                            borderRadius: const BorderRadius.all(
                              Radius.circular(AppTokens.thumbRadius),
                            ),
                          ),
                          // The image is clipped strictly inside the border
                          // ring (radius - border width) so square image
                          // corners can never punch through the rounded frame.
                          child: ClipRRect(
                            borderRadius: const BorderRadius.all(
                              Radius.circular(AppTokens.thumbRadius - 3),
                            ),
                            child: _imagesReady
                                ? PreviewItemCover(
                                    item: item,
                                    platform: post.platform,
                                    asset: _localAssets[index],
                                  )
                                : const ColoredBox(color: Colors.black12),
                          ),
                          ),
                        ),
                        if (item.type == 'video' || item.type == 'live')
                          const IgnorePointer(child: Center(
                            child: DecoratedBox(
                              decoration: BoxDecoration(
                                color: Colors.black45,
                                shape: BoxShape.circle,
                              ),
                              child: Padding(
                                padding: EdgeInsets.all(8),
                                child: Icon(
                                  Icons.play_arrow,
                                  color: Colors.white,
                                  size: 28,
                                ),
                              ),
                            ),
                          )),
                        if (post.items.length > 1) Positioned(
                          top: 6,
                          right: 6,
                          child: GestureDetector(
                            key: ValueKey('preview_select_$index'),
                            behavior: HitTestBehavior.opaque,
                            onTap: () => _toggle(index),
                            child: Container(
                              width: 28,
                              height: 28,
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                color: selected
                                    ? AppTokens.primary
                                    : Colors.black45,
                              ),
                              alignment: Alignment.center,
                              child: selected
                                  ? const Icon(
                                      Icons.check,
                                      color: Colors.white,
                                      size: 18,
                                    )
                                  : null,
                            ),
                          ),
                        ),
                        if (_downloaded.contains(index))
                          Positioned(
                            top: 6,
                            left: 6,
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 6,
                                vertical: 2,
                              ),
                              decoration: BoxDecoration(
                                color: Colors.black.withValues(alpha: 0.65),
                                borderRadius: BorderRadius.circular(6),
                                border: Border.all(
                                  color: Colors.greenAccent.withValues(
                                    alpha: 0.7,
                                  ),
                                  width: 1,
                                ),
                              ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  const Icon(
                                    Icons.check_circle,
                                    size: 11,
                                    color: Colors.greenAccent,
                                  ),
                                  const SizedBox(width: 3),
                                  Text(
                                    widget.preferMissing ? '已保存' : '本地已有',
                                    style: const TextStyle(
                                      color: Colors.white,
                                      fontSize: 10,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        if (badge.isNotEmpty)
                          Positioned(
                            left: 6,
                            bottom: 6,
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 6,
                                vertical: 2,
                              ),
                              decoration: BoxDecoration(
                                color: Colors.black54,
                                borderRadius: BorderRadius.circular(6),
                              ),
                              child: Text(
                                badge,
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 11,
                                ),
                              ),
                            ),
                          ),
                        if (selected && post.items.length > 1)
                          Positioned(
                            right: 6,
                            bottom: 6,
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 6,
                                vertical: 2,
                              ),
                              decoration: BoxDecoration(
                                color: AppTokens.primary,
                                borderRadius: BorderRadius.circular(6),
                              ),
                              child: Text(
                                '${selectedIndex + 1}/${_order.length}',
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 11,
                                ),
                              ),
                            ),
                          ),
                      ],
                    ),
                );
              },
            ),
          ),
          DownloadConfirmation(
            catalog: _tags, postKey: _tagKey, choices: _choices,
            onChanged: (v) => setState(() => _choices = v),
            count: _order.length, saving: _saving,
            onSave: _selected && !_saving ? _save : null,
          ),
        ],
      ),
    );
  }
}
