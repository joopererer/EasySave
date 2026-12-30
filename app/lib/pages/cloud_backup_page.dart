import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../core/dev_log.dart';
import '../models/history_selection_model.dart';
import '../services/drive_backup_state.dart';
import '../services/drive_prototype_service.dart';
import '../services/drive_upload_service.dart';
import '../services/free_space_service.dart';
import '../services/history_db.dart';
import '../services/settings.dart';
import '../theme/app_theme.dart';
import '../widgets/cloud_photo_backup_icon.dart';
import '../widgets/legacy_check_tile.dart';
import '../services/auto_free_scheduler.dart';
import 'auto_free_settings_page.dart';
import 'cloud_restore_page.dart';
import 'free_space_page.dart';
import 'upload_queue_page.dart';

/// Gateway abstraction for CloudBackupPage (enables widget testing without platform channels).
abstract class CloudBackupGateway {
  Future<DriveAuthState> getAuthState();
  Future<DriveAuthState> connectDrive();
  Future<bool> authorizeDrive();
  Future<DriveStorageQuota> getStorageQuota();
  Future<void> disconnectOnly();
  Future<void> disconnectAndRevoke();

  Future<AppSettings> loadSettings();
  Future<void> saveSettings(AppSettings settings);
  Future<List<HistoryRecord>> loadAllRecords();
  Future<List<DriveUploadJobStatus>> getQueueSnapshot();
  Future<DriveQueueStatus> getQueueStatus();
  Future<int> enqueuePosts(List<HistoryRecord> records);
  Future<void> retryJob(String assetId);
  Future<void> cancelJob(String assetId);
  Future<int> retryAllFailed();
  Future<int> clearCompleted();
  Future<int> clearAllJobs();
  Future<void> cancelAllQueued();
  Future<void> setUploadPolicy({required bool wifiOnly});
  Future<void> pauseQueue(String reason);
  Future<void> resumeQueue();
}

class DefaultCloudBackupGateway implements CloudBackupGateway {
  const DefaultCloudBackupGateway();

  @override
  Future<DriveAuthState> getAuthState() => DrivePrototypeService.getAuthState();

  @override
  Future<DriveAuthState> connectDrive() => DrivePrototypeService.connectDrive();

  @override
  Future<bool> authorizeDrive() => DrivePrototypeService.authorizeDrive();

  @override
  Future<DriveStorageQuota> getStorageQuota() => DrivePrototypeService.getStorageQuota();

  @override
  Future<void> disconnectOnly() => DrivePrototypeService.disconnectOnly();

  @override
  Future<void> disconnectAndRevoke() => DrivePrototypeService.disconnectAndRevoke();

  @override
  Future<AppSettings> loadSettings() => AppSettings.load();

  @override
  Future<void> saveSettings(AppSettings settings) => settings.save();

  @override
  Future<List<HistoryRecord>> loadAllRecords() async =>
      (await HistoryDb.instance()).getAllActiveForBackup();

  @override
  Future<List<DriveUploadJobStatus>> getQueueSnapshot() => DriveUploadService.snapshot();

  @override
  Future<DriveQueueStatus> getQueueStatus() => DriveUploadService.getQueueStatus();

  @override
  Future<int> enqueuePosts(List<HistoryRecord> records) =>
      DriveBackupCoordinator.instance.enqueuePosts(records);

  @override
  Future<void> retryJob(String assetId) => DriveUploadService.retry(assetId);

  @override
  Future<void> cancelJob(String assetId) => DriveUploadService.cancel(assetId);

  @override
  Future<int> retryAllFailed() => DriveUploadService.retryAllFailed();

  @override
  Future<int> clearCompleted() => DriveUploadService.clearCompleted();

  @override
  Future<int> clearAllJobs() => DriveUploadService.clearAllJobs();

  @override
  Future<void> cancelAllQueued() => DriveUploadService.cancelAllQueued();

  @override
  Future<void> setUploadPolicy({required bool wifiOnly}) =>
      DriveUploadService.setUploadPolicy(wifiOnly: wifiOnly);

  @override
  Future<void> pauseQueue(String reason) => DriveUploadService.pauseQueue(reason);

  @override
  Future<void> resumeQueue() => DriveUploadService.resumeQueue();
}

class CloudBackupPage extends StatefulWidget {
  const CloudBackupPage({
    super.key,
    this.gateway = const DefaultCloudBackupGateway(),
    this.freeSpaceEstimateOverride,
  });

  final CloudBackupGateway gateway;
  final Future<FreeSpaceCandidateScanResult> Function()?
      freeSpaceEstimateOverride;

