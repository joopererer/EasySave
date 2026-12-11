import 'dart:convert';
import 'dart:io';

import 'package:easysave/services/download_manager.dart';
import 'package:easysave/services/gallery_locator_service.dart';
import 'package:easysave/services/history_db.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const pathProviderChannel = MethodChannel('plugins.flutter.io/path_provider');

  late Directory tempDir;

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    tempDir = await Directory.systemTemp.createTemp('v116_settle_recovery_');
    PackageInfo.setMockInitialValues(
      appName: 'EasySave',
      packageName: 'com.james.easysave',
      version: '1.16.0-dev',
      buildNumber: '151',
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
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(pathProviderChannel, (call) async {
      return tempDir.path;
    });
  });

  tearDown(() async {
    HistoryDb.resetInstanceForTesting();
    GalleryLocatorService.instance.resetForTesting();
    DownloadManager.instance.clearBatchesForTesting();
    DownloadManager.instance.resetInitForTesting();
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(pathProviderChannel, null);
  });

  group('Residual batch settle_repair & cleanup', () {
    test('settled residual batch does not trigger settle_repair on cloudOnly post and is cleaned up', () async {
      final db = await HistoryDb.instance();
      await db.clear();
      await db.upsert(
        HistoryRecord(
          platform: 'xhs',
          postId: '6b126ede000000000902e3ca',
          title: 'Freed post',
          postUrl: 'https://www.xiaohongshu.com/explore/6b126ede000000000902e3ca',
          fileCount: 0,
          createdAt: DateTime.fromMillisecondsSinceEpoch(1700000000000),
          files: [
            HistoryFile(
              filename: 'xhs_1.jpg',
              savedAt: 1700000000000,
              mediaId: null,
              status: FileStatus.cloudOnly,
              itemIndex: 1,
              isImage: true,
              driveFileId: 'drv_1',
              freedAt: 1700000500000,
            ),
          ],
        ),
      );

      final batchId = 'main-1796772170298453-1';
      final batch = DownloadBatch(
        batchId: batchId,
        startedAt: 1700000000000,
        album: 'EasySave',
        postUrl: 'https://www.xiaohongshu.com/explore/6b126ede000000000902e3ca',
        platform: 'xhs',
        postId: '6b126ede000000000902e3ca',
        source: DownloadBatch.sourceMain,
        updatedAt: 1700000005000,
        pipeline: DownloadBatch.pipelineTransfer,
        jobs: [
          DownloadJob(
            key: 'job_1',
            label: '1',
            filename: 'xhs_1.jpg',
            urls: const ['https://example.com/1.jpg'],
            isImage: true,
            itemIndex: 1,
          )
            ..state = JobState.done
            ..saved = true
            ..mediaId = 'old_deleted_media_id',
        ],
      )..historyWritten = true;

      final prefs = await SharedPreferences.getInstance();
      await prefs.setStringList('easysave_batches', [batchId]);
      await prefs.setString('easysave_batch_$batchId', jsonEncode(batch.toJson()));

      // 1. Repair check must NOT treat cloudOnly (fileCount == 0, files.isNotEmpty) as unsettled
      final repaired =
          await DownloadManager.instance.repairUnsettledSavedBatchesForTesting();
      expect(repaired, isFalse);

      final afterRepair = await db.getByPostId(
        '6b126ede000000000902e3ca',
        platform: 'xhs',
      );
      expect(afterRepair!.files.single.status, FileStatus.cloudOnly);
      expect(afterRepair.files.single.mediaId, isNull);
      expect(afterRepair.files.single.freedAt, 1700000500000);

      // 2. Without settledAt (or still visible in download queue within 7 days),
      // cleanupStaleBatches must keep it.
      final keptLegacy = await DownloadManager.instance.cleanupStaleBatches(
        dryRun: false,
        nowMs: 1700000010000,
      );
      expect(keptLegacy.checked, 1);
      expect(keptLegacy.removed, 0);
      expect(prefs.getString('easysave_batch_$batchId'), isNotNull);

      // Set settledAt; within 7 days and not hidden by user -> still kept.
      final settledAt = 1700000006000;
      batch.settledAt = settledAt;
      await prefs.setString('easysave_batch_$batchId', jsonEncode(batch.toJson()));

      final within7Days = await DownloadManager.instance.cleanupStaleBatches(
        dryRun: false,
        nowMs: settledAt + const Duration(days: 6).inMilliseconds,
      );
      expect(within7Days.checked, 1);
      expect(within7Days.removed, 0);
      expect(prefs.getString('easysave_batch_$batchId'), isNotNull);

      // 3. Once user clears it in download queue ('downloadQueueHidden136'),
      // dryRun reports 1 and real cleanup removes it.
      await prefs.setStringList('downloadQueueHidden136', [
        'batch:$batchId:${batch.updatedAt}',
      ]);
      final dry = await DownloadManager.instance.cleanupStaleBatches(
        dryRun: true,
        nowMs: settledAt + const Duration(hours: 1).inMilliseconds,
      );
      expect(dry.checked, 1);
      expect(dry.removed, 1);
      expect(prefs.getString('easysave_batch_$batchId'), isNotNull);

      final cleaned = await DownloadManager.instance.cleanupStaleBatches(
        dryRun: false,
        nowMs: settledAt + const Duration(hours: 1).inMilliseconds,
      );
      expect(cleaned.checked, 1);
      expect(cleaned.removed, 1);
      expect(prefs.getString('easysave_batch_$batchId'), isNull);
      expect(prefs.getStringList('easysave_batches'), isEmpty);

      final secondRun =
          await DownloadManager.instance.cleanupStaleBatches(dryRun: false);
      expect(secondRun.checked, 0);
      expect(secondRun.removed, 0);
    });

    test('cleanupStaleBatches removes settled batch older than 7 days even if not hidden', () async {
      final prefs = await SharedPreferences.getInstance();
      const batchId = 'main-expired-1';
      final settledAt = 1700000000000;
      final batch = DownloadBatch(
        batchId: batchId,
        startedAt: 1700000000000,
        album: 'EasySave',
        postUrl: 'https://www.xiaohongshu.com/explore/p_exp',
        platform: 'xhs',
        postId: 'p_exp',
        source: DownloadBatch.sourceMain,
        updatedAt: 1700000001000,
        pipeline: DownloadBatch.pipelineTransfer,
        jobs: [
          DownloadJob(
            key: 'job_exp_1',
            label: '1',
            filename: 'xhs_exp.jpg',
            urls: const ['https://example.com/exp.jpg'],
            isImage: true,
            itemIndex: 1,
          )
            ..state = JobState.done
            ..saved = true
            ..mediaId = '999',
        ],
      )
        ..historyWritten = true
        ..settledAt = settledAt;

      await prefs.setStringList('easysave_batches', [batchId]);
      await prefs.setString('easysave_batch_$batchId', jsonEncode(batch.toJson()));

      final removed = await DownloadManager.instance.cleanupStaleBatches(
        dryRun: false,
        nowMs: settledAt + const Duration(days: 8).inMilliseconds,
      );
      expect(removed.checked, 1);
      expect(removed.removed, 1);
      expect(prefs.getString('easysave_batch_$batchId'), isNull);
      expect(prefs.getStringList('easysave_batches'), isEmpty);
    });
  });

  group('HistoryDb.upsert download-recovery guards', () {
    test('does not overwrite cloudOnly, deleted, or valid found mediaId, and skips non-existent incoming mediaId', () async {
      final db = await HistoryDb.instance();
      await db.clear();
      await db.upsert(
        HistoryRecord(
          platform: 'xhs',
          postId: 'p_rec_guard',
          title: 'Recovery Guard',
          postUrl: 'https://www.xiaohongshu.com/explore/p_rec_guard',
          fileCount: 1,
          createdAt: DateTime.fromMillisecondsSinceEpoch(1700000000000),
          files: [
            HistoryFile(
              filename: '1_cloud.jpg',
              savedAt: 1700000000000,
              mediaId: null,
              status: FileStatus.cloudOnly,
              itemIndex: 1,
              isImage: true,
              driveFileId: 'drv_1',
              freedAt: 1700000500000,
            ),
            HistoryFile(
              filename: '2_deleted.jpg',
              savedAt: 1700000000000,
              mediaId: '200',
              status: FileStatus.deleted,
              itemIndex: 2,
              isImage: true,
            ),
            HistoryFile(
              filename: '3_valid_found.jpg',
              savedAt: 1700000000000,
              mediaId: '900',
              status: FileStatus.found,
              itemIndex: 3,
              isImage: true,
            ),
            HistoryFile(
              filename: '4_notfound.jpg',
              savedAt: 1700000000000,
              mediaId: '400_old',
              status: FileStatus.notFound,
              itemIndex: 4,
              isImage: true,
            ),
            HistoryFile(
              filename: '5_notfound.jpg',
              savedAt: 1700000000000,
              mediaId: '500_old',
              status: FileStatus.notFound,
              itemIndex: 5,
              isImage: true,
            ),
          ],
        ),
      );

      final validAlbumIds = {'900', '905', '906'};

      await db.upsert(
        HistoryRecord(
          platform: 'xhs',
          postId: 'p_rec_guard',
          title: 'Recovery Guard',
          postUrl: 'https://www.xiaohongshu.com/explore/p_rec_guard',
          fileCount: 6,
          createdAt: DateTime.fromMillisecondsSinceEpoch(1700000000000),
          files: [
            // Attempt to overwrite cloudOnly -> must be ignored
            HistoryFile(
              filename: '1_cloud.jpg',
              savedAt: 1700000000000,
              mediaId: '905',
              status: FileStatus.found,
              itemIndex: 1,
              isImage: true,
            ),
            // Attempt to overwrite deleted -> must be ignored
            HistoryFile(
              filename: '2_deleted.jpg',
              savedAt: 1700000000000,
              mediaId: '905',
              status: FileStatus.found,
              itemIndex: 2,
              isImage: true,
            ),
            // Attempt to overwrite valid found '900' with old '100' -> must keep '900'
            HistoryFile(
              filename: '3_valid_found.jpg',
              savedAt: 1700000000000,
              mediaId: '100',
              status: FileStatus.found,
              itemIndex: 3,
              isImage: true,
            ),
            // Attempt to update notFound with non-existent '400_dead' -> must be ignored
            HistoryFile(
              filename: '4_notfound.jpg',
              savedAt: 1700000000000,
              mediaId: '400_dead',
              status: FileStatus.found,
              itemIndex: 4,
              isImage: true,
            ),
            // Update notFound with valid '905' -> allowed
            HistoryFile(
              filename: '5_notfound.jpg',
              savedAt: 1700000000000,
              mediaId: '905',
              status: FileStatus.found,
              itemIndex: 5,
              isImage: true,
            ),
            // Add missing file row with valid '906' -> allowed
            HistoryFile(
              filename: '6_missing_row.jpg',
              savedAt: 1700000000000,
              mediaId: '906',
              status: FileStatus.found,
              itemIndex: 6,
              isImage: true,
            ),
            // Attempt to add missing file row with non-existent '700_dead' -> ignored
            HistoryFile(
              filename: '7_dead_row.jpg',
              savedAt: 1700000000000,
              mediaId: '700_dead',
              status: FileStatus.found,
              itemIndex: 7,
              isImage: true,
            ),
          ],
        ),
        restoreDeleted: false,
        userSave: false,
        source: 'download-recovery',
        isMediaPresent: (id) async => validAlbumIds.contains(id),
      );

      final updated = await db.getByPostId('p_rec_guard', platform: 'xhs');
      expect(updated, isNotNull);
      final byIdx = {for (final f in updated!.files) f.itemIndex: f};

      expect(byIdx[1]!.status, FileStatus.cloudOnly);
      expect(byIdx[1]!.mediaId, isNull);
      expect(byIdx[1]!.freedAt, 1700000500000);

      expect(byIdx[2]!.status, FileStatus.deleted);
      expect(byIdx[2]!.mediaId, '200');

      expect(byIdx[3]!.status, FileStatus.found);
      expect(byIdx[3]!.mediaId, '900');

      expect(byIdx[4]!.status, FileStatus.notFound);
      expect(byIdx[4]!.mediaId, '400_old');

      expect(byIdx[5]!.status, FileStatus.found);
      expect(byIdx[5]!.mediaId, '905');

      expect(byIdx[6]!.status, FileStatus.found);
      expect(byIdx[6]!.mediaId, '906');

      expect(byIdx.containsKey(7), isFalse);
    });
  });
}
