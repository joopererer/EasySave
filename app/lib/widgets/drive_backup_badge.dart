import 'package:flutter/material.dart';

import '../services/drive_upload_service.dart';

/// 4-state cloud backup badge distinguished clearly by color and icon:
/// 1. Backed up (`done`): cloud + check, subtle white/teal
/// 2. In progress (`queued` / `uploading` / `verifying`): cloud + blue progress ring
/// 3. Waiting (`waitingNetwork` / `waitingWifi` / paused): cloud + pause, grey
/// 4. Failed (`failed`): cloud + exclamation, red/amber
/// `none`, `skipped`, and `cancelled` render nothing.
class DriveBackupBadge extends StatelessWidget {
  const DriveBackupBadge({
    super.key,
    required this.state,
    this.pausedReason,
    this.compact = false,
  });

  final DriveBackupState state;
  final String? pausedReason;
  final bool compact;

  static bool isVisibleState(DriveBackupState state) =>
      state != DriveBackupState.none &&
      state != DriveBackupState.skipped &&
      state != DriveBackupState.cancelled;

  static String labelFor(DriveBackupState state, {String? pausedReason}) {
    if (pausedReason == 'needs_reauth') return '需要重新授权';
    if (pausedReason == 'storage_quota_exceeded') return 'Drive 空间不足';
    switch (state) {
      case DriveBackupState.done:
        return '已备份';
      case DriveBackupState.uploading:
        return '上传中';
      case DriveBackupState.verifying:
        return '校验中';
      case DriveBackupState.queued:
        return '排队中';
      case DriveBackupState.waitingNetwork:
        return '等待网络';
      case DriveBackupState.waitingWifi:
        return '等待 Wi-Fi';
      case DriveBackupState.failed:
        return '备份失败';
      case DriveBackupState.none:
      case DriveBackupState.skipped:
      case DriveBackupState.cancelled:
        return '未备份';
    }
  }

  static Color colorFor(DriveBackupState state, BuildContext context, {bool onDark = true}) {
    switch (state) {
      case DriveBackupState.done:
        return onDark ? Colors.white.withValues(alpha: 0.9) : Colors.teal;
      case DriveBackupState.queued:
      case DriveBackupState.uploading:
      case DriveBackupState.verifying:
        return const Color(0xFF42A5F5); // Blue
      case DriveBackupState.waitingNetwork:
      case DriveBackupState.waitingWifi:
        return onDark ? Colors.grey.shade400 : Colors.grey.shade600;
      case DriveBackupState.failed:
        return const Color(0xFFFF5252); // Red
      case DriveBackupState.none:
      case DriveBackupState.skipped:
      case DriveBackupState.cancelled:
        return Colors.transparent;
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!isVisibleState(state)) {
      return const SizedBox.shrink();
    }

    final color = colorFor(state, context, onDark: true);

    Widget iconWidget;
    switch (state) {
      case DriveBackupState.done:
        iconWidget = Icon(Icons.cloud_done_outlined, size: 13, color: color);
      case DriveBackupState.queued:
      case DriveBackupState.uploading:
      case DriveBackupState.verifying:
        iconWidget = SizedBox(
          width: 15,
          height: 15,
          child: Stack(
            alignment: Alignment.center,
            children: [
              SizedBox(
                width: 14,
                height: 14,
                child: CircularProgressIndicator(
                  strokeWidth: 1.6,
                  value: state == DriveBackupState.queued ? 0.0 : null,
                  color: color,
                  backgroundColor: color.withValues(alpha: 0.25),
                ),
              ),
              Icon(Icons.cloud, size: 8, color: color),
            ],
          ),
        );
      case DriveBackupState.waitingNetwork:
      case DriveBackupState.waitingWifi:
        iconWidget = SizedBox(
          width: 15,
          height: 14,
          child: Stack(
            alignment: Alignment.center,
            children: [
              Icon(Icons.cloud_outlined, size: 13, color: color),
              Positioned(
                right: 0,
                bottom: 0,
                child: Icon(Icons.pause_circle_filled, size: 8, color: color),
              ),
            ],
          ),
        );
      case DriveBackupState.failed:
        iconWidget = SizedBox(
          width: 15,
          height: 14,
          child: Stack(
            alignment: Alignment.center,
            children: [
              Icon(Icons.cloud_outlined, size: 13, color: color),
              Positioned(
                right: 0,
                bottom: 0,
                child: Icon(Icons.error, size: 8, color: color),
              ),
            ],
          ),
        );
      case DriveBackupState.none:
      case DriveBackupState.skipped:
      case DriveBackupState.cancelled:
        return const SizedBox.shrink();
    }

    if (!compact) {
      return Container(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
        decoration: BoxDecoration(
          color: Colors.black.withValues(alpha: 0.45),
          borderRadius: BorderRadius.circular(10),
        ),
        child: iconWidget,
      );
    }

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 3),
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.45),
        borderRadius: BorderRadius.circular(10),
      ),
      child: iconWidget,
    );
  }
}
