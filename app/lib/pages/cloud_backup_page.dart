import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../services/drive_prototype_service.dart';

/// Gateway abstraction for CloudBackupPage (enables widget testing without platform channels).
abstract class CloudBackupGateway {
  Future<DriveAuthState> getAuthState();
  Future<DriveAuthState> connectDrive();
  Future<bool> authorizeDrive();
  Future<DriveStorageQuota> getStorageQuota();
  Future<void> disconnectOnly();
  Future<void> disconnectAndRevoke();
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
  bool _loading = true;
  bool _busy = false;
  bool _quotaFailed = false;
  String? _notice;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load({bool clearNotice = true}) async {
    setState(() {
      _loading = true;
      if (clearNotice) _notice = null;
    });
    try {
      final auth = await widget.gateway.getAuthState();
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
      setState(() {
        _auth = resolvedAuth;
        _quota = quota;
        _quotaFailed = quotaFailed;
        _loading = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _notice = '加载云备份状态失败，请稍后重试';
      });
    }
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
        await _load();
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
      await _load(clearNotice: false);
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
          '• 仅退出：清除本机账号状态，下次可重新连接。\n'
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
    final auth = _auth;
    final isSignedIn = auth?.signedIn == true;
    final needsReauth = isSignedIn && (auth?.needsReauth == true || auth?.hasDriveScope != true);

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
                const Card(
                  child: Column(
                    children: [
                      SwitchListTile(
                        key: Key('cloud_auto_backup_switch'),
                        title: Text('自动备份'),
                        subtitle: Text('即将推出（下载完成后自动上传到 Drive）'),
                        value: false,
                        onChanged: null,
                      ),
                      Divider(height: 1),
                      SwitchListTile(
                        key: Key('cloud_wifi_only_switch'),
                        title: Text('仅在 Wi-Fi 下备份'),
                        subtitle: Text('即将推出（避免消耗移动网络流量）'),
                        value: false,
                        onChanged: null,
                      ),
                    ],
                  ),
                ),
              ],
            ),
    );
  }
}

