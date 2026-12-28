import 'dart:convert';
import 'dart:io';

import 'package:easysave/pages/history_page.dart';
import 'package:easysave/pages/main_shell.dart';
import 'package:easysave/pages/parse_page.dart';
import 'package:easysave/services/download_manager.dart';
import 'package:easysave/services/gallery_locator_service.dart';
import 'package:easysave/services/history_db.dart';
import 'package:easysave/theme/app_theme.dart';
import 'package:easysave/widgets/ai_label_badge.dart';
import 'package:easysave/widgets/gallery_browser.dart';
import 'package:easysave/widgets/history_cards.dart';
import 'package:easysave/widgets/verified_asset_image.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'support/pump_until_ui.dart';

class _FailingImageProvider extends ImageProvider<_FailingImageProvider> {
  const _FailingImageProvider(this.id);
  final String id;

  @override
  Future<_FailingImageProvider> obtainKey(ImageConfiguration configuration) =>
      SynchronousFuture(this);

  @override
  ImageStreamCompleter loadImage(
    _FailingImageProvider key,
    ImageDecoderCallback decode,
  ) => OneFrameImageStreamCompleter(
    Future<ImageInfo>.error(StateError('decode_failed')),
  );

  @override
  bool operator ==(Object other) =>
      other is _FailingImageProvider && other.id == id;

