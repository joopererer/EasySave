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

/// Scheme A keeps its actions in fixed positions, including disabled actions.
class FixedIconSelectionBar extends StatelessWidget {
  const FixedIconSelectionBar({
    super.key,
    required this.model,
    required this.onAction,
    this.contentHeight = kBottomNavigationBarHeight,
  });

  final HistorySelectionModel model;
  final ValueChanged<HistorySelectionActionItem> onAction;
  final double contentHeight;

  @override
  Widget build(BuildContext context) {
    final actions = model.allActions;
    if (actions.isEmpty) return const SizedBox.shrink();
    return _BarSurface(
      child: _SlotRow(
        height: contentHeight,
        children: [
          for (final action in actions.take(4))
            _ActionIcon(action, model, onAction),
          _ActionIcon(actions.last, model, onAction),
          _MoreActions(actions.getRange(4, actions.length - 1), onAction),
        ],
      ),
    );
  }
}

/// Scheme B anchors delete and overflow at the right edge of six equal slots.
class AdaptiveIconSelectionBar extends StatelessWidget {
  const AdaptiveIconSelectionBar({
    super.key,
    required this.model,
    required this.onAction,
    this.contentHeight = kBottomNavigationBarHeight,
  });

  final HistorySelectionModel model;
  final ValueChanged<HistorySelectionActionItem> onAction;
  final double contentHeight;

  @override
  Widget build(BuildContext context) {
    final enabled = model.enabledActions;
    final delete = enabled.lastOrNull?.kind == HistorySelectionActionKind.delete
        ? enabled.last
        : null;
    final regular = enabled.where((action) => action != delete).toList();
    final overflow = enabled.length > 5;
    final primary = overflow ? regular.take(4) : regular;
    return _BarSurface(
      child: AnimatedSize(
        duration: const Duration(milliseconds: 150),
        child: _SlotRow(
          height: contentHeight,
          children: [
            for (final action in primary) _ActionIcon(action, model, onAction),
            for (
              var i = primary.length;
              i < 6 - (overflow ? 1 : 0) - (delete == null ? 0 : 1);
              i++
            )
              const SizedBox.shrink(),
            if (overflow) _MoreActions(regular.skip(4), onAction),
            if (delete != null) _ActionIcon(delete, model, onAction),
          ],
        ),
      ),
    );
  }
}

class PanelSelectionBar extends StatelessWidget {
  const PanelSelectionBar({
    super.key,
    required this.model,
    required this.onAction,
    required this.grid,
    this.onSizeSettled,
  });

  final HistorySelectionModel model;
  final ValueChanged<HistorySelectionActionItem> onAction;
  final bool grid;
  final VoidCallback? onSizeSettled;

  @override
  Widget build(BuildContext context) {
    final actions = grid ? model.allActions : model.enabledActions;
    if (actions.isEmpty) return const SizedBox.shrink();
    final columns = actions.length > 8 ? 5 : 4;

    return _BarSurface(
      child: grid
          ? Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                // Always two rows: a ninth action makes them wider, so the
                // panel keeps its height.
                for (var row = 0; row < 2; row++)
                  _SlotRow(
                    height: 64,
                    children: [
                      for (var slot = 0; slot < columns; slot++)
                        if (actions.elementAtOrNull(row * columns + slot)
                            case final action?)
                          _ActionIcon(action, model, onAction, fullLabel: true)
                        else
                          const SizedBox.shrink(),
                    ],
                  ),
              ],
            )
          : AnimatedSize(
              alignment: Alignment.topCenter,
              duration: const Duration(milliseconds: 200),
              curve: Curves.easeOutCubic,
              onEnd: onSizeSettled,
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  maxHeight: MediaQuery.sizeOf(context).height * 0.42,
                ),
                child: ListView(
                  primary: false,
                  padding: EdgeInsets.zero,
                  shrinkWrap: true,
                  children: [
                    for (final action in actions)
                      _ActionBadge(
                        action,
                        child: _TagActionTooltip(
                          action,
                          child: ListTile(
                            key: Key('selection_action_${action.kind.name}'),
                            leading: Icon(
                              action.icon,
                              color: AppTokens.selectionActionColor(
                                context,
                                action.kind,
                              ),
                            ),
                            title: Text(action.displayLabel),
                            trailing:
                                action.kind == HistorySelectionActionKind.tag
                                ? null
                                : Padding(
                                    padding: EdgeInsets.only(
                                      right: action.badgeCount == null ? 0 : 18,
                                    ),
                                    child: Text(action.availabilitySummary),
                                  ),
                            onTap: () => onAction(action),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
    );
  }
}

class _BarSurface extends StatelessWidget {
  const _BarSurface({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) => Container(
    decoration: BoxDecoration(
      color: Theme.of(context).colorScheme.surface,
      boxShadow: AppTokens.cardShadow,
    ),
    child: SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8),
        child: child,
      ),
    ),
  );
}

class _SlotRow extends StatelessWidget {
  const _SlotRow({
    required this.children,
    this.height = kBottomNavigationBarHeight,
  });

  final List<Widget> children;
  final double height;

  @override
  Widget build(BuildContext context) => SizedBox(
    height: height,
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [for (final child in children) Expanded(child: child)],
    ),
  );
}

