import 'package:flutter/material.dart';

Future<bool> confirmLocalRedownload(
  BuildContext context, {
  String? detail,
}) async {
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text(
        '已在本机，仍要重新下载？',
        style: Theme.of(ctx).textTheme.titleLarge?.copyWith(
          fontSize: 18,
          fontWeight: FontWeight.w600,
        ),
      ),
      content: detail == null ? null : Text(detail),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(ctx, false),
          style: TextButton.styleFrom(
            foregroundColor: Theme.of(ctx).colorScheme.onSurface,
          ),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(ctx, true),
          child: const Text('重下'),
        ),
      ],
    ),
  );
  return confirmed == true;
}
