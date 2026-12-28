import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:easysave/core/dev_log.dart';
import 'package:easysave/pages/history_page.dart';
import 'package:easysave/services/download_manager.dart';
import 'package:easysave/services/gallery_locator_service.dart';
import 'package:easysave/services/history_db.dart';
import 'package:easysave/services/selection_bar_style.dart';
import 'package:easysave/widgets/gallery_browser.dart';

import 'support/pump_until_ui.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const mediaChannel = MethodChannel('easysave/media');
  const driveChannel = MethodChannel('easysave/drive');
  const driveEventChannel = MethodChannel('easysave/drive/events');
  const devLogChannel = MethodChannel('easysave/dev_log');

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    HistoryDb.resetInstanceForTesting();
    final db = await HistoryDb.instance(dbPath: inMemoryDatabasePath);
    HistoryDb.setInstanceForTesting(db);
    await db.clear();
    GalleryLocatorService.instance.resetForTesting();
    DownloadManager.instance.clearBatchesForTesting();
    DevLog.resetRecentForTesting();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(devLogChannel, (_) async => null);
  });

  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(mediaChannel, null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(driveChannel, null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(driveEventChannel, null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(devLogChannel, null);
    GalleryLocatorService.instance.resetForTesting();
    DownloadManager.instance.clearBatchesForTesting();
    HistoryDb.resetInstanceForTesting();
  });

  Future<void> settle(WidgetTester tester, {int steps = 10}) async {
    for (var i = 0; i < steps; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 25)),
      );
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  group('v1.15 P2-0a: _unreadableIds TTL, grace window, clear & native recheck', () {
    test('markUnreadable expires after unreadableTtl', () async {
      final locator = GalleryLocatorService.instance;
      var fakeNow = DateTime.utc(2026, 12, 3, 10, 0, 0);
      locator.clockForTesting = () => fakeNow;
      locator.unreadableTtl = const Duration(seconds: 120);

      locator.markUnreadable('vid_ttl_1');
      expect(locator.isMarkedUnreadable('vid_ttl_1'), isTrue);

      fakeNow = fakeNow.add(const Duration(seconds: 119));
      expect(locator.isMarkedUnreadable('vid_ttl_1'), isTrue);

      fakeNow = fakeNow.add(const Duration(seconds: 1));
      expect(locator.isMarkedUnreadable('vid_ttl_1'), isFalse);

      var checkCalled = false;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(mediaChannel, (call) async {
        if (call.method == 'checkMediaPresent') {
          checkCalled = true;
          return {'present': true};
        }
        return null;
      });
      expect(await locator.isPresent('vid_ttl_1'), isTrue);
      expect(checkCalled, isTrue);
    });

    test('evictMediaIds and HistoryDb row rewrite clear unreadable marks', () async {
      final locator = GalleryLocatorService.instance;
      locator.markUnreadable('vid_evict');
      expect(locator.isMarkedUnreadable('vid_evict'), isTrue);
      locator.evictMediaIds(['vid_evict']);
      expect(locator.isMarkedUnreadable('vid_evict'), isFalse);

      locator.markUnreadable('vid_row');
      expect(locator.isMarkedUnreadable('vid_row'), isTrue);

      final db = await HistoryDb.instance();
      await db.upsert(
        HistoryRecord(
          platform: 'xhs',
          postId: 'p_row_1',
          postUrl: 'https://www.xiaohongshu.com/explore/p_row_1',
          fileCount: 1,
          createdAt: DateTime.utc(2026, 12, 3),
          itemsJson: '[{"type":"video","url":"https://cdn.example/v.mp4"}]',
          files: [
            HistoryFile(
              itemIndex: 1,
              isImage: false,
              filename: 'v.mp4',
              savedAt: 1700000000000,
              mediaId: 'vid_row',
              status: FileStatus.found,
              rowVer: 'download',
            ),
          ],
        ),
        source: 'download',
      );
      expect(locator.isMarkedUnreadable('vid_row'), isFalse);

      // Rewriting via updateFiles clears mark on updated mediaId too.
      locator.markUnreadable('vid_row_2');
      expect(locator.isMarkedUnreadable('vid_row_2'), isTrue);
      final rec = await db.getByPostId('p_row_1', platform: 'xhs');
      await db.updateFiles(
        rec!.id!,
        [
          HistoryFile(
            itemIndex: 1,
            isImage: false,
            filename: 'v2.mp4',
            savedAt: 1700000000001,
            mediaId: 'vid_row_2',
            status: FileStatus.found,
            rowVer: 'repair',
          ),
        ],
        source: 'repair',
      );
      expect(locator.isMarkedUnreadable('vid_row_2'), isFalse);
    });

    test('build101_4 timing: newly published video ignores grace-window markUnreadable and opens immediately', () async {
      final locator = GalleryLocatorService.instance;
      var fakeNow = DateTime.utc(2026, 12, 3, 12, 0, 0);
      locator.clockForTesting = () => fakeNow;
      locator.publishGraceWindow = const Duration(seconds: 15);

      const postId = 'build101_4_post';
      const mediaId = '99101';
      var checkCalls = 0;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(mediaChannel, (call) async {
        if (call.method == 'checkMediaPresent') {
          checkCalls++;
          return {'present': true};
        }
        return null;
      });

      final asset = AssetEntity(
        id: mediaId,
        typeInt: AssetType.video.index,
        width: 1080,
        height: 1920,
        title: '${postId}_1.mp4',
        relativePath: 'Movies/EasySave/',
      );
      locator.hasAccessForTesting = true;
      locator.assetByIdForTesting = (id) async => id == mediaId ? asset : null;
      locator.setScannedForTesting(
        scanned: true,
        permission: PermissionState.authorized,
        assets: [asset],
        relativePaths: {mediaId: 'Movies/EasySave/'},
      );

      // Step 1: download publishes mediaId (clear prior stale mark if any and open grace window).
      locator.markUnreadable(mediaId);
      expect(locator.isMarkedUnreadable(mediaId), isTrue);

      locator.markPublished([mediaId]);
      expect(locator.isMarkedUnreadable(mediaId), isFalse);

      // Step 2: card renders before OEM video thumbnail finishes and calls markUnreadable.
      locator.markUnreadable(mediaId);
      expect(
        locator.isMarkedUnreadable(mediaId),
        isFalse,
        reason: 'publish grace window must prevent transient card decode lag from blacklisting',
      );
      expect(
        DevLog.recentLines(20).any((l) => l.contains('mark_unreadable_skipped reason=publish_grace')),
        isTrue,
      );

      // Step 3: user taps to open fullscreen browser immediately after download finishes.
      final record = HistoryRecord(
        platform: 'xhs',
        postId: postId,
        postUrl: 'https://www.xiaohongshu.com/explore/$postId',
        fileCount: 1,
        createdAt: fakeNow,
        itemsJson: '[{"type":"video","url":"https://cdn.example/v.mp4"}]',
        files: [
          HistoryFile(
            itemIndex: 1,
            isImage: false,
            filename: '${postId}_1.mp4',
            savedAt: 1700000000000,
            mediaId: mediaId,
            relativePath: 'Movies/EasySave/',
            status: FileStatus.found,
            rowVer: 'download',
          ),
        ],
      );
      final browser = await savedBrowserItems(
        record: record,
        files: record.files,
        post: record.toPost(),
        albumScanned: true,
      );
      expect(browser.items, hasLength(1));
      expect(browser.items.first.missing, isFalse);
      expect(browser.items.first.asset?.id, mediaId);
      expect(await locator.isPresent(mediaId), isTrue);
      expect(checkCalls, greaterThanOrEqualTo(1));
    });

    test('isPresent hitting _unreadableIds rechecks native checkMediaPresent and evicts when readable', () async {
      final locator = GalleryLocatorService.instance;
      var nativePresent = true;
      var checkCalls = 0;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(mediaChannel, (call) async {
        if (call.method == 'checkMediaPresent') {
          checkCalls++;
          return nativePresent
              ? {'present': true}
              : {'present': false, 'reason': 'media_exists_false'};
        }
        return null;
      });

      const postId = 'recheck_video_post';
      const mediaId = '99202';
      final asset = AssetEntity(
        id: mediaId,
        typeInt: AssetType.video.index,
        width: 1080,
        height: 1920,
        title: '${postId}_1.mp4',
        relativePath: 'Movies/EasySave/',
      );
      locator.hasAccessForTesting = true;
      locator.assetByIdForTesting = (id) async => id == mediaId ? asset : null;
      locator.setScannedForTesting(
        scanned: true,
        permission: PermissionState.authorized,
        assets: [asset],
        relativePaths: {mediaId: 'Movies/EasySave/'},
      );

      // Directly blacklisted (outside grace window).
      locator.markUnreadable(mediaId);
      expect(locator.isMarkedUnreadable(mediaId), isTrue);
      expect(locator.getAssetById(mediaId), isNull);

      // Native checkMediaPresent confirms file is readable -> recovers and clears blacklist.
      expect(await locator.isPresent(mediaId), isTrue);
      expect(checkCalls, 1);
      expect(locator.isMarkedUnreadable(mediaId), isFalse);

      // Opening immediately via getAssetByIdAsync / savedBrowserItems succeeds.
      locator.markUnreadable(mediaId);
      final record = HistoryRecord(
        platform: 'xhs',
        postId: postId,
        postUrl: 'https://www.xiaohongshu.com/explore/$postId',
        fileCount: 1,
        createdAt: DateTime.utc(2026, 12, 3),
        itemsJson: '[{"type":"video","url":"https://cdn.example/v.mp4"}]',
        files: [
          HistoryFile(
            itemIndex: 1,
            isImage: false,
            filename: '${postId}_1.mp4',
            savedAt: 1700000000000,
            mediaId: mediaId,
            relativePath: 'Movies/EasySave/',
            status: FileStatus.found,
            rowVer: 'download',
          ),
        ],
      );
      final browser = await savedBrowserItems(
        record: record,
        files: record.files,
        post: record.toPost(),
        albumScanned: true,
      );
      expect(browser.items, hasLength(1));
      expect(browser.items.first.missing, isFalse);
      expect(browser.items.first.asset?.id, mediaId);
      expect(locator.isMarkedUnreadable(mediaId), isFalse);

      // When native confirms actually missing, isPresent returns false.
      nativePresent = false;
      locator.markUnreadable(mediaId);
      expect(await locator.isPresent(mediaId), isFalse);
      expect(locator.isMarkedUnreadable(mediaId), isTrue);
    });
  });

  group('v1.15 P2-0a: HistoryPage whole-post delete and undo Drive channel calls', () {
    testWidgets('deleting post without deleting Drive backup calls markPostsLocalDeleted, undo calls clearPostsLocalDeleted', (tester) async {
      SelectionBarStyleController.set(SelectionBarStyle.legacy);
      addTearDown(() => SelectionBarStyleController.set(SelectionBarStyleController.defaultStyle));
      tester.view.physicalSize = const Size(1080, 2200);
      tester.view.devicePixelRatio = 2.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      SharedPreferences.setMockInitialValues({'historyLayout': 'list'});
      const photoChannel = MethodChannel('com.fluttercandies/photo_manager');
      tester.binding.defaultBinaryMessenger
          .setMockMethodCallHandler(photoChannel, (_) async => 0);
      tester.binding.defaultBinaryMessenger
          .setMockMethodCallHandler(driveEventChannel, (_) async => null);

      final calls = <MethodCall>[];
      tester.binding.defaultBinaryMessenger
          .setMockMethodCallHandler(driveChannel, (call) async {
        calls.add(call);
        switch (call.method) {
          case 'ping':
            return true;
          case 'snapshot':
            return <Object?>[];
          case 'getQueueStatus':
            return {'pausedReason': null, 'wifiOnly': true};
          case 'markPostsLocalDeleted':
            return {'marked': 1, 'enqueued': 1};
          case 'clearPostsLocalDeleted':
            return {'cleared': 1, 'enqueued': 1};
          default:
            return null;
        }
      });

      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        tester.binding.defaultBinaryMessenger
            .setMockMethodCallHandler(photoChannel, null);
      });

      await tester.runAsync(() async {
        final db = await HistoryDb.instance(dbPath: ':memory:');
        HistoryDb.setInstanceForTesting(db);
        await db.clear();
        await db.upsert(
          HistoryRecord(
            platform: 'xhs',
            postId: 'del_post_1',
            postUrl: 'https://www.xiaohongshu.com/explore/del_post_1',
            title: '待删测试帖',
            fileCount: 1,
            createdAt: DateTime.utc(2026, 12, 3),
            itemsJson: '[{"type":"image","url":"https://cdn.example/1.jpg"}]',
            files: [
              HistoryFile(
                itemIndex: 1,
                isImage: true,
                filename: '1.jpg',
                savedAt: 1700000000000,
                status: FileStatus.notFound,
              ),
            ],
          ),
          source: 'download',
        );
      });

      await tester.pumpWidget(const MaterialApp(home: HistoryPage()));
      await pumpUntilUi(
        tester,
        description: 'the post is shown',
        ready: () => find.text('待删测试帖').evaluate().isNotEmpty,
        frameDuration: const Duration(milliseconds: 20),
      );
      await settle(tester, steps: 12);

      // Long-press the post row enters multi-select directly; tap delete.
      await tester.longPress(find.text('待删测试帖'));
      await pumpUntilUi(
        tester,
        description: 'the post is selected',
        ready: () => find.text('已选 1 项').evaluate().isNotEmpty,
        frameDuration: const Duration(milliseconds: 20),
      );
      await settle(tester, steps: 6);
      expect(find.text('已选 1 项'), findsOneWidget);
      expect(find.byKey(const Key('selection_more_btn')), findsOneWidget);
      await tester.tap(find.text('删除'));
      await pumpUntilUi(
        tester,
        description: 'the confirmation is open',
        ready: () => find.textContaining('删除 1 条记录').evaluate().isNotEmpty,
        frameDuration: const Duration(milliseconds: 20),
      );
      await settle(tester, steps: 8);

      // Confirm deletion in the bottom sheet without checking Drive backup removal.
      expect(find.textContaining('删除 1 条记录'), findsOneWidget);
      await tester.tap(find.widgetWithText(FilledButton, '删除'));
      await pumpUntilUi(
        tester,
        description: 'the deletion is reported to the host and can be undone',
        ready: () => calls.any((c) => c.method == 'markPostsLocalDeleted') &&
            find.text('撤销').evaluate().isNotEmpty,
        frameDuration: const Duration(milliseconds: 20),
      );
      await settle(tester, steps: 10);

      final markCalls = calls.where((c) => c.method == 'markPostsLocalDeleted').toList();
      expect(markCalls, hasLength(1));
      final markArgs = Map<String, dynamic>.from(markCalls.single.arguments as Map);
      final postsList = (markArgs['posts'] as List).cast<Map>();
      expect(postsList, hasLength(1));
      expect(postsList.first['platform'], 'xhs');
      expect(postsList.first['postId'], 'del_post_1');
      expect(calls.where((c) => c.method == 'deleteDriveBackups'), isEmpty);

      // Tap Undo on SnackBar -> clearPostsLocalDeleted is invoked.
      await tester.tap(find.text('撤销'));
      await pumpUntilUi(
        tester,
        description: 'the undo is reported to the host',
        ready: () => calls.any((c) => c.method == 'clearPostsLocalDeleted'),
        frameDuration: const Duration(milliseconds: 20),
      );
      await settle(tester, steps: 10);

      final clearCalls = calls.where((c) => c.method == 'clearPostsLocalDeleted').toList();
      expect(clearCalls, hasLength(1));
      final clearArgs = Map<String, dynamic>.from(clearCalls.single.arguments as Map);
      final clearedPosts = (clearArgs['posts'] as List).cast<Map>();
      expect(clearedPosts.first['platform'], 'xhs');
      expect(clearedPosts.first['postId'], 'del_post_1');
    });
  });
}
