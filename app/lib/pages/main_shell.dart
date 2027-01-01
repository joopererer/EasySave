// Bottom-navigation shell: 解析 / 已保存 / 我的.

import 'dart:async';

import 'package:flutter/material.dart';

import '../core/foreground_checks.dart';
import '../services/auto_free_scheduler.dart';
import '../services/backup/backup_folder_guard.dart';
import '../services/backup/backup_model.dart';
import '../services/backup/backup_service.dart';
import '../services/backup/startup_backup_coordinator.dart';
import '../services/bubble_service.dart';
import '../services/download_manager.dart';
import '../services/drive_backup_state.dart';
import '../services/drive_upload_service.dart';
import '../services/history_rebuild_service.dart';
import '../services/host_bridge.dart';
import '../services/post_jump.dart';
import '../services/queue_log.dart';
import '../services/selection_bar_style.dart';
import '../services/settings.dart';
import '../services/update_service.dart';
import 'auto_free_preview_page.dart';
import 'auto_free_run_page.dart';
import 'backup_restore_page.dart';
import 'download_queue_page.dart';
import 'history_page.dart';
import 'mine_page.dart';
import 'parse_page.dart';
import 'upload_queue_page.dart';

class MainShell extends StatefulWidget {
  const MainShell({super.key});

  /// Resets session throttle for testing.
  static void resetSessionHintForTesting() {
    _MainShellState.hintShownInCurrentSession = false;
  }

  @override
  State<MainShell> createState() => _MainShellState();
}

class _MainShellState extends State<MainShell> with WidgetsBindingObserver {
  int _index = 0;
  bool _historySelectionMode = false;
  final _navigationKey = GlobalKey();
  double? _navigationHeight;
  final _historyKey = GlobalKey<HistoryPageState>();
  final _parseKey = GlobalKey<ParsePageState>();

