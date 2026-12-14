import 'dart:convert';
import 'dart:io';

import 'package:easysave/services/drive_upload_service.dart';
import 'package:easysave/services/free_space_service.dart';
import 'package:easysave/services/gallery_locator_service.dart';
import 'package:easysave/services/history_db.dart';
import 'package:easysave/services/media_delete_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    tempDir = Directory.systemTemp.createTempSync('easysave_p3_2_test_');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (call) async => tempDir.path,
        );
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    HistoryDb.resetInstanceForTesting();
    GalleryLocatorService.instance.resetForTesting();
    FreeSpaceService.instance.resetJournalRecoveryForTesting();
    final db = await HistoryDb.instance(dbPath: ':memory:');
    HistoryDb.setInstanceForTesting(db);
    await db.clear();
  });

  tearDownAll(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          null,
        );
    try {
      tempDir.deleteSync(recursive: true);
    } catch (_) {}
  });

  DriveUploadJobStatus makeDoneJob({
    required String assetId,
    required String driveFileId,
    String platform = 'xhs',
    String postId = 'p1',
    int itemIndex = 1,
    String role = 'main',
    String mediaId = 'm1',
    int size = 1024,
    DriveBackupState state = DriveBackupState.done,
  }) {
    return DriveUploadJobStatus(
      assetId: assetId,
      mediaId: mediaId,
      platform: platform,
      postId: postId,
      itemIndex: itemIndex,
      role: role,
      fileName: '$postId-$itemIndex.jpg',
      mimeType: role == 'live_video' ? 'video/mp4' : 'image/jpeg',
      downloadedAt: 1700000000000,
      expectedSize: size,
      uploadedBytes: size,
      state: state,
      driveFileId: driveFileId,
    );
  }

  test('Android 10 and below returns unsupportedPlatform and makes no changes', () async {
    final db = await HistoryDb.instance(dbPath: ':memory:');
    HistoryDb.setInstanceForTesting(db);
    await db.upsert(
      HistoryRecord(
        platform: 'xhs',
        postId: 'p_api29',
        title: 'API 29',
        postUrl: 'https://www.xiaohongshu.com/explore/p_api29',
        fileCount: 1,
        createdAt: DateTime.utc(2026, 12, 1),
        files: [
          HistoryFile(
            filename: '1.jpg',
            savedAt: 1700000000000,
            mediaId: '101',
            status: FileStatus.found,
            itemIndex: 1,
            isImage: true,
            size: 1024,
          ),
        ],
      ),
    );
    final inserted = await db.getByPostId('p_api29', platform: 'xhs');

    var deleteCalled = false;
    final res = await FreeSpaceService.instance.freeSpaceForRecords(
      [inserted!],
      db: db,
      supportsBatchDelete: () async => false,
      deleteMedia: (_) async {
        deleteCalled = true;
        return const MediaDeleteOutcome(approved: true, requested: 1);
      },
    );

    expect(res.unsupportedPlatform, isTrue);
    expect(res.message, '系统版本不支持');
    expect(deleteCalled, isFalse);

    final after = await db.getById(inserted.id!);
    expect(after!.files.single.status, FileStatus.found);
    expect(after.files.single.mediaId, '101');
  });

  test('skips every ineligible and verification-failure reason without deleting', () async {
    final db = await HistoryDb.instance(dbPath: ':memory:');
    HistoryDb.setInstanceForTesting(db);
    await db.upsert(
      HistoryRecord(
        platform: 'xhs',
        postId: 'p_reasons',
        title: 'Skip Reasons',
        postUrl: 'https://www.xiaohongshu.com/explore/p_reasons',
        fileCount: 11,
        createdAt: DateTime.utc(2026, 12, 1),
        files: [
          // 1: not_found_in_album (presentFn returns false)
          HistoryFile(
            filename: '1.jpg',
            savedAt: 1700000000000,
            mediaId: 'm_1',
            status: FileStatus.found,
            itemIndex: 1,
            isImage: true,
            size: 1000,
          ),
          // 2: not_backed_up (no DONE job)
          HistoryFile(
            filename: '2.jpg',
            savedAt: 1700000000000,
            mediaId: 'm_2',
            status: FileStatus.found,
            itemIndex: 2,
            isImage: true,
            size: 1000,
          ),
          // 3: transfer_in_progress (uploading)
          HistoryFile(
            filename: '3.jpg',
            savedAt: 1700000000000,
            mediaId: 'm_3',
            status: FileStatus.found,
            itemIndex: 3,
            isImage: true,
            size: 1000,
          ),
          // 4: transfer_in_progress (restoring)
          HistoryFile(
            filename: '4.jpg',
            savedAt: 1700000000000,
            mediaId: 'm_4',
            status: FileStatus.found,
            itemIndex: 4,
            isImage: true,
            size: 1000,
          ),
          // 5: transfer_in_progress (active download)
          HistoryFile(
            filename: '5.jpg',
            savedAt: 1700000000000,
            mediaId: 'm_5',
            status: FileStatus.found,
            itemIndex: 5,
            isImage: true,
            size: 1000,
          ),
          // 6: cloud_not_found
          HistoryFile(
            filename: '6.jpg',
            savedAt: 1700000000000,
            mediaId: 'm_6',
            status: FileStatus.found,
            itemIndex: 6,
            isImage: true,
            size: 1000,
          ),
          // 7: cloud_trashed
          HistoryFile(
            filename: '7.jpg',
            savedAt: 1700000000000,
            mediaId: 'm_7',
            status: FileStatus.found,
            itemIndex: 7,
            isImage: true,
            size: 1000,
          ),
          // 8: cloud_error
          HistoryFile(
            filename: '8.jpg',
            savedAt: 1700000000000,
            mediaId: 'm_8',
            status: FileStatus.found,
            itemIndex: 8,
            isImage: true,
            size: 1000,
          ),
          // 9: size_mismatch
          HistoryFile(
            filename: '9.jpg',
            savedAt: 1700000000000,
            mediaId: 'm_9',
            status: FileStatus.found,
            itemIndex: 9,
            isImage: true,
            size: 1000,
          ),
          // 10: md5_unavailable
          HistoryFile(
            filename: '10.jpg',
            savedAt: 1700000000000,
            mediaId: 'm_10',
            status: FileStatus.found,
            itemIndex: 10,
            isImage: true,
            size: 1000,
          ),
          // 11: md5_mismatch
          HistoryFile(
            filename: '11.jpg',
            savedAt: 1700000000000,
            mediaId: 'm_11',
            status: FileStatus.found,
            itemIndex: 11,
            isImage: true,
            size: 1000,
          ),
          // 12: thumb_failed
          HistoryFile(
            filename: '12.jpg',
            savedAt: 1700000000000,
            mediaId: 'm_12',
            status: FileStatus.found,
            itemIndex: 12,
            isImage: true,
            size: 1000,
          ),
        ],
      ),
    );
    final record = await db.getByPostId('p_reasons', platform: 'xhs');

    final snapshot = [
      makeDoneJob(assetId: 'xhs:p_reasons#1:main', driveFileId: 'd1', postId: 'p_reasons', itemIndex: 1, mediaId: 'm_1'),
      // item 2 has no job
      makeDoneJob(assetId: 'xhs:p_reasons#3:main', driveFileId: '', postId: 'p_reasons', itemIndex: 3, mediaId: 'm_3', state: DriveBackupState.uploading),
      makeDoneJob(assetId: 'xhs:p_reasons#4:main', driveFileId: 'd4', postId: 'p_reasons', itemIndex: 4, mediaId: 'm_4'),
      makeDoneJob(assetId: 'xhs:p_reasons#5:main', driveFileId: 'd5', postId: 'p_reasons', itemIndex: 5, mediaId: 'm_5'),
      makeDoneJob(assetId: 'xhs:p_reasons#6:main', driveFileId: 'd6', postId: 'p_reasons', itemIndex: 6, mediaId: 'm_6'),
      makeDoneJob(assetId: 'xhs:p_reasons#7:main', driveFileId: 'd7', postId: 'p_reasons', itemIndex: 7, mediaId: 'm_7'),
      makeDoneJob(assetId: 'xhs:p_reasons#8:main', driveFileId: 'd8', postId: 'p_reasons', itemIndex: 8, mediaId: 'm_8'),
      makeDoneJob(assetId: 'xhs:p_reasons#9:main', driveFileId: 'd9', postId: 'p_reasons', itemIndex: 9, mediaId: 'm_9'),
      makeDoneJob(assetId: 'xhs:p_reasons#10:main', driveFileId: 'd10', postId: 'p_reasons', itemIndex: 10, mediaId: 'm_10'),
      makeDoneJob(assetId: 'xhs:p_reasons#11:main', driveFileId: 'd11', postId: 'p_reasons', itemIndex: 11, mediaId: 'm_11'),
      makeDoneJob(assetId: 'xhs:p_reasons#12:main', driveFileId: 'd12', postId: 'p_reasons', itemIndex: 12, mediaId: 'm_12'),
    ];

    var deleteCalled = false;
    final res = await FreeSpaceService.instance.freeSpaceForRecords(
      [record!],
      db: db,
      supportsBatchDelete: () async => true,
      loadDriveSnapshot: () async => snapshot,
      probeReleasePresence: (id) async => id == 'm_1'
          ? ReleasePresence.absent
          : ReleasePresence.present,
      isRestoringAsset: (assetId) => assetId == 'xhs:p_reasons#4:main',
      hasActiveDownload: (_, _, idx, _) async => idx == 5,
      verifyDriveFiles: (ids) async => [
        for (final id in ids)
          if (id == 'd6')
            const DriveFileMetadata(fileId: 'd6', ok: false, status: 'cloud_not_found')
          else if (id == 'd7')
            const DriveFileMetadata(fileId: 'd7', ok: false, status: 'cloud_trashed', trashed: true)
          else if (id == 'd8')
            const DriveFileMetadata(fileId: 'd8', ok: false, status: 'cloud_error', httpCode: 500)
          else if (id == 'd9')
            const DriveFileMetadata(fileId: 'd9', ok: true, status: 'ok', size: 999, md5Checksum: 'abcd')
          else if (id == 'd10')
            const DriveFileMetadata(fileId: 'd10', ok: true, status: 'ok', size: 1000, md5Checksum: null)
          else
            DriveFileMetadata(fileId: id, ok: true, status: 'ok', size: 1000, md5Checksum: 'AAAA'),
      ],
      computeMediaMd5: (mediaId) async {
        if (mediaId == 'm_11') {
          return const MediaMd5Result(ok: true, md5: 'bbbb', size: 1000);
        }
        return const MediaMd5Result(ok: true, md5: 'aaaa', size: 1000);
      },
      generateFreedThumbs: (items) async => FreedThumbGenBatchResult(
        total: items.length,
        ok: 0,
        failed: items.length,
        ms: 1,
        results: [
          for (final item in items)
            FreedThumbGenItemResult(
              assetId: item['assetId']!,
              mediaId: item['mediaId']!,
              ok: false,
              reason: 'encode_failed',
            ),
        ],
      ),
      deleteMedia: (_) async {
        deleteCalled = true;
        return const MediaDeleteOutcome(approved: true, requested: 0);
      },
    );

    expect(deleteCalled, isFalse);
    expect(res.freedCount, 0);
    expect(res.skippedCount, 12);
    expect(res.skipReasons[FreeSpaceSkipReason.notFoundInAlbum], 1);
    expect(res.skipReasons[FreeSpaceSkipReason.notBackedUp], 1);
    expect(res.skipReasons[FreeSpaceSkipReason.transferInProgress], 3);
    expect(res.skipReasons[FreeSpaceSkipReason.cloudNotFound], 1);
    expect(res.skipReasons[FreeSpaceSkipReason.cloudTrashed], 1);
    expect(res.skipReasons[FreeSpaceSkipReason.cloudError], 1);
    expect(res.skipReasons[FreeSpaceSkipReason.sizeMismatch], 1);
    expect(res.skipReasons[FreeSpaceSkipReason.md5Unavailable], 1);
    expect(res.skipReasons[FreeSpaceSkipReason.md5Mismatch], 1);
    expect(res.skipReasons[FreeSpaceSkipReason.thumbFailed], 1);

    final after = await db.getById(record.id!);
    expect(after!.files, hasLength(12));
    expect(
      after.files.singleWhere((f) => f.mediaId == 'm_1').status,
      FileStatus.notFound,
    );
    expect(after.files.where((f) => f.mediaId != 'm_1'), hasLength(11));
    expect(
      after.files.where((f) => f.mediaId != 'm_1')
          .every((f) => f.status == FileStatus.found),
      isTrue,
    );
  });

  test('Live photo group is atomic across candidate, MD5, and thumb checks', () async {
    final db = await HistoryDb.instance(dbPath: ':memory:');
    HistoryDb.setInstanceForTesting(db);
    await db.upsert(
      HistoryRecord(
        platform: 'xhs',
        postId: 'p_live',
        title: 'Live Atomicity',
        postUrl: 'https://www.xiaohongshu.com/explore/p_live',
        fileCount: 4,
        createdAt: DateTime.utc(2026, 12, 1),
        files: [
          // Group 1: live_video not backed up -> whole group skipped as live_pair_incomplete
          HistoryFile(
            filename: '1.jpg',
            savedAt: 1700000000000,
            mediaId: 'l1_img',
            status: FileStatus.found,
            itemIndex: 1,
            isImage: true,
            pairId: 'p_live#1',
            size: 1000,
          ),
          HistoryFile(
            filename: '1.mp4',
            savedAt: 1700000000000,
            mediaId: 'l1_vid',
            status: FileStatus.found,
            itemIndex: 1,
            isImage: false,
            pairId: 'p_live#1',
            size: 2000,
          ),
          // Group 2: live_video MD5 mismatch -> whole group skipped, deleteMedia never called
          HistoryFile(
            filename: '2.jpg',
            savedAt: 1700000000000,
            mediaId: 'l2_img',
            status: FileStatus.found,
            itemIndex: 2,
            isImage: true,
            pairId: 'p_live#2',
            size: 1000,
          ),
          HistoryFile(
            filename: '2.mp4',
            savedAt: 1700000000000,
            mediaId: 'l2_vid',
            status: FileStatus.found,
            itemIndex: 2,
            isImage: false,
            pairId: 'p_live#2',
            size: 2000,
          ),
        ],
      ),
    );
    final record = await db.getByPostId('p_live', platform: 'xhs');

    final snapshot = [
      makeDoneJob(assetId: 'xhs:p_live#1:main', driveFileId: 'dl1_img', postId: 'p_live', itemIndex: 1, mediaId: 'l1_img'),
      // l1_vid intentionally missing
      makeDoneJob(assetId: 'xhs:p_live#2:main', driveFileId: 'dl2_img', postId: 'p_live', itemIndex: 2, mediaId: 'l2_img', size: 1000),
      makeDoneJob(assetId: 'xhs:p_live#2:live_video', driveFileId: 'dl2_vid', postId: 'p_live', itemIndex: 2, role: 'live_video', mediaId: 'l2_vid', size: 2000),
      makeDoneJob(assetId: 'xhs:p_live#2:xmp', driveFileId: 'dl2_xmp', postId: 'p_live', itemIndex: 2, role: 'xmp', mediaId: '', size: 200),
    ];

    var deleteCalled = false;
    final res = await FreeSpaceService.instance.freeSpaceForRecords(
      [record!],
      db: db,
      supportsBatchDelete: () async => true,
      loadDriveSnapshot: () async => snapshot,
      isMediaPresent: (_) async => true,
      isRestoringAsset: (_) => false,
      hasActiveDownload: (_, _, _, _) async => false,
      verifyDriveFiles: (ids) async => [
        for (final id in ids)
          DriveFileMetadata(
            fileId: id,
            ok: true,
            status: 'ok',
            size: id == 'dl2_vid' ? 2000 : (id == 'dl2_xmp' ? 200 : 1000),
            md5Checksum: 'abcd',
          ),
      ],
      computeMediaMd5: (mediaId) async => MediaMd5Result(
        ok: true,
        md5: mediaId == 'l2_vid' ? 'wrong' : 'abcd',
        size: mediaId == 'l2_vid' ? 2000 : 1000,
      ),
      generateFreedThumbs: (_) async => const FreedThumbGenBatchResult(
        total: 0,
        ok: 0,
        failed: 0,
        ms: 0,
        results: [],
      ),
      deleteMedia: (_) async {
        deleteCalled = true;
        return const MediaDeleteOutcome(approved: true, requested: 0);
      },
    );

    expect(deleteCalled, isFalse);
    expect(res.freedCount, 0);
    expect(res.skippedCount, 4);
    expect(res.skipReasons[FreeSpaceSkipReason.notBackedUp], 1);
    expect(res.skipReasons[FreeSpaceSkipReason.groupBlocked], 2);
    expect(res.skipReasons[FreeSpaceSkipReason.md5Mismatch], 1);
    expect(res.summary.blockedPostCount, 1);
    expect(res.summary.directFailureCount, 2);
    expect(res.summary.incompleteLiveGroupCount, 2);
    expect(res.fileOutcomes, hasLength(4));
    expect(res.fileOutcomes.every((o) => !o.freed), isTrue);
    expect({for (final o in res.fileOutcomes) o.assetId: o.skipReason}, {
      'xhs:p_live#1:main': FreeSpaceSkipReason.groupBlocked,
      'xhs:p_live#1:live_video': FreeSpaceSkipReason.notBackedUp,
      'xhs:p_live#2:main': FreeSpaceSkipReason.groupBlocked,
      'xhs:p_live#2:live_video': FreeSpaceSkipReason.md5Mismatch,
    });
  });

  test('batches >200 URIs: cancelling batch 2 keeps batch 1 freed, batch 2 remains found', () async {
    final db = await HistoryDb.instance(dbPath: ':memory:');
    HistoryDb.setInstanceForTesting(db);
    const totalFiles = 205;
    final files = <HistoryFile>[
      for (var i = 1; i <= totalFiles; i++)
        HistoryFile(
          filename: '$i.jpg',
          savedAt: 1700000000000,
          mediaId: 'm_$i',
          status: FileStatus.found,
          itemIndex: i,
          isImage: true,
          size: 500,
        ),
    ];
    await db.upsert(
      HistoryRecord(
        platform: 'xhs',
        postId: 'p_205',
        title: 'Batch 205',
        postUrl: 'https://www.xiaohongshu.com/explore/p_205',
        fileCount: totalFiles,
        createdAt: DateTime.utc(2026, 12, 1),
        files: files,
      ),
    );
    final record = await db.getByPostId('p_205', platform: 'xhs');

    final snapshot = [
      for (var i = 1; i <= totalFiles; i++)
        makeDoneJob(
          assetId: 'xhs:p_205#$i:main',
          driveFileId: 'd_$i',
          postId: 'p_205',
          itemIndex: i,
          mediaId: 'm_$i',
          size: 500,
        ),
    ];

    final deletedInOs = <String>{};
    var batchCall = 0;

    final res = await FreeSpaceService.instance.freeSpaceForRecords(
      [record!],
      db: db,
      supportsBatchDelete: () async => true,
      loadDriveSnapshot: () async => snapshot,
      isMediaPresent: (id) async => !deletedInOs.contains(id),
      forceRescanAlbum: () async {},
      isRestoringAsset: (_) => false,
      hasActiveDownload: (_, _, _, _) async => false,
      verifyDriveFiles: (ids) async => [
        for (final id in ids)
          DriveFileMetadata(
            fileId: id,
            ok: true,
            status: 'ok',
            size: 500,
            md5Checksum: 'deadbeef',
          ),
      ],
      computeMediaMd5: (_) async => const MediaMd5Result(
        ok: true,
        md5: 'DEADBEEF',
        size: 500,
      ),
      generateFreedThumbs: (items) async => FreedThumbGenBatchResult(
        total: items.length,
        ok: items.length,
        failed: 0,
        ms: 5,
        results: [
          for (final item in items)
            FreedThumbGenItemResult(
              assetId: item['assetId']!,
              mediaId: item['mediaId']!,
              ok: true,
            ),
        ],
      ),
      deleteMedia: (refs) async {
        batchCall++;
        if (batchCall == 1) {
          expect(refs.length, 200);
          for (final r in refs) {
            deletedInOs.add(r.mediaId);
          }
          return MediaDeleteOutcome(approved: true, requested: refs.length);
        }
        expect(refs.length, 5);
        return MediaDeleteOutcome(approved: false, requested: refs.length);
      },
      nowMs: 1700000999000,
    );

    expect(res.totalBatches, 2);
    expect(res.completedBatches, 1);
    expect(res.userCancelled, isTrue);
    expect(res.freedCount, 200);
    expect(res.freedBytes, 200 * 500);
    expect(res.skippedCount, 5);
    expect(res.skipReasons[FreeSpaceSkipReason.userCancelled], 5);

    final after = await db.getById(record.id!);
    final freedFiles = after!.files.where((f) => f.status == FileStatus.cloudOnly).toList();
    final keptFiles = after.files.where((f) => f.status == FileStatus.found).toList();
    expect(freedFiles.length, 200);
    expect(freedFiles.every((f) => f.mediaId == null && f.freedAt == 1700000999000), isTrue);
    expect(keptFiles.length, 5);
    expect(keptFiles.every((f) => f.mediaId != null), isTrue);
    expect(after.isDeleted, isFalse);
    expect(await db.listFreeSpaceJournalEntries(), isEmpty);
  });

  test('still_present after OS approval keeps found status', () async {
    final db = await HistoryDb.instance(dbPath: ':memory:');
    HistoryDb.setInstanceForTesting(db);
    await db.upsert(
      HistoryRecord(
        platform: 'xhs',
        postId: 'p_miui',
        title: 'Still Present',
        postUrl: 'https://www.xiaohongshu.com/explore/p_miui',
        fileCount: 1,
        createdAt: DateTime.utc(2026, 12, 1),
        files: [
          HistoryFile(
            filename: '1.jpg',
            savedAt: 1700000000000,
            mediaId: 'm_miui',
            status: FileStatus.found,
            itemIndex: 1,
            isImage: true,
            size: 1024,
          ),
        ],
      ),
    );
    final record = await db.getByPostId('p_miui', platform: 'xhs');

    final res = await FreeSpaceService.instance.freeSpaceForRecords(
      [record!],
      db: db,
      supportsBatchDelete: () async => true,
      loadDriveSnapshot: () async => [
        makeDoneJob(
          assetId: 'xhs:p_miui#1:main',
          driveFileId: 'd_miui',
          postId: 'p_miui',
          itemIndex: 1,
          mediaId: 'm_miui',
        ),
      ],
      isMediaPresent: (_) async => true, // still in album even after OS approval
      forceRescanAlbum: () async {},
      isRestoringAsset: (_) => false,
      hasActiveDownload: (_, _, _, _) async => false,
      verifyDriveFiles: (_) async => const [
        DriveFileMetadata(
          fileId: 'd_miui',
          ok: true,
          status: 'ok',
          size: 1024,
          md5Checksum: 'abcd',
        ),
      ],
      computeMediaMd5: (_) async => const MediaMd5Result(ok: true, md5: 'abcd', size: 1024),
      generateFreedThumbs: (items) async => FreedThumbGenBatchResult(
        total: 1,
        ok: 1,
        failed: 0,
        ms: 1,
        results: [
          FreedThumbGenItemResult(
            assetId: items.single['assetId']!,
            mediaId: items.single['mediaId']!,
            ok: true,
          ),
        ],
      ),
      deleteMedia: (_) async => const MediaDeleteOutcome(approved: true, requested: 1, remaining: 1),
    );

    expect(res.freedCount, 0);
    expect(res.skippedCount, 1);
    expect(res.skipReasons[FreeSpaceSkipReason.stillPresent], 1);
    final after = await db.getById(record.id!);
    expect(after!.files.single.status, FileStatus.found);
    expect(after.files.single.mediaId, 'm_miui');
    expect(after.files.single.freedAt, isNull);
  });

  test('journal_recover handles gone, still-present, and unverifiable presence', () async {
    final db = await HistoryDb.instance(dbPath: ':memory:');
    HistoryDb.setInstanceForTesting(db);
    await db.upsert(
      HistoryRecord(
        platform: 'xhs',
        postId: 'p_journal',
        title: 'Journal',
        postUrl: 'https://www.xiaohongshu.com/explore/p_journal',
        fileCount: 2,
        createdAt: DateTime.utc(2026, 12, 1),
        files: [
          HistoryFile(
            filename: '1.jpg',
            savedAt: 1700000000000,
            mediaId: 'j_gone',
            status: FileStatus.found,
            itemIndex: 1,
            isImage: true,
          ),
          HistoryFile(
            filename: '2.jpg',
            savedAt: 1700000000000,
            mediaId: 'j_stay',
            status: FileStatus.found,
            itemIndex: 2,
            isImage: true,
          ),
        ],
      ),
    );
    final record = await db.getByPostId('p_journal', platform: 'xhs');

    await db.insertFreeSpaceJournalEntries([
      FreeSpaceJournalEntry(
        assetId: 'xhs:p_journal#1:main',
        mediaId: 'j_gone',
        driveFileId: 'drv_gone',
        platform: 'xhs',
        postId: 'p_journal',
        recordId: record!.id!,
        fileKey: '1_true',
        freedAt: 1700000777000,
      ),
      FreeSpaceJournalEntry(
        assetId: 'xhs:p_journal#2:main',
        mediaId: 'j_stay',
        driveFileId: 'drv_stay',
        platform: 'xhs',
        postId: 'p_journal',
        recordId: record.id!,
        fileKey: '2_true',
        freedAt: 1700000777000,
      ),
    ]);

    // 1. Unverifiable presence: leaves journal untouched
    final unverified = await FreeSpaceService.instance.recoverJournal(
      db: db,
      canVerifyPresence: false,
    );
    expect(unverified.checked, 2);
    expect(unverified.freed, 0);
    expect(unverified.discarded, 0);
    expect((await db.listFreeSpaceJournalEntries()).length, 2);

    // 2. Verifiable presence: j_gone -> cloudOnly; j_stay -> discarded (stays found)
    final recovered = await FreeSpaceService.instance.recoverJournal(
      db: db,
      canVerifyPresence: true,
      isMediaPresent: (id) async => id == 'j_stay',
    );
    expect(recovered.checked, 2);
    expect(recovered.freed, 1);
    expect(recovered.discarded, 1);
    expect(await db.listFreeSpaceJournalEntries(), isEmpty);

    final after = await db.getById(record.id!);
    final f1 = after!.files.firstWhere((f) => f.itemIndex == 1);
    final f2 = after.files.firstWhere((f) => f.itemIndex == 2);
    expect(f1.status, FileStatus.cloudOnly);
    expect(f1.mediaId, isNull);
    expect(f1.freedAt, 1700000777000);
    expect(f1.driveFileId, 'drv_gone');
    expect(f2.status, FileStatus.found);
    expect(f2.mediaId, 'j_stay');
    expect(f2.freedAt, isNull);
  });

  test('cancelToken stops verification before calling deleteMedia and never mutates drive_upload', () async {
    final db = await HistoryDb.instance(dbPath: ':memory:');
    HistoryDb.setInstanceForTesting(db);
    await db.upsert(
      HistoryRecord(
        platform: 'xhs',
        postId: 'p_cancel',
        title: 'Cancel',
        postUrl: 'https://www.xiaohongshu.com/explore/p_cancel',
        fileCount: 1,
        createdAt: DateTime.utc(2026, 12, 1),
        files: [
          HistoryFile(
            filename: '1.jpg',
            savedAt: 1700000000000,
            mediaId: 'm_c',
            status: FileStatus.found,
            itemIndex: 1,
            isImage: true,
            size: 1024,
          ),
        ],
      ),
    );
    final record = await db.getByPostId('p_cancel', platform: 'xhs');

    final token = FreeSpaceCancelToken();
    var deleteCalled = false;
    final res = await FreeSpaceService.instance.freeSpaceForRecords(
      [record!],
      cancelToken: token,
      db: db,
      supportsBatchDelete: () async => true,
      loadDriveSnapshot: () async => [
        makeDoneJob(
          assetId: 'xhs:p_cancel#1:main',
          driveFileId: 'd_c',
          postId: 'p_cancel',
          itemIndex: 1,
          mediaId: 'm_c',
        ),
      ],
      isMediaPresent: (_) async => true,
      isRestoringAsset: (_) => false,
      hasActiveDownload: (_, _, _, _) async => false,
      verifyDriveFiles: (ids) async {
        token.cancel();
        return const [
          DriveFileMetadata(
            fileId: 'd_c',
            ok: true,
            status: 'ok',
            size: 1024,
            md5Checksum: 'abcd',
          ),
        ];
      },
      deleteMedia: (_) async {
        deleteCalled = true;
        return const MediaDeleteOutcome(approved: true, requested: 1);
      },
    );

    expect(res.cancelled, isTrue);
    expect(deleteCalled, isFalse);
    final after = await db.getById(record.id!);
    expect(after!.files.single.status, FileStatus.found);
  });

  test('v9 history_db upgrades to v11, preserves existing rows, and creates usable free_space_journal', () async {
    final v9Path = '${tempDir.path}/legacy_v9_${DateTime.now().microsecondsSinceEpoch}.db';
    final legacyDb = await databaseFactoryFfi.openDatabase(
      v9Path,
      options: OpenDatabaseOptions(
        version: 9,
        onCreate: (db, version) async {
          await db.execute(
            'CREATE TABLE history_records('
            'id INTEGER PRIMARY KEY AUTOINCREMENT,'
            'platform TEXT NOT NULL,'
            'platform_display_name TEXT,'
            'post_id TEXT NOT NULL,'
            'author_name TEXT,'
            'title TEXT,'
            'caption TEXT,'
            'ai_label TEXT,'
            'ai_label_source TEXT,'
            'thumbnail_url TEXT,'
            'post_url TEXT NOT NULL UNIQUE,'
            'file_count INTEGER NOT NULL,'
            'created_at INTEGER NOT NULL,'
            'items_json TEXT,'
            'files_json TEXT,'
            'is_deleted INTEGER DEFAULT 0,'
            'download_error TEXT)',
          );
        },
      ),
    );
    await legacyDb.insert('history_records', {
      'platform': 'xhs',
      'post_id': 'v9_post_1',
      'title': 'V9 Title',
      'post_url': 'https://www.xiaohongshu.com/explore/v9_post_1',
      'file_count': 1,
      'created_at': 1700000000000,
      'files_json': jsonEncode([
        HistoryFile(
          filename: 'v9_1.jpg',
          savedAt: 1700000000000,
          mediaId: '9001',
          status: FileStatus.found,
          itemIndex: 1,
          isImage: true,
        ).toMap(),
      ]),
      'is_deleted': 0,
    });
    await legacyDb.close();

    final upgraded = await HistoryDb.instance(dbPath: v9Path);
    try {
      final existing = await upgraded.getByPostId('v9_post_1', platform: 'xhs');
      expect(existing, isNotNull);
      expect(existing!.title, 'V9 Title');
      expect(existing.files.single.mediaId, '9001');

      await upgraded.insertFreeSpaceJournalEntries([
        FreeSpaceJournalEntry(
          assetId: 'xhs:v9_post_1#1:main',
          mediaId: '9001',
          driveFileId: 'drv_v9',
          platform: 'xhs',
          postId: 'v9_post_1',
          recordId: existing.id!,
          fileKey: '1_true',
          freedAt: 1700000123000,
        ),
      ]);
      final entries = await upgraded.listFreeSpaceJournalEntries();
      expect(entries.length, 1);
      expect(entries.single.driveFileId, 'drv_v9');
      await upgraded.deleteFreeSpaceJournalEntries(['xhs:v9_post_1#1:main']);
      expect(await upgraded.listFreeSpaceJournalEntries(), isEmpty);
    } finally {
      HistoryDb.resetInstanceForTesting();
    }

    final checkDb = await databaseFactoryFfi.openDatabase(v9Path);
    try {
      final versionRows = await checkDb.rawQuery('PRAGMA user_version');
      expect((versionRows.first.values.first as num).toInt(), 11);
    } finally {
      await checkDb.close();
    }
  });

  test('full free-space flow with freed, still_present, and cancelled batch never invokes Drive-mutating methods', () async {
    final driveMethodCalls = <String>[];
    const driveChannel = MethodChannel('easysave/drive');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(driveChannel, (call) async {
      driveMethodCalls.add(call.method);
      return null;
    });
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(driveChannel, null);
    });

    final db = await HistoryDb.instance(dbPath: ':memory:');
    HistoryDb.setInstanceForTesting(db);
    const totalFiles = 202;
    await db.upsert(
      HistoryRecord(
        platform: 'xhs',
        postId: 'p_no_drive_mut',
        title: 'No Drive Mutation',
        postUrl: 'https://www.xiaohongshu.com/explore/p_no_drive_mut',
        fileCount: totalFiles,
        createdAt: DateTime.utc(2026, 12, 1),
        files: [
          for (var i = 1; i <= totalFiles; i++)
            HistoryFile(
              filename: '$i.jpg',
              savedAt: 1700000000000,
              mediaId: 'm_nd_$i',
              status: FileStatus.found,
              itemIndex: i,
              isImage: true,
              size: 512,
            ),
        ],
      ),
    );
    final record = await db.getByPostId('p_no_drive_mut', platform: 'xhs');
    final snapshot = [
      for (var i = 1; i <= totalFiles; i++)
        makeDoneJob(
          assetId: 'xhs:p_no_drive_mut#$i:main',
          driveFileId: 'd_nd_$i',
          postId: 'p_no_drive_mut',
          itemIndex: i,
          mediaId: 'm_nd_$i',
          size: 512,
        ),
    ];

    final deletedInOs = <String>{};
    var batchIdx = 0;
    final res = await FreeSpaceService.instance.freeSpaceForRecords(
      [record!],
      db: db,
      supportsBatchDelete: () async => true,
      loadDriveSnapshot: () async => snapshot,
      // Keep item 1 still_present even after batch 1 approval.
      isMediaPresent: (id) async => id == 'm_nd_1' || !deletedInOs.contains(id),
      forceRescanAlbum: () async {},
      isRestoringAsset: (_) => false,
      hasActiveDownload: (_, _, _, _) async => false,
      verifyDriveFiles: (ids) async => [
        for (final id in ids)
          DriveFileMetadata(
            fileId: id,
            ok: true,
            status: 'ok',
            size: 512,
            md5Checksum: 'abcd',
          ),
      ],
      computeMediaMd5: (_) async =>
          const MediaMd5Result(ok: true, md5: 'abcd', size: 512),
      generateFreedThumbs: (items) async => FreedThumbGenBatchResult(
        total: items.length,
        ok: items.length,
        failed: 0,
        ms: 1,
        results: [
          for (final item in items)
            FreedThumbGenItemResult(
              assetId: item['assetId']!,
              mediaId: item['mediaId']!,
              ok: true,
            ),
        ],
      ),
      deleteMedia: (refs) async {
        batchIdx++;
        if (batchIdx == 1) {
          for (final r in refs) {
            deletedInOs.add(r.mediaId);
          }
          return MediaDeleteOutcome(approved: true, requested: refs.length);
        }
        return MediaDeleteOutcome(approved: false, requested: refs.length);
      },
    );

    expect(res.freedCount, 199);
    expect(res.skipReasons[FreeSpaceSkipReason.stillPresent], 1);
    expect(res.skipReasons[FreeSpaceSkipReason.userCancelled], 2);

    const mutatingDriveMethods = {
      'enqueueUpload',
      'cancel',
      'deleteDriveBackups',
      'markLocalDeleted',
      'markPostsLocalDeleted',
      'upsertPost',
      'enqueuePostJson',
    };
    expect(driveMethodCalls.where(mutatingDriveMethods.contains), isEmpty);
  });

  test('recoverJournal(onlyOnce: true) runs once after presence is verifiable and deduplicates repeat calls', () async {
    final db = await HistoryDb.instance(dbPath: ':memory:');
    HistoryDb.setInstanceForTesting(db);
    await db.upsert(
      HistoryRecord(
        platform: 'xhs',
        postId: 'p_once',
        title: 'Once',
        postUrl: 'https://www.xiaohongshu.com/explore/p_once',
        fileCount: 1,
        createdAt: DateTime.utc(2026, 12, 1),
        files: [
          HistoryFile(
            filename: '1.jpg',
            savedAt: 1700000000000,
            mediaId: 'm_once',
            status: FileStatus.found,
            itemIndex: 1,
            isImage: true,
          ),
        ],
      ),
    );
    final record = await db.getByPostId('p_once', platform: 'xhs');
    await db.insertFreeSpaceJournalEntries([
      FreeSpaceJournalEntry(
        assetId: 'xhs:p_once#1:main',
        mediaId: 'm_once',
        driveFileId: 'drv_once',
        platform: 'xhs',
        postId: 'p_once',
        recordId: record!.id!,
        fileKey: '1_true',
        freedAt: 1700000888000,
      ),
    ]);

    var probeCalls = 0;
    // Before permission is available, onlyOnce does NOT lock out future recovery.
    final prePerm = await FreeSpaceService.instance.recoverJournal(
      db: db,
      canVerifyPresence: false,
      onlyOnce: true,
      isMediaPresent: (_) async {
        probeCalls++;
        return false;
      },
    );
    expect(prePerm.checked, 1);
    expect(prePerm.freed, 0);
    expect(probeCalls, 0);

    // Once permission is available, recovery runs once and deduplicates subsequent calls.
    final first = await FreeSpaceService.instance.recoverJournal(
      db: db,
      canVerifyPresence: true,
      onlyOnce: true,
      isMediaPresent: (_) async {
        probeCalls++;
        return false;
      },
    );
    expect(first.checked, 1);
    expect(first.freed, 1);
    expect(probeCalls, 1);

    final second = await FreeSpaceService.instance.recoverJournal(
      db: db,
      canVerifyPresence: true,
      onlyOnce: true,
      isMediaPresent: (_) async {
        probeCalls++;
        return false;
      },
    );
    expect(second.checked, 0);
    expect(probeCalls, 1);
  });
}
