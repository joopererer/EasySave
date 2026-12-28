import 'dart:async';

import 'package:flutter/material.dart';

import '../services/drive_upload_service.dart';

import '../models/history_selection_model.dart';
import '../services/history_db.dart';
import '../services/history_text_normalization.dart';
import '../theme/app_theme.dart';
import '../widgets/favorite_star.dart';

class TagManagementPage extends StatefulWidget {
  const TagManagementPage({super.key, this.database});

  final HistoryDb? database;

  static Future<void> open(BuildContext context) => Navigator.of(
    context,
  ).push(MaterialPageRoute<void>(builder: (_) => const TagManagementPage()));

  @override
  State<TagManagementPage> createState() => _TagManagementPageState();
}

const _favoriteNameTaken = '「收藏」是内置标签，不能改成或合并到这个名字';

class _TagManagementPageState extends State<TagManagementPage> {
  late final _database = widget.database == null
      ? HistoryDb.instance()
      : Future.value(widget.database!);
  late var _catalog = _readCatalog();
  var _busy = false;

  Future<HistoryTagCatalog> _readCatalog() async =>
      (await _database).readTagCatalog();

  final _name = TextEditingController();
  int? _editingId;
  String? _nameError;

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  void _edit(HistoryTag tag) {
    _name.value = TextEditingValue(
      text: tag.name,
      selection: TextSelection.collapsed(offset: tag.name.length),
    );
    setState(() {
      _editingId = tag.id;
      _nameError = null;
    });
  }

