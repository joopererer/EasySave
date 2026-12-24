import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../services/badge_style.dart';
import '../services/drive_upload_service.dart';

/// Visual kind of a backup badge: collapses [DriveBackupState] into the eight
/// states the three designs share (done / uploading / restoring / queued /
/// waiting / failed / cloudMissing / cloudOnly).
enum BackupBadgeKind {
  done,
  uploading,
  restoring,
  queued,
  waiting,
  failed,
  cloudMissing,
  cloudOnly,
}

/// Palette of one badge state for one design. [shape] paints the cloud (A, B)
/// or the disc (C); [symbol] is the centre glyph; [disc] the dark translucent
/// backdrop (A, B) — C leaves it transparent except while uploading.
class _BadgeColors {
  const _BadgeColors({
    required this.shape,
    required this.symbol,
    this.disc,
    this.shapeOpacity = 1,
    this.stroke,
  });

  final Color shape;
  final Color symbol;
  final Color? disc;
  final double shapeOpacity;
  final Color? stroke;
}

/// 22dp cloud-backup badge (build 105). All symbols are vector paths drawn
/// by one [CustomPainter] so the three designs share identical stroke widths
/// and centring; no Material icon font is involved.
///
/// Layout: the badge sits under the duration / count label, right-aligned
/// (see [BackupBadgePosition]); it is a 22x22 box in every design.
class BackupBadgePainter extends CustomPainter {
  const BackupBadgePainter({
    required this.kind,
    required this.style,
    required this.ringColor,
    this.progress,
    this.rotation = 0.0,
    this.darkMode = false,
  });

  final BackupBadgeKind kind;
  final BadgeStyle style;

  /// Blue of the upload progress ring (the backup theme blue).
  final Color ringColor;

  /// 0..1 while uploading; null draws a fixed 270° indeterminate arc.
  final double? progress;

  /// 0..1 turn offset applied to the indeterminate uploading ring.
  final double rotation;

  /// Only used by the golden sheet to render the dark-mode variant.
  final bool darkMode;

  static const double size = 22;

  // ---- palette (spec build 105 + v1.15 cloudOnly/restoring) ----
  static const Color _bDoneCloud = Color(0xFF7CB342);
  static const Color _bUpCloud = Color(0xFF42A5F5);
  static const Color _bRestoreCloud = Color(0xFF00ACC1);
  static const Color _bQueuedCloud = Color(0xFF9AA3AD);
  static const Color _bWaitCloud = Color(0xFF78828C);
  static const Color _bFailCloud = Color(0xFFF57C00);
  static const Color _bMissingCloud = Color(0xFFFFB300); // amber: cloud missing
  static const Color _bCloudOnlyOutline = Color(0xFF00ACC1);

  static const Color _aDoneSym = Color(0xFF2E9E3E);
  static const Color _aUpSym = Color(0xFF1E88E5);
  static const Color _aRestoreSym = Color(0xFF0097A7);
  static const Color _aQueuedSym = Color(0xFF454F59);
  static const Color _aWaitCloud = Color(0xFFAEB6BF);
  static const Color _aWaitSym = Color(0xFF454F59);
  static const Color _aFailSym = Color(0xFFE8650A);
  static const Color _aMissingSym = Color(0xFFF59E0B);

  static const Color _cDone = Color(0xFF43A047);
  static const Color _cUp = Color(0xFF1E88E5);
  static const Color _cRestore = Color(0xFF0097A7);
  static const Color _cQueued = Color(0xFF8E98A3);
  static const Color _cWait = Color(0xFF6B7580);
  static const Color _cFail = Color(0xFFEF6C00);
  static const Color _cMissing = Color(0xFFE89C00);
  static const Color _cCloudOnly = Color(0xFF0097A7);

  static const Color _disc = Color(0x73000000); // black 45%

  /// Symbol stroke shared by all designs.
  static const double _symbolStroke = 2.0;

