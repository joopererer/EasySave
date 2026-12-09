import 'package:flutter/material.dart';

/// Outlined photo with a filled upload-cloud badge.
class CloudPhotoBackupIcon extends StatelessWidget {
  const CloudPhotoBackupIcon({super.key});

  @override
  Widget build(BuildContext context) {
    final theme = IconTheme.of(context);
    final color = theme.color ?? Theme.of(context).colorScheme.onSurface;
    return CustomPaint(
      size: const Size.square(24),
      painter: _CloudPhotoBackupPainter(
        color.withValues(alpha: color.a * (theme.opacity ?? 1)),
      ),
    );
  }
}

class _CloudPhotoBackupPainter extends CustomPainter {
  const _CloudPhotoBackupPainter(this.color);

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.save();
    canvas.scale(size.width / 24, size.height / 24);
    // Clear only this icon's pixels so the actual surface shows through.
    canvas.saveLayer(const Rect.fromLTWH(0, 0, 24, 24), Paint());
    final outline = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.8
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    canvas.drawRRect(
      RRect.fromLTRBR(2, 5.8, 18.2, 21.6, const Radius.circular(2)),
      outline,
    );
    canvas.drawPath(
      Path()
        ..moveTo(3.2, 19.5)
        ..lineTo(7.7, 14.8)
        ..lineTo(10.2, 17)
        ..lineTo(13.1, 13.9)
        ..lineTo(17.2, 18.4),
      outline,
    );
    canvas.drawCircle(const Offset(6.7, 10.1), 1.15, Paint()..color = color);

    final cloud = Path()
      ..moveTo(13.4, 12.6)
      ..cubicTo(9.4, 12.6, 9.2, 6.7, 13.4, 6.4)
      ..cubicTo(14.1, 1.8, 20.2, 1.5, 21.1, 6.4)
      ..cubicTo(24.4, 6.8, 24.3, 12.6, 20.6, 12.6)
      ..close();
    canvas.drawPath(
      cloud,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.8
        ..strokeJoin = StrokeJoin.round
        ..blendMode = BlendMode.clear,
    );
    canvas.drawPath(cloud, Paint()..blendMode = BlendMode.clear);
    canvas.drawPath(cloud, Paint()..color = color);
    canvas.drawPath(
      Path()
        ..moveTo(15, 8)
        ..lineTo(17.1, 5.9)
        ..lineTo(19.2, 8)
        ..moveTo(17.1, 5.9)
        ..lineTo(17.1, 10.6),
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.4
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round
        ..blendMode = BlendMode.clear,
    );
    canvas.restore();
    canvas.restore();
  }

  @override
  bool shouldRepaint(_CloudPhotoBackupPainter oldDelegate) =>
      color != oldDelegate.color;
}
