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
  });

  final HistorySelectionModel model;
  final ValueChanged<HistorySelectionActionItem> onAction;

  @override
  Widget build(BuildContext context) {
    final actions = model.allActions;
    if (actions.isEmpty) return const SizedBox.shrink();
    return _BarSurface(
      child: _SlotRow(
        children: [
          for (final action in actions.take(4))
            _ActionIcon(action, model, onAction),
          _ActionIcon(actions.last, model, onAction),
          _MoreActions(actions.skip(4).take(2), onAction),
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
  });

  final HistorySelectionModel model;
  final ValueChanged<HistorySelectionActionItem> onAction;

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

class PanelSelectionBar extends StatefulWidget {
  const PanelSelectionBar({
    super.key,
    required this.model,
    required this.onAction,
    required this.grid,
    required this.expanded,
    required this.onExpandedChanged,
    this.onSizeSettled,
  });

  final HistorySelectionModel model;
  final ValueChanged<HistorySelectionActionItem> onAction;
  final bool grid;
  final bool expanded;
  final ValueChanged<bool> onExpandedChanged;
  final VoidCallback? onSizeSettled;

  @override
  State<PanelSelectionBar> createState() => _PanelSelectionBarState();
}

class _PanelSelectionBarState extends State<PanelSelectionBar> {
  double _drag = 0;

  @override
  Widget build(BuildContext context) {
    final actions = widget.grid
        ? widget.model.allActions
        : widget.model.enabledActions;
    return _BarSurface(
      verticalPadding: 0,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onVerticalDragStart: (_) => _drag = 0,
        onVerticalDragUpdate: (details) => _drag += details.delta.dy,
        onVerticalDragEnd: (_) {
          if (_drag.abs() >= 16) widget.onExpandedChanged(_drag < 0);
        },
        child: AnimatedSize(
          alignment: Alignment.topCenter,
          duration: const Duration(milliseconds: 200),
          curve: Curves.easeOutCubic,
          onEnd: widget.onSizeSettled,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              GestureDetector(
                key: const Key('selection_panel_handle'),
                behavior: HitTestBehavior.opaque,
                onTap: () => widget.onExpandedChanged(!widget.expanded),
                child: Semantics(
                  button: true,
                  label: widget.expanded ? '收起操作面板' : '展开操作面板',
                  child: SizedBox(
                    width: 96,
                    height: 36,
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Container(
                          width: 32,
                          height: 4,
                          decoration: BoxDecoration(
                            color: Theme.of(context).colorScheme.outline,
                            borderRadius: BorderRadius.circular(2),
                          ),
                        ),
                        Icon(
                          widget.expanded
                              ? Icons.expand_more
                              : Icons.expand_less,
                          size: 20,
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              if (!widget.expanded)
                _SlotRow(
                  children: [
                    for (final action in actions)
                      _ActionIcon(action, widget.model, widget.onAction),
                  ],
                )
              else if (widget.grid && actions.isNotEmpty)
                for (var row = 0; row < 2; row++)
                  _SlotRow(
                    height: 64,
                    children: [
                      for (final action in actions.skip(row * 4).take(4))
                        _ActionIcon(
                          action,
                          widget.model,
                          widget.onAction,
                          label: true,
                        ),
                      if (row == 1) const SizedBox.shrink(),
                    ],
                  )
              else if (!widget.grid)
                ConstrainedBox(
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
                          child: ListTile(
                            key: Key('selection_action_${action.kind.name}'),
                            leading: Icon(
                              action.icon,
                              color: AppTokens.selectionActionColor(
                                context,
                                action.kind,
                              ),
                            ),
                            title: Text(action.label),
                            trailing: Padding(
                              padding: EdgeInsets.only(
                                right: action.badgeCount == null ? 0 : 18,
                              ),
                              child: Text(action.availabilitySummary),
                            ),
                            onTap: () => widget.onAction(action),
                          ),
                        ),
                    ],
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
  const _BarSurface({required this.child, this.verticalPadding = 4});

  final Widget child;
  final double verticalPadding;

  @override
  Widget build(BuildContext context) => SafeArea(
    top: false,
    child: Container(
      padding: EdgeInsets.symmetric(horizontal: 8, vertical: verticalPadding),
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.surface,
        boxShadow: AppTokens.cardShadow,
      ),
      child: child,
    ),
  );
}

class _SlotRow extends StatelessWidget {
  const _SlotRow({required this.children, this.height = 48});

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
    this.label = false,
  });

  final HistorySelectionActionItem action;
  final HistorySelectionModel model;
  final ValueChanged<HistorySelectionActionItem> onAction;
  final bool label;

  @override
  Widget build(BuildContext context) {
    final color = AppTokens.selectionActionColor(
      context,
      action.kind,
      enabled: action.enabled,
    );
    final count = action.badgeCount;
    final tooltip = count == null
        ? action.label
        : '${action.label} ($count/${model.totalSelectedCount})';
    final icon = Icon(action.icon, color: color, size: 22);
    return _ActionBadge(
      action,
      child: SizedBox.expand(
        child: IconButton(
          key: Key('selection_action_${action.kind.name}'),
          padding: EdgeInsets.zero,
          tooltip: label ? null : tooltip,
          onPressed: action.enabled ? () => onAction(action) : null,
          icon: label
              ? Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    icon,
                    Text(
                      action.label,
                      style: TextStyle(color: color, fontSize: 12),
                    ),
                  ],
                )
              : icon,
        ),
      ),
    );
  }
}

class _ActionBadge extends StatelessWidget {
  const _ActionBadge(this.action, {required this.child});

  final HistorySelectionActionItem action;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final count = action.badgeCount;
    if (count == null) return child;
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
        padding: EdgeInsets.zero,
        icon: const Icon(Icons.more_vert, size: 22),
        tooltip: '更多',
        onSelected: onAction,
        itemBuilder: (context) => [
          for (final action in actions)
            PopupMenuItem(
              value: action,
              enabled: action.enabled,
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
                    action.badgeCount == null
                        ? action.label
                        : '${action.label} (${action.badgeCount})',
                  ),
                ],
              ),
            ),
        ],
      );
}
