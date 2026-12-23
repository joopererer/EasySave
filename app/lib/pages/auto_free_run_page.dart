import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';

import '../services/auto_free_restore.dart';
import '../services/auto_free_service.dart';
import '../services/history_db.dart';
import '../services/host_bridge.dart';
import '../services/auth.dart' show platformLabel;
import '../widgets/history_cards.dart';
import '../widgets/shared.dart';

typedef _Group = ({
  HistoryRecord? record,
  int item,
  String kinds,
  int bytes,
  List<Map<String, Object?>> files,
});

/// "最近一次自动释放": what the last release did with each group, and the way
/// back from it.
class AutoFreeRunPage extends StatefulWidget {
  const AutoFreeRunPage({
    super.key,
    this.runId,
    this.service,
    this.restore,
    this.openDb,
  });

  /// Without it, the latest release.
  final String? runId;
  final AutoFreeService? service;
  final AutoFreeRestore? restore;
  final Future<HistoryDb> Function()? openDb;

  @override
  State<AutoFreeRunPage> createState() => _AutoFreeRunPageState();
}

class _AutoFreeRunPageState extends State<AutoFreeRunPage> {
  late final _restore = widget.restore ?? AutoFreeRestore();
  Map<String, Object?>? _run;

  /// The last release that freed something, when [_run] did not.
  String? _earlier;
  List<_Group> _groups = const [];
  Map<String, String> _waiting = const {};
  bool _loading = true, _failed = false, _starting = false;
  bool _reading = false, _again = false;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    HostBridge.historyRevision.addListener(_load);
    _load();
  }

  @override
  void dispose() {
    HostBridge.historyRevision.removeListener(_load);
    _timer?.cancel();
    super.dispose();
  }

  Future<void> _load() async {
    if (_reading) {
      _again = true;
      return;
    }
    _reading = true;
    try {
      final db = await (widget.openDb ?? HistoryDb.instance)();
      final auth = await (widget.service ?? AutoFreeService.instance)
          .authState();
      final account = auth.accountKey;
      final run = widget.runId == null
          ? await db.lastAutoFreeRun(account)
          : await db.autoFreeRun(widget.runId!);
      if (run == null) {
        _run = null;
        _failed = false;
        return;
      }
      final id = run['run_id'] as String;
      _waiting = await _restore.refresh(id);
      final earlier = (run['freed_bytes'] as int? ?? 0) > 0
          ? null
          : await db.lastAutoFreeRun(account, freed: true);
      final byGroup = <String, List<Map<String, Object?>>>{};
      for (final item in await db.autoFreeRunItems(id)) {
        byGroup.putIfAbsent(item['group_key'] as String, () => []).add(item);
      }
      final records = <int, HistoryRecord?>{};
      final groups = <_Group>[];
      for (final files in byGroup.values) {
        final recordId = files.first['record_id'] as int;
        final index = files.first['item_index'] as int;
        final record = records.containsKey(recordId)
            ? records[recordId]
            : records[recordId] = await db.getById(recordId);
        final live = files.length > 1;
        final video =
            record?.files
                .where((file) => file.itemIndex == index)
                .every((file) => !file.isImage) ??
            false;
        groups.add((
          record: record,
          item: index,
          kinds: record == null
              ? '${files.length} 个文件'
              : autoFreeKinds([(live: live, video: video)]),
          bytes: files.fold(0, (sum, f) => sum + (f['size'] as int? ?? 0)),
          files: files,
        ));
      }
      _run = run;
      _groups = groups;
      _earlier = earlier?['run_id'] as String?;
      _failed = false;
    } catch (_) {
      _failed = _run == null;
    } finally {
      _reading = false;
      if (mounted) {
        setState(() => _loading = false);
        _timer?.cancel();
        // Progress between two finished files has no event of its own here.
        if (_again) {
          _again = false;
          unawaited(_load());
        } else if (_waiting.isNotEmpty) {
          _timer = Timer(const Duration(seconds: 2), _load);
        }
      }
    }
  }

  Future<void> _start() async {
    final id = _run?['run_id'] as String?;
    if (id == null || _starting) return;
    setState(() => _starting = true);
    final messenger = ScaffoldMessenger.of(context);
    String? message;
    try {
      message = await _restore.start(id, confirmMissingXmp: _confirm);
    } catch (_) {
      message = '无法开始从云端恢复';
    }
    if (message != null) {
      messenger.showSnackBar(SnackBar(content: Text(message)));
    }
    if (!mounted) return;
    setState(() => _starting = false);
    await _load();
  }

  Future<bool> _confirm() async {
    if (!mounted) return false;
    return await showDialog<bool>(
          context: context,
          builder: (context) => AlertDialog(
            title: const Text('只恢复照片和视频？'),
            content: const Text(
              '暂时无法获取来源信息文件（XMP）。恢复后仍可在 EasySave 中播放实况，部分来源信息可能缺失。系统相册可能分开显示照片和视频。',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context, false),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(context, true),
                child: const Text('只恢复照片和视频'),
              ),
            ],
          ),
        ) ??
        false;
  }

  static bool _has(_Group group, Set<String> outcomes) =>
      group.files.any((file) => outcomes.contains(file['outcome']));

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('最近一次自动释放')),
    body: _body(context),
    bottomNavigationBar: _bar(),
  );

  Widget? _bar() {
    final open = _groups
        .where((group) => _has(group, const {'freed', 'restore_failed'}))
        .toList();
    final active = _groups.where((group) => _has(group, const {'restoring'}));
    if (open.isEmpty && active.isEmpty) return null;
    final busy = _starting || active.isNotEmpty;
    final retry = _groups.any(
      (group) => _has(group, const {'restored', 'restore_failed'}),
    );
    final bytes = open.fold<int>(
      0,
      (sum, group) =>
          sum +
          group.files
              .where(
                (f) => const {'freed', 'restore_failed'}.contains(f['outcome']),
              )
              .fold<int>(0, (n, f) => n + (f['size'] as int? ?? 0)),
    );
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
        child: FilledButton(
          key: const Key('auto_free_restore'),
          onPressed: busy ? null : _start,
          child: Text(
            _starting
                ? '正在核对云端文件…'
                : busy
                ? '正在恢复，还剩 ${active.length} 组'
                : '${retry ? '恢复未完成的内容' : '从 Drive 恢复本次内容'}（${open.length} 组，${autoFreeSize(bytes)}）',
          ),
        ),
      ),
    );
  }

  Widget _body(BuildContext context) {
    if (_loading) return const Center(child: CircularProgressIndicator());
    final run = _run;
    if (run == null) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(_failed ? '加载失败，请稍后重试' : '还没有执行过自动释放'),
            if (_failed) ...[
              const SizedBox(height: 16),
              OutlinedButton(onPressed: _load, child: const Text('重试')),
            ],
          ],
        ),
      );
    }
    return ListView.builder(
      itemCount: _groups.length + 1,
      itemBuilder: (context, i) =>
          i == 0 ? _header(context, run) : _row(context, _groups[i - 1]),
    );
  }

  Widget _header(BuildContext context, Map<String, Object?> run) {
    final theme = Theme.of(context);
    int count(Set<String?> outcomes) => _groups
        .expand((group) => group.files)
        .where((file) => outcomes.contains(file['outcome']))
        .length;
    final freed = count(autoFreeReleased);
    final failed = count(const {'still_present'});
    final unknown = count(const {'requested', 'unknown'});
    final skipped =
        _groups.expand((group) => group.files).length -
        freed -
        failed -
        unknown;
    final at = DateTime.fromMillisecondsSinceEpoch(run['started_at'] as int);
    return Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            at.toString().substring(0, 16),
            style: theme.textTheme.titleLarge,
          ),
          const SizedBox(height: 4),
          Text(
            [
              '释放成功 $freed 个文件${freed > 0 ? '（${autoFreeSize(run['freed_bytes'] as int? ?? 0)}）' : ''}',
              if (skipped > 0) '跳过 $skipped 个',
              if (failed > 0) '失败 $failed 个',
              if (unknown > 0) '待核对 $unknown 个',
            ].join('，'),
          ),
          const SizedBox(height: 4),
          Text(
            '当时的规则：${_rule(run['rule_snapshot'] as String?)}',
            style: theme.textTheme.bodySmall,
          ),
          if (_earlier case final earlier?)
            TextButton(
              key: const Key('auto_free_earlier_run'),
              style: TextButton.styleFrom(padding: EdgeInsets.zero),
              onPressed: () => Navigator.of(context).push<void>(
                MaterialPageRoute(
                  builder: (_) => AutoFreeRunPage(
                    runId: earlier,
                    service: widget.service,
                    restore: widget.restore,
                    openDb: widget.openDb,
                  ),
                ),
              ),
              child: const Text('查看上一次释放成功的内容'),
            ),
        ],
      ),
    );
  }

  static String _rule(String? snapshot) {
    try {
      // As it was then, whatever this package offers now.
      final row = (jsonDecode(snapshot!) as Map).cast<String, Object?>();
      return '保存满 ${row['saved_days']} 天，且云端备份满 ${row['backup_days']} 天';
    } catch (_) {
      return '未记录';
    }
  }

  Widget _row(BuildContext context, _Group group) {
    final record = group.record;
    final title = record?.title?.trim() ?? '';
    final (text, problem) = _status(group);
    final theme = Theme.of(context);
    return ListTile(
      leading: SizedBox.square(
        dimension: 48,
        child: record == null
            ? const Icon(Icons.image_not_supported_outlined)
            : ClipRRect(
                borderRadius: BorderRadius.circular(8),
                child: HistoryThumb(record: record, itemIndex: group.item),
              ),
      ),
      title: Text(
        title.isNotEmpty
            ? title
            : record == null
            ? '历史记录已删除'
            : platformLabel(
                record.platform,
                savedDisplayName: record.platformDisplayName,
              ),
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
      ),
      subtitle: Padding(
        padding: const EdgeInsets.only(top: 4),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (record != null)
              PlatformTag(
                platform: record.platform,
                savedDisplayName: record.platformDisplayName,
              ),
            const SizedBox(height: 4),
            Text('${group.kinds} · ${autoFreeSize(group.bytes)}'),
            Text(
              text,
              style: problem ? TextStyle(color: theme.colorScheme.error) : null,
            ),
          ],
        ),
      ),
    );
  }

  /// A group is as far as its slowest file.
  (String, bool) _status(_Group group) {
    Map<String, Object?>? first(Set<String?> outcomes) => group.files
        .where((file) => outcomes.contains(file['outcome']))
        .firstOrNull;
    if (first(const {'restoring'}) case final file?) {
      return (_waiting[file['asset_id']] ?? '正在恢复', false);
    }
    if (first(const {'restore_failed'}) case final file?) {
      final part = first(const {'restored'}) != null ? '部分恢复' : '恢复失败';
      return (
        '$part：${autoFreeRestoreFailure(file['reason_code'] as String?)}',
        true,
      );
    }
    if (first(const {'requested', 'unknown'}) != null) return ('待核对', false);
    if (first(const {'still_present'}) != null) {
      return ('失败：${autoFreeSkipText('still_present')}', true);
    }
    if (first(const {'freed'}) != null) return ('已释放', false);
    if (first(const {'restored'}) != null) return ('已恢复到手机', false);
    final file = group.files.first;
    return (
      '跳过：${autoFreeSkipText(file['reason_code'] as String? ?? file['outcome'] as String?)}',
      false,
    );
  }
}