  _BadgeColors get _colors {
    switch (style) {
      case BadgeStyle.b:
        const white = Colors.white;
        switch (kind) {
          case BackupBadgeKind.done:
            return const _BadgeColors(shape: _bDoneCloud, symbol: white, disc: _disc);
          case BackupBadgeKind.uploading:
            return const _BadgeColors(shape: _bUpCloud, symbol: white, disc: _disc);
          case BackupBadgeKind.restoring:
            return const _BadgeColors(shape: _bRestoreCloud, symbol: white, disc: _disc);
          case BackupBadgeKind.queued:
            return const _BadgeColors(shape: _bQueuedCloud, symbol: white, disc: _disc);
          case BackupBadgeKind.waiting:
            return const _BadgeColors(shape: _bWaitCloud, symbol: white, disc: _disc);
          case BackupBadgeKind.failed:
            return const _BadgeColors(shape: _bFailCloud, symbol: white, disc: _disc);
          case BackupBadgeKind.cloudMissing:
            return const _BadgeColors(shape: _bMissingCloud, symbol: white, disc: _disc);
          case BackupBadgeKind.cloudOnly:
            return const _BadgeColors(shape: _bCloudOnlyOutline, symbol: Colors.transparent, disc: _disc);
        }
      case BadgeStyle.a:
        switch (kind) {
          case BackupBadgeKind.done:
            return const _BadgeColors(shape: Colors.white, symbol: _aDoneSym, disc: _disc);
          case BackupBadgeKind.uploading:
            return const _BadgeColors(shape: Colors.white, symbol: _aUpSym, disc: _disc);
          case BackupBadgeKind.restoring:
            return const _BadgeColors(shape: Colors.white, symbol: _aRestoreSym, disc: _disc);
          case BackupBadgeKind.queued:
            return const _BadgeColors(
              shape: Colors.white,
              symbol: _aQueuedSym,
              disc: _disc,
              shapeOpacity: 0.62,
            );
          case BackupBadgeKind.waiting:
            return const _BadgeColors(shape: _aWaitCloud, symbol: _aWaitSym, disc: _disc);
          case BackupBadgeKind.failed:
            return const _BadgeColors(shape: Colors.white, symbol: _aFailSym, disc: _disc);
          case BackupBadgeKind.cloudMissing:
            return const _BadgeColors(shape: Colors.white, symbol: _aMissingSym, disc: _disc);
          case BackupBadgeKind.cloudOnly:
            return const _BadgeColors(shape: Colors.white, symbol: Colors.transparent, disc: _disc);
        }
      case BadgeStyle.c:
        switch (kind) {
          case BackupBadgeKind.done:
            return const _BadgeColors(shape: _cDone, symbol: Colors.white, stroke: Colors.white);
          case BackupBadgeKind.uploading:
            // Disc shrinks; the dark backdrop + progress ring sit outside.
            return const _BadgeColors(shape: _cUp, symbol: Colors.white, disc: _disc, stroke: Colors.white);
          case BackupBadgeKind.restoring:
            // Mirrors uploading with teal fill and downward arrow.
            return const _BadgeColors(shape: _cRestore, symbol: Colors.white, disc: _disc, stroke: Colors.white);
          case BackupBadgeKind.queued:
            return const _BadgeColors(shape: _cQueued, symbol: Colors.white, stroke: Colors.white);
          case BackupBadgeKind.waiting:
            return const _BadgeColors(shape: _cWait, symbol: Colors.white, stroke: Colors.white);
          case BackupBadgeKind.failed:
            return const _BadgeColors(shape: _cFail, symbol: Colors.white, stroke: Colors.white);
          case BackupBadgeKind.cloudMissing:
            return const _BadgeColors(shape: _cMissing, symbol: Colors.white, stroke: Colors.white);
          case BackupBadgeKind.cloudOnly:
            return const _BadgeColors(shape: _cCloudOnly, symbol: Colors.white, stroke: Colors.white);
        }
    }
  }

  @override
  void paint(Canvas canvas, Size size) {
    // Design space is 22 units; scale uniformly from the shorter side so the
    // badge stays a square even if a parent hands a non-square box.
    final s = size.width < size.height ? size.width : size.height;
    final center = Offset(size.width / 2, size.height / 2);
    final k = s / 22.0;
    final colors = _colors;
    final spinning =
        kind == BackupBadgeKind.uploading || kind == BackupBadgeKind.restoring;
    // Dark translucent disc (A, B always; C only while spinning).
    final disc = colors.disc;
    if (disc != null) {
      canvas.drawCircle(center, 11 * k, Paint()..color = disc);
    }

    if (spinning) {
      _paintRing(canvas, center, k);
    }

    if (style == BadgeStyle.c) {
      _paintDiscShape(canvas, center, k, colors, shrink: spinning);
      if (kind == BackupBadgeKind.cloudOnly) {
        _paintCloudOutline(
          canvas,
          center,
          k,
          colors.symbol,
          strokeWidth: 1.4 * k,
          scale: 0.78,
        );
        return;
      }
    } else if (kind == BackupBadgeKind.cloudOnly) {
      _paintCloudOutline(
        canvas,
        center,
        k,
        colors.shape,
        strokeWidth: 1.6 * k,
      );
      return;
    } else {
      _paintCloud(canvas, center, k, colors.shape, colors.shapeOpacity);
    }

    _paintSymbol(
      canvas,
      center,
      k,
      colors.symbol,
      compact: style == BadgeStyle.c && spinning,
    );
  }

