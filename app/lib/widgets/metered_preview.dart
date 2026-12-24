// Asking before a preview uses mobile data (build 194). The rules are those of
// cloud playback in v1.18: every download asks, and consent is never stored.

import 'dart:async';

import 'package:flutter/material.dart';

import '../services/preview_video.dart';

String _size(int bytes) {
  final mb = bytes / (1024 * 1024);
  if (mb >= 100) return '${mb.toStringAsFixed(0)} MB';
  if (mb >= 1) return '${mb.toStringAsFixed(1)} MB';
  return '${(bytes / 1024).ceil()} KB';
}

/// Cost of going on with [hold], as shown in the question.
String meteredPreviewCost(PreviewHold hold) {
  final total = hold.totalBytes;
  if (total == null) return '视频大小未知，加载会消耗流量';
  if (hold.receivedBytes == 0) return '视频大小 ${_size(total)}，加载会消耗流量';
  return '视频大小 ${_size(total)}，还需下载 '
      '${_size(total - hold.receivedBytes)}，会消耗流量';
}

/// One question at a time, removable when its page is left.
class MeteredPreviewConsent {
  DialogRoute<bool>? _route;

  Future<bool> ask(BuildContext context, PreviewHold hold) async {
    if (_route != null) return false;
    final route = _route = DialogRoute<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('使用移动数据播放？'),
        content: Text(meteredPreviewCost(hold)),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('仅本次播放'),
          ),
        ],
      ),
    );
    final accepted = await Navigator.of(
      context,
      rootNavigator: true,
    ).push(route);
    if (identical(_route, route)) _route = null;
    return accepted == true;
  }

  void dismiss() {
    final route = _route;
    _route = null;
    if (route == null || !route.isActive) return;
    // The page may be going away in the middle of a build.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (route.isActive) route.navigator?.removeRoute(route);
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }
}

/// Shown over the cover while a download waits for the user.
class MeteredPreviewHold extends StatelessWidget {
  const MeteredPreviewHold({
    super.key,
    required this.hold,
    required this.onContinue,
  });

  final PreviewHold hold;
  final VoidCallback onContinue;

  @override
  Widget build(BuildContext context) {
    final total = hold.totalBytes;
    final started = hold.receivedBytes > 0;
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          IconButton(
            tooltip: started ? '继续加载' : '使用移动数据播放',
            iconSize: 56,
            color: Colors.white,
            icon: const Icon(Icons.play_circle_outline),
            onPressed: onContinue,
          ),
          Text(
            !hold.metered
                ? '网络已断开，加载已暂停'
                : started
                ? '已切换到移动数据，加载已暂停'
                : total == null
                ? '正在使用移动数据'
                : '正在使用移动数据 · ${_size(total)}',
            style: const TextStyle(color: Colors.white),
          ),
          if (started && total != null)
            Text(
              '已加载 ${_size(hold.receivedBytes)} / ${_size(total)}',
              style: const TextStyle(color: Colors.white70, fontSize: 12),
            ),
        ],
      ),
    );
  }
}
