import 'package:flutter/material.dart';

import '../services/auth.dart';
import '../services/auto_free_release.dart';
import '../services/auto_free_service.dart';
import '../services/free_space_service.dart';
import '../services/history_db.dart';
import '../widgets/history_cards.dart';
import '../widgets/shared.dart';
import 'auto_free_settings_page.dart';

/// "待释放内容": what the reminder is about. Nothing is selected until the user
/// ticks a post, and only ticked posts are released.
class AutoFreePreviewPage extends StatefulWidget {
  const AutoFreePreviewPage({
    super.key,
    this.service,
    this.initial,
    this.release,
  });

  final AutoFreeService? service;

  /// The result of a check that just ended; without it the page counts again,
  /// from stored evidence only.
  final AutoFreeScanResult? initial;

  /// Tests replace it, so that no media is deleted.
  final AutoFreeRelease? release;

  @override
  State<AutoFreePreviewPage> createState() => _AutoFreePreviewPageState();
}

class _AutoFreePreviewPageState extends State<AutoFreePreviewPage> {
  // Its own instance: a check started from the settings may still be running.
  late final _service = widget.service ?? AutoFreeService();
  late AutoFreeScanResult? _result = widget.initial;
  String? _message;
  bool _settings = false, _failed = false;
  final _selected = <int>{};
  FreeSpaceCancelToken? _releasing;
  String? _progress;

  @override
  void initState() {
    super.initState();
    if (_result == null) _load();
  }

