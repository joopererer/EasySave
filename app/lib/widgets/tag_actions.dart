// Renaming, merging and deleting a tag: the rules and wording shared by the
// tag management page and the 标签 view of the saved page.

import 'package:flutter/material.dart';

import '../services/history_db.dart';
import '../services/history_text_normalization.dart';
import '../theme/app_theme.dart';

const favoriteTagNameTaken = '「收藏」是内置标签，不能改成或合并到这个名字';

/// Why [input] cannot be the name of a tag, or null when it can.
String? tagNameError(String input) {
  final String name;
  try {
    name = normalizeHistoryTagName(input);
  } on ArgumentError {
    return '名称须为 1–20 个字，且不能包含 # 或 @';
  }
  return historyTagKey(name) == historyFavoriteTag
      ? favoriteTagNameTaken
      : null;
}

/// Posts that have [tag] or [target] once both are one tag.
int mergedTagPostCount(
  HistoryTagCatalog catalog,
  HistoryTag tag,
  HistoryTag target,
) {
  final overlap = catalog.byPost.entries
      .where(
        (entry) =>
            entry.value.any((value) => value.id == tag.id) &&
            entry.value.any((value) => value.id == target.id) &&
            catalog.activePostKeys.contains(entry.key),
      )
      .length;
  return (catalog.activeCounts[tag.id] ?? 0) +
      (catalog.activeCounts[target.id] ?? 0) -
      overlap;
}

/// What saving [input] as the new name of [tag] does. [target] is the existing
/// tag of that name, which makes it a merge.
({HistoryTag? target, String hint}) tagRenamePreview(
  HistoryTagCatalog catalog,
  HistoryTag tag,
  String input,
) {
  final key = historyTagKey(input);
  final target = catalog.tags
      .where((other) => other.id != tag.id && other.normalizedName == key)
      .firstOrNull;
  if (key == historyFavoriteTag) {
    return (target: target, hint: favoriteTagNameTaken);
  }
  if (target == null) {
    final count = catalog.activeCounts[tag.id] ?? 0;
    return (target: null, hint: '修改后会更新 $count 个帖子');
  }
  final total = mergedTagPostCount(catalog, tag, target);
  return (target: target, hint: '「${target.name}」已存在，保存后两个标签会合并（共 $total 个帖子）');
}

Future<bool> _confirm(
  BuildContext context, {
  required String title,
  required String message,
  required String action,
}) async =>
    await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(title),
        content: Text(message),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(action),
          ),
        ],
      ),
    ) ??
    false;

Future<bool> confirmTagDelete(BuildContext context, HistoryTag tag) => _confirm(
  context,
  title: '删除标签',
  message: '删除「${tag.name}」，并从所有帖子中移除该标签？',
  action: '删除',
);

/// Runs [change] and says so when it failed.
Future<bool> changeTags(
  BuildContext context,
  HistoryDb db,
  Future<void> Function(HistoryDb) change,
) async {
  try {
    await change(db);
    return true;
  } catch (_) {
    if (context.mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('标签更新失败，请重试')));
    }
    return false;
  }
}

enum _TagAction { rename, merge, delete }

