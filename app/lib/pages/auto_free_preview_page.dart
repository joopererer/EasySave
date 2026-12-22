import 'package:flutter/material.dart';

import '../services/auth.dart';
import '../services/auto_free_service.dart';
import '../services/history_db.dart';
import '../widgets/history_cards.dart';
import 'auto_free_settings_page.dart';

/// "待释放内容": what the reminder is about. Read only.
class AutoFreePreviewPage extends StatefulWidget {
  const AutoFreePreviewPage({super.key, this.service, this.initial});

  final AutoFreeService? service;

  /// The result of a check that just ended; without it the page counts again,
  /// from stored evidence only.
  final AutoFreeScanResult? initial;

  @override
  State<AutoFreePreviewPage> createState() => _AutoFreePreviewPageState();
}

class _AutoFreePreviewPageState extends State<AutoFreePreviewPage> {
  // Its own instance: a check started from the settings may still be running.
  late final _service = widget.service ?? AutoFreeService();
  late AutoFreeScanResult? _result = widget.initial;
  String? _message;
  bool _settings = false, _failed = false;

  @override
  void initState() {
    super.initState();
    if (_result == null) _load();
  }

  Future<void> _load() async {
    setState(() {
      _result = null;
      _message = null;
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

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('待释放内容')),
    body: _body(context),
  );

  Widget _body(BuildContext context) {
    final result = _result;
    final message =
        _message ?? (result != null && result.posts == 0 ? '暂无可释放内容' : null);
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
    final theme = Theme.of(context);
    return ListView.builder(
      itemCount: rows.length + 1,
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
                  '${autoFreeSize(result.bytes)}，都已备份到 Google Drive。目前只能查看，还不能在这里释放。',
                  style: theme.textTheme.bodyMedium,
                ),
              ],
            ),
          );
        }
        final row = rows[i - 1];
        final title = row.record.title?.trim() ?? '';
        return ListTile(
          leading: ClipRRect(
            borderRadius: BorderRadius.circular(8),
            child: SizedBox.square(
              dimension: 48,
              child: HistoryThumb(record: row.record, itemIndex: row.item),
            ),
          ),
          title: Text(
            title.isEmpty ? _source(row.record) : title,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
          ),
          subtitle: Text('${row.files} 个文件'),
        );
      },
    );
  }

  static String _source(HistoryRecord record) {
    final platform = platformLabel(
      record.platform,
      savedDisplayName: record.platformDisplayName,
    );
    final author = record.authorName?.trim() ?? '';
    return author.isEmpty ? platform : '$author · $platform';
  }
}
