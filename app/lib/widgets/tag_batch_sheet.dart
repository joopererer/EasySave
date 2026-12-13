import 'package:flutter/material.dart';

import '../models/history_selection_model.dart';
import '../services/history_db.dart';
import '../services/history_text_normalization.dart';
import '../theme/app_theme.dart';

class TagBatchSheet extends StatefulWidget {
  const TagBatchSheet({
    super.key,
    required this.posts,
    required this.database,
    required this.catalog,
  });

  final List<HistoryRecord> posts;
  final HistoryDb database;
  final HistoryTagCatalog catalog;

  static Future<void> show(
    BuildContext context,
    Iterable<HistoryRecord> records,
  ) async {
    final posts = {for (final record in records) record.postKey: record};
    if (posts.isEmpty) return;
    final messenger = ScaffoldMessenger.of(context);
    try {
      final db = await HistoryDb.instance();
      final catalog = await db.readTagCatalog();
      if (!context.mounted) return;
      final updated = await showModalBottomSheet<int>(
        context: context,
        isScrollControlled: true,
        useSafeArea: true,
        enableDrag: false,
        builder: (_) => TagBatchSheet(
          posts: posts.values.toList(),
          database: db,
          catalog: catalog,
        ),
      );
      if (updated != null && messenger.mounted) {
        messenger.showSnackBar(SnackBar(content: Text('已更新 $updated 个帖子的标签')));
      }
    } catch (_) {
      if (messenger.mounted) {
        messenger.showSnackBar(const SnackBar(content: Text('无法读取标签，请重试')));
      }
    }
  }

  @override
  State<TagBatchSheet> createState() => _TagBatchSheetState();
}

class _TagBatchSheetState extends State<TagBatchSheet> {
  final _input = TextEditingController();
  final _drafts = <HistoryTag>[];
  final _edits = <int, bool>{};
  var _saving = false;
  String? _saveError;
  Set<String> _transactionLimit = const {};

  late final _initial = {
    for (final post in widget.posts)
      post.postKey: {
        for (final tag
            in widget.catalog.byPost[post.postKey] ?? const <HistoryTag>[])
          tag.id,
      },
  };

  int get _total => widget.posts.length;

  int _count(int id) => switch (_edits[id]) {
    true => _total,
    false => 0,
    null => _initial.values.where((tags) => tags.contains(id)).length,
  };

  Set<String> _overLimit() => {
    ..._transactionLimit,
    for (final entry in _initial.entries)
      if (_projectedCount(entry.value) > historyTagLimit) entry.key,
  };

  int _projectedCount(Set<int> current) {
    var count = current.length;
    for (final entry in _edits.entries) {
      final hadTag = current.contains(entry.key);
      if (entry.value && !hadTag) count++;
      if (!entry.value && hadTag) count--;
    }
    return count;
  }

  void _edit(int id, bool add) {
    _edits[id] = add;
    _saveError = null;
    _transactionLimit = const {};
  }

  void _createDraft(String name) {
    final tag = HistoryTag(
      id: -_drafts.length - 1,
      name: name,
      normalizedName: historyTagKey(name),
    );
    setState(() {
      _drafts.add(tag);
      _edit(tag.id, true);
      _input.clear();
    });
  }

