import 'package:flutter/services.dart';

import '../core/dev_log.dart';
import 'auto_free_service.dart';

/// The app's side of the background check: keeps the system jobs in step with
/// the rule. The check itself is [AutoFreeChecker], in its own engine.
abstract final class AutoFreeScheduler {
  static const route = 'auto_free_preview';
  static const resultRoute = 'auto_free_result';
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

  /// Tells the background check that the app is checking too, so it waits.
  static Future<void> foregroundCheck(bool active) =>
      _call('foregroundCheck', {'active': active});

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
    if (await _call('isDevelopment')) AutoFreeRule.development = true;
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

  /// The counts of a release the user confirmed; not subject to a cooldown.
  static Future<bool> notifyResult(String body) =>
      _call('notifyResult', {'body': body});

  /// Development packages only; the Android side refuses in others (null).
  /// Completes when the check ends, with its outcome.
  static Future<String?> runNow({bool simulateLow = false}) async {
    try {
      return await _channel.invokeMethod<String>('runNow', {
        'simulateLow': simulateLow,
      });
    } on MissingPluginException {
      return null;
    } catch (error) {
      DevLog.write('FREE', 'schedule_failed type=${error.runtimeType}');
      return null;
    }
  }

  static String outcomeText(String? outcome) => switch (outcome) {
    null => '无法启动后台检查',
    'sent' => '检查完成，已发通知',
    'cooldown' => '检查完成，未发通知：还在冷却时间内',
    'unchanged' => '检查完成，未发通知：可释放内容没有变化',
    'no_candidates' => '检查完成，未发通知：暂无可释放内容',
    'no_permission' => '检查完成，未发通知：没有通知权限',
    'failed' => '检查完成，但通知发送失败',
    'not_due' => '未检查：没有满足条件的触发',
    'changed' => '未完成：检查期间设置、账号或备份状态有变化',
    'cancelled' => '检查已取消',
    'drive_disconnected' => '未检查：请连接 Google Drive',
    'reminder_off' => '未检查：自动释放提醒未开启',
    'auto_backup_off' => '未检查：请开启自动备份',
    _ when outcome.startsWith('error:') =>
      '检查失败，阶段：${outcome.substring('error:'.length)}',
    _ => '检查失败',
  };
}
