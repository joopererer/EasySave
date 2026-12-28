import 'package:flutter/material.dart';
import '../theme/app_theme.dart';
import 'favorite_star.dart';

class TagCapsule extends StatelessWidget {
  const TagCapsule({
    super.key,
    required this.name,
    required this.all,
    required this.toggle,
    this.mixed = false,
    this.count = 0,
    this.total = 1,
    this.star = false,
  });
  final String name;
  final bool all, mixed;
  final int count, total;
  final VoidCallback? toggle;

  /// The built-in 收藏 tag shows its star.
  final bool star;

  @override
  Widget build(BuildContext context) {
    final purple = AppTokens.tagColor(context, AppTokens.tagPurple);
    final colors = Theme.of(context).colorScheme;
    final fg = all
        ? AppTokens.tagColor(context, AppTokens.tagOnSolid)
        : mixed
        ? AppTokens.tagColor(context, AppTokens.tagLightPurple)
        : colors.onSurfaceVariant;
    return InkWell(
      onTap: toggle,
      borderRadius: BorderRadius.circular(15),
      child: CustomPaint(
        foregroundPainter: count == 0 ? _DashedTagBorder(colors.outline) : null,
        child: Container(
          height: 30,
          padding: const EdgeInsets.symmetric(horizontal: 11),
          decoration: BoxDecoration(
            color: all
                ? purple
                : mixed
                ? purple.withValues(alpha: .12)
                : null,
            borderRadius: BorderRadius.circular(15),
            border: count == 0 ? null : Border.all(color: purple, width: 1.5),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            spacing: 6,
            children: [
              if (all || mixed)
                Icon(all ? Icons.check : Icons.remove, size: 13, color: fg),
              if (star)
                FavoriteStar(favorite: all || mixed, size: 14, onMedia: all),
              Flexible(
                child: Text(
                  name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 13, color: fg),
                ),
              ),
              if (mixed)
                Text(
                  '$count/$total',
                  style: TextStyle(
                    fontSize: 11,
                    color: fg.withValues(alpha: .85),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _DashedTagBorder extends CustomPainter {
  const _DashedTagBorder(this.color);

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final path = Path()
      ..addRRect(
        RRect.fromRectAndRadius(
          (Offset.zero & size).deflate(1),
          const Radius.circular(15),
        ),
      );
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.5;
    final metric = path.computeMetrics().single;
    for (var start = 0.0; start < metric.length; start += 6) {
      canvas.drawPath(metric.extractPath(start, start + 3), paint);
    }
  }

  @override
  bool shouldRepaint(_DashedTagBorder oldDelegate) =>
      oldDelegate.color != color;
}
