import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:photo_manager/photo_manager.dart';

import '../services/drive_prototype_service.dart';
import '../services/history_db.dart';

/// 开发者选项：Google Drive 云备份原型（P1-0）。
class DrivePrototypePage extends StatefulWidget {
  const DrivePrototypePage({super.key});

  @override
  State<DrivePrototypePage> createState() => _DrivePrototypePageState();
}

class _DrivePrototypePageState extends State<DrivePrototypePage> {
  DriveAuthState? _authState;
  String? _folderId;
  String _statusText = '就绪';
  double? _progress;
  bool _slowMode = false;
  Map<Object?, Object?>? _unfinishedSession;
  List<_PickableHistoryItem> _historyItems = const [];
  StreamSubscription<Map<Object?, Object?>>? _sub;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _sub = DrivePrototypeService.events.listen(_onDriveEvent);
    _refresh();
  }

  @override
  void dispose() {
    _sub?.cancel();
    super.dispose();
  }

  void _onDriveEvent(Map<Object?, Object?> event) {
    if (!mounted) return;
    final type = event['type'] as String?;
    if (type == 'bg_token_test') {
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
    } else if (type == 'upload_state') {
      final state = event['state'] as String?;
      final up = (event['uploadedBytes'] as num?)?.toInt() ?? 0;
      final total = (event['totalBytes'] as num?)?.toInt() ?? 0;
      setState(() {
        if (state == 'waiting_network') {
          _statusText = '网络不可用，恢复后自动继续（已传 $up / $total 字节）';
        } else if (state == 'running') {
          _statusText = '正在继续上传（$up / $total 字节）...';
        }
      });
    } else if (type == 'upload_progress') {
      final up = (event['uploadedBytes'] as num?)?.toInt() ?? 0;
      final total = (event['totalBytes'] as num?)?.toInt() ?? 0;
      final chunkIdx = (event['chunkIndex'] as num?)?.toInt() ?? 0;
      final totalChunks = (event['totalChunks'] as num?)?.toInt() ?? 0;
      setState(() {
        _progress = total > 0 ? (up / total).clamp(0.0, 1.0) : null;
        _statusText = '上传中：$up / $total 字节（分片 $chunkIdx / $totalChunks）';
      });
    } else if (type == 'upload_done') {
      setState(() {
        _progress = 1.0;
        _unfinishedSession = null;
        _statusText =
            '上传完成并校验 MD5 通过：fileId=${event['driveFileId']} (${event['uploadedBytes']} 字节)';
      });
    } else if (type == 'upload_error') {
      final msg = (event['message'] as String?) ?? '上传失败，请重试';
      _refreshSessionOnly();
      setState(() {
        _statusText = msg;
      });
    }
  }

  Future<void> _refreshSessionOnly() async {
    final latest = await DrivePrototypeService.getLatestUploadSession();
    if (!mounted) return;
    setState(() {
      _unfinishedSession =
          (latest != null && latest['state'] != 'completed') ? latest : null;
    });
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
      if (items.length >= 15) break;
    }
    final latest = await DrivePrototypeService.getLatestUploadSession();
    if (!mounted) return;
    setState(() {
      _authState = auth;
      _historyItems = items;
      _unfinishedSession =
          (latest != null && latest['state'] != 'completed') ? latest : null;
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

  Future<void> _uploadHistoryItem(_PickableHistoryItem item) async {
    await _runAction(() async {
      final mediaId = item.file.mediaId!;
      final entity = await AssetEntity.fromId(mediaId);
      final localFile = await entity?.file;
      if (localFile == null || !localFile.existsSync()) {
        setState(() => _statusText = '无法读取本地文件');
        return;
      }
      final assetId =
          item.file.assetId ?? '${item.record.platform}:${item.record.postId}#${item.file.itemIndex}';
      final mime = item.file.isImage ? 'image/jpeg' : 'video/mp4';
      setState(() {
        _progress = 0;
        _statusText = _slowMode
            ? '已提交到 TransferService（慢速 256KB 分片模式）...'
            : '已提交到 TransferService 上传...';
      });
      await DrivePrototypeService.uploadFile(
        filePath: localFile.path,
        fileName: item.file.filename,
        mimeType: mime,
        assetId: assetId,
        slowMode: _slowMode,
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    final auth = _authState;
    final unfinished = _unfinishedSession;
    return Scaffold(
      appBar: AppBar(title: const Text('Drive 云备份原型（P1-0）')),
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
                  if (_progress != null) ...[
                    const SizedBox(height: 8),
                    LinearProgressIndicator(value: _progress),
                  ],
                ],
              ),
            ),
          ),
          if (unfinished != null) ...[
            const SizedBox(height: 8),
            Card(
              color: Theme.of(context).colorScheme.secondaryContainer,
              child: ListTile(
                title: Text('存在未完成的上传：${unfinished['fileName']}'),
                subtitle: Text(
                  '状态=${unfinished['state']} · 已传 ${unfinished['uploadedBytes']} / ${unfinished['fileSize']} 字节',
                ),
                trailing: ElevatedButton(
                  onPressed: _busy
                      ? null
                      : () => _runAction(() async {
                            setState(() => _statusText = '正在从断点继续上传...');
                            await DrivePrototypeService.resumeLatestUpload(
                              slowMode: _slowMode,
                            );
                          }),
                  child: const Text('继续上传'),
                ),
              ),
            ),
          ],
          const SizedBox(height: 8),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('慢速上传（测试续传用）'),
            subtitle: const Text('256KB 分片，每片完成后休眠 2 秒'),
            value: _slowMode,
            onChanged: (v) => setState(() => _slowMode = v),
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
          const Text('选择历史文件上传（MD5 校验）', style: TextStyle(fontWeight: FontWeight.w600)),
          const SizedBox(height: 8),
          if (_historyItems.isEmpty)
            const Text('暂无可上传的本地历史文件')
          else
            for (final item in _historyItems)
              ListTile(
                dense: true,
                title: Text(item.file.filename, maxLines: 1, overflow: TextOverflow.ellipsis),
                subtitle: Text('${item.record.platform} · mediaId=${item.file.mediaId}'),
                trailing: const Icon(Icons.cloud_upload_outlined),
                onTap: _busy ? null : () => _uploadHistoryItem(item),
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
