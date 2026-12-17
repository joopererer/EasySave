import 'package:flutter/material.dart';

class TagInput extends StatelessWidget {
  const TagInput({super.key, required this.field});
  final Widget field;
  static const decoration = InputDecoration(
    hintText: '搜索或新建标签',
    border: InputBorder.none,
    isDense: true,
    contentPadding: EdgeInsets.zero,
  );
  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final textSecondary = colors.onSurfaceVariant;
    return Container(
      height: 42,
      padding: const EdgeInsets.only(left: 12, right: 6),
      decoration: BoxDecoration(
        color: colors.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        spacing: 8,
        children: [
          Icon(Icons.label_outline, size: 16, color: textSecondary),
          Expanded(child: field),
        ],
      ),
    );
  }
}
