import 'dart:async';

import 'package:flutter/material.dart';

import '../services/drive_backup_state.dart';
import '../services/drive_upload_service.dart';
import '../services/post_jump.dart';
import '../services/queue_log.dart';
import '../services/history_io.dart' show RefreshCoalescer;
import '../widgets/drive_backup_badge.dart';
import '../widgets/transfer_queue.dart';

class UploadPostGroup {
  UploadPostGroup({
    required this.platform,
    required this.postId,
    required this.jobs,
    required this.worstState,
  });

  final String platform;
  final String postId;
  final List<DriveUploadJobStatus> jobs;
  final DriveBackupState worstState;

  String get key => '$platform:$postId';
}

int _bucketOrder(DriveBackupState state) {
  switch (state) {
    case DriveBackupState.uploading:
    case DriveBackupState.verifying:
    case DriveBackupState.restoring:
      return 0; // In progress at top
    case DriveBackupState.queued:
      return 1; // Queued in execution order
    case DriveBackupState.waitingNetwork:
    case DriveBackupState.waitingWifi:
      return 2; // Waiting
    case DriveBackupState.cloudMissing:
      return 2; // 云端缺失：需要用户处理或自动补传
    case DriveBackupState.failed:
      return 3; // Failed
    case DriveBackupState.done:
    case DriveBackupState.cloudOnly:
    case DriveBackupState.skipped:
    case DriveBackupState.unchecked:
    case DriveBackupState.cancelled:
    case DriveBackupState.none:
      return 4; // Completed (collapsed by default)
  }
}

/// Groups [jobs] by post (`platform:postId`) and sorts groups into:
/// in-progress -> queued -> waiting -> failed -> completed (latest 50).
({List<UploadPostGroup> activeGroups, List<UploadPostGroup> completedGroups})
groupAndSortUploadJobs(List<DriveUploadJobStatus> jobs) {
  final grouped = <String, List<DriveUploadJobStatus>>{};
  for (final job in jobs) {
    if (job.state == DriveBackupState.cancelled) continue;
    // A job hidden by "清除已完成" is still backed up, but must not appear in
    // the queue page.
    if (job.queueHidden) continue;
    grouped.putIfAbsent('${job.platform}:${job.postId}', () => []).add(job);
  }

  final active = <UploadPostGroup>[];
  final completed = <UploadPostGroup>[];

  for (final entry in grouped.entries) {
    final list = entry.value
      ..sort((a, b) => a.itemIndex.compareTo(b.itemIndex));
    final first = list.first;
    final states = list.map((j) => j.state);
    final worst = DriveBackupCoordinator.aggregateStates(states);
    final differs = list.any((job) => job.differsFromCloud);
    final effectiveWorst =
        differs &&
            (worst == DriveBackupState.none || worst == DriveBackupState.done)
        ? DriveBackupState.skipped
        : worst == DriveBackupState.none
        ? (list.any((j) => j.state == DriveBackupState.done)
              ? DriveBackupState.done
              : list.first.state)
        : worst;
    final group = UploadPostGroup(
      platform: first.platform,
      postId: first.postId,
      jobs: list,
      worstState: effectiveWorst,
    );
    if (_bucketOrder(effectiveWorst) < 4) {
      active.add(group);
    } else {
      completed.add(group);
    }
  }

  active.sort((a, b) {
    final cmp = _bucketOrder(
      a.worstState,
    ).compareTo(_bucketOrder(b.worstState));
    if (cmp != 0) return cmp;
    final aTs = a.jobs
        .map((j) => j.downloadedAt)
        .fold(0, (p, c) => c > p ? c : p);
    final bTs = b.jobs
        .map((j) => j.downloadedAt)
        .fold(0, (p, c) => c > p ? c : p);
    return bTs.compareTo(aTs);
  });

  completed.sort((a, b) {
    final aTs = a.jobs
        .map((j) => j.downloadedAt)
        .fold(0, (p, c) => c > p ? c : p);
    final bTs = b.jobs
        .map((j) => j.downloadedAt)
        .fold(0, (p, c) => c > p ? c : p);
    return bTs.compareTo(aTs);
  });

  return (activeGroups: active, completedGroups: completed.take(50).toList());
}

