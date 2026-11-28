import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../services/drive_prototype_service.dart';
import '../services/drive_upload_service.dart';
import '../services/history_db.dart';

/// 开发者选项：Google Drive 云备份原型（P1-0 / P1-2 队列接入）。
class DrivePrototypePage extends StatefulWidget {
  const DrivePrototypePage({super.key});

  @override
  State<DrivePrototypePage> createState() => _DrivePrototypePageState();
}

class _DrivePrototypePageState extends State<DrivePrototypePage> {
  DriveAuthState? _authState;
  String? _folderId;
  String _statusText = '就绪';
  List<_PickableHistoryItem> _historyItems = const [];
  final Set<String> _selectedMediaIds = <String>{};
  List<DriveUploadJobStatus> _queueJobs = const [];
  StreamSubscription<Map<Object?, Object?>>? _protoSub;
  StreamSubscription<DriveUploadEvent>? _queueSub;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _protoSub = DrivePrototypeService.events.listen(_onProtoEvent);
    _queueSub = DriveUploadService.events.listen(_onQueueEvent);
    _refresh();
  }

  @override
  void dispose() {
    _protoSub?.cancel();
    _queueSub?.cancel();
    super.dispose();
  }

  void _onProtoEvent(Map<Object?, Object?> event) {
    if (!mounted) return;
    if (event['type'] == 'bg_token_test') {
      final ok = event['ok'] == true;
      final hasRes = event['hasResolution'] == true;
      final silentOk = event['silentOk'] == true;
      final listStatus = event['listStatus'];
      final count = event['fileCount'];
      final ms = event['durationMs'];
      setState(() {
        _statusText = ok
            ? '后台服务测试成功：silent_ok=$silentOk, hasResolution=$hasRes, list_status=$listStatus, 文件数=$count (${ms}ms)'
            : '后台服务测试未完成：silent_ok=$silentOk, hasResolution=$hasRes, list_status=$listStatus (${ms}ms)';
      });
    }
  }

  Future<void> _onQueueEvent(DriveUploadEvent _) async {
    final snap = await DriveUploadService.snapshot();
    if (!mounted) return;
    setState(() => _queueJobs = snap);
  }

  Future<void> _refresh() async {
    final auth = await DrivePrototypeService.getAuthState();
    final db = await HistoryDb.instance();
    final recent = await db.recent(limit: 20);
    final items = <_PickableHistoryItem>[];
    for (final rec in recent) {
      for (final f in rec.files) {
        if (f.mediaId != null && f.mediaId!.isNotEmpty) {
          items.add(_PickableHistoryItem(record: rec, file: f));
        }
      }
      if (items.length >= 20) break;
    }
    final snap = await DriveUploadService.snapshot();
    if (!mounted) return;
    setState(() {
      _authState = auth;
      _historyItems = items;
      _queueJobs = snap;
    });
  }

  Future<void> _runAction(Future<void> Function() fn) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await fn();
    } on PlatformException catch (e) {
      if (mounted) {
        setState(() => _statusText = e.message ?? '操作失败，请重试');
      }
    } catch (_) {
      if (mounted) {
        setState(() => _statusText = '操作失败，请重试');
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _enqueueSelected() async {
    final chosen = _historyItems
        .where((i) => _selectedMediaIds.contains(i.file.mediaId))
        .toList();
    if (chosen.isEmpty) {
      setState(() => _statusText = '请先勾选至少一个历史文件');
      return;
    }
    await _runAction(() async {
      final requests = chosen.map((item) {
        final role = item.file.filename.toLowerCase().endsWith('.xmp') ? 'xmp' : 'main';
        final mime = item.file.isImage ? 'image/jpeg' : 'video/mp4';
        return DriveUploadRequestItem(
          mediaId: item.file.mediaId!,
          platform: item.record.platform,
          postId: item.record.postId,
          itemIndex: item.file.itemIndex,
          role: role,
          fileName: item.file.filename,
          mimeType: mime,
          downloadedAt: item.file.savedAt,
          expectedSize: item.file.size ?? 0,
        );
      }).toList();
      final count = await DriveUploadService.enqueueUpload(requests);
      final snap = await DriveUploadService.snapshot();
      if (!mounted) return;
      setState(() {
        _selectedMediaIds.clear();
        _queueJobs = snap;
        _statusText = '已入队 $count 个上传任务';
      });
    });
  }

  static String _stateLabel(DriveUploadJobStatus job) {
    switch (job.state) {
      case DriveBackupState.queued:
        return '排队中';
      case DriveBackupState.waitingNetwork:
        return '等待网络';
      case DriveBackupState.uploading:
        return '上传中';
      case DriveBackupState.verifying:
        return '校验中';
      case DriveBackupState.done:
        return job.reason == 'existing' ? '已完成（云端已存在）' : '已完成';
      case DriveBackupState.failed:
        return '失败（${job.reason ?? "未知"}）';
      case DriveBackupState.skipped:
        return '已跳过（${job.reason ?? "未知"}）';
      case DriveBackupState.none:
        return '未开始';
    }
  }

  @override
  Widget build(BuildContext context) {
    final auth = _authState;
    return Scaffold(
      appBar: AppBar(title: const Text('Drive 云备份原型（P1-0 / P1-2）')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Card(
            child: Padding(
              padding: const EdgeInsets.all(14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '账号状态：${auth?.signedIn == true ? (auth?.maskedEmail ?? "已登录") : "未登录"}',
                    style: const TextStyle(fontWeight: FontWeight.w600),
                  ),
                  const SizedBox(height: 4),
                  Text('drive.file 授权缓存：${auth?.hasDriveScope == true ? "已授权" : "未授权/未确认"}'),
                  if (_folderId != null) Text('EasySave 文件夹 ID：$_folderId'),
                  const SizedBox(height: 8),
                  Text('状态：$_statusText'),
                ],
              ),
            ),
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              ElevatedButton(
                onPressed: _busy
                    ? null
                    : () => _runAction(() async {
                          final res = await DrivePrototypeService.signIn();
                          setState(() {
                            _authState = res;
                            _statusText = '登录成功：${res.maskedEmail}';
                          });
                        }),
                child: const Text('1. 登录 Google'),
              ),
              ElevatedButton(
                onPressed: _busy
                    ? null
                    : () => _runAction(() async {
                          final ok = await DrivePrototypeService.authorizeDrive();
                          await _refresh();
                          setState(() {
                            _statusText = ok ? 'drive.file 授权成功' : 'drive.file 授权已取消';
                          });
                        }),
                child: const Text('2. 授权 drive.file'),
              ),
              OutlinedButton(
                onPressed: _busy
                    ? null
                    : () => _runAction(() async {
                          await DrivePrototypeService.testBackgroundToken(delayMs: 10000);
                          setState(() => _statusText = '已预约后台服务测试（10 秒后执行，可立即切到后台）...');
                        }),
                child: const Text('3. 后台服务测试（10s 后执行）'),
              ),
              OutlinedButton(
                onPressed: _busy
                    ? null
                    : () => _runAction(() async {
                          final id = await DrivePrototypeService.ensureEasySaveFolder();
                          setState(() {
                            _folderId = id;
                            _statusText = 'EasySave 文件夹就绪：$id';
                          });
                        }),
                child: const Text('4. 创建/复用 EasySave 文件夹'),
              ),
              TextButton(
                onPressed: _busy
                    ? null
                    : () => _runAction(() async {
                          await DrivePrototypeService.signOut();
                          await _refresh();
                          setState(() {
                            _folderId = null;
                            _statusText = '已退出登录';
                          });
                        }),
                child: const Text('退出登录'),
              ),
            ],
          ),
          const SizedBox(height: 16),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text('上传队列（${_queueJobs.length}）', style: const TextStyle(fontWeight: FontWeight.w600)),
              IconButton(
                icon: const Icon(Icons.refresh),
                onPressed: _refresh,
              ),
            ],
          ),
          if (_queueJobs.isEmpty)
            const Text('队列为空')
          else
            for (final job in _queueJobs)
              Card(
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(job.fileName, maxLines: 1, overflow: TextOverflow.ellipsis),
                      const SizedBox(height: 2),
                      Text(
                        '${job.platform} · ${job.role} · ${_stateLabel(job)}',
                        style: const TextStyle(fontSize: 12),
                      ),
                      if (job.expectedSize > 0) ...[
                        const SizedBox(height: 4),
                        LinearProgressIndicator(
                          value: (job.uploadedBytes / job.expectedSize).clamp(0.0, 1.0),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          '${job.uploadedBytes} / ${job.expectedSize} 字节',
                          style: const TextStyle(fontSize: 11),
                        ),
                      ],
                      Row(
                        mainAxisAlignment: MainAxisAlignment.end,
                        children: [
                          if (job.state == DriveBackupState.failed ||
                              job.state == DriveBackupState.skipped)
                            TextButton(
                              onPressed: () => DriveUploadService.retry(job.assetId),
                              child: const Text('重试'),
                            ),
                          if (job.state == DriveBackupState.queued ||
                              job.state == DriveBackupState.waitingNetwork ||
                              job.state == DriveBackupState.uploading)
                            TextButton(
                              onPressed: () => DriveUploadService.cancel(job.assetId),
                              child: const Text('取消'),
                            ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
          const SizedBox(height: 16),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              const Text('选择历史文件加入队列', style: TextStyle(fontWeight: FontWeight.w600)),
              FilledButton(
                onPressed: _busy ? null : _enqueueSelected,
                child: Text('入队 (${_selectedMediaIds.length})'),
              ),
            ],
          ),
          const SizedBox(height: 8),
          if (_historyItems.isEmpty)
            const Text('暂无可上传的本地历史文件')
          else
            for (final item in _historyItems)
              CheckboxListTile(
                dense: true,
                value: _selectedMediaIds.contains(item.file.mediaId),
                title: Text(item.file.filename, maxLines: 1, overflow: TextOverflow.ellipsis),
                subtitle: Text('${item.record.platform} · postId=${item.record.postId} · #${item.file.itemIndex}'),
                onChanged: (checked) {
                  setState(() {
                    if (checked == true) {
                      _selectedMediaIds.add(item.file.mediaId!);
                    } else {
                      _selectedMediaIds.remove(item.file.mediaId);
                    }
                  });
                },
              ),
        ],
      ),
    );
  }
}

class _PickableHistoryItem {
  _PickableHistoryItem({required this.record, required this.file});
  final HistoryRecord record;
  final HistoryFile file;
}
