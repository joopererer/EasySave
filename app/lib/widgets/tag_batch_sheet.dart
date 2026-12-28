import 'package:flutter/material.dart';

import '../services/history_db.dart';
import '../services/history_text_normalization.dart';
import 'tag_input.dart';
import 'tag_capsule.dart';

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
        showDragHandle: false,
        barrierColor: Colors.black.withValues(alpha: .5),
        backgroundColor: Theme.of(context).cardColor,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
        ),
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
  final _edits = <int, bool>{};
  var _saving = false;

  /// 收藏 was chosen before any post had it; saving creates the tag.
  var _newFavorite = false;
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

  Set<String> _overLimit(Map<int, bool> edits, int creating) => {
    ..._transactionLimit,
    for (final entry in _initial.entries)
      if (_projectedCount(entry.value, edits) + creating >
          historyTagLimit)
        entry.key,
  };

  int _projectedCount(Set<int> current, Map<int, bool> edits) {
    var count = current.length;
    for (final entry in edits.entries) {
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

  Future<void> _save(Map<int, bool> edits, Set<String> newNames) async {
    if (_saving) return;
    setState(() {
      _saving = true;
      _saveError = null;
    });
    try {
      final count = await widget.database.applyHistoryTagEdits(
        _initial.keys.toSet(),
        addIds: {
          for (final edit in edits.entries)
            if (edit.key > 0 && edit.value) edit.key,
        },
        removeIds: {
          for (final edit in edits.entries)
            if (edit.key > 0 && !edit.value) edit.key,
        },
        newNames: newNames,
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
    final tags = widget.catalog.tags;
    final match = tags.where((tag) => tag.normalizedName == query).firstOrNull;
    String? newName;
    String? nameError;
    if (query.isNotEmpty && match == null) {
      try {
        newName = normalizeHistoryTagName(input);
      } on ArgumentError {
        nameError = '名称须为 1–20 个字，且不能包含 # 或 @';
      }
    }
    final edits = {..._edits, if (match != null) match.id: true};
    final newNames = {?newName, if (_newFavorite) historyFavoriteTag};
    final overLimit = _overLimit(edits, newNames.length);
    final submit = _saving || nameError != null || overLimit.isNotEmpty
        ? null
        : () => _save(edits, newNames);
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final textSecondary = colors.onSurfaceVariant;
    return PopScope(
      canPop: !_saving,
      child: Padding(
        padding: EdgeInsets.only(
          bottom: MediaQuery.viewInsetsOf(context).bottom,
        ),
        child: SafeArea(
          top: false,
          minimum: const EdgeInsets.fromLTRB(16, 10, 16, 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Center(
                child: Container(
                  width: 40,
                  height: 4,
                  decoration: BoxDecoration(
                    color: colors.outline,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
              ),
              const SizedBox(height: 14),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Flexible(
                    child: Text(
                      '给 $_total 个帖子打标签',
                      style: const TextStyle(
                        fontSize: 17,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Text(
                    '点一下切换',
                    style: TextStyle(fontSize: 12, color: textSecondary),
                  ),
                ],
              ),
              const SizedBox(height: 14),
              TagInput(
                field: TextField(
                  key: const ValueKey('tag_batch_input'),
                  controller: _input,
                  enabled: !_saving,
                  style: const TextStyle(fontSize: 14),
                  textAlignVertical: TextAlignVertical.center,
                  onChanged: (_) => setState(() {
                    _transactionLimit = const {};
                  }),
                  onSubmitted: (_) => submit?.call(),
                  decoration: TagInput.decoration,
                ),
              ),
              if (nameError != null)
                Text(
                  nameError,
                  style: TextStyle(fontSize: 12, color: colors.error),
                ),
              const SizedBox(height: 14),
              Flexible(
                child: SingleChildScrollView(
                  child: Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      if (!tags.any((tag) => tag.isFavorite) &&
                          historyFavoriteTag.contains(query))
                        _buildNewFavorite(),
                      for (final tag in tags)
                        if (tag.normalizedName.contains(query))
                          _buildTagCapsule(tag),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 14),
              DefaultTextStyle.merge(
                style: TextStyle(
                  fontSize: 12,
                  height: 1.6,
                  color: textSecondary,
                ),
                child: Wrap(
                  spacing: 12,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Text('实心 '),
                          Icon(Icons.check, size: 12, color: textSecondary),
                          const Text(' = 全部都有'),
                        ],
                      ),
                    ),
                    const FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Text('紫框 2/3 = 部分有（不动则保持）'),
                    ),
                    const FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Text('虚线 = 都没有'),
                    ),
                  ],
                ),
              ),
              if (overLimit.isNotEmpty) ...[
                const SizedBox(height: 8),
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
              const SizedBox(height: 14),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton(
                      style: OutlinedButton.styleFrom(
                        minimumSize: const Size(0, 44),
                        foregroundColor: colors.onSurface,
                        textStyle: theme.textTheme.labelLarge?.copyWith(
                          fontSize: 15,
                        ),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                      onPressed: _saving ? null : () => Navigator.pop(context),
                      child: const Text('取消'),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: FilledButton(
                      style: FilledButton.styleFrom(
                        minimumSize: const Size(0, 44),
                        textStyle: theme.textTheme.labelLarge?.copyWith(
                          fontSize: 15,
                          fontWeight: FontWeight.w600,
                        ),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                      onPressed: submit,
                      child: Text(newName == null ? '完成' : '新建'),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildNewFavorite() {
    final toggle = _saving
        ? null
        : () => setState(() {
            _newFavorite = !_newFavorite;
            _saveError = null;
            _transactionLimit = const {};
          });
    return Semantics(
      key: const ValueKey('tag_batch_favorite'),
      label: '$historyFavoriteTag，${_newFavorite ? '全部有' : '都没有'}',
      checked: _newFavorite,
      onTap: toggle,
      excludeSemantics: true,
      child: TagCapsule(
        name: historyFavoriteTag,
        star: true,
        all: _newFavorite,
        count: _newFavorite ? _total : 0,
        total: _total,
        toggle: toggle,
      ),
    );
  }

  Widget _buildTagCapsule(HistoryTag tag) {
    final count = _count(tag.id);
    final all = count == _total;
    final mixed = count > 0 && !all;
    final state = all
        ? '全部有'
        : mixed
        ? '部分有，$count/$_total'
        : '都没有';
    final toggle = _saving ? null : () => setState(() => _edit(tag.id, !all));
    return Semantics(
      key: ValueKey('tag_batch_${tag.id}'),
      label: '${tag.name}，$state',
      checked: all,
      mixed: mixed,
      onTap: toggle,
      excludeSemantics: true,
      child: TagCapsule(
        name: tag.name,
        star: tag.isFavorite,
        all: all,
        mixed: mixed,
        count: count,
        total: _total,
        toggle: toggle,
      ),
    );
  }
}