abstract class UploadQueueGateway {
  Future<List<DriveUploadJobStatus>> snapshot();
  Future<DriveQueueStatus> getQueueStatus();
  Stream<DriveUploadEvent> get progressEvents;
  Future<void> pauseQueue(String reason);
  Future<void> resumeQueue();
  Future<void> cancel(String assetId);
  Future<void> cancelAllQueued();
  Future<void> retry(String assetId);
  Future<int> retryAllFailed();
  Future<void> removeAllFailed();
  Future<int> clearCompleted();
  Future<Map<String, dynamic>> rebackupMissing({
    required String platform,
    String? postId,
  });
}

class DefaultUploadQueueGateway implements UploadQueueGateway {
  const DefaultUploadQueueGateway();

  @override
  Future<List<DriveUploadJobStatus>> snapshot() =>
      DriveUploadService.snapshot();

  @override
  Future<DriveQueueStatus> getQueueStatus() =>
      DriveUploadService.getQueueStatus();

  @override
  Stream<DriveUploadEvent> get progressEvents =>
      DriveBackupCoordinator.instance.progressEvents;

  @override
  Future<void> pauseQueue(String reason) =>
      DriveUploadService.pauseQueue(reason);

  @override
  Future<void> resumeQueue() => DriveUploadService.resumeQueue();

  @override
  Future<void> cancel(String assetId) => DriveUploadService.cancel(assetId);

  @override
  Future<void> cancelAllQueued() => DriveUploadService.cancelAllQueued();

  @override
  Future<void> retry(String assetId) => DriveUploadService.retry(assetId);

  @override
  Future<int> retryAllFailed() => DriveUploadService.retryAllFailed();

  @override
  Future<void> removeAllFailed() => DriveUploadService.removeAllFailed();

  @override
  Future<int> clearCompleted() => DriveUploadService.clearCompleted();

  @override
  Future<Map<String, dynamic>> rebackupMissing({
    required String platform,
    String? postId,
  }) => DriveUploadService.rebackupMissing(platform: platform, postId: postId);
}

class UploadQueuePage extends StatefulWidget {
  const UploadQueuePage({
    super.key,
    this.gateway = const DefaultUploadQueueGateway(),
  });

  final UploadQueueGateway gateway;

  @override
  State<UploadQueuePage> createState() => _UploadQueuePageState();
}

/// The upload cannot go on before the user acts.
bool _blocks(String? pausedReason) =>
    pausedReason == 'needs_reauth' || pausedReason == 'storage_quota_exceeded';

/// The section a file belongs to, see docs/tasks/build218-plan.md.
QueueSection uploadSectionOf(DriveBackupState state, {String? pausedReason}) =>
    switch (state) {
      DriveBackupState.uploading ||
      DriveBackupState.verifying ||
      DriveBackupState.restoring => QueueSection.active,
      DriveBackupState.queued ||
      DriveBackupState.waitingNetwork ||
      DriveBackupState.waitingWifi =>
        _blocks(pausedReason) ? QueueSection.attention : QueueSection.waiting,
      DriveBackupState.failed ||
      DriveBackupState.cloudMissing => QueueSection.attention,
      DriveBackupState.done ||
      DriveBackupState.cloudOnly ||
      DriveBackupState.unchecked ||
      DriveBackupState.skipped ||
      DriveBackupState.cancelled ||
      DriveBackupState.none => QueueSection.done,
    };

typedef _UploadSummary = ({
  String? pausedReason,
  bool unfinished,
  bool failed,
  bool completed,
});

class _UploadQueuePageState extends State<UploadQueuePage> {
  final _queue = TransferQueueController();
  final _records = QueuePostRecords();
  final _summary = ValueNotifier<_UploadSummary>((
    pausedReason: null,
    unfinished: false,
    failed: false,
    completed: false,
  ));

  /// The post groups in view, by key.
  Map<String, UploadPostGroup> _groups = const {};
  String? _pausedReason;
  bool _loading = true;
  int _revision = 0;
  int _shown = 0;
  StreamSubscription<DriveUploadEvent>? _sub;
  late final _refresh = RefreshCoalescer(
    () => unawaited(_load()),
    quiet: const Duration(milliseconds: 200),
    maxWait: const Duration(milliseconds: 500),
  );