  Future<void> _save() async {
    if (_saving || _overLimit().isNotEmpty) return;
    setState(() {
      _saving = true;
      _saveError = null;
    });
    try {
      final count = await widget.database.applyHistoryTagEdits(
        _initial.keys.toSet(),
        addIds: {
          for (final edit in _edits.entries)
            if (edit.key > 0 && edit.value) edit.key,
        },
        removeIds: {
          for (final edit in _edits.entries)
            if (edit.key > 0 && !edit.value) edit.key,
        },
        newNames: [
          for (final tag in _drafts)
            if (_edits[tag.id] == true) tag.name,
        ],
      );
      if (mounted) Navigator.of(context).pop(count);
    } on HistoryTagLimitException catch (error) {
      if (mounted) setState(() => _transactionLimit = error.postKeys);
    } catch (_) {
      if (mounted) setState(() => _saveError = '无法保存标签，请重试');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  void dispose() {
    _input.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final input = _input.text;
    final query = historyTagKey(input);
    final tags = [...widget.catalog.tags, ..._drafts];
    final exists = tags.any((tag) => tag.normalizedName == query);
    String? newName;
    String? nameError;
    if (query.isNotEmpty && !exists) {
      try {
        newName = normalizeHistoryTagName(input);
      } on ArgumentError {
        nameError = '名称须为 1–20 个字，且不能包含 # 或 @';
      }
    }
    final overLimit = _overLimit();
    final purple = AppTokens.selectionActionColor(
      context,
      HistorySelectionActionKind.tag,
    );
    final theme = Theme.of(context);
    final newTag = newName;
    return PopScope(
      canPop: !_saving,
      child: Padding(
        padding: EdgeInsets.only(
          bottom: MediaQuery.viewInsetsOf(context).bottom,
        ),
        child: SafeArea(
          top: false,
          minimum: const EdgeInsets.fromLTRB(20, 20, 20, 12),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text('给 $_total 个帖子打标签', style: theme.textTheme.titleLarge),
              const SizedBox(height: 12),
              TextField(
                key: const ValueKey('tag_batch_input'),
                controller: _input,
                enabled: !_saving,
                onChanged: (_) => setState(() {}),
                onSubmitted: (_) {
                  if (newTag != null) _createDraft(newTag);
                },
                decoration: InputDecoration(
                  hintText: '搜索或新建标签',
                  prefixIcon: const Icon(Icons.search),
                  errorText: nameError,
                ),
              ),
              Flexible(
                child: ListView(
                  primary: false,
                  shrinkWrap: true,
                  children: [
                    if (newTag != null)
                      ListTile(
                        leading: const Icon(Icons.add),
                        title: Text('新建「$newTag」'),
                        onTap: _saving ? null : () => _createDraft(newTag),
                      ),
                    for (final tag in tags)
                      if (tag.normalizedName.contains(query))
                        _tagRow(tag, purple),
                  ],
                ),
              ),
              if (overLimit.isNotEmpty) ...[
                Text(
                  '以下帖子将超过 $historyTagLimit 个标签',
                  style: TextStyle(color: theme.colorScheme.error),
                ),
                ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 84),
                  child: ListView(
                    primary: false,
                    shrinkWrap: true,
                    children: [
                      for (final post in widget.posts)
                        if (overLimit.contains(post.postKey))
                          Text(
                            post.title?.trim().isNotEmpty == true
                                ? post.title!
                                : post.postId,
                          ),
                    ],
                  ),
                ),
              ],
              if (_saveError != null)
                Text(
                  _saveError!,
                  style: TextStyle(color: theme.colorScheme.error),
                ),
              const SizedBox(height: 8),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  TextButton(
                    onPressed: _saving ? null : () => Navigator.pop(context),
                    child: const Text('取消'),
                  ),
                  const SizedBox(width: 8),
                  FilledButton(
                    onPressed: _saving || overLimit.isNotEmpty ? null : _save,
                    child: const Text('完成'),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _tagRow(HistoryTag tag, Color purple) {
    final count = _count(tag.id);
    final all = count == _total;
    final mixed = count > 0 && !all;
    final state = all
        ? '全部有'
        : mixed
        ? '部分有，$count/$_total'
        : '都没有';
    return Semantics(
      key: ValueKey('tag_batch_${tag.id}'),
      label: '${tag.name}，$state',
      checked: all,
      mixed: mixed,
      onTap: _saving ? null : () => setState(() => _edit(tag.id, !all)),
      excludeSemantics: true,
      child: ListTile(
        title: Text(tag.name),
        trailing: mixed
            ? CustomPaint(
                painter: _DashedTagBorder(purple),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 3,
                  ),
                  child: Text(
                    '$count/$_total',
                    style: TextStyle(color: purple),
                  ),
                ),
              )
            : all
            ? CircleAvatar(
                radius: 12,
                backgroundColor: purple,
                child: Icon(
                  Icons.check,
                  size: 16,
                  color: Theme.of(context).colorScheme.surface,
                ),
              )
            : Icon(
                Icons.radio_button_unchecked,
                color: Theme.of(context).colorScheme.outline,
              ),
        onTap: _saving ? null : () => setState(() => _edit(tag.id, !all)),
      ),
    );
  }
}

class _DashedTagBorder extends CustomPainter {
  const _DashedTagBorder(this.color);

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final path = Path()
      ..addRRect(
        RRect.fromRectAndRadius(
          (Offset.zero & size).deflate(1),
          const Radius.circular(10),
        ),
      );
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.5;
    final metric = path.computeMetrics().single;
    for (var start = 0.0; start < metric.length; start += 6) {
      canvas.drawPath(metric.extractPath(start, start + 3), paint);
    }
  }

  @override
  bool shouldRepaint(_DashedTagBorder oldDelegate) =>
      oldDelegate.color != color;
}
