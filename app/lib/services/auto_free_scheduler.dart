import 'package:flutter/services.dart';

import '../core/dev_log.dart';
import 'auto_free_service.dart';

/// The app's side of the background check: keeps the system jobs in step with
/// the rule. The check itself is [AutoFreeChecker], in its own engine.
abstract final class AutoFreeScheduler {
  static const route = 'auto_free_preview';
  static const _channel = MethodChannel('easysave/auto_free');

  static Future<bool> _call(String method, [Map<String, Object?>? args]) async {
    try {
      return await _channel.invokeMethod<bool>(method, args) ?? false;
    } on MissingPluginException {
      return false;
    } catch (error) {
      DevLog.write('FREE', 'schedule_failed type=${error.runtimeType}');
      return false;
    }
  }

  /// Creates or cancels the jobs. [dismiss] takes back a reminder that no
  /// longer matches; [refresh] also asks for a catch-up check soon.
  static Future<void> apply({
    required bool enabled,
    bool dismiss = false,
    bool refresh = false,
  }) => _call('apply', {
    'enabled': enabled,
    'dismiss': dismiss || !enabled,
    'refresh': refresh && enabled,
  });

  /// On start, on return to the app and after a connection or backup change.
  /// A pause keeps the jobs, so checks go on by themselves once it ends.
  static Future<void> sync({
    AutoFreeService? service,
    bool refresh = false,
  }) async {
    try {
      final status = await (service ?? AutoFreeService.instance).status();
      if (!status.connected) {
        await _call('dismiss');
        return;
      }
      await apply(
        enabled: status.rule.enabled,
        dismiss: !status.active,
        refresh: refresh && status.active,
      );
    } on MissingPluginException {
      // No Android side: tests and other platforms.
    } catch (error) {
      DevLog.write('FREE', 'schedule_failed type=${error.runtimeType}');
    }
  }

  static Future<bool> notificationsEnabled() async {
    try {
      return await _channel.invokeMethod<bool>('notificationsEnabled') ?? true;
    } catch (_) {
      return true;
    }
  }

  static Future<void> openNotificationSettings() =>
      _call('openNotificationSettings');

  /// Development packages only; the Android side refuses in others.
  static Future<bool> runNow({bool simulateLow = false}) =>
      _call('runNow', {'simulateLow': simulateLow});
}