  @override
  void initState() {
    super.initState();
    unawaited(_load());
    _sub = widget.gateway.progressEvents.listen(_onEvent);
  }

  @override
  void dispose() {
    _sub?.cancel();
    _refresh.dispose();
    _queue.dispose();
    _summary.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final revision = ++_revision;
    try {
      final jobs = await widget.gateway.snapshot();
      final status = await widget.gateway.getQueueStatus();
      // Only an answer that a later one overtook is dropped.
      if (!mounted || revision < _shown) return;
      _shown = revision;
      _pausedReason = status.pausedReason;
      _show(jobs);
      final found = await _records.load([
        for (final group in _groups.values)
          (platform: group.platform, postId: group.postId),
      ]);
      if (found && mounted && revision == _shown) _show(jobs);
    } catch (_) {
      // The queue keeps what it shows; the next event reads it again.
    } finally {
      if (mounted && _loading) setState(() => _loading = false);
    }
  }

  void _show(List<DriveUploadJobStatus> jobs) {
    final grouped = groupAndSortUploadJobs(jobs);
    final groups = [...grouped.activeGroups, ...grouped.completedGroups];
    _groups = {for (final group in groups) group.key: group};
    _summary.value = (
      pausedReason: _pausedReason,
      unfinished: jobs.any((j) => !j.state.isTerminal),
      failed: jobs.any((j) => j.state == DriveBackupState.failed),
      completed: grouped.completedGroups.isNotEmpty,
    );
    _queue.update([for (final group in groups) _view(group)]);
  }

  void _onEvent(DriveUploadEvent event) {
    if (event.type == 'job_progress' && event.assetId.isNotEmpty) {
      for (final group in _groups.values) {
        final index = group.jobs.indexWhere((j) => j.assetId == event.assetId);
        if (index < 0) continue;
        final job = group.jobs[index];
        group.jobs[index] = job.copyWith(
          expectedSize: event.totalBytes > 0
              ? event.totalBytes
              : job.expectedSize,
          uploadedBytes: event.uploadedBytes,
        );
        _queue.updateGroup(_view(group));
        break;
      }
      return;
    }
    _refresh.request();
  }

