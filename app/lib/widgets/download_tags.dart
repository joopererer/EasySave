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
    final names = <Object, String>{
      for (final t in catalog.tags) t.id: t.name,
      for (final name in choices.whereType<String>()) name: name,
    };
    final recent = <Object>{
      ...catalog.tags
          .where((t) => (t.lastUsedAt ?? 0) > 0)
          .take(5)
          .map((t) => t.id),
      ...choices,
    };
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
      final options = {...names};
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
                  recent.isEmpty ? '标签' : '最近使用的标签',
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
                  names.isEmpty
                      ? '新建标签'
                      : choices.isEmpty
                      ? '全部标签'
                      : '已选 ${choices.length} · 全部标签',
                ),
              ),
            ],
          ),
          if (recent.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(bottom: 14),
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  spacing: 8,
                  children: [
                    for (final id in recent)
                      if (names.containsKey(id)) chip(id, choices, onChanged),
                  ],
                ),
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
