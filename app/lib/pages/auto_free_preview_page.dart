import 'dart:async';

import 'package:flutter/material.dart';

import '../core/dev_log.dart';
import '../services/auto_free_release.dart';
import '../services/auto_free_service.dart';
import '../services/free_space_service.dart';
import '../services/history_db.dart';
import '../widgets/history_browser_flow.dart';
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
    this.openPost,
  });

  final AutoFreeService? service;

  /// The result of a check that just ended; without it the page counts again,
  /// from stored evidence only.
  final AutoFreeScanResult? initial;

  /// Tests replace it, so that no media is deleted.
  final AutoFreeRelease? release;

  /// Tests replace it; otherwise the viewer of the saved page.
  final Future<bool> Function(HistoryRecord record, int itemIndex)? openPost;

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

  /// Why the last release left a post on the phone, by post.
  final _notes = <String, String>{};

  /// A check in the background: how far it got, and what stops it.
  Future<void>? _refreshing;
  double? _refreshed;
  bool _refreshFailed = false, _stopRefresh = false;

  /// When the rows still on screen were checked; null once they are current.
  int? _storedAt;

  /// Checked posts that are not on screen yet, and the pause between two
  /// changes of the list.
  final _pending = <AutoFreePostUpdate>[];
  Timer? _pause;

  /// From opening the page to its first rows, for the log.
  Stopwatch? _opening;
  bool _viewing = false;

  @override
  void initState() {
    super.initState();
    if (_result == null) _load();
  }

  @override
  void dispose() {
    _pause?.cancel();
    super.dispose();
  }

  Future<void> _load() async {
    _opening = Stopwatch()..start();
    setState(() {
      _result = null;
      _storedAt = null;
      _message = null;
      _selected.clear();
      _notes.clear();
      _settings = _failed = _refreshFailed = false;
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
      final stored = await _service.stored();
      if (!mounted) return;
      if (stored != null) {
        setState(() {
          _result = stored.result;
          _storedAt = stored.at;
        });
        _logFirst('stored');
      }
      _refresh();
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _message = '加载失败，请稍后重试';
        _failed = true;
      });
    }
  }

  void _logFirst(String source) {
    final opening = _opening;
    if (opening == null || !opening.isRunning) return;
    opening.stop();
    DevLog.write(
      'FREE',
      'list_first source=$source posts=${_result!.posts} '
          'blocked=${_result!.blocked.length} ms=${opening.elapsedMilliseconds}',
    );
  }

  /// The first post at once, the following ones in batches.
  void _onPost(AutoFreePostUpdate update) {
    if (!mounted || _stopRefresh) return;
    _pending.add(update);
    if (_pause == null) _flush();
  }

  void _flush() {
    _pause = null;
    if (!mounted || _stopRefresh || _pending.isEmpty) return;
    setState(() {
      _result = _withPosts(_result, _pending);
      _pending.clear();
    });
    if (_result!.posts > 0 || _result!.blocked.isNotEmpty) _logFirst('scan');
    _pause = Timer(const Duration(milliseconds: 200), _flush);
  }

  /// Replaces the rows of checked posts where they are; new ones go to the end.
  static AutoFreeScanResult _withPosts(
    AutoFreeScanResult? shown,
    List<AutoFreePostUpdate> updates,
  ) {
    final result =
        shown ??
        AutoFreeScanResult(
          0,
          0,
          0,
          0,
          accountKey: updates.first.accountKey,
          revision: updates.first.revision,
        );
    final byPost = {for (final update in updates) update.postKey: update};
    List<T> replace<T>(
      List<T> old,
      String Function(T) postOf,
      List<T> Function(AutoFreePostUpdate) rowsOf,
    ) {
      final left = {...byPost};
      return [
        for (final row in old)
          if (!byPost.containsKey(postOf(row)))
            row
          else if (left.remove(postOf(row)) case final update?)
            ...rowsOf(update),
        for (final update in left.values) ...rowsOf(update),
      ];
    }

    return result.withItems(
      replace(result.items, (e) => e.record.postKey, (u) => u.items),
      blocked: replace(
        result.blocked,
        (e) => e.record.postKey,
        (u) => u.blocked,
      ),
      assets: replace(result.assets, (row) {
        final group = row['group_key'] as String;
        return group.substring(0, group.lastIndexOf('#'));
      }, (u) => u.assets),
    );
  }

  Future<void> _open(HistoryRecord record, int itemIndex) async {
    if (_viewing) return;
    _viewing = true;
    final messenger = ScaffoldMessenger.of(context);
    var changed = false;
    try {
      final opened =
          await (widget.openPost?.call(record, itemIndex) ??
              openSavedPost(
                context,
                record,
                itemIndex: itemIndex,
                onChanged: () => changed = true,
              ));
      if (!opened) {
        messenger.showSnackBar(const SnackBar(content: Text('未找到可查看的媒体文件')));
      }
    } catch (_) {
      messenger.showSnackBar(const SnackBar(content: Text('打开失败，请稍后重试')));
    } finally {
      _viewing = false;
    }
    if (changed) _refresh();
  }

  /// Checks everything again while the list stays in use, then changes only
  /// the rows that differ.
  void _refresh() {
    if (_refreshing != null || !mounted) return;
    setState(() {
      _stopRefresh = _refreshFailed = false;
      _refreshed = null;
    });
    final run = _runRefresh();
    _refreshing = run;
    unawaited(
      run.whenComplete(() {
        _refreshing = null;
        if (mounted) setState(() {});
      }),
    );
  }

  Future<void> _runRefresh() async {
    final watch = Stopwatch()..start();
    _pending.clear();
    try {
      final result = await _service.checkLive(
        onPost: _onPost,
        cancelled: () => _stopRefresh || !mounted,
        onProgress: (done, total) {
          if (!mounted || total == 0) return;
          final value = done / total;
          // The bar has no use for every single step.
          if (value - (_refreshed ?? 0) < 0.02) return;
          setState(() => _refreshed = value);
        },
      );
      if (!mounted || _stopRefresh) return;
      if (!result.completed) {
        setState(_failRefresh);
        return;
      }
      _pending.clear();
      setState(() {
        _merge(result);
        _storedAt = null;
      });
      _logFirst('scan');
      DevLog.write(
        'FREE',
        'list_complete posts=${result.posts} ms=${watch.elapsedMilliseconds}',
      );
    } catch (_) {
      if (mounted && !_stopRefresh) setState(_failRefresh);
    }
  }

  void _failRefresh() {
    if (_result != null) {
      _refreshFailed = true;
      return;
    }
    _message = '加载失败，请稍后重试';
    _failed = true;
  }

  /// Rows keep their place and their tick; new posts go to the end.
  void _merge(AutoFreeScanResult next) {
    final order = <String, int>{};
    for (final (:record, item: _) in _result?.items ?? next.items) {
      order.putIfAbsent(record.postKey, () => order.length);
    }
    for (final (:record, item: _) in next.items) {
      order.putIfAbsent(record.postKey, () => order.length);
    }
    final items = [...next.items]
      ..sort((a, b) {
        final post = order[a.record.postKey]! - order[b.record.postKey]!;
        return post != 0 ? post : a.item.itemIndex - b.item.itemIndex;
      });
    _result = next.withItems(items);
    final here = {for (final (:record, item: _) in items) record.id};
    _selected.removeWhere((id) => !here.contains(id));
  }

  /// Takes the released groups out and says why the others stayed.
  void _apply(Map<String, String?> groups) {
    final result = _result!;
    _notes.clear();
    final items = [
      for (final entry in result.items)
        if (!_freed(groups, entry.record, entry.item)) entry,
    ];
    for (final (:record, :item) in items) {
      final reason = groups['${record.postKey}#${item.itemIndex}'];
      if (reason != null) {
        _notes.putIfAbsent(record.postKey, () => autoFreeSkipText(reason));
      }
    }
    _result = result.withItems(items);
    _selected.clear();
  }

  static bool _freed(
    Map<String, String?> groups,
    HistoryRecord record,
    FreeSpaceCandidateItem item,
  ) {
    final key = '${record.postKey}#${item.itemIndex}';
    return groups.containsKey(key) && groups[key] == null;
  }

  Future<void> _release() async {
    if (_result == null || _selected.isEmpty || _releasing != null) return;
    final messenger = ScaffoldMessenger.of(context);
    final token = FreeSpaceCancelToken();
    final chosen = {..._selected};
    setState(() {
      _releasing = token;
      _progress = '正在核对云端备份…';
      _stopRefresh = true;
    });
    // One check at a time.
    await _refreshing;
    if (!mounted) return;
    String text;
    Map<String, String?>? groups;
    try {
      final outcome =
          await (widget.release ?? AutoFreeRelease(service: _service)).run(
            _result!,
            chosen,
            cancel: token,
            onBatch: (batch, batches) {
              if (!mounted || batches < 2) return;
              setState(() => _progress = '正在核对云端备份…第 $batch / $batches 批');
            },
          );
      text = outcome.message ?? outcome.summary;
      if (outcome.message == null) groups = outcome.groups;
    } catch (_) {
      text = '释放失败，请稍后重试';
    }
    messenger.showSnackBar(SnackBar(content: Text(text)));
    if (!mounted) return;
    setState(() {
      _releasing = _progress = null;
      if (groups != null) _apply(groups);
    });
    _refresh();
  }

  @override
  Widget build(BuildContext context) => PopScope(
    // Leaving would hide a system confirmation that is still to come.
    canPop: _releasing == null,
    child: Scaffold(
      appBar: AppBar(
        title: const Text('待释放内容'),
        bottom: _refreshing == null
            ? null
            : PreferredSize(
                preferredSize: const Size.fromHeight(24),
                child: Column(
                  children: [
                    Text(switch (_storedAt) {
                      final at? => '上次检查于 ${_time(at)}，正在更新',
                      null when _opening != null && _result == null =>
                        '正在检查可释放的内容…',
                      null => '正在更新其余内容的状态…',
                    }, style: Theme.of(context).textTheme.bodySmall),
                    const SizedBox(height: 4),
                    LinearProgressIndicator(
                      key: const Key('auto_free_refreshing'),
                      value: _refreshed,
                      minHeight: 2,
                    ),
                  ],
                ),
              ),
      ),
      body: _body(context),
      bottomNavigationBar: _bar(context),
    ),
  );

  static String _time(int at) {
    String two(int n) => n.toString().padLeft(2, '0');
    final time = DateTime.fromMillisecondsSinceEpoch(at), now = DateTime.now();
    final clock = '${two(time.hour)}:${two(time.minute)}';
    return DateUtils.isSameDay(time, now)
        ? clock
        : '${two(time.month)}-${two(time.day)} $clock';
  }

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
        (result != null &&
                result.posts == 0 &&
                result.blocked.isEmpty &&
                !(_opening?.isRunning ?? false)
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
    if (result == null || (_opening?.isRunning ?? false)) {
      return const Center(child: CircularProgressIndicator());
    }

    final posts =
        <
          String,
          ({HistoryRecord record, List<FreeSpaceCandidateItem> items})
        >{};
    for (final (:record, :item) in result.items) {
      posts
          .putIfAbsent(record.postKey, () => (record: record, items: []))
          .items
          .add(item);
    }
    final rows = posts.values.toList();
    final blocked =
        <
          String,
          ({
            HistoryRecord record,
            List<FreeSpaceCandidateItem> items,
            String reason,
          })
        >{};
    for (final (:record, :item, :reason) in result.blocked) {
      blocked
          .putIfAbsent(
            '${record.postKey} $reason',
            () => (record: record, items: [], reason: reason),
          )
          .items
          .add(item);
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
                      : '${autoFreeSize(result.bytes)}。以下内容均已完整备份到 Google Drive，'
                            '勾选要从手机移除的帖子，云端备份会保留。',
                  style: theme.textTheme.bodyMedium,
                ),
                if (_refreshFailed)
                  TextButton(
                    style: TextButton.styleFrom(padding: EdgeInsets.zero),
                    onPressed: _refresh,
                    child: const Text('状态更新失败，点按重试'),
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
            onTap: _releasing != null
                ? null
                : () => _open(row.record, row.items.first.itemIndex),
            trailing: const Icon(Icons.chevron_right),
            leading: _thumb(row.record, row.items.first.itemIndex),
            title: _title(row.record),
            subtitle: _details(
              row.record,
              row.items,
              reason: autoFreeBlockedReason(row.reason),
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
          secondary: _thumb(row.record, row.items.first.itemIndex),
          title: _title(row.record),
          subtitle: _details(
            row.record,
            row.items,
            reason: switch (_notes[row.record.postKey]) {
              final note? => '上次未释放：$note',
              _ => null,
            },
          ),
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

  Widget _title(HistoryRecord record) => PlatformTitle(
    platform: record.platform,
    savedDisplayName: record.platformDisplayName,
    text: autoFreeTitle(record),
  );

  Widget _details(
    HistoryRecord record,
    List<FreeSpaceCandidateItem> items, {
    String? reason,
  }) => Padding(
    padding: const EdgeInsets.only(top: 4),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          '${autoFreeKinds(items.map((i) => (live: i.isLive, video: i.isVideo)))}'
          ' · ${autoFreeSize(items.fold(0, (sum, i) => sum + i.totalBytes))}',
        ),
        if (reason != null) Text(reason),
      ],
    ),
  );
}
