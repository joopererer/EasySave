import 'dart:async';

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'background/auto_free_entry.dart';
import 'background/background_entry.dart' as bg;
import 'core/dev_log.dart';
import 'pages/main_shell.dart';
import 'services/album_name_registry.dart';
import 'services/auto_free_scheduler.dart';
import 'services/backup/startup_backup_coordinator.dart';
import 'services/bubble_service.dart';
import 'services/download_manager.dart';
import 'services/crash_report.dart';
import 'services/drive_backup_state.dart';
import 'services/frame_timing_log.dart';
import 'services/free_space_service.dart';
import 'services/gallery_locator_service.dart';
import 'services/heic_self_check.dart';
import 'services/host_bridge.dart';
import 'services/history_db.dart';
import 'services/history_relink_service.dart';
import 'services/live_badge_repair_service.dart';
import 'services/network_status.dart';
import 'services/preview_route_observer.dart';
import 'services/settings.dart';
import 'services/update_service.dart';
import 'theme/app_theme.dart';

/// Entry point run by HostService's standalone FlutterEngine (no Activity),
/// for background parse + download triggered from the share / tile / bubble
/// entries.
@pragma('vm:entry-point')
void backgroundMain() {
  bg.backgroundEntry();
}

/// Entry point of the engine AutoFreeWorker starts for one background check.
@pragma('vm:entry-point')
void autoFreeMain() {
  autoFreeEntry();
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // Local thumbnails decode at 160 px (media grid) or 400 px (waterfall
  // cover), about 100 KB and 640 KB each. Flutter's 100 MB default keeps some
  // 160 covers; one and a half times that lets the first screens of a long
  // list stay in the cache while the cards next to them decode.
  PaintingBinding.instance.imageCache.maximumSizeBytes = 320 << 20;
  CrashReport.install();
  await CrashReport.reportPrevious();
  FrameTimingLog.instance.setEnabled((await AppSettings.load()).recordFrameTiming);
  // Let the native HostService tell us when the background engine wrote
  // history, and pick up an error notification tapped at cold start.
  HostBridge.init();
  BubbleService.startListening();
  unawaited(BubbleService.ensureStarted());
  unawaited(HostBridge.pullPendingError());
  unawaited(HostBridge.pullPendingOpen());
  unawaited(HostBridge.pullPendingRoute());
  // Display-only connectivity for the download UI (v1.11 batch 2).
  unawaited(NetworkStatus.instance.start());
  // Register background-download callbacks and recover batches that
  // finished while the app was dead.
  await DownloadManager.instance.init();
  // build 110: subscribe to the native Drive events at startup, not lazily from
  // the history page — otherwise a badge waits for the next page refresh when
  // the app is opened while the bubble engine is still uploading.
  unawaited(DriveBackupCoordinator.instance.ensureInitialized());
  unawaited(_repairDriveIndexesOnce());
  await ParserManager.instance.init(canUpdate: true);
  unawaited(ParserManager.instance.checkForUpdates(trigger: 'startup'));
  // v1.8: Cold-start backup evaluation (ensures empty history check runs before auto-backup)
  unawaited(StartupBackupCoordinator.evaluateAndRunStartupBackup());
  // Verification-only build switch; a release build without the dart-define
  // never reaches this code.
  unawaited(HeicSelfCheck.runIfEnabled());
  unawaited(LiveBadgeRepairService.repairIfNeeded());
  unawaited(AutoFreeScheduler.sync(refresh: true));
  runApp(const EasySaveApp());
  // Ask for album access up-front (first launch only) so the first history
  // view and "recent" thumbnails don't stall on a mid-flow permission prompt.
  // Runs after the first frame so the activity is attached and the system
  // dialog can actually appear.
  WidgetsBinding.instance.addPostFrameCallback((_) {
    GalleryLocatorService.instance.ensurePermission().then((_) async {
      if (GalleryLocatorService.instance.hasAccess) {
        try {
          await GalleryLocatorService.instance.scanAlbum();
          await FreeSpaceService.instance.recoverJournal(onlyOnce: true);
        } catch (_) {}
        unawaited(HistoryRelinkService.instance.run());
      }
      // Fill the "albums I have used" list from the albums MediaStore reports
      // for the files we already located; the rebuild scan needs it.
      try {
        final settings = await AppSettings.load();
        final added = await AlbumNameRegistry.completeFromHistory(settings);
        if (added.isNotEmpty) await settings.save();
      } catch (_) {
        // Best effort: the list is completed again on the next rebuild.
      }
    });
  });
}

Future<void> _repairDriveIndexesOnce() async {
  const key = 'driveItemIndexRepair135';
  try {
    final prefs = await SharedPreferences.getInstance();
    if (prefs.getBool(key) == true) return;
    final coordinator = DriveBackupCoordinator.instance;
    if (!await coordinator.refresh() || coordinator.allJobs.isEmpty) return;
    final db = await HistoryDb.instance();
    final backups = coordinator.allJobs;
    final dry = await db.repairDriveItemIndexes(backups, dryRun: true);
    await DevLog.write('DRIVE', '[DRIVE] item_index_repair_preview checked=${dry.checked} fixed=${dry.fixed}');
    final result = await db.repairDriveItemIndexes(backups, dryRun: false);
    await DevLog.write('DRIVE', '[DRIVE] item_index_repair checked=${result.checked} fixed=${result.fixed}');
    await prefs.setBool(key, true);
  } catch (_) {}
}

class EasySaveApp extends StatelessWidget {
  const EasySaveApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'EasySave',
      theme: buildLightTheme(),
      darkTheme: buildDarkTheme(),
      navigatorObservers: [PreviewRouteObserver.instance],
      home: const MainShell(),
    );
  }
}