  void _paintRing(Canvas canvas, Offset center, double k) {
    final radius = (style == BadgeStyle.c ? 10.2 : 10.0) * k;
    final stroke = 1.8 * k;
    final track = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = stroke
      ..color = Colors.white.withValues(alpha: 0.28);
    canvas.drawCircle(center, radius, track);
    final sweep = ((progress ?? 0.75).clamp(0.0, 1.0)) * 2 * math.pi;
    final startAngle = -math.pi / 2 + rotation * 2 * math.pi;
    final arc = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = stroke
      ..strokeCap = StrokeCap.round
      ..color = ringColor;
    canvas.drawArc(
      Rect.fromCircle(center: center, radius: radius),
      startAngle,
      sweep,
      false,
      arc,
    );
  }

  void _paintDiscShape(
    Canvas canvas,
    Offset center,
    double k,
    _BadgeColors colors, {
    required bool shrink,
  }) {
    // C: solid disc with 1.2dp white stroke. While uploading the disc
    // shrinks to sit inside the progress ring.
    final radius = (shrink ? 7.4 : 9.6) * k;
    final stroke = 1.2 * k;
    canvas.drawCircle(center, radius - stroke / 2, Paint()..color = colors.shape);
    canvas.drawCircle(
      center,
      radius - stroke / 2,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = stroke
        ..color = colors.stroke ?? Colors.white,
    );
  }

