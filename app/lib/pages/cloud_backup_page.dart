import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../services/drive_backup_state.dart';
import '../services/drive_prototype_service.dart';
import '../services/drive_upload_service.dart';
import '../services/history_db.dart';
import '../services/settings.dart';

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
  });

  final CloudBackupGateway gateway;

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
  bool _busy = false;
  bool _quotaFailed = false;
  String? _notice;
  StreamSubscription<DriveUploadEvent>? _eventSub;

  @override
  void initState() {
    super.initState();
    _load();
    if (widget.gateway is DefaultCloudBackupGateway) {
      try {
        _eventSub = DriveUploadService.events.listen((_) {
          if (mounted) {
            unawaited(_refreshQueueOnly());
          }
        });
      } catch (_) {}
    }
  }

  @override
  void dispose() {
    _eventSub?.cancel();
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

  Future<void> _load({bool clearNotice = true, bool checkAccountSwitch = false}) async {
    setState(() {
      _loading = true;
      if (clearNotice) _notice = null;
    });
    try {
      final auth = await widget.gateway.getAuthState();
      final settings = await widget.gateway.loadSettings();
      final jobs = await widget.gateway.getQueueSnapshot();
      final status = await widget.gateway.getQueueStatus();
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

      // Account switch handling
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

      if (!mounted) return;
      setState(() {
        _auth = resolvedAuth;
        _quota = quota;
        _quotaFailed = quotaFailed;
        _settings = settings;
        _jobs = updatedJobs;
        _pausedReason = updatedStatus.pausedReason;
        _unbacked = summary;
        _loading = false;
      });

      if (shouldAskClearOld && mounted) {
        final clearOld = await _askClearOldAccountQueue();
        if (clearOld == true && mounted) {
          await widget.gateway.clearAllJobs();
          await _refreshQueueOnly();
        }
      }
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _loading = false;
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

  String _jobSubtitle(DriveUploadJobStatus job) {
    switch (job.state) {
      case DriveBackupState.uploading:
        final pct = job.expectedSize > 0
            ? ' ${(job.uploadedBytes * 100 / job.expectedSize).clamp(0, 100).toStringAsFixed(0)}%'
            : '';
        return '上传中$pct · ${_formatBytes(job.uploadedBytes)} / ${_formatBytes(job.expectedSize)}';
      case DriveBackupState.verifying:
        return '校验中…';
      case DriveBackupState.waitingNetwork:
        return '等待网络';
      case DriveBackupState.waitingWifi:
        return '等待 Wi-Fi';
      case DriveBackupState.queued:
        if (_pausedReason == 'needs_reauth') return '需要重新授权';
        if (_pausedReason == 'storage_quota_exceeded') return 'Drive 空间不足';
        return '排队中';
      case DriveBackupState.failed:
        if (job.reason == 'needs_reauth') return '失败：需要重新授权';
        if (job.reason == 'storage_quota_exceeded') return '失败：Drive 空间不足';
        return '失败：${job.reason ?? '未知错误'}';
      case DriveBackupState.done:
        return '已备份 · ${_formatBytes(job.expectedSize)}';
      case DriveBackupState.skipped:
        return '已跳过：${job.reason == 'source_missing' ? '源文件不在本机' : (job.reason ?? '')}';
      case DriveBackupState.none:
        return '';
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final auth = _auth;
    final isSignedIn = auth?.signedIn == true;
    final needsReauth =
        (isSignedIn && (auth?.needsReauth == true || auth?.hasDriveScope != true)) ||
            _pausedReason == 'needs_reauth';
    final quotaExceeded = _pausedReason == 'storage_quota_exceeded';
    final canUpload = isSignedIn && !needsReauth;

    final activeAndQueued = _jobs
        .where((j) => j.state.isInFlight)
        .toList();
    final failedJobs = _jobs
        .where((j) => j.state == DriveBackupState.failed)
        .toList();
    final completedJobs = _jobs
        .where((j) => j.state == DriveBackupState.done || j.state == DriveBackupState.skipped)
        .take(50)
        .toList();

    return Scaffold(
      appBar: AppBar(title: const Text('云备份')),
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
                              Icon(Icons.cloud_outlined, color: cs.primary),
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
                  SizedBox(
                    width: double.infinity,
                    child: FilledButton.tonalIcon(
                      key: const Key('cloud_backup_all_button'),
                      onPressed: _busy || (_unbacked?.postCount ?? 0) == 0
                          ? null
                          : _backupAllUnbacked,
                      icon: const Icon(Icons.cloud_upload_outlined),
                      label: Text(
                        (_unbacked?.postCount ?? 0) > 0
                            ? '备份全部未备份的帖子（${_unbacked!.postCount} 个帖子，约 ${_formatBytes(_unbacked!.totalBytes)}）'
                            : '所有本地帖子均已备份',
                      ),
                    ),
                  ),
                ],
                const SizedBox(height: 20),
                Row(
                  children: [
                    Text(
                      '上传队列',
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                    const Spacer(),
                    if (failedJobs.isNotEmpty)
                      TextButton(
                        key: const Key('cloud_retry_all_button'),
                        onPressed: _busy
                            ? null
                            : () async {
                                await widget.gateway.retryAllFailed();
                                await _refreshQueueOnly();
                              },
                        child: const Text('全部重试'),
                      ),
                    if (completedJobs.isNotEmpty)
                      TextButton(
                        key: const Key('cloud_clear_completed_button'),
                        onPressed: _busy
                            ? null
                            : () async {
                                await widget.gateway.clearCompleted();
                                await _refreshQueueOnly();
                              },
                        child: const Text('清除已完成'),
                      ),
                  ],
                ),
                if (_jobs.isEmpty)
                  Card(
                    child: Padding(
                      padding: const EdgeInsets.all(20),
                      child: Center(
                        child: Text(
                          '暂无上传任务',
                          style: TextStyle(color: cs.onSurfaceVariant),
                        ),
                      ),
                    ),
                  )
                else ...[
                  if (activeAndQueued.isNotEmpty)
                    _QueueSectionCard(
                      title: '进行中与排队 (${activeAndQueued.length})',
                      jobs: activeAndQueued,
                      subtitleBuilder: _jobSubtitle,
                      trailingBuilder: (job) => IconButton(
                        tooltip: '取消',
                        icon: const Icon(Icons.close, size: 18),
                        onPressed: () async {
                          await widget.gateway.cancelJob(job.assetId);
                          await _refreshQueueOnly();
                        },
                      ),
                    ),
                  if (failedJobs.isNotEmpty) ...[
                    const SizedBox(height: 8),
                    _QueueSectionCard(
                      title: '失败 (${failedJobs.length})',
                      jobs: failedJobs,
                      subtitleBuilder: _jobSubtitle,
                      trailingBuilder: (job) => IconButton(
                        tooltip: '重试',
                        icon: const Icon(Icons.refresh, size: 18),
                        onPressed: () async {
                          await widget.gateway.retryJob(job.assetId);
                          await _refreshQueueOnly();
                        },
                      ),
                    ),
                  ],
                  if (completedJobs.isNotEmpty) ...[
                    const SizedBox(height: 8),
                    _QueueSectionCard(
                      title: '最近已完成 (${completedJobs.length})',
                      jobs: completedJobs,
                      subtitleBuilder: _jobSubtitle,
                    ),
                  ],
                ],
              ],
            ),
    );
  }
}

class _QueueSectionCard extends StatelessWidget {
  const _QueueSectionCard({
    required this.title,
    required this.jobs,
    required this.subtitleBuilder,
    this.trailingBuilder,
  });

  final String title;
  final List<DriveUploadJobStatus> jobs;
  final String Function(DriveUploadJobStatus) subtitleBuilder;
  final Widget Function(DriveUploadJobStatus)? trailingBuilder;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Card(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
            child: Text(
              title,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: cs.onSurfaceVariant,
              ),
            ),
          ),
          for (var i = 0; i < jobs.length; i++) ...[
            if (i > 0) const Divider(height: 1),
            ListTile(
              dense: true,
              title: Text(
                jobs[i].fileName.isNotEmpty ? jobs[i].fileName : jobs[i].assetId,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              subtitle: Text(subtitleBuilder(jobs[i])),
              trailing: trailingBuilder?.call(jobs[i]),
            ),
          ],
        ],
      ),
    );
  }
}
