import 'package:flutter/material.dart';

import '../services/drive_upload_service.dart';

/// Subtle cloud backup status badge for history cards and the fullscreen viewer.
class DriveBackupBadge extends StatelessWidget {
  const DriveBackupBadge({
    super.key,
    required this.state,
    this.progress,
    this.compact = false,
  });

  final DriveBackupState state;
  final double? progress;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    if (state == DriveBackupState.none || state == DriveBackupState.skipped) {
      return const SizedBox.shrink();
    }

    final IconData icon;
    final Color color;
    String? label;

    switch (state) {
      case DriveBackupState.done:
        icon = Icons.cloud_done_outlined;
        color = compact ? Colors.white.withValues(alpha: 0.92) : Colors.teal;
      case DriveBackupState.uploading:
      case DriveBackupState.verifying:
        icon = Icons.cloud_upload_outlined;
        color = compact ? Colors.white : Theme.of(context).colorScheme.primary;
        if (!compact && progress != null) {
          label = '${(progress! * 100).clamp(0, 100).toStringAsFixed(0)}%';
        }
      case DriveBackupState.failed:
        icon = Icons.cloud_off_outlined;
        color = compact ? const Color(0xFFFF8A80) : Theme.of(context).colorScheme.error;
      case DriveBackupState.queued:
      case DriveBackupState.waitingNetwork:
      case DriveBackupState.waitingWifi:
        icon = Icons.cloud_queue_outlined;
        color = compact ? Colors.white70 : Theme.of(context).colorScheme.onSurfaceVariant;
      case DriveBackupState.none:
      case DriveBackupState.skipped:
        return const SizedBox.shrink();
    }

    if (!compact) {
      return Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 14, color: color),
          if (label != null) ...[
            const SizedBox(width: 3),
            Text(
              label,
              style: TextStyle(fontSize: 11, color: color, fontWeight: FontWeight.w500),
            ),
          ],
        ],
      );
    }

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 3),
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.42),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 13, color: color),
          if (state == DriveBackupState.uploading && progress != null) ...[
            const SizedBox(width: 3),
            Text(
              '${(progress! * 100).clamp(0, 100).toStringAsFixed(0)}%',
              style: const TextStyle(
                color: Colors.white,
                fontSize: 10,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ],
      ),
    );
  }
}