  /// Reusable outer silhouette for hollow cloud outline strokes (`StrokeJoin.round`).
  static Path _buildCloudPath(Offset center, double k, {double scale = 1.0}) {
    final s = k * scale;
    final cx = center.dx;
    final cy = center.dy + 0.4 * s;
    final base = Path()
      ..addRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTWH(cx - 6.2 * s, cy - 0.2 * s, 12.4 * s, 5.0 * s),
          Radius.circular(2.5 * s),
        ),
      );
    final left = Path()
      ..addOval(Rect.fromCircle(center: Offset(cx - 3.0 * s, cy + 0.3 * s), radius: 3.1 * s));
    final top = Path()
      ..addOval(Rect.fromCircle(center: Offset(cx + 0.6 * s, cy - 1.2 * s), radius: 4.0 * s));
    final right = Path()
      ..addOval(Rect.fromCircle(center: Offset(cx + 3.6 * s, cy + 0.6 * s), radius: 2.9 * s));
    var cloud = Path.combine(PathOperation.union, base, left);
    cloud = Path.combine(PathOperation.union, cloud, top);
    return Path.combine(PathOperation.union, cloud, right);
  }

  void _paintCloudOutline(
    Canvas canvas,
    Offset center,
    double k,
    Color color, {
    required double strokeWidth,
    double scale = 1.0,
  }) {
    final path = _buildCloudPath(center, k, scale: scale);
    canvas.drawPath(
      path,
      Paint()
        ..color = color
        ..style = PaintingStyle.stroke
        ..strokeWidth = strokeWidth
        ..strokeJoin = StrokeJoin.round
        ..strokeCap = StrokeCap.round,
    );
  }

  /// Solid cloud: a rounded base and three lobes, drawn as filled shapes so
  /// the silhouette is identical in every design (no strokes / arc joins).
  void _paintCloud(Canvas canvas, Offset center, double k, Color color, double opacity) {
    final paint = Paint()..color = color.withValues(alpha: opacity);
    // Build the cloud from circles + a rounded base for a clean, filled
    // silhouette (no strokes), independent of arc-join behaviour.
    final cx = center.dx;
    final cy = center.dy + 0.4 * k;
    final base = Rect.fromLTWH(cx - 6.2 * k, cy - 0.2 * k, 12.4 * k, 5.0 * k);
    canvas.drawRRect(
      RRect.fromRectAndRadius(base, Radius.circular(2.5 * k)),
      paint,
    );
    canvas.drawCircle(Offset(cx - 3.0 * k, cy + 0.3 * k), 3.1 * k, paint);
    canvas.drawCircle(Offset(cx + 0.6 * k, cy - 1.2 * k), 4.0 * k, paint);
    canvas.drawCircle(Offset(cx + 3.6 * k, cy + 0.6 * k), 2.9 * k, paint);
  }

  void _paintSymbol(Canvas canvas, Offset center, double k, Color color, {required bool compact}) {
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = _symbolStroke * k
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    final cx = center.dx;
    final cy = center.dy + 0.4 * k; // same vertical anchor as the cloud body
    final scale = compact ? 0.78 : 1.0;
    final s = k * scale;
    switch (kind) {
      case BackupBadgeKind.done:
        // Check mark.
        final p = Path()
          ..moveTo(cx - 3.2 * s, cy + 0.2 * s)
          ..lineTo(cx - 0.8 * s, cy + 2.4 * s)
          ..lineTo(cx + 3.4 * s, cy - 2.4 * s);
        canvas.drawPath(p, paint);
      case BackupBadgeKind.uploading:
        // Up arrow: chevron + stem.
        final p = Path()
          ..moveTo(cx, cy + 3.2 * s)
          ..lineTo(cx, cy - 3.0 * s)
          ..moveTo(cx - 2.8 * s, cy - 0.4 * s)
          ..lineTo(cx, cy - 3.2 * s)
          ..lineTo(cx + 2.8 * s, cy - 0.4 * s);
        canvas.drawPath(p, paint);
      case BackupBadgeKind.restoring:
        // Down arrow: symmetric mirror of uploading.
        final p = Path()
          ..moveTo(cx, cy - 3.2 * s)
          ..lineTo(cx, cy + 3.0 * s)
          ..moveTo(cx - 2.8 * s, cy + 0.4 * s)
          ..lineTo(cx, cy + 3.2 * s)
          ..lineTo(cx + 2.8 * s, cy + 0.4 * s);
        canvas.drawPath(p, paint);
      case BackupBadgeKind.queued:
        // Clock: circle + hands.
        final r = 3.3 * s;
        canvas.drawCircle(Offset(cx, cy), r, paint..strokeWidth = 1.6 * k);
        final hands = Path()
          ..moveTo(cx, cy - 1.9 * s)
          ..lineTo(cx, cy + 0.2 * s)
          ..lineTo(cx + 1.7 * s, cy + 0.9 * s);
        canvas.drawPath(hands, paint..strokeWidth = 1.6 * k);
      case BackupBadgeKind.waiting:
        // Pause: two rounded bars.
        final barW = 1.7 * s;
        final barH = 5.4 * s;
        final fill = Paint()..color = color;
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            Rect.fromLTWH(cx - 2.6 * s, cy - barH / 2, barW, barH),
            Radius.circular(0.6 * s),
          ),
          fill,
        );
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            Rect.fromLTWH(cx + 0.9 * s, cy - barH / 2, barW, barH),
            Radius.circular(0.6 * s),
          ),
          fill,
        );
      case BackupBadgeKind.cloudMissing:
        // Diagonal slash across the cloud centre.
        canvas.drawLine(
          Offset(cx - 3.0 * s, cy + 3.0 * s),
          Offset(cx + 3.0 * s, cy - 3.0 * s),
          paint..strokeWidth = _symbolStroke * k,
        );
      case BackupBadgeKind.failed:
        // Exclamation mark: stem + dot.
        final stem = Paint()
          ..color = color
          ..style = PaintingStyle.stroke
          ..strokeWidth = _symbolStroke * k
          ..strokeCap = StrokeCap.round;
        canvas.drawLine(
          Offset(cx, cy - 3.2 * s),
          Offset(cx, cy + 0.6 * s),
          stem,
        );
        canvas.drawCircle(Offset(cx, cy + 3.0 * s), 1.05 * s, Paint()..color = color);
      case BackupBadgeKind.cloudOnly:
        // Hollow cloud outline has no center symbol (OneDrive online-only convention).
        break;
    }
  }

  @override
  bool shouldRepaint(BackupBadgePainter old) =>
      old.kind != kind ||
      old.style != style ||
      old.ringColor != ringColor ||
      old.progress != progress ||
      old.rotation != rotation ||
      old.darkMode != darkMode;

  static BackupBadgeKind kindFor(DriveBackupState state) {
    switch (state) {
      case DriveBackupState.done:
        return BackupBadgeKind.done;
      case DriveBackupState.uploading:
      case DriveBackupState.verifying:
        return BackupBadgeKind.uploading;
      case DriveBackupState.restoring:
        return BackupBadgeKind.restoring;
      case DriveBackupState.queued:
        return BackupBadgeKind.queued;
      case DriveBackupState.waitingNetwork:
      case DriveBackupState.waitingWifi:
      case DriveBackupState.unchecked:
        return BackupBadgeKind.waiting;
      case DriveBackupState.failed:
        return BackupBadgeKind.failed;
      case DriveBackupState.cloudMissing:
        return BackupBadgeKind.cloudMissing;
      case DriveBackupState.cloudOnly:
        return BackupBadgeKind.cloudOnly;
      case DriveBackupState.none:
      case DriveBackupState.skipped:
      case DriveBackupState.cancelled:
        return BackupBadgeKind.queued;
    }
  }
}
