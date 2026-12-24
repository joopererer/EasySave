// Download queue (history top entry): every batch the two engines know about,
// with per-file state, cancel / retry / delete. Batches of the other engine
// are read from the shared snapshots and force-adopted when acted upon.

import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../core/models.dart';
import '../services/download_manager.dart';
import '../services/download_status_display.dart';
import '../services/transfer_client.dart';
import '../services/unfinished_downloads.dart';
import '../services/history_db.dart';
import '../services/parse_service.dart';
import '../services/settings.dart';
import '../widgets/history_cards.dart';
import '../theme/app_theme.dart';
import '../widgets/shared.dart';
import '../widgets/download_tags.dart';

/// Media items of a batch, decoded from its stored `itemsJson`; used to show
/// a real preview next to each file instead of only its file name.
List<MediaItem> batchItems(DownloadBatch batch) {
  final raw = batch.itemsJson;
  if (raw == null || raw.isEmpty) return const [];
  try {
    final decoded = jsonDecode(raw);
    if (decoded is! List) return const [];
    final items = [
      for (final e in decoded)
        if (e is Map) MediaItem.fromJson(e.cast<String, dynamic>()),
    ];
    for (var index = 0; index < items.length; index++) {
      items[index].cachePostId = batch.postId;
      items[index].cacheItemIndex = index;
    }
    return items;
  } catch (_) {
    return const [];
  }
}

/// Small rounded preview of one post item (CDN image with fallbacks).
class _QueueThumb extends StatelessWidget {
  const _QueueThumb({
    required this.item,
    required this.platform,
    this.size = 44,
  });

  final MediaItem? item;
  final String platform;
  final double size;

  @override
  Widget build(BuildContext context) {
    final it = item;
    return ClipRRect(
      borderRadius: BorderRadius.circular(10),
      child: SizedBox(
        width: size,
        height: size,
        child: it == null
            ? const ColoredBox(
                color: Colors.black12,
                child: Icon(Icons.image_outlined, size: 20),
              )
            : CoverImage(
                item: it,
                platform: (platform),
                cacheWidth: (size * 3).round(),
                width: size,
                height: size,
              ),
      ),
    );
  }
}

class DownloadQueuePage extends StatefulWidget {
  const DownloadQueuePage({super.key});

  @override
  State<DownloadQueuePage> createState() => _DownloadQueuePageState();
}

class _DownloadQueuePageState extends State<DownloadQueuePage> {
  List<DownloadBatch> _batches = const [];
  final _transfer = TransferClient();
  List<TransferJobSnapshot> _restores = const [];
  UnfinishedDownloads _downloads = UnfinishedDownloads.empty;
  int _revision = 0;
  static const _hiddenKey = 'downloadQueueHidden136';
  Set<String> _hidden = {};
  bool _loading = true;
  bool _busy = false;
  Timer? _poll;

  @override
  void initState() {
    super.initState();
    DownloadManager.instance.addListener(_refresh);
    _poll = Timer.periodic(const Duration(seconds: 2), (_) => _refresh());
    _refresh();
  }

  @override
  void dispose() {
    DownloadManager.instance.removeListener(_refresh);
    _poll?.cancel();
    super.dispose();
  }

  Future<void> _refresh() async {
    if (!mounted) return;
    final revision = ++_revision;
    final list = await DownloadManager.instance.liveBatches();
    final prefs = await SharedPreferences.getInstance();
    if (!mounted || revision != _revision) return;
    setState(() {
      _hidden = (prefs.getStringList(_hiddenKey) ?? const []).toSet();
      _batches = [
        for (final batch in list)
          if (!batch.cancelledByDeletion &&
              (!batch.isTerminal || !_hidden.contains(_batchKey(batch))))
            batch,
      ];
      _loading = false;
    });
    final snapshots = await _transfer.queueSnapshot().catchError(
      (Object _) => <TransferJobSnapshot>[
        ..._restores,
        ...{..._downloads.detached, ..._downloads.paused},
      ],
    );
    if (!mounted || revision != _revision) return;
    setState(() {
      _downloads = UnfinishedDownloads.match(_batches, snapshots);
      DownloadManager.instance.unfinishedDownloads.value = _downloads;
      final pausedIds = _downloads.paused.map((s) => s.jobId).toSet();
      _batches = [
        for (final first in [true, false])
          for (final batch in _batches)
            if ((batch.isPaused ||
                    batch.jobs.any(
                      (j) => pausedIds.contains(j.transferJobId),
                    )) ==
                first)
              batch,
      ];
      _restores = [
        for (final job in snapshots)
          if (job.driveAssetId != null &&
              job.state != 'canceled' &&
              (!(job.state == 'done' || _restoreFailed(job)) ||
                  !_hidden.contains(_restoreKey(job))))
            job,
      ];
    });
  }