  @override
  int get hashCode => id.hashCode;
}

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

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    tempDir = await Directory.systemTemp.createTemp('v115_p2_0a_wrapup_');
    PackageInfo.setMockInitialValues(
      appName: 'EasySave',
      packageName: 'com.james.easysave',
      version: '1.15.0',
      buildNumber: '120',
      buildSignature: '',
    );
  });

  tearDownAll(() async {
    try {
      await tempDir.delete(recursive: true);
    } catch (_) {}
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    HistoryDb.resetInstanceForTesting();
    GalleryLocatorService.instance.resetForTesting();
    DownloadManager.instance.clearBatchesForTesting();
    DownloadManager.instance.resetInitForTesting();
    DownloadManager.instance.downloaderStartForTesting = () async {};
    DownloadManager.instance.allRecordsForTesting = (_) async => const [];
    VerifiedAssetImage.resetKnownPresentForTesting();
    VerifiedAssetImage.existenceForTesting = null;
    VerifiedAssetImage.providerForTesting = null;
    MainShell.resetSessionHintForTesting();

    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(devLogChannel, (_) async => null);
    messenger.setMockMethodCallHandler(pathProviderChannel, (_) async => tempDir.path);
    messenger.setMockMethodCallHandler(photoManagerChannel, (call) async {
      if (call.method == 'getPermissionState' ||
          call.method == 'requestPermissionExtend') {
        return 3;
      }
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
      if (call.method == 'queryHistoryPending' ||
          call.method == 'queryBatchSnapshot' ||
          call.method == 'snapshot') {
        return <Object?>[];
      }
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
    messenger.setMockMethodCallHandler(SystemChannels.platform, (_) async => null);
  });

  tearDown(() async {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, null);
    VerifiedAssetImage.resetKnownPresentForTesting();
    VerifiedAssetImage.existenceForTesting = null;
    VerifiedAssetImage.providerForTesting = null;
    DownloadManager.instance.downloaderStartForTesting = null;
    DownloadManager.instance.allRecordsForTesting = null;
    DownloadManager.instance.resetInitForTesting();
    DownloadManager.instance.clearBatchesForTesting();
    GalleryLocatorService.instance.resetForTesting();
    HistoryDb.resetInstanceForTesting();
  });

  testWidgets(
    'local thumb decode failure tries once per (mediaId, modified), remembers 24h, and invalidates on modification or TTL',
    (tester) async {
      var now = DateTime(2026, 12, 3, 7, 0);
      VerifiedAssetImage.clockForTesting = () => now;
      VerifiedAssetImage.existenceForTesting = (_) async => true;

      var providerCalls = 0;
      var extractCalls = 0;
      VerifiedAssetImage.providerForTesting = (asset, _, _) {
        providerCalls++;
        return _FailingImageProvider('${asset.id}|${asset.modifiedDateSecond}');
      };
      VerifiedAssetImage.extractVideoThumbForTesting = (_, _) async {
        extractCalls++;
        return null;
      };

      final videoAsset = AssetEntity(
        id: '80387',
        typeInt: 2,
        width: 1080,
        height: 1920,
        modifiedDateSecond: 1700000000,
      );

      await tester.pumpWidget(
        MaterialApp(
          home: VerifiedAssetImage(
            videoAsset,
            fallback: const Text('cover-fallback'),
          ),
        ),
      );
      await tester.pump();
      await tester.pump();

      expect(providerCalls, 1);
      expect(extractCalls, 1);
      expect(find.text('cover-fallback'), findsOneWidget);

      // Rebuilding a brand-new widget for the same (mediaId, modified) must
      // render fallback immediately without calling provider or extractor again!
      await tester.pumpWidget(
        MaterialApp(
          home: VerifiedAssetImage(
            AssetEntity(
              id: '80387',
              typeInt: 2,
              width: 1080,
              height: 1920,
              modifiedDateSecond: 1700000000,
            ),
            key: const ValueKey('rebuild-2'),
            fallback: const Text('cover-fallback'),
          ),
        ),
      );
      await tester.pump();
      expect(providerCalls, 1);
      expect(extractCalls, 1);
      expect(find.text('cover-fallback'), findsOneWidget);

      // Modification time change invalidates remembered failure and retries once.
      await tester.pumpWidget(
        MaterialApp(
          home: VerifiedAssetImage(
            AssetEntity(
              id: '80387',
              typeInt: 2,
              width: 1080,
              height: 1920,
              modifiedDateSecond: 1700000999,
            ),
            key: const ValueKey('modified-3'),
            fallback: const Text('cover-fallback'),
          ),
        ),
      );
      await tester.pump();
      await tester.pump();
      expect(providerCalls, 2);
      expect(extractCalls, 2);

      // TTL expiry (24h+) also invalidates the remembered failure.
      now = now.add(const Duration(hours: 25));
      await tester.pumpWidget(
        MaterialApp(
          home: VerifiedAssetImage(
            AssetEntity(
              id: '80387',
              typeInt: 2,
              width: 1080,
              height: 1920,
              modifiedDateSecond: 1700000999,
            ),
            key: const ValueKey('expired-4'),
            fallback: const Text('cover-fallback'),
          ),
        ),
      );
      await tester.pump();
      await tester.pump();
      expect(providerCalls, 3);
      expect(extractCalls, 3);
    },
  );

  testWidgets(
    'video decode failure succeeds when native MediaMetadataRetriever returns a cached frame',
    (tester) async {
      // Minimal valid 1x1 PNG bytes written into a temp file.
      final pngFile = File('${tempDir.path}/frame_80387.png');
      pngFile.writeAsBytesSync(
        base64Decode(
          'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=',
        ),
      );
      VerifiedAssetImage.existenceForTesting = (_) async => true;
      VerifiedAssetImage.providerForTesting = (asset, _, _) =>
          _FailingImageProvider(asset.id);
      var extractCalls = 0;
      VerifiedAssetImage.extractVideoThumbForTesting = (_, _) async {
        extractCalls++;
        return pngFile.path;
      };

      await tester.pumpWidget(
        MaterialApp(
          home: VerifiedAssetImage(
            AssetEntity(
              id: '80387',
              typeInt: 2,
              width: 1080,
              height: 1920,
              modifiedDateSecond: 1700000111,
            ),
            fallback: const Text('cover-fallback'),
          ),
        ),
      );
      await pumpUntilUi(
        tester,
        description: 'the native frame replaces the failed decode',
        ready: () =>
            extractCalls == 1 && find.byType(Image).evaluate().isNotEmpty,
        frameDuration: const Duration(milliseconds: 20),
      );
      await tester.pump(const Duration(milliseconds: 50));

      expect(extractCalls, 1);
      expect(find.byType(Image), findsOneWidget);
      expect(find.text('cover-fallback'), findsNothing);
    },
  );

  testWidgets(
    '最近保存, waterfall card, list card, and viewer thumbnail strip never show broken_image when local thumb fails',
    (tester) async {
      final asset = AssetEntity(
        id: '80387',
        typeInt: 2,
        width: 1080,
        height: 1920,
        title: '6b08096e000000002a019d88_1.mp4',
      );
      GalleryLocatorService.instance.hasAccessForTesting = true;
      GalleryLocatorService.instance.albumReaderForTesting = () async => [asset];
      GalleryLocatorService.instance.presenceProbeForTesting = (_) async => true;
      await tester.runAsync(() => GalleryLocatorService.instance.scanAlbum());

      VerifiedAssetImage.existenceForTesting = (_) async => true;
      VerifiedAssetImage.providerForTesting = (a, _, _) =>
          _FailingImageProvider(a.id);
      VerifiedAssetImage.extractVideoThumbForTesting = (_, _) async => null;

      final record = HistoryRecord(
        id: 1,
        platform: 'xhs',
        postId: '6b08096e000000002a019d88',
        postUrl: 'https://www.xiaohongshu.com/explore/6b08096e000000002a019d88',
        title: 'Video Post',
        authorName: 'Author',
        aiLabel: '作者声明：包含AI',
        aiLabelSource: 'author',
        fileCount: 1,
        createdAt: DateTime(2026, 12, 3),
        files: [
          HistoryFile(
            filename: '6b08096e000000002a019d88_1.mp4',
            savedAt: 1700000000000,
            mediaId: '80387',
            itemIndex: 1,
            isImage: false,
            status: FileStatus.found,
          ),
        ],
      );
      await tester.runAsync(() async {
        HistoryDb.resetInstanceForTesting();
        final db = await HistoryDb.instance(dbPath: ':memory:');
        HistoryDb.setInstanceForTesting(db);
        await db.clear();
        await db.upsert(record);
      });

      // 1) ParsePage 最近保存
      await tester.pumpWidget(
        MaterialApp(
          theme: buildLightTheme(),
          home: const Scaffold(body: ParsePage()),
        ),
      );
      await pumpUntilUi(
        tester,
        description: 'the video post is shown',
        ready: () => find.text('Video Post').evaluate().isNotEmpty,
        frameDuration: const Duration(milliseconds: 20),
      );
      for (var i = 0; i < 6; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump(const Duration(milliseconds: 40));
      }
      expect(find.byIcon(Icons.broken_image), findsNothing);
      expect(find.text('Video Post'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());

      // 2) WaterfallPostCard + ListPostRow
      await tester.pumpWidget(
        MaterialApp(
          theme: buildLightTheme(),
          home: Scaffold(
            body: SingleChildScrollView(
              child: Column(
                children: [
                  SizedBox(
                    width: 200,
                    height: 260,
                    child: WaterfallPostCard(record: record, onTap: () {}),
                  ),
                  ListPostRow(
                    record: record,
                    onTap: () {},
                    onReparse: () {},
                    onOpenOriginal: () {},
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      for (var i = 0; i < 4; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump(const Duration(milliseconds: 40));
      }
      expect(find.byIcon(Icons.broken_image), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());

      // 3) Viewer thumbnail strip (2 items so strip renders) also shows no broken_image
      await tester.pumpWidget(
        MaterialApp(
          home: GalleryBrowserPage(
            items: [
              GalleryBrowserItem(
                index: 0,
                type: 'image',
                url: '',
                asset: asset,
                status: FileStatus.found,
              ),
              GalleryBrowserItem(
                index: 1,
                type: 'image',
                url: '',
                status: FileStatus.notFound,
                missing: true,
              ),
            ],
            authorName: 'Author',
            title: 'Video Post',
            platform: 'xhs',
            postUrl: record.postUrl,
          ),
        ),
      );
      for (var i = 0; i < 4; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump(const Duration(milliseconds: 40));
      }
      expect(find.byIcon(Icons.broken_image), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'AiLabelBadge has sufficient contrast in both light and dark modes',
    (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: buildLightTheme(),
          home: const Scaffold(
            body: AiLabelBadge(text: 'AI 生成', source: 'platform'),
          ),
        ),
      );
      final lightText = tester.widget<Text>(find.text('AI'));
      expect(lightText.style?.color, isNot(Colors.white));
      expect(
        lightText.style!.color!.computeLuminance(),
        lessThan(0.25),
      );

      await tester.pumpWidget(
        MaterialApp(
          key: const ValueKey('dark'),
          theme: buildDarkTheme(),
          home: const Scaffold(
            body: AiLabelBadge(text: 'AI 生成', source: 'platform'),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final darkText = tester.widget<Text>(find.text('AI'));
      expect(
        darkText.style!.color!.computeLuminance(),
        greaterThan(0.4),
      );
    },
  );

  testWidgets(
    'MainShell and HistoryPage rename 历史 to 已保存 and remove 清空历史记录 menu item',
    (tester) async {
      await tester.runAsync(() async {
        HistoryDb.resetInstanceForTesting();
        final db = await HistoryDb.instance(dbPath: ':memory:');
        HistoryDb.setInstanceForTesting(db);
        await db.clear();
        await db.upsert(
          HistoryRecord(
            platform: 'xhs',
            postId: 'saved_rename_1',
            postUrl: 'https://www.xiaohongshu.com/explore/saved_rename_1',
            title: 'Saved Title',
            fileCount: 1,
            createdAt: DateTime(2026, 12, 3),
          ),
        );
      });

      await tester.pumpWidget(const MaterialApp(home: MainShell()));
      await pumpUntilUi(
        tester,
        // The saved page is built behind the parse page.
        description: 'the shell has read the saved post',
        ready: () => find
            .text('Saved Title', skipOffstage: false)
            .evaluate()
            .isNotEmpty,
        frameDuration: const Duration(milliseconds: 20),
      );
      for (var i = 0; i < 6; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump(const Duration(milliseconds: 40));
      }
      expect(find.text('已保存'), findsWidgets);
      expect(find.text('历史'), findsNothing);

      await tester.pumpWidget(const MaterialApp(home: HistoryPage()));
      await pumpUntilUi(
        tester,
        description: 'the saved page shows its post',
        ready: () => find.text('Saved Title').evaluate().isNotEmpty,
        frameDuration: const Duration(milliseconds: 20),
      );
      for (var i = 0; i < 6; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump(const Duration(milliseconds: 40));
      }
      expect(find.text('已保存'), findsOneWidget);
      expect(find.text('清空历史记录'), findsNothing);
      expect(find.byIcon(Icons.more_vert), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 2));
    },
  );
}
