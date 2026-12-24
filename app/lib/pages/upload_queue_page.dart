import 'dart:async';

import 'package:flutter/material.dart';

import '../services/drive_backup_state.dart';
import '../services/drive_upload_service.dart';
import '../theme/app_theme.dart';
import '../widgets/drive_backup_badge.dart';
import '../widgets/history_cards.dart' show formatSavedAt;

String? _queueTime(DriveUploadJobStatus job) {
  final time = job.state.isTerminal
      ? job.completedAt ?? job.updatedAt
      : job.addedAt;
  if (time <= 0) return null;
  final date = DateTime.fromMillisecondsSinceEpoch(time);
  final minutes = DateTime.now().difference(date).inMinutes;
  if (minutes <= 0) return '刚刚';
  if (minutes < 60) return '$minutes 分钟前';
  return formatSavedAt(date);
}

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
    final list = entry.value..sort((a, b) => a.itemIndex.compareTo(b.itemIndex));
    final first = list.first;
    final states = list.map((j) => j.state);
    final worst = DriveBackupCoordinator.aggregateStates(states);
    final differs = list.any((job) => job.differsFromCloud);
    final effectiveWorst =
        differs && (worst == DriveBackupState.none || worst == DriveBackupState.done)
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
    final cmp = _bucketOrder(a.worstState).compareTo(_bucketOrder(b.worstState));
    if (cmp != 0) return cmp;
    final aTs = a.jobs.map((j) => j.downloadedAt).fold(0, (p, c) => c > p ? c : p);
    final bTs = b.jobs.map((j) => j.downloadedAt).fold(0, (p, c) => c > p ? c : p);
    return bTs.compareTo(aTs);
  });

  completed.sort((a, b) {
    final aTs = a.jobs.map((j) => j.downloadedAt).fold(0, (p, c) => c > p ? c : p);
    final bTs = b.jobs.map((j) => j.downloadedAt).fold(0, (p, c) => c > p ? c : p);
    return bTs.compareTo(aTs);
  });

  return (
    activeGroups: active,
    completedGroups: completed.take(50).toList(),
  );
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
  Future<Map<String, dynamic>> rebackupMissing({required String platform, String? postId});
}

class DefaultUploadQueueGateway implements UploadQueueGateway {
  const DefaultUploadQueueGateway();

  @override
  Future<List<DriveUploadJobStatus>> snapshot() => DriveUploadService.snapshot();

  @override
  Future<DriveQueueStatus> getQueueStatus() => DriveUploadService.getQueueStatus();

  @override
  Stream<DriveUploadEvent> get progressEvents => DriveBackupCoordinator.instance.progressEvents;

  @override
  Future<void> pauseQueue(String reason) => DriveUploadService.pauseQueue(reason);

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
  Future<Map<String, dynamic>> rebackupMissing({required String platform, String? postId}) =>
      DriveUploadService.rebackupMissing(platform: platform, postId: postId);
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

class _UploadQueuePageState extends State<UploadQueuePage> {
  List<DriveUploadJobStatus> _jobs = const [];
  String? _pausedReason;
  bool _loading = true;
  bool _completedExpanded = false;
  StreamSubscription<DriveUploadEvent>? _sub;

  @override
  void initState() {
    super.initState();
    _load();
    _sub = widget.gateway.progressEvents.listen(_onEvent);
  }

  @override
  void dispose() {
    _sub?.cancel();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final jobs = await widget.gateway.snapshot();
      final status = await widget.gateway.getQueueStatus();
      if (!mounted) return;
      setState(() {
        _jobs = jobs;
        _pausedReason = status.pausedReason;
        _loading = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() => _loading = false);
    }
  }

  void _onEvent(DriveUploadEvent event) {
    if (event.type == 'job_progress' && event.assetId.isNotEmpty) {
      final idx = _jobs.indexWhere((j) => j.assetId == event.assetId);
      if (idx >= 0 && mounted) {
        final cur = _jobs[idx];
        final updated = cur.copyWith(
          expectedSize: event.totalBytes > 0 ? event.totalBytes : cur.expectedSize,
          uploadedBytes: event.uploadedBytes,
        );
        setState(() {
          _jobs = List.of(_jobs)..[idx] = updated;
        });
      }
      return;
    }
    unawaited(_load());
  }

