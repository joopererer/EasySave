import 'package:flutter/material.dart';

import '../pages/auto_free_settings_page.dart';
import '../services/auto_free_service.dart';

/// The one row "我的" keeps about the reminder. Reads stored results only.
class AutoFreeSummaryTile extends StatefulWidget {
  const AutoFreeSummaryTile({super.key, this.active = true, this.service});

  /// Whether the tab is on screen: it reads again when it comes back.
  final bool active;
  final AutoFreeService? service;

  @override
  State<AutoFreeSummaryTile> createState() => _AutoFreeSummaryTileState();
}

class _AutoFreeSummaryTileState extends State<AutoFreeSummaryTile>
    with WidgetsBindingObserver {
  AutoFreeStatus? _status;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (widget.active) _load();
  }

  @override
  void didUpdateWidget(AutoFreeSummaryTile oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.active && !oldWidget.active) _load();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && widget.active) _load();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final status = await (widget.service ?? AutoFreeService.instance)
          .status();
      if (mounted) setState(() => _status = status);
    } catch (_) {
      // Keep what is shown; the settings page reports problems.
    }
  }

  static String _time(int at) {
    final t = DateTime.fromMillisecondsSinceEpoch(at);
    String two(int n) => n.toString().padLeft(2, '0');
    return '${two(t.month)}-${two(t.day)} ${two(t.hour)}:${two(t.minute)}';
  }

  String get _summary {
    final status = _status;
    if (status == null) return '内容备份满一定天数后，提醒你释放手机空间';
    if (!status.connected) return '请先连接 Google Drive';
    if (!status.rule.enabled) return '未开启';
    final paused = status.pausedReason;
    if (paused != null) return paused;
    final at = status.lastScanAt;
    if (at == null) return '已开启 · 尚未检查';
    return '已开启 · 上次检查 ${_time(at)}\n${status.posts == 0 ? '暂无可释放内容' : '可释放 ${autoFreeCount(status.posts, status.files)}，${autoFreeSize(status.bytes)}'}';
  }

  @override
  Widget build(BuildContext context) => ListTile(
    key: const Key('auto_free_summary'),
    leading: const Icon(Icons.notifications_active_outlined),
    title: const Text('自动释放提醒'),
    subtitle: Text(_summary),
    trailing: const Icon(Icons.chevron_right),
    onTap: () async {
      await Navigator.of(context).push<void>(
        MaterialPageRoute(builder: (_) => const AutoFreeSettingsPage()),
      );
      await _load();
    },
  );
}