  Future<void> _load() async {
    setState(() {
      _result = null;
      _message = null;
      _selected.clear();
      _settings = _failed = false;
    });
    try {
      final status = await _service.status();
      if (!status.active) {
        if (!mounted) return;
        setState(() {
          _message = status.pausedReason ?? '自动释放提醒未开启';
          _settings = true;
        });
        return;
      }
      final result = await _service.check(mayVerify: () async => false);
      if (!mounted) return;
      if (!result.completed) throw StateError('rule changed');
      setState(() => _result = result);
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _message = '加载失败，请稍后重试';
        _failed = true;
      });
    }
  }

  Future<void> _release() async {
    final result = _result;
    if (result == null || _selected.isEmpty || _releasing != null) return;
    final messenger = ScaffoldMessenger.of(context);
    final token = FreeSpaceCancelToken();
    setState(() {
      _releasing = token;
      _progress = '正在核对云端备份…';
    });
    String text;
    var reload = true;
    try {
      final outcome =
          await (widget.release ?? AutoFreeRelease(service: _service)).run(
            result,
            {..._selected},
            cancel: token,
            onBatch: (batch, batches) {
              if (!mounted || batches < 2) return;
              setState(() => _progress = '正在核对云端备份…第 $batch / $batches 批');
            },
          );
      text = outcome.message ?? outcome.summary;
      reload = outcome.message == null;
    } catch (_) {
      text = '释放失败，请稍后重试';
    }
    messenger.showSnackBar(SnackBar(content: Text(text)));
    if (!mounted) return;
    setState(() => _releasing = _progress = null);
    if (reload) await _load();
  }

  @override
  Widget build(BuildContext context) => PopScope(
    // Leaving would hide a system confirmation that is still to come.
    canPop: _releasing == null,
    child: Scaffold(
      appBar: AppBar(title: const Text('待释放内容')),
      body: _body(context),
      bottomNavigationBar: _bar(context),
    ),
  );

  Widget? _bar(BuildContext context) {
    final result = _result;
    if (result == null || result.posts == 0) return null;
    if (_releasing case final token?) {
      return SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 8, 8),
          child: Row(
            children: [
              const SizedBox.square(
                dimension: 20,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
              const SizedBox(width: 12),
              Expanded(child: Text(token.isCancelled ? '正在停止…' : _progress!)),
              TextButton(
                onPressed: token.isCancelled
                    ? null
                    : () => setState(token.cancel),
                child: const Text('停止'),
              ),
            ],
          ),
        ),
      );
    }
    var files = 0, bytes = 0;
    for (final (:record, :item) in result.items) {
      if (!_selected.contains(record.id)) continue;
      files += item.files.length;
      bytes += item.totalBytes;
    }
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
        child: FilledButton(
          key: const Key('auto_free_release'),
          onPressed: _selected.isEmpty ? null : _release,
          child: Text(
            _selected.isEmpty
                ? '释放所选'
                : '释放所选（${autoFreeCount(_selected.length, files)}，${autoFreeSize(bytes)}）',
          ),
        ),
      ),
    );
  }

  Widget _body(BuildContext context) {
    final result = _result;
    final message =
        _message ??
        (result != null && result.posts == 0 && result.blocked.isEmpty
            ? '暂无可释放内容'
            : null);
    if (message != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(message, textAlign: TextAlign.center),
              if (_failed || _settings) const SizedBox(height: 16),
              if (_failed)
                OutlinedButton(onPressed: _load, child: const Text('重试')),
              if (_settings)
                OutlinedButton(
                  onPressed: () async {
                    await Navigator.of(context).push<void>(
                      MaterialPageRoute(
                        builder: (_) => const AutoFreeSettingsPage(),
                      ),
                    );
                    if (mounted) await _load();
                  },
                  child: const Text('去设置'),
                ),
            ],
          ),
        ),
      );
    }
    if (result == null) return const Center(child: CircularProgressIndicator());

    final posts = <String, ({HistoryRecord record, int item, int files})>{};
    for (final (:record, :item) in result.items) {
      final seen = posts[record.postKey];
      posts[record.postKey] = (
        record: record,
        item: seen?.item ?? item.itemIndex,
        files: (seen?.files ?? 0) + item.files.length,
      );
    }
    final rows = posts.values.toList();
    final blocked =
        <
          String,
          ({HistoryRecord record, int item, int files, String reason})
        >{};
    for (final (:record, :item, :reason) in result.blocked) {
      final key = '${record.postKey} $reason';
      final seen = blocked[key];
      blocked[key] = (
        record: record,
        item: seen?.item ?? item.itemIndex,
        files: (seen?.files ?? 0) + item.files.length,
        reason: reason,
      );
    }
    final kept = blocked.values.toList();
    final theme = Theme.of(context);
    return ListView.builder(
      itemCount: rows.length + 1 + (kept.isEmpty ? 0 : kept.length + 1),
      itemBuilder: (context, i) {
        if (i == 0) {
          return Padding(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  autoFreeCount(result.posts, result.files),
                  style: theme.textTheme.titleLarge,
                ),
                const SizedBox(height: 4),
                Text(
                  result.posts == 0
                      ? '暂无可释放内容'
                      : '${autoFreeSize(result.bytes)}，都已备份到 Google Drive。'
                            '勾选要从手机移除的帖子，云端备份会保留。',
                  style: theme.textTheme.bodyMedium,
                ),
              ],
            ),
          );
        }
        if (i == rows.length + 1) {
          return Padding(
            padding: const EdgeInsets.fromLTRB(16, 24, 16, 8),
            child: Text('暂不能释放', style: theme.textTheme.titleMedium),
          );
        }
        if (i > rows.length + 1) {
          final row = kept[i - rows.length - 2];
          return ListTile(
            leading: _thumb(row.record, row.item),
            title: _title(row.record),
            subtitle: _details(
              row.record,
              '${row.files} 个文件\n${autoFreeBlockedReason(row.reason)}',
            ),
          );
        }
        final row = rows[i - 1];
        final id = row.record.id;
        return CheckboxListTile(
          value: _selected.contains(id),
          onChanged: id == null || _releasing != null
              ? null
              : (on) => setState(
                  () => on == true ? _selected.add(id) : _selected.remove(id),
                ),
          secondary: _thumb(row.record, row.item),
          title: _title(row.record),
          subtitle: _details(row.record, '${row.files} 个文件'),
        );
      },
    );
  }

  Widget _thumb(HistoryRecord record, int item) => ClipRRect(
    borderRadius: BorderRadius.circular(8),
    child: SizedBox.square(
      dimension: 48,
      child: HistoryThumb(record: record, itemIndex: item),
    ),
  );

  Widget _title(HistoryRecord record) {
    final title = record.title?.trim() ?? '';
    return Text(
      title.isEmpty ? _source(record) : title,
      maxLines: 2,
      overflow: TextOverflow.ellipsis,
    );
  }

  Widget _details(HistoryRecord record, String text) => Padding(
    padding: const EdgeInsets.only(top: 4),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        PlatformTag(
          platform: record.platform,
          savedDisplayName: record.platformDisplayName,
        ),
        const SizedBox(height: 4),
        Text(text),
      ],
    ),
  );

  static String _source(HistoryRecord record) {
    final platform = platformLabel(
      record.platform,
      savedDisplayName: record.platformDisplayName,
    );
    final author = record.authorName?.trim() ?? '';
    return author.isEmpty ? platform : '$author · $platform';
  }
}