  String _batchKey(DownloadBatch batch) =>
      'batch:${batch.batchId}:${batch.updatedAt}';
  String _restoreKey(TransferJobSnapshot job) =>
      'restore:${job.jobId}:${job.updatedAt}';

  bool _restoreFailed(TransferJobSnapshot job) =>
      job.state == 'failed' || job.state == 'interrupted';

  bool _hasMissingMember(TransferJobSnapshot job) =>
      job.cloudMissing ||
      (job.pairId != null &&
          _restores.any(
            (other) => other.pairId == job.pairId && other.cloudMissing,
          ));

  String _restoreFailureLabel(TransferJobSnapshot job) {
    if (_hasMissingMember(job)) {
      return '暂时无法访问云端文件，请从已保存页重新尝试';
    }
    return switch (job.restoreFailure) {
      'needs_auth' => 'Google Drive 需要重新授权',
      'md5_mismatch' || 'restore_metadata_changed' => '云端文件校验失败',
      'network_error_while_validated' => '网络连接失败',
      final String code when code.startsWith('http_') =>
        'Google Drive HTTP ${code.substring(5)}',
      _ => '恢复失败',
    };
  }

  Future<void> _hide(Iterable<String> keys) async {
    final requested = keys.toSet();
    for (final b in _batches) {
      if (requested.contains(_batchKey(b)) &&
          !await DownloadManager.instance.canDropDownloadBatch(b)) {
        throw StateError('仍有未完成的下载，请先处理或取消');
      }
    }
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(_hiddenKey, {..._hidden, ...requested}.toList());
  }

  Future<void> _clearTerminal({required bool failed}) => _run(
    () => _hide([
      for (final batch in _batches)
        if (batch.isTerminal && (batch.failedCount > 0) == failed)
          _batchKey(batch),
      for (final job in _restores)
        if (failed ? _restoreFailed(job) : job.state == 'done')
          _restoreKey(job),
    ]),
  );

