import 'dart:math';

import 'package:sqflite/sqflite.dart' show DatabaseException;

import '../core/dev_log.dart';
import 'auto_free_service.dart';
import 'busy_retry_database.dart';
import 'history_db.dart';

/// What the phone is like when a check starts.
class AutoFreeConditions {
  const AutoFreeConditions({
    this.source = 'periodic',
    this.freeBytes = 0,
    this.totalBytes = 0,
    this.unmetered = false,
    this.wifi = false,
    this.charging = false,
    this.batteryLow = false,
    this.notifications = false,
  });

  factory AutoFreeConditions.fromMap(Map<Object?, Object?> map) =>
      AutoFreeConditions(
        source: map['source'] as String? ?? 'periodic',
        freeBytes: (map['freeBytes'] as num?)?.toInt() ?? 0,
        totalBytes: (map['totalBytes'] as num?)?.toInt() ?? 0,
        unmetered: map['unmetered'] == true,
        wifi: map['wifi'] == true,
        charging: map['charging'] == true,
        batteryLow: map['batteryLow'] == true,
        notifications: map['notifications'] == true,
      );

  final String source;
  final int freeBytes, totalBytes;
  final bool unmetered, wifi, charging, batteryLow, notifications;

  /// "立即运行后台检查": no schedule, no cooldown.
  bool get forced => source == 'dev';

  /// "模拟低空间触发": only the free space is made up.
  bool get simulatesLow => source == 'dev_low';
  bool get canVerify => unmetered && !batteryLow;
}

/// Whether free space is low. It ends only above the limit plus the larger of
/// two percentage points and 1 GB, so a value near the limit does not flap.
bool autoFreeIsLow(
  AutoFreeRule rule, {
  required int freeBytes,
  required int totalBytes,
  required bool wasLow,
}) {
  if (totalBytes <= 0 || freeBytes < 0) return false;
  final limit = rule.thresholdUnit == 'percent'
      ? totalBytes * rule.thresholdValue / 100
      : rule.thresholdValue * 1e9;
  if (limit >= totalBytes) return false;
  if (!wasLow) return freeBytes < limit;
  return freeBytes < min(limit + max(totalBytes * 0.02, 1e9), totalBytes);
}

class AutoFreeNotice {
  const AutoFreeNotice(this.title, this.body);
  final String title, body;

  factory AutoFreeNotice.of(
    AutoFreeScanResult result, {
    required int backupDays,
    required bool low,
  }) {
    final backedUp = backupDays == 0 ? '已备份' : '已备份超过 $backupDays 天';
    return AutoFreeNotice(
      low ? '手机空间不足' : '可以释放手机空间',
      '${low ? '手机空间不足，' : ''}有 ${result.posts} 篇帖子（${result.files} 个文件，'
      '${autoFreeSize(result.bytes)}）$backedUp，可以释放空间',
    );
  }
}

/// One background check: decides whether it is due, counts what could be
/// released and reminds. It never deletes a file.
class AutoFreeChecker {
  AutoFreeChecker({
    required this.service,
    required this.db,
    required this.notify,
    required this.dismiss,
    Future<bool> Function()? mayVerify,
    this.waitForForeground,
    int Function()? clock,
  }) : _mayVerify = mayVerify,
       _clock = clock ?? (() => DateTime.now().millisecondsSinceEpoch);

  static const weekly = 1, low = 2, charging = 4;
  static const _hour = Duration.millisecondsPerHour;

  final AutoFreeService service;
  final HistoryDb db;
  final Future<bool> Function(AutoFreeNotice notice) notify;
  final Future<void> Function() dismiss;
  final Future<bool> Function()? _mayVerify;

  /// Waits for a check in the app itself; true when there was one.
  final Future<bool> Function()? waitForForeground;
  String _stage = 'precondition';

  /// Where a failure happened, for the log.
  String get stage => _stage == 'scan' ? 'scan_${service.stage}' : _stage;
  final int Function() _clock;

  /// Returns what happened to the reminder, as logged. Lets a check in the app
  /// finish first, and starts over once when something changed or the database
  /// was busy meanwhile.
  Future<String> run(
    AutoFreeConditions phone, {
    bool Function()? cancelled,
  }) async {
    await waitForForeground?.call();
    String? reason;
    try {
      final outcome = await _run(phone, cancelled: cancelled);
      if (outcome != 'changed' || (cancelled?.call() ?? false)) return outcome;
      reason = outcome;
    } on DatabaseException catch (error) {
      if (!databaseBusy(error)) rethrow;
      reason = 'busy';
    }
    DevLog.write(
      'FREE',
      'check_retry source=${phone.source} reason=$reason stage=$stage',
    );
    await waitForForeground?.call();
    return _run(phone, cancelled: cancelled);
  }

