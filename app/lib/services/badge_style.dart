import 'package:flutter/foundation.dart';

/// Which of the three cloud-backup badge designs the UI draws (developer
/// option "备份角标样式", build 105). All three cover every state and share
/// the same 22dp box, symbol stroke and centring; only the colouring differs.
enum BadgeStyle {
  /// A: dark disc + white cloud + coloured centre symbol.
  a,

  /// B (default): dark disc + solid coloured cloud + white centre symbol.
  b,

  /// C: solid disc + 1.2dp white stroke + white symbol, no dark disc.
  c,
}

/// Live value of the developer option so a change in 我的 → 开发者选项
/// repaints every badge immediately, without a restart.
class BadgeStyleController {
  BadgeStyleController._();

  static final ValueNotifier<BadgeStyle> notifier = ValueNotifier<BadgeStyle>(
    BadgeStyle.b,
  );

  static BadgeStyle get current => notifier.value;

  static void set(BadgeStyle style) {
    if (notifier.value == style) return;
    notifier.value = style;
  }
}