  Future<void> _run(Future<void> Function() action) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await action();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('操作失败：$e')));
      }
    } finally {
      if (mounted) setState(() => _busy = false);
      await _refresh();
    }
  }

  Future<void> _handleDetached(TransferJobSnapshot task, bool again) async {
    final label = again ? '重新下载' : '取消并释放空间';
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('$label？'),
        content: Text(
          '${again ? "将重新解析原帖并从头下载，新任务建立后删除旧断点。" : "将取消任务并删除已下载部分，无法继续。"}${task.pairId != null ? "同组实况文件会一起处理。" : ""}已保存到相册的文件不受影响。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('返回'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(label),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    await _run(() async {
      try {
        final success = again
            ? await freshDownload(
                task,
                parse: (url) async => (await parsePostOutcome(
                  url,
                  source: 'queue_redownload',
                  forceRefresh: true,
                )).data,
                start: (post, index) async {
                  final settings = await AppSettings.load();
                  final batch = await DownloadManager.instance.startBatch(
                    post,
                    [index],
                    album: settings.albumName,
                    nameFor: (label, seq, ext) => settings.fileName(
                      postId: post.id,
                      seq: seq,
                      author: post.author.name ?? '',
                    ),
                  );
                  return batch.jobs.isNotEmpty &&
                      batch.jobs.every(
                        (j) =>
                            j.state != JobState.failed &&
                            j.state != JobState.canceled,
                      );
                },
                discard: _transfer.discardDownload,
              )
            : await _transfer.discardDownload(task);
        if (success) return;
      } catch (_) {}
      throw StateError('任务已变化或操作失败，请刷新下载队列核对');
    });
  }

  Widget _detachedCard(TransferJobSnapshot task, int now) {
    final record = HistoryDb.knownPost(task.platform ?? '', task.postId ?? '');
    final title = task.postTitle ?? record?.title;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                if (record != null) ...[
                  SizedBox.square(
                    dimension: 48,
                    child: HistoryThumb(
                      record: record,
                      itemIndex: task.itemIndex,
                    ),
                  ),
                  const SizedBox(width: 10),
                ],
                Expanded(
                  child: Text(
                    title?.isNotEmpty == true ? '未完成的下载 · $title' : '未完成的下载',
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Text(task.description(now)),
            if (task.state != 'finishing')
              Wrap(
                alignment: WrapAlignment.end,
                children: [
                  TextButton(
                    onPressed: _busy
                        ? null
                        : () => _handleDetached(task, false),
                    child: const Text('取消并释放空间'),
                  ),
                  if (task.canDiscard && task.reliableLink != null)
                    FilledButton.tonal(
                      onPressed: _busy
                          ? null
                          : () => _handleDetached(task, true),
                      child: const Text('重新下载'),
                    ),
                ],
              ),
          ],
        ),
      ),
    );
  }

  Future<void> _confirmRemove(DownloadBatch batch) async {
    final discardFailures =
        batch.usesNewTransferPipeline && batch.failedCount > 0;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(batch.isTerminal ? '删除下载任务' : '取消下载？'),
        content: Text(
          discardFailures
              ? '取消未完成项并删除失败项的断点？已保存的文件不会被删除。'
              : batch.isTerminal
              ? '从队列中移除这条记录？已保存的文件不会被删除。'
              : '取消并删除已下载部分？',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(
              batch.isTerminal
                  ? '删除'
                  : batch.isPaused
                  ? '取消并删除已下载部分'
                  : '取消并删除',
            ),
          ),
        ],
      ),
    );
    if (ok == true) {
      await _run(() async {
        final manager = DownloadManager.instance;
        final terminal = batch.isTerminal;
        if (discardFailures) {
          if (!terminal) await manager.cancelBatch(batch);
          await manager.discardFailedDownloads(batch);
        }
        if (terminal) {
          await _hide([_batchKey(batch)]);
        } else {
          await manager.removeBatch(batch, source: 'queue_remove');
        }
      });
    }
  }

  Future<void> _cancelJobWithConfirm(
    DownloadBatch batch,
    DownloadJob job,
  ) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('取消下载？'),
        content: const Text('取消并删除已下载部分？'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('保留'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('取消并删除'),
          ),
        ],
      ),
    );
    if (ok == true) {
      await _run(
        () =>
            DownloadManager.instance.cancelJob(batch, job, source: 'queue_job'),
      );
    }
  }

  Future<void> _cancelAllWithConfirm() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('全部取消？'),
        content: const Text('取消并删除所有任务已下载部分？'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('保留'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('全部取消'),
          ),
        ],
      ),
    );
    if (ok == true) {
      await _run(() => DownloadManager.instance.cancelAll(source: 'queue_all'));
    }
  }

  @override
  Widget build(BuildContext context) {
    final now = DateTime.now().millisecondsSinceEpoch;
    final parked = _downloads.paused.map((task) => task.jobId).toSet();
    final entries = <Object>[
      ..._downloads.detached.where((job) => job.parked),
      ..._batches.where(
        (b) => b.jobs.any((j) => parked.contains(j.transferJobId)),
      ),
      ..._downloads.detached.where((job) => !job.parked),
      ..._restores,
      ..._batches.where(
        (b) => !b.jobs.any((j) => parked.contains(j.transferJobId)),
      ),
    ];
    return Scaffold(
      appBar: AppBar(
        title: const Text('下载队列'),
        actions: [
          TextButton(
            onPressed: _busy ? null : () => _clearTerminal(failed: false),
            child: const Text('清空已完成'),
          ),
          PopupMenuButton<bool>(
            tooltip: '下载队列操作',
            enabled: !_busy,
            onSelected: (failed) => _clearTerminal(failed: failed),
            itemBuilder: (_) => const [
              PopupMenuItem(value: true, child: Text('清空失败')),
            ],
          ),
          if (_batches.any((batch) => !batch.isTerminal))
            TextButton(
              onPressed: _busy ? null : _cancelAllWithConfirm,
              child: const Text('全部取消'),
            ),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _batches.isEmpty && _restores.isEmpty && _downloads.detached.isEmpty
          ? const Center(
              child: Text(
                '没有正在下载的任务',
                style: TextStyle(color: AppTokens.textSecondary),
              ),
            )
          : ListView.separated(
              padding: const EdgeInsets.all(12),
              itemCount: entries.length,
              separatorBuilder: (_, _) => const SizedBox(height: 10),
              itemBuilder: (_, index) {
                final entry = entries[index];
                if (entry is TransferJobSnapshot && entry.isDownload) {
                  return _detachedCard(entry, now);
                }
                if (entry is TransferJobSnapshot) {
                  final job = entry;
                  final failed = _restoreFailed(job);
                  final failureLabel = _restoreFailureLabel(job);
                  final canRetry = failed && !_hasMissingMember(job);
                  final details = switch (job.state) {
                    'waiting_network' => job.waitingWifi ? '等待 Wi-Fi' : '等待网络',
                    'finishing' => '正在写入相册',
                    'waiting_pair' => '等待同组文件',
                    'failed' || 'interrupted' => failureLabel,
                    'done' => '已完成',
                    _ => '从云端恢复',
                  };
                  return Card(
                    child: ListTile(
                      leading: const Icon(Icons.cloud_download_outlined),
                      title: Text(job.title ?? '从云端恢复'),
                      subtitle: Text('从云端恢复 · $details'),
                      trailing: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (canRetry)
                            IconButton(
                              tooltip: '重试',
                              icon: const Icon(Icons.refresh),
                              onPressed: _busy
                                  ? null
                                  : () => _run(() async {
                                      await _transfer.retry(job.jobId);
                                    }),
                            ),
                          if (failed)
                            IconButton(
                              tooltip: '删除',
                              icon: const Icon(Icons.delete_outline),
                              onPressed: _busy
                                  ? null
                                  : () => _run(() => _hide([_restoreKey(job)])),
                            )
                          else if (job.state != 'done')
                            IconButton(
                              tooltip: '取消',
                              icon: const Icon(Icons.close),
                              onPressed: _busy
                                  ? null
                                  : () => _run(() async {
                                      await _transfer.cancel(job.jobId);
                                    }),
                            ),
                        ],
                      ),
                    ),
                  );
                }
                final batch = entry as DownloadBatch;
                return _BatchCard(
                  pausedTasks: [
                    for (final task in _downloads.paused)
                      if (batch.jobs.any((j) => j.transferJobId == task.jobId))
                        task,
                  ],
                  batch: batch,
                  stalled: batch.isStalledAt(now),
                  busy: _busy,
                  onCancelJob: (j) => _cancelJobWithConfirm(batch, j),
                  onRetryJob: (j) => _run(() async {
                    final owned = await DownloadManager.instance.forceAdopt(
                      batch,
                    );
                    final job = owned.jobs.firstWhere((x) => x.key == j.key);
                    await DownloadManager.instance.retryJob(owned, job);
                  }),
                  onRetryAll: () => _run(() async {
                    final owned = await DownloadManager.instance.forceAdopt(
                      batch,
                    );
                    await DownloadManager.instance.retryBatch(owned);
                  }),
                  onToggle: () => _run(() async {
                    final b = batch;
                    final dm = DownloadManager.instance;
                    if (b.isTerminal && b.failedCount > 0) {
                      await dm.retryBatch(await dm.forceAdopt(b));
                    } else if (b.isPaused) {
                      await dm.resumeBatch(b);
                    } else if (b.isStalledAt(now)) {
                      final owned = await dm.forceAdopt(b);
                      await dm.restartBatch(owned);
                    } else {
                      await dm.pauseBatch(b);
                    }
                  }),
                  onRemove: () => _confirmRemove(batch),
                );
              },
            ),
    );
  }
}

