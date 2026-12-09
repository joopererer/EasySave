import 'dart:async';
import 'dart:io';

import 'package:easysave/pages/history_page.dart';
import 'package:easysave/pages/mine_page.dart';
import 'package:easysave/services/auth.dart';
import 'package:easysave/services/drive_upload_service.dart';
import 'package:easysave/services/gallery_locator_service.dart';
import 'package:easysave/services/history_db.dart';
import 'package:easysave/widgets/drive_backup_badge.dart';
import 'package:easysave/widgets/history_cards.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const pathProviderChannel = MethodChannel('plugins.flutter.io/path_provider');
  const driveChannel = MethodChannel('easysave/drive');
  const hostChannel = MethodChannel('easysave/host');

  late Directory tempDir;

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    tempDir = await Directory.systemTemp.createTemp('v116_p3_1_fix_');
    PackageInfo.setMockInitialValues(
      appName: 'EasySave',
      packageName: 'com.james.easysave',
      version: '1.16.0-dev',
      buildNumber: '150',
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
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(pathProviderChannel, (call) async {
      return tempDir.path;
    });
    messenger.setMockMethodCallHandler(hostChannel, (call) async {
      if (call.method == 'getBubbleState') return false;
      return null;
    });
  });

  tearDown(() async {
    HistoryDb.resetInstanceForTesting();
    GalleryLocatorService.instance.resetForTesting();
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(pathProviderChannel, null);
    messenger.setMockMethodCallHandler(driveChannel, null);
    messenger.setMockMethodCallHandler(hostChannel, null);
  });

  test('mark -> unmark -> re-mark preserves valid mediaId and succeeds thumb_gen', () async {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final generatedMediaIds = <String>[];
    messenger.setMockMethodCallHandler(driveChannel, (call) async {
      if (call.method == 'generateFreedThumbs') {
        final items = (call.arguments as Map)['items'] as List;
        final results = <Map<String, Object?>>[];
        for (final raw in items) {
          final m = raw as Map;
          final mid = m['mediaId'] as String;
          generatedMediaIds.add(mid);
          results.add({
            'assetId': m['assetId'],
            'mediaId': mid,
            'ok': true,
            'reason': null,
          });
        }
        return {
          'total': items.length,
          'ok': items.length,
          'failed': 0,
          'ms': 5,
          'results': results,
        };
      }
      return null;
    });

    final db = await HistoryDb.instance();
    await db.upsert(
      HistoryRecord(
        platform: 'xhs',
        postId: 'p_cycle',
        title: 'Cycle test',
        postUrl: 'https://www.xiaohongshu.com/explore/p_cycle',
        fileCount: 1,
        createdAt: DateTime.fromMillisecondsSinceEpoch(1700000000000),
        files: [
          HistoryFile(
            filename: 'cycle.jpg',
            savedAt: 1700000000000,
            mediaId: '888',
            status: FileStatus.found,
            itemIndex: 1,
            isImage: true,
            assetId: 'xhs:p_cycle#1:main',
          ),
        ],
      ),
    );
    final inserted = await db.getByPostId('p_cycle', platform: 'xhs');
    final recordId = inserted!.id!;

    // 1. Mark freed
    final thumbRes1 = await DriveUploadService.generateFreedThumbs([
      {
        'assetId': 'xhs:p_cycle#1:main',
        'mediaId': inserted.files.single.mediaId!,
        'mimeType': 'image/jpeg',
      },
    ]);
    expect(thumbRes1.ok, 1);
    expect(thumbRes1.failed, 0);
    expect(thumbRes1.results.single.ok, isTrue);

    final freed = await db.markFilesFreed(
      recordId,
      driveFileIdsByFileKey: {'1_true': 'drv_cycle'},
    );
    expect(freed!.files.single.status, FileStatus.cloudOnly);
    expect(freed.files.single.mediaId, isNull);

    // 2. Unmark freed: locator contains a fixed: reference AND real MediaStore asset 888
    final locator = GalleryLocatorService.instance;
    locator.hasAccessForTesting = true;
    locator.presenceProbeForTesting = (id) async => id == '888';
    locator.setScannedForTesting(
      scanned: true,
      permission: PermissionState.authorized,
      assets: [
        AssetEntity(
          id: 'fixed:123',
          typeInt: 1,
          width: 100,
          height: 100,
          title: 'cycle.jpg',
        ),
        AssetEntity(
          id: '888',
          typeInt: 1,
          width: 100,
          height: 100,
          title: 'cycle.jpg',
        ),
      ],
      relativePaths: {'888': 'Pictures/EasySave/xhs/'},
    );

    final unmarkRes = await recoverFreedFilesFromLocator(db, locator, freed);
    expect(unmarkRes.recoveredItems, 1);
    expect(unmarkRes.stillCloudItems, 0);
    final restoredFile = unmarkRes.record!.files.single;
    expect(restoredFile.status, FileStatus.found);
    expect(restoredFile.mediaId, '888');
    expect(await locator.isPresent(restoredFile.mediaId!), isTrue);

    // 3. Re-mark freed -> thumb_gen succeeds with valid mediaId 888
    final thumbRes2 = await DriveUploadService.generateFreedThumbs([
      {
        'assetId': 'xhs:p_cycle#1:main',
        'mediaId': restoredFile.mediaId!,
        'mimeType': 'image/jpeg',
      },
    ]);
    expect(thumbRes2.ok, 1);
    expect(thumbRes2.failed, 0);
    expect(generatedMediaIds, ['888', '888']);
  });

  testWidgets('offline cold start with DONE snapshot & cloudOnly DB keeps cloudOnly badge', (tester) async {
    final locator = GalleryLocatorService.instance;
    locator.hasAccessForTesting = true;
    locator.presenceProbeForTesting = (_) async => true;
    locator.setScannedForTesting(
      scanned: true,
      permission: PermissionState.authorized,
      assets: [
        AssetEntity(
          id: '999',
          typeInt: 1,
          width: 100,
          height: 100,
          title: 'offline.jpg',
        ),
      ],
    );

    final record = HistoryRecord(
      id: 10,
      platform: 'xhs',
      postId: 'p_offline',
      title: 'Offline CloudOnly',
      postUrl: 'https://www.xiaohongshu.com/explore/p_offline',
      fileCount: 0,
      createdAt: DateTime.fromMillisecondsSinceEpoch(1700000000000),
      files: [
        HistoryFile(
          filename: 'offline.jpg',
          savedAt: 1700000000000,
          mediaId: null,
          status: FileStatus.cloudOnly,
          itemIndex: 1,
          isImage: true,
          driveFileId: 'drv_off',
          freedAt: 1700000100000,
        ),
      ],
    );

    // Background scan must not overwrite cloudOnly -> found
    await locator.syncRecord(record);
    expect(record.files.single.status, FileStatus.cloudOnly);

    final effectiveState = resolveCardDriveState(record, DriveBackupState.done);
    expect(effectiveState, DriveBackupState.cloudOnly);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 180,
            child: WaterfallPostCard(
              record: record,
              driveBackupState: effectiveState,
              onTap: () {},
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    final badge = tester.widget<DriveBackupBadge>(find.byType(DriveBackupBadge));
    expect(badge.state, DriveBackupState.cloudOnly);
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  testWidgets('MinePage shows version immediately before slow login probes complete', (tester) async {
    final hangingProbe = Completer<SessionStatus>();
    await tester.pumpWidget(
      MaterialApp(
        home: MinePage(
          xhsSessionProbe: ({String entry = 'unknown'}) => hangingProbe.future,
        ),
      ),
    );

    // Allow local futures (AppSettings.load + PackageInfo.fromPlatform) to resolve
    await tester.pump(const Duration(milliseconds: 50));
    await tester.scrollUntilVisible(
      find.textContaining('1.16.0-dev+150'),
      300,
      scrollable: find.byType(Scrollable).first,
    );

    expect(find.textContaining('1.16.0-dev+150'), findsOneWidget);
  });

  test('clearAppTempCache deletes easysave_ temp files but preserves freed_thumbs', () async {
    final isolatedTemp = Directory('${tempDir.path}/sys_temp')..createSync(recursive: true);
    final freedDir = Directory('${tempDir.path}/freed_thumbs')..createSync(recursive: true);
    final freedThumb = File('${freedDir.path}/keep_me.jpg')..writeAsBytesSync([1, 2, 3]);
    final tmpFile = File('${isolatedTemp.path}/easysave_p3_1_test_tmp.txt')
      ..writeAsStringSync('temp');

    await MinePage.clearAppTempCache(tempDir: isolatedTemp);

    expect(tmpFile.existsSync(), isFalse);
    expect(freedThumb.existsSync(), isTrue);
  });
}