  @override
  State<CloudBackupPage> createState() => _CloudBackupPageState();
}

class _CloudBackupPageState extends State<CloudBackupPage> {
  DriveAuthState? _auth;
  DriveStorageQuota? _quota;
  AppSettings? _settings;
  UnbackedSummary? _unbacked;
  List<DriveUploadJobStatus> _jobs = const [];
  String? _pausedReason;
  bool _loading = true;
  bool _refreshingRemote = false;
  bool _busy = false;
  bool _quotaFailed = false;
  bool _freeSpaceEstimating = false;
  int? _freeSpaceEstimateBytes;
  String? _notice;
  StreamSubscription<DriveUploadEvent>? _eventSub;

  @override
  void initState() {
    super.initState();
    _load();
    _freeSpaceEstimating = true;
    unawaited(_loadFreeSpaceEstimate(fromInit: true));
    if (widget.gateway is DefaultCloudBackupGateway) {
      try {
        _eventSub = DriveUploadService.events.listen((_) {
          if (mounted) {
            unawaited(_refreshQueueOnly());
          }
        });
      } catch (_) {}
      // P1-4: reconcile with Drive (baseline / changes) when the page opens;
      // the 6-hour throttle lives on the native side.
      unawaited(_reconcileDrive(force: false));
      // P1-4: one-time backfill of post JSON for posts that already had ≥1 backed file.
      unawaited(_backfillPostsOnce());
    }
  }

  Future<void> _backfillPostsOnce() async {
    try {
      final prefs = await SharedPreferences.getInstance().timeout(
        const Duration(milliseconds: 200),
      );
      if (prefs.getBool('drive_post_backfill_done') == true) return;
      final records = await widget.gateway.loadAllRecords();
      var posted = 0;
      for (final r in records) {
        if (r.isDeleted || !DriveBackupCoordinator.instance.hasAnyDriveBackup(r)) continue;
        if (await DriveUploadService.enqueuePostJson(
          platform: r.platform,
          postId: r.postId,
          reason: 'backfill',
        )) {
          posted++;
        }
      }
      await prefs.setBool('drive_post_backfill_done', true);
      DevLog.write('DRIVE', '[DRIVE] backfill posts=$posted', level: DevLogLevel.info);
      if (!mounted) return;
      setState(() {
        _notice = _notice == null || _notice!.isEmpty
            ? '已排队补写 $posted 条帖子元数据'
            : '$_notice · 已排队补写 $posted 条帖子元数据';
      });
    } catch (_) {}
  }

  Future<void> _reconcileDrive({required bool force}) async {
    try {
      final result = await DriveUploadService.reconcile(force: force);
      if (!mounted) return;
      final mode = result['mode']?.toString();
      if (mode == 'baseline' || mode == 'changes') {
        unawaited(_refreshQueueOnly());
      }
      if (force && mounted) {
        setState(() {
          _notice = '对账完成：检查 ${result['checked']} 项，云端缺失 ${result['missing']} 项';
        });
      }
    } catch (_) {
      if (force && mounted) {
        setState(() => _notice = '对账失败，请稍后重试');
      }
    }
  }

  @override
  void dispose() {
    _eventSub?.cancel();
    // The connection or auto backup may have changed here.
    if (widget.gateway is DefaultCloudBackupGateway) {
      unawaited(AutoFreeScheduler.sync());
    }
    super.dispose();
  }

  static String _accountIdentityKey(DriveAuthState auth) {
    final raw = '${auth.maskedEmail ?? ''}|${auth.displayName ?? ''}';
    return base64Encode(utf8.encode(raw));
  }

  Future<void> _refreshQueueOnly() async {
    try {
      final jobs = await widget.gateway.getQueueSnapshot();
      final status = await widget.gateway.getQueueStatus();
      final records = await widget.gateway.loadAllRecords();
      final summary = DriveBackupCoordinator.instance.computeUnbackedSummary(records);
      if (!mounted) return;
      setState(() {
        _jobs = jobs;
        _pausedReason = status.pausedReason;
        _unbacked = summary;
      });
    } catch (_) {}
  }

