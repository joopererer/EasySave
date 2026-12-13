import 'package:flutter/material.dart';

import '../models/history_selection_model.dart';
import '../services/history_db.dart';
import '../services/history_text_normalization.dart';
import '../theme/app_theme.dart';

class TagManagementPage extends StatefulWidget {
  const TagManagementPage({super.key, this.database});

  final HistoryDb? database;

  static Future<void> open(BuildContext context) => Navigator.of(
    context,
  ).push(MaterialPageRoute<void>(builder: (_) => const TagManagementPage()));

  @override
  State<TagManagementPage> createState() => _TagManagementPageState();
}

class _TagManagementPageState extends State<TagManagementPage> {
  late final _database = widget.database == null
      ? HistoryDb.instance()
      : Future.value(widget.database!);
  late var _catalog = _readCatalog();
  var _busy = false;

  Future<HistoryTagCatalog> _readCatalog() async =>
      (await _database).readTagCatalog();

  Future<void> _rename(HistoryTag tag, HistoryTagCatalog catalog) async {
    final name = await showDialog<String>(
      context: context,
      builder: (_) => _RenameTagDialog(name: tag.name),
    );
    if (!mounted || name == null) return;
    final key = historyTagKey(name);
    final target = catalog.tags
        .where((other) => other.normalizedName == key && other.id != tag.id)
        .firstOrNull;
    if (target != null) {
      final confirmed = await _confirm(
        title: '合并标签',
        message: '标签「${target.name}」已存在。将「${tag.name}」合并到该标签？',
        action: '合并',
      );
      if (!mounted || !confirmed) return;
    }
    await _modify(
      (db) => db.renameHistoryTag(tag.id, name, merge: target != null),
    );
  }

  Future<void> _delete(HistoryTag tag) async {
    final confirmed = await _confirm(
      title: '删除标签',
      message: '删除「${tag.name}」，并从所有帖子中移除该标签？',
      action: '删除',
    );
    if (!mounted || !confirmed) return;
    await _modify((db) => db.deleteHistoryTag(tag.id));
  }

  Future<bool> _confirm({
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

  Future<void> _modify(Future<void> Function(HistoryDb) change) async {
    setState(() => _busy = true);
    try {
      await change(await _database);
      if (mounted) setState(() => _catalog = _readCatalog());
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('标签更新失败，请重试')));
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('标签管理')),
    body: FutureBuilder<HistoryTagCatalog>(
      future: _catalog,
      builder: (context, snapshot) {
        if (snapshot.hasError) {
          return Center(
            child: TextButton(
              onPressed: () => setState(() => _catalog = _readCatalog()),
              child: const Text('读取失败，重试'),
            ),
          );
        }
        final catalog = snapshot.data;
        if (catalog == null) {
          return const Center(child: CircularProgressIndicator());
        }
        if (catalog.tags.isEmpty) return const Center(child: Text('暂无标签'));
        return ListView.builder(
          itemCount: catalog.tags.length,
          itemBuilder: (context, index) {
            final tag = catalog.tags[index];
            return ListTile(
              key: ValueKey('managed_tag_${tag.id}'),
              leading: Icon(
                Icons.label_outline,
                color: AppTokens.selectionActionColor(
                  context,
                  HistorySelectionActionKind.tag,
                ),
              ),
              title: Text(tag.name),
              subtitle: Text('${catalog.activeCounts[tag.id] ?? 0} 个帖子'),
              trailing: PopupMenuButton<String>(
                tooltip: '管理「${tag.name}」',
                enabled: !_busy,
                onSelected: (action) async {
                  if (action == 'rename') {
                    await _rename(tag, catalog);
                  } else {
                    await _delete(tag);
                  }
                },
                itemBuilder: (_) => const [
                  PopupMenuItem(value: 'rename', child: Text('重命名')),
                  PopupMenuItem(value: 'delete', child: Text('删除')),
                ],
              ),
            );
          },
        );
      },
    ),
  );
}

class _RenameTagDialog extends StatefulWidget {
  const _RenameTagDialog({required this.name});

  final String name;

  @override
  State<_RenameTagDialog> createState() => _RenameTagDialogState();
}

class _RenameTagDialogState extends State<_RenameTagDialog> {
  late final _input = TextEditingController(text: widget.name);
  String? _error;

  void _submit() {
    try {
      Navigator.pop(context, normalizeHistoryTagName(_input.text));
    } on ArgumentError {
      setState(() => _error = '名称须为 1–20 个字，且不能包含 # 或 @');
    }
  }

  @override
  void dispose() {
    _input.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('重命名标签'),
    content: TextField(
      key: const ValueKey('rename_history_tag_input'),
      controller: _input,
      autofocus: true,
      decoration: InputDecoration(labelText: '名称', errorText: _error),
      onChanged: (_) {
        if (_error != null) setState(() => _error = null);
      },
      onSubmitted: (_) => _submit(),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('取消'),
      ),
      FilledButton(onPressed: _submit, child: const Text('保存')),
    ],
  );
}