  static bool hintShownInCurrentSession = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    HostBridge.parseError.addListener(_consumeHostError);
    HostBridge.openRequest.addListener(_consumeHostOpen);
    HostBridge.openRoute.addListener(_consumeHostRoute);
    PostJump.request.addListener(_consumePostJump);
    PostJump.redownload.addListener(_consumePostRedownload);
    DownloadManager.instance.onBatchSuccess.addListener(_checkBackupFolderHint);
    // A cold-start error may already be present before the first frame.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _consumeHostError();
      _consumeHostOpen();
      _consumeHostRoute();
      _checkStartupRestoreGuide();
      // After an update the persisted folder grant may be gone: report it here
      // (banner + log) instead of letting any later save clear the setting.
      unawaited(BackupFolderGuard.instance.refresh(source: 'startup'));
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    ForegroundChecks.drop(this);
    HostBridge.parseError.removeListener(_consumeHostError);
    HostBridge.openRequest.removeListener(_consumeHostOpen);
    HostBridge.openRoute.removeListener(_consumeHostRoute);
    PostJump.request.removeListener(_consumePostJump);
    PostJump.redownload.removeListener(_consumePostRedownload);
    DownloadManager.instance.onBatchSuccess.removeListener(_checkBackupFolderHint);
    super.dispose();
  }

  Future<void> _checkBackupFolderHint() async {
    final batch = DownloadManager.instance.onBatchSuccess.value;
    if (batch == null) return;
    if (hintShownInCurrentSession) return;

    final settings = await AppSettings.load();
    if (settings.backupFolderHintDismissed) return;
    final hasFolder = settings.backupTreeUri != null && settings.backupTreeUri!.isNotEmpty;
    if (hasFolder && settings.autoFolderBackupEnabled) return;

    hintShownInCurrentSession = true;
    if (!mounted) return;

    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Row(
          children: [
            const Expanded(
              child: Text('设置备份文件夹，换机或重装时可恢复记录'),
            ),
            TextButton(
              onPressed: () async {
                ScaffoldMessenger.of(context).hideCurrentSnackBar();
                final s = await AppSettings.load();
                s.backupFolderHintDismissed = true;
                await s.save();
              },
              child: const Text('不再提示'),
            ),
            TextButton(
              onPressed: () {
                ScaffoldMessenger.of(context).hideCurrentSnackBar();
                Navigator.of(context).push(
                  MaterialPageRoute(builder: (_) => const BackupRestorePage()),
                );
              },
              child: const Text('去设置'),
            ),
          ],
        ),
        duration: const Duration(seconds: 8),
      ),
    );
  }

  /// Show a background error on the parse tab, using the same error page as a
  /// manual parse. Consumed once.
  void _consumeHostError() {
    final err = HostBridge.parseError.value;
    if (err == null) return;
    HostBridge.parseError.value = null;
    _select(0);
    _parseKey.currentState?.showExternalError(err.url, err.code, err.message);
  }

  /// Open a url (e.g. the bubble's "打开 EasySave") on the parse tab.
  void _consumeHostOpen() {
    final url = HostBridge.openRequest.value;
    if (url == null || url.isEmpty) return;
    final parsePage = _parseKey.currentState;
    if (parsePage == null) return;
    HostBridge.openRequest.value = null;
    _select(0);
    parsePage.showExternalUrl(url);
  }

  /// Goes back to the saved page and shows the post a queue asked for.
  void _consumePostJump() {
    final post = PostJump.request.value;
    if (post == null || !mounted) return;
    PostJump.request.value = null;
    Navigator.of(context).popUntil((route) => route.isFirst);
    _select(1);
    unawaited(_showQueuePost(post.platform, post.postId, PostJump.from));
  }

  void _consumePostRedownload() {
    final link = PostJump.redownload.value;
    if (link == null || !mounted) return;
    PostJump.redownload.value = null;
    Navigator.of(context).popUntil((route) => route.isFirst);
    _redownloadPost(link);
  }

  void _redownloadPost(String link) {
    _select(0);
    unawaited(_parseKey.currentState?.redownloadHistoryPost(link));
  }

  Future<void> _showQueuePost(
    String platform,
    String postId,
    QueueLog queue,
  ) async {
    var result = 'failed';
    try {
      result = await _historyKey.currentState?.showPost(platform, postId) ??
          result;
    } finally {
      queue.write('jump', result);
    }
  }

  void _consumeHostRoute() {
    final route = HostBridge.openRoute.value;
    if (route == null || route.isEmpty || !mounted) return;
    HostBridge.openRoute.value = null;
    if (route == 'upload_queue') {
      Navigator.of(context).push(
        MaterialPageRoute<void>(builder: (_) => const UploadQueuePage()),
      );
    } else if (route == 'download_queue') {
      Navigator.of(context).push(
        MaterialPageRoute<void>(builder: (_) => const DownloadQueuePage()),
      );
    } else if (route == AutoFreeScheduler.route ||
        route == AutoFreeScheduler.resultRoute) {
      final navigator = Navigator.of(context);
      final page = MaterialPageRoute<void>(
        settings: RouteSettings(name: route),
        builder: (_) => route == AutoFreeScheduler.route
            ? const AutoFreePreviewPage()
            : const AutoFreeRunPage(),
      );
      // A second tap shows fresh counts instead of stacking the page.
      var open = false;
      navigator.popUntil((top) {
        open = top.settings.name == route;
        return true;
      });
      if (open) {
        navigator.pushReplacement(page);
      } else {
        navigator.push(page);
      }
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Pick up downloads that completed while the app was suspended.
    if (state == AppLifecycleState.resumed) {
      ForegroundChecks.run(this, _checkOnReturn);
    }
  }

  void _checkOnReturn() {
    // build 113: event bridges can die (onError/onDone) while the app is
    // backgrounded. Rebuild them if needed and pull a snapshot so any
    // state missed while the bridge was down is backfilled. Both calls
    // early-return when the subscription is still alive.
    unawaited(DriveBackupCoordinator.instance.ensureEventBridge());
    DownloadManager.instance.ensureTransferEventsSubscribed();
    unawaited(
      DownloadManager.instance.reconcile().then(
        (_) => DownloadManager.instance.adoptFinishedTransfers(),
      ),
    );
    // Check Drive changes when the app returns to the foreground.
    unawaited(_reconcileDriveOnResume());
    // Also re-check the parser channel: updates are only fetched in the
    // foreground, and "returned to the app" is the moment a new release can
    // be picked up without waiting for the next cold start. The check itself
    // keeps a minimum interval.
    unawaited(ParserManager.instance.checkForUpdates(trigger: 'resume'));
    unawaited(AutoFreeScheduler.sync(refresh: true));
  }

  Future<void> _reconcileDriveOnResume() async {
    try {
      await DriveUploadService.reconcile(force: false);
    } catch (_) {
      // Platform channel absent / not signed in: next foreground or the
      // cloud-backup page will retry.
    }
  }

  void _select(int i) {
    setState(() => _index = i);
    if (i == 0) _parseKey.currentState?.reload();
    if (i == 1) _historyKey.currentState?.reload();
  }

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<SelectionBarStyle>(
    valueListenable: SelectionBarStyleController.notifier,
    builder: (context, style, _) => _buildScaffold(context, style),
  );

  Widget _buildScaffold(BuildContext context, SelectionBarStyle style) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final height = _navigationKey.currentContext?.size?.height;
      if (height != null && height != _navigationHeight) {
        setState(() => _navigationHeight = height);
      }
    });
    return Scaffold(
      body: Column(
        children: [
          _BackupFolderBanner(onReauthorise: _openBackupPage),
          Expanded(
            child: IndexedStack(
              index: _index,
              children: [
                ParsePage(
                  key: _parseKey,
                  onSeeAll: () => _select(1),
                  isVisible: () => _index == 0,
                  onShowSelf: () => _select(0),
                ),
                HistoryPage(
                  key: _historyKey,
                  isActive: _index == 1,
                  navigationBottomInset: MediaQuery.paddingOf(context).bottom,
                  navigationBarHeight: _navigationHeight,
                  onGoParse: () => _select(0),
                  onRedownloadPost: _redownloadPost,
                  onSelectionModeChanged: (active) {
                    if (mounted) setState(() => _historySelectionMode = active);
                  },
                ),
                MinePage(isActive: _index == 2),
              ],
            ),
          ),
        ],
      ),
      // A–D cover this slot from the page's overlay. Keep the actual nav
      // bar's layout, including its system inset.
      bottomNavigationBar: _historySelectionMode && style == SelectionBarStyle.legacy
          ? null
          : Visibility(
            visible: !_historySelectionMode || _index != 1,
            maintainState: true,
            maintainAnimation: true,
            maintainSize: true,
            child: BottomNavigationBar(
              key: _navigationKey,
              currentIndex: _index,
              onTap: _select,
              items: const [
                BottomNavigationBarItem(icon: Icon(Icons.search), label: '解析'),
                BottomNavigationBarItem(icon: Icon(Icons.history), label: '已保存'),
                BottomNavigationBarItem(icon: Icon(Icons.person), label: '我的'),
              ],
            ),
          ),
    );
  }

  String _formatBackupTime(String isoStr) {
    final dt = DateTime.tryParse(isoStr);
    if (dt == null) return isoStr;
    final y = dt.year.toString().padLeft(4, '0');
    final m = dt.month.toString().padLeft(2, '0');
    final d = dt.day.toString().padLeft(2, '0');
    final h = dt.hour.toString().padLeft(2, '0');
    final min = dt.minute.toString().padLeft(2, '0');
    return '$y-$m-$d $h:$min';
  }

  /// Open the backup settings page (used by the re-authorisation prompt).
  Future<void> _openBackupPage() async {
    await Navigator.of(context).push(
      MaterialPageRoute(builder: (_) => const BackupRestorePage()),
    );
  }

  Future<void> _checkStartupRestoreGuide() async {    // 1. Mandatory check: Is active history empty?
    final isHistoryEmpty = await BackupService.isHistoryEmpty();
    if (!isHistoryEmpty || !mounted) return;

    final coordinatorResult =
        await StartupBackupCoordinator.evaluateAndRunStartupBackup(
      skipAutoBackupExecution: true,
    );

    if (coordinatorResult.decision == StartupRestoreDecision.promptRestore &&
        coordinatorResult.backupFile != null) {
      final file = coordinatorResult.backupFile!;
      String? jsonStr;
      try {
        jsonStr = await file.readAsString();
      } catch (_) {}

      if (jsonStr != null && mounted) {
        BackupPreview? preview;
        try {
          preview = BackupService.previewBackup(jsonStr);
        } catch (_) {}

        final timeStr = preview != null
            ? _formatBackupTime(preview.exportedAt)
            : '未知时间';
        final count = preview?.postCount ?? 0;

        final doRestore = await showDialog<bool>(
          context: context,
          barrierDismissible: false,
          builder: (ctx) => AlertDialog(
            title: const Text('发现备份'),
            content: Text('发现备份（$timeStr、$count 条记录），是否恢复？'),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(ctx).pop(false),
                child: const Text('暂不'),
              ),
              FilledButton(
                onPressed: () => Navigator.of(ctx).pop(true),
                child: const Text('恢复'),
              ),
            ],
          ),
        );

        if (doRestore == true && mounted) {
          final settings = await AppSettings.load();
          final importResult = await BackupService.importBackup(
            jsonStr,
            settings: settings,
            restoreSettings: true,
            checkOverlayPermission: (_) => BubbleService.hasPermission(),
          );

          if (!mounted) return;
          _historyKey.currentState?.reload();

          await showDialog<void>(
            context: context,
            builder: (ctx) => AlertDialog(
              title: const Text('恢复结果'),
              content: Text(
                '恢复完成！\n\n'
                '· 新增记录：${importResult.insertedPosts} 条\n'
                '· 合并记录：${importResult.mergedPosts} 条\n'
                '· 跳过记录：${importResult.skippedPosts} 条\n'
                '· 恢复媒体：${importResult.restoredItems} 项',
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.of(ctx).pop(),
                  child: const Text('确定'),
                ),
              ],
            ),
          );

          if (!mounted) return;
          final askScan = await showDialog<bool>(
            context: context,
            builder: (ctx) => AlertDialog(
              title: const Text('重建扫描'),
              content: const Text('是否立即扫描相册重建媒体关联与文件状态？'),
              actions: [
                TextButton(
                  onPressed: () => Navigator.of(ctx).pop(false),
                  child: const Text('暂不'),
                ),
                FilledButton(
                  onPressed: () => Navigator.of(ctx).pop(true),
                  child: const Text('立即扫描'),
                ),
              ],
            ),
          );

          if (askScan == true && mounted) {
            await _triggerRebuildScan();
          }
        }
      }
      return;
    }

    if (coordinatorResult.decision ==
        StartupRestoreDecision.emptyHistoryNoBackup) {
      final settings = await AppSettings.load();
      if (settings.skipRestoreHint) return;

      if (!mounted) return;
      final choice = await showDialog<String>(
        context: context,
        barrierDismissible: false,
        builder: (ctx) => AlertDialog(
          title: const Text('欢迎使用 EasySave'),
          content: const Text('当前暂无下载记录，你可以选择恢复之前的数据或直接开始使用：'),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop('skip'),
              child: const Text('跳过'),
            ),
            OutlinedButton(
              onPressed: () => Navigator.of(ctx).pop('rebuild'),
              child: const Text('扫描相册重建'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(ctx).pop('restore'),
              child: const Text('从文件恢复'),
            ),
          ],
        ),
      );

      if (choice == 'skip') {
        settings.skipRestoreHint = true;
        await settings.save();
      } else if (choice == 'rebuild') {
        if (mounted) await _triggerRebuildScan();
      } else if (choice == 'restore') {
        if (mounted) {
          await Navigator.of(context).push(
            MaterialPageRoute(builder: (_) => const BackupRestorePage()),
          );
          _historyKey.currentState?.reload();
        }
      }
    }
  }

  Future<void> _triggerRebuildScan() async {
    final settings = await AppSettings.load();
    final usedAlbums = settings.effectiveAlbumNames.toSet();

    if (!mounted) return;
    final progressText = ValueNotifier<String>('准备中…');
    final cancelled = ValueNotifier<bool>(false);

    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        title: const Text('正在扫描相册'),
        content: ValueListenableBuilder<String>(
          valueListenable: progressText,
          builder: (_, val, _) => Text(val),
        ),
        actions: [
          TextButton(
            onPressed: () => cancelled.value = true,
            child: const Text('取消'),
          ),
        ],
      ),
    );

    try {
      final result = await HistoryRebuildService.instance.rebuild(
        albums: usedAlbums,
        includeAllAlbums: false,
        onProgress: (current, total, filename) {
          progressText.value = '已扫描 $current / $total\n$filename';
        },
        isCancelled: () => cancelled.value,
      );

      if (!mounted) return;
      Navigator.of(context).pop(); // dismiss progress dialog
      _historyKey.currentState?.reload();

      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            result.cancelled
                ? '已取消扫描：${result.created} 新增，${result.merged} 合并，${result.skipped} 跳过'
                : '扫描完成：${result.created} 新增，${result.merged} 合并，${result.skipped} 跳过',
          ),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      Navigator.of(context).pop();
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('相册扫描失败：$e')),
      );
    }
  }
}

