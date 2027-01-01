// Shared by the v111_batch3_scroll_position*_test.dart files.

import 'dart:convert';
import 'package:easysave/pages/history_page.dart';
import 'package:easysave/services/gallery_locator_service.dart';
import 'package:easysave/services/history_db.dart';
import 'package:easysave/services/host_bridge.dart';
import 'package:easysave/services/thumbnail_diagnostics.dart';
import 'package:easysave/widgets/verified_asset_image.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'pump_until_ui.dart';

const int scrollPostCount = 40;
const String _png =
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGP4z8DwHwAFAAH/iZk9HQAAAABJRU5ErkJggg==';

HistoryRecord scrollRecord(int index, DateTime createdAt, {String author = 'author'}) =>
    HistoryRecord(
      platform: 'xhs',
      postId: 'post-$index',
      postUrl: 'https://example.test/$index',
      title: 'Post $index',
      authorName: '$author-$index',
      fileCount: 1,
      createdAt: createdAt,
      itemsJson: jsonEncode([
        {
          'type': 'image',
          'url': 'https://sns-img.xhscdn.com/$index.jpg',
          'width': 1200,
          'height': 1600,
        },
      ]),
      files: [
        HistoryFile(
          filename: 'f_$index.jpg',
          savedAt: createdAt.millisecondsSinceEpoch,
          itemIndex: 1,
          mediaId: 'media-$index',
          status: FileStatus.found,
          relativePath: 'Pictures/EasySave/',
        ),
      ],
    );

Future<void> settle(WidgetTester tester, {int frames = 8}) async {
  for (var i = 0; i < frames; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 20)),
    );
    await tester.pump();
  }
}

Future<HistoryPageState> pumpHistory(
  WidgetTester tester, {
  int count = scrollPostCount,
}) async {
  SharedPreferences.setMockInitialValues({});
  HistoryDb.resetInstanceForTesting();
  ThumbnailDiagnostics.instance.resetForTesting();
  VerifiedAssetImage.resetKnownPresentForTesting();

  final assets = <AssetEntity>[
    for (var i = 0; i < count; i++)
      AssetEntity(
        id: 'media-$i',
        typeInt: AssetType.image.index,
        width: 1200,
        height: 1600,
        title: '$i.jpg',
      ),
  ];
  final locator = GalleryLocatorService.instance;
  locator.resetForTesting();
  locator.permissionReaderForTesting = () async => PermissionState.authorized;
  locator.albumReaderForTesting = () async => assets;
  locator.presenceProbeForTesting = (_) async => true;
  locator.setScannedForTesting(
    scanned: true,
    permission: PermissionState.authorized,
    assets: assets,
  );
  VerifiedAssetImage.existenceForTesting = (_) async => true;
  VerifiedAssetImage.providerForTesting = (_, _, _) =>
      MemoryImage(base64Decode(_png));

  final now = DateTime.now();
  await tester.runAsync(() async {
    final db = await HistoryDb.instance(dbPath: ':memory:');
    HistoryDb.setInstanceForTesting(db);
    await db.clear();
    for (var i = 0; i < count; i++) {
      await db.upsert(scrollRecord(i, now.subtract(Duration(seconds: i))));
    }
  });

  final key = GlobalKey<HistoryPageState>();
  await tester.pumpWidget(MaterialApp(home: HistoryPage(key: key)));
  await pumpUntilUi(
    tester,
    description: 'all posts are read',
    ready: () => key.currentState!.recordCountForTesting == count,
    frameDuration: const Duration(milliseconds: 20),
  );
  await settle(tester);
  return key.currentState!;
}

/// Call first in main().
void installScrollPositionHooks() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  tearDown(() {
    VerifiedAssetImage.providerForTesting = null;
    VerifiedAssetImage.existenceForTesting = null;
    GalleryLocatorService.instance.resetForTesting();
    ThumbnailDiagnostics.instance.resetForTesting();
    HistoryDb.resetInstanceForTesting();
    HostBridge.historyRevision.value = 0;
  });
}
