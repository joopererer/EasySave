import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/dev_log.dart';
import '../services/drive_backup_state.dart';
import '../services/unfinished_downloads.dart';
import '../services/transfer_client.dart';
import 'download_queue_page.dart';

const _protectedDb = '不可清理，包含业务记录和数据库日志。';
const _categories = {
  'history': ('历史与标签数据库', _protectedDb),
  'drive': ('云备份数据库', _protectedDb),
  'transferDb': ('传输数据库', _protectedDb),
  'shadow': ('恢复对照数据库', _protectedDb),
  'work': ('后台任务数据库', _protectedDb),
  'otherDb': ('其他数据库', _protectedDb),
  'freed': ('释放后的缩略图', '上限 300 MiB。可清，清理后已释放的内容在离线时没有预览。'),
  'hd': ('高清预览', '上限 300 MiB。可清，再次查看需重新加载。'),
  'playback': ('视频播放缓存', '上限 128 MiB。可清，重播可能消耗流量。'),
  'original': ('Drive 原件缓存', '上限 300 MiB。空闲时可清，查看或恢复需重新下载。'),
  'cloud': ('云端缩略图', '上限 200 MiB。可清，需联网重新加载。'),
  'preview': ('列表预览', '上限 64 MiB，单项 10 MiB。可清，需重新加载。'),
  'video': ('本机视频封面', '上限 32 MiB。可清，需重新生成。'),
  'transfers': ('下载与云恢复断点', '无总量上限。仅废弃断点可清，误清会导致重新下载。'),
  'downloads': ('下载临时文件', '仅废弃文件可清，正在使用的文件关系到断点续传。'),
  'temporary': ('分享与处理暂存', '仅任务结束后可清，否则可能中断分享或处理。'),
  'parser': ('解析器与版本文件', '无总量上限。暂不可清，当前版和回退版用于解析链接。'),
  'webCache': ('网页缓存', '可通过系统清缓存，网页资源需重新下载。'),
  'sites': ('网页站点数据', '不可直接清理，可能丢失登录状态。'),
  'code': ('代码缓存', '由系统管理，清后首次运行可能变慢。'),
  'cache': ('其他缓存', '由系统管理，清后可能重新生成或下载。'),
  'prefs': ('设置与任务快照', '不可清理，涉及账号、偏好和任务状态。'),
  'plugin': ('下载插件记录', '不可直接清理，暂停和续传需要这些记录。'),
  'backup': ('本机自动备份', '保留 1 份正式备份。不可清理，供系统恢复使用。'),
  'restore': ('恢复前安全备份', '保留 3 份。不可直接清理，用于恢复失败时回退。'),
  'logs': ('运行与崩溃日志', '运行日志约 1 MiB × 2。不提供清理，用于排查问题。'),
  'failures': ('失败快照', '最多 10 份。不提供清理，用于排查问题。'),
  'exports': ('外部私有文件与导出', '不可批量清理，可能包含用户保留的诊断副本。'),
  'texts': ('已保存帖子文本', '不可清理，属于已保存内容。'),
  'unknown': ('未归类', '尚未识别用途，不建议清理。'),
};

/// The titles on the page, for the settings search.
Iterable<String> get storageCategoryTitles =>
    _categories.values.map((category) => category.$1);

/// Matches `StorageUsage.CLEARABLE`. The value is what clearing means.
const _clearable = {
  'preview': '历史和选图列表的小图会重新加载，网络预览会消耗少量流量。',
  'hd': '再次查看高清预览时会重新下载，消耗流量。',
  'playback': '正在播放的视频会中断，再次播放需重新下载，消耗流量。',
  'original': '在线查看或恢复已释放的内容时，需要重新从 Google Drive 下载原件。',
  'cloud': '云端内容的缩略图会联网重新加载。',
  'video': '本机视频的封面会重新生成，不消耗流量。',
  'freed': '清理后，已释放的内容在离线时没有预览，联网后重新加载。',
};

String _size(int bytes) {
  if (bytes < 0) return '−${_size(-bytes)}';
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1048576) return '${(bytes / 1024).toStringAsFixed(1)} KiB';
  if (bytes < 1073741824) return '${(bytes / 1048576).toStringAsFixed(2)} MiB';
  return '${(bytes / 1073741824).toStringAsFixed(2)} GiB';
}

class StorageUsagePage extends StatefulWidget {
  const StorageUsagePage({super.key});
  @override
  State<StorageUsagePage> createState() => _StorageUsagePageState();
}

class _StorageUsagePageState extends State<StorageUsagePage> {
  static const _channel = MethodChannel('easysave/storage_usage');
  bool _busy = false;
  Map<String, int>? _bytes;
  Map<String, int> _counts = {};
  int? _data, _cache;
  int _available = 0, _skipped = 0;
  DateTime? _at;
  UnfinishedDownloads? _downloads;

  @override
  void initState() {
    super.initState();
    _scan();
  }

  @override
  void dispose() {
    if (_busy) _channel.invokeMethod<void>('cancel').catchError((_) {});
    super.dispose();
  }

