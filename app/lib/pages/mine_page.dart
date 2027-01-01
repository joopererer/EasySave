import 'dart:async';

// Mine tab: the settings in groups, and their search. [MineItem] lists them.

import 'dart:io';

import 'package:flutter/foundation.dart' show kDebugMode, visibleForTesting;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:package_info_plus/package_info_plus.dart';

import '../core/dev_log.dart';
import '../services/album_name_registry.dart';
import '../services/auth.dart';
import '../services/auto_free_scheduler.dart';
import '../services/badge_style.dart';
import '../services/drive_restore_catalog_service.dart';
import '../services/drive_restore_dry_run.dart';
import '../services/drive_upload_service.dart';
import '../services/history_db.dart';
import '../widgets/backfill_progress.dart';
import '../widgets/auto_free_summary_tile.dart';
import '../widgets/cloud_photo_backup_icon.dart';
import '../widgets/drive_backup_badge.dart';
import '../widgets/shared.dart';
import '../widgets/xhs_login_choices.dart';
import '../services/bubble_service.dart';
import '../services/gallery_locator_service.dart';
import '../services/history_rebuild_service.dart';
import '../services/image_format_preference.dart';
import '../services/provenance_pair.dart';
import '../services/selection_bar_style.dart';
import '../services/backup/saf_service.dart';
import '../services/dev_download_failure.dart';
import '../services/settings.dart';
import '../services/frame_timing_log.dart';
import '../services/tile_service.dart';
import '../services/update_service.dart';
import 'auto_free_settings_page.dart';
import 'backup_restore_page.dart';
import 'cloud_backup_page.dart';
import 'storage_usage_page.dart';
import 'tag_management_page.dart';
import 'failure_log_page.dart';
import 'login_page.dart';
import 'raster_probe_page.dart';
import 'settings_search.dart';
import 'transfer_self_check_page.dart';
import 'transfer_new_pipeline_page.dart';

class MinePage extends StatefulWidget {
  const MinePage({
    super.key,
    this.xhsSessionProbe = probeXhsSessions,
    this.isActive = true,
  });

  final bool isActive;

  final Future<SessionStatus> Function({String entry}) xhsSessionProbe;

  /// Clears temporary `easysave_` entries in [Directory.systemTemp] without
  /// touching persistent app directories such as `filesDir/freed_thumbs`.
  @visibleForTesting
  static Future<int> clearAppTempCache({Directory? tempDir}) async {
    PaintingBinding.instance.imageCache.clear();
    final temp = tempDir ?? Directory.systemTemp;
    var removed = 0;
    try {
      await for (final entity in temp.list()) {
        if (entity.path.contains('easysave_')) {
          try {
            await entity.delete(recursive: true);
            removed++;
          } catch (_) {
            // Best effort per file.
          }
        }
      }
    } catch (_) {
      // Listing temp is best effort.
    }
    return removed;
  }

  @override
  State<MinePage> createState() => _MinePageState();
}

/// Debug builds and `-dev` packages can check for a parser update on demand.
/// [version] is `versionName+buildNumber`.
@visibleForTesting
bool showParserCheckEntry(String version, {bool debug = kDebugMode}) =>
    debug || version.split('+').first.endsWith('-dev');

/// The result line of a check: the same words the log uses.
@visibleForTesting
String parserCheckSummary(ParserCheckOutcome? outcome) {
  if (outcome == null) return '未执行检查';
  final label = switch (outcome.result) {
    'newer' => '已更新到新版本',
    'same' => '已是当前版本',
    'older' => '远端较旧，保留本地版本',
    'skipped' => '未到检查间隔',
    _ => '检查失败',
  };
  final code = outcome.code ?? outcome.reason;
  return [
    label,
    'result=${outcome.result}',
    if (outcome.remoteManifest != null) 'remote=${outcome.remoteManifest}',
    ?code,
  ].join(' · ');
}

class _MinePageState extends State<MinePage> with WidgetsBindingObserver {
  final Map<String, bool> _loggedIn = {for (final p in loginSiteIds) p: false};
  SessionStatus? _xhsStatus;

  /// Platforms being re-checked individually (the initial load checks all).
  final Set<String> _checking = {};
  bool _checkingLogin = true;
  AppSettings _settings = AppSettings();

  /// Whether [_load] already replaced the default snapshot with the stored one.
  /// Saving before that would write every key from the defaults — which used to
  /// switch the external backup folder and its toggle off when a switch on this
  /// page was tapped during startup (the page is built by the shell's
  /// IndexedStack before its async load finishes, and the first cold start
  /// after an update makes that window long).
  bool _settingsLoaded = false;
  bool _checkingParser = false;

  Future<void> _checkParserNow() async {
    final messenger = ScaffoldMessenger.of(context);
    setState(() => _checkingParser = true);
    try {
      await ParserManager.instance.checkForUpdates(
        force: true,
        trigger: 'developer',
      );
    } finally {
      if (mounted) setState(() => _checkingParser = false);
    }
    messenger.showSnackBar(
      SnackBar(
        content: Text(parserCheckSummary(ParserManager.instance.lastOutcome)),
      ),
    );
  }

