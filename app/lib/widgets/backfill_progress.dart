import 'package:flutter/material.dart';

import '../core/foreground_checks.dart';
import '../services/history_backfill_service.dart';

/// Writes missing source information into saved files behind a progress
/// dialog, then says how it went.
Future<void> runBackfillWithProgress(BuildContext context) async {
  final navigator = Navigator.of(context, rootNavigator: true);
  final messenger = ScaffoldMessenger.of(context);
  final progressText = ValueNotifier<String>('准备中…');
  var cancelled = false;
  var open = true;
  showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (context) => AlertDialog(
      title: const Text('正在补写来源信息'),
      content: ValueListenableBuilder<String>(
        valueListenable: progressText,
        builder: (_, value, _) => Text(value),
      ),
      actions: [
        TextButton(
          onPressed: () {
            cancelled = true;
            Navigator.of(context).pop();
          },
          child: const Text('取消'),
        ),
      ],
    ),
  ).whenComplete(() {
    open = false;
    cancelled = true;
  });

  String message;
  try {
    final result = await ForegroundChecks.hold(
      () => HistoryBackfillService.instance.backfill(
        isCancelled: () => cancelled,
        onProgress: (current, total, filename) =>
            progressText.value = '$current / $total\n$filename',
        onBatch: (batch, batches, files) => progressText.value =
            '第 $batch 批，共 $batches 批\n请在系统窗口中允许修改这 $files 个文件',
      ),
    );
    message =
        '已完成：${result.success} 写入，${result.authRequired} 需要授权，${result.skipped} 跳过';
  } catch (e) {
    message = '写入失败：$e';
  }
  // Closed by the user already: the page below must stay.
  if (open && navigator.mounted) navigator.pop();
  if (messenger.mounted) {
    messenger.showSnackBar(SnackBar(content: Text(message)));
  }
}
