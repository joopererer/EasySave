import 'package:flutter/material.dart';

import '../services/frame_timing_log.dart';

/// Developer page that leaves one paint effect of the saved page's cards out.
/// Every option but the normal one asks first: a window measured by accident
/// under an option says nothing about the real cards.
class RasterProbePage extends StatelessWidget {
  const RasterProbePage({super.key});

  Future<void> _select(BuildContext context, RasterProbe probe) async {
    final log = FrameTimingLog.instance;
    if (probe == log.probe.value) return;
    if (probe != RasterProbe.normal) {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('开启光栅化对照？'),
          content: Text('已保存页的瀑布流卡片将显示为「${probe.label}」，直到恢复正常或重启 App。'),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('取消'),
            ),
            TextButton(
              key: const Key('raster_probe_confirm'),
              onPressed: () => Navigator.pop(context, true),
              child: const Text('开启'),
            ),
          ],
        ),
      );
      if (confirmed != true) return;
    }
    log.probe.value = probe;
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('光栅化对照')),
    body: ValueListenableBuilder<RasterProbe>(
      valueListenable: FrameTimingLog.instance.probe,
      builder: (context, current, _) => ListView(
        children: [
          const Padding(
            padding: EdgeInsets.all(16),
            child: Text('去掉已保存页瀑布流卡片的一种绘制效果，用来对比帧耗时。重启 App 后恢复正常。'),
          ),
          for (final probe in RasterProbe.values)
            ListTile(
              key: Key('raster_probe_${probe.name}'),
              leading: Icon(
                probe == current
                    ? Icons.radio_button_checked
                    : Icons.radio_button_unchecked,
              ),
              selected: probe == current,
              title: Text(probe.label),
              onTap: () => _select(context, probe),
            ),
        ],
      ),
    ),
  );
}