  Future<String> _run(
    AutoFreeConditions phone, {
    bool Function()? cancelled,
  }) async {
    _stage = 'precondition';
    String done(String outcome, [String detail = '']) {
      DevLog.write(
        'FREE',
        'check source=${phone.source}${detail.isEmpty ? '' : ' $detail'} '
            'notify=${outcome == 'sent' ? 'sent' : 'skipped reason=$outcome'}',
      );
      return outcome;
    }

    final auth = await service.authState();
    if (!AutoFreeService.connected(auth)) {
      await dismiss();
      return done('drive_disconnected', 'precondition=failed');
    }
    final account = auth.accountKey!;
    final rule = AutoFreeRule.fromRow(await db.loadAutoFreeRule(account));
    if (!rule.enabled || !rule.valid) {
      await dismiss();
      return done('reminder_off', 'precondition=failed');
    }
    if (!await service.autoBackupEnabled()) {
      await dismiss();
      return done('auto_backup_off', 'precondition=failed');
    }

    _stage = 'schedule';
    final now = _clock();
    final schedule = await db.autoFreeSchedule(account);
    // A stamp from the future means the clock was set back: do not wait for it.
    bool passed(Object? at, int hours) =>
        at is! int || at > now || now - at >= hours * _hour;
    final wasLow = schedule?['low_latched'] == 1;
    final measuredLow =
        rule.lowSpace &&
        autoFreeIsLow(
          rule,
          freeBytes: phone.freeBytes,
          totalBytes: phone.totalBytes,
          wasLow: wasLow,
        );
    final isLow = rule.lowSpace && (measuredLow || phone.simulatesLow);
    var triggers = 0;
    if (rule.weekly && passed(schedule?['last_weekly_scan_at'], 7 * 24)) {
      triggers |= weekly;
    }
    if (isLow &&
        (phone.simulatesLow ||
            !wasLow ||
            passed(schedule?['last_low_check_at'], 24))) {
      triggers |= low;
    }
    if (rule.chargingWifi &&
        phone.charging &&
        phone.wifi &&
        phone.unmetered &&
        passed(schedule?['last_charging_scan_at'], 24)) {
      triggers |= charging;
    }
    final names = [
      if (phone.forced) 'manual',
      if (triggers & weekly != 0) 'weekly',
      if (triggers & low != 0) phone.simulatesLow ? 'low_simulated' : 'low',
      if (triggers & charging != 0) 'charging',
    ];
    final facts =
        'precondition=ok trigger=${names.isEmpty ? 'none' : names.join('+')} '
        'low=$isLow free_bytes=${phone.freeBytes} total_bytes=${phone.totalBytes} '
        'verify=${phone.canVerify
            ? 'allowed'
            : phone.unmetered
            ? 'battery_low'
            : 'metered'}';
    if (names.isEmpty) {
      await db.updateAutoFreeSchedule(account, rule.revision, {
        'low_latched': measuredLow ? 1 : 0,
      });
      return done('not_due', facts);
    }

    _stage = 'scan';
    final result = await service.check(
      historyDb: db,
      cancelled: cancelled,
      triggers: triggers,
      mayVerify: () async =>
          phone.canVerify && (await _mayVerify?.call() ?? true),
    );
    if (!result.completed) {
      return done('changed', '$facts cause=${result.cause}');
    }
    _stage = 'schedule';
    await db.updateAutoFreeSchedule(account, rule.revision, {
      'low_latched': measuredLow ? 1 : 0,
      if (!phone.forced) ...{
        if (triggers & weekly != 0) 'last_weekly_scan_at': now,
        if (triggers & low != 0 && !phone.simulatesLow)
          'last_low_check_at': now,
        if (triggers & charging != 0) 'last_charging_scan_at': now,
      },
    });
    _stage = 'cooldown';
    final counts =
        '$facts posts=${result.posts} files=${result.files} bytes=${result.bytes} '
        'verified=${result.newlyVerified} unverified=${result.unverified} blocked=${result.blocked.length}';
    if (result.posts == 0) {
      await dismiss();
      return done('no_candidates', counts);
    }
    if (!phone.notifications) return done('no_permission', counts);
    if (!phone.forced) {
      final last = await db.autoFreeLastNotice(account);
      if (last != null) {
        if (!passed(last.at, isLow ? 24 : 72)) return done('cooldown', counts);
        if (last.posts == result.posts && last.files == result.files) {
          return done('unchanged', counts);
        }
      }
    }
    final runId = result.runId;
    if (runId == null ||
        (cancelled?.call() ?? false) ||
        !await service.isCurrent(account, rule.revision, db)) {
      return done('changed', counts);
    }
    _stage = 'notify';
    if (!await notify(
      AutoFreeNotice.of(result, backupDays: rule.backupDays, low: isLow),
    )) {
      return done('failed', counts);
    }
    _stage = 'mark_notified';
    // A developer run must not hold back the real reminders.
    if (!phone.forced) {
      await db.markAutoFreeNotified(account, runId, _clock());
    }
    return done('sent', counts);
  }
}

/// ` code=5 table=auto_free_run`: no values, paths or statements.
String autoFreeErrorDetail(Object error) {
  if (error is! DatabaseException) return '';
  final text = '$error';
  final table = RegExp(
    r'(?:INTO|UPDATE|FROM|TABLE)\s+"?([a-z_]+)',
    caseSensitive: false,
  ).firstMatch(text)?.group(1);
  final code =
      error.getResultCode() ?? (text.contains('database is locked') ? 5 : null);
  return ' code=${code ?? 'unknown'} table=${table ?? 'none'}';
}