class _ActionIcon extends StatelessWidget {
  const _ActionIcon(
    this.action,
    this.model,
    this.onAction, {
    this.fullLabel = false,
  });

  final HistorySelectionActionItem action;
  final HistorySelectionModel model;
  final ValueChanged<HistorySelectionActionItem> onAction;
  final bool fullLabel;

  @override
  Widget build(BuildContext context) {
    final color = AppTokens.selectionActionColor(
      context,
      action.kind,
      enabled: action.enabled,
    );
    final count = action.badgeCount;
    final tooltip = count == null
        ? action.displayLabel
        : '${action.label} ($count/${model.totalSelectedCount})';
    final theme = Theme.of(context);
    final dark = theme.brightness == Brightness.dark;
    final usesNeutralLabel =
        action.enabled &&
        (action.kind == HistorySelectionActionKind.delete ||
            action.kind == HistorySelectionActionKind.favorite ||
            (!dark &&
                action.kind == HistorySelectionActionKind.recoverDeleted));
    final labelColor = usesNeutralLabel
        ? (dark ? AppTokens.darkTextPrimary : AppTokens.textPrimary)
        : color;
    final icon = Icon(action.icon, color: color, size: 22);
    return _ActionBadge(
      action,
      child: SizedBox.expand(
        child: IconButton(
          key: Key('selection_action_${action.kind.name}'),
          padding: EdgeInsets.zero,
          tooltip: action.kind == HistorySelectionActionKind.tag
              ? '${action.label}（${action.applicableCount} 个帖子）'
              : fullLabel
              ? null
              : tooltip,
          onPressed: action.enabled ? () => onAction(action) : null,
          icon: _LabeledIcon(
            icon: icon,
            label: fullLabel
                ? action.displayLabel
                : switch (action.kind) {
                    HistorySelectionActionKind.backup => '上传',
                    HistorySelectionActionKind.download => '本地化',
                    _ => action.displayLabel,
                  },
            color: labelColor,
            fontSize: fullLabel ? 12 : 11,
          ),
        ),
      ),
    );
  }
}

class _LabeledIcon extends StatelessWidget {
  const _LabeledIcon({
    required this.icon,
    required this.label,
    this.color,
    this.fontSize = 11,
  });

  final Icon icon;
  final String label;
  final Color? color;
  final double fontSize;

  @override
  Widget build(BuildContext context) => Column(
    mainAxisSize: MainAxisSize.min,
    children: [
      icon,
      const SizedBox(height: 2),
      FittedBox(
        fit: BoxFit.scaleDown,
        child: Text(
          label,
          maxLines: 1,
          style: TextStyle(color: color, fontSize: fontSize),
        ),
      ),
    ],
  );
}

class _TagActionTooltip extends StatelessWidget {
  const _TagActionTooltip(this.action, {required this.child});

  final HistorySelectionActionItem action;
  final Widget child;

  @override
  Widget build(BuildContext context) =>
      action.kind == HistorySelectionActionKind.tag
      ? Tooltip(
          message: '${action.label}（${action.applicableCount} 个帖子）',
          child: child,
        )
      : child;
}

class _ActionBadge extends StatelessWidget {
  const _ActionBadge(this.action, {required this.child, this.showBadge = true});

  final HistorySelectionActionItem action;
  final Widget child;
  final bool showBadge;

  @override
  Widget build(BuildContext context) {
    final count = action.badgeCount;
    if (!showBadge || count == null) return child;
    return Stack(
      clipBehavior: Clip.none,
      children: [
        child,
        Positioned(
          top: 2,
          right: 0,
          child: IgnorePointer(
            child: SelectionCountBadge(
              count: count,
              backgroundColor: AppTokens.primary,
            ),
          ),
        ),
      ],
    );
  }
}

class _MoreActions extends StatelessWidget {
  const _MoreActions(this.actions, this.onAction);

  final Iterable<HistorySelectionActionItem> actions;
  final ValueChanged<HistorySelectionActionItem> onAction;

  @override
  Widget build(BuildContext context) =>
      PopupMenuButton<HistorySelectionActionItem>(
        key: const Key('selection_more_btn'),
        color: Theme.of(context).colorScheme.surface,
        surfaceTintColor: Colors.transparent,
        padding: EdgeInsets.zero,
        icon: const _LabeledIcon(
          icon: Icon(Icons.more_vert, size: 22),
          label: '更多',
        ),
        tooltip: '更多',
        onSelected: onAction,
        itemBuilder: (context) => [
          for (final action in actions)
            PopupMenuItem(
              value: action,
              enabled: action.enabled,
              child: _TagActionTooltip(
                action,
                child: _ActionBadge(
                  action,
                  showBadge: action.kind == HistorySelectionActionKind.tag,
                  child: Row(
                    children: [
                      Icon(
                        action.icon,
                        size: 20,
                        color: AppTokens.selectionActionColor(
                          context,
                          action.kind,
                          enabled: action.enabled,
                        ),
                      ),
                      const SizedBox(width: 12),
                      Text(
                        action.kind == HistorySelectionActionKind.tag ||
                                action.badgeCount == null
                            ? action.displayLabel
                            : '${action.label} (${action.badgeCount})',
                      ),
                    ],
                  ),
                ),
              ),
            ),
        ],
      );
}
