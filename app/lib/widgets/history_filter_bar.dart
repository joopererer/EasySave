import 'package:flutter/material.dart';

import '../theme/app_theme.dart';

/// Descriptor for an active filter pill displayed in [HistoryFilterBar].
///
/// The bar supports arbitrary multiple filters (creator, platform, future
/// backup-status tags, etc.). [label] is truncated with an ellipsis when space
/// is tight while [prefix], [suffix], and the clear icon remain visible.
class HistoryFilterTag {
  const HistoryFilterTag({
    this.key,
    this.prefix,
    required this.label,
    this.suffix,
    required this.onClear,
  });

  final Key? key;
  final String? prefix;
  final String label;
  final String? suffix;
  final VoidCallback onClear;
}

/// Full-width filter strip rendered below the history view switcher when one
/// or more filters are active.
class HistoryFilterBar extends StatelessWidget {
  const HistoryFilterBar({
    super.key,
    required this.tags,
    this.padding = const EdgeInsets.fromLTRB(16, 8, 16, 0),
  });

  final List<HistoryFilterTag> tags;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    if (tags.isEmpty) {
      return const SizedBox.shrink();
    }
    return SizedBox(
      width: double.infinity,
      child: Padding(
        padding: padding,
        child: LayoutBuilder(
          builder: (context, constraints) => Wrap(
            spacing: 8,
            runSpacing: 6,
            children: [
              for (final tag in tags)
                _HistoryFilterChip(
                  tag: tag,
                  maxWidth: constraints.maxWidth,
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _HistoryFilterChip extends StatelessWidget {
  const _HistoryFilterChip({
    required this.tag,
    required this.maxWidth,
  });

  final HistoryFilterTag tag;
  final double maxWidth;

  @override
  Widget build(BuildContext context) {
    final textColor = Theme.of(context).colorScheme.onSurface;
    const baseStyle = TextStyle(fontSize: 12.5, height: 1.25);
    return ConstrainedBox(
      key: tag.key,
      constraints: BoxConstraints(maxWidth: maxWidth),
      child: Container(
        padding: const EdgeInsets.fromLTRB(12, 6, 8, 6),
        decoration: BoxDecoration(
          color: SecondaryBg.pink(context),
          borderRadius: BorderRadius.circular(18),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (tag.prefix != null)
              Text(
                tag.prefix!,
                maxLines: 1,
                style: baseStyle.copyWith(color: textColor),
              ),
            Flexible(
              child: Text(
                tag.label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                softWrap: false,
                style: baseStyle.copyWith(
                  color: textColor,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            if (tag.suffix != null)
              Text(
                tag.suffix!,
                maxLines: 1,
                style: baseStyle.copyWith(color: textColor),
              ),
            const SizedBox(width: 6),
            Tooltip(
              message: '取消筛选',
              child: InkWell(
                borderRadius: BorderRadius.circular(999),
                onTap: tag.onClear,
                child: Padding(
                  padding: const EdgeInsets.all(2),
                  child: Icon(
                    Icons.close,
                    size: 15,
                    color: textColor.withValues(alpha: 0.78),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