/// The menu of a tag card. The built-in tag cannot be edited.
Future<void> showTagActions(
  BuildContext context,
  HistoryDb db,
  HistoryTagCatalog catalog,
  HistoryTag tag,
) async {
  if (tag.isFavorite) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(const SnackBar(content: Text('内置标签，不能编辑')));
    return;
  }
  final targets = [
    for (final other in catalog.tags)
      if (other.id != tag.id && !other.isFavorite) other,
  ];
  final action = await showModalBottomSheet<_TagAction>(
    context: context,
    useSafeArea: true,
    builder: (context) => Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        ListTile(
          title: Text(
            tag.name,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontWeight: FontWeight.w600),
          ),
        ),
        ListTile(
          key: const ValueKey('tag_action_rename'),
          leading: const Icon(Icons.edit_outlined),
          title: const Text('改名'),
          onTap: () => Navigator.pop(context, _TagAction.rename),
        ),
        ListTile(
          key: const ValueKey('tag_action_merge'),
          leading: const Icon(Icons.merge),
          title: const Text('合并到…'),
          enabled: targets.isNotEmpty,
          onTap: () => Navigator.pop(context, _TagAction.merge),
        ),
        ListTile(
          key: const ValueKey('tag_action_delete'),
          leading: const Icon(Icons.delete_outline),
          title: const Text('删除'),
          onTap: () => Navigator.pop(context, _TagAction.delete),
        ),
      ],
    ),
  );
  if (action == null || !context.mounted) return;
  switch (action) {
    case _TagAction.rename:
      final result = await showDialog<({String name, bool merge})>(
        context: context,
        builder: (_) => _RenameTagDialog(catalog: catalog, tag: tag),
      );
      if (result == null || !context.mounted) return;
      await changeTags(
        context,
        db,
        (db) => db.renameHistoryTag(tag.id, result.name, merge: result.merge),
      );
    case _TagAction.merge:
      final target = await _pickMergeTarget(context, catalog, targets);
      if (target == null || !context.mounted) return;
      final confirmed = await _confirm(
        context,
        title: '合并标签',
        message:
            '把「${tag.name}」合并到「${target.name}」？'
            '合并后共 ${mergedTagPostCount(catalog, tag, target)} 个帖子。',
        action: '合并',
      );
      if (!confirmed || !context.mounted) return;
      await changeTags(
        context,
        db,
        (db) => db.renameHistoryTag(tag.id, target.name, merge: true),
      );
    case _TagAction.delete:
      if (!await confirmTagDelete(context, tag) || !context.mounted) return;
      await changeTags(context, db, (db) => db.deleteHistoryTag(tag.id));
  }
}

Future<HistoryTag?> _pickMergeTarget(
  BuildContext context,
  HistoryTagCatalog catalog,
  List<HistoryTag> targets,
) => showDialog<HistoryTag>(
  context: context,
  builder: (context) => SimpleDialog(
    title: const Text('合并到'),
    children: [
      for (final target in targets)
        SimpleDialogOption(
          key: ValueKey('tag_merge_target_${target.id}'),
          onPressed: () => Navigator.pop(context, target),
          child: Row(
            spacing: 12,
            children: [
              Expanded(
                child: Text(
                  target.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              Text(
                '${catalog.activeCounts[target.id] ?? 0} 个帖子',
                style: const TextStyle(
                  fontSize: 12,
                  color: AppTokens.textSecondary,
                ),
              ),
            ],
          ),
        ),
    ],
  ),
);

class _RenameTagDialog extends StatefulWidget {
  const _RenameTagDialog({required this.catalog, required this.tag});

  final HistoryTagCatalog catalog;
  final HistoryTag tag;

  @override
  State<_RenameTagDialog> createState() => _RenameTagDialogState();
}

class _RenameTagDialogState extends State<_RenameTagDialog> {
  late final _name = TextEditingController(text: widget.tag.name);
  String? _error;

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  void _save(HistoryTag? target) {
    final error = tagNameError(_name.text);
    if (error != null) {
      setState(() => _error = error);
      return;
    }
    Navigator.pop(context, (name: _name.text, merge: target != null));
  }

  @override
  Widget build(BuildContext context) {
    final preview = tagRenamePreview(widget.catalog, widget.tag, _name.text);
    return AlertDialog(
      title: const Text('改名'),
      content: TextField(
        key: const ValueKey('tag_rename_input'),
        controller: _name,
        autofocus: true,
        onChanged: (_) => setState(() => _error = null),
        onSubmitted: (_) => _save(preview.target),
        decoration: InputDecoration(
          hintText: '新名字',
          helperText: preview.hint,
          helperMaxLines: 3,
          errorText: _error,
          errorMaxLines: 3,
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: () => _save(preview.target),
          child: Text(preview.target == null ? '保存' : '合并'),
        ),
      ],
    );
  }
}
