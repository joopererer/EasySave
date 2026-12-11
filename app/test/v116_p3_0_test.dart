import 'dart:convert';
import 'dart:io';

import 'package:easysave/pages/history_page.dart';
import 'package:easysave/services/drive_upload_service.dart';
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
    tempDir = await Directory.systemTemp.createTemp('v116_p3_0_');
    PackageInfo.setMockInitialValues(
      appName: 'EasySave',
      packageName: 'com.james.easysave',
      version: '1.16.0-dev',
      buildNumber: '148',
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

  group('HistoryFile freedAt serialization', () {
    test('serializes freed_at when set and omits when null', () {
      final withFreed = HistoryFile(
        filename: 'a.jpg',
        savedAt: 1000,
        status: FileStatus.cloudOnly,
        itemIndex: 1,
        driveFileId: 'drv_1',
        freedAt: 1700000123456,
      );
      final map = withFreed.toMap();
      expect(map['freed_at'], 1700000123456);
      final decoded = HistoryFile.fromMap(map);
      expect(decoded.freedAt, 1700000123456);
      expect(decoded.status, FileStatus.cloudOnly);

      final withoutFreed = HistoryFile(
        filename: 'b.jpg',
        savedAt: 1000,
        status: FileStatus.found,
        itemIndex: 1,
      );
      expect(withoutFreed.toMap().containsKey('freed_at'), isFalse);
    });

    test('legacy files_json without freed_at deserializes cleanly', () {
      final legacy = HistoryFile.fromMap({
        'filename': 'legacy.jpg',
        'saved_at': 1000,
        'media_id': '42',
        'status': 'found',
        'item_index': 1,
        'is_image': 1,
      });
      expect(legacy.freedAt, isNull);
      expect(legacy.status, FileStatus.found);
      expect(legacy.mediaId, '42');
    });

    test('copyWith clearFreedAt and clearMediaId clear fields', () {
      final f = HistoryFile(
        filename: 'a.jpg',
        savedAt: 1000,
        mediaId: '99',
        status: FileStatus.cloudOnly,
        itemIndex: 1,
        freedAt: 1700000123456,
      );
      final cleared = f.copyWith(clearFreedAt: true, clearMediaId: true);
      expect(cleared.freedAt, isNull);
      expect(cleared.mediaId, isNull);
    });
  });

  group('HistoryDb freed lifecycle & recentSavedRecords', () {
    test('markFilesFreed sets cloudOnly + freedAt, keeps recentSavedRecords, and recordDriveRestore clears freedAt', () async {
      final db = await HistoryDb.instance();
      await db.clear();
      await db.upsert(
        HistoryRecord(
          platform: 'xhs',
          postId: 'post_free_1',
          title: 'Freed Post',
          postUrl: 'https://www.xiaohongshu.com/explore/post_free_1',
          fileCount: 1,
          createdAt: DateTime.fromMillisecondsSinceEpoch(1700000000000),
          files: [
            HistoryFile(
              filename: 'xhs_1.jpg',
              savedAt: 1700000000000,
              mediaId: '101',
              status: FileStatus.found,
              itemIndex: 1,
              isImage: true,
              assetId: 'xhs:post_free_1#1:main',
              size: 12345,
              md5: 'abc123',
            ),
          ],
        ),
      );
      final inserted = await db.getByPostId('post_free_1', platform: 'xhs');
      final recordId = inserted!.id!;

      final updated = await db.markFilesFreed(
        recordId,
        driveFileIdsByFileKey: {'1_true': 'drv_file_1'},
        freedAtMs: 1700000500000,
      );
      expect(updated, isNotNull);
      expect(updated!.isDeleted, isFalse);
      expect(updated.files.single.status, FileStatus.cloudOnly);
      expect(updated.files.single.mediaId, isNull);
      expect(updated.files.single.driveFileId, 'drv_file_1');
      expect(updated.files.single.freedAt, 1700000500000);

      final recent = await db.recent(limit: 10);
      final shown = recentSavedRecords(recent);
      expect(shown.map((r) => r.postId), contains('post_free_1'));
      expect(shown.first.catalogFiles.length, 1);

      final restored = await db.recordDriveRestore(
        platform: 'xhs',
        postId: 'post_free_1',
        assetId: 'xhs:post_free_1#1:main',
        driveFileId: 'drv_file_1',
        mediaId: '202',
        filename: 'xhs_1.jpg',
        startedAt: 1700000000,
        size: 12345,
        md5: 'abc123',
      );
      expect(restored, isTrue);

      final afterRestore = await db.recent(limit: 10);
      final file = afterRestore
          .firstWhere((r) => r.postId == 'post_free_1')
          .files
          .single;
      expect(file.status, FileStatus.found);
      expect(file.mediaId, '202');
      expect(file.freedAt, isNull);
    });
  });

  group('GalleryLocatorService cloudOnly protection', () {
    test('syncRecord does not downgrade cloudOnly to notFound', () async {
      final locator = GalleryLocatorService.instance;
      locator.hasAccessForTesting = true;
      locator.presenceProbeForTesting = (_) async => false;
      locator.setScannedForTesting(
        scanned: true,
        permission: PermissionState.authorized,
        assets: const [],
      );

      final record = HistoryRecord(
        platform: 'xhs',
        postId: 'p_cloud_1',
        postUrl: 'https://www.xiaohongshu.com/explore/p_cloud_1',
        fileCount: 0,
        createdAt: DateTime.fromMillisecondsSinceEpoch(1700000000000),
        files: [
          HistoryFile(
            filename: 'cloud.jpg',
            savedAt: 1700000000000,
            mediaId: null,
            status: FileStatus.cloudOnly,
            itemIndex: 1,
            isImage: true,
            driveFileId: 'drv_1',
            freedAt: 1700000100000,
          ),
        ],
      );

      await locator.syncRecord(record);
      expect(record.files.single.status, FileStatus.cloudOnly);
      expect(record.files.single.freedAt, 1700000100000);
    });
  });

  group('Card DriveBadge & partial cloudOnly helpers', () {
    HistoryRecord buildRecord(List<HistoryFile> files) => HistoryRecord(
      id: 1,
      platform: 'xhs',
      postId: 'p_badge',
      postUrl: 'https://www.xiaohongshu.com/explore/p_badge',
      fileCount: files.where(isSavedHistoryFile).length,
      createdAt: DateTime.fromMillisecondsSinceEpoch(1700000000000),
      itemsJson: jsonEncode([
        for (final f in files)
          if (f.isImage) {'type': 'image', 'url': f.filename},
      ]),
      files: files,
    );

    test('all cloudOnly shows cloudOnly badge when post state is done or none', () {
      final record = buildRecord([
        HistoryFile(
          filename: '1.jpg',
          savedAt: 1,
          status: FileStatus.cloudOnly,
          itemIndex: 1,
          driveFileId: 'd1',
          freedAt: 100,
        ),
        HistoryFile(
          filename: '2.jpg',
          savedAt: 1,
          status: FileStatus.cloudOnly,
          itemIndex: 2,
          driveFileId: 'd2',
          freedAt: 100,
        ),
      ]);

      expect(resolveCardDriveState(record, DriveBackupState.done), DriveBackupState.cloudOnly);
      expect(resolveCardDriveState(record, DriveBackupState.none), DriveBackupState.cloudOnly);
      expect(resolveCardDriveState(record, DriveBackupState.cloudMissing), DriveBackupState.cloudMissing);
      expect(resolveCardDriveState(record, DriveBackupState.restoring), DriveBackupState.restoring);
      expect(partialCloudOnlyItemCount(record), 0);
    });

    test('partial cloudOnly keeps post badge state and counts cloudOnly items (Live = 1 item)', () {
      final record = buildRecord([
        HistoryFile(
          filename: '1.jpg',
          savedAt: 1,
          mediaId: '11',
          status: FileStatus.found,
          itemIndex: 1,
          isImage: true,
        ),
        HistoryFile(
          filename: '2.jpg',
          savedAt: 1,
          status: FileStatus.cloudOnly,
          itemIndex: 2,
          isImage: true,
          pairId: 'p_badge#2',
          driveFileId: 'd2_img',
          freedAt: 100,
        ),
        HistoryFile(
          filename: '2.mp4',
          savedAt: 1,
          status: FileStatus.cloudOnly,
          itemIndex: 2,
          isImage: false,
          pairId: 'p_badge#2',
          driveFileId: 'd2_vid',
          freedAt: 100,
        ),
      ]);

      expect(resolveCardDriveState(record, DriveBackupState.done), DriveBackupState.done);
      expect(partialCloudOnlyItemCount(record), 1);
    });

    test('no cloudOnly keeps post badge state and partial count 0', () {
      final record = buildRecord([
        HistoryFile(
          filename: '1.jpg',
          savedAt: 1,
          mediaId: '11',
          status: FileStatus.found,
          itemIndex: 1,
        ),
      ]);

      expect(resolveCardDriveState(record, DriveBackupState.done), DriveBackupState.done);
      expect(resolveCardDriveState(record, DriveBackupState.none), DriveBackupState.none);
      expect(partialCloudOnlyItemCount(record), 0);
    });
  });
}
