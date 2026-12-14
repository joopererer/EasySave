import 'dart:async';
import 'dart:io';

import 'package:easysave/core/dev_log.dart';
import 'package:easysave/pages/history_page.dart';
import 'package:easysave/services/download_manager.dart';
import 'package:easysave/services/drive_backup_state.dart';
import 'package:easysave/services/drive_upload_service.dart';
import 'package:easysave/services/free_space_service.dart';
import 'package:easysave/services/history_db.dart';
import 'package:easysave/services/media_delete_service.dart';
import 'package:easysave/widgets/free_space_sheet.dart';
import 'package:easysave/widgets/gallery_browser.dart';
import 'package:flutter/material.dart';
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
    tempDir = Directory.systemTemp.createTempSync('easysave_p3_3_test_');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (call) async => tempDir.path,
        );
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    HistoryDb.resetInstanceForTesting();
    DevLog.resetRecentForTesting();
    final db = await HistoryDb.instance();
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

  HistoryRecord makeRecord({
    int id = 1,
    String platform = 'xhs',
    String postId = 'p33_post',
    List<HistoryFile> files = const [],
  }) {
    return HistoryRecord(
      id: id,
      platform: platform,
      postId: postId,
      postUrl: 'https://www.xiaohongshu.com/explore/$postId',
      authorName: 'Author',
      title: 'Test Post',
      fileCount: files.length,
      createdAt: DateTime.utc(2026, 12, 1),
      files: files,
    );
  }

  DriveUploadJobStatus makeDoneJob(
    String assetId, {
    String driveFileId = 'drv_1',
    DriveBackupState state = DriveBackupState.done,
    int totalBytes = 1024,
  }) {
    return DriveUploadJobStatus(
      assetId: assetId,
      platform: 'xhs',
      postId: 'p33_post',
      itemIndex: 1,
      role: 'main',
      mediaId: '100',
      fileName: 'a.jpg',
      mimeType: 'image/jpeg',
      downloadedAt: 1700000000000,
      expectedSize: totalBytes,
      uploadedBytes: state == DriveBackupState.done ? totalBytes : 0,
      state: state,
      driveFileId: driveFileId,
    );
  }

  group('P3-3 entry eligibility & selection bar', () {
    test('localFreeableForRecord enforces found + DONE + not transferring + Live atomicity', () async {
      final coord = DriveBackupCoordinator.forTest(
        queueStatusLoader: () async =>
            DriveQueueStatus(pausedReason: null, wifiOnly: false),
        snapshotLoader: () async => [
          makeDoneJob('xhs:p33_post#1:main', driveFileId: 'drv_1', totalBytes: 2000),
          makeDoneJob(
            'xhs:p33_post#2:main',
            driveFileId: 'drv_2a',
            state: DriveBackupState.done,
            totalBytes: 3000,
          ),
          makeDoneJob(
            'xhs:p33_post#2:live_video',
            driveFileId: 'drv_2b',
            state: DriveBackupState.uploading,
            totalBytes: 4000,
          ),
          makeDoneJob('xhs:p33_post#3:main', driveFileId: 'drv_3', totalBytes: 5000),
        ],
      );
      await coord.refresh();

      final record = makeRecord(
        files: [
          // Item 1: found + DONE -> eligible (2048 bytes)
          HistoryFile(
            itemIndex: 1,
            isImage: true,
            filename: 'f1.jpg',
            savedAt: 1700000000000,
            mediaId: '101',
            status: FileStatus.found,
            size: 2048,
          ),
          // Item 2: Live photo with live_video still uploading -> whole group ineligible
          HistoryFile(
            itemIndex: 2,
            isImage: true,
            filename: 'f2.jpg',
            savedAt: 1700000000000,
            mediaId: '102',
            pairId: 'pair_2',
            status: FileStatus.found,
            size: 3000,
          ),
          HistoryFile(
            itemIndex: 2,
            isImage: false,
            filename: 'f2.mp4',
            savedAt: 1700000000000,
            mediaId: '103',
            pairId: 'pair_2',
            status: FileStatus.found,
            size: 4000,
          ),
          // Item 3: already cloudOnly -> ignored
          HistoryFile(
            itemIndex: 3,
            isImage: true,
            filename: 'f3.jpg',
            savedAt: 1700000000000,
            mediaId: null,
            status: FileStatus.cloudOnly,
            size: 5000,
          ),
          // Item 4: not backed up -> ineligible
          HistoryFile(
            itemIndex: 4,
            isImage: true,
            filename: 'f4.jpg',
            savedAt: 1700000000000,
            mediaId: '104',
            status: FileStatus.found,
            size: 6000,
          ),
        ],
      );

      final est = FreeSpaceService.localFreeableForRecord(
        record,
        coordinator: coord,
      );
      expect(est.fileCount, 1);
      expect(est.estimatedBytes, 2048);
      expect(est.files.single.itemIndex, 1);

      // Active download on item 1 makes it ineligible.
      final activeBatch = DownloadBatch(
        batchId: 'b1',
        album: 'EasySave',
        platform: 'xhs',
        postId: 'p33_post',
        postUrl: 'https://example.com',
        title: 't',
        authorName: 'a',
        jobs: [
          DownloadJob(
            key: 'j1',
            label: '1',
            itemIndex: 1,
            isImage: true,
            urls: const ['https://example.com/1.jpg'],
            filename: '1.jpg',
          )..state = JobState.active,
        ],
      );
      final whileDownloading = FreeSpaceService.localFreeableForRecord(
        record,
        coordinator: coord,
        activeDownloadBatch: activeBatch,
      );
      expect(whileDownloading.fileCount, 0);
    });

    test('historySelectionActions covers all-applicable, partial-applicable (post counts), and none-applicable', () {
      // 1. Partial applicable: badgeCount uses post count, not file count.
      final partial = historySelectionActions(
        recoverable: [true, true, true],
        backupable: [true, false, true],
        cloudOnly: [false, false, false],
        cloudOnlyFilter: false,
        postMode: true,
        freeableFileCounts: [5, 0, 0],
      );
      final freePartial = partial.firstWhere(
        (a) => a.kind == HistorySelectionActionKind.freeSpace,
      );
      expect(freePartial.label, '释放');
      expect(freePartial.enabled, true);
      expect(freePartial.badgeCount, 1);
      expect(freePartial.targetIndices, [0]);

      final backupPartial = partial.firstWhere(
        (a) => a.kind == HistorySelectionActionKind.backup,
      );
      expect(backupPartial.enabled, true);
      expect(backupPartial.badgeCount, 2);

      // 2. All applicable: no corner badges, all enabled.
      final allOk = historySelectionActions(
        recoverable: [true, true],
        backupable: [true, true],
        cloudOnly: [false, false],
        cloudOnlyFilter: false,
        postMode: true,
        freeableFileCounts: [3, 4],
      );
      expect(allOk.map((a) => a.label), ['分享', '备份', '释放', '删除']);
      expect(allOk.every((a) => a.enabled), true);
      expect(allOk.every((a) => a.badgeCount == null), true);

      // 3. None applicable: fixed 4 buttons remain visible with enabled=false.
      final none = historySelectionActions(
        recoverable: [false, false],
        backupable: [false, false],
        cloudOnly: [false, false],
        cloudOnlyFilter: false,
        postMode: true,
        freeableFileCounts: [0, 0],
      );
      final shareNone = none.firstWhere(
        (a) => a.kind == HistorySelectionActionKind.share,
      );
      final backupNone = none.firstWhere(
        (a) => a.kind == HistorySelectionActionKind.backup,
      );
      final freeNone = none.firstWhere(
        (a) => a.kind == HistorySelectionActionKind.freeSpace,
      );
      final deleteNone = none.firstWhere(
        (a) => a.kind == HistorySelectionActionKind.delete,
      );
      expect(shareNone.enabled, false);
      expect(backupNone.enabled, false);
      expect(freeNone.enabled, false);
      expect(deleteNone.enabled, true);
      expect(none.every((a) => a.badgeCount == null), true);
    });

    testWidgets('HistorySelectionBar renders 释放 with corner badge, 99+ overflow, and fixed button width', (tester) async {
      tester.view.physicalSize = const Size(400, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      // 1. Without badges vs with badges (11, 120 -> 99+): button widths match.
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            bottomNavigationBar: HistorySelectionBar(
              actions: const [
                HistorySelectionAction(HistorySelectionActionKind.share, '分享', [0]),
                HistorySelectionAction(HistorySelectionActionKind.backup, '备份', [0]),
                HistorySelectionAction(HistorySelectionActionKind.freeSpace, '释放', [0]),
                HistorySelectionAction(HistorySelectionActionKind.delete, '删除', [0]),
              ],
              onAction: (_) {},
            ),
          ),
        ),
      );
      final noBadgeFreeWidth = tester.getSize(find.widgetWithText(OutlinedButton, '释放')).width;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            bottomNavigationBar: HistorySelectionBar(
              actions: const [
                HistorySelectionAction(HistorySelectionActionKind.share, '分享', [0], badgeCount: 120),
                HistorySelectionAction(HistorySelectionActionKind.backup, '备份', [0], badgeCount: 2),
                HistorySelectionAction(HistorySelectionActionKind.freeSpace, '释放', [0], badgeCount: 11),
                HistorySelectionAction(HistorySelectionActionKind.delete, '删除', [0]),
              ],
              onAction: (_) {},
            ),
          ),
        ),
      );

      expect(find.text('释放'), findsOneWidget);
      expect(find.text('11'), findsOneWidget);
      expect(find.text('2'), findsOneWidget);
      expect(find.text('99+'), findsOneWidget);
      final badgedFreeWidth = tester.getSize(find.widgetWithText(OutlinedButton, '释放')).width;
      expect(badgedFreeWidth, noBadgeFreeWidth);
    });

    testWidgets('GalleryBrowserPage more menu shows 释放此文件 only when canFreeItem is true', (tester) async {
      var freedIndex = -1;
      final items = [
        GalleryBrowserItem(
          index: 0,
          itemIndex: 1,
          type: 'image',
          url: 'https://example.com/1.jpg',
          status: FileStatus.found,
        ),
        GalleryBrowserItem(
          index: 1,
          itemIndex: 2,
          type: 'image',
          url: 'https://example.com/2.jpg',
          status: FileStatus.cloudOnly,
        ),
      ];

      await tester.pumpWidget(
        MaterialApp(
          home: GalleryBrowserPage(
            items: items,
            initialIndex: 0,
            authorName: 'Author',
            title: 'Title',
            platform: 'xhs',
            postUrl: 'https://example.com/post',
            canFreeItem: (item) => item.itemIndex == 1,
            onFreeItem: (item) async {
              freedIndex = item.itemIndex;
            },
          ),
        ),
      );
      await tester.pump();

      // Open more menu on item 1 (canFree = true).
      await tester.tap(find.byKey(const Key('browser_more')));
      await tester.pumpAndSettle();
      expect(find.text('释放此文件'), findsOneWidget);

      await tester.tap(find.text('释放此文件'));
      await tester.pumpAndSettle();
      expect(freedIndex, 1);

      // Re-build with item 2 (canFree = false).
      await tester.pumpWidget(
        MaterialApp(
          home: GalleryBrowserPage(
            key: const ValueKey('page2'),
            items: items,
            initialIndex: 1,
            authorName: 'Author',
            title: 'Title',
            platform: 'xhs',
            postUrl: 'https://example.com/post',
            canFreeItem: (item) => item.itemIndex == 1,
            onFreeItem: (item) async {},
          ),
        ),
      );
      await tester.pump();

      await tester.tap(find.byKey(const Key('browser_more')));
      await tester.pumpAndSettle();
      expect(find.text('释放此文件'), findsNothing);
    });
  });

  group('P3-3 confirmation, progress, cancellation, and result UI', () {
    testWidgets('showFreeSpaceConfirmDialog displays exact file count, size in MB, and notices', (tester) async {
      bool? confirmed;
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (ctx) => Scaffold(
              body: ElevatedButton(
                onPressed: () async {
                  confirmed = await showFreeSpaceConfirmDialog(
                    ctx,
                    fileCount: 5,
                    estimatedBytes: 3 * 1024 * 1024 + 512 * 1024,
                  );
                },
                child: const Text('open'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();

      expect(find.text('释放手机空间'), findsOneWidget);
      expect(
        find.text('将从手机相册删除 5 个文件（约 3.50 MB），Google Drive 中的备份会保留；'),
        findsOneWidget,
      );
      expect(
        find.text('帖子仍会显示在已保存页，标为"仅在云端"，随时可以下载回来；'),
        findsOneWidget,
      );
      expect(
        find.text('注意：如果之后在 Google Drive 中删除这些备份，就只能从原帖重新下载；'),
        findsOneWidget,
      );
      expect(
        find.textContaining('部分手机（如小米）会把删除的文件暂存在系统相册的"最近删除"中'),
        findsOneWidget,
      );
      expect(find.text('取消'), findsOneWidget);
      expect(find.text('释放'), findsOneWidget);

      await tester.tap(find.text('释放'));
      await tester.pumpAndSettle();
      expect(confirmed, true);
    });

    testWidgets('FreeSpaceResultSheet renders summary, Xiaomi note only when freed > 0, and all skip reason labels', (tester) async {
      const reasons = [
        FreeSpaceSkipReason.cloudTrashed,
        FreeSpaceSkipReason.cloudNotFound,
        FreeSpaceSkipReason.notBackedUp,
        FreeSpaceSkipReason.sizeMismatch,
        FreeSpaceSkipReason.md5Mismatch,
        FreeSpaceSkipReason.md5Unavailable,
        FreeSpaceSkipReason.livePairIncomplete,
        FreeSpaceSkipReason.thumbFailed,
        FreeSpaceSkipReason.transferInProgress,
        FreeSpaceSkipReason.cloudError,
        FreeSpaceSkipReason.userCancelled,
        FreeSpaceSkipReason.stillPresent,
      ];
      final files = <HistoryFile>[
        for (var i = 0; i < reasons.length; i++)
          HistoryFile(
            itemIndex: i + 1,
            isImage: true,
            mediaId: '${200 + i}',
            filename: 'file_${i + 1}.jpg',
            savedAt: 1700000000000,
            status: FileStatus.found,
          ),
      ];
      final record = makeRecord(id: 9, files: files);
      final outcomes = [
        for (var i = 0; i < reasons.length; i++)
          FreeSpaceFileOutcome(
            assetId: 'xhs:p33_post#${i + 1}:main',
            recordId: 9,
            fileKey: '${i + 1}_true',
            freed: false,
            skipReason: reasons[i],
          ),
      ];

      final resWithFreed = FreeSpaceResult(
        totalCandidates: reasons.length + 2,
        freedCount: 2,
        freedBytes: 1572864, // 1.50 MB
        skippedCount: reasons.length,
        fileOutcomes: outcomes,
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: FreeSpaceResultSheet(
              result: resWithFreed,
              records: [record],
              skippedThumbBuilder: (_) => const Icon(Icons.photo),
            ),
          ),
        ),
      );

      expect(find.text('已释放 2 个文件，节省 1.50 MB'), findsOneWidget);
      expect(
        find.textContaining('部分手机（如小米）会把删除的文件暂存在系统相册的"最近删除"中'),
        findsOneWidget,
      );
      expect(find.text('1 个帖子有项目未释放'), findsOneWidget);

      expect(resWithFreed.summary.blockedPostCount, 1);
      expect(resWithFreed.summary.directFailureCount, 11);
      for (final line in const [
        '1 个帖子还没备份',
        '1 组实况照片不完整',
        '2 个文件本地与云端不一致',
        '1 个文件无法校验文件完整性',
        '1 个文件无法生成预览图',
        '1 个文件正在上传或下载',
        '1 个文件无法确认云端状态',
        '1 个文件已取消或未执行',
        '1 个文件仍在相册中',
      ]) {
        expect(find.text(line), findsOneWidget);
      }

      // Expand skipped items and verify every user-friendly reason string.
      await tester.tap(find.text('1 个帖子有项目未释放'));
      await tester.pumpAndSettle();

      for (final reason in reasons) {
        expect(
          find.text(freeSpaceSkipReasonLabel(reason)),
          findsWidgets,
          reason: 'Missing copy for $reason',
        );
      }

      // Verify exact phrasing for each key category.
      expect(
        freeSpaceSkipReasonLabel(FreeSpaceSkipReason.cloudTrashed),
        '云端备份已被删除，已保留本机文件，并已重新开始备份',
      );
      expect(
        freeSpaceSkipReasonLabel(FreeSpaceSkipReason.cloudNotFound),
        '云端备份已被删除，已保留本机文件，并已重新开始备份',
      );
      expect(
        freeSpaceSkipReasonLabel(FreeSpaceSkipReason.notBackedUp),
        '尚未备份到 Google Drive',
      );
      expect(
        freeSpaceSkipReasonLabel(FreeSpaceSkipReason.sizeMismatch),
        '本机文件与云端备份不一致，已保留本机文件',
      );
      expect(
        freeSpaceSkipReasonLabel(FreeSpaceSkipReason.md5Mismatch),
        '本机文件与云端备份不一致，已保留本机文件',
      );
      expect(
        freeSpaceSkipReasonLabel(FreeSpaceSkipReason.md5Unavailable),
        '无法校验文件完整性',
      );
      expect(
        freeSpaceSkipReasonLabel(FreeSpaceSkipReason.livePairIncomplete),
        '实况照片的部分文件尚未备份',
      );
      expect(
        freeSpaceSkipReasonLabel(FreeSpaceSkipReason.thumbFailed),
        '无法生成预览图',
      );
      expect(
        freeSpaceSkipReasonLabel(FreeSpaceSkipReason.transferInProgress),
        '文件正在上传或下载',
      );
      expect(
        freeSpaceSkipReasonLabel(FreeSpaceSkipReason.cloudError),
        '暂时无法连接 Google Drive，请稍后重试',
      );
      expect(
        freeSpaceSkipReasonLabel(FreeSpaceSkipReason.userCancelled),
        '已取消',
      );
      expect(
        freeSpaceSkipReasonLabel(FreeSpaceSkipReason.stillPresent),
        '系统未删除该文件',
      );

      // When freedCount == 0, Xiaomi recently-deleted tip must NOT be shown.
      final resZeroFreed = FreeSpaceResult(
        totalCandidates: 1,
        freedCount: 0,
        freedBytes: 0,
        skippedCount: 1,
        fileOutcomes: [outcomes.first],
      );
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: FreeSpaceResultSheet(
              result: resZeroFreed,
              records: [record],
              skippedThumbBuilder: (_) => const Icon(Icons.photo),
            ),
          ),
        ),
      );
      expect(find.text('已释放 0 个文件，节省 0.00 MB'), findsOneWidget);
      expect(find.text('1 个帖子有项目未释放'), findsOneWidget);
      expect(find.text('1 个帖子还没备份'), findsOneWidget);
      expect(
        find.textContaining('最近删除'),
        findsNothing,
      );
    });

    testWidgets('cancelling during verification cancels token and shows 已取消释放', (tester) async {
      final record = makeRecord(
        files: [
          HistoryFile(
            itemIndex: 1,
            isImage: true,
            filename: 'c1.jpg',
            savedAt: 1700000000000,
            mediaId: '301',
            status: FileStatus.found,
            size: 1024 * 1024,
          ),
        ],
      );
      final completer = Completer<FreeSpaceResult>();
      FreeSpaceCancelToken? capturedToken;

      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (ctx) => Scaffold(
              body: ElevatedButton(
                onPressed: () {
                  unawaited(
                    runFreeSpaceUiFlow(
                      ctx,
                      records: [record],
                      fileCount: 1,
                      estimatedBytes: 1024 * 1024,
                      runner: (
                        recs, {
                        onlyItemIndices,
                        cancelToken,
                        onProgress,
                      }) {
                        capturedToken = cancelToken;
                        onProgress?.call(
                          const FreeSpaceProgress(
                            phase: FreeSpacePhase.verifyingCloud,
                            processed: 1,
                            total: 3,
                          ),
                        );
                        return completer.future;
                      },
                    ),
                  );
                },
                child: const Text('start'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('start'));
      await tester.pumpAndSettle();

      // Confirm dialog -> tap 释放
      await tester.tap(find.text('释放'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      expect(find.text('校验云端备份 1/3'), findsOneWidget);
      expect(find.text('取消'), findsOneWidget);

      await tester.tap(find.text('取消'));
      await tester.pump();
      expect(capturedToken?.isCancelled, true);

      completer.complete(const FreeSpaceResult(cancelled: true));
      await tester.pumpAndSettle();

      expect(find.text('已取消释放'), findsOneWidget);
    });
  });

  group('P3-3 cloud_missing_handoff', () {
    test('freeSpaceForRecords immediately hands off cloud_trashed/cloud_not_found and logs', () async {
      final db = await HistoryDb.instance();

      await db.upsert(
        HistoryRecord(
          platform: 'xhs',
          postId: 'p33_trashed',
          postUrl: 'https://www.xiaohongshu.com/explore/p33_trashed',
          authorName: 'Author',
          title: 'Test Post',
          fileCount: 1,
          createdAt: DateTime.utc(2026, 12, 1),
          files: [
            HistoryFile(
              itemIndex: 1,
              isImage: true,
              filename: 't1.jpg',
              savedAt: 1700000000000,
              mediaId: '401',
              status: FileStatus.found,
              size: 4096,
            ),
          ],
        ),
      );
      final saved = (await db.getByPostId('p33_trashed', platform: 'xhs'))!;

      final handoffCalls = <List<String>>[];
      var refreshed = 0;
      var deleteCalled = false;

      final result = await FreeSpaceService.instance.freeSpaceForRecords(
        [saved],
        db: db,
        supportsBatchDelete: () async => true,
        loadDriveSnapshot: () async => [
          DriveUploadJobStatus(
            assetId: 'xhs:p33_trashed#1:main',
            platform: 'xhs',
            postId: 'p33_trashed',
            itemIndex: 1,
            role: 'main',
            mediaId: '401',
            fileName: 'a.jpg',
            mimeType: 'image/jpeg',
            downloadedAt: 1700000000000,
            expectedSize: 4096,
            uploadedBytes: 4096,
            state: DriveBackupState.done,
            driveFileId: 'drv_trashed_401',
          ),
        ],
        isMediaPresent: (_) async => true,
        hasActiveDownload: (_, _, _, _) async => false,
        verifyDriveFiles: (ids) async => [
          for (final id in ids)
            DriveFileMetadata(
              fileId: id,
              ok: false,
              status: 'cloud_trashed',
              trashed: true,
            ),
        ],
        handleCloudMissing: (assetIds) async {
          handoffCalls.add(assetIds);
          return {for (final id in assetIds) id: 'requeued'};
        },
        refreshDriveBackupState: () async {
          refreshed++;
        },
        deleteMedia: (_) async {
          deleteCalled = true;
          return const MediaDeleteOutcome(approved: true, requested: 1);
        },
      );

      expect(deleteCalled, false);
      expect(result.freedCount, 0);
      expect(result.skipReasons[FreeSpaceSkipReason.cloudTrashed], 1);
      expect(handoffCalls, [
        ['xhs:p33_trashed#1:main'],
      ]);
      expect(refreshed, 1);
      final logged = DevLog.recentLines(200);
      expect(
        logged.any(
          (l) =>
              l.contains('cloud_missing_handoff') &&
              l.contains(
                'asset=${FreeSpaceService.shortHash('xhs:p33_trashed#1:main')}',
              ) &&
              l.contains('action=requeued'),
        ),
        true,
      );

      // Immediately attempting free-space again after handoff sees QUEUED
      // and skips as transferInProgress (busy) without calling verifyDriveFiles.
      var verifyCalledAgain = false;
      final coordAfter = DriveBackupCoordinator.forTest(
        queueStatusLoader: () async =>
            DriveQueueStatus(pausedReason: null, wifiOnly: false),
        snapshotLoader: () async => [
          DriveUploadJobStatus(
            assetId: 'xhs:p33_trashed#1:main',
            platform: 'xhs',
            postId: 'p33_trashed',
            itemIndex: 1,
            role: 'main',
            mediaId: '401',
            fileName: 'a.jpg',
            mimeType: 'image/jpeg',
            downloadedAt: 1700000000000,
            expectedSize: 4096,
            uploadedBytes: 0,
            state: DriveBackupState.queued,
            driveFileId: null,
          ),
        ],
      );
      await coordAfter.refresh();
      expect(
        FreeSpaceService.localFreeableForRecord(saved, coordinator: coordAfter)
            .fileCount,
        0,
      );

      final secondAttempt = await FreeSpaceService.instance.freeSpaceForRecords(
        [saved],
        db: db,
        supportsBatchDelete: () async => true,
        loadDriveSnapshot: () async => [
          DriveUploadJobStatus(
            assetId: 'xhs:p33_trashed#1:main',
            platform: 'xhs',
            postId: 'p33_trashed',
            itemIndex: 1,
            role: 'main',
            mediaId: '401',
            fileName: 'a.jpg',
            mimeType: 'image/jpeg',
            downloadedAt: 1700000000000,
            expectedSize: 4096,
            uploadedBytes: 0,
            state: DriveBackupState.queued,
            driveFileId: null,
          ),
        ],
        isMediaPresent: (_) async => true,
        hasActiveDownload: (_, _, _, _) async => false,
        verifyDriveFiles: (_) async {
          verifyCalledAgain = true;
          return const [];
        },
      );
      expect(verifyCalledAgain, false);
      expect(
        secondAttempt.skipReasons[FreeSpaceSkipReason.transferInProgress],
        1,
      );
    });
  });

  group('P3-3+ viewer cloud-only pill and original view', () {
    testWidgets('cloudOnly shows bottom pill and InteractiveViewer; deleted shows centered 找回; wifiOnly shows 查看原图', (tester) async {
      final allowMobileCalls = <bool>[];
      final cloudImage = GalleryBrowserItem(
        index: 0,
        itemIndex: 1,
        type: 'image',
        url: '',
        status: FileStatus.cloudOnly,
        cloudAssetId: 'xhs:p_view#1:main',
        cloudDriveFileId: 'drv_view_img',
      );
      final cloudVideo = GalleryBrowserItem(
        index: 1,
        itemIndex: 2,
        type: 'video',
        url: '',
        status: FileStatus.cloudOnly,
        cloudAssetId: 'xhs:p_view#2:main',
        cloudDriveFileId: 'drv_view_vid',
      );
      final deletedItem = GalleryBrowserItem(
        index: 2,
        itemIndex: 3,
        type: 'image',
        url: '',
        status: FileStatus.deleted,
        isDeleted: true,
        canRecover: true,
        cloudAssetId: 'xhs:p_view#3:main',
        cloudDriveFileId: 'drv_view_del',
      );

      // 1. cloudOnly image with waiting_wifi: bottom pill + 查看原图（2.00 MB）, no 找回, zoomable.
      await tester.pumpWidget(
        MaterialApp(
          home: GalleryBrowserPage(
            items: [cloudImage, cloudVideo, deletedItem],
            initialIndex: 0,
            authorName: 'Author',
            title: 'Title',
            platform: 'xhs',
            postUrl: 'https://example.com/post',
            onRecoverItem: (_) async => FileStatus.cloudOnly,
            loadDriveOriginalOverride: ({
              required String assetId,
              required String driveFileId,
              bool allowMobile = false,
            }) async {
              allowMobileCalls.add(allowMobile);
              if (!allowMobile) {
                return const DriveOriginalResult(
                  status: 'waiting_wifi',
                  expectedBytes: 2 * 1024 * 1024,
                );
              }
              return const DriveOriginalResult(status: 'failed');
            },
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(find.byKey(const Key('cloud_only_download_pill')), findsOneWidget);
      expect(find.text('☁ 仅在云端 · 下载到本机'), findsOneWidget);
      expect(find.text('找回'), findsNothing);
      expect(find.byType(InteractiveViewer), findsWidgets);
      expect(find.text('查看原图（2.00 MB）'), findsOneWidget);
      expect(allowMobileCalls, [false]);

      await tester.tap(find.byKey(const Key('cloud_only_view_original_pill')));
      await tester.pump();
      expect(allowMobileCalls, [false, true]);

      // 2. cloudOnly video: does not call loadDriveOriginalOverride, shows bottom pill.
      allowMobileCalls.clear();
      await tester.pumpWidget(
        MaterialApp(
          home: GalleryBrowserPage(
            key: const ValueKey('vid_page'),
            items: [cloudVideo],
            initialIndex: 0,
            authorName: 'Author',
            title: 'Title',
            platform: 'xhs',
            postUrl: 'https://example.com/post',
            onRecoverItem: (_) async => FileStatus.cloudOnly,
            loadDriveOriginalOverride: ({
              required String assetId,
              required String driveFileId,
              bool allowMobile = false,
            }) async {
              allowMobileCalls.add(allowMobile);
              return const DriveOriginalResult(status: 'failed');
            },
          ),
        ),
      );
      await tester.pump();
      expect(allowMobileCalls, isEmpty);
      expect(find.text('☁ 仅在云端 · 下载到本机'), findsOneWidget);

      // 3. deleted item: keeps centered 找回 button, no cloud_only_download_pill.
      await tester.pumpWidget(
        MaterialApp(
          home: GalleryBrowserPage(
            key: const ValueKey('del_page'),
            items: [deletedItem],
            initialIndex: 0,
            authorName: 'Author',
            title: 'Title',
            platform: 'xhs',
            postUrl: 'https://example.com/post',
            onRecoverItem: (_) async => FileStatus.deleted,
          ),
        ),
      );
      await tester.pump();
      expect(find.text('找回'), findsOneWidget);
      expect(find.byKey(const Key('cloud_only_download_pill')), findsNothing);
    });

    testWidgets('cloud-only pill auto-collapses after 2s, shows 云端 · JPG · 114 KB, expands on tap, and prevents flicker', (tester) async {
      var recoverCount = 0;
      final recoverCompleter = Completer<FileStatus?>();
      final cloudImage = GalleryBrowserItem(
        index: 0,
        itemIndex: 1,
        type: 'image',
        url: '',
        status: FileStatus.cloudOnly,
        cloudAssetId: 'xhs:p_collapse#1:main',
        cloudDriveFileId: 'drv_collapse_1',
        sizeBytes: 114 * 1024,
        mimeType: 'image/jpeg',
      );

      await tester.pumpWidget(
        MaterialApp(
          home: GalleryBrowserPage(
            key: const ValueKey('collapse_page'),
            items: [cloudImage],
            initialIndex: 0,
            authorName: 'Author',
            title: 'Title',
            platform: 'xhs',
            postUrl: 'https://example.com/post',
            onRecoverItem: (_) {
              recoverCount++;
              return recoverCompleter.future;
            },
            loadDriveOriginalOverride: ({
              required String assetId,
              required String driveFileId,
              bool allowMobile = false,
            }) async {
              return const DriveOriginalResult(
                status: 'waiting_wifi',
                expectedBytes: 114 * 1024,
              );
            },
          ),
        ),
      );
      await tester.pump();

      // Media info strip immediately displays "云端 · JPG · 114 KB".
      expect(find.text('云端 · JPG · 114 KB'), findsOneWidget);
      expect(find.byKey(const Key('cloud_only_download_pill')), findsOneWidget);
      expect(find.byKey(const Key('cloud_only_view_original_pill')), findsOneWidget);

      // After 2 seconds, both pills collapse into the circular cloud icon on the same row.
      await tester.pump(const Duration(seconds: 2));
      await tester.pump();
      expect(find.byKey(const Key('cloud_only_download_pill')), findsNothing);
      expect(find.byKey(const Key('cloud_only_view_original_pill')), findsNothing);
      expect(find.byKey(const Key('cloud_only_collapsed_icon')), findsOneWidget);
      expect(recoverCount, 0);

      // Tapping the collapsed icon expands the pills WITHOUT starting download.
      await tester.tap(find.byKey(const Key('cloud_only_collapsed_icon')));
      await tester.pump();
      expect(find.byKey(const Key('cloud_only_download_pill')), findsOneWidget);
      expect(find.byKey(const Key('cloud_only_view_original_pill')), findsOneWidget);
      expect(recoverCount, 0);

      // Tapping "仅在云端 · 下载到本机" enters "下载中…" and stays there even
      // across an intermediate coordinator refresh with empty active set.
      await tester.tap(find.byKey(const Key('cloud_only_download_pill')));
      await tester.pump();
      expect(recoverCount, 1);
      expect(find.text('☁ 下载中…'), findsOneWidget);

      DriveBackupCoordinator.instance.updateRestoringAssets(const {});
      await tester.pump();
      expect(find.text('☁ 下载中…'), findsOneWidget);

      // Mark pending in coordinator -> complete onRecover -> stays "☁ 下载中…".
      DriveBackupCoordinator.instance
          .markRestorePending(['xhs:p_collapse#1:main']);
      recoverCompleter.complete(null);
      await tester.pump();
      expect(find.text('☁ 下载中…'), findsOneWidget);

      DriveBackupCoordinator.instance
          .clearRestorePending(['xhs:p_collapse#1:main']);
      await tester.pump();
    });

    testWidgets('showFreeSpaceConfirmDialog renders partial-selection notice when provided', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (ctx) => Scaffold(
              body: ElevatedButton(
                onPressed: () => showFreeSpaceConfirmDialog(
                  ctx,
                  fileCount: 10,
                  estimatedBytes: 5 * 1024 * 1024,
                  partialNotice:
                      '将释放 3 个帖子中的 10 个文件，约 5.00 MB。另外 2 个帖子没有可以释放的文件。',
                ),
                child: const Text('open_partial'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open_partial'));
      await tester.pumpAndSettle();

      expect(
        find.text('将释放 3 个帖子中的 10 个文件，约 5.00 MB。另外 2 个帖子没有可以释放的文件。'),
        findsOneWidget,
      );
    });
  });
}