  Future<void> _rebackupGroup(UploadPostGroup group) async {
    Map<String, dynamic> res;
    var failed = false;
    try {
      res = await widget.gateway.rebackupMissing(
        platform: group.platform,
        postId: group.postId,
      );
    } catch (_) {
      res = const <String, dynamic>{};
      failed = true;
    }
    final enqueued = (res['enqueued'] as num?)?.toInt() ?? 0;
    final targets = (res['targets'] as num?)?.toInt() ?? 0;
    QueueLog.upload.write(
      QueueOp.rebackup.name,
      failed
          ? 'failed'
          : enqueued > 0
          ? 'ok'
          : targets == 0
          ? 'nothing'
          : 'not_found',
    );
    await _load();
    if (!mounted) return;
    final message = enqueued > 0
        ? '已重新加入备份队列（$enqueued 个文件）'
        : (targets == 0 ? '没有需要补传的文件' : '本机和云端都没有这个文件');
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(message)));
  }

  /// Leaves the queue for the page of the post, where the user picks the files.
  void _redownload(UploadPostGroup group) {
    final link = _linkOf(group);
    QueueLog.upload.write(
      QueueOp.redownload.name,
      link == null ? 'not_found' : 'ok',
    );
    if (link != null) PostJump.redownload.value = link;
  }

  String? _linkOf(UploadPostGroup group) {
    final record = _records[(platform: group.platform, postId: group.postId)];
    final link = record?.postUrl.trim() ?? '';
    return link.isEmpty ? null : link;
  }

  /// Neither on the phone nor on Drive.
  static bool _isLost(DriveUploadJobStatus job) =>
      job.state == DriveBackupState.cloudMissing && job.localMissing;

  /// Does [action] and logs how it ended: whatever it answers, or `ok`.
  Future<void> _logged(String name, Future<String?> Function() action) async {
    var result = 'failed';
    try {
      result = await action() ?? 'ok';
    } finally {
      QueueLog.upload.write(name, result);
    }
    await _load();
  }

  Future<void> _onAction(QueueOp op, String groupKey, String? fileId) async {
    final group = _groups[groupKey];
    if (group == null) return QueueLog.upload.write(op.name, 'not_found');
    if (op == QueueOp.rebackup) return _rebackupGroup(group);
    if (op == QueueOp.redownload) return _redownload(group);
    await _logged(op.name, () => _apply(op, group, fileId));
  }

  Future<String?> _apply(
    QueueOp op,
    UploadPostGroup group,
    String? fileId,
  ) async {
    final gateway = widget.gateway;
    var done = false;
    for (final job in [...group.jobs]) {
      if (fileId != null && job.assetId != fileId) continue;
      final state = job.state;
      switch (op) {
        case QueueOp.retry when state == DriveBackupState.failed:
          await gateway.retry(job.assetId);
        case QueueOp.cancel when !state.isTerminal:
          await gateway.cancel(job.assetId);
        case QueueOp.remove
            when state == DriveBackupState.failed ||
                state == DriveBackupState.cloudMissing:
          await gateway.cancel(job.assetId);
        default:
          continue;
      }
      done = true;
    }
    return done ? null : 'not_found';
  }

  // ------------------------------------------------------------ what is shown

  QueueGroupView _view(UploadPostGroup group) {
    final record = _records[(platform: group.platform, postId: group.postId)];
    final files = [
      for (final job in group.jobs) _fileView(job, siblings: group.jobs),
    ];
    final section = QueueSection.of(files.map((file) => file.section));
    final media = group.jobs.where((job) => !job.isPostJson).toList();
    final items = {for (final job in media) job.itemIndex};
    bool complete(DriveUploadJobStatus job) =>
        job.state == DriveBackupState.done ||
        job.state == DriveBackupState.cloudOnly;
    final open = {
      for (final job in media)
        if (!complete(job)) job.itemIndex,
    };
    final failed = {
      for (final job in media)
        if (job.state == DriveBackupState.failed) job.itemIndex,
    };
    final progress = media.isEmpty
        ? null
        : media.fold(
                0.0,
                (sum, job) => sum + (complete(job) ? 1 : _ratio(job)),
              ) /
              media.length;
    final differs =
        section == QueueSection.done &&
        group.jobs.any((job) => job.differsFromCloud);

    // The states of the section decide the label, not those of other files.
    final leading = DriveBackupCoordinator.aggregateStates([
      for (final job in group.jobs)
        if (uploadSectionOf(job.state, pausedReason: _pausedReason) == section)
          job.state,
    ]);
    final label = differs
        ? '与云端不一致'
        : _groupLabel(
            leading == DriveBackupState.none ? group.worstState : leading,
          );
    final active = group.jobs.any((j) => !j.state.isTerminal);
    final hasFailed = group.jobs.any((j) => j.state == DriveBackupState.failed);
    final missing = group.jobs.any(
      (j) => j.state == DriveBackupState.cloudMissing,
    );
    final lost = group.jobs.any(_isLost);
    final canBackUp = group.jobs.any(
      (j) => j.state == DriveBackupState.cloudMissing && !j.localMissing,
    );
    return QueueGroupView(
      key: group.key,
      platform: group.platform,
      postId: group.postId,
      title: queuePostTitle([record?.title, record?.authorName]),
      record: record,
      postUrl: record?.postUrl,
      section: section,
      warning: differs,
      status: queueStatusLine(
        section == QueueSection.active && progress != null
            ? '$label ${(progress * 100).floor()}%'
            : label,
        done: items.difference(open).length,
        total: items.length,
        failed: failed.length,
      ),
      progress: active ? progress : null,
      files: files,
      detail: lost ? '如果文件在 Drive 回收站，恢复后点“立即检查”' : null,
      actions: [
        if (lost && _linkOf(group) != null)
          queueAction(QueueOp.redownload, '从原帖重新下载', label: '从原帖重新下载'),
        if (canBackUp) queueAction(QueueOp.rebackup, '重新备份'),
        if (hasFailed) queueAction(QueueOp.retry, '重试整组'),
        if (active)
          queueAction(QueueOp.cancel, '取消整组')
        else if (hasFailed || missing)
          queueAction(QueueOp.remove, '移除整组'),
      ],
    );
  }

  String _groupLabel(DriveBackupState state) => switch (state) {
    DriveBackupState.skipped => '已跳过',
    DriveBackupState.queued ||
    DriveBackupState.waitingNetwork ||
    DriveBackupState.waitingWifi when _pausedReason == 'user' => '已暂停',
    DriveBackupState.queued ||
    DriveBackupState.waitingNetwork ||
    DriveBackupState.waitingWifi => DriveBackupBadge.labelFor(
      state,
      pausedReason: _pausedReason,
    ),
    _ => DriveBackupBadge.labelFor(state),
  };

  static double _ratio(DriveUploadJobStatus job) =>
      job.state == DriveBackupState.verifying
      ? 1
      : job.state == DriveBackupState.uploading && job.expectedSize > 0
      ? (job.uploadedBytes / job.expectedSize).clamp(0.0, 1.0)
      : 0;

  QueueFileView _fileView(
    DriveUploadJobStatus job, {
    required List<DriveUploadJobStatus> siblings,
  }) {
    final state = job.state;
    final isVideo = job.mimeType.startsWith('video/');
    final isLive =
        !job.isPostJson &&
        siblings.any(
          (other) =>
              !other.isPostJson &&
              other.itemIndex == job.itemIndex &&
              other.assetId != job.assetId &&
              other.mimeType.startsWith('video/') != isVideo,
        );
    final missing = state == DriveBackupState.cloudMissing;
    return QueueFileView(
      id: job.assetId,
      title: job.isPostJson
          ? '帖子信息'
          : [
              '第 ${job.itemIndex} 项',
              if (job.role == 'xmp')
                '来源信息'
              else if (isLive)
                isVideo ? '实况视频' : '实况图片',
            ].join(' · '),
      status: _statusOf(job),
      section: uploadSectionOf(state, pausedReason: _pausedReason),
      warning: job.differsFromCloud,
      icon: job.isPostJson || job.role == 'xmp'
          ? Icons.description_outlined
          : isVideo
          ? Icons.videocam_outlined
          : Icons.image_outlined,
      itemIndex: job.isPostJson || job.role == 'xmp' ? null : job.itemIndex,
      progress: state == DriveBackupState.uploading && job.expectedSize > 0
          ? _ratio(job)
          : null,
      time: state.isTerminal ? job.completedAt ?? job.updatedAt : job.addedAt,
      fileName: job.fileName.isNotEmpty ? job.fileName : null,
      tapOp: missing && !job.localMissing ? QueueOp.rebackup : null,
      actions: [
        if (state == DriveBackupState.failed) queueAction(QueueOp.retry, '重试'),
        if (!state.isTerminal)
          queueAction(QueueOp.cancel, '取消')
        else if (state == DriveBackupState.failed || missing)
          queueAction(QueueOp.remove, '移除'),
      ],
    );
  }

  static String _formatBytes(int bytes) {
    const kb = 1024.0;
    const mb = kb * 1024.0;
    const gb = mb * 1024.0;
    if (bytes >= gb) return '${(bytes / gb).toStringAsFixed(1)} GB';
    if (bytes >= mb) return '${(bytes / mb).toStringAsFixed(1)} MB';
    if (bytes >= kb) return '${(bytes / kb).toStringAsFixed(1)} KB';
    return '$bytes B';
  }

  String _statusOf(DriveUploadJobStatus job) {
    if (job.isPostJson) {
      // build 110: the posts JSON task is shown as one "帖子信息" row.
      return '帖子信息 · ${_groupLabel(job.state)}';
    }
    switch (job.state) {
      case DriveBackupState.uploading:
        final pct = job.expectedSize > 0
            ? ' ${(_ratio(job) * 100).toStringAsFixed(0)}%'
            : '';
        return '上传中$pct · ${_formatBytes(job.uploadedBytes)} / ${_formatBytes(job.expectedSize)}';
      case DriveBackupState.verifying:
        return '校验中…';
      case DriveBackupState.queued:
      case DriveBackupState.waitingNetwork:
      case DriveBackupState.waitingWifi:
        return _groupLabel(job.state);
      case DriveBackupState.failed:
        return '失败：${job.reason ?? '未知错误'}';
      case DriveBackupState.done:
        return job.reason == 'existing'
            ? '已备份（云端已存在）'
            : '已备份 · ${_formatBytes(job.expectedSize)}';
      case DriveBackupState.skipped:
        return driveDiffersText(job.reason) ??
            '已跳过：${job.reason == 'source_missing' ? '源文件不在本机' : (job.reason ?? '')}';
      case DriveBackupState.unchecked:
        return '待核对 · 正在后台与云端文件比对';
      case DriveBackupState.cloudMissing:
        return _isLost(job) ? '本机和云端都没有这个文件' : '云端缺失 · 点击重新备份';
      case DriveBackupState.cloudOnly:
        return '仅在云端 · 可按需下载回相册';
      case DriveBackupState.restoring:
        return '正在下载回手机…';
      case DriveBackupState.cancelled:
      case DriveBackupState.none:
        return '';
    }
  }

  // ------------------------------------------------------------------- build

  Widget _menu(_UploadSummary summary) => PopupMenuButton<String>(
    tooltip: '上传队列操作',
    onSelected: (action) => _logged(action, () async {
      switch (action) {
        case 'cancel_all':
          await widget.gateway.cancelAllQueued();
        case 'retry_failed':
          await widget.gateway.retryAllFailed();
        case 'remove_failed':
          await widget.gateway.removeAllFailed();
        case 'clear_completed':
          await widget.gateway.clearCompleted();
      }
      return null;
    }),
    itemBuilder: (_) => [
      if (summary.unfinished)
        const PopupMenuItem(value: 'cancel_all', child: Text('取消全部排队')),
      if (summary.failed) ...[
        const PopupMenuItem(value: 'retry_failed', child: Text('重试全部失败')),
        const PopupMenuItem(value: 'remove_failed', child: Text('移除全部失败')),
      ],
      if (summary.completed)
        const PopupMenuItem(value: 'clear_completed', child: Text('清除已完成')),
    ],
  );

  Widget _pausedCard(String reason) {
    final cs = Theme.of(context).colorScheme;
    return Card(
      color: cs.surfaceContainerHighest,
      margin: const EdgeInsets.fromLTRB(12, 12, 12, 0),
      child: ListTile(
        leading: Icon(Icons.pause_circle_outline, color: cs.primary),
        title: Text(switch (reason) {
          'needs_reauth' => '需要重新授权',
          'storage_quota_exceeded' => 'Drive 空间不足，已暂停',
          _ => '队列已暂停',
        }),
        trailing: TextButton(
          onPressed: () => _logged('resume_all', () async {
            await widget.gateway.resumeQueue();
            return null;
          }),
          child: const Text('恢复'),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: const Text('上传队列'),
      actions: [
        ValueListenableBuilder(
          valueListenable: _summary,
          builder: (context, summary, _) {
            final paused = summary.pausedReason == 'user';
            return Row(
              children: [
                if (summary.unfinished)
                  TextButton(
                    onPressed: () =>
                        _logged(paused ? 'resume_all' : 'pause_all', () async {
                          if (paused) {
                            await widget.gateway.resumeQueue();
                          } else {
                            await widget.gateway.pauseQueue('user');
                          }
                          return null;
                        }),
                    child: Text(paused ? '全部继续' : '全部暂停'),
                  ),
                _menu(summary),
              ],
            );
          },
        ),
      ],
    ),
    body: _loading
        ? const Center(child: CircularProgressIndicator())
        : Column(
            children: [
              ValueListenableBuilder(
                valueListenable: _summary,
                builder: (context, summary, _) {
                  final reason = summary.pausedReason;
                  return reason == null || _queue.isEmpty
                      ? const SizedBox.shrink()
                      : _pausedCard(reason);
                },
              ),
              Expanded(
                child: TransferQueueView(
                  queue: QueueLog.upload,
                  controller: _queue,
                  emptyText: '暂无上传任务',
                  onAction: (op, group, file) =>
                      unawaited(_onAction(op, group, file)),
                ),
              ),
            ],
          ),
  );
}