  Future<(DriveAuthState?, DriveStorageQuota?)> _readCachedRemoteState() async {
    try {
      final prefs = await SharedPreferences.getInstance().timeout(
        const Duration(milliseconds: 200),
      );
      final signedIn = prefs.getBool('driveCachedSignedIn');
      if (signedIn == null) return (null, null);
      final cachedAuth = DriveAuthState(
        signedIn: signedIn,
        maskedEmail: prefs.getString('driveCachedEmail'),
        hasDriveScope: signedIn && !(prefs.getBool('driveCachedNeedsReauth') ?? false),
        needsReauth: prefs.getBool('driveCachedNeedsReauth') ?? false,
      );
      final used = prefs.getInt('driveCachedQuotaUsed');
      final limit = prefs.getInt('driveCachedQuotaTotal');
      final cachedQuota = used != null
          ? DriveStorageQuota(
              usageBytes: used,
              limitBytes: limit,
              usageInDriveBytes: 0,
              usageInDriveTrashBytes: 0,
            )
          : null;
      return (cachedAuth, cachedQuota);
    } catch (_) {
      return (null, null);
    }
  }

  Future<void> _loadFreeSpaceEstimate({bool fromInit = false}) async {
    if (!mounted) return;
    if (!fromInit) {
      if (_freeSpaceEstimating) return;
      setState(() => _freeSpaceEstimating = true);
    }
    try {
      final res =
          await (widget.freeSpaceEstimateOverride?.call() ??
              FreeSpaceService.instance.scanCandidates());
      if (!mounted) return;
      setState(() {
        _freeSpaceEstimateBytes = res.totalBytes;
        _freeSpaceEstimating = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() => _freeSpaceEstimating = false);
    }
  }

  Future<void> _writeCachedRemoteState(
    DriveAuthState auth,
    DriveStorageQuota? quota,
  ) async {
    try {
      final prefs = await SharedPreferences.getInstance().timeout(
        const Duration(milliseconds: 200),
      );
      await prefs.setBool('driveCachedSignedIn', auth.signedIn);
      if (auth.maskedEmail != null && auth.maskedEmail!.isNotEmpty) {
        await prefs.setString('driveCachedEmail', auth.maskedEmail!);
      } else {
        await prefs.remove('driveCachedEmail');
      }
      await prefs.setBool('driveCachedNeedsReauth', auth.needsReauth || !auth.hasDriveScope);
      if (quota != null) {
        await prefs.setInt('driveCachedQuotaUsed', quota.usageBytes);
        if (quota.limitBytes != null) {
          await prefs.setInt('driveCachedQuotaTotal', quota.limitBytes!);
        } else {
          await prefs.remove('driveCachedQuotaTotal');
        }
      } else if (!auth.signedIn) {
        await prefs.remove('driveCachedQuotaUsed');
        await prefs.remove('driveCachedQuotaTotal');
      }
    } catch (_) {}
  }

  Future<void> _load({bool clearNotice = true, bool checkAccountSwitch = false}) async {
    if (_auth == null && _settings == null) {
      setState(() {
        _loading = true;
        if (clearNotice) _notice = null;
      });
    } else if (clearNotice) {
      setState(() => _notice = null);
    }
    try {
      // Phase 1: Immediately display local non-network state (cached account/quota, settings, queue).
      final (cachedAuth, cachedQuota) = await _readCachedRemoteState();
      final settings = await widget.gateway.loadSettings();
      final jobs = await widget.gateway.getQueueSnapshot();
      final status = await widget.gateway.getQueueStatus();
      if (!mounted) return;
      setState(() {
        _auth ??= cachedAuth;
        _quota ??= cachedQuota;
        _settings = settings;
        _jobs = jobs;
        _pausedReason = status.pausedReason;
        _loading = false;
        _refreshingRemote = true;
      });

      // Phase 2: Refresh network-dependent auth & quota + local history summary in background.
      final auth = await widget.gateway.getAuthState();
      final records = await widget.gateway.loadAllRecords();
      if (widget.gateway is DefaultCloudBackupGateway) {
        unawaited(DriveBackupCoordinator.instance.refresh());
      }

      DriveStorageQuota? quota;
      var quotaFailed = false;
      var resolvedAuth = auth;
      if (auth.signedIn && !auth.needsReauth && auth.hasDriveScope) {
        try {
          quota = await widget.gateway.getStorageQuota();
        } on PlatformException catch (e) {
          if (e.code == 'NEEDS_REAUTH') {
            resolvedAuth = DriveAuthState(
              signedIn: auth.signedIn,
              maskedEmail: auth.maskedEmail,
              displayName: auth.displayName,
              hasDriveScope: false,
              needsReauth: true,
            );
          } else {
            quotaFailed = true;
          }
        } catch (_) {
          quotaFailed = true;
        }
      }

      if (!mounted) return;

      final shouldAskClearOld = resolvedAuth.signedIn &&
          resolvedAuth.hasDriveScope &&
          !resolvedAuth.needsReauth &&
          checkAccountSwitch &&
          settings.driveAccountHash != null &&
          settings.driveAccountHash!.isNotEmpty &&
          settings.driveAccountHash != _accountIdentityKey(resolvedAuth) &&
          jobs.isNotEmpty;

      if (resolvedAuth.signedIn && resolvedAuth.hasDriveScope && !resolvedAuth.needsReauth) {
        final newHash = _accountIdentityKey(resolvedAuth);
        if (settings.driveAccountHash != newHash) {
          settings.driveAccountHash = newHash;
          await widget.gateway.saveSettings(settings);
        }
        await widget.gateway.setUploadPolicy(wifiOnly: settings.driveWifiOnly);
        if (status.pausedReason == 'disconnected' || status.pausedReason == 'needs_reauth') {
          await widget.gateway.resumeQueue();
        }
      }

      var updatedJobs = await widget.gateway.getQueueSnapshot();
      var updatedStatus = await widget.gateway.getQueueStatus();
      var summary = DriveBackupCoordinator.instance.computeUnbackedSummary(records);
      await _writeCachedRemoteState(resolvedAuth, quota ?? _quota);

      if (!mounted) return;
      setState(() {
        _auth = resolvedAuth;
        if (quota != null || !resolvedAuth.signedIn) {
          _quota = quota;
        }
        _quotaFailed = quotaFailed;
        _settings = settings;
        _jobs = updatedJobs;
        _pausedReason = updatedStatus.pausedReason;
        _unbacked = summary;
        _loading = false;
        _refreshingRemote = false;
      });

      if (shouldAskClearOld && mounted) {
        final clearOld = await _askClearOldAccountQueue();
        if (clearOld == true && mounted) {
          await widget.gateway.clearAllJobs();
          await _refreshQueueOnly();
        }
      }
      if (checkAccountSwitch && widget.gateway is DefaultCloudBackupGateway &&
          resolvedAuth.signedIn && resolvedAuth.hasDriveScope && !resolvedAuth.needsReauth) {
        unawaited(DriveUploadService.tagSyncStatus(reconcile: true));
      }
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _refreshingRemote = false;
        _notice = '加载云备份状态失败，请稍后重试';
      });
    }
  }

  Future<bool?> _askClearOldAccountQueue() {
    return showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('检测到账号切换'),
        content: const Text('当前已连接到不同的 Google 账号，是否清空旧账号遗留的上传队列？'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('保留队列'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('清空旧队列'),
          ),
        ],
      ),
    );
  }

  Future<void> _connect() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _notice = null;
    });
    try {
      final res = await widget.gateway.connectDrive();
      if (!mounted) return;
      if (!res.hasDriveScope && res.signedIn) {
        setState(() {
          _auth = DriveAuthState(
            signedIn: true,
            maskedEmail: res.maskedEmail,
            displayName: res.displayName,
            hasDriveScope: false,
            needsReauth: true,
          );
          _notice = '尚未授予 Google Drive 访问权限，请重新授权';
        });
      } else {
        await _load(checkAccountSwitch: true);
      }
    } on PlatformException catch (e) {
      if (!mounted) return;
      setState(() {
        _notice = e.message ?? '连接失败，请重试';
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _notice = '连接失败，请重试';
      });
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _reauthorize() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _notice = null;
    });
    try {
      final ok = await widget.gateway.authorizeDrive();
      if (!mounted) return;
      if (!ok) {
        setState(() {
          _notice = '授权未完成，请重试';
        });
        return;
      }
      await widget.gateway.resumeQueue();
      await _load(clearNotice: false, checkAccountSwitch: true);
      if (!mounted) return;
      if (_auth?.needsReauth == true || _auth?.hasDriveScope != true) {
        setState(() {
          _notice = '授权校验未通过，请尝试「断开连接」后重新连接';
        });
      }
    } on PlatformException catch (e) {
      if (!mounted) return;
      setState(() {
        _notice = e.message ?? '重新授权失败，请重试';
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _notice = '重新授权失败，请重试';
      });
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _showDisconnectDialog() async {
    final choice = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('断开 Google Drive 连接'),
        content: const Text(
          '选择断开方式：\n\n'
          '• 仅退出：清除本机账号状态，保留队列，下次可重新连接。\n'
          '• 断开并撤销授权：同时向 Google 撤销应用访问权限；Drive 上已备份的文件不会被删除。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop('signout'),
            child: const Text('仅退出'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop('revoke'),
            child: const Text('断开并撤销授权'),
          ),
        ],
      ),
    );
    if (choice == null || !mounted) return;

    setState(() {
      _busy = true;
      _notice = null;
    });
    try {
      await widget.gateway.pauseQueue('disconnected');
      if (choice == 'revoke') {
        await widget.gateway.disconnectAndRevoke();
      } else {
        await widget.gateway.disconnectOnly();
      }
      if (!mounted) return;
      setState(() {
        _quota = null;
      });
      await _load();
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _notice = '断开连接失败，请重试';
      });
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _toggleAutoBackup(bool enabled) async {
    final settings = _settings;
    if (settings == null || _busy) return;
    settings.driveAutoBackup = enabled;
    var shouldEnqueueExisting = false;
    if (enabled &&
        !settings.driveAutoBackupPrompted &&
        (_unbacked?.postCount ?? 0) > 0) {
      settings.driveAutoBackupPrompted = true;
      final confirm = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('已开启自动备份'),
          content: Text(
            '是否同时备份现有的 ${_unbacked!.postCount} 个帖子（约 ${_formatBytes(_unbacked!.totalBytes)}）？',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('仅备份新下载'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(ctx).pop(true),
              child: const Text('立即备份全部'),
            ),
          ],
        ),
      );
      shouldEnqueueExisting = confirm == true;
    }
    await widget.gateway.saveSettings(settings);
    if (enabled) unawaited(DriveUploadService.tagSyncStatus(reconcile: true));
    if (!mounted) return;
    setState(() {
      _settings = settings;
    });
    if (shouldEnqueueExisting && _unbacked != null && _unbacked!.records.isNotEmpty) {
      await _enqueueRecords(_unbacked!.records);
    }
  }

  Future<void> _toggleWifiOnly(bool wifiOnly) async {
    final settings = _settings;
    if (settings == null || _busy) return;
    settings.driveWifiOnly = wifiOnly;
    await widget.gateway.saveSettings(settings);
    await widget.gateway.setUploadPolicy(wifiOnly: wifiOnly);
    if (!mounted) return;
    setState(() {
      _settings = settings;
    });
    await _refreshQueueOnly();
  }

  Future<void> _backupAllUnbacked() async {
    final summary = _unbacked;
    if (summary == null || summary.postCount == 0 || _busy) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('备份全部未备份的帖子'),
        content: Text(
          '将把 ${summary.postCount} 个未备份帖子（约 ${_formatBytes(summary.totalBytes)}）加入 Google Drive 上传队列，是否继续？',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('开始备份'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    await _enqueueRecords(summary.records);
  }

  Future<void> _enqueueRecords(List<HistoryRecord> records) async {
    setState(() => _busy = true);
    try {
      final count = await widget.gateway.enqueuePosts(records);
      await _refreshQueueOnly();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(count > 0 ? '已加入 $count 个文件到上传队列' : '没有需要上传的文件')),
      );
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  static String _formatBytes(int bytes) {
    const kb = 1024.0;
    const mb = kb * 1024.0;
    const gb = mb * 1024.0;
    if (bytes >= gb) return '${(bytes / gb).toStringAsFixed(1)} GB';
    if (bytes >= mb) return '${(bytes / mb).toStringAsFixed(1)} MB';
    if (bytes >= kb) return '${(bytes / kb).toStringAsFixed(1)} KB';
    return '$bytes B';
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final cardMargin = CardTheme.of(context).margin ?? const EdgeInsets.all(4);
    const entryPadding = EdgeInsetsDirectional.fromSTEB(16, 0, 24, 0);
    const entryTitleGap = 16.0;
    const entryIconWidth = 24.0;
    final unbackedCount = _unbacked?.postCount ?? 0;
    final auth = _auth;
    final isSignedIn = auth?.signedIn == true;
    final needsReauth =
        (isSignedIn && (auth?.needsReauth == true || auth?.hasDriveScope != true)) ||
            _pausedReason == 'needs_reauth';
    final quotaExceeded = _pausedReason == 'storage_quota_exceeded';
    final canUpload = isSignedIn && !needsReauth;

    final relevantJobs = _jobs.where(
      (j) =>
          j.state != DriveBackupState.cancelled &&
          j.state != DriveBackupState.skipped &&
          j.state != DriveBackupState.unchecked &&
          !j.removedMissing &&
          !(j.state == DriveBackupState.done && j.reason == 'existing'),
    );
    final activeCount = relevantJobs.where((j) => !j.state.isTerminal).length;
    final doneCount = relevantJobs.where((j) => j.state == DriveBackupState.done).length;
    final totalCount = relevantJobs.length;
    final failedCount = _jobs.where((j) => j.state == DriveBackupState.failed).length;

    return Scaffold(
      appBar: AppBar(
        title: const Text('云备份与释放'),
        actions: [
          if (widget.gateway is DefaultCloudBackupGateway)
            Tooltip(
              message: '立即检查云端',
              child: TextButton.icon(
                key: const Key('cloud_reconcile_now_button'),
                icon: const Icon(Icons.sync),
                label: const Text('立即检查'),
                onPressed: () => _reconcileDrive(force: true),
              ),
            ),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: const EdgeInsets.all(16),
              children: [
                if (!isSignedIn) ...[
                  Card(
                    child: Padding(
                      padding: const EdgeInsets.all(16),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              IconTheme(
                                data: IconThemeData(color: cs.primary),
                                child: const CloudPhotoBackupIcon(),
                              ),
                              const SizedBox(width: 8),
                              const Text(
                                'Google Drive 云备份',
                                style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
                              ),
                            ],
                          ),
                          const SizedBox(height: 12),
                          Text(
                            '将下载的原图与视频备份到你自己的 Google Drive。EasySave 只能访问它自己创建的文件，无法查看或修改你网盘中的其他内容。',
                            style: TextStyle(color: cs.onSurfaceVariant, height: 1.45),
                          ),
                          const SizedBox(height: 16),
                          SizedBox(
                            width: double.infinity,
                            child: FilledButton.icon(
                              key: const Key('cloud_connect_button'),
                              onPressed: _busy ? null : _connect,
                              icon: const Icon(Icons.login),
                              label: const Text('连接 Google Drive'),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ] else if (needsReauth) ...[
                  Card(
                    color: cs.errorContainer,
                    child: Padding(
                      padding: const EdgeInsets.all(16),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Icon(Icons.warning_amber_rounded, color: cs.onErrorContainer),
                              const SizedBox(width: 8),
                              Text(
                                '需要重新授权',
                                style: TextStyle(
                                  fontSize: 16,
                                  fontWeight: FontWeight.w600,
                                  color: cs.onErrorContainer,
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 8),
                          Text(
                            '账号 ${auth?.maskedEmail ?? ""} 的 Google Drive 授权已失效或被撤销，请重新授权后继续备份。',
                            style: TextStyle(color: cs.onErrorContainer, height: 1.4),
                          ),
                          const SizedBox(height: 12),
                          Row(
                            children: [
                              FilledButton(
                                key: const Key('cloud_reauth_button'),
                                onPressed: _busy ? null : _reauthorize,
                                child: const Text('重新授权'),
                              ),
                              const SizedBox(width: 8),
                              TextButton(
                                key: const Key('cloud_disconnect_button'),
                                onPressed: _busy ? null : _showDisconnectDialog,
                                child: Text(
                                  '断开连接',
                                  style: TextStyle(color: cs.onErrorContainer),
                                ),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ),
                ] else ...[
                  Card(
                    child: Column(
                      children: [
                        ListTile(
                          leading: Icon(Icons.cloud_done_outlined, color: cs.primary),
                          title: Text(auth?.maskedEmail ?? '已连接 Google 账号'),
                          subtitle: const Text('授权状态：已连接（仅应用文件权限）'),
                          trailing: _refreshingRemote
                              ? const SizedBox(
                                  width: 14,
                                  height: 14,
                                  child: CircularProgressIndicator(strokeWidth: 2),
                                )
                              : null,
                        ),
                        if (_quota != null)
                          ListTile(
                            leading: const Icon(Icons.storage_outlined),
                            title: const Text('Google Drive 空间'),
                            subtitle: Text(
                              _quota!.remainingBytes != null
                                  ? '剩余 ${_formatBytes(_quota!.remainingBytes!)} · 已用 ${_formatBytes(_quota!.usageBytes)} / ${_formatBytes(_quota!.limitBytes!)}'
                                  : '已用 ${_formatBytes(_quota!.usageBytes)}',
                            ),
                          )
                        else if (_refreshingRemote)
                          const ListTile(
                            leading: Icon(Icons.storage_outlined),
                            title: Text('Google Drive 空间'),
                            subtitle: Text('正在获取空间信息…'),
                            trailing: SizedBox(
                              width: 14,
                              height: 14,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            ),
                          )
                        else if (_quotaFailed)
                          ListTile(
                            leading: const Icon(Icons.storage_outlined),
                            title: const Text('Google Drive 空间'),
                            subtitle: const Text('暂无法获取空间信息'),
                            trailing: IconButton(
                              icon: const Icon(Icons.refresh),
                              onPressed: _busy ? null : _load,
                            ),
                          ),
                        const Divider(height: 1),
                        ListTile(
                          key: const Key('cloud_disconnect_button'),
                          leading: Icon(Icons.link_off, color: cs.error),
                          title: Text('断开连接', style: TextStyle(color: cs.error)),
                          onTap: _busy ? null : _showDisconnectDialog,
                        ),
                      ],
                    ),
                  ),
                ],
                if (quotaExceeded) ...[
                  const SizedBox(height: 12),
                  Card(
                    color: cs.errorContainer,
                    child: Padding(
                      padding: const EdgeInsets.all(14),
                      child: Row(
                        children: [
                          Icon(Icons.disc_full_outlined, color: cs.onErrorContainer),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Text(
                              'Google Drive 空间不足，已暂停上传。清理网盘空间后点击重试即可恢复。',
                              style: TextStyle(color: cs.onErrorContainer),
                            ),
                          ),
                          TextButton(
                            onPressed: _busy
                                ? null
                                : () async {
                                    await widget.gateway.resumeQueue();
                                    await _refreshQueueOnly();
                                  },
                            child: Text('恢复', style: TextStyle(color: cs.onErrorContainer)),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
                if (_notice != null) ...[
                  const SizedBox(height: 12),
                  Text(
                    _notice!,
                    style: TextStyle(color: cs.error, fontSize: 13),
                  ),
                ],
                if (widget.gateway is DefaultCloudBackupGateway)
                  const LegacyCheckTile(),
                const SizedBox(height: 16),
                Padding(
                  padding: const EdgeInsets.fromLTRB(4, 4, 4, 8),
                  child: Text(
                    '备份策略',
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      color: cs.onSurfaceVariant,
                    ),
                  ),
                ),
                Card(
                  child: Column(
                    children: [
                      SwitchListTile(
                        key: const Key('cloud_auto_backup_switch'),
                        title: const Text('自动备份'),
                        subtitle: const Text('下载完成后自动上传到 Google Drive'),
                        value: _settings?.driveAutoBackup ?? false,
                        onChanged: canUpload && !_busy ? _toggleAutoBackup : null,
                      ),
                      const Divider(height: 1),
                      SwitchListTile(
                        key: const Key('cloud_wifi_only_switch'),
                        title: const Text('仅在 Wi-Fi 下备份'),
                        subtitle: const Text('开启后，使用移动网络时将等待 Wi-Fi 再上传'),
                        value: _settings?.driveWifiOnly ?? true,
                        onChanged: canUpload && !_busy ? _toggleWifiOnly : null,
                      ),
                    ],
                  ),
                ),
                if (canUpload) ...[
                  const SizedBox(height: 12),
                  if (activeCount > 0)
                    Card(
                      key: const Key('cloud_active_progress_card'),
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(16, 12, 12, 12),
                        child: Row(
                          children: [
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    '正在备份 ($doneCount/$totalCount)',
                                    style: const TextStyle(fontWeight: FontWeight.w600),
                                  ),
                                  const SizedBox(height: 6),
                                  LinearProgressIndicator(
                                    value: totalCount > 0 ? doneCount / totalCount : null,
                                    minHeight: 4,
                                  ),
                                ],
                              ),
                            ),
                            const SizedBox(width: 8),
                            TextButton(
                              key: const Key('cloud_cancel_all_button'),
                              onPressed: _busy
                                  ? null
                                  : () async {
                                      await widget.gateway.cancelAllQueued();
                                      await _refreshQueueOnly();
                                    },
                              child: const Text('取消全部'),
                            ),
                          ],
                        ),
                      ),
                    ),
                  if (activeCount > 0) const SizedBox(height: 8),
                  Padding(
                    padding: cardMargin,
                    child: FilledButton.tonal(
                      key: const Key('cloud_backup_all_button'),
                      onPressed: _busy || unbackedCount == 0
                          ? null
                          : _backupAllUnbacked,
                      style: FilledButton.styleFrom(
                        padding: entryPadding.add(
                          const EdgeInsets.symmetric(vertical: 12),
                        ),
                      ),
                      child: Row(
                        children: [
                          const SizedBox(
                            width: entryIconWidth,
                            child: CloudPhotoBackupIcon(),
                          ),
                          const SizedBox(width: entryTitleGap),
                          Expanded(
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  unbackedCount > 0
                                      ? '备份全部未备份的帖子'
                                      : '所有本地帖子均已备份',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                                if (unbackedCount > 0)
                                  Text(
                                    '$unbackedCount 个帖子 · 约 ${_formatBytes(_unbacked!.totalBytes)}',
                                    style: Theme.of(context).textTheme.labelSmall
                                        ?.copyWith(
                                          color: _busy
                                              ? cs.onSurface.withValues(alpha: 0.38)
                                              : cs.onSecondaryContainer,
                                        ),
                                  ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
                const SizedBox(height: 16),
                Card(
                  child: ListTile(
                    key: const Key('cloud_restore_entry'),
                    contentPadding: entryPadding,
                    horizontalTitleGap: entryTitleGap,
                    minLeadingWidth: entryIconWidth,
                    leading: const Icon(Icons.cloud_download_outlined),
                    title: const Text('从 Google Drive 恢复'),
                    subtitle: Text(
                      canUpload
                          ? '从云端目录重建历史记录与仅在云端文件索引'
                          : '请先连接 Google Drive 账号后再恢复',
                    ),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: _busy
                        ? null
                        : () async {
                            if (!canUpload) {
                              await _connect();
                              return;
                            }
                            await Navigator.of(context).push<bool>(
                              MaterialPageRoute<bool>(
                                builder: (_) => const CloudRestorePage(),
                              ),
                            );
                          },
                  ),
                ),
                const SizedBox(height: 12),
                Card(
                  child: ListTile(
                    key: const Key('cloud_free_space_entry'),
                    enabled: canUpload && !_busy,
                    contentPadding: entryPadding,
                    horizontalTitleGap: entryTitleGap,
                    minLeadingWidth: entryIconWidth,
                    leading: const Icon(Icons.cleaning_services_outlined),
                    title: const Text('释放空间'),
                    subtitle: Text(
                      !canUpload
                          ? '请先连接 Google Drive'
                          : (_freeSpaceEstimating &&
                                  _freeSpaceEstimateBytes == null
                              ? '计算中…'
                              : '可释放约 ${formatFreeSpaceGb(_freeSpaceEstimateBytes ?? 0)}'),
                    ),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: (!canUpload || _busy)
                        ? null
                        : () async {
                            await Navigator.of(context).push<void>(
                              MaterialPageRoute<void>(
                                builder: (pageContext) => FreeSpacePage(
                                  onConfigureAutoFree: () =>
                                      Navigator.of(pageContext).push<void>(
                                        MaterialPageRoute<void>(
                                          builder: (_) =>
                                              const AutoFreeSettingsPage(),
                                        ),
                                      ),
                                ),
                              ),
                            );
                            if (mounted) {
                              unawaited(_loadFreeSpaceEstimate());
                            }
                          },
                  ),
                ),
                const SizedBox(height: 12),
                if (widget.gateway is DefaultCloudBackupGateway)
                  Card(
                    margin: const EdgeInsets.only(bottom: 12),
                    child: ListTile(
                      key: const Key('cloud_auto_free_entry'),
                      contentPadding: entryPadding,
                      horizontalTitleGap: entryTitleGap,
                      minLeadingWidth: entryIconWidth,
                      leading: const Icon(Icons.notifications_active_outlined),
                      title: const Text('自动释放提醒'),
                      subtitle: const Text('设置提醒条件，查看待释放内容'),
                      trailing: const Icon(Icons.chevron_right),
                      onTap: () => Navigator.of(context).push<void>(
                        MaterialPageRoute<void>(
                          builder: (_) => const AutoFreeSettingsPage(),
                        ),
                      ),
                    ),
                  ),
                Card(
                  child: ListTile(
                    key: const Key('cloud_upload_queue_entry'),
                    leading: Icon(
                      Icons.queue_outlined,
                      color: AppTokens.selectionActionColor(
                        context,
                        HistorySelectionActionKind.backup,
                      ),
                    ),
                    title: const Text('上传队列'),
                    subtitle: Text(
                      activeCount > 0
                          ? '进行中 $activeCount 项 · 已完成 $doneCount 项${failedCount > 0 ? ' · 失败 $failedCount' : ''}'
                          : (failedCount > 0
                              ? '$failedCount 项失败，点击查看或重试'
                              : (doneCount > 0 ? '已完成 $doneCount 项' : '暂无上传任务')),
                    ),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () async {
                      await Navigator.of(context).push(
                        MaterialPageRoute<void>(
                          builder: (_) => const UploadQueuePage(),
                        ),
                      );
                      if (mounted) {
                        unawaited(_refreshQueueOnly());
                      }
                    },
                  ),
                ),
              ],
            ),
    );
  }
}