  Future<void> _rename(HistoryTag tag, HistoryTag? target) async {
    if (_busy) return;
    final String name;
    try {
      name = normalizeHistoryTagName(_name.text);
    } on ArgumentError {
      setState(() => _nameError = '名称须为 1–20 个字，且不能包含 # 或 @');
      return;
    }
    if (historyTagKey(name) == historyFavoriteTag) {
      setState(() => _nameError = _favoriteNameTaken);
      return;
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
      if (mounted) {
        setState(() {
          _editingId = null;
          _catalog = _readCatalog();
        });
      }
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
        final colors = Theme.of(context).colorScheme;
        final purple = AppTokens.selectionActionColor(
          context,
          HistorySelectionActionKind.tag,
        );
        return ListView(
          padding: const EdgeInsets.all(12),
          children: [
            _TagSyncCard(key: ObjectKey(catalog)),
            const SizedBox(height: 12),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 4),
              child: Text(
                '把标签改成已有的名字，就会合并成一个。',
                style: TextStyle(fontSize: 12, color: colors.onSurfaceVariant),
              ),
            ),
            const SizedBox(height: 12),
            if (catalog.tags.isEmpty)
              const Center(child: Text('暂无标签'))
            else
              Material(
                color: Theme.of(context).cardColor,
                borderRadius: BorderRadius.circular(14),
                clipBehavior: Clip.antiAlias,
                child: Column(
                  children: [
                    for (final (index, tag) in catalog.tags.indexed) ...[
                      if (index > 0)
                        Divider(height: 1, color: colors.outlineVariant),
                      KeyedSubtree(
                        key: ValueKey('managed_tag_${tag.id}'),
                        child: _editingId == tag.id
                            ? _editor(catalog, tag, purple)
                            : SizedBox(
                                height: 56,
                                child: Padding(
                                  padding: const EdgeInsets.only(
                                    left: 14,
                                    right: 8,
                                  ),
                                  child: Row(
                                    children: [
                                      if (tag.isFavorite)
                                        const FavoriteStar(
                                          favorite: true,
                                          size: 16,
                                        )
                                      else
                                        Icon(
                                          Icons.label_outline,
                                          size: 16,
                                          color: purple,
                                        ),
                                      const SizedBox(width: 10),
                                      Expanded(
                                        child: Text(
                                          tag.name,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: const TextStyle(fontSize: 15),
                                        ),
                                      ),
                                      const SizedBox(width: 10),
                                      Text(
                                        '${catalog.activeCounts[tag.id] ?? 0} 个帖子',
                                        style: TextStyle(
                                          fontSize: 12,
                                          color: colors.onSurfaceVariant,
                                        ),
                                      ),
                                      const SizedBox(width: 10),
                                      if (tag.isFavorite)
                                        Padding(
                                          padding: const EdgeInsets.only(
                                            right: 10,
                                          ),
                                          child: Text(
                                            '内置',
                                            style: TextStyle(
                                              fontSize: 13,
                                              color: colors.onSurfaceVariant,
                                            ),
                                          ),
                                        )
                                      else ...[
                                        _action(
                                          '重命名',
                                          colors.onSurfaceVariant,
                                          _busy ? null : () => _edit(tag),
                                        ),
                                        _action(
                                          '删除',
                                          AppTokens.selectionActionColor(
                                            context,
                                            HistorySelectionActionKind.delete,
                                          ),
                                          _busy ? null : () => _delete(tag),
                                        ),
                                      ],
                                    ],
                                  ),
                                ),
                              ),
                      ),
                    ],
                  ],
                ),
              ),
          ],
        );
      },
    ),
  );

  Widget _editor(HistoryTagCatalog catalog, HistoryTag tag, Color purple) {
    final colors = Theme.of(context).colorScheme;
    final key = historyTagKey(_name.text);
    final target = catalog.tags
        .where((other) => other.id != tag.id && other.normalizedName == key)
        .firstOrNull;
    final count = catalog.activeCounts[tag.id] ?? 0;
    var hint = '修改后会更新 $count 个帖子';
    if (key == historyFavoriteTag) {
      hint = _favoriteNameTaken;
    } else if (target != null) {
      final overlap = catalog.byPost.entries
          .where(
            (entry) =>
                entry.value.any((value) => value.id == tag.id) &&
                entry.value.any((value) => value.id == target.id) &&
                catalog.activePostKeys.contains(entry.key),
          )
          .length;
      final total = count + (catalog.activeCounts[target.id] ?? 0) - overlap;
      hint = '「${target.name}」已存在，保存后两个标签会合并（共 $total 个帖子）';
    }
    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 10, 10, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 8,
        children: [
          Row(
            spacing: 8,
            children: [
              Expanded(
                child: Container(
                  height: 38,
                  alignment: Alignment.center,
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  decoration: BoxDecoration(
                    color: colors.surfaceContainerHigh,
                    border: Border.all(color: purple),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: TextField(
                    key: const ValueKey('rename_history_tag_input'),
                    controller: _name,
                    enabled: !_busy,
                    autofocus: true,
                    style: const TextStyle(fontSize: 14),
                    textAlignVertical: TextAlignVertical.center,
                    onChanged: (_) => setState(() => _nameError = null),
                    onSubmitted: (_) => _rename(tag, target),
                    decoration: const InputDecoration(
                      hintText: '新名字',
                      isDense: true,
                      contentPadding: EdgeInsets.zero,
                      border: InputBorder.none,
                    ),
                  ),
                ),
              ),
              _action(
                '取消',
                colors.onSurfaceVariant,
                _busy ? null : () => setState(() => _editingId = null),
              ),
              _action(
                target == null ? '保存' : '合并',
                AppTokens.tagColor(context, AppTokens.tagOnSolid),
                _busy ? null : () => _rename(tag, target),
                background: purple,
              ),
            ],
          ),
          Text(
            _nameError ?? hint,
            style: TextStyle(
              fontSize: 12,
              color: _nameError != null
                  ? colors.error
                  : target == null
                  ? colors.onSurfaceVariant
                  : AppTokens.selectionActionColor(
                      context,
                      HistorySelectionActionKind.freeSpace,
                    ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _action(
    String label,
    Color color,
    VoidCallback? onPressed, {
    Color? background,
  }) => TextButton(
    onPressed: onPressed,
    style: TextButton.styleFrom(
      foregroundColor: color,
      backgroundColor: background,
      minimumSize: Size(0, background == null ? 34 : 36),
      padding: EdgeInsets.symmetric(horizontal: background == null ? 10 : 12),
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
      textStyle: Theme.of(context).textTheme.labelLarge?.copyWith(
        fontSize: 13,
        fontWeight: background == null ? null : FontWeight.w600,
      ),
    ),
    child: Text(label),
  );
}

class _TagSyncCard extends StatefulWidget {
  const _TagSyncCard({super.key});

  @override
  State<_TagSyncCard> createState() => _TagSyncCardState();
}

class _TagSyncCardState extends State<_TagSyncCard> {
  Map<String, int>? _status;
  Timer? _timer;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  Future<void> _refresh({bool retry = false}) async {
    if (_busy) return;
    _timer?.cancel();
    _busy = true;
    final result = await DriveUploadService.tagSyncStatus(reconcile: retry);
    if (!mounted) return;
    _busy = false;
    setState(() => _status = result);
    if ((result['active'] ?? 0) + (result['pending'] ?? 0) > 0) {
      _timer = Timer(const Duration(seconds: 3), _refresh);
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final pending = _status?['pending'] ?? 0;
    final active = _status?['active'] ?? 0;
    final waiting = _status?['waiting'] ?? 0;
    final failed = _status?['failed'] ?? 0;
    final error = failed > 0 || _status?['unavailable'] == 1;
    final local =
        _status?['offline'] == 1 ||
        (_status?['disabled'] == 1 && pending + active + waiting + failed == 0);
    final busy = active + pending > 0;
    final synced = _status != null && !local && !error && !busy && waiting == 0;
    final action = error
        ? HistorySelectionActionKind.delete
        : synced
        ? HistorySelectionActionKind.recoverDeleted
        : HistorySelectionActionKind.backup;
    final color = AppTokens.selectionActionColor(context, action);
    final title = switch (true) {
      _ when _status == null => '正在检查标签同步状态',
      _ when local => '标签保存在本机',
      _ when failed > 0 => '$failed 个帖子的标签同步失败',
      _ when error => '无法读取标签同步状态',
      _ when active > 0 => '正在同步 $active 个帖子…',
      _ when pending > 0 => '$pending 个帖子的标签待同步',
      _ when waiting > 0 => '$waiting 个帖子的标签等待备份',
      _ => '标签已全部同步到 Google Drive',
    };
    final disabled = _status?['disabled'] == 1;
    final waitingWifi = _status?['waitingWifi'] == 1;
    final details = [
      if (failed > 0) '可能是网络或 Google Drive 暂时不可用，点重试再试一次',
      if (pending > 0 && (active > 0 || error)) '$pending 个帖子待同步',
      if (local || (disabled && (busy || failed > 0)))
        '连接 Drive 并开启自动备份后同步'
      else if (waitingWifi)
        '连上 Wi-Fi 后会自动同步'
      else if (synced)
        '换机或恢复时，标签会跟着帖子一起回来'
      else if (active > 0)
        '走上传队列，遵守「仅 Wi-Fi」设置'
      else if (pending > 0 && !error)
        '只更新帖子信息，不会重新上传图片',
      if (waiting > 0)
        if (failed > 0)
          '另有 $waiting 个帖子还没备份，备份时一起上传'
        else if (busy)
          '$waiting 个帖子的标签等待备份，备份时标签会一起上传'
        else
          '备份时标签会一起上传',
    ];
    return Container(
      key: const ValueKey('tag_sync_status'),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(14),
        color: Color.alphaBlend(
          color.withValues(alpha: .10),
          Theme.of(context).cardColor,
        ),
      ),
      child: Row(
        spacing: 12,
        children: [
          Icon(Icons.cloud_outlined, size: 22, color: color),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: 2,
              children: [
                Text(
                  title,
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                    color: color,
                  ),
                ),
                for (final detail in details)
                  Text(
                    detail,
                    style: TextStyle(
                      fontSize: 12,
                      color: colors.onSurfaceVariant,
                    ),
                  ),
              ],
            ),
          ),
          if (!disabled &&
              (error || (!waitingWifi && pending > 0 && active == 0)))
            FilledButton(
              style: FilledButton.styleFrom(
                backgroundColor: AppTokens.selectionActionColor(
                  context,
                  HistorySelectionActionKind.backup,
                ),
                foregroundColor: Theme.of(context).brightness == Brightness.dark
                    ? colors.surface
                    : colors.onPrimary,
                minimumSize: const Size(0, 34),
                padding: const EdgeInsets.symmetric(horizontal: 12),
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(17),
                ),
                textStyle: Theme.of(context).textTheme.labelLarge?.copyWith(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                ),
              ),
              onPressed: () => _refresh(retry: true),
              child: Text(error ? '重试' : '立即同步'),
            ),
        ],
      ),
    );
  }
}
