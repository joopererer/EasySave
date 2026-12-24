import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../core/dev_log.dart';
import '../services/auto_free_checker.dart';
import '../services/auto_free_service.dart';
import '../services/download_manager.dart';
import '../services/history_db.dart';

/// Longest time spent on old posts; the rest waits for the next check.
const _verifyBudget = Duration(minutes: 6);

/// Runs one check in the engine AutoFreeWorker starts, then reports back.
Future<void> autoFreeEntry() async {
  WidgetsFlutterBinding.ensureInitialized();
  HistoryDb.engine = 'auto_free';
  HistoryDb.ownConnection = true;
  const channel = MethodChannel('easysave/auto_free_worker');
  var cancelled = false;
  channel.setMethodCallHandler((call) async {
    if (call.method == 'cancel') cancelled = true;
    return null;
  });
  var ok = false;
  var outcome = 'failed', stage = 'conditions';
  AutoFreeChecker? checker;
  try {
    Future<AutoFreeConditions> conditions() async => AutoFreeConditions.fromMap(
      await channel.invokeMapMethod<Object?, Object?>('conditions') ?? const {},
    );
    AutoFreeRule.development =
        await channel.invokeMethod<bool>('isDevelopment') ?? false;
    final phone = await conditions();
    stage = 'open_database';
    final db = await HistoryDb.instance();
    final clock = Stopwatch()..start();
    checker = AutoFreeChecker(
      service: AutoFreeService(
        backupEnabled: () async {
          final prefs = await SharedPreferences.getInstance();
          await prefs.reload();
          return prefs.getBool('driveAutoBackup') ?? false;
        },
        // Restores and downloads run in other engines: read what they stored.
        restoringProbe: (_) => false,
        activePostLoader: () async => {
          ...await channel.invokeListMethod<String>('activePosts') ?? const [],
          for (final batch in await DownloadManager.instance.liveBatches(
            readOnly: true,
          ))
            if (!batch.isTerminal) '${batch.platform}:${batch.postId}',
        },
      ),
      db: db,
      waitForForeground: () async {
        var waited = false;
        // The app reports its checks; a lost report must not hold this one.
        for (var i = 0; i < 120 && !cancelled; i++) {
          if (await channel.invokeMethod<bool>('foregroundBusy') != true) break;
          waited = true;
          await Future<void>.delayed(const Duration(seconds: 1));
        }
        return waited;
      },
      mayVerify: () async =>
          !cancelled &&
          clock.elapsed < _verifyBudget &&
          (await conditions()).canVerify,
      notify: (notice) async =>
          await channel.invokeMethod<bool>('notify', {
            'title': notice.title,
            'body': notice.body,
          }) ??
          false,
      dismiss: () => channel.invokeMethod<void>('dismiss'),
    );
    outcome = await checker.run(phone, cancelled: () => cancelled);
    ok = true;
  } catch (error) {
    stage = checker?.stage ?? stage;
    outcome = 'error:$stage';
    await DevLog.write(
      'FREE',
      'check_failed stage=$stage type=${error.runtimeType}${autoFreeErrorDetail(error)}',
    );
  }
  try {
    await HistoryDb.closeOwnConnection();
  } catch (_) {}
  await channel.invokeMethod<void>('done', {'ok': ok, 'outcome': outcome});
}
