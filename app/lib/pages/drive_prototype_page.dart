import 'dart:async';

import 'package:flutter/material.dart';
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
      final ms = event['durationMs'];
      final err = event['error'];
      setState(() {
        _statusText = ok
            ? '后台 Service 静默取 Token 成功（${ms}ms, hasResolution=false）'
            : '后台 Service 静默取 Token 失败（hasResolution=$hasRes, ms=$ms, err=$err）';
      });
    } else if (type == 'upload_progress') {
      final up = (event['uploadedBytes'] as num?)?.toDouble() ?? 0;
      final total = (event['totalBytes'] as num?)?.toDouble() ?? 0;
      setState(() {
        _progress = total > 0 ? (up / total).clamp(0.0, 1.0) : null;
        _statusText = '上传中：${up.toInt()} / ${total.toInt()} 字节';
      });
    } else if (type == 'upload_done') {
      setState(() {
        _progress = 1.0;
        _statusText =
            '上传完成并校验 MD5 通过：fileId=${event['driveFileId']} (${event['uploadedBytes']} 字节)';
      });
    } else if (type == 'upload_error') {
      setState(() {
        _statusText = '上传失败：${event['error']}';
      });
    }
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
      if (latest != null && _statusText == '就绪') {
        _statusText =
            '上次会话：state=${latest['state']} uploaded=${latest['uploadedBytes']}/${latest['fileSize']}';
      }
    });
  }

  Future<void> _runAction(Future<void> Function() fn) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await fn();
    } catch (e) {
      if (mounted) {
        setState(() => _statusText = '操作失败：$e');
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
        setState(() => _statusText = '无法读取本地文件（mediaId=$mediaId）');
        return;
      }
      final assetId =
          item.file.assetId ?? '${item.record.platform}:${item.record.postId}#${item.file.itemIndex}';
      final mime = item.file.isImage ? 'image/jpeg' : 'video/mp4';
      setState(() {
        _progress = 0;
        _statusText = '已提交到 TransferService 上传...';
      });
      await DrivePrototypeService.uploadFile(
        filePath: localFile.path,
        fileName: item.file.filename,
        mimeType: mime,
        assetId: assetId,
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    final auth = _authState;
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
          const SizedBox(height: 12),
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
                            _statusText = ok ? 'drive.file 授权成功' : 'drive.file 授权被取消或失败';
                          });
                        }),
                child: const Text('2. 授权 drive.file'),
              ),
              OutlinedButton(
                onPressed: _busy
                    ? null
                    : () => _runAction(() async {
                          await DrivePrototypeService.testBackgroundToken();
                          setState(() => _statusText = '已触发 TransferService 后台取 Token 测试...');
                        }),
                child: const Text('3. 后台 Service 取 Token'),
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
          const Text('选择历史文件上传（8MB 分片 + MD5 校验）', style: TextStyle(fontWeight: FontWeight.w600)),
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

