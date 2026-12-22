import 'package:flutter/material.dart';

import '../services/auto_free_service.dart';
import '../services/drive_prototype_service.dart';
import '../widgets/auto_free_settings.dart';

/// "自动释放提醒": the rule, why it is paused, and a check on demand.
class AutoFreeSettingsPage extends StatefulWidget {
  const AutoFreeSettingsPage({super.key});

  @override
  State<AutoFreeSettingsPage> createState() => _AutoFreeSettingsPageState();
}

class _AutoFreeSettingsPageState extends State<AutoFreeSettingsPage> {
  DriveAuthState? _auth;
  bool _autoBackup = false, _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final auth = await AutoFreeService.instance.authState();
      final backup = await AutoFreeService.instance.autoBackupEnabled();
      _auth = auth;
      _autoBackup = backup;
    } catch (_) {
      // Shown as not connected.
    }
    if (mounted) setState(() => _loading = false);
  }

  @override
  Widget build(BuildContext context) {
    final auth = _auth;
    return Scaffold(
      appBar: AppBar(title: const Text('自动释放提醒')),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: const EdgeInsets.all(16),
              children: [
                AutoFreeSettings(
                  accountKey: auth?.accountKey,
                  connected: auth != null && AutoFreeService.connected(auth),
                  autoBackup: _autoBackup,
                ),
              ],
            ),
    );
  }
}
