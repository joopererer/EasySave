import 'package:flutter/material.dart';

import '../services/badge_style.dart';
import '../services/drive_upload_service.dart';
import 'backup_badge_painter.dart';

/// Unified cloud-backup badge used across history cards, the fullscreen
/// viewer (next to x/N), the upload queue page and the toolbar failure dot.
///
/// build 105: three vector designs (A / B / C, developer option "备份角标样式",
/// default B), all drawn by [BackupBadgePainter] in a 22dp box so stroke
/// widths and centring are identical. The style is read live from
/// [BadgeStyleController] so switching it repaints every badge at once.
///
/// - done: green (B cloud / C disc) or green check (A)
/// - uploading / verifying: blue + up arrow + progress ring (theme blue,
///   28% white track)
/// - queued: grey + clock
/// - waiting (network, Wi-Fi, needs reauth, quota): dark grey + pause
/// - failed: orange + exclamation
/// - none / skipped / cancelled render nothing.
class DriveBackupBadge extends StatelessWidget {
  const DriveBackupBadge({
    super.key,
    required this.state,
    this.pausedReason,
    this.progress,
    this.size = kSize,
  });

  final DriveBackupState state;
  final String? pausedReason;

  /// 0..1 upload progress for the ring; null draws a fixed arc.
  final double? progress;

  /// Box size; the painter scales its 22-unit design space. 22dp everywhere
  /// except the toolbar failure marker, which uses a smaller box.
  final double size;

  static const Color kBackedUpGreen = Color(0xFF8BC34A);
  static const Color kUploadingBlue = Color(0xFF42A5F5);
  static const Color kFailedOrange = Color(0xFFF57C00);

  /// Blue of the upload progress ring (the backup theme blue).
  static const Color kRingBlue = Color(0xFF42A5F5);

  /// Badge box: 22dp in every design (spec build 105).
  static const double kSize = BackupBadgePainter.size;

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
      case DriveBackupState.cloudMissing:
        return '云端缺失';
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
      case DriveBackupState.cloudMissing:
        return Color(0xFFFFB300);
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
    // A queue paused for reauth / quota is a "waiting" state, not "queued".
    final effective = (state == DriveBackupState.queued &&
            (pausedReason == 'needs_reauth' ||
                pausedReason == 'storage_quota_exceeded'))
        ? DriveBackupState.waitingNetwork
        : state;
    final kind = BackupBadgePainter.kindFor(effective);
    return ValueListenableBuilder<BadgeStyle>(
      valueListenable: BadgeStyleController.notifier,
      builder: (context, style, _) => SizedBox(
        width: size,
        height: size,
        child: CustomPaint(
          painter: BackupBadgePainter(
            kind: kind,
            style: style,
            ringColor: kRingBlue,
            progress: progress,
          ),
        ),
      ),
    );
  }
}
