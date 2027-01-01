import 'package:flutter/material.dart';

import '../services/download_manager.dart';
import '../services/history_db.dart';
import '../services/history_text_normalization.dart';
import '../theme/app_theme.dart';
import 'shared.dart';
import 'tag_capsule.dart';
import 'tag_input.dart';

class DownloadConfirmation extends StatelessWidget {
  const DownloadConfirmation({
    super.key,
    required this.catalog,
    required this.postKey,
    required this.choices,
    required this.onChanged,
    required this.count,
    required this.saving,
    required this.onSave,
  });
  final HistoryTagCatalog catalog;
  final String postKey;
  final List<Object> choices;
  final ValueChanged<List<Object>> onChanged;
  final int count;
  final bool saving;
  final VoidCallback? onSave;

  @override
  Widget build(BuildContext context) {
    final existing = {
      for (final t in catalog.byPost[postKey] ?? <HistoryTag>[]) t.id,
    };
    // Offered before any post has it: the name creates the tag.
    final favorite =
        catalog.tags.where((t) => t.isFavorite).firstOrNull?.id ??
        historyFavoriteTag;
    final names = <Object, String>{
      favorite: historyFavoriteTag,
      for (final t in catalog.tags) t.id: t.name,
      for (final name in choices.whereType<String>()) name: name,
    };
    final used = <Object>{
      ...catalog.tags
          .where((t) => !t.isFavorite && (t.lastUsedAt ?? 0) > 0)
          .take(5)
          .map((t) => t.id),
      ...choices,
    };
    final recent = <Object>{favorite, ...used};
    Widget chip(
      Object id,
      List<Object> selection,
      ValueChanged<List<Object>> update,
    ) {
      final linked = existing.contains(id);
      final checked = linked || selection.contains(id);
      return Semantics(
        checked: checked,
        child: TagCapsule(
          name: id is String ? id : names[id]!,
          star: id == favorite,
          all: checked,
          count: checked ? 1 : 0,
          toggle: linked || saving
              ? null
              : () {
                  final next = [...selection];
                  if (!next.remove(id)) next.add(id);
                  update(next);
                },
        ),
      );
    }

    Future<void> expand() async {
      final draft = [...choices];
      final selected = {...existing, ...draft};
      final options = {
        for (final id in _selectedFirst(names.keys, selected, favorite))
          id: names[id]!,
      };
      var input = '';
      final result = await showModalBottomSheet<List<Object>>(
        context: context,
        isScrollControlled: true,
        useSafeArea: true,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
        ),
        builder: (context) => StatefulBuilder(
          builder: (context, refresh) {
            String? valid;
            try {
              valid = normalizeHistoryTagName(input);
            } on ArgumentError {
              valid = null;
            }
            final name = valid;
            final query = historyTagKey(input);
            final match = options.entries
                .where((e) => historyTagKey(e.value) == query)
                .firstOrNull;
            final create = name != null && match == null;
            final invalid = query.isNotEmpty && name == null;
            void submit() {
              if (invalid) return;
              final id = match?.key ?? name;
              if (id != null && !existing.contains(id) && !draft.contains(id)) {
                draft.add(id);
              }
              Navigator.pop(context, draft);
            }

            return Padding(
              padding: EdgeInsets.fromLTRB(
                16,
                10,
                16,
                20 + MediaQuery.viewInsetsOf(context).bottom,
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: 14,
                children: [
                  Center(
                    child: Container(
                      width: 40,
                      height: 4,
                      decoration: BoxDecoration(
                        color: Theme.of(context).colorScheme.outlineVariant,
                        borderRadius: BorderRadius.circular(2),
                      ),
                    ),
                  ),
                  const Text(
                    '下载时添加标签',
                    style: TextStyle(fontSize: 17, fontWeight: FontWeight.w600),
                  ),
                  TagInput(
                    field: TextFormField(
                      style: const TextStyle(fontSize: 14),
                      textAlignVertical: TextAlignVertical.center,
                      onFieldSubmitted: (_) => submit(),
                      decoration: TagInput.decoration,
                      onChanged: (v) => refresh(() => input = v),
                    ),
                  ),
                  if (invalid)
                    Text(
                      '请输入 1–20 个字符，不含 # 和 @',
                      style: TextStyle(
                        color: Theme.of(context).colorScheme.error,
                      ),
                    ),
                  Flexible(
                    child: SingleChildScrollView(
                      child: Wrap(
                        alignment: WrapAlignment.start,
                        textDirection: TextDirection.ltr,
                        spacing: 8,
                        runSpacing: 8,
                        children: [
                          for (final entry in options.entries)
                            if (historyTagKey(entry.value).contains(query))
                              chip(
                                entry.key,
                                draft,
                                (v) => refresh(
                                  () => draft
                                    ..clear()
                                    ..addAll(v),
                                ),
                              ),
                        ],
                      ),
                    ),
                  ),
                  const Text('下载成功后添加，已有标签会保留', style: TextStyle(fontSize: 12)),
                  Row(
                    spacing: 10,
                    children: [
                      Expanded(
                        child: OutlinedButton(
                          style: OutlinedButton.styleFrom(
                            foregroundColor: Theme.of(
                              context,
                            ).colorScheme.onSurface,
                          ),
                          onPressed: () => Navigator.pop(context),
                          child: const Text('取消'),
                        ),
                      ),
                      Expanded(
                        child: FilledButton(
                          onPressed: invalid ? null : submit,
                          child: Text(create ? '新建' : '完成'),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            );
          },
        ),
      );
      if (result != null && context.mounted) onChanged(result);
    }

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  used.isEmpty ? '标签' : '最近使用的标签',
                  style: const TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              TextButton(
                onPressed: saving ? null : expand,
                style: TextButton.styleFrom(
                  foregroundColor: AppTokens.tagColor(
                    context,
                    AppTokens.tagPurple,
                  ),
                ),
                child: Text(
                  names.length == 1 && choices.isEmpty
                      ? '新建标签'
                      : choices.isEmpty
                      ? '全部标签'
                      : '已选 ${choices.length} · 全部标签',
                ),
              ),
            ],
          ),
          Padding(
              padding: const EdgeInsets.only(bottom: 14),
              child: _RecentStrip(
                key: ValueKey(postKey),
                first: favorite,
                ids: recent.where(names.containsKey).toList(),
                selected: {...existing, ...choices},
                chip: (id) => chip(id, choices, onChanged),
              ),
            ),
          GradientButton(
            height: 48,
            label: saving ? '处理中…' : '保存到相册（$count）',
            onPressed: onSave,
          ),
        ],
      ),
    );
  }
}

