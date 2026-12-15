import 'package:flutter/material.dart';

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
    final purple = AppTokens.tagColor(context, AppTokens.tagPurple);
    final tagOnSolid = AppTokens.tagColor(context, AppTokens.tagOnSolid);
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final textSecondary = colors.onSurfaceVariant;
    final newTag = newName;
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
              Container(
                height: 42,
                padding: const EdgeInsets.only(left: 12, right: 6),
                decoration: BoxDecoration(
                  color: colors.surfaceContainerHigh,
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Row(
                  spacing: 8,
                  children: [
                    Icon(Icons.label_outline, size: 16, color: textSecondary),
                    Expanded(
                      child: TextField(
                        key: const ValueKey('tag_batch_input'),
                        controller: _input,
                        enabled: !_saving,
                        style: const TextStyle(fontSize: 14),
                        textAlignVertical: TextAlignVertical.center,
                        onChanged: (_) => setState(() {}),
                        onSubmitted: (_) {
                          if (newTag != null) _createDraft(newTag);
                        },
                        decoration: const InputDecoration(
                          hintText: '搜索或新建标签',
                          border: InputBorder.none,
                          isDense: true,
                          contentPadding: EdgeInsets.zero,
                        ),
                      ),
                    ),
                    if (newTag != null)
                      Flexible(
                        child: TextButton(
                          onPressed: _saving
                              ? null
                              : () => _createDraft(newTag),
                          style: TextButton.styleFrom(
                            backgroundColor: purple,
                            foregroundColor: tagOnSolid,
                            minimumSize: const Size(0, 32),
                            padding: const EdgeInsets.symmetric(horizontal: 12),
                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(10),
                            ),
                            textStyle: theme.textTheme.labelLarge?.copyWith(
                              fontSize: 13,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          child: Text(
                            '新建「$newTag」',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      ),
                  ],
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
                      onPressed: _saving || overLimit.isNotEmpty ? null : _save,
                      child: const Text('完成'),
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

  Widget _buildTagCapsule(HistoryTag tag) {
    final count = _count(tag.id);
    final all = count == _total;
    final mixed = count > 0 && !all;
    final state = all
        ? '全部有'
        : mixed
        ? '部分有，$count/$_total'
        : '都没有';
    final purple = AppTokens.tagColor(context, AppTokens.tagPurple);
    final colors = Theme.of(context).colorScheme;
    final fg = all
        ? AppTokens.tagColor(context, AppTokens.tagOnSolid)
        : mixed
        ? AppTokens.tagColor(context, AppTokens.tagLightPurple)
        : colors.onSurfaceVariant;
    final toggle = _saving ? null : () => setState(() => _edit(tag.id, !all));
    return Semantics(
      key: ValueKey('tag_batch_${tag.id}'),
      label: '${tag.name}，$state',
      checked: all,
      mixed: mixed,
      onTap: toggle,
      excludeSemantics: true,
      child: InkWell(
        onTap: toggle,
        borderRadius: BorderRadius.circular(15),
        child: CustomPaint(
          foregroundPainter: count == 0
              ? _DashedTagBorder(colors.outline)
              : null,
          child: Container(
            height: 30,
            padding: const EdgeInsets.symmetric(horizontal: 11),
            decoration: BoxDecoration(
              color: all
                  ? purple
                  : mixed
                  ? purple.withValues(alpha: .12)
                  : null,
              borderRadius: BorderRadius.circular(15),
              border: count == 0 ? null : Border.all(color: purple, width: 1.5),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              spacing: 6,
              children: [
                if (all || mixed)
                  Icon(all ? Icons.check : Icons.remove, size: 13, color: fg),
                Flexible(
                  child: Text(
                    tag.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 13, color: fg),
                  ),
                ),
                if (mixed)
                  Text(
                    '$count/$_total',
                    style: TextStyle(
                      fontSize: 11,
                      color: fg.withValues(alpha: .85),
                    ),
                  ),
              ],
            ),
          ),
        ),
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
          const Radius.circular(15),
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