class _BatchCard extends StatelessWidget {
  const _BatchCard({
    required this.pausedTasks,
    required this.batch,
    required this.stalled,
    required this.busy,
    required this.onCancelJob,
    required this.onRetryJob,
    required this.onRetryAll,
    required this.onToggle,
    required this.onRemove,
  });

  final DownloadBatch batch;
  final List<TransferJobSnapshot> pausedTasks;
  final bool stalled;
  final bool busy;
  final void Function(DownloadJob) onCancelJob;
  final void Function(DownloadJob) onRetryJob;
  final VoidCallback onRetryAll;
  final VoidCallback onToggle;
  final VoidCallback onRemove;

  String get _status {
    if (batch.isTerminal && batch.failedCount > 0) return '下载失败，点击重试';
    final status = resolveDownloadStatus(batch: batch, stalled: stalled);
    return status.label;
  }

  @override
  Widget build(BuildContext context) {
    final title = (batch.title?.isNotEmpty == true) ? batch.title! : '无标题';
    final pct = (batch.progress * 100).round();
    final items = batchItems(batch);
    final status = resolveDownloadStatus(batch: batch, stalled: stalled);
    final toggleTip = status.actionTip;
    final toggleIcon = status.actionIcon;
    final paused = status.isUserPaused || batch.isPaused;
    final isStorageFull = status.isStorageFull;
    return Card(
      margin: EdgeInsets.zero,
      child: ExpansionTile(
        shape: const Border(),
        collapsedShape: const Border(),
        tilePadding: const EdgeInsets.symmetric(horizontal: 12),
        leading: _QueueThumb(
          item: items.isEmpty ? null : items.first,
          platform: batch.platform,
          size: 52,
        ),
        title: Text(title, maxLines: 1, overflow: TextOverflow.ellipsis),
        subtitle: Padding(
          padding: const EdgeInsets.only(top: 6),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                // Items, not files (v1.11 build 58): a Live photo's still and
                // clip are one item, and one failed half fails the item.
                '$_status · ${batch.itemDone}/${batch.itemTotal} 项'
                '${batch.itemFailed > 0 ? ' · ${batch.itemFailed} 项失败' : ''}',
                style: TextStyle(
                  fontSize: 12,
                  color: stalled || batch.failedCount > 0
                      ? Theme.of(context).colorScheme.error
                      : AppTokens.textSecondary,
                ),
              ),
              DownloadTagNotice(batch),
              for (final task in pausedTasks)
                Text(task.description(DateTime.now().millisecondsSinceEpoch)),
              const SizedBox(height: 6),
              LinearProgressIndicator(
                value: paused || batch.progress > 0 ? batch.progress : null,
                semanticsLabel: '下载进度 $pct%',
              ),
            ],
          ),
        ),
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (isStorageFull)
              TextButton(
                onPressed: busy ? null : onToggle,
                child: const Text('清理后继续'),
              )
            else if (batch.isPaused && pausedTasks.isNotEmpty)
              TextButton(
                onPressed: busy ? null : onToggle,
                child: const Text('继续'),
              )
            else if (batch.supportsPause)
              IconButton(
                tooltip: toggleTip,
                icon: Icon(toggleIcon),
                onPressed: busy ? null : onToggle,
              ),
            IconButton(
              tooltip: batch.isPaused && pausedTasks.isNotEmpty
                  ? '取消并删除已下载部分'
                  : batch.supportsPause
                  ? '删除任务'
                  : '取消',
              icon: const Icon(Icons.delete_outline),
              onPressed: busy ? null : onRemove,
            ),
          ],
        ),
        children: [
          if (batch.failedCount > 0)
            Align(
              alignment: Alignment.centerRight,
              child: Padding(
                padding: const EdgeInsets.only(right: 12),
                child: TextButton.icon(
                  onPressed: busy ? null : onRetryAll,
                  icon: const Icon(Icons.refresh, size: 18),
                  label: const Text('重试失败项'),
                ),
              ),
            ),
          for (final job in batch.jobs)
            _JobTile(
              job: job,
              platform: batch.platform,
              item: job.itemIndex >= 1 && job.itemIndex <= items.length
                  ? items[job.itemIndex - 1]
                  : null,
              busy: busy,
              onCancel: () => onCancelJob(job),
              onRetry: () => onRetryJob(job),
            ),
        ],
      ),
    );
  }
}