  Future<void> _runAutoFree({required bool simulateLow}) async {
    final messenger = ScaffoldMessenger.of(context);
    messenger.showSnackBar(const SnackBar(content: Text('正在后台检查…')));
    final outcome = await AutoFreeScheduler.runNow(simulateLow: simulateLow);
    messenger
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(content: Text(AutoFreeScheduler.outcomeText(outcome))),
      );
  }

  Future<void> _scanRevisions() async {
    setState(() => _revisionScan = _scanningRevisions);
    final text = await DriveUploadService.scanRevisions();
    if (mounted) setState(() => _revisionScan = text);
  }

  static const _scanningRevisions = '正在检查，文件较多时需要几分钟…';
  String? _revisionScan;
  String _version = '';
  final _nicknames = <String, String>{};
  Set<String> _lastExpired = const {};
  bool _pendingBubbleEnable = false;
  int _tagCount = 0;
  bool _searching = false;
  final _searchText = TextEditingController();
  bool _advancedOpen = false;
  int _autoFreeVisits = 0;
  final _places = <MineItem, GlobalKey>{};

  /// The setting a search result just led to.
  MineItem? _marked;
  Timer? _markTimer;
  static const _playback = MethodChannel('easysave/playback');
  int? _playbackBytes;
  int _cacheRequest = 0;
  bool _runningRestoreDryRun = false;
  CatalogSyncProgress? _restoreDryRunProgress;
  RestoreDryRunResult? _restoreDryRunResult;
  String? _restoreDryRunError;
  bool _runningShadowRestore = false;
  CatalogSyncProgress? _shadowRestoreProgress;
  ShadowRestoreDiffReport? _shadowRestoreReport;
  String? _shadowRestoreError;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _lastExpired = LoginExpiredBus.expired.value;
    _load();
    if (widget.isActive) unawaited(_refreshPlaybackCache());
    LoginExpiredBus.expired.addListener(_onExpired);
    // Reconcile the bubble toggle with the actual service state on first frame
    // (covers a cold start where the bubble was closed via drag elsewhere).
    WidgetsBinding.instance.addPostFrameCallback((_) => _syncBubbleState());
    // Reconcile while the app stays in the foreground: dragging the bubble to
    // the close zone sends a native push (no lifecycle transition happens).
    BubbleService.startListening();
    BubbleService.stateTick.addListener(_onBubbleTick);
  }

  @override
  void didUpdateWidget(covariant MinePage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.isActive && !oldWidget.isActive) {
      unawaited(_refreshPlaybackCache());
      unawaited(_loadTagCount());
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _markTimer?.cancel();
    _searchText.dispose();
    BubbleService.stateTick.removeListener(_onBubbleTick);
    LoginExpiredBus.expired.removeListener(_onExpired);
    super.dispose();
  }

  /// Native pushed a bubble state change: reconcile the toggle right away.
  void _onBubbleTick() => _syncBubbleState();

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _syncBubbleState();
    }
  }

  /// Keep the bubble toggle in sync with the ACTUAL bubble service. The service
  /// is the source of truth: closing the bubble by dragging it to the close
  /// zone stops the service, and starting/undoing it starts the service, so the
  /// switch always reflects reality regardless of how/where it was changed.
  Future<void> _syncBubbleState() async {
    final granted = await BubbleService.hasPermission();
    if (_pendingBubbleEnable) {
      _pendingBubbleEnable = false;
      if (granted) {
        final started = await BubbleService.start();
        if (!mounted) return;
        setState(() => _settings.bubbleEnabled = started);
        await _saveSettings();
        if (started) await _maybeShowAutostartHint();
      } else {
        // User came back without granting the overlay permission.
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('未授予"显示在其他应用上层"权限，悬浮球未开启')),
        );
      }
      return;
    }
    final running = granted && await BubbleService.isRunning();
    if (!mounted) return;
    if (_settings.bubbleEnabled != running) {
      setState(() => _settings.bubbleEnabled = running);
      await _saveSettings();
    }
  }

  /// One-time hint to allow autostart so the bubble survives a swipe-away.
  Future<void> _maybeShowAutostartHint() async {
    if (_settings.bubbleAutoStartHintShown) return;
    if (!mounted) return;
    setState(() => _settings.bubbleAutoStartHintShown = true);
    await _saveSettings();
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('让悬浮球常驻（建议）'),
        content: const Text(
          '悬浮窗权限已就绪。\n\n'
          '为了让悬浮球在「划掉 App」后仍然显示，请在系统设置里为 EasySave 打开'
          '「自启动 / 后台运行」权限。不同机型路径不同，例如：\n'
          '· 小米：应用设置 → 权限管理 → 自启动\n'
          '· 华为：应用启动管理 → 允许后台活动\n'
          '· OPPO / vivo：自启动管理 / 后台高耗电允许',
        ),
        actions: [
          TextButton(
            onPressed: () {
              Navigator.of(context).pop();
              BubbleService.openAppSettings();
            },
            child: const Text('去设置'),
          ),
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('知道了'),
          ),
        ],
      ),
    );
  }

  Future<void> _toggleBubble(bool v) async {
    if (v) {
      if (!await BubbleService.hasPermission()) {
        _pendingBubbleEnable = true;
        await BubbleService.requestPermission();
        return;
      }
      final started = await BubbleService.start();
      if (!mounted) return;
      setState(() => _settings.bubbleEnabled = started);
      await _saveSettings();
      if (started) await _maybeShowAutostartHint();
    } else {
      await BubbleService.stop();
      if (!mounted) return;
      setState(() => _settings.bubbleEnabled = false);
      await _saveSettings();
    }
  }

  void _onExpired() {
    if (!mounted) return;
    final now = LoginExpiredBus.expired.value;
    final newlyExpired = now.difference(_lastExpired);
    final recovered = _lastExpired.difference(now);
    _lastExpired = now;
    if (newlyExpired.isNotEmpty || recovered.isNotEmpty) {
      setState(() {
        // A parse just proved these stored sessions are dead: show it now.
        for (final p in newlyExpired) {
          _loggedIn[p] = false;
        }
      });
    }
    // "Recovered" means a login succeeded elsewhere (e.g. from the history
    // tab); refresh those rows so the tab isn't stuck on "未登录".
    for (final p in recovered) {
      _refreshPlatform(p);
    }
  }

  Future<void> _refreshPlatform(String platform) async {
    final status = platform == 'xhs'
        ? await widget.xhsSessionProbe(entry: 'mine_refresh')
        : null;
    final ok = status == null
        ? await checkLogin(platform, entry: 'mine_refresh')
        : status == SessionStatus.valid;
    if (!mounted) return;
    if (ok) LoginExpiredBus.clear(platform);
    final account = hasAccountHook(platform)
        ? AccountCache.value(platform) ?? await AccountCache.load(platform)
        : null;
    setState(() {
      _loggedIn[platform] = ok;
      if (platform == 'xhs') _xhsStatus = status;
      if (account != null) _nicknames[platform] = account.nickname ?? '';
    });
  }

  /// Consecutive taps on the version row. Seven of them reveal (or hide) the
  /// 开发者选项 group; the state is persisted in the settings (v1.11 batch 4).
  int _versionTaps = 0;

  Future<void> _onVersionTap() async {
    _versionTaps++;
    if (_versionTaps < 7) return;
    _versionTaps = 0;
    final show = !_settings.developerOptionsVisible;
    setState(() => _settings.developerOptionsVisible = show);
    await _saveSettings();
    if (!mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(show ? '已开启开发者选项' : '已隐藏开发者选项')));
  }

  Future<void> _pickSelectionBarStyle() async {
    final chosen = await showDialog<SelectionBarStyle>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('多选操作栏方案'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (final style in SelectionBarStyle.values)
                RadioListTile<SelectionBarStyle>(
                  key: Key('selection_bar_style_opt_${style.name}'),
                  value: style,
                  groupValue: _settings.selectionBarStyle,
                  title: Text(selectionBarStyleTitle(style)),
                  subtitle: Text(selectionBarStyleDescription(style)),
                  onChanged: (value) => Navigator.of(ctx).pop(value),
                ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('取消'),
          ),
        ],
      ),
    );
    if (chosen == null || !mounted) return;
    setState(() => _settings.selectionBarStyle = chosen);
    SelectionBarStyleController.set(chosen);
    await _saveSettings();
  }

  Future<void> _load() async {
    // Load local-only metadata (settings, developer switch, version) first so
    // the version label renders immediately without waiting for network probes.
    final results = await Future.wait<Object?>([
      AppSettings.load(),
      DevDownloadFailure.refresh(),
      PackageInfo.fromPlatform(),
    ]);
    final settings = results[0] as AppSettings;
    final info = results[2] as PackageInfo;
    if (!mounted) return;
    setState(() {
      _settings = settings;
      _settingsLoaded = true;
      _version = '${info.version}+${info.buildNumber}';
    });

    final states = <String, bool>{};
    SessionStatus? xhsStatus;
    for (final platform in loginSiteIds) {
      if (platform == 'xhs') {
        xhsStatus = await widget.xhsSessionProbe(entry: 'mine_load');
        states[platform] = xhsStatus == SessionStatus.valid;
      } else {
        states[platform] = await checkLogin(platform, entry: 'mine_load');
      }
      _nicknames[platform] = AccountCache.value(platform)?.nickname ?? '';
    }
    if (!mounted) return;
    setState(() {
      _loggedIn.addAll(states);
      _xhsStatus = xhsStatus;
      _checkingLogin = false;
    });

    if (widget.isActive) await _loadTagCount();
  }

  Future<void> _loadTagCount() async {
    try {
      final db = await HistoryDb.instance();
      final catalog = await db.readTagCatalog();
      if (mounted) setState(() => _tagCount = catalog.tags.length);
    } catch (_) {}
  }

  Future<void> _saveSettings() async {
    // Never persist the pre-load default snapshot.
    if (!_settingsLoaded) return;
    await _settings.save();
  }

  /// 「图片格式」: three options, each with what it does (v1.11 batch 3).
  Future<void> _pickImageFormat() async {
    final chosen = await showDialog<ImageFormatPreference>(
      context: context,
      builder: (context) => SimpleDialog(
        title: const Text('图片格式'),
        children: [
          for (final option in ImageFormatPreference.values)
            ListTile(
              key: ValueKey('image_format_${option.name}'),
              selected: _settings.imageFormat == option,
              title: Text(option.label),
              subtitle: Text(option.description),
              trailing: _settings.imageFormat == option
                  ? const Icon(Icons.check)
                  : null,
              onTap: () => Navigator.of(context).pop(option),
            ),
          const Padding(
            padding: EdgeInsets.fromLTRB(16, 4, 16, 12),
            child: Text('目前仅对小红书图片生效', style: TextStyle(fontSize: 12)),
          ),
        ],
      ),
    );
    if (chosen == null || !mounted) return;
    setState(() => _settings.imageFormat = chosen);
    await _saveSettings();
  }

  Future<void> _addTileToControlCenter() async {
    final added = await TileService.addTile();
    if (!mounted) return;
    if (added) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('已添加到控制中心')));
      return;
    }
    // Android 12 and below (or a cancelled dialog): show manual steps.
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('添加到控制中心'),
        content: const Text(
          '1. 从屏幕顶部下拉，展开控制中心\n'
          '2. 点击右上角「编辑」（铅笔图标）\n'
          '3. 找到「EasySave 下载」磁贴，拖到上方控制区\n\n'
          '添加后，复制帖子链接再点磁贴即可后台下载。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('知道了'),
          ),
        ],
      ),
    );
  }

  Future<void> _openLogin(String platform) async {
    String? entryUrl;
    if (platform == 'xhs') {
      entryUrl = await showDialog<String>(
        context: context,
        builder: (context) => SimpleDialog(
          title: const Text('选择登录站点'),
          children: [
            XhsLoginChoices(onSelected: (url) => Navigator.pop(context, url)),
          ],
        ),
      );
      if (entryUrl == null || !mounted) return;
    }
    final ok = await Navigator.of(context).push<bool>(
      MaterialPageRoute<bool>(
        builder: (_) => LoginPage(platform: platform, entryUrl: entryUrl),
      ),
    );
    if (!mounted) return;
    setState(() => _checkingLogin = true);
    // Trust the login page result after a successful flow (it verified the
    // session end-to-end); otherwise re-check the cookie store.
    final status = platform == 'xhs'
        ? await widget.xhsSessionProbe(entry: 'login_return')
        : null;
    final loggedIn = status == null
        ? (ok == true ? true : await checkLogin(platform))
        : status == SessionStatus.valid;
    if (!mounted) return;
    if (loggedIn) {
      LoginExpiredBus.markLoggedIn(platform);
    } else if (platform != 'xhs') {
      LoginExpiredBus.markExpired(platform);
    }
    final account = hasAccountHook(platform)
        ? AccountCache.value(platform) ?? await AccountCache.load(platform)
        : null;
    setState(() {
      _loggedIn[platform] = loggedIn;
      if (platform == 'xhs') _xhsStatus = status;
      if (account != null) _nicknames[platform] = account.nickname ?? '';
      _checkingLogin = false;
    });
  }

  Future<void> _logout(String platform) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('退出登录'),
        content: Text('确定退出${platformLabel(platform)}登录吗？'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('退出'),
          ),
        ],
      ),
    );
    if (confirmed == true) {
      await logout(platform);
      if (!mounted) return;
      setState(() {
        _loggedIn[platform] = false;
        if (platform == 'xhs') _xhsStatus = SessionStatus.invalid;
        _nicknames.remove(platform);
      });
    }
  }

  Future<void> _editText({
    required String title,
    required String initial,
    required ValueChanged<String> onSave,
  }) async {
    final controller = TextEditingController(text: initial);
    final result = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(title),
        content: TextField(controller: controller),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(null),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.of(context).pop(controller.text.trim()),
            child: const Text('保存'),
          ),
        ],
      ),
    );
    if (result != null && result.isNotEmpty && mounted) {
      setState(() => onSave(result));
      await _saveSettings();
    }
  }

  Future<void> _refreshPlaybackCache({bool clear = false}) async {
    final request = ++_cacheRequest;
    int? bytes;
    try {
      bytes = await _playback.invokeMethod<int>(
        clear ? 'clearPlaybackCache' : 'playbackCacheSize',
      );
    } on PlatformException {
      bytes = null;
    } on MissingPluginException {
      bytes = null;
    }
    if (!mounted || request != _cacheRequest) return;
    setState(() => _playbackBytes = bytes);
    if (clear) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(bytes == 0 ? '视频播放缓存已清除' : '视频播放缓存清除失败')),
      );
    }
  }

  Future<void> _clearCache() async {
    final removed = await MinePage.clearAppTempCache();
    if (!mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text('已清理缓存（$removed 个临时文件）')));
  }

  /// Ask which albums the rebuild should scan.
  ///
  /// Used albums are pre-selected; every other album can be added. Scanning
  /// the whole library is offered as an explicit, clearly slower option.
  Future<({Set<String> albums, bool allAlbums})?> _pickRebuildAlbums() async {
    final locator = GalleryLocatorService.instance;
    // Make sure the used-album list is complete before showing it.
    try {
      await AlbumNameRegistry.completeFromHistory(_settings);
      await _saveSettings();
    } catch (e) {
      await DevLog.write(
        'V16DL',
        'WARN: failed to prepare rebuild album names: $e',
        level: DevLogLevel.warn,
      );
    }

    final used = _settings.effectiveAlbumNames;
    if (!mounted) return null;
    var options = await locator.albumOptions();
    var allCount = 0;
    try {
      allCount = await locator.allAlbumCount();
    } catch (e) {
      await DevLog.write(
        'V16DL',
        'WARN: failed to count albums for rebuild picker: $e',
        level: DevLogLevel.warn,
      );
    }
    for (final album in used) {
      if (!options.any(
        (option) => option.name.toLowerCase() == album.toLowerCase(),
      )) {
        options = [...options, (name: album, count: 0)];
      }
    }
    if (!mounted) return null;

    final selected = <String>{...used};
    var allAlbums = false;
    var fixedAuthorized = false;

    final result = await showDialog<({Set<String> albums, bool allAlbums})>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (dialogContext, setLocal) => AlertDialog(
          title: const Text('选择要扫描的相册'),
          content: SizedBox(
            width: double.maxFinite,
            child: ListView(
              shrinkWrap: true,
              children: [
                CheckboxListTile(
                  value: true,
                  onChanged: null,
                  title: Text('Download/EasySave'),
                  subtitle: Text(
                    fixedAuthorized ? '已授权文件夹，始终扫描' : '内容凭证图片，始终扫描',
                  ),
                ),
                TextButton(
                  onPressed: () async {
                    final granted = await _authorizeFixedDirectory();
                    if (dialogContext.mounted && granted) {
                      setLocal(() => fixedAuthorized = true);
                    }
                  },
                  child: const Text('授权 Download/EasySave 文件夹（清除数据后恢复边车）'),
                ),
                for (final option in options)
                  CheckboxListTile(
                    value: selected.contains(option.name),
                    title: Text(option.name),
                    subtitle: Text('${option.count} 张图片'),
                    onChanged: (checked) => setLocal(() {
                      if (checked == true) {
                        selected.add(option.name);
                      } else {
                        selected.remove(option.name);
                      }
                    }),
                  ),
                CheckboxListTile(
                  value: allAlbums,
                  title: const Text('全部相册'),
                  subtitle: Text('较慢，约 $allCount 张图片'),
                  onChanged: (checked) =>
                      setLocal(() => allAlbums = checked == true),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(),
              child: const Text('取消'),
            ),
            TextButton(
              onPressed: () => Navigator.of(
                dialogContext,
              ).pop((albums: selected, allAlbums: allAlbums)),
              child: const Text('开始重建'),
            ),
          ],
        ),
      ),
    );
    return result;
  }

  Future<void> _rebuildHistory() async {
    final selection = await _pickRebuildAlbums();
    if (selection == null || !mounted) return;

    // Show progress dialog
    final progressText = ValueNotifier<String>('准备中…');
    final cancelled = ValueNotifier<bool>(false);
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (context) => AlertDialog(
        title: const Text('正在重建历史'),
        content: ValueListenableBuilder<String>(
          valueListenable: progressText,
          builder: (_, value, _) => Text(value),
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
        albums: selection.albums,
        includeAllAlbums: selection.allAlbums,
        onProgress: (current, total, filename) {
          progressText.value = '已扫描 $current / $total\n$filename';
        },
        isCancelled: () => cancelled.value,
      );

      if (!mounted) return;
      Navigator.of(context).pop(); // Close progress dialog

      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            result.cancelled
                ? '已取消：${result.created} 新建，${result.merged} 合并，${result.readFailures} 读取失败'
                : '已完成：${result.created} 新建，${result.merged} 合并，${result.skipped} 跳过，${result.readFailures} 读取失败，修复命名 ${result.renamedMedia} 项，${result.renameFailures} 修复失败${result.needsFixedDirectoryAccess ? "，请授权固定目录后重试" : ""}',
          ),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      Navigator.of(context).pop(); // Close progress dialog
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('重建失败：$e')));
    }
  }

  Future<bool> _authorizeFixedDirectory() async {
    try {
      final uri = await SafService.pickDirectory();
      if (uri == null) return false;
      return await authorizeFixedRebuildDirectory(uri);
    } catch (e) {
      DevLog.write(
        'HistoryRebuild',
        'stage=directory-authorization exception=${e.runtimeType}',
      );
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('请选择 Download/EasySave 文件夹，其他目录不会被读取')),
        );
      }
      return false;
    }
  }

  Future<void> _backfillMetadata() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('为旧文件补写来源信息'),
        content: const Text(
          '为历史记录中已保存但没有来源信息的文件写入元数据。\n\n'
          '需要相册访问权限。不是由本应用保存的文件，会由系统分批询问是否允许修改，每批最多 100 个。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('开始写入'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    await runBackfillWithProgress(context);
  }

  /// Copy the (already redacted) log file out of the app's private directory
  /// so it can be read with `adb shell cat .../files/v16dl.log`.
  String _formatBackupTime(int epochMs) {
    final dt = DateTime.fromMillisecondsSinceEpoch(epochMs);
    final y = dt.year.toString().padLeft(4, '0');
    final m = dt.month.toString().padLeft(2, '0');
    final d = dt.day.toString().padLeft(2, '0');
    final h = dt.hour.toString().padLeft(2, '0');
    final min = dt.minute.toString().padLeft(2, '0');
    return '$y-$m-$d $h:$min';
  }

  Future<void> _exportLog() async {
    final messenger = ScaffoldMessenger.of(context);
    final path = await DevLog.exportToExternal();
    if (!mounted) return;
    messenger.showSnackBar(
      SnackBar(content: Text(path == null ? '没有可导出的日志' : '日志已导出：$path')),
    );
  }

  Future<void> _clearLog() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('清空日志'),
        content: const Text(
          '确定清空运行日志？关键事件会保留，用于排查问题。此操作不会退出账号或删除下载记录。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('确认清空'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    await DevLog.clear();
    if (mounted)
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('日志已清空')));
  }

  /// Subtitle for a platform row: "已登录" / "未登录", plus a hint when a
  /// parse recently proved the stored session is dead.
  Widget _loginSubtitle(String platform) {
    if (platform == 'xhs' && _xhsStatus == SessionStatus.unknown) {
      return const Text('无法确认登录状态，请检查网络后重试');
    }
    final loggedIn = _loggedIn[platform] ?? false;
    final expired =
        platform != 'xhs' && LoginExpiredBus.expired.value.contains(platform);
    if (expired) {
      return const Text('登录已失效，请重新登录', style: TextStyle(color: Colors.orange));
    }
    if (platform == 'xhs' && loggedIn) {
      return FutureBuilder<Map<String, SessionStatus>>(
        future: loadXhsDomainStatuses(),
        builder: (context, snapshot) {
          final domains =
              snapshot.data?.entries
                  .where((entry) => entry.value == SessionStatus.valid)
                  .map((entry) => entry.key)
                  .join('、') ??
              '';
          return Text(
            domains.isEmpty ? '已登录' : '已登录（$domains）',
            style: const TextStyle(color: Colors.green),
          );
        },
      );
    }
    if (loggedIn && (_nicknames[platform] ?? '').trim().isNotEmpty) {
      return Text(
        '已登录（${_nicknames[platform]!.trim()}）',
        style: const TextStyle(color: Colors.green),
      );
    }
    return Text(
      loggedIn ? '已登录' : '未登录',
      style: TextStyle(color: loggedIn ? Colors.green : Colors.grey),
    );
  }

  @override
  Widget build(BuildContext context) => PopScope(
    // The shell keeps this page alive behind the other tabs.
    canPop: !_searching || !widget.isActive,
    onPopInvokedWithResult: (didPop, _) {
      if (!didPop) _closeSearch();
    },
    child: Scaffold(
      appBar: _searching
          ? _searchBar()
          : AppBar(
              title: const Text('我的'),
              actions: [
                IconButton(
                  key: const Key('mine_search'),
                  tooltip: '搜索设置',
                  icon: const Icon(Icons.search),
                  onPressed: () => setState(() => _searching = true),
                ),
              ],
            ),
      body: Stack(
        fit: StackFit.expand,
        children: [
          // Keeps its place while the results cover it.
          Offstage(offstage: _searching, child: _settingsList()),
          if (_searching)
            ValueListenableBuilder(
              valueListenable: _searchText,
              builder: (context, value, _) => SettingsResults(
                query: value.text,
                shown: _isShown,
                onOpen: _openHit,
              ),
            ),
        ],
      ),
    ),
  );

  AppBar _searchBar() => AppBar(
    leading: BackButton(onPressed: _closeSearch),
    title: TextField(
      controller: _searchText,
      autofocus: true,
      textInputAction: TextInputAction.search,
      decoration: const InputDecoration(
        hintText: '搜索设置',
        border: InputBorder.none,
      ),
    ),
    actions: [
      IconButton(
        tooltip: '清除',
        icon: const Icon(Icons.close),
        onPressed: _searchText.clear,
      ),
    ],
  );

  void _closeSearch() {
    _searchText.clear();
    setState(() => _searching = false);
  }

  /// Whether the page shows [item] now, or would with 高级 unfolded.
  bool _isShown(MineItem item) => switch (item) {
    MineItem.parserCheck ||
    MineItem.autoFreeRun ||
    MineItem.autoFreeLow ||
    MineItem.revisionScan =>
      _settings.developerOptionsVisible && showParserCheckEntry(_version),
    MineItem.rasterProbe =>
      _settings.developerOptionsVisible && _settings.recordFrameTiming,
    _ =>
      item.section != MineSection.developer ||
          _settings.developerOptionsVisible,
  };

  Future<void> _openCloudBackup() async {
    await Navigator.of(
      context,
    ).push<void>(MaterialPageRoute(builder: (_) => const CloudBackupPage()));
    await _load();
  }

  Future<void> _openLocalBackup() async {
    await Navigator.of(
      context,
    ).push<void>(MaterialPageRoute(builder: (_) => const BackupRestorePage()));
    await _load();
  }

  Future<void> _openStorageUsage() => Navigator.of(
    context,
  ).push<void>(MaterialPageRoute(builder: (_) => const StorageUsagePage()));

  Future<void> _openHit(SettingsHit hit) async {
    FocusManager.instance.primaryFocus?.unfocus();
    if (hit.item case final item?) return _reveal(item);
    // The results stay for the way back.
    switch (hit.page) {
      case MineItem.cloudBackup:
        await _openCloudBackup();
      case MineItem.autoFree:
        await Navigator.of(context).push<void>(
          MaterialPageRoute(builder: (_) => const AutoFreeSettingsPage()),
        );
        // The summary reads its state again.
        if (mounted) setState(() => _autoFreeVisits++);
      case MineItem.localBackup:
        await _openLocalBackup();
      case MineItem.storageUsage:
        await _openStorageUsage();
      default:
    }
  }

  /// Shows [item] on the page and marks it. It is not tapped: the user decides
  /// what to do with it.
  Future<void> _reveal(MineItem item) async {
    _closeSearch();
    if (item.section == MineSection.advanced) {
      setState(() => _advancedOpen = true);
    }
    await WidgetsBinding.instance.endOfFrame;
    if (!mounted) return;
    final place = _places[item]?.currentContext;
    if (place == null || !place.mounted) return;
    unawaited(Scrollable.ensureVisible(place, alignment: 0.3));
    _markTimer?.cancel();
    setState(() => _marked = item);
    _markTimer = Timer(const Duration(milliseconds: 1500), () {
      if (mounted) setState(() => _marked = null);
    });
  }

  Widget _spot(MineItem item, Widget child) => AnimatedContainer(
    key: _places[item] ??= GlobalKey(debugLabel: item.name),
    duration: const Duration(milliseconds: 200),
    foregroundDecoration: BoxDecoration(
      borderRadius: BorderRadius.circular(12),
      border: Border.all(
        color: _marked == item
            ? Theme.of(context).colorScheme.primary
            : Colors.transparent,
        width: 2,
      ),
    ),
    child: child,
  );

  // Not lazy: the search jumps to any of them.
  Widget _settingsList() => SingleChildScrollView(
    padding: const EdgeInsets.all(16),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _GroupTitle(MineSection.accounts.title),
        _spot(
          MineItem.accounts,
          Card(
            child: Column(
              children: [
                for (final platform in loginSiteIds)
                  if (_checkingLogin || _checking.contains(platform))
                    ListTile(
                      leading: PlatformIcon(platform: platform),
                      title: Text(platformLabel(platform)),
                      subtitle: const Text('检查中…'),
                      trailing: const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      ),
                    )
                  else
                    ListTile(
                      leading: PlatformIcon(platform: platform),
                      title: Text(platformLabel(platform)),
                      subtitle: _loginSubtitle(platform),
                      trailing:
                          platform == 'xhs' &&
                              _xhsStatus == SessionStatus.unknown
                          // A session cookie exists but its page state could
                          // not be read: re-check this platform only, or log in.
                          ? Wrap(
                              children: [
                                TextButton(
                                  onPressed: () async {
                                    setState(() => _checking.add(platform));
                                    try {
                                      await _refreshPlatform(platform);
                                    } finally {
                                      if (mounted)
                                        setState(
                                          () => _checking.remove(platform),
                                        );
                                    }
                                  },
                                  child: const Text('重新检查'),
                                ),
                                TextButton(
                                  onPressed: () => _openLogin(platform),
                                  child: const Text('去登录'),
                                ),
                              ],
                            )
                          : platform == 'xhs' && (_loggedIn[platform] ?? false)
                          ? Wrap(
                              children: [
                                TextButton(
                                  onPressed: () => _openLogin(platform),
                                  child: const Text('登录站点'),
                                ),
                                TextButton(
                                  onPressed: () => _logout(platform),
                                  child: const Text('退出登录'),
                                ),
                              ],
                            )
                          : (_loggedIn[platform] ?? false)
                          ? TextButton(
                              onPressed: () => _logout(platform),
                              child: const Text('退出登录'),
                            )
                          : TextButton(
                              onPressed: () => _openLogin(platform),
                              child: const Text('去登录'),
                            ),
                    ),
              ],
            ),
          ),
        ),
        _GroupTitle(MineSection.cloud.title),
        Card(
          child: Column(
            children: [
              _spot(
                MineItem.cloudBackup,
                ListTile(
                  key: const Key('mine_cloud_backup_entry'),
                  leading: const CloudPhotoBackupIcon(),
                  title: const Text('云备份与释放'),
                  subtitle: const Text('自动备份到 Google Drive'),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: _openCloudBackup,
                ),
              ),
              _spot(
                MineItem.autoFree,
                AutoFreeSummaryTile(
                  key: ValueKey(_autoFreeVisits),
                  active: widget.isActive,
                ),
              ),
              _spot(
                MineItem.storageUsage,
                ListTile(
                  title: const Text('存储占用明细'),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: _openStorageUsage,
                ),
              ),
            ],
          ),
        ),
        _GroupTitle(MineSection.download.title),
        Card(
          child: Column(
            children: [
              _spot(
                MineItem.imageFormat,
                ListTile(
                  key: const ValueKey('image_format_setting'),
                  title: const Text('图片格式'),
                  subtitle: Text(
                    '${_settings.imageFormat.label} · '
                    '${_settings.imageFormat.description}\n'
                    '目前仅对小红书图片生效',
                  ),
                  isThreeLine: true,
                  trailing: const Icon(Icons.chevron_right),
                  onTap: _pickImageFormat,
                ),
              ),
              _spot(
                MineItem.clipboard,
                SwitchListTile(
                  title: const Text('自动检测剪贴板'),
                  value: _settings.autoClipboard,
                  onChanged: (v) async {
                    setState(() => _settings.autoClipboard = v);
                    await _saveSettings();
                  },
                ),
              ),
              _spot(
                MineItem.albumName,
                ListTile(
                  title: const Text('相册名称'),
                  subtitle: Text(_settings.effectiveAlbumNames.join(' / ')),
                  onTap: () => _editText(
                    title: '相册名称',
                    initial: _settings.albumName,
                    onSave: (v) {
                      // Renaming must not lose the old album: the files are
                      // still there, so the rebuild keeps looking in it.
                      _settings.rememberAlbum(_settings.albumName);
                      _settings.albumName = v;
                      _settings.rememberAlbum(v);
                    },
                  ),
                ),
              ),
              _spot(
                MineItem.captionTxt,
                SwitchListTile(
                  title: const Text('同时保存文案为 txt'),
                  value: _settings.saveCaptionTxt,
                  onChanged: (v) async {
                    setState(() => _settings.saveCaptionTxt = v);
                    await _saveSettings();
                  },
                ),
              ),
            ],
          ),
        ),
        _GroupTitle(MineSection.shortcuts.title),
        Card(
          child: Column(
            children: [
              _spot(
                MineItem.bubble,
                Column(
                  children: [
                    SwitchListTile(
                      title: const Text('悬浮球'),
                      subtitle: Text(
                        _settings.bubbleEnabled
                            ? '已开启，可拖动吸附到屏幕边缘'
                            : '复制链接后点气泡即可后台下载',
                      ),
                      value: _settings.bubbleEnabled,
                      onChanged: _toggleBubble,
                    ),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                      child: Text(
                        '点气泡后，长按“全部下载”可以先选标签再下载。',
                        style: TextStyle(
                          fontSize: 12,
                          color: Theme.of(context).colorScheme.outline,
                        ),
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                      child: Text(
                        '部分手机（如 MIUI）需在系统设置中允许 EasySave 自启动，重启手机后悬浮球才会自动出现；否则打开一次 EasySave 即可恢复。',
                        style: TextStyle(
                          fontSize: 12,
                          color: Theme.of(context).colorScheme.outline,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              _spot(
                MineItem.bubbleHide,
                SwitchListTile(
                  title: const Text('闲置时贴边隐藏'),
                  subtitle: Text(
                    _settings.bubbleAutoHide
                        ? '闲置 2.5 秒后贴边半隐藏，透明度降为 60%'
                        : '保持贴边完整显示，80% 透明度',
                  ),
                  value: _settings.bubbleAutoHide,
                  onChanged: _settings.bubbleEnabled
                      ? (v) async {
                          setState(() => _settings.bubbleAutoHide = v);
                          await _saveSettings();
                          await BubbleService.updateAutoHide(v);
                        }
                      : null,
                ),
              ),
              _spot(
                MineItem.bubblePreview,
                SwitchListTile(
                  title: const Text('大图预览常驻'),
                  subtitle: Text(
                    _settings.bubblePreviewSticky
                        ? '长按缩略图弹出常驻大图/视频预览，点击关闭'
                        : '按住缩略图预览，松手即关闭',
                  ),
                  value: _settings.bubblePreviewSticky,
                  onChanged: _settings.bubbleEnabled
                      ? (v) async {
                          setState(() => _settings.bubblePreviewSticky = v);
                          await _saveSettings();
                        }
                      : null,
                ),
              ),
              _spot(
                MineItem.backgroundToast,
                SwitchListTile(
                  title: const Text('后台下载结果提示'),
                  subtitle: const Text('用 Toast 显示准备、开始、结果'),
                  value: _settings.backgroundToast,
                  onChanged: (v) async {
                    setState(() => _settings.backgroundToast = v);
                    await _saveSettings();
                  },
                ),
              ),
              _spot(
                MineItem.controlTile,
                ListTile(
                  title: const Text('添加到控制中心'),
                  subtitle: const Text('复制链接后点磁贴即可后台下载'),
                  onTap: _addTileToControlCenter,
                ),
              ),
            ],
          ),
        ),
        _GroupTitle(MineSection.library.title),
        Card(
          child: Column(
            children: [
              _spot(
                MineItem.tags,
                ListTile(
                  leading: const Icon(Icons.label_outline),
                  title: const Text('标签管理'),
                  subtitle: Text('$_tagCount 个标签'),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () async {
                    await TagManagementPage.open(context);
                    if (mounted) await _loadTagCount();
                  },
                ),
              ),
              _spot(
                MineItem.localBackup,
                ListTile(
                  leading: const Icon(Icons.import_export),
                  title: const Text('本地备份与恢复'),
                  subtitle: Text(
                    _settings.lastBackupTime != null
                        ? '导出备份文件，或从文件恢复 · 上次：${_formatBackupTime(_settings.lastBackupTime!)}'
                        : '导出备份文件，或从文件恢复',
                  ),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: _openLocalBackup,
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 12),
        Card(
          child: Column(
            children: [
              ListTile(
                key: const Key('mine_advanced'),
                title: Text(MineSection.advanced.title),
                subtitle: const Text('来源信息、重建历史、缓存、日志'),
                trailing: Icon(
                  _advancedOpen ? Icons.expand_less : Icons.expand_more,
                ),
                onTap: () => setState(() => _advancedOpen = !_advancedOpen),
              ),
              if (_advancedOpen) ...[
                const _SubTitle('来源信息与历史'),
                _spot(
                  MineItem.provenance,
                  SwitchListTile(
                    title: const Text('保存来源信息（图片和视频）'),
                    subtitle: const Text('下载的图片和视频中会记录来源链接、作者和标题，方便以后整理和溯源'),
                    value: _settings.saveProvenanceInImages,
                    onChanged: (v) async {
                      setState(() => _settings.saveProvenanceInImages = v);
                      await _saveSettings();
                    },
                  ),
                ),
                _spot(
                  MineItem.fileName,
                  ListTile(
                    title: const Text('文件名格式'),
                    subtitle: const Text('帖子ID_序号.扩展名'),
                  ),
                ),
                _spot(
                  MineItem.rebuildHistory,
                  ListTile(
                    title: const Text('从相册重建历史'),
                    subtitle: const Text('扫描相册中的图片，读取来源信息'),
                    onTap: _rebuildHistory,
                  ),
                ),
                _spot(
                  MineItem.backfill,
                  ListTile(
                    title: const Text('为旧文件补写来源信息'),
                    subtitle: const Text('为已保存但没有来源信息的文件写入元数据'),
                    onTap: _backfillMetadata,
                  ),
                ),
                const _SubTitle('缓存'),
                _spot(
                  MineItem.clearCache,
                  ListTile(title: const Text('清除缓存'), onTap: _clearCache),
                ),
                _spot(
                  MineItem.clearPlayback,
                  ListTile(
                    title: const Text('清除视频播放缓存'),
                    subtitle: Text(
                      _playbackBytes == null
                          ? '上限 128 MiB'
                          : '已用 ${_formatBytes(_playbackBytes!)} · 上限 128 MiB',
                    ),
                    onTap: () => _refreshPlaybackCache(clear: true),
                  ),
                ),
                const _SubTitle('日志'),
                _spot(
                  MineItem.failureLogs,
                  ListTile(
                    key: const Key('failure_logs_entry'),
                    title: const Text('下载失败日志'),
                    subtitle: const Text('下载批次失败时自动保存的脱敏日志，可查看与导出'),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () => openFailureLogs(context),
                  ),
                ),
                _spot(
                  MineItem.clearLog,
                  ListTile(title: const Text('清空日志'), onTap: _clearLog),
                ),
              ],
            ],
          ),
        ),
        _GroupTitle(MineSection.about.title),
        Card(
          child: Column(
            children: [
              _spot(
                MineItem.version,
                ListTile(
                  key: const Key('version_entry'),
                  title: const Text('版本号'),
                  subtitle: Text(
                    _settings.developerOptionsVisible
                        ? '$_version · 开发者选项已开启'
                        : _version,
                  ),
                  onTap: _onVersionTap,
                ),
              ),
              _spot(
                MineItem.parserVersion,
                ListTile(
                  title: const Text('解析器版本'),
                  subtitle: Text(
                    '${ParserManager.instance.activeVersion} (${ParserManager.instance.activeSourceLabel})',
                  ),
                  trailing: IconButton(
                    icon: const Icon(Icons.refresh, size: 20),
                    tooltip: '检查更新',
                    onPressed: () async {
                      final messenger = ScaffoldMessenger.of(context);
                      messenger.showSnackBar(
                        const SnackBar(content: Text('正在检查解析器更新…')),
                      );
                      final updated = await ParserManager.instance
                          .checkForUpdates(force: true, trigger: 'manual');
                      if (!mounted) return;
                      setState(() {});
                      messenger.showSnackBar(
                        SnackBar(
                          content: Text(updated ? '解析器已更新到最新版本' : '当前已是最新解析器'),
                        ),
                      );
                    },
                  ),
                ),
              ),
              _spot(
                MineItem.exportLog,
                ListTile(
                  title: const Text('导出日志'),
                  subtitle: const Text('调试用：把脱敏后的运行日志复制到可读取目录'),
                  onTap: _exportLog,
                ),
              ),
            ],
          ),
        ),
        if (_settings.developerOptionsVisible) ...[
          _GroupTitle(MineSection.developer.title),
          Card(
            child: Column(
              children: [
                ListTile(
                  title: const Text('开发者选项'),
                  subtitle: const Text('连点版本号七次可隐藏此分组'),
                  dense: true,
                ),
                if (showParserCheckEntry(_version))
                  _spot(
                    MineItem.parserCheck,
                    ListTile(
                      key: const Key('dev_parser_check'),
                      title: const Text('立即检查解析器更新'),
                      subtitle: const Text('跳过 6 小时间隔，仅开发包可见'),
                      enabled: !_checkingParser,
                      onTap: _checkParserNow,
                    ),
                  ),
                if (showParserCheckEntry(_version)) ...[
                  _spot(
                    MineItem.autoFreeRun,
                    ListTile(
                      key: const Key('dev_auto_free_run'),
                      title: const Text('立即运行后台检查'),
                      subtitle: const Text('自动释放提醒：跳过调度和冷却，仅开发包可见'),
                      onTap: () => _runAutoFree(simulateLow: false),
                    ),
                  ),
                  _spot(
                    MineItem.autoFreeLow,
                    ListTile(
                      key: const Key('dev_auto_free_low'),
                      title: const Text('模拟低空间触发'),
                      subtitle: const Text('自动释放提醒：假定空间不足，遵守 24 小时冷却，仅开发包可见'),
                      onTap: () => _runAutoFree(simulateLow: true),
                    ),
                  ),
                  _spot(
                    MineItem.revisionScan,
                    ListTile(
                      key: const Key('dev_revision_scan'),
                      title: const Text('检查云端文件历史版本'),
                      subtitle: Text(_revisionScan ?? '只统计数量，不下载、不修改文件，仅开发包可见'),
                      enabled: _revisionScan != _scanningRevisions,
                      onTap: _scanRevisions,
                    ),
                  ),
                ],
                _spot(
                  MineItem.frameTiming,
                  SwitchListTile(
                    title: const Text('记录帧耗时'),
                    value: _settings.recordFrameTiming,
                    onChanged: (enabled) async {
                      setState(() => _settings.recordFrameTiming = enabled);
                      FrameTimingLog.instance.setEnabled(enabled);
                      await _saveSettings();
                    },
                  ),
                ),
                if (_settings.recordFrameTiming)
                  _spot(
                    MineItem.rasterProbe,
                    ListTile(
                      key: const Key('dev_raster_probe'),
                      title: const Text('光栅化对照'),
                      subtitle: Text(FrameTimingLog.instance.probe.value.label),
                      trailing: const Icon(Icons.chevron_right),
                      onTap: () async {
                        await Navigator.push(
                          context,
                          MaterialPageRoute<void>(
                            builder: (_) => const RasterProbePage(),
                          ),
                        );
                        if (mounted) setState(() {});
                      },
                    ),
                  ),
                    // The next download batch fails its first file on purpose,
                    // once, so that a phone can produce a failure snapshot. The
                    // flag is stored, so every engine that starts one sees it.
                _spot(
                  MineItem.simulateFailure,
                  SwitchListTile(
                    key: const Key('simulate_download_failure'),
                    title: const Text('下一次下载模拟失败'),
                    subtitle: const Text(
                      '开发者开关：下一个下载批次的第一个文件在写入相册前模拟失败，'
                      '仅生效一次。重启 App 后仍保持开启，触发一次或手动关闭后清除',
                    ),
                    value: DevDownloadFailure.armed,
                    onChanged: (on) {
                      if (on) {
                        DevDownloadFailure.arm();
                      } else {
                        DevDownloadFailure.disarm();
                      }
                      setState(() {});
                    },
                  ),
                ),
                _spot(
                  MineItem.manualResume,
                  SwitchListTile(
                    key: const Key('manual_resume_only_on_disconnect'),
                    title: const Text('断网不自动续传（停在「点继续」）'),
                    subtitle: const Text(
                      '开发者开关：大文件断网时不发起自动续传，直接停在「下载中断，点继续」，'
                      '用户点继续时走「暂停 → 继续」路径。',
                    ),
                    value: _settings.manualResumeOnlyOnDisconnect,
                    onChanged: (on) async {
                      setState(
                        () => _settings.manualResumeOnlyOnDisconnect = on,
                      );
                      await _saveSettings();
                    },
                  ),
                ),
                _spot(
                  MineItem.legacyPipeline,
                  SwitchListTile(
                    key: const Key('use_new_transfer_pipeline_switch'),
                    title: const Text('使用旧下载链路（回退用）'),
                    subtitle: const Text(
                      '主界面与悬浮球下载默认由后台 TransferService 驱动，开启则回退旧链路',
                    ),
                    value: _settings.useLegacyPipeline,
                    onChanged: (useLegacy) async {
                      setState(() => _settings.useLegacyPipeline = useLegacy);
                      await _saveSettings();
                    },
                  ),
                ),
                // build 105: three cloud-backup badge designs, switched live.
                _spot(
                  MineItem.badgeStyle,
                  ListTile(
                    key: const Key('backup_badge_style_tile'),
                    title: const Text('备份角标样式'),
                    subtitle: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(switch (_settings.backupBadgeStyle) {
                          BadgeStyle.a => 'A · 白云 + 彩色符号',
                          BadgeStyle.b => 'B · 整朵云着色（默认）',
                          BadgeStyle.c => 'C · 实心圆标',
                        }),
                        const SizedBox(height: 6),
                        const Wrap(
                          spacing: 6,
                          runSpacing: 4,
                          children: [
                            DriveBackupBadge(state: DriveBackupState.done),
                            DriveBackupBadge(state: DriveBackupState.uploading),
                            DriveBackupBadge(
                              state: DriveBackupState.cloudMissing,
                            ),
                            DriveBackupBadge(state: DriveBackupState.cloudOnly),
                            DriveBackupBadge(state: DriveBackupState.restoring),
                          ],
                        ),
                      ],
                    ),
                    trailing: SegmentedButton<BadgeStyle>(
                      segments: const [
                        ButtonSegment(value: BadgeStyle.a, label: Text('A')),
                        ButtonSegment(value: BadgeStyle.b, label: Text('B')),
                        ButtonSegment(value: BadgeStyle.c, label: Text('C')),
                      ],
                      selected: {_settings.backupBadgeStyle},
                      showSelectedIcon: false,
                      style: const ButtonStyle(
                        visualDensity: VisualDensity.compact,
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                      onSelectionChanged: (selection) async {
                        final style = selection.first;
                        setState(() => _settings.backupBadgeStyle = style);
                        // Takes effect immediately, no restart.
                        BadgeStyleController.set(style);
                        await _saveSettings();
                      },
                    ),
                  ),
                ),
                _spot(
                  MineItem.selectionBar,
                  ListTile(
                    key: const Key('selection_bar_style_tile'),
                    title: const Text('多选操作栏方案'),
                    subtitle: Text(
                      selectionBarStyleTitle(_settings.selectionBarStyle),
                    ),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: _pickSelectionBarStyle,
                  ),
                ),
                _spot(
                  MineItem.transferCheck,
                  ListTile(
                    key: const Key('transfer_service_self_check'),
                    title: const Text('传输服务自检'),
                    subtitle: const Text(
                      '入队 3 个 FakeWorker 任务并实时查看 [XFER] 转移日志',
                    ),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () {
                      Navigator.of(context).push(
                        MaterialPageRoute(
                          builder: (_) => const TransferSelfCheckPage(),
                        ),
                      );
                    },
                  ),
                ),
                _spot(
                  MineItem.transferTest,
                  ListTile(
                    key: const Key('transfer_new_pipeline_test'),
                    title: const Text('新链路下载测试'),
                    subtitle: const Text(
                      '使用 OkHttp 与续传协议下载小红书或 IG 媒体到 transfers/',
                    ),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () {
                      Navigator.of(context).push(
                        MaterialPageRoute(
                          builder: (_) => const TransferNewPipelinePage(),
                        ),
                      );
                    },
                  ),
                ),
                _spot(
                  MineItem.restoreDryRun,
                  ListTile(
                    key: const Key('restore_dryrun_tile'),
                    title: const Text('恢复预演（只读）'),
                    subtitle: Text(
                      _runningRestoreDryRun && _restoreDryRunProgress != null
                          ? _restoreDryRunProgress!.displayLabel
                          : '读取 Drive posts/*.json 与媒体清单，与本地历史和相册对比（不写入任何数据）',
                    ),
                    trailing: _runningRestoreDryRun
                        ? const SizedBox(
                            width: 20,
                            height: 20,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.play_arrow_outlined),
                    onTap: _runningRestoreDryRun ? null : _runRestoreDryRun,
                  ),
                ),
                if (_restoreDryRunError != null)
                  Padding(
                    key: const Key('restore_dryrun_error'),
                    padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                    child: Align(
                      alignment: Alignment.centerLeft,
                      child: Text(
                        _restoreDryRunError!,
                        style: TextStyle(
                          color: Theme.of(context).colorScheme.error,
                          fontSize: 12,
                        ),
                      ),
                    ),
                  ),
                if (_restoreDryRunResult != null)
                  _RestoreDryRunStatsPanel(
                    key: const Key('restore_dryrun_stats'),
                    result: _restoreDryRunResult!,
                    formatBytes: _formatBytes,
                  ),
                _spot(
                  MineItem.restoreShadow,
                  ListTile(
                    key: const Key('restore_shadow_button'),
                    leading: const Icon(Icons.layers_outlined),
                    title: const Text('恢复到影子库'),
                    subtitle: Text(
                      _runningShadowRestore && _shadowRestoreProgress != null
                          ? _shadowRestoreProgress!.displayLabel
                          : '重建至独立影子库 history_restore_shadow.db 并输出差异报告（不写真实库）',
                    ),
                    trailing: _runningShadowRestore
                        ? const SizedBox(
                            width: 20,
                            height: 20,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.play_arrow_outlined),
                    onTap: _runningShadowRestore ? null : _runShadowRestore,
                  ),
                ),
                if (_shadowRestoreError != null)
                  Padding(
                    key: const Key('restore_shadow_error'),
                    padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                    child: Align(
                      alignment: Alignment.centerLeft,
                      child: Text(
                        _shadowRestoreError!,
                        style: TextStyle(
                          color: Theme.of(context).colorScheme.error,
                          fontSize: 12,
                        ),
                      ),
                    ),
                  ),
                if (_shadowRestoreReport != null)
                  _ShadowRestoreDiffPanel(
                    key: const Key('restore_shadow_stats'),
                    report: _shadowRestoreReport!,
                  ),
              ],
            ),
          ),
        ],
      ],
    ),
  );

  Future<void> _runRestoreDryRun() async {
    setState(() {
      _runningRestoreDryRun = true;
      _restoreDryRunProgress = const CatalogSyncProgress(stage: 'listing');
      _restoreDryRunError = null;
    });
    try {
      final result = await DriveRestoreDryRunService.run(
        onProgress: (progress) {
          if (!mounted) {
            return;
          }
          setState(() {
            _restoreDryRunProgress = progress;
          });
        },
      );
      if (!mounted) {
        return;
      }
      setState(() {
        _restoreDryRunResult = result;
        _restoreDryRunProgress = null;
        _runningRestoreDryRun = false;
      });
    } on PlatformException catch (e) {
      if (!mounted) {
        return;
      }
      final message = switch (e.code) {
        'not_signed_in' => '请先在「我的 → 云备份」连接 Google Drive',
        'missing_scope' || 'needs_auth' => 'Google Drive 授权已失效，请重新授权后再试',
        _ => e.message?.isNotEmpty == true ? e.message! : e.code,
      };
      setState(() {
        _restoreDryRunError = message;
        _restoreDryRunProgress = null;
        _runningRestoreDryRun = false;
      });
    } catch (e) {
      if (!mounted) {
        return;
      }
      setState(() {
        _restoreDryRunError = '预演失败：$e';
        _restoreDryRunProgress = null;
        _runningRestoreDryRun = false;
      });
    }
  }

  Future<void> _runShadowRestore() async {
    setState(() {
      _runningShadowRestore = true;
      _shadowRestoreProgress = const CatalogSyncProgress(stage: 'listing');
      _shadowRestoreError = null;
    });
    try {
      final report = await DriveRestoreCatalogService.restoreToShadow(
        onProgress: (progress) {
          if (!mounted) return;
          setState(() {
            _shadowRestoreProgress = progress;
          });
        },
      );
      if (!mounted) return;
      setState(() {
        _shadowRestoreReport = report;
        _shadowRestoreProgress = null;
        _runningShadowRestore = false;
      });
    } on PlatformException catch (e) {
      if (!mounted) return;
      final message = switch (e.code) {
        'not_signed_in' => '请先在「我的 → 云备份」连接 Google Drive',
        'missing_scope' || 'needs_auth' => 'Google Drive 授权已失效，请重新授权后再试',
        _ => e.message?.isNotEmpty == true ? e.message! : e.code,
      };
      setState(() {
        _shadowRestoreError = message;
        _shadowRestoreProgress = null;
        _runningShadowRestore = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _shadowRestoreError = '影子库恢复失败：$e';
        _shadowRestoreProgress = null;
        _runningShadowRestore = false;
      });
    }
  }

  static String _formatBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    if (bytes < 1024 * 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(2)} MB';
    }
    return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
  }
}

class _RestoreDryRunStatsPanel extends StatelessWidget {
  const _RestoreDryRunStatsPanel({
    super.key,
    required this.result,
    required this.formatBytes,
  });

  final RestoreDryRunResult result;
  final String Function(int) formatBytes;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final items = <(String, String)>[
      ('posts_cloud', '${result.postsCloud}'),
      ('posts_local', '${result.postsLocal}'),
      ('posts_new', '${result.postsNew}'),
      ('posts_local_deleted', '${result.postsLocalDeleted}'),
      ('files_cloud', '${result.filesCloud}'),
      ('files_in_gallery', '${result.filesInGallery}'),
      ('files_cloud_only', '${result.filesCloudOnly}'),
      ('files_orphan', '${result.filesOrphan}'),
      (
        'bytes_to_download',
        '${result.bytesToDownload} (${formatBytes(result.bytesToDownload)})',
      ),
    ];

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
      child: Container(
        width: double.infinity,
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: theme.colorScheme.surfaceContainerHighest.withValues(
            alpha: 0.45,
          ),
          borderRadius: BorderRadius.circular(12),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Text(
                  result.syncMode.isNotEmpty
                      ? '预演结果（${result.syncMode} · ${result.elapsedMs}ms · 拉取 ${result.fetchedCount} / 缓存 ${result.cachedCount}）'
                      : '预演结果（只读 · ${result.elapsedMs}ms）',
                  style: theme.textTheme.labelMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const Spacer(),
                if (result.galleryPermission == 'denied')
                  Text(
                    '仅匹配本应用相册文件',
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 8),
            for (final (label, value) in items)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 2),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Text(
                      label,
                      style: theme.textTheme.bodySmall?.copyWith(
                        fontFamily: 'monospace',
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                    Text(
                      value,
                      style: theme.textTheme.bodySmall?.copyWith(
                        fontFamily: 'monospace',
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                ),
              ),
            const SizedBox(height: 8),
            SelectableText(
              result.toLogLine(),
              style: theme.textTheme.bodySmall?.copyWith(
                fontFamily: 'monospace',
                fontSize: 11,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ShadowRestoreDiffPanel extends StatelessWidget {
  const _ShadowRestoreDiffPanel({super.key, required this.report});

  final ShadowRestoreDiffReport report;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final summary = <(String, String)>[
      (
        'shadow_posts',
        '${report.shadowPosts}（正常 ${report.shadowActivePosts} / 隐藏 ${report.shadowDeletedPosts}）',
      ),
      (
        'real_posts',
        '${report.realActivePosts + report.realDeletedPosts}（正常 ${report.realActivePosts} / 隐藏 ${report.realDeletedPosts}）',
      ),
      ('shadow_files', '${report.shadowFiles}'),
      ('新增 (added)', '${report.addedCount}'),
      ('缺失 (missing)', '${report.missingCount}'),
      ('状态不同 (status_diff)', '${report.statusDiffCount}'),
      ('元数据不同 (meta_diff)', '${report.metaDiffCount}'),
    ];
    final sections = <(String, int, List<ShadowDiffItem>)>[
      ('新增明细', report.addedCount, report.addedDetails),
      ('缺失明细', report.missingCount, report.missingDetails),
      ('状态不同明细', report.statusDiffCount, report.statusDiffDetails),
      ('元数据不同明细', report.metaDiffCount, report.metaDiffDetails),
    ];

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
      child: Container(
        width: double.infinity,
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: theme.colorScheme.surfaceContainerHighest.withValues(
            alpha: 0.45,
          ),
          borderRadius: BorderRadius.circular(12),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '影子库差异报告（${report.elapsedMs}ms）',
              style: theme.textTheme.labelMedium?.copyWith(
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(height: 8),
            for (final (label, value) in summary)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 2),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Text(
                      label,
                      style: theme.textTheme.bodySmall?.copyWith(
                        fontFamily: 'monospace',
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                    Text(
                      value,
                      style: theme.textTheme.bodySmall?.copyWith(
                        fontFamily: 'monospace',
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                ),
              ),
            for (final (title, total, details) in sections)
              if (details.isNotEmpty) ...[
                const SizedBox(height: 8),
                Text(
                  '$title（显示 ${details.length}/$total）',
                  style: theme.textTheme.labelSmall?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 4),
                for (final item in details)
                  Text(
                    item.toDisplayLine(),
                    style: theme.textTheme.bodySmall?.copyWith(
                      fontFamily: 'monospace',
                      fontSize: 11,
                    ),
                  ),
              ],
            const SizedBox(height: 8),
            SelectableText(
              report.toLogLine(),
              style: theme.textTheme.bodySmall?.copyWith(
                fontFamily: 'monospace',
                fontSize: 11,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _GroupTitle extends StatelessWidget {
  const _GroupTitle(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 12, 4, 8),
      child: Text(
        text,
        style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
      ),
    );
  }
}

class _SubTitle extends StatelessWidget {
  const _SubTitle(this.text);

  final String text;

  @override
  Widget build(BuildContext context) => Align(
    alignment: AlignmentDirectional.centerStart,
    child: Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
      child: Text(
        text,
        style: TextStyle(
          fontSize: 12,
          color: Theme.of(context).colorScheme.onSurfaceVariant,
        ),
      ),
    ),
  );
}
