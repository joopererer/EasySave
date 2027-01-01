import 'dart:async';
import 'dart:convert';

import 'package:easysave/pages/history_page.dart';
import 'package:easysave/services/gallery_locator_service.dart';
import 'package:easysave/services/history_db.dart';
import 'package:easysave/widgets/history_cards.dart';
import 'package:easysave/widgets/history_filter_bar.dart';
import 'package:easysave/widgets/verified_asset_image.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'support/pump_until_ui.dart';

class _StubImageProvider extends ImageProvider<_StubImageProvider> {
  _StubImageProvider(this.id);
  final String id;

  @override
  Future<_StubImageProvider> obtainKey(ImageConfiguration configuration) =>
      SynchronousFuture<_StubImageProvider>(this);

  @override
  ImageStreamCompleter loadImage(
    _StubImageProvider key,
    ImageDecoderCallback decode,
  ) => OneFrameImageStreamCompleter(Completer<ImageInfo>().future);
}

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 8; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 20)),
    );
    await tester.pump();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  testWidgets('HistoryFilterBar supports multiple tags and truncates long names with ellipsis', (
    tester,
  ) async {
    var clearedAuthor = false;
    var clearedStatus = false;

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 320,
            child: HistoryFilterBar(
              tags: [
                HistoryFilterTag(
                  key: const ValueKey('author_tag'),
                  prefix: '创作者：',
                  label: '一个超级无敌非常非常长到一定会在手机窄屏上被省略号截断的创作者昵称',
                  suffix: ' · 3 个帖子',
                  onClear: () => clearedAuthor = true,
                ),
                HistoryFilterTag(
                  key: const ValueKey('status_tag'),
                  label: '已备份',
                  onClear: () => clearedStatus = true,
                ),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    expect(find.byKey(const ValueKey('author_tag')), findsOneWidget);
    expect(find.byKey(const ValueKey('status_tag')), findsOneWidget);
    expect(find.text('创作者：'), findsOneWidget);
    expect(find.text(' · 3 个帖子'), findsOneWidget);

    final nameText = tester.widget<Text>(
      find.text('一个超级无敌非常非常长到一定会在手机窄屏上被省略号截断的创作者昵称'),
    );
    expect(nameText.overflow, TextOverflow.ellipsis);
    expect(nameText.maxLines, 1);

    await tester.tap(
      find.descendant(
        of: find.byKey(const ValueKey('author_tag')),
        matching: find.byIcon(Icons.close),
      ),
    );
    await tester.tap(
      find.descendant(
        of: find.byKey(const ValueKey('status_tag')),
        matching: find.byIcon(Icons.close),
      ),
    );
    expect(clearedAuthor, isTrue);
    expect(clearedStatus, isTrue);
  });

  group('HistoryPage creator filter bar & item count check', () {
    late HistoryDb db;

    void installHarness(WidgetTester tester, List<HistoryRecord> records) {
      SharedPreferences.setMockInitialValues({});
      HistoryDb.resetInstanceForTesting();
      GalleryLocatorService.instance.resetForTesting();
      VerifiedAssetImage.resetKnownPresentForTesting();

      final locator = GalleryLocatorService.instance;
      locator.permissionReaderForTesting = () async => PermissionState.authorized;
      locator.albumReaderForTesting = () async => const [];
      locator.presenceProbeForTesting = (_) async => false;
      locator.setScannedForTesting(
        scanned: true,
        permission: PermissionState.authorized,
        assets: [
          for (final rec in records)
            for (final f in rec.files)
              if (f.status == FileStatus.found && f.mediaId != null)
                AssetEntity(
                  id: f.mediaId!,
                  typeInt: (f.isImage ? AssetType.image : AssetType.video).index,
                  width: 800,
                  height: 800,
                  title: f.filename,
                ),
        ],
      );
      VerifiedAssetImage.existenceForTesting = (_) async => true;
      VerifiedAssetImage.providerForTesting = (asset, _, _) => _StubImageProvider(asset.id);

      const photos = MethodChannel('com.fluttercandies/photo_manager');
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        photos,
        (_) async => 0,
      );
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(photos, null);
        VerifiedAssetImage.providerForTesting = null;
        VerifiedAssetImage.existenceForTesting = null;
        GalleryLocatorService.instance.resetForTesting();
        HistoryDb.resetInstanceForTesting();
      });
    }

    testWidgets(
      'creator filter renders below view switcher with clear button and keeps top row uncrowded',
      (tester) async {
        final missingPost = HistoryRecord(
          platform: 'xhs',
          postId: 'missing_post_1',
          postUrl: 'https://www.xiaohongshu.com/explore/missing_post_1',
          title: 'Missing On Device',
          authorName: '很长的创作者名称测试截断效果_CreatorLongName',
          fileCount: 2,
          createdAt: DateTime.now(),
          itemsJson: jsonEncode([
            {'type': 'image', 'url': 'https://sns-img.xhscdn.com/1.jpg'},
            {'type': 'image', 'url': 'https://sns-img.xhscdn.com/2.jpg'},
          ]),
          files: [
            HistoryFile(
              filename: 'm1.jpg',
              savedAt: 1700000000000,
              mediaId: 'missing-1',
              status: FileStatus.notFound,
              itemIndex: 1,
            ),
            HistoryFile(
              filename: 'm2.jpg',
              savedAt: 1700000000000,
              mediaId: 'missing-2',
              status: FileStatus.notFound,
              itemIndex: 2,
            ),
          ],
        );

        installHarness(tester, [missingPost]);
        await tester.runAsync(() async {
          db = await HistoryDb.instance(dbPath: ':memory:');
          HistoryDb.setInstanceForTesting(db);
          await db.clear();
          await db.upsert(missingPost);
        });

        await tester.pumpWidget(const MaterialApp(home: HistoryPage()));
        await pumpUntilUi(
          tester,
          description: 'the post is read',
          ready: () => tester
            .state<HistoryPageState>(find.byType(HistoryPage))
            .recordCountForTesting > 0,
          frameDuration: const Duration(milliseconds: 20),
        );
        await _settle(tester);

        // No filter bar initially.
        expect(find.byKey(const ValueKey('filter_tag_author')), findsNothing);

        // Switch to Creators and pick the creator.
        await tester.tap(find.byKey(const ValueKey('view_switcher_creators')));
        await pumpUntilUi(
          tester,
          description: 'the creator is shown',
          ready: () => find.text('1 帖 · 0 项').evaluate().isNotEmpty,
          frameDuration: const Duration(milliseconds: 20),
        );
        await _settle(tester);
        expect(find.text('1 帖 · 0 项'), findsOneWidget);

        await tester.tap(find.byType(CreatorCard).first);
        await pumpUntilUi(
          tester,
          description: 'the creator filter is shown',
          ready: () =>
              find.byKey(const ValueKey('filter_tag_author')).evaluate().isNotEmpty,
          frameDuration: const Duration(milliseconds: 20),
        );
        await _settle(tester);

        // Verify filter bar sits BELOW the view switcher & queue buttons row.
        final switcherRect = tester.getRect(
          find.byKey(const ValueKey('view_switcher_posts')),
        );
        final uploadBtnRect = tester.getRect(
          find.byKey(const ValueKey('upload_queue_button')),
        );
        final filterTagRect = tester.getRect(
          find.byKey(const ValueKey('filter_tag_author')),
        );

        expect(
          filterTagRect.top,
          greaterThanOrEqualTo(switcherRect.bottom),
          reason: 'filter bar must sit on its own row below the top switcher bar',
        );
        expect(
          filterTagRect.top,
          greaterThanOrEqualTo(uploadBtnRect.bottom - 1),
          reason: 'filter bar must not be squeezed into the top row next to queue buttons',
        );

        // AppBar item count reflects actual saved (on-device) items: 0 when all are notFound.
        expect(find.text('1 个帖子 · 0 项'), findsOneWidget);
        expect(find.text('创作者：'), findsOneWidget);
        expect(find.text(' · 1 个帖子'), findsOneWidget);

        // Clear via ✕ removes the filter bar.
        await tester.tap(
          find.descendant(
            of: find.byKey(const ValueKey('filter_tag_author')),
            matching: find.byIcon(Icons.close),
          ),
        );
        await pumpUntilUi(
          tester,
          description: 'the creator filter is gone',
          ready: () =>
              find.byKey(const ValueKey('filter_tag_author')).evaluate().isEmpty,
          frameDuration: const Duration(milliseconds: 20),
        );
        await _settle(tester);
        expect(find.byKey(const ValueKey('filter_tag_author')), findsNothing);
      },
    );
  });
}
