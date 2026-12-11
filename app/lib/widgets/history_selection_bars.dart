import 'package:flutter/material.dart';

import '../models/history_selection_model.dart';
import '../theme/app_theme.dart';

/// Corner count badge shared across multi-select bar schemes.
class SelectionCountBadge extends StatelessWidget {
  const SelectionCountBadge({
    super.key,
    required this.count,
    required this.backgroundColor,
  });

  final int count;
  final Color backgroundColor;

  static const double kHeight = 18;

  @override
  Widget build(BuildContext context) {
    final text = count > 99 ? '99+' : '$count';
    return Container(
      height: kHeight,
      constraints: const BoxConstraints(minWidth: kHeight),
      padding: const EdgeInsets.symmetric(horizontal: 5),
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: backgroundColor,
        borderRadius: BorderRadius.circular(kHeight / 2),
      ),
      child: Text(
        text,
        style: const TextStyle(
          color: Colors.white,
          fontSize: 10,
          fontWeight: FontWeight.w600,
          height: 1.0,
          fontFeatures: [FontFeature.tabularFigures()],
        ),
      ),
    );
  }
}

/// Scheme B: adaptive icon-only bar.
///
/// - Only enabled actions are shown, ordered left-to-right in fixed-width slots.
/// - In post mode (delete enabled), up to 5 action slots total (delete counts
///   towards the 5 slots). Delete is always anchored in the rightmost slot;
///   when >5 actions are enabled, the overflow "更多" button sits immediately
///   to the left of delete and holds the remaining non-delete actions.
/// - In media grid mode (delete disabled), up to 5 enabled actions are shown
///   directly; when >5 are enabled, the first 4 are shown on the left and
///   "更多" sits in the rightmost slot.
class AdaptiveIconSelectionBar extends StatelessWidget {
  const AdaptiveIconSelectionBar({
    super.key,
    required this.model,
    required this.onAction,
  });

  final HistorySelectionModel model;
  final ValueChanged<HistorySelectionActionItem> onAction;

  static const double _slotWidth = 44;
  static const double _slotHeight = 48;
  static const double _slotGap = 4;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final enabled = model.enabledActions;

    HistorySelectionActionItem? deleteItem;
    final nonDelete = <HistorySelectionActionItem>[];
    for (final item in enabled) {
      if (item.kind == HistorySelectionActionKind.delete) {
        deleteItem = item;
      } else {
        nonDelete.add(item);
      }
    }

    final List<HistorySelectionActionItem> primaryItems;
    final List<HistorySelectionActionItem> moreItems;

    if (deleteItem != null) {
      if (enabled.length <= 5) {
        primaryItems = nonDelete;
        moreItems = const [];
      } else {
        primaryItems = nonDelete.take(4).toList(growable: false);
        moreItems = nonDelete.skip(4).toList(growable: false);
      }
    } else {
      if (nonDelete.length <= 5) {
        primaryItems = nonDelete;
        moreItems = const [];
      } else {
        primaryItems = nonDelete.take(4).toList(growable: false);
        moreItems = nonDelete.skip(4).toList(growable: false);
      }
    }

    return SafeArea(
      top: false,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        decoration: BoxDecoration(
          color: Theme.of(context).cardColor,
          boxShadow: AppTokens.cardShadow,
        ),
        child: AnimatedSize(
          duration: const Duration(milliseconds: 150),
          curve: Curves.easeOut,
          child: SizedBox(
            height: _slotHeight,
            child: Row(
              children: [
                for (var i = 0; i < primaryItems.length; i++) ...[
                  if (i > 0) const SizedBox(width: _slotGap),
                  _iconSlot(context, scheme, primaryItems[i]),
                ],
                const Spacer(),
                if (moreItems.isNotEmpty) ...[
                  _moreSlot(context, scheme, moreItems),
                  if (deleteItem != null) const SizedBox(width: _slotGap),
                ],
                if (deleteItem != null) _iconSlot(context, scheme, deleteItem),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _iconSlot(
    BuildContext context,
    ColorScheme scheme,
    HistorySelectionActionItem item,
  ) {
    final destructive = item.kind == HistorySelectionActionKind.delete;
    final tooltipMessage = item.badgeCount != null
        ? '${item.label} (${item.badgeCount}/${model.totalSelectedCount})'
        : item.label;

    final button = SizedBox(
      width: _slotWidth,
      height: _slotHeight,
      child: IconButton(
        key: Key('selection_action_${item.kind.name}'),
        tooltip: tooltipMessage,
        padding: EdgeInsets.zero,
        icon: Icon(
          item.icon,
          size: 22,
          color: destructive ? AppTokens.primary : scheme.onSurface,
        ),
        onPressed: item.enabled ? () => onAction(item) : null,
      ),
    );

    final count = item.badgeCount;
    if (count == null || count <= 0) return button;

    return Stack(
      clipBehavior: Clip.none,
      children: [
        button,
        Positioned(
          top: 2,
          right: 0,
          child: IgnorePointer(
            child: SelectionCountBadge(
              count: count,
              backgroundColor: destructive
                  ? scheme.inverseSurface
                  : AppTokens.primary,
            ),
          ),
        ),
      ],
    );
  }

  Widget _moreSlot(
    BuildContext context,
    ColorScheme scheme,
    List<HistorySelectionActionItem> moreItems,
  ) {
    return SizedBox(
      width: _slotWidth,
      height: _slotHeight,
      child: PopupMenuButton<HistorySelectionActionItem>(
        key: const Key('selection_more_btn'),
        padding: EdgeInsets.zero,
        icon: const Icon(Icons.more_vert, size: 22),
        tooltip: '更多',
        onSelected: onAction,
        itemBuilder: (ctx) => [
          for (final act in moreItems)
            PopupMenuItem<HistorySelectionActionItem>(
              value: act,
              enabled: act.enabled,
              child: Row(
                children: [
                  Icon(
                    act.icon,
                    size: 20,
                    color: act.enabled
                        ? null
                        : scheme.onSurface.withValues(alpha: 0.38),
                  ),
                  const SizedBox(width: 12),
                  Text(
                    act.badgeCount != null
                        ? '${act.label} (${act.badgeCount})'
                        : act.label,
                    style: TextStyle(
                      color: act.enabled
                          ? null
                          : scheme.onSurface.withValues(alpha: 0.38),
                    ),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}
