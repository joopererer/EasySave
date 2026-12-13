import 'package:flutter/material.dart';

import '../models/history_selection_model.dart';
import '../services/history_db.dart';
import '../services/history_search.dart';
import '../theme/app_theme.dart';

class HistorySearchFacets extends StatelessWidget {
  const HistorySearchFacets({
    super.key,
    required this.scope,
    required this.catalog,
    required this.selectedTags,
    required this.onScope,
    required this.onTag,
    this.onManage,
  });

  final HistorySearchScope scope;
  final HistoryTagCatalog catalog;
  final Set<int> selectedTags;
  final ValueChanged<HistorySearchScope> onScope;
  final ValueChanged<int> onTag;
  final VoidCallback? onManage;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      _row([
        for (final field in HistorySearchScope.values)
          ChoiceChip(
            label: Text(field.label),
            selected: scope == field,
            onSelected: (_) => onScope(field),
          ),
      ]),
      KeyedSubtree(
        key: const ValueKey('history_tag_search_filters'),
        child: Row(
          children: [
            Expanded(
              child: catalog.tags.isEmpty
                  ? Padding(
                      padding: const EdgeInsets.fromLTRB(16, 3, 16, 6),
                      child: Text(
                        '暂无可筛选的标签',
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    )
                  : _row([
                      for (final tag in catalog.tags)
                        FilterChip(
                          key: ValueKey('history_search_tag_${tag.id}'),
                          label: Text(
                            '${tag.name}（${catalog.activeCounts[tag.id] ?? 0}）',
                          ),
                          selected: selectedTags.contains(tag.id),
                          onSelected: (_) => onTag(tag.id),
                        ),
                    ]),
            ),
            if (onManage != null)
              Padding(
                padding: const EdgeInsets.only(right: 8),
                child: TextButton(
                  key: const ValueKey('history_manage_tags'),
                  onPressed: onManage,
                  child: const Text('管理'),
                ),
              ),
          ],
        ),
      ),
    ],
  );

  Widget _row(List<Widget> children) => SingleChildScrollView(
    scrollDirection: Axis.horizontal,
    padding: const EdgeInsets.symmetric(horizontal: 16),
    child: Row(
      children: [
        for (final child in children)
          Padding(padding: const EdgeInsets.only(right: 6), child: child),
      ],
    ),
  );
}

class HistorySearchTags extends StatelessWidget {
  const HistorySearchTags({super.key, required this.tags});

  final List<HistoryTag> tags;

  @override
  Widget build(BuildContext context) {
    final purple = AppTokens.selectionActionColor(
      context,
      HistorySelectionActionKind.tag,
    );
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      child: Wrap(
        spacing: 6,
        runSpacing: 4,
        children: [
          for (final tag in tags)
            DecoratedBox(
              decoration: BoxDecoration(
                border: Border.all(color: purple),
                borderRadius: BorderRadius.circular(12),
              ),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                child: Text(tag.name, style: TextStyle(color: purple)),
              ),
            ),
        ],
      ),
    );
  }
}

class HistorySearchMatches extends StatelessWidget {
  const HistorySearchMatches({super.key, required this.matches});

  final List<HistoryFieldMatch> matches;

  static Color amber(BuildContext context) =>
      Theme.of(context).brightness == Brightness.dark
      ? const Color(0xFF604508)
      : const Color(0xFFFFE2A3);

  @override
  Widget build(BuildContext context) {
    final byField = <HistorySearchField, HistoryFieldMatch>{};
    for (final match in matches) {
      byField.putIfAbsent(match.field, () => match);
    }
    final highlight = amber(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(8, 4, 8, 4),
      child: Wrap(
        spacing: 6,
        runSpacing: 4,
        children: [
          for (final match in byField.values)
            Semantics(
              container: true,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  DecoratedBox(
                    decoration: BoxDecoration(
                      color: highlight,
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 2,
                      ),
                      child: Text('✓ ${match.field.label}'),
                    ),
                  ),
                  const SizedBox(width: 4),
                  Flexible(child: _snippet(match, highlight)),
                ],
              ),
            ),
        ],
      ),
    );
  }

  Widget _snippet(HistoryFieldMatch match, Color color) {
    final before = match.text.substring(0, match.start).characters;
    final after = match.text.substring(match.end).characters;
    return Text.rich(
      TextSpan(
        children: [
          TextSpan(
            text: '${before.length > 10 ? '…' : ''}${before.takeLast(10)}',
          ),
          TextSpan(
            text: match.matchedText,
            style: TextStyle(
              backgroundColor: color,
              fontWeight: FontWeight.w600,
            ),
          ),
          TextSpan(text: '${after.take(14)}${after.length > 14 ? '…' : ''}'),
        ],
      ),
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
    );
  }
}
