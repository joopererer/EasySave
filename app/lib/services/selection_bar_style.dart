import 'package:flutter/foundation.dart';

/// Multi-select action bar layout schemes (v1.16.1 developer experiment).
enum SelectionBarStyle {
  /// Legacy 4-button + "更多" bar (control group).
  legacy,

  /// Scheme A: fixed 5-icon bar + "更多" menu.
  a,

  /// Scheme B (default): adaptive icon-only bar, up to 5 slots.
  b,

  /// Scheme C: collapsible 2x4 grid panel.
  c,

  /// Scheme D: collapsible vertical list panel.
  d,
}

String selectionBarStyleTitle(SelectionBarStyle style) => switch (style) {
  SelectionBarStyle.legacy => '现行（对照）',
  SelectionBarStyle.a => 'A · 固定图标栏（开发中）',
  SelectionBarStyle.b => 'B · 自适应图标栏（默认）',
  SelectionBarStyle.c => 'C · 网格面板（开发中）',
  SelectionBarStyle.d => 'D · 竖向列表面板（开发中）',
};

String selectionBarStyleDescription(SelectionBarStyle style) => switch (style) {
  SelectionBarStyle.legacy => '保留现行 4 个文字胶囊按钮 + 更多菜单',
  SelectionBarStyle.a => '纯图标固定 5 槽位 + 更多菜单（当前回退为现行）',
  SelectionBarStyle.b => '仅显示可用操作图标，最多 5 个，超出进更多',
  SelectionBarStyle.c => '2×4 网格面板，支持下滑收起（当前回退为现行）',
  SelectionBarStyle.d => '竖向列表显示可用数，支持下滑收起（当前回退为现行）',
};

/// Live value of the developer option so switching in 我的 → 开发者选项
/// updates the multi-select bar immediately without restarting.
class SelectionBarStyleController {
  SelectionBarStyleController._();

  static final ValueNotifier<SelectionBarStyle> notifier =
      ValueNotifier<SelectionBarStyle>(SelectionBarStyle.b);

  static SelectionBarStyle get current => notifier.value;

  static void set(SelectionBarStyle style) {
    if (notifier.value == style) return;
    notifier.value = style;
  }
}
