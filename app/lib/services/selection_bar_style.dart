import 'package:flutter/foundation.dart';

/// Multi-select action bar layout schemes (v1.16.1 developer experiment).
enum SelectionBarStyle {
  /// Legacy 4-button + "更多" bar (control group).
  legacy,

  /// Scheme A: fixed 5-icon bar + "更多" menu.
  a,

  /// Scheme B: adaptive icon-only bar, six equal slots.
  b,

  /// Scheme C (default): 2x4 grid overlay.
  c,

  /// Scheme D: vertical list overlay.
  d,
}

String selectionBarStyleTitle(SelectionBarStyle style) => switch (style) {
  SelectionBarStyle.legacy => '现行（对照）',
  SelectionBarStyle.a => 'A · 固定图标栏',
  SelectionBarStyle.b => 'B · 自适应图标栏',
  SelectionBarStyle.c => 'C · 网格面板（默认）',
  SelectionBarStyle.d => 'D · 竖向列表面板',
};

String selectionBarStyleDescription(SelectionBarStyle style) => switch (style) {
  SelectionBarStyle.legacy => '保留现行 4 个文字胶囊按钮 + 更多菜单',
  SelectionBarStyle.a => '固定 5 个图标和短名 + 更多菜单',
  SelectionBarStyle.b => '仅显示可用操作，最多 5 个，超出进更多',
  SelectionBarStyle.c => '2×4 网格浮层',
  SelectionBarStyle.d => '竖向列表浮层，显示可用数',
};

/// Live value of the developer option so switching in 我的 → 开发者选项
/// updates the multi-select bar immediately without restarting.
class SelectionBarStyleController {
  SelectionBarStyleController._();

  static const SelectionBarStyle defaultStyle = SelectionBarStyle.c;

  static final ValueNotifier<SelectionBarStyle> notifier =
      ValueNotifier<SelectionBarStyle>(defaultStyle);

  static SelectionBarStyle get current => notifier.value;

  static void set(SelectionBarStyle style) {
    if (notifier.value == style) return;
    notifier.value = style;
  }
}