  Future<void> _rebackupGroup(UploadPostGroup group) async {
    Map<String, dynamic> res;
    try {
      res = await widget.gateway.rebackupMissing(platform: group.platform, postId: group.postId);
    } catch (_) {
      res = const <String, dynamic>{};
    }
    await _load();
    if (!mounted) return;
    final enqueued = (res['enqueued'] as num?)?.toInt() ?? 0;
    final targets = (res['targets'] as num?)?.toInt() ?? 0;
    final message = enqueued > 0
        ? '已重新加入备份队列（$enqueued 个文件）'
        : (targets == 0 ? '没有需要补传的文件' : '本机和云端都没有这个文件');
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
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

  String _subtitleFor(DriveUploadJobStatus job) {
    if (job.isPostJson) {
      // build 110: the posts JSON task is shown as one "帖子信息" row.
      return '帖子信息 · ${DriveBackupBadge.labelFor(job.state, pausedReason: _pausedReason)}';
    }
    switch (job.state) {
      case DriveBackupState.uploading:
        final pct = job.expectedSize > 0
            ? ' ${(job.uploadedBytes * 100 / job.expectedSize).clamp(0, 100).toStringAsFixed(0)}%'
            : '';
        return '上传中$pct · ${_formatBytes(job.uploadedBytes)} / ${_formatBytes(job.expectedSize)}';
      case DriveBackupState.verifying:
        return '校验中…';
      case DriveBackupState.waitingNetwork:
        return '等待网络';
      case DriveBackupState.waitingWifi:
        return '等待 Wi-Fi';
      case DriveBackupState.queued:
        if (_pausedReason == 'needs_reauth') return '需要重新授权';
        if (_pausedReason == 'storage_quota_exceeded') return 'Drive 空间不足';
        if (_pausedReason == 'user') return '已暂停';
        return '排队中';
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
        return '云端缺失 · 点击重新备份';
      case DriveBackupState.cloudOnly:
        return '仅在云端 · 可按需下载回相册';
      case DriveBackupState.restoring:
        return '正在下载回手机…';
      case DriveBackupState.cancelled:
      case DriveBackupState.none:
        return '';
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final grouped = groupAndSortUploadJobs(_jobs);
    final activeGroups = grouped.activeGroups;
    final completedGroups = grouped.completedGroups;

    final hasQueuedOrActive = _jobs.any((j) => !j.state.isTerminal);
    final hasFailed = _jobs.any((j) => j.state == DriveBackupState.failed);
    final isPausedByUser = _pausedReason == 'user';

    return Scaffold(
      appBar: AppBar(
        title: const Text('上传队列'),
        actions: [
          if (hasQueuedOrActive)
            TextButton(
              onPressed: () async {
                if (isPausedByUser) {
                  await widget.gateway.resumeQueue();
                } else {
                  await widget.gateway.pauseQueue('user');
                }
                await _load();
              },
              child: Text(isPausedByUser ? '全部继续' : '全部暂停'),
            ),
          PopupMenuButton<String>(
            onSelected: (action) async {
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
              await _load();
            },
            itemBuilder: (_) => [
              if (hasQueuedOrActive)
                const PopupMenuItem(value: 'cancel_all', child: Text('取消全部排队')),
              if (hasFailed) ...[
                const PopupMenuItem(value: 'retry_failed', child: Text('重试全部失败')),
                const PopupMenuItem(value: 'remove_failed', child: Text('移除全部失败')),
              ],
              if (completedGroups.isNotEmpty)
                const PopupMenuItem(value: 'clear_completed', child: Text('清除已完成')),
            ],
          ),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : (activeGroups.isEmpty && completedGroups.isEmpty)
              ? Center(
                  child: Text(
                    '暂无上传任务',
                    style: TextStyle(color: cs.onSurfaceVariant),
                  ),
                )
              : ListView(
                  padding: const EdgeInsets.all(16),
                  children: [
                    if (_pausedReason != null)
                      Card(
                        color: cs.surfaceContainerHighest,
                        margin: const EdgeInsets.only(bottom: 12),
                        child: ListTile(
                          leading: Icon(Icons.pause_circle_outline, color: cs.primary),
                          title: Text(
                            _pausedReason == 'needs_reauth'
                                ? '需要重新授权'
                                : _pausedReason == 'storage_quota_exceeded'
                                    ? 'Drive 空间不足，已暂停'
                                    : '队列已暂停',
                          ),
                          trailing: TextButton(
                            onPressed: () async {
                              await widget.gateway.resumeQueue();
                              await _load();
                            },
                            child: const Text('恢复'),
                          ),
                        ),
                      ),
                    for (final group in activeGroups) _buildGroupCard(group),
                    if (completedGroups.isNotEmpty) ...[
                      const SizedBox(height: 8),
                      Card(
                        child: ExpansionTile(
                          initiallyExpanded: _completedExpanded,
                          onExpansionChanged: (v) => setState(() => _completedExpanded = v),
                          title: Text(
                            '已完成 (${completedGroups.length})',
                            style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
                          ),
                          children: [
                            for (final group in completedGroups)
                              _buildGroupCard(group, embedded: true),
                          ],
                        ),
                      ),
                    ],
                  ],
                ),
    );
  }

  Widget _buildGroupCard(UploadPostGroup group, {bool embedded = false}) {
    final cs = Theme.of(context).colorScheme;
    final differs = group.worstState == DriveBackupState.skipped &&
        group.jobs.any((job) => job.differsFromCloud);
    final stateColor = differs
        ? DriveBackupBadge.kFailedOrange
        : DriveBackupBadge.colorFor(group.worstState, context, onDark: false);
    final hasGroupActive = group.jobs.any((j) => !j.state.isTerminal);
    final hasGroupFailed = group.jobs.any((j) => j.state == DriveBackupState.failed);
    final hasGroupMissing = group.jobs.any((j) => j.state == DriveBackupState.cloudMissing);

    final content = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 8, 6),
          child: Row(
            children: [
              DriveBackupBadge(state: group.worstState),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  '${group.platform.toUpperCase()} · ${group.postId}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13),
                ),
              ),
              Text(
                differs
                    ? '与云端不一致'
                    : DriveBackupBadge.labelFor(group.worstState, pausedReason: _pausedReason),
                style: TextStyle(fontSize: 12, color: stateColor, fontWeight: FontWeight.w500),
              ),
              if (hasGroupMissing)
                IconButton(
                  tooltip: '重新备份',
                  icon: const Icon(Icons.cloud_upload_outlined, size: 18),
                  onPressed: () => _rebackupGroup(group),
                ),
              if (hasGroupFailed)
                IconButton(
                  tooltip: '重试整组',
                  icon: const Icon(Icons.refresh, size: 18),
                  onPressed: () async {
                    for (final j in group.jobs) {
                      if (j.state == DriveBackupState.failed) {
                        await widget.gateway.retry(j.assetId);
                      }
                    }
                    await _load();
                  },
                ),
              if (hasGroupFailed || hasGroupMissing)
                IconButton(
                  tooltip: '移除整组',
                  icon: const Icon(Icons.delete_outline, size: 18),
                  onPressed: () async {
                    for (final j in group.jobs) {
                      if (j.state == DriveBackupState.failed ||
                          j.state == DriveBackupState.cloudMissing) {
                        await widget.gateway.cancel(j.assetId);
                      }
                    }
                    await _load();
                  },
                ),
              if (hasGroupActive)
                IconButton(
                  tooltip: '取消整组',
                  icon: const Icon(Icons.close, size: 18),
                  onPressed: () async {
                    for (final j in group.jobs) {
                      if (!j.state.isTerminal) {
                        await widget.gateway.cancel(j.assetId);
                      }
                    }
                    await _load();
                  },
                ),
            ],
          ),
        ),
        for (final job in group.jobs) ...[
          const Divider(height: 1),
          ListTile(
            dense: true,
            onTap: job.state == DriveBackupState.cloudMissing
                ? () => _rebackupGroup(group)
                : null,
            leading: Icon(
              job.isPostJson
                  ? Icons.description_outlined
                  : (job.role == 'xmp'
                      ? Icons.description_outlined
                      : (job.mimeType.startsWith('video/')
                          ? Icons.videocam_outlined
                          : Icons.image_outlined)),
              size: 20,
              color: DriveBackupBadge.colorFor(job.state, context, onDark: false),
            ),
            title: Text(
              job.isPostJson
                  ? '帖子信息'
                  : (job.fileName.isNotEmpty ? job.fileName : job.assetId),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
            subtitle: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(_subtitleFor(job), style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
                if (job.state == DriveBackupState.uploading && job.expectedSize > 0)
                  Padding(
                    padding: const EdgeInsets.only(top: 4),
                    child: LinearProgressIndicator(
                      value: (job.uploadedBytes / job.expectedSize).clamp(0.0, 1.0),
                      minHeight: 3,
                      color: AppTokens.primary,
                    ),
                  ),
              ],
            ),
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (_queueTime(job) case final time?)
                  Text(time, style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant)),
                if (!job.state.isTerminal)
                  IconButton(
                    tooltip: '取消',
                    icon: const Icon(Icons.close, size: 18),
                    onPressed: () async {
                      await widget.gateway.cancel(job.assetId);
                      await _load();
                    },
                  )
                else if (job.state == DriveBackupState.cloudMissing)
                  IconButton(
                    tooltip: '移除',
                    icon: const Icon(Icons.close, size: 18),
                    onPressed: () async {
                      await widget.gateway.cancel(job.assetId);
                      await _load();
                    },
                  )
                else if (job.state == DriveBackupState.failed)
                  Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          IconButton(
                            tooltip: '重试',
                            icon: const Icon(Icons.refresh, size: 18),
                            onPressed: () async {
                              await widget.gateway.retry(job.assetId);
                              await _load();
                            },
                          ),
                          IconButton(
                            tooltip: '移除',
                            icon: const Icon(Icons.close, size: 18),
                            onPressed: () async {
                              await widget.gateway.cancel(job.assetId);
                              await _load();
                            },
                          ),
                        ],
                      ),
              ],
            ),
          ),
        ],
      ],
    );

    if (embedded) return content;
    return Card(
      margin: const EdgeInsets.only(bottom: 10),
      child: content,
    );
  }
}

