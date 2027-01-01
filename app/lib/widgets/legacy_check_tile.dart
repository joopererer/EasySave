import 'dart:async';

import 'package:flutter/material.dart';

import '../services/drive_upload_service.dart';

/// How far the comparison of old backups is. Shows nothing when none is left.
class LegacyCheckTile extends StatefulWidget {
  const LegacyCheckTile({
    super.key,
    this.load = DriveUploadService.legacyCheckStatus,
  });

  final Future<({int left, String state})> Function() load;

  @override
  State<LegacyCheckTile> createState() => _LegacyCheckTileState();
}

class _LegacyCheckTileState extends State<LegacyCheckTile> {
  Timer? _timer;
  int _left = 0;
  String _state = 'idle';

  @override
  void initState() {
    super.initState();
    unawaited(_read());
  }

  Future<void> _read() async {
    final status = await widget.load();
    if (!mounted) return;
    if (status.left != _left || status.state != _state) {
      setState(() {
        _left = status.left;
        _state = status.state;
      });
    }
    _timer = status.left > 0
        ? Timer(const Duration(seconds: 3), () => unawaited(_read()))
        : null;
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_left <= 0) return const SizedBox.shrink();
    final text = switch (_state) {
      'running' => '正在核对旧备份：还剩 $_left 个，完成前暂不能释放',
      'battery' => '核对旧备份已暂停（电量低）：还剩 $_left 个，完成前暂不能释放',
      'transfer' => '核对旧备份已暂停（正在上传或下载）：还剩 $_left 个，完成前暂不能释放',
      _ => '还有 $_left 个旧备份等待核对，完成前暂不能释放',
    };
    final color = Theme.of(context).colorScheme.onSurfaceVariant;
    return Padding(
      key: const Key('cloud_legacy_check'),
      padding: const EdgeInsets.fromLTRB(4, 12, 4, 0),
      child: Row(
        children: [
          Icon(Icons.fact_check_outlined, size: 18, color: color),
          const SizedBox(width: 8),
          Expanded(
            child: Text(text, style: TextStyle(fontSize: 13, color: color)),
          ),
        ],
      ),
    );
  }
}