class DownloadTagNotice extends StatelessWidget {
  const DownloadTagNotice(this.batch, {super.key});
  final DownloadBatch batch;
  @override
  Widget build(BuildContext context) {
    final text = batch.tagNotice;
    if (text == null) return const SizedBox.shrink();
    return Wrap(
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        Text(
          text,
          style: TextStyle(
            fontSize: 12,
            color: Theme.of(context).colorScheme.error,
          ),
        ),
        if (batch.tagWriteFailed)
          TextButton(
            onPressed: batch.isTerminal
                ? () => DownloadManager.instance.retryTags(batch)
                : null,
            child: const Text('重试添加'),
          ),
      ],
    );
  }
}

List<Object> _selectedFirst(
  Iterable<Object> ids,
  Set<Object> selected,
  Object first,
) => [
  ...ids.where((id) => id == first),
  ...ids.where((id) => id != first && selected.contains(id)),
  ...ids.where((id) => id != first && !selected.contains(id)),
];

class _RecentStrip extends StatefulWidget {
  const _RecentStrip({
    super.key,
    required this.ids,
    required this.first,
    required this.selected,
    required this.chip,
  });
  final List<Object> ids;
  final Object first;
  final Set<Object> selected;
  final Widget Function(Object) chip;
  @override
  State<_RecentStrip> createState() => _RecentStripState();
}

class _RecentStripState extends State<_RecentStrip> {
  late final order = _selectedFirst(
    widget.ids,
    widget.selected,
    widget.first,
  );
  bool left = false, right = false;
  @override
  void didUpdateWidget(_RecentStrip oldWidget) {
    super.didUpdateWidget(oldWidget);
    // Keep existing targets stationary when a selection changes.
    order.removeWhere((id) => !widget.ids.contains(id));
    order.addAll(widget.ids.where((id) => !order.contains(id)));
  }

  bool _update(ScrollMetrics metrics) {
    final before = metrics.extentBefore > 0, after = metrics.extentAfter > 0;
    if (left != before || right != after) {
      setState(() {
        left = before;
        right = after;
      });
    }
    return false;
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final color = theme.scaffoldBackgroundColor;
    final dark = theme.brightness == Brightness.dark;
    Widget outlined(IconData icon) => SizedBox.square(
      dimension: 24,
      child: Stack(
        alignment: Alignment.center,
        children: [
          ExcludeSemantics(
            child: RichText(
              text: TextSpan(
                text: String.fromCharCode(icon.codePoint),
                style: TextStyle(
                  fontFamily: icon.fontFamily,
                  fontSize: 18,
                  height: 1,
                  foreground: Paint()
                    ..color = dark ? Colors.black : Colors.white
                    ..style = PaintingStyle.stroke
                    ..strokeJoin = StrokeJoin.round
                    // The filled glyph covers the inner half of the stroke.
                    ..strokeWidth = 2,
                ),
              ),
            ),
          ),
          Icon(icon, color: dark ? Colors.white : Colors.black, size: 18),
        ],
      ),
    );
    Widget hint(bool start) => Positioned(
      left: start ? 0 : null,
      right: start ? null : 0,
      top: 0,
      bottom: 0,
      child: IgnorePointer(
        child: Container(
          width: 30,
          alignment: start ? Alignment.centerLeft : Alignment.centerRight,
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: start ? Alignment.centerLeft : Alignment.centerRight,
              end: start ? Alignment.centerRight : Alignment.centerLeft,
              colors: [color, color.withValues(alpha: 0)],
            ),
          ),
          child: outlined(start ? Icons.chevron_left : Icons.chevron_right),
        ),
      ),
    );
    return NotificationListener<ScrollMetricsNotification>(
      onNotification: (n) => _update(n.metrics),
      child: NotificationListener<ScrollUpdateNotification>(
        onNotification: (n) => _update(n.metrics),
        child: Stack(
          children: [
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(spacing: 8, children: order.map(widget.chip).toList()),
            ),
            if (left) hint(true),
            if (right) hint(false),
          ],
        ),
      ),
    );
  }
}
