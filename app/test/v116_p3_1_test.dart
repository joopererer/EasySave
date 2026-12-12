import 'dart:io';

import 'package:easysave/pages/history_page.dart';
import 'package:easysave/services/gallery_locator_service.dart';
import 'package:easysave/services/history_db.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const pathProviderChannel = MethodChannel('plugins.flutter.io/path_provider');

  late Directory tempDir;

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    tempDir = await Directory.systemTemp.createTemp('v116_p3_1_');
    PackageInfo.setMockInitialValues(
      appName: 'EasySave',
      packageName: 'com.james.easysave',
      version: '1.16.0-dev',
      buildNumber: '149',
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
  });

  tearDown(() async {
    HistoryDb.resetInstanceForTesting();
    GalleryLocatorService.instance.resetForTesting();
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(pathProviderChannel, null);
  });

  group('HistoryDb coalesced notifyChanged', () {
    test('multiple recordDriveRestore calls for same post coalesce into one notification', () async {
      final db = await HistoryDb.instance();
      VoidCallback? pendingCallback;
      var cancelCount = 0;
      db.coalescedTimerFactoryForTesting = (_, callback) {
        pendingCallback = callback;
        return () => cancelCount++;
      };
      addTearDown(() => db.coalescedTimerFactoryForTesting = null);

      await db.upsert(
        HistoryRecord(
          platform: 'xhs',
          postId: 'post_coalesce',
          title: 'Multi file',
          postUrl: 'https://www.xiaohongshu.com/explore/post_coalesce',
          fileCount: 0,
          createdAt: DateTime.fromMillisecondsSinceEpoch(1700000000000),
          files: [
            for (var i = 1; i <= 6; i++)
              HistoryFile(
                filename: 'f_$i.jpg',
                savedAt: 1700000000000,
                status: FileStatus.cloudOnly,
                itemIndex: i,
                isImage: true,
                assetId: 'xhs:post_coalesce#$i:main',
                driveFileId: 'drv_$i',
                freedAt: 1700000100000,
              ),
          ],
        ),
      );

      var notifyCount = 0;
      void listener() => notifyCount++;
      db.addListener(listener);
      addTearDown(() => db.removeListener(listener));

      for (var i = 1; i <= 6; i++) {
        final ok = await db.recordDriveRestore(
          platform: 'xhs',
          postId: 'post_coalesce',
          assetId: 'xhs:post_coalesce#$i:main',
          driveFileId: 'drv_$i',
          mediaId: '${100 + i}',
          filename: 'f_$i.jpg',
          startedAt: 1700000000,
        );
        expect(ok, isTrue);
      }

      // Immediately after burst: coalesced timer hasn't fired yet
      expect(notifyCount, 0);
      expect(cancelCount, 5);
      expect(pendingCallback, isNotNull);

      // Fire the coalesced timer deterministically.
      pendingCallback!();
      expect(notifyCount, 1);
    });
  });

  group('recoverFreedFilesFromLocator (debug unmark freed)', () {
    test('restores matched files to found and keeps unmatched as cloudOnly', () async {
      final db = await HistoryDb.instance();
      await db.upsert(
        HistoryRecord(
          platform: 'xhs',
          postId: 'post_unmark',
          title: 'Unmark test',
          postUrl: 'https://www.xiaohongshu.com/explore/post_unmark',
          fileCount: 0,
          createdAt: DateTime.fromMillisecondsSinceEpoch(1700000000000),
          files: [
            HistoryFile(
              filename: 'found_back.jpg',
              savedAt: 1700000000000,
              status: FileStatus.cloudOnly,
              itemIndex: 1,
              isImage: true,
              driveFileId: 'drv_1',
              freedAt: 1700000500000,
            ),
            HistoryFile(
              filename: 'still_gone.jpg',
              savedAt: 1700000000000,
              status: FileStatus.cloudOnly,
              itemIndex: 2,
              isImage: true,
              driveFileId: 'drv_2',
              freedAt: 1700000500000,
            ),
          ],
        ),
      );
      final inserted = await db.getByPostId('post_unmark', platform: 'xhs');
      expect(inserted, isNotNull);

      final locator = GalleryLocatorService.instance;
      locator.hasAccessForTesting = true;
      locator.presenceProbeForTesting = (id) async => id == '777';
      locator.setScannedForTesting(
        scanned: true,
        permission: PermissionState.authorized,
        assets: [
          AssetEntity(
            id: '777',
            typeInt: 1,
            width: 100,
            height: 100,
            title: 'found_back.jpg',
          ),
        ],
        relativePaths: {'777': 'Pictures/EasySave/xhs/'},
      );

      final res = await recoverFreedFilesFromLocator(db, locator, inserted!);
      expect(res.recoveredItems, 1);
      expect(res.stillCloudItems, 1);
      expect(res.record, isNotNull);

      final reloaded = await db.getByPostId('post_unmark', platform: 'xhs');
      final f1 = reloaded!.files.firstWhere((f) => f.itemIndex == 1);
      final f2 = reloaded.files.firstWhere((f) => f.itemIndex == 2);

      expect(f1.status, FileStatus.found);
      expect(f1.mediaId, '777');
      expect(f1.freedAt, isNull);

      expect(f2.status, FileStatus.cloudOnly);
      expect(f2.mediaId, isNull);
      expect(f2.freedAt, 1700000500000);
    });

    test('when no files are found in album, keeps all as cloudOnly', () async {
      final db = await HistoryDb.instance();
      await db.upsert(
        HistoryRecord(
          platform: 'xhs',
          postId: 'post_unmark_none',
          title: 'Unmark none',
          postUrl: 'https://www.xiaohongshu.com/explore/post_unmark_none',
          fileCount: 0,
          createdAt: DateTime.fromMillisecondsSinceEpoch(1700000000000),
          files: [
            HistoryFile(
              filename: 'missing.jpg',
              savedAt: 1700000000000,
              status: FileStatus.cloudOnly,
              itemIndex: 1,
              isImage: true,
              driveFileId: 'drv_m',
              freedAt: 1700000500000,
            ),
          ],
        ),
      );
      final inserted = await db.getByPostId('post_unmark_none', platform: 'xhs');

      final locator = GalleryLocatorService.instance;
      locator.hasAccessForTesting = true;
      locator.presenceProbeForTesting = (id) async => id == '777';
      locator.setScannedForTesting(
        scanned: true,
        permission: PermissionState.authorized,
        assets: const [],
      );

      final res = await recoverFreedFilesFromLocator(db, locator, inserted!);
      expect(res.recoveredItems, 0);
      expect(res.stillCloudItems, 1);
      expect(res.record, isNull);

      final reloaded = await db.getByPostId('post_unmark_none', platform: 'xhs');
      expect(reloaded!.files.single.status, FileStatus.cloudOnly);
      expect(reloaded.files.single.freedAt, 1700000500000);
    });
  });
}