  Future<void> _scan() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final result = await _channel.invokeMapMethod<String, dynamic>('scan');
      if (!mounted || result == null) return;
      final bytes = Map<String, int>.from(result['bytes'] as Map);
      _counts = Map<String, int>.from(result['counts'] as Map);
      _bytes = bytes;
      _data = result['data'] as int?;
      _cache = result['cache'] as int?;
      _available = result['available'] as int;
      _skipped = result['skipped'] as int;
      _at = DateTime.now();
      try {
        final jobs = await TransferClient().snapshot().timeout(
          const Duration(seconds: 5),
        );
        _downloads = UnfinishedDownloads.match(const [], jobs);
      } catch (_) {
        _downloads = null;
      }
      DevLog.write(
        'STORAGE_USAGE',
        [
          for (final key in _categories.keys) '$key=${bytes[key] ?? 0}',
          'data=${_data ?? -1}',
          'system_cache=${_cache ?? -1}',
          'skipped=$_skipped',
        ].join(' '),
      );
    } catch (_) {
      _bytes = null;
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _clear(String key) async {
    final title = _categories[key]!.$1;
    final messenger = ScaffoldMessenger.of(context);
    if (key == 'original' &&
        DriveBackupCoordinator.instance.activeRestoreCount.value > 0) {
      messenger.showSnackBar(
        const SnackBar(content: Text('正在从云端恢复文件，请在完成后清理')),
      );
      return;
    }
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('清理$title？'),
        content: Text('${_clearable[key]}\n\n不会影响相册中的文件、云端备份和历史记录。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('清理'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted || _busy) return;
    String text;
    try {
      final removed =
          await _channel.invokeMethod<int>('clear', {'category': key}) ?? 0;
      DevLog.write('STORAGE_USAGE', 'clear category=$key bytes=$removed');
      text = removed > 0 ? '已清理 ${_size(removed)}' : '没有可清理的文件，正在使用的文件会保留';
    } catch (_) {
      text = '清理失败，请稍后重试';
    }
    messenger.showSnackBar(SnackBar(content: Text(text)));
    if (mounted) await _scan();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: const Text('存储占用明细'),
      actions: [
        IconButton(
          tooltip: '重新统计',
          onPressed: _busy ? null : _scan,
          icon: const Icon(Icons.refresh),
        ),
      ],
    ),
    body: _busy
        ? const Center(child: CircularProgressIndicator())
        : _bytes == null
        ? const Center(child: Text('统计失败，请点右上角重试'))
        : _details(context, _bytes!),
  );

  Widget _details(BuildContext context, Map<String, int> bytes) {
    final total = bytes.values.fold(0, (a, b) => a + b);
    final keys =
        _categories.keys
            .where((key) => key == 'unknown' || _counts.containsKey(key))
            .toList()
          ..sort((a, b) => (bytes[b] ?? 0).compareTo(bytes[a] ?? 0));
    final theme = Theme.of(context);
    return ListView.builder(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
      itemCount: keys.length + 1,
      itemBuilder: (context, index) {
        if (index == 0) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Card(
                color: theme.colorScheme.primaryContainer,
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('私有文件合计 · ${_at.toString().substring(0, 16)}'),
                      Text(_size(total), style: theme.textTheme.headlineMedium),
                      Text('手机可用 ${_size(_available)}'),
                      const Divider(),
                      if (_data case final data?) ...[
                        Text('系统应用数据 ${_size(data)}（含缓存 ${_size(_cache!)}）'),
                        Text('差值（系统 − 文件） ${_size(data - total)}'),
                      ] else
                        const Text('系统统计不可用，无法计算差值'),
                      if (_skipped > 0) Text('有 $_skipped 项无法读取，合计可能偏小'),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 8),
              Text(
                '可以重新生成或下载的缓存能单独清理。数据库含 WAL、SHM 和回滚日志。系统按占用空间统计，卷、分配方式和统计时间可能造成差异。未计入安装包、公共相册和自选目录备份。',
                style: theme.textTheme.bodySmall,
              ),
              const SizedBox(height: 12),
            ],
          );
        }
        final key = keys[index - 1];
        final (title, hint) = _categories[key]!;
        final value = bytes[key] ?? 0;
        return Padding(
          padding: const EdgeInsets.only(bottom: 10),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // Every title row has the height of the button, so rows with
              // and without one look the same.
              ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 40),
                child: Row(
                  children: [
                    Expanded(
                      child: Row(
                        children: [
                          Flexible(
                            child: Text(
                              title,
                              style: theme.textTheme.titleMedium,
                            ),
                          ),
                          if (_clearable.containsKey(key) && value > 0)
                            TextButton(
                              key: Key('clear_$key'),
                              style: TextButton.styleFrom(
                                minimumSize: const Size(48, 40),
                                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                                visualDensity: VisualDensity.standard,
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 8,
                                ),
                              ),
                              onPressed: () => _clear(key),
                              // The capsule is lower than the tap area.
                              child: Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 12,
                                  vertical: 3,
                                ),
                                decoration: ShapeDecoration(
                                  color: theme.colorScheme.primary.withValues(
                                    alpha: 0.14,
                                  ),
                                  shape: const StadiumBorder(),
                                ),
                                child: const Text('清理'),
                              ),
                            ),
                        ],
                      ),
                    ),
                    Text(_size(value), style: theme.textTheme.titleMedium),
                  ],
                ),
              ),
              LinearProgressIndicator(
                value: total == 0 ? 0 : value / total,
                borderRadius: BorderRadius.circular(4),
              ),
              const SizedBox(height: 6),
              Text(
                '${_counts[key] ?? 0} 个文件 · $hint',
                style: theme.textTheme.bodyMedium,
              ),
              if (key == 'transfers' && _downloads == null)
                const Text('暂时无法读取任务状态')
              else if (key == 'transfers' && _downloads!.paused.isNotEmpty)
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        '${_downloads!.paused.length} 个暂停的下载占用 ${downloadSize(_downloads!.bytes)}',
                      ),
                    ),
                    TextButton(
                      onPressed: () async {
                        await Navigator.push(
                          context,
                          MaterialPageRoute<void>(
                            builder: (_) => const DownloadQueuePage(),
                          ),
                        );
                        if (mounted) await _scan();
                      },
                      child: const Text('去处理'),
                    ),
                  ],
                ),
            ],
          ),
        );
      },
    );
  }
}
