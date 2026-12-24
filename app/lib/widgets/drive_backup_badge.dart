import 'package:flutter/material.dart';

import '../services/frame_timing_log.dart';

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
/// - uploading / verifying: blue + up arrow + continuously rotating
///   indeterminate arc (theme blue, 28% white track; static when system
///   reduce-motion / disableAnimations is enabled or when off-screen)
/// - queued: grey + clock (no animation)
/// - waiting (network, Wi-Fi, needs reauth, quota): dark grey + pause
/// - failed: orange + exclamation
/// - none / skipped / cancelled render nothing.
class DriveBackupBadge extends StatefulWidget {
  const DriveBackupBadge({
    super.key,
    required this.state,
    this.pausedReason,
    this.progress,
    this.size = kSize,
  });

  final DriveBackupState state;
  final String? pausedReason;

  /// Legacy optional parameter; uploading / verifying always draw an
  /// indeterminate rotating arc and never read upload progress.
  final double? progress;

  /// Box size; the painter scales its 22-unit design space. 22dp everywhere
  /// except the toolbar failure marker, which uses a smaller box.
  final double size;

  static const Color kBackedUpGreen = Color(0xFF8BC34A);
  static const Color kUploadingBlue = Color(0xFF42A5F5);
  static const Color kFailedOrange = Color(0xFFF57C00);

  /// Blue of the upload progress ring (the backup theme blue).
  static const Color kRingBlue = Color(0xFF42A5F5);

  /// Cyan-teal of the restore-from-Drive ring & `cloudOnly` outline.
  static const Color kRestoringTeal = Color(0xFF00ACC1);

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
      case DriveBackupState.restoring:
        return '正在下载回手机';
      case DriveBackupState.queued:
        return '排队中';
      case DriveBackupState.waitingNetwork:
        return '等待网络';
      case DriveBackupState.waitingWifi:
        return '等待 Wi-Fi';
      case DriveBackupState.unchecked:
        return '待核对';
      case DriveBackupState.failed:
        return '备份失败';
      case DriveBackupState.cloudMissing:
        return '云端缺失';
      case DriveBackupState.cloudOnly:
        return '仅在云端';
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
      case DriveBackupState.restoring:
      case DriveBackupState.cloudOnly:
        return kRestoringTeal;
      case DriveBackupState.waitingNetwork:
      case DriveBackupState.waitingWifi:
      case DriveBackupState.unchecked:
        return Colors.grey.shade400;
      case DriveBackupState.failed:
        return kFailedOrange;
      case DriveBackupState.cloudMissing:
        return const Color(0xFFFFB300);
      case DriveBackupState.none:
      case DriveBackupState.skipped:
      case DriveBackupState.cancelled:
        return Colors.transparent;
    }
  }

  @override
  State<DriveBackupBadge> createState() => DriveBackupBadgeState();
}

