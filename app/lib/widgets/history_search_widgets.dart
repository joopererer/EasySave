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
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final purple = AppTokens.selectionActionColor(
      context,
      HistorySelectionActionKind.tag,
    );
    final pale = AppTokens.tagColor(context, AppTokens.tagLightPurple);
    final stroke = AppTokens.tagColor(context, AppTokens.tagStroke);
    final onPurple = AppTokens.tagColor(context, AppTokens.tagOnSolid);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12),
      child: Column(
        children: [
          _horizontal([
            for (final field in HistorySearchScope.values)
              _facet(
                selected: scope == field,
                height: 28,
                radius: 8,
                padding: 10,
                border: scope == field
                    ? colors.surfaceContainerHighest
                    : colors.outlineVariant,
                fill: scope == field ? colors.surfaceContainerHighest : null,
                onTap: () => onScope(field),
                child: Text(
                  field.label,
                  style: TextStyle(
                    fontSize: 12.5,
                    color: scope == field
                        ? colors.onSurface
                        : colors.onSurfaceVariant,
                  ),
                ),
              ),
          ]),
          const SizedBox(height: 10),
          Container(
            key: const ValueKey('history_tag_search_filters'),
            padding: const EdgeInsets.fromLTRB(10, 5, 6, 5),
            decoration: BoxDecoration(
              color: purple.withValues(alpha: .09),
              borderRadius: BorderRadius.circular(12),
            ),
            child: Row(
              children: [
                Icon(Icons.label_outline, size: 14, color: pale),
                const SizedBox(width: 4),
                Text('标签', style: TextStyle(fontSize: 12, color: pale)),
                const SizedBox(width: 8),
                Expanded(
                  child: catalog.tags.isEmpty
                      ? Text(
                          '暂无可筛选的标签',
                          style: TextStyle(
                            fontSize: 12,
                            color: colors.onSurfaceVariant,
                          ),
                        )
                      : _horizontal([
                          for (final tag in catalog.tags)
                            _facet(
                              key: ValueKey('history_search_tag_${tag.id}'),
                              selected: selectedTags.contains(tag.id),
                              height: 26,
                              radius: 13,
                              padding: 9,
                              border: selectedTags.contains(tag.id)
                                  ? purple
                                  : stroke,
                              fill: selectedTags.contains(tag.id)
                                  ? purple
                                  : null,
                              onTap: () => onTag(tag.id),
                              child: DefaultTextStyle.merge(
                                style: TextStyle(
                                  fontSize: 12,
                                  color: selectedTags.contains(tag.id)
                                      ? onPurple
                                      : pale,
                                ),
                                child: Row(
                                  children: [
                                    Text(tag.name),
                                    const SizedBox(width: 4),
                                    Opacity(
                                      opacity: .7,
                                      child: Text(
                                        '${catalog.activeCounts[tag.id] ?? 0}',
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                        ]),
                ),
                if (onManage != null)
                  InkWell(
                    key: const ValueKey('history_manage_tags'),
                    onTap: onManage,
                    child: Container(
                      height: 26,
                      alignment: Alignment.center,
                      padding: const EdgeInsets.only(left: 8, right: 4),
                      child: Text(
                        '管理',
                        style: TextStyle(fontSize: 12, color: pale),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _horizontal(List<Widget> children) => ScrollConfiguration(
    behavior: const MaterialScrollBehavior().copyWith(scrollbars: false),
    child: SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: Row(spacing: 6, children: children),
    ),
  );

  Widget _facet({
    Key? key,
    required bool selected,
    required double height,
    required double radius,
    required double padding,
    required Color border,
    required Color? fill,
    required VoidCallback onTap,
    required Widget child,
  }) => Semantics(
    key: key,
    selected: selected,
    button: true,
    child: InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(radius),
      child: Container(
        height: height,
        alignment: Alignment.center,
        padding: EdgeInsets.symmetric(horizontal: padding),
        decoration: BoxDecoration(
          color: fill,
          border: Border.all(color: border),
          borderRadius: BorderRadius.circular(radius),
        ),
        child: child,
      ),
    ),
  );
}

class HistorySearchTags extends StatelessWidget {
  const HistorySearchTags({
    super.key,
    required this.tags,
    this.matches = const [],
  });

  final List<HistoryTag> tags;
  final List<HistoryFieldMatch> matches;

  @override
  Widget build(BuildContext context) => Wrap(
    spacing: 6,
    runSpacing: 6,
    children: [
      for (final tag in tags)
        Container(
          height: 18,
          padding: const EdgeInsets.symmetric(horizontal: 6),
          decoration: BoxDecoration(
            border: Border.all(
              color: AppTokens.tagColor(context, AppTokens.tagStroke),
            ),
            borderRadius: BorderRadius.circular(8),
          ),
          child: Text(
            tag.name,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              color: AppTokens.tagColor(context, AppTokens.tagLightPurple),
              fontSize: 10.5,
              height: 16 / 10.5,
            ),
          ),
        ),
      ...HistorySearchMatches.capsules(context, matches),
    ],
  );
}

class HistorySearchMatches extends StatelessWidget {
  const HistorySearchMatches({super.key, required this.matches});

  final List<HistoryFieldMatch> matches;

  static Color amber(BuildContext context) => AppTokens.selectionActionColor(
    context,
    HistorySelectionActionKind.freeSpace,
  );

  static List<Widget> capsules(
    BuildContext context,
    List<HistoryFieldMatch> matches,
  ) {
    final amberColor = amber(context);
    final fg = Theme.of(context).brightness == Brightness.dark
        ? const Color(0xFFF5D38A)
        : amberColor;
    return [
      for (final field in matches.map((match) => match.field).toSet())
        Container(
          height: 18,
          padding: const EdgeInsets.only(left: 5, right: 6),
          decoration: BoxDecoration(
            color: amberColor.withValues(alpha: .14),
            border: Border.all(color: amberColor.withValues(alpha: .45)),
            borderRadius: BorderRadius.circular(9),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.check, size: 10, color: fg),
              const SizedBox(width: 2),
              Text(field.label, style: TextStyle(fontSize: 10.5, color: fg)),
            ],
          ),
        ),
    ];
  }

  @override
  Widget build(BuildContext context) =>
      Wrap(spacing: 4, runSpacing: 4, children: capsules(context, matches));
}

const _excerptEllipsis = '…';

class HistorySearchSummary extends StatelessWidget {
  const HistorySearchSummary({
    super.key,
    required this.caption,
    required this.matches,
    required this.style,
  });

  final String caption;
  final List<HistoryFieldMatch> matches;
  final TextStyle style;

  @override
  Widget build(BuildContext context) {
    final hits = [
      for (final match in matches)
        if (match.captionOffset case final int offset)
          (start: offset + match.start, end: offset + match.end),
    ]..sort((a, b) => a.start.compareTo(b.start));
    if (hits.isEmpty) {
      return historySearchText(
        context,
        caption,
        const [],
        style: style,
        maxLines: 2,
      );
    }
    return LayoutBuilder(
      builder: (context, constraints) {
        final boundaries = <int>[0];
        for (final cluster in caption.characters) {
          boundaries.add(boundaries.last + cluster.length);
        }

        int boundaryAtOrBefore(int offset) {
          var low = 0;
          var high = boundaries.length;
          while (low + 1 < high) {
            final middle = (low + high) ~/ 2;
            if (boundaries[middle] <= offset) {
              low = middle;
            } else {
              high = middle;
            }
          }
          return low;
        }

        final aligned = [
          for (final hit in hits)
            (
              start: boundaries[boundaryAtOrBefore(hit.start)],
              end: boundaries[boundaryAtOrBefore(hit.end - 1) + 1],
            ),
        ];
        final firstIndex = boundaryAtOrBefore(aligned.first.start);
        var index = (firstIndex - 12).clamp(0, firstIndex);
        final painter = TextPainter(
          textDirection: Directionality.of(context),
          textScaler: MediaQuery.textScalerOf(context),
          maxLines: 1,
        );
        try {
          // Keep the first highlighted span on screen even when the 12
          // preceding graphemes include newlines or especially wide glyphs.
          while (index < firstIndex) {
            final start = boundaries[index];
            painter.text = TextSpan(
              text:
                  '${start == 0 ? '' : _excerptEllipsis}${caption.substring(start, aligned.first.end)}',
              style: DefaultTextStyle.of(context).style.merge(style),
            );
            painter.layout(maxWidth: constraints.maxWidth);
            if (!painter.didExceedMaxLines) break;
            index++;
          }
        } finally {
          painter.dispose();
        }
        final start = boundaries[index];
        final excerpt = caption.substring(start);
        return historySearchText(
          context,
          excerpt,
          [
            for (final hit in aligned)
              HistoryFieldMatch(
                HistorySearchField.caption,
                excerpt,
                hit.start - start,
                hit.end - start,
              ),
          ],
          prefix: start == 0 ? '' : _excerptEllipsis,
          style: style,
          maxLines: 2,
        );
      },
    );
  }
}

Widget historySearchText(
  BuildContext context,
  String text,
  Iterable<HistoryFieldMatch> matches, {
  required TextStyle style,
  required int maxLines,
  String prefix = '',
  String suffix = '',
}) {
  final hits = matches.where((match) => match.text == text).toList()
    ..sort((a, b) => a.start.compareTo(b.start));
  final spans = <InlineSpan>[if (prefix.isNotEmpty) TextSpan(text: prefix)];
  final dark = Theme.of(context).brightness == Brightness.dark;
  var offset = 0;
  for (final hit in hits) {
    if (hit.end <= offset) continue;
    if (hit.start > offset) {
      spans.add(TextSpan(text: text.substring(offset, hit.start)));
    }
    final start = hit.start < offset ? offset : hit.start;
    final label = text.substring(start, hit.end);
    spans.add(
      WidgetSpan(
        alignment: PlaceholderAlignment.baseline,
        baseline: TextBaseline.alphabetic,
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: HistorySearchMatches.amber(context).withValues(alpha: .32),
            borderRadius: BorderRadius.circular(3),
          ),
          child: Text(
            label,
            style: style.copyWith(
              color: dark
                  ? const Color(0xFFFFE7B0)
                  : Theme.of(context).colorScheme.onSurface,
            ),
          ),
        ),
      ),
    );
    offset = hit.end;
  }
  spans.add(TextSpan(text: text.substring(offset) + suffix));
  return Text.rich(
    TextSpan(children: spans),
    style: style,
    maxLines: maxLines,
    overflow: TextOverflow.ellipsis,
  );
}
