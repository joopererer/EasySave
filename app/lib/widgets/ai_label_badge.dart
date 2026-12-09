import 'package:flutter/material.dart';

import '../theme/app_theme.dart';

class AiLabelBadge extends StatelessWidget {
  const AiLabelBadge({
    super.key,
    required this.text,
    this.source,
    this.onMedia = false,
  });
  final String? text;
  final String? source;

  /// True when painted directly on top of a photo/video thumbnail (uses a dark
  /// translucent scrim + white text); false on card/AppBar surfaces where light
  /// and dark themes use high-contrast surface tokens.
  final bool onMedia;

  @override
  Widget build(BuildContext context) {
    if (text == null || text!.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(left: 4),
      child: InkWell(
        borderRadius: BorderRadius.circular(8),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 4),
          decoration: BoxDecoration(
            color: AiBadgePalette.background(context, onMedia: onMedia),
            border: Border.all(
              color: AiBadgePalette.border(context),
              width: 2,
            ),
            borderRadius: BorderRadius.circular(8),
          ),
          child: Text(
            'AI',
            style: TextStyle(
              color: AiBadgePalette.text(context, onMedia: onMedia),
              fontSize: 11,
              fontWeight: FontWeight.w600,
            ),
          ),
        ),
        onTap: () => showDialog<void>(
          context: context,
          builder: (context) => AlertDialog(
            title: const Text('AI 标注'),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SelectableText(text!),
                const SizedBox(height: 12),
                Text(switch (source) {
                  'platform' => '平台识别',
                  'author' => '作者声明',
                  _ => '来源未知',
                }),
                const SizedBox(height: 8),
                const Text('来自平台标注，仅供参考'),
              ],
            ),
            actions: [TextButton(onPressed: () => Navigator.pop(context), child: const Text('关闭'))],
          ),
        ),
      ),
    );
  }
}
