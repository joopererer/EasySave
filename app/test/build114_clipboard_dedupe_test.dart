// build 114: clipboard prompt deduplication tests covering:
// 1. Returning to the app after a floating-bubble download completed -> no prompt (inHistory)
// 2. Returning to the app while a download is still running/queued -> no prompt (inQueue)
// 3. Same clipboard content prompts at most once, even across app restarts (alreadyPrompted)

import 'dart:convert';

import 'package:easysave/core/dev_log.dart';
import 'package:easysave/pages/parse_page.dart';
import 'package:easysave/services/download_manager.dart';
import 'package:easysave/services/gallery_locator_service.dart';
import 'package:easysave/services/history_db.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'support/pump_until_ui.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  late HistoryDb db;
  String? clipboardText;

  int promptedSkips() => DevLog.recentLines(200)
      .where((l) => l.contains('[CLIP] skip reason=alreadyPrompted'))
      .length;

  Future<void> settle(WidgetTester tester, {bool Function()? until}) async {
    if (until != null) {
      await pumpUntilUi(
        tester,
        description: 'the clipboard check has its result',
        ready: until,
        frameDuration: const Duration(milliseconds: 25),
      );
    } else {
      // An empty clipboard ends the check without any sign.
      for (var i = 0; i < 40; i++) {
        await tester.pump(const Duration(milliseconds: 25));
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump(const Duration(milliseconds: 25));
      }
    }
    await tester.pump(const Duration(milliseconds: 200));
  }

  Future<void> returnToApp(
    WidgetTester tester, {
    bool Function()? until,
  }) async {
    for (final state in const [
      AppLifecycleState.inactive,
      AppLifecycleState.hidden,
      AppLifecycleState.paused,
      AppLifecycleState.hidden,
      AppLifecycleState.inactive,
      AppLifecycleState.resumed,
    ]) {
      tester.binding.handleAppLifecycleStateChanged(state);
      await tester.pump();
    }
    await settle(tester, until: until);
  }

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    PackageInfo.setMockInitialValues(
      appName: 'EasySave',
      packageName: 'com.joopererer.easysave',
      version: '1.14.0-dev',
      buildNumber: '114',
      buildSignature: '',
    );
    DevLog.resetRecentForTesting();
    HistoryDb.resetInstanceForTesting();
    DownloadManager.instance.clearBatchesForTesting();
    GalleryLocatorService.instance.resetForTesting();
    GalleryLocatorService.instance.permissionReaderForTesting =
        () async => PermissionState.denied;

    clipboardText = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
          if (call.method == 'Clipboard.getData') {
            return clipboardText == null
                ? null
                : <String, dynamic>{'text': clipboardText};
          }
          if (call.method == 'Clipboard.hasStrings') {
            return <String, dynamic>{'value': clipboardText != null};
          }
          return null;
        });

    db = await HistoryDb.instance(dbPath: inMemoryDatabasePath);
    await db.clear();
    HistoryDb.setInstanceForTesting(db);
  });

  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null);
    GalleryLocatorService.instance.resetForTesting();
    DownloadManager.instance.clearBatchesForTesting();
    HistoryDb.resetInstanceForTesting();
  });

  testWidgets('bubble download completed: returning to app does not prompt', (
    tester,
  ) async {
    const link = 'https://www.instagram.com/p/BubbleDone1/';

    await tester.pumpWidget(
      const MaterialApp(home: ParsePage(initializeServices: true)),
    );
    await settle(tester);
    expect(find.text('检测到剪贴板链接'), findsNothing);

    // Simulate user copying the link and completing the download via the bubble
    // while the app was backgrounded.
    clipboardText = '看看这个作品 $link';
    await tester.runAsync(() async {
      await db.upsert(
        HistoryRecord(
          platform: 'instagram',
          postId: 'BubbleDone1',
          postUrl: link,
          title: 'Done by bubble',
          fileCount: 1,
          createdAt: DateTime.now(),
          files: [
            HistoryFile(
              filename: 'ig_BubbleDone1_1.jpg',
              savedAt: DateTime.now().millisecondsSinceEpoch,
              itemIndex: 1,
              status: FileStatus.found,
              mediaId: 'm1',
            ),
          ],
        ),
      );
    });

    await returnToApp(
      tester,
      until: () => DevLog.recentLines(200).any(
        (l) => l.contains('[CLIP] skip reason=inHistory'),
      ),
    );

    expect(find.text('检测到剪贴板链接'), findsNothing);
    expect(
      DevLog.recentLines(200).any(
        (l) => l.contains('[CLIP] skip reason=inHistory'),
      ),
      isTrue,
    );
  });

  testWidgets('download in progress: returning to app does not prompt', (
    tester,
  ) async {
    const link = 'https://www.instagram.com/p/InFlight99/';

    await tester.pumpWidget(
      const MaterialApp(home: ParsePage(initializeServices: true)),
    );
    await settle(tester);
    expect(find.text('检测到剪贴板链接'), findsNothing);

    // Simulate an active download batch started by the background (bubble)
    // engine and persisted in shared snapshots, before any history row exists.
    clipboardText = link;
    final bgBatch = DownloadBatch(
      batchId: 'bg-batch-1',
      album: 'EasySave',
      postUrl: link,
      platform: 'instagram',
      postId: 'InFlight99',
      source: DownloadBatch.sourceBackground,
      usesNewTransferPipeline: true,
      jobs: [
        DownloadJob(
          key: 'bg-batch-1-0',
          label: '图片 1',
          filename: 'ig_InFlight99_1.jpg',
          urls: const ['https://example.com/1.jpg'],
          isImage: true,
          itemIndex: 1,
        )..state = JobState.active,
      ],
    );
    await tester.runAsync(() async {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setStringList('easysave_batches', [bgBatch.batchId]);
      await prefs.setString(
        'easysave_batch_${bgBatch.batchId}',
        jsonEncode(bgBatch.toJson()),
      );
    });

    await returnToApp(
      tester,
      until: () => DevLog.recentLines(200).any(
        (l) => l.contains('[CLIP] skip reason=inQueue'),
      ),
    );

    expect(find.text('检测到剪贴板链接'), findsNothing);
    expect(
      DevLog.recentLines(200).any(
        (l) => l.contains('[CLIP] skip reason=inQueue'),
      ),
      isTrue,
    );
  });

  testWidgets(
    'same clipboard content prompts only once, even after an app restart',
    (tester) async {
      const link = 'https://www.xiaohongshu.com/explore/6ace0d440000000013019638';
      clipboardText = '分享小红书笔记 $link';

      // First launch: prompt appears once.
      await tester.pumpWidget(
        const MaterialApp(
          home: ParsePage(key: ValueKey('boot-1'), initializeServices: true),
        ),
      );
      await settle(
        tester,
        until: () => find.text('检测到剪贴板链接').evaluate().isNotEmpty,
      );

      expect(find.text('检测到剪贴板链接'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await settle(
        tester,
        until: () => find.text('检测到剪贴板链接').evaluate().isEmpty,
      );
      expect(find.text('检测到剪贴板链接'), findsNothing);

      // Returning in the same session does not re-prompt.
      var before = promptedSkips();
      await returnToApp(tester, until: () => promptedSkips() > before);
      expect(find.text('检测到剪贴板链接'), findsNothing);

      // Simulated app restart: brand new ParsePage state (fresh _lastLink and
      // _promptedClips in memory) with the same persisted SharedPreferences.
      before = promptedSkips();
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      await tester.pumpWidget(
        const MaterialApp(
          home: ParsePage(key: ValueKey('boot-2'), initializeServices: true),
        ),
      );
      await settle(
        tester,
        until: () => promptedSkips() > before,
      );

      expect(find.text('检测到剪贴板链接'), findsNothing);
      expect(
        DevLog.recentLines(200).any(
          (l) => l.contains('[CLIP] skip reason=alreadyPrompted'),
        ),
        isTrue,
      );
    },
  );

  testWidgets(
    'same YouTube clipboard content prompts only once across app restarts',
    (tester) async {
      clipboardText = 'https://youtu.be/dQw4w9WgXcQ';

      await tester.pumpWidget(
        const MaterialApp(
          home: ParsePage(key: ValueKey('yt-boot-1'), initializeServices: true),
        ),
      );
      await settle(
        tester,
        until: () => find.text('检测到 YouTube 链接').evaluate().isNotEmpty,
      );

      expect(find.text('检测到 YouTube 链接'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await settle(
        tester,
        until: () => find.text('检测到 YouTube 链接').evaluate().isEmpty,
      );

      // Simulated app restart with same YouTube link in clipboard.
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      await tester.pumpWidget(
        const MaterialApp(
          home: ParsePage(key: ValueKey('yt-boot-2'), initializeServices: true),
        ),
      );
      await settle(
        tester,
        until: () => DevLog.recentLines(200).any(
          (l) => l.contains('[CLIP] skip reason=alreadyPrompted'),
        ),
      );

      expect(find.text('检测到 YouTube 链接'), findsNothing);
      expect(
        DevLog.recentLines(200).any(
          (l) => l.contains('[CLIP] skip reason=alreadyPrompted'),
        ),
        isTrue,
      );
    },
  );
}