class DriveBackupBadgeState extends State<DriveBackupBadge>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1100),
  );

  ScrollPosition? _scrollPosition;
  bool _postFrameScheduled = false;

  @visibleForTesting
  bool get isAnimatingForTesting => _controller.isAnimating;

  bool get _isSpinningState =>
      widget.state == DriveBackupState.uploading ||
      widget.state == DriveBackupState.verifying ||
      widget.state == DriveBackupState.restoring;

  @override
  void initState() {
    super.initState();
    _scheduleSync();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final nextScroll = Scrollable.maybeOf(context)?.position;
    if (!identical(nextScroll, _scrollPosition)) {
      _scrollPosition?.removeListener(_onScrollChanged);
      _scrollPosition = nextScroll;
      _scrollPosition?.addListener(_onScrollChanged);
    }
    _syncAnimation();
    if (_scrollPosition != null) {
      _scheduleSync();
    }
  }

  @override
  void didUpdateWidget(DriveBackupBadge oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.state != widget.state ||
        oldWidget.pausedReason != widget.pausedReason) {
      _syncAnimation();
      if (_scrollPosition != null) {
        _scheduleSync();
      }
    }
  }

  void _onScrollChanged() {
    if (!mounted) return;
    final ro = context.findRenderObject();
    if (ro is! RenderBox || !ro.attached) {
      if (_controller.isAnimating) {
        _controller.stop();
      }
      return;
    }
    _scheduleSync();
  }

  void _scheduleSync() {
    if (_postFrameScheduled || !mounted) return;
    _postFrameScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _postFrameScheduled = false;
      if (mounted) {
        _syncAnimation();
      }
    });
  }

  bool _isWithinViewport() {
    if (!mounted) return false;
    final scrollable = Scrollable.maybeOf(context);
    if (scrollable == null) return true;
    final ro = context.findRenderObject();
    if (ro is! RenderBox || !ro.attached || !ro.hasSize) {
      return false;
    }
    final scrollRo = scrollable.context.findRenderObject();
    if (scrollRo is! RenderBox || !scrollRo.attached || !scrollRo.hasSize) {
      return false;
    }
    final topLeft = ro.localToGlobal(Offset.zero, ancestor: scrollRo);
    final badgeRect = topLeft & ro.size;
    final viewportRect = Offset.zero & scrollRo.size;
    return badgeRect.overlaps(viewportRect);
  }

  void _syncAnimation() {
    if (!mounted) return;
    final reduceMotion = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    final tickerEnabled = TickerMode.valuesOf(context).enabled;
    final shouldAnimate = _isSpinningState &&
        !reduceMotion &&
        tickerEnabled &&
        _isWithinViewport();
    if (shouldAnimate) {
      if (!_controller.isAnimating) {
        _controller.repeat();
      }
    } else {
      if (_controller.isAnimating) {
        _controller.stop();
      }
      if (reduceMotion && _controller.value != 0.0) {
        _controller.value = 0.0;
      }
    }
    FrameTimingLog.instance.badgeAnimating(this, _controller.isAnimating);
  }

  @override
  void dispose() {
    FrameTimingLog.instance.badgeAnimating(this, false);
    _scrollPosition?.removeListener(_onScrollChanged);
    _scrollPosition = null;
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    FrameTimingLog.instance.badgeBuilt();
    if (!DriveBackupBadge.isVisibleState(widget.state)) {
      return const SizedBox.shrink();
    }
    // A queue paused for reauth / quota is a "waiting" state, not "queued".
    final effective = (widget.state == DriveBackupState.queued &&
            (widget.pausedReason == 'needs_reauth' ||
                widget.pausedReason == 'storage_quota_exceeded'))
        ? DriveBackupState.waitingNetwork
        : widget.state;
    final kind = BackupBadgePainter.kindFor(effective);
    final ringColor = kind == BackupBadgeKind.restoring
        ? DriveBackupBadge.kRestoringTeal
        : DriveBackupBadge.kRingBlue;
    final reduceMotion = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    return ValueListenableBuilder<BadgeStyle>(
      valueListenable: BadgeStyleController.notifier,
      builder: (context, style, _) => SizedBox(
        width: widget.size,
        height: widget.size,
        child: _isSpinningState
            // The arc repaints every frame. Without its own repaint boundary
            // that repaint climbs to the card's boundary and re-rasterises the
            // whole cover (texture, clip, shadow) per badge per frame.
            ? RepaintBoundary(
                child: AnimatedBuilder(
                  animation: _controller,
                  builder: (_, _) => CustomPaint(
                    painter: BackupBadgePainter(
                      kind: kind,
                      style: style,
                      ringColor: ringColor,
                      rotation: reduceMotion ? 0.0 : _controller.value,
                    ),
                  ),
                ),
              )
            : CustomPaint(
                painter: BackupBadgePainter(
                  kind: kind,
                  style: style,
                  ringColor: ringColor,
                ),
              ),
      ),
    );
  }
}
