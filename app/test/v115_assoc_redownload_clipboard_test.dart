import 'dart:convert';
import 'dart:io';

import 'package:easysave/core/dev_log.dart';
import 'package:easysave/core/models.dart';
import 'package:easysave/pages/history_page.dart';
import 'package:easysave/pages/main_shell.dart';
import 'package:easysave/services/clipboard_guard.dart';
import 'package:easysave/services/download_claims.dart';
import 'package:easysave/services/download_manager.dart';
import 'package:easysave/services/gallery_locator_service.dart';
import 'package:easysave/services/history_db.dart';
import 'package:easysave/services/settings.dart';
import 'package:easysave/widgets/gallery_browser.dart';
import 'package:easysave/widgets/history_browser_flow.dart';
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

  const mediaChannel = MethodChannel('easysave/media');
  const transferChannel = MethodChannel('easysave/transfer');
  const transferEventChannel = MethodChannel('easysave/transfer/events');
  const driveChannel = MethodChannel('easysave/drive');
  const driveEventChannel = MethodChannel('easysave/drive/events');
  const hostChannel = MethodChannel('easysave/host');
  const devLogChannel = MethodChannel('easysave/dev_log');
  const pathProviderChannel = MethodChannel('plugins.flutter.io/path_provider');
  const photoManagerChannel = MethodChannel('com.fluttercandies/photo_manager');

  late Directory tempDir;

  void resetDmHooks() {
    final dm = DownloadManager.instance;
    dm.useNewTransferPipelineForTesting = null;
    dm.prepareStartForTesting = null;
    dm.downloaderStartForTesting = null;
    dm.allRecordsForTesting = null;
    dm.albumProvenanceForTesting = null;
    dm.mediaSizeForTesting = null;
    dm.resetInitForTesting();
  }

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    tempDir = await Directory.systemTemp.createTemp('v115_fix_test_');
    PackageInfo.setMockInitialValues(
      appName: 'EasySave',
      packageName: 'com.james.easysave',
      version: '1.15.0',
      buildNumber: '119',
      buildSignature: '',
    );
  });

  tearDownAll(() async {
    try {
      await tempDir.delete(recursive: true);
    } catch (_) {}
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({
      'auto_clipboard': true,
      'settings_auto_clipboard': true,
    });
    final settings = AppSettings()..autoClipboard = true;
    await settings.save();
    DownloadClaims.resetForTesting();
    HistoryDb.resetInstanceForTesting();
    final db = await HistoryDb.instance(dbPath: inMemoryDatabasePath);
    HistoryDb.setInstanceForTesting(db);
    await db.clear();
    GalleryLocatorService.instance.resetForTesting();
    DownloadManager.instance.clearBatchesForTesting();
    resetDmHooks();
    DownloadManager.instance.downloaderStartForTesting = () async {};
    DownloadManager.instance.allRecordsForTesting = (_) async => const [];
    DevLog.resetRecentForTesting();
    MainShell.resetSessionHintForTesting();

    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(devLogChannel, (_) async => null);
    messenger.setMockMethodCallHandler(pathProviderChannel, (call) async {
      return tempDir.path;
    });
    messenger.setMockMethodCallHandler(photoManagerChannel, (call) async {
      if (call.method == 'getPermissionState') return 3;
      if (call.method == 'requestPermissionExtend') return 3;
      return null;
    });
    messenger.setMockMethodCallHandler(mediaChannel, (call) async {
      if (call.method == 'checkMediaPresent') {
        return <String, Object?>{'present': true};
      }
      if (call.method == 'diagnoseMediaDup') {
        return <Object?>[];
      }
      return null;
    });
    messenger.setMockMethodCallHandler(transferChannel, (call) async {
      if (call.method == 'queryHistoryPending') return <Object?>[];
      if (call.method == 'queryBatchSnapshot') return <Object?>[];
      if (call.method == 'snapshot') return <Object?>[];
      return null;
    });
    messenger.setMockMethodCallHandler(transferEventChannel, (_) async => null);
    messenger.setMockMethodCallHandler(driveChannel, (call) async {
      if (call.method == 'listPostStates') return <String, Object?>{};
      if (call.method == 'getSummary') return <String, Object?>{};
      return null;
    });
    messenger.setMockMethodCallHandler(driveEventChannel, (_) async => null);
    messenger.setMockMethodCallHandler(hostChannel, (_) async => null);
  });

  tearDown(() async {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(mediaChannel, null);
    messenger.setMockMethodCallHandler(transferChannel, null);
    messenger.setMockMethodCallHandler(transferEventChannel, null);
    messenger.setMockMethodCallHandler(driveChannel, null);
    messenger.setMockMethodCallHandler(driveEventChannel, null);
    messenger.setMockMethodCallHandler(hostChannel, null);
    messenger.setMockMethodCallHandler(devLogChannel, null);
    messenger.setMockMethodCallHandler(pathProviderChannel, null);
    messenger.setMockMethodCallHandler(photoManagerChannel, null);
    messenger.setMockMethodCallHandler(SystemChannels.platform, null);
    resetDmHooks();
    DownloadManager.instance.clearBatchesForTesting();
    DownloadClaims.resetForTesting();
    GalleryLocatorService.instance.resetForTesting();
    HistoryDb.resetInstanceForTesting();
  });

  ParsedPost makePost({
    String platform = 'xhs',
    String id = '6b08096e000000002a019d88',
    String? url,
    bool isVideo = true,
  }) => ParsedPost(
    platform: platform,
    id: id,
    url: url ?? 'https://www.xiaohongshu.com/explore/$id',
    author: PostAuthor(name: 'Author'),
    title: 'Test Post',
    items: [
      MediaItem(
        type: isVideo ? 'video' : 'image',
        url: 'https://sns-video-bd.xhscdn.com/stream/test.mp4',
      ),
    ],
  );

  test(
    'associating existing album file writes history, settles batch, opens viewer, acks, and allows immediate redownload',
    () async {
      final ackCalls = <Map<Object?, Object?>>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(transferChannel, (call) async {
            if (call.method == 'claimHistoryWrite') return true;
            if (call.method == 'queryBatchSnapshot') return <Object?>[];
            if (call.method == 'ackHistoryWritten') {
              ackCalls.add(
                Map<Object?, Object?>.from(call.arguments as Map? ?? {}),
              );
              return true;
            }
            return null;
          });

      final asset = AssetEntity(
        id: 'media_assoc_777',
        width: 1080,
        height: 1920,
        typeInt: 2,
        title: '6b08096e000000002a019d88_1.mp4',
        relativePath: 'Pictures/EasySave/',
      );
      GalleryLocatorService.instance.hasAccessForTesting = true;
      GalleryLocatorService.instance.albumReaderForTesting = () async => [asset];
      GalleryLocatorService.instance.presenceProbeForTesting = (_) async => true;

      final post = makePost();
      final dm = DownloadManager.instance;
      dm.useNewTransferPipelineForTesting = true;
      dm.prepareStartForTesting = () async {};
      dm.albumProvenanceForTesting = (_) async => provenanceForBatchItem(
        DownloadBatch(
          batchId: 'tmp',
          platform: post.platform,
          postId: post.id,
          postUrl: post.url,
          album: 'EasySave',
          jobs: [
            DownloadJob(
              key: 'tmp-0',
              label: 'video 1',
              filename: '6b08096e000000002a019d88_1.mp4',
              urls: const [],
              isImage: false,
              itemIndex: 1,
            ),
          ],
        ),
        itemIndex: 1,
      );
      dm.mediaSizeForTesting = (id, isVideo) async => 3138698;

      final batch = await dm.startBatch(
        post,
        const [0],
        album: 'EasySave',
        nameFor: (label, seq, ext) => '${post.id}_$seq.$ext',
        requestGalleryAccess: false,
      );

      // Settles immediately in the same engine without reconcile!
      expect(batch.isTerminal, isTrue);
      expect(batch.historyWritten, isTrue);
      expect(batch.source, DownloadManager.owner);
      expect(batch.jobs.single.mediaId, 'media_assoc_777');
      expect(batch.jobs.single.fileBytes, 3138698);

      // History DB immediately has the associated file row!
      final db = await HistoryDb.instance();
      final record = await db.getByPostId(post.id, platform: post.platform);
      expect(record, isNotNull);
      expect(record!.files.length, 1);
      expect(record.files.single.mediaId, 'media_assoc_777');
      expect(record.files.single.size, 3138698);
      expect(record.files.single.status, FileStatus.found);

      // ackHistoryWritten fires even without a native transferJobId!
      expect(ackCalls, hasLength(1));
      final ackFiles = ackCalls.single['files'] as List<Object?>;
      expect(ackFiles, hasLength(1));
      final ackFile = Map<Object?, Object?>.from(ackFiles.single as Map);
      expect(ackFile['mediaId'], 'media_assoc_777');
      expect(ackFile['postId'], post.id);
      expect(ackFile['expectedSize'], 3138698);

      // Viewer opens immediately without "不在本机"!
      final viewable = await savedBrowserItems(
        record: record,
        files: record.files,
        post: post,
        locate: (f) async => asset,
      );
      expect(viewable.items, hasLength(1));

      // Immediate redownload after association is not blocked!
      final batch2 = await dm.startBatch(
        post,
        const [0],
        album: 'EasySave',
        nameFor: (label, seq, ext) => '${post.id}_$seq.$ext',
        requestGalleryAccess: false,
      );
      expect(batch2.batchId, isNot(batch.batchId));
      expect(batch2.historyWritten, isTrue);
    },
  );

  Future<void> settleUi(WidgetTester tester, {int steps = 10}) async {
    for (var i = 0; i < steps; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 25)),
      );
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  testWidgets(
    'redownload on blocked batch either adopts unsettled/stalled batch or prompts when active',
    (tester) async {
      final dm = DownloadManager.instance;
      dm.useNewTransferPipelineForTesting = false;
      dm.prepareStartForTesting = () async {};
      final unsettledPost = makePost(id: 'post_adopt', isVideo: false);
      final unsettledBatch = DownloadBatch(
        batchId: 'bg_unsettled_1',
        source: 'background_service',
        platform: unsettledPost.platform,
        postId: unsettledPost.id,
        postUrl: unsettledPost.url,
        album: 'EasySave',
        jobs: [
          DownloadJob(
            key: 'bg_unsettled_1-0',
            label: 'photo 1',
            filename: 'post_adopt_1.jpg',
            urls: const ['https://example.com/1.jpg'],
            isImage: true,
            itemIndex: 1,
          )
            ..state = JobState.done
            ..saved = true
            ..mediaId = '9001',
        ],
      )..historyWritten = false;
      final adoptRes = await tester.runAsync(() async {
        final prefs = await SharedPreferences.getInstance();
        await prefs.setStringList('easysave_batches', [unsettledBatch.batchId]);
        await prefs.setString(
          'easysave_batch_${unsettledBatch.batchId}',
          jsonEncode(unsettledBatch.toJson()),
        );
        await DownloadClaims.reserve(
          unsettledBatch.batchId,
          [
            downloadIdentity(
              unsettledPost.platform,
              unsettledPost.id,
              1,
              true,
            ),
          ],
          const {},
        );
        return dm.prepareRedownload(
          unsettledPost.platform,
          unsettledPost.id,
        );
      });
      expect(adoptRes!.proceed, isTrue);
      expect(adoptRes.action, 'adopt');
      expect(
        DevLog.recentLines(200).any(
          (l) => !l.contains(unsettledPost.id) && l.contains(
            'redownload_blocked post=${DevLog.shortHash(unsettledPost.id)} '
            'by_batch=${unsettledBatch.batchId} action=adopt',
          ),
        ),
        isTrue,
      );

      // Now seed an actively running batch and trigger redownloadRecordItems
      final activePost = makePost(id: 'post_active', isVideo: false);
      final activeBatch = DownloadBatch(
        batchId: 'bg_active_2',
        source: 'background_service',
        platform: activePost.platform,
        postId: activePost.id,
        postUrl: activePost.url,
        album: 'EasySave',
        jobs: [
          DownloadJob(
            key: 'bg_active_2-0',
            label: 'photo 1',
            filename: 'post_active_1.jpg',
            urls: const ['https://example.com/2.jpg'],
            isImage: true,
            itemIndex: 1,
          )..state = JobState.active,
        ],
      );
      await tester.runAsync(() async {
        final prefs = await SharedPreferences.getInstance();
        await prefs.setStringList('easysave_batches', [activeBatch.batchId]);
        await prefs.setString(
          'easysave_batch_${activeBatch.batchId}',
          jsonEncode(activeBatch.toJson()),
        );
      });

      final record = HistoryRecord(
        platform: activePost.platform,
        postId: activePost.id,
        postUrl: activePost.url,
        fileCount: 1,
        createdAt: DateTime.now(),
        files: [
          HistoryFile(
            filename: 'post_active_1.jpg',
            savedAt: DateTime.now().millisecondsSinceEpoch,
            mediaId: '9002',
            itemIndex: 1,
            isImage: true,
            status: FileStatus.notFound,
          ),
        ],
      );

      late BuildContext hostCtx;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (ctx) {
                hostCtx = ctx;
                return const SizedBox.shrink();
              },
            ),
          ),
        ),
      );
      final refresh = await tester.runAsync(
        () => redownloadRecordItems(hostCtx, record, const {0}),
      );
      await tester.pump();
      expect(refresh, isNull);
      expect(find.text('该帖子正在处理中'), findsOneWidget);
      expect(
        DevLog.recentLines(200).any(
          (l) => !l.contains(activePost.id) && l.contains(
            'redownload_blocked post=${DevLog.shortHash(activePost.id)} '
            'by_batch=${activeBatch.batchId} action=prompt',
          ),
        ),
        isTrue,
      );
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'MainShell stopped on HistoryPage skips clipboard prompt with [CLIP] log while bubble downloads short link',
    (tester) async {
      const shortLink = 'https://xhslink.cn/o/eCrLYSQUJo';
      var clipboardText = '';
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, (call) async {
            if (call.method == 'Clipboard.getData') {
              return <String, Object?>{'text': clipboardText};
            }
            return null;
          });

      // Simulate active bubble batch whose canonical postUrl differs from shortLink,
      // plus the cross-isolate alias recorded by background_entry.
      final bubbleBatch = DownloadBatch(
        batchId: 'bg_bubble_clip_1',
        source: 'background_service',
        platform: 'xhs',
        postId: '6b08096e000000002a019d88',
        postUrl:
            'https://www.xiaohongshu.com/explore/6b08096e000000002a019d88',
        album: 'EasySave',
        jobs: [
          DownloadJob(
            key: 'bg_bubble_clip_1-0',
            label: 'photo 1',
            filename: '6b08096e000000002a019d88_1.jpg',
            urls: const ['https://example.com/p1.jpg'],
            isImage: true,
            itemIndex: 1,
          )..state = JobState.active,
        ],
      );
      await tester.runAsync(() async {
        // Without a saved post the welcome dialog covers the tabs, and the
        // saved page never opens.
        final db = await HistoryDb.instance();
        await db.upsert(
          HistoryRecord(
            platform: 'xhs',
            postId: 'saved_page_1',
            postUrl: 'https://www.xiaohongshu.com/explore/saved_page_1',
            title: 'Saved Page Post',
            fileCount: 1,
            createdAt: DateTime(2026, 12, 3),
          ),
        );
        final prefs = await SharedPreferences.getInstance();
        await prefs.setStringList('easysave_batches', [bubbleBatch.batchId]);
        await prefs.setString(
          'easysave_batch_${bubbleBatch.batchId}',
          jsonEncode(bubbleBatch.toJson()),
        );
        await recordBatchAliasUrl(bubbleBatch.batchId, shortLink);
        await markBubbleLinkActive(shortLink);
      });

      await tester.pumpWidget(const MaterialApp(home: MainShell()));
      await pumpUntilUi(
        tester,
        description: 'the shell is open',
        ready: () => find.text('已保存').evaluate().isNotEmpty,
        frameDuration: const Duration(milliseconds: 20),
      );
      await settleUi(tester);
      await tester.tap(find.text('已保存'));
      await pumpUntilUi(
        tester,
        description: 'the saved page is open and shows its post',
        ready: () => find
            .descendant(
              of: find.byType(HistoryPage),
              matching: find.text('Saved Page Post'),
            )
            .evaluate()
            .isNotEmpty,
        frameDuration: const Duration(milliseconds: 20),
      );
      await settleUi(tester);

      // Now place the bubble-downloading short link into the clipboard and return to app.
      clipboardText = '分享 $shortLink';
      DevLog.resetRecentForTesting();
      await tester.runAsync(() async {
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      });
      await pumpUntilUi(
        tester,
        description: 'the clipboard check is logged',
        ready: () => DevLog.recentLines(
              200,
            ).any((l) => l.contains('[CLIP] skip reason=inQueue')),
        frameDuration: const Duration(milliseconds: 20),
      );
      await settleUi(tester);

      // Must NOT show the clipboard prompt over HistoryPage.
      expect(find.text('检测到剪贴板链接'), findsNothing);
      // Must emit [CLIP] skip reason=inQueue!
      expect(
        DevLog.recentLines(200).any(
          (l) => l.contains('[CLIP] skip reason=inQueue'),
        ),
        isTrue,
      );
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}