class _JobTile extends StatelessWidget {
  const _JobTile({
    required this.job,
    required this.platform,
    required this.item,
    required this.busy,
    required this.onCancel,
    required this.onRetry,
  });

  final DownloadJob job;
  final String platform;
  final MediaItem? item;
  final bool busy;
  final VoidCallback onCancel;
  final VoidCallback onRetry;

  String get _label {
    if (job.state == JobState.done) return '已保存';
    if (job.state == JobState.canceled) return '已取消';
    final status = resolveDownloadStatus(job: job);
    return status.label;
  }

  @override
  Widget build(BuildContext context) {
    // "第 N 张" reads better than a generated file name.
    final name = job.itemIndex > 0 ? '第 ${job.itemIndex} 项' : job.filename;
    return ListTile(
      dense: true,
      leading: _QueueThumb(item: item, platform: platform),
      title: Text(
        job.isLivePhoto ? '$name · ${job.isImage ? '实况图片' : '实况视频'}' : name,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
      subtitle: Text(_label, maxLines: 1, overflow: TextOverflow.ellipsis),
      trailing: switch (job.state) {
        JobState.queued ||
        JobState.active ||
        JobState.paused ||
        JobState.waitingNetwork => IconButton(
          tooltip: '取消此文件',
          icon: const Icon(Icons.close),
          onPressed: busy ? null : onCancel,
        ),
        JobState.failed || JobState.canceled => IconButton(
          tooltip: '重试此文件',
          icon: const Icon(Icons.refresh),
          onPressed: busy ? null : onRetry,
        ),
        JobState.done => const Icon(Icons.check, size: 18),
      },
    );
  }
}