/// Home-page prompt for a backup folder whose persisted grant is gone.
///
/// It sits above the tabs, keeps the setting (switch and folder name) and
/// re-authorises the *same* directory, so an app update can no longer leave the
/// user with a silently disabled auto backup.
class _BackupFolderBanner extends StatelessWidget {
  const _BackupFolderBanner({required this.onReauthorise});

  final Future<void> Function() onReauthorise;

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: BackupFolderGuard.instance,
      builder: (context, _) {
        final guard = BackupFolderGuard.instance;
        if (!guard.needsReauth) return const SizedBox.shrink();
        final theme = Theme.of(context);
        return Material(
          color: theme.colorScheme.errorContainer,
          child: InkWell(
            onTap: onReauthorise,
            child: SafeArea(
              bottom: false,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                child: Row(
                  children: [
                    Icon(Icons.folder_off_outlined,
                        size: 20, color: theme.colorScheme.onErrorContainer),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Text(
                        guard.pausedBecauseLost
                            ? '备份文件夹授权已失效，自动备份已暂停，点此重新授权'
                            : '备份文件夹授权已失效，点此重新授权',
                        key: const Key('backup_folder_reauth_banner'),
                        style: TextStyle(
                          fontSize: 13,
                          color: theme.colorScheme.onErrorContainer,
                        ),
                      ),
                    ),
                    Text(
                      '重新授权',
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: theme.colorScheme.onErrorContainer,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}
