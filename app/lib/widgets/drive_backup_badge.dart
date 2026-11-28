import 'package:flutter/material.dart';

import '../services/drive_upload_service.dart';

/// Unified 4-state cloud backup badge used across History cards, Fullscreen Viewer,
/// and Upload Queue Page.
///
/// Visual spec:
/// - All badges have a dark translucent rounded pill (`Colors.black54`).
/// - Backed up (`done`): white cloud + soft green check (`#8BC34A`).
/// - Queued (`queued`): white cloud + clock at 60% opacity.
/// - Uploading/Verifying (`uploading`, `verifying`): white cloud + up arrow + blue ring.
/// - Waiting (`waitingNetwork`, `waitingWifi`): grey cloud + pause.
/// - Failed (`failed`): white cloud + deep orange triangle exclamation (`#F57C00`).
/// - `none`, `skipped`, and `cancelled` render nothing.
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

  static const Color kBackedUpGreen = Color(0xFF8BC34A);
  static const Color kUploadingBlue = Color(0xFF42A5F5);
  static const Color kFailedOrange = Color(0xFFF57C00);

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
        return kBackedUpGreen;
      case DriveBackupState.queued:
        return onDark ? Colors.white70 : Colors.grey.shade600;
      case DriveBackupState.uploading:
      case DriveBackupState.verifying:
        return kUploadingBlue;
      case DriveBackupState.waitingNetwork:
      case DriveBackupState.waitingWifi:
        return Colors.grey.shade400;
      case DriveBackupState.failed:
        return kFailedOrange;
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

    Widget iconWidget;
    switch (state) {
      case DriveBackupState.done:
        iconWidget = const SizedBox(
          width: 17,
          height: 15,
          child: Stack(
            alignment: Alignment.center,
            children: [
              Icon(Icons.cloud_outlined, size: 14, color: Colors.white),
              Positioned(
                right: -1,
                bottom: -1,
                child: Icon(Icons.check_rounded, size: 11, color: kBackedUpGreen),
              ),
            ],
          ),
        );
      case DriveBackupState.queued:
        iconWidget = const Opacity(
          opacity: 0.6,
          child: SizedBox(
            width: 16,
            height: 14,
            child: Stack(
              alignment: Alignment.center,
              children: [
                Icon(Icons.cloud_outlined, size: 13, color: Colors.white),
                Positioned(
                  right: 0,
                  bottom: 0,
                  child: Icon(Icons.schedule, size: 8, color: Colors.white),
                ),
              ],
            ),
          ),
        );
      case DriveBackupState.uploading:
      case DriveBackupState.verifying:
        iconWidget = SizedBox(
          width: 16,
          height: 16,
          child: Stack(
            alignment: Alignment.center,
            children: [
              const SizedBox(
                width: 15,
                height: 15,
                child: CircularProgressIndicator(
                  strokeWidth: 1.6,
                  color: kUploadingBlue,
                ),
              ),
              const Icon(Icons.cloud_upload_outlined, size: 9, color: Colors.white),
            ],
          ),
        );
      case DriveBackupState.waitingNetwork:
      case DriveBackupState.waitingWifi:
        iconWidget = SizedBox(
          width: 16,
          height: 14,
          child: Stack(
            alignment: Alignment.center,
            children: [
              Icon(Icons.cloud_outlined, size: 13, color: Colors.grey.shade400),
              Positioned(
                right: 0,
                bottom: 0,
                child: Icon(Icons.pause_circle_filled, size: 8, color: Colors.grey.shade400),
              ),
            ],
          ),
        );
      case DriveBackupState.failed:
        iconWidget = const SizedBox(
          width: 16,
          height: 14,
          child: Stack(
            alignment: Alignment.center,
            children: [
              Icon(Icons.cloud_outlined, size: 13, color: Colors.white),
              Positioned(
                right: 0,
                bottom: 0,
                child: Icon(Icons.warning_rounded, size: 9, color: kFailedOrange),
              ),
            ],
          ),
        );
      case DriveBackupState.none:
      case DriveBackupState.skipped:
      case DriveBackupState.cancelled:
        return const SizedBox.shrink();
    }

    return Container(
      padding: EdgeInsets.symmetric(horizontal: compact ? 6 : 7, vertical: compact ? 3 : 4),
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.52),
        borderRadius: BorderRadius.circular(10),
      ),
      child: iconWidget,
    );
  }
}
