import 'dart:async';

import 'package:easysave/pages/cloud_backup_page.dart';
import 'package:easysave/pages/free_space_page.dart';
import 'package:easysave/pages/history_page.dart';
import 'package:easysave/services/drive_prototype_service.dart';
import 'package:easysave/services/drive_upload_service.dart';
import 'package:easysave/services/free_space_service.dart';
import 'package:easysave/services/history_db.dart';
import 'package:easysave/services/settings.dart';
import 'package:easysave/widgets/gallery_browser.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _TestCloudBackupGateway implements CloudBackupGateway {
  _TestCloudBackupGateway({required this.authState});

  DriveAuthState authState;
  AppSettings settings = AppSettings();

  @override
  Future<DriveAuthState> getAuthState() async => authState;

  @override
  Future<DriveAuthState> connectDrive() async => authState;

  @override
  Future<bool> authorizeDrive() async => true;

  @override
  Future<DriveStorageQuota> getStorageQuota() async => DriveStorageQuota(
    limitBytes: 15 * 1024 * 1024 * 1024,
    usageBytes: 1 * 1024 * 1024 * 1024,
    usageInDriveBytes: 512 * 1024 * 1024,
    usageInDriveTrashBytes: 0,
  );

  @override
  Future<void> disconnectOnly() async {}

  @override
  Future<void> disconnectAndRevoke() async {}

  @override
  Future<AppSettings> loadSettings() async => settings;

  @override
  Future<void> saveSettings(AppSettings s) async {
    settings = s;
  }

  @override
  Future<List<HistoryRecord>> loadAllRecords() async => const [];

  @override
  Future<List<DriveUploadJobStatus>> getQueueSnapshot() async => const [];

  @override
  Future<DriveQueueStatus> getQueueStatus() async =>
      DriveQueueStatus(pausedReason: null, wifiOnly: settings.driveWifiOnly);

  @override
  Future<int> enqueuePosts(List<HistoryRecord> recs) async => 0;

  @override
  Future<void> retryJob(String assetId) async {}

  @override
  Future<void> cancelJob(String assetId) async {}

  @override
  Future<int> retryAllFailed() async => 0;

  @override
  Future<int> clearCompleted() async => 0;

  @override
  Future<int> clearAllJobs() async => 0;

  @override
  Future<void> cancelAllQueued() async {}

  @override
  Future<void> setUploadPolicy({required bool wifiOnly}) async {}

  @override
  Future<void> pauseQueue(String reason) async {}

  @override
  Future<void> resumeQueue() async {}
}

DriveUploadJobStatus _doneJob(
  String assetId, {
  String driveId = 'drive_1',
  int sizeBytes = 0,
}) => DriveUploadJobStatus(
  assetId: assetId,
  mediaId: 'm_1',
  platform: 'xhs',
  postId: 'p',
  itemIndex: 1,
  role: 'main',
  fileName: 'f.jpg',
  mimeType: 'image/jpeg',
  downloadedAt: 0,
  expectedSize: sizeBytes,
  uploadedBytes: sizeBytes,
  state: DriveBackupState.done,
  driveFileId: driveId,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  group('Zero-section: viewer right-aligned capsule & share partial notice', () {
    testWidgets(
      'viewer places capsule right-aligned above info strip and view-original to the left of download pill',
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        final completer = Completer<DriveOriginalResult>();
        await tester.pumpWidget(
          MaterialApp(
            home: GalleryBrowserPage(
              initialIndex: 0,
              title: 'Test Post',
              authorName: 'Tester',
              platform: 'xhs',
              postUrl: 'https://xhslink.com/p1',
              onRecoverItem: (_) async => FileStatus.found,
              loadDriveOriginalOverride: ({
                required assetId,
                required driveFileId,
                allowMobile = false,
              }) => completer.future,
              items: [
                GalleryBrowserItem(
                  index: 0,
                  type: 'image',
                  url: 'https://example.com/1.jpg',
                  status: FileStatus.cloudOnly,
                  canRecover: true,
                  isImage: true,
                  itemIndex: 1,
                  cloudAssetId: 'xhs:p1#1:main',
                  cloudDriveFileId: 'df_1',
                  sizeBytes: 114 * 1024,
                  mimeType: 'image/jpeg',
                ),
              ],
            ),
          ),
        );
        await tester.pump();
        final pillBox = tester.getRect(
          find.byKey(const Key('cloud_only_download_pill')),
        );
        final infoBox = tester.getRect(find.text('云端 · JPG · 114 KB'));
        // Capsule is right-aligned at the 15px right margin above the info strip.
        expect(pillBox.bottom, lessThan(infoBox.top));
        expect(pillBox.right, closeTo(785.0, 2.0));

        // Trigger 2s auto-collapse: collapsed cloud icon is also right-aligned at the 15px margin.
        await tester.pump(const Duration(seconds: 2));
        await tester.pump();
        final iconBox = tester.getRect(
          find.byKey(const Key('cloud_only_collapsed_icon')),
        );
        final infoBoxAfter = tester.getRect(find.text('云端 · JPG · 114 KB'));
        expect(iconBox.bottom, lessThan(infoBoxAfter.top));
        expect(iconBox.right, closeTo(785.0, 2.0));
      },
    );

    test(
      'shareable excludes cloudOnly posts, shows badge on partial selection, disables on all-cloudOnly, and delete never has badge',
      () {
        final partial = historySelectionActions(
          recoverable: [true, true, true],
          shareable: [true, false, true],
          backupable: [true, false, false],
          cloudOnly: [false, true, false],
          cloudOnlyFilter: false,
          postMode: true,
          freeableFileCounts: [0, 0, 2],
        );
        final sharePartial = partial.firstWhere(
          (a) => a.kind == HistorySelectionActionKind.share,
        );
        final deletePartial = partial.firstWhere(
          (a) => a.kind == HistorySelectionActionKind.delete,
        );
        expect(sharePartial.enabled, isTrue);
        expect(sharePartial.badgeCount, 2);
        expect(sharePartial.targetIndices, [0, 2]);
        expect(deletePartial.badgeCount, isNull);
        expect(deletePartial.enabled, isTrue);

        final allCloud = historySelectionActions(
          recoverable: [true, true],
          shareable: [false, false],
          backupable: [false, false],
          cloudOnly: [true, true],
          cloudOnlyFilter: false,
          postMode: true,
          freeableFileCounts: [0, 0],
        );
        final shareAllCloud = allCloud.firstWhere(
          (a) => a.kind == HistorySelectionActionKind.share,
        );
        expect(shareAllCloud.enabled, isFalse);
        expect(shareAllCloud.badgeCount, isNull);

        expect(
          buildPartialShareConfirmMessage(
            shareCount: 2,
            totalSelectedCount: 3,
            cloudOnlySkippedCount: 1,
          ),
          '将分享 2 个帖子，另外 1 个仅在云端，无法分享。',
        );
      },
    );

    test(
      'historySelectionMoreActions covers download/redownload/recoverDeleted eligibility, counts, and partial notices',
      () {
        final more = historySelectionMoreActions(
          recoverable: [true, false, true],
          cloudOnly: [true, false, false],
          showDeleted: true,
          deletedRecoverable: [false, false, true],
        );
        expect(more.map((a) => a.label), ['下载到本机', '重下', '找回']);
        expect(more.map((a) => a.enabled), [true, true, true]);
        expect(more.map((a) => a.badgeCount), [1, 2, 1]);
        expect(more[0].targetIndices, [0]);
        expect(more[1].targetIndices, [1, 2]);
        expect(more[2].targetIndices, [2]);

        final noDeletedToggle = historySelectionMoreActions(
          recoverable: [true, true],
          cloudOnly: [false, false],
          showDeleted: false,
        );
        expect(noDeletedToggle.map((a) => a.label), ['下载到本机', '重下']);
        expect(noDeletedToggle.map((a) => a.enabled), [false, true]);

        expect(
          buildPartialMoreActionConfirmMessage(
            kind: HistorySelectionActionKind.download,
            applicableCount: 1,
            totalSelectedCount: 3,
          ),
          '将下载 1 个帖子中的仅在云端文件，另外 2 个帖子没有仅在云端的文件。',
        );
        expect(
          buildPartialMoreActionConfirmMessage(
            kind: HistorySelectionActionKind.redownload,
            applicableCount: 1,
            totalSelectedCount: 3,
          ),
          '将重下 1 个帖子，另外 2 个帖子无需重下。',
        );
        expect(
          buildPartialMoreActionConfirmMessage(
            kind: HistorySelectionActionKind.recoverDeleted,
            applicableCount: 1,
            totalSelectedCount: 3,
          ),
          '将找回 1 个已删除帖子，另外 2 个帖子不适用找回。',
        );
      },
    );
  });

  group('P3-4 FreeSpaceService.scanCandidates', () {
    test(
      'filters by time/platform/type, counts Live photo as 1 item with combined size, sorts, and computes cumulative freed',
      () async {
        final db = await HistoryDb.instance(dbPath: ':memory:');
        await db.clear();

        final nowMs = DateTime(2026, 12, 10).millisecondsSinceEpoch;
        final days45Ago = DateTime.fromMillisecondsSinceEpoch(
          nowMs - 45 * Duration.millisecondsPerDay,
        );
        final days100Ago = DateTime.fromMillisecondsSinceEpoch(
          nowMs - 100 * Duration.millisecondsPerDay,
        );
        final days10Ago = DateTime.fromMillisecondsSinceEpoch(
          nowMs - 10 * Duration.millisecondsPerDay,
        );

        // Post 1 (xhs, 45 days ago): Live photo (main 3MB + live_video 2MB) => 1 item, 5MB
        await db.upsert(
          HistoryRecord(
            platform: 'xhs',
            postId: 'p_live',
            postUrl: 'https://xhslink.com/p_live',
            title: 'Live Post',
            fileCount: 2,
            createdAt: days45Ago,
            files: [
              HistoryFile(
                filename: 'live.jpg',
                savedAt: 1,
                itemIndex: 1,
                isImage: true,
                mediaId: 'm_live_img',
                pairId: 'pair_1',
                size: 3 * 1024 * 1024,
                status: FileStatus.found,
              ),
              HistoryFile(
                filename: 'live.mp4',
                savedAt: 1,
                itemIndex: 1,
                isImage: false,
                mediaId: 'm_live_vid',
                pairId: 'pair_1',
                size: 2 * 1024 * 1024,
                status: FileStatus.found,
              ),
            ],
          ),
        );

        // Post 2 (instagram, 100 days ago): Video 12MB + already freed file 4MB
        await db.upsert(
          HistoryRecord(
            platform: 'instagram',
            postId: 'p_vid',
            postUrl: 'https://instagram.com/p/p_vid',
            title: 'IG Video',
            fileCount: 2,
            createdAt: days100Ago,
            files: [
              HistoryFile(
                filename: 'v.mp4',
                savedAt: 1,
                itemIndex: 1,
                isImage: false,
                mediaId: 'm_vid',
                size: 12 * 1024 * 1024,
                status: FileStatus.found,
              ),
              HistoryFile(
                filename: 'freed.jpg',
                savedAt: 1,
                itemIndex: 2,
                isImage: true,
                size: 4 * 1024 * 1024,
                status: FileStatus.cloudOnly,
                freedAt: 1700000000000,
              ),
            ],
          ),
        );

        // Post 3 (xhs, 10 days ago): Image 1MB
        await db.upsert(
          HistoryRecord(
            platform: 'xhs',
            postId: 'p_recent',
            postUrl: 'https://xhslink.com/p_recent',
            title: 'Recent Image',
            fileCount: 1,
            createdAt: days10Ago,
            files: [
              HistoryFile(
                filename: 'r.jpg',
                savedAt: 1,
                itemIndex: 1,
                isImage: true,
                mediaId: 'm_recent',
                size: 1 * 1024 * 1024,
                status: FileStatus.found,
              ),
            ],
          ),
        );

        final jobs = [
          _doneJob('xhs:p_live#1:main', driveId: 'd1'),
          _doneJob('xhs:p_live#1:live_video', driveId: 'd2'),
          _doneJob('instagram:p_vid#1:main', driveId: 'd3'),
          _doneJob('xhs:p_recent#1:main', driveId: 'd4'),
        ];

        final allScan = await FreeSpaceService.instance.scanCandidates(
          db: db,
          nowMs: nowMs,
          loadDriveSnapshot: () async => jobs,
          isMediaPresent: (_) async => true,
          isRestoringAsset: (_) => false,
          loadActiveDownloadKeys: () async => {},
        );
        expect(allScan.totalItems, 3); // Live counts as 1 item
        expect(allScan.totalFiles, 4);
        expect(allScan.totalBytes, 18 * 1024 * 1024);
        expect(allScan.cumulativeFreedBytes, 4 * 1024 * 1024);
        expect(allScan.allPlatforms, ['instagram', 'xhs']);
        // Default sizeDesc: p_vid (12MB), p_live (5MB), p_recent (1MB)
        expect(allScan.posts.map((p) => p.record.postId).toList(), [
          'p_vid',
          'p_live',
          'p_recent',
        ]);
        expect(allScan.posts[1].itemCount, 1);
        expect(allScan.posts[1].totalBytes, 5 * 1024 * 1024);

        // Sort sizeAsc
        final ascScan = await FreeSpaceService.instance.scanCandidates(
          db: db,
          nowMs: nowMs,
          sortOrder: FreeSpaceSortOrder.sizeAsc,
          loadDriveSnapshot: () async => jobs,
          isMediaPresent: (_) async => true,
          isRestoringAsset: (_) => false,
          loadActiveDownloadKeys: () async => {},
        );
        expect(ascScan.posts.map((p) => p.record.postId).toList(), [
          'p_recent',
          'p_live',
          'p_vid',
        ]);

        // Combined filter: 30 days ago + xhs + imageAndLive => only p_live
        final comboScan = await FreeSpaceService.instance.scanCandidates(
          db: db,
          nowMs: nowMs,
          criteria: const FreeSpaceFilterCriteria(
            timeFilter: FreeSpaceTimeFilter.days30,
            platform: 'xhs',
            mediaType: FreeSpaceMediaTypeFilter.imageAndLive,
          ),
          loadDriveSnapshot: () async => jobs,
          isMediaPresent: (_) async => true,
          isRestoringAsset: (_) => false,
          loadActiveDownloadKeys: () async => {},
        );
        expect(comboScan.totalItems, 1);
        expect(comboScan.totalBytes, 5 * 1024 * 1024);
        expect(comboScan.posts.single.record.postId, 'p_live');

        // Video filter excludes Live photo
        final videoScan = await FreeSpaceService.instance.scanCandidates(
          db: db,
          nowMs: nowMs,
          criteria: const FreeSpaceFilterCriteria(
            mediaType: FreeSpaceMediaTypeFilter.video,
          ),
          loadDriveSnapshot: () async => jobs,
          isMediaPresent: (_) async => true,
          isRestoringAsset: (_) => false,
          loadActiveDownloadKeys: () async => {},
        );
        expect(videoScan.totalItems, 1);
        expect(videoScan.posts.single.record.postId, 'p_vid');
      },
    );
  });

  group('P3-4 FreeSpacePage & CloudBackupPage UI', () {
    testWidgets(
      'CloudBackupPage disables free-space entry when signed out',
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        await tester.pumpWidget(
          MaterialApp(
            home: CloudBackupPage(
              gateway: _TestCloudBackupGateway(
                authState: DriveAuthState(signedIn: false, hasDriveScope: false),
              ),
              freeSpaceEstimateOverride: () async =>
                  const FreeSpaceCandidateScanResult(
                    posts: [],
                    allPlatforms: [],
                    totalItems: 0,
                    totalFiles: 0,
                    totalBytes: 0,
                    cumulativeFreedBytes: 0,
                    elapsedMs: 1,
                  ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        final entry = tester.widget<ListTile>(
          find.byKey(const Key('cloud_free_space_entry')),
        );
        expect(entry.enabled, isFalse);
        expect(find.text('请先连接 Google Drive'), findsOneWidget);
      },
    );

    testWidgets(
      'CloudBackupPage shows 计算中… while scanning and estimate when done',
      (tester) async {
        SharedPreferences.setMockInitialValues({
          'driveCachedSignedIn': true,
          'driveCachedEmail': 'u***@gmail.com',
          'driveCachedNeedsReauth': false,
        });
        final completer = Completer<FreeSpaceCandidateScanResult>();
        await tester.pumpWidget(
          MaterialApp(
            home: CloudBackupPage(
              gateway: _TestCloudBackupGateway(
                authState: DriveAuthState(
                  signedIn: true,
                  hasDriveScope: true,
                  maskedEmail: 'u***@gmail.com',
                ),
              ),
              freeSpaceEstimateOverride: () => completer.future,
            ),
          ),
        );
        await tester.pumpAndSettle();
        await tester.scrollUntilVisible(
          find.byKey(const Key('cloud_free_space_entry')),
          200,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.pump();
        final tile = tester.widget<ListTile>(
          find.byKey(const Key('cloud_free_space_entry')),
        );
        expect((tile.subtitle as Text).data, '计算中…');

        completer.complete(
          const FreeSpaceCandidateScanResult(
            posts: [],
            allPlatforms: [],
            totalItems: 2,
            totalFiles: 2,
            totalBytes: 2 * 1024 * 1024 * 1024,
            cumulativeFreedBytes: 0,
            elapsedMs: 2,
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('可释放约 2.00 GB'), findsOneWidget);
      },
    );

    testWidgets(
      'FreeSpacePage shows summary, default select-all, toggle selection, and refreshes after execution',
      (tester) async {
        final rec1 = HistoryRecord(
          id: 1,
          platform: 'xhs',
          postId: 'p1',
          postUrl: 'https://xhslink.com/p1',
          title: 'Post One',
          fileCount: 1,
          createdAt: DateTime(2026, 10, 1),
          files: [
            HistoryFile(
              filename: '1.jpg',
              savedAt: 1,
              itemIndex: 1,
              isImage: true,
              size: 1024 * 1024 * 1024,
              status: FileStatus.found,
            ),
          ],
        );
        final rec2 = HistoryRecord(
          id: 2,
          platform: 'instagram',
          postId: 'p2',
          postUrl: 'https://instagram.com/p/p2',
          title: 'Post Two',
          fileCount: 1,
          createdAt: DateTime(2026, 11, 1),
          files: [
            HistoryFile(
              filename: '2.mp4',
              savedAt: 1,
              itemIndex: 1,
              isImage: false,
              size: 512 * 1024 * 1024,
              status: FileStatus.found,
            ),
          ],
        );

        var freed = false;
        await tester.pumpWidget(
          MaterialApp(
            home: FreeSpacePage(
              scanCandidatesOverride: (criteria, sort) async {
                if (freed) {
                  return const FreeSpaceCandidateScanResult(
                    posts: [],
                    allPlatforms: [],
                    totalItems: 0,
                    totalFiles: 0,
                    totalBytes: 0,
                    cumulativeFreedBytes: 1536 * 1024 * 1024 + 512 * 1024 * 1024,
                    elapsedMs: 1,
                  );
                }
                return FreeSpaceCandidateScanResult(
                  posts: [
                    FreeSpaceCandidatePost(
                      record: rec1,
                      items: [
                        FreeSpaceCandidateItem(
                          itemIndex: 1,
                          isLive: false,
                          isVideo: false,
                          files: rec1.files,
                          totalBytes: 1024 * 1024 * 1024,
                          coverFile: rec1.files.single,
                        ),
                      ],
                      totalBytes: 1024 * 1024 * 1024,
                      fileCount: 1,
                    ),
                    FreeSpaceCandidatePost(
                      record: rec2,
                      items: [
                        FreeSpaceCandidateItem(
                          itemIndex: 1,
                          isLive: false,
                          isVideo: true,
                          files: rec2.files,
                          totalBytes: 512 * 1024 * 1024,
                          coverFile: rec2.files.single,
                        ),
                      ],
                      totalBytes: 512 * 1024 * 1024,
                      fileCount: 1,
                    ),
                  ],
                  allPlatforms: const ['instagram', 'xhs'],
                  totalItems: 2,
                  totalFiles: 2,
                  totalBytes: 1536 * 1024 * 1024,
                  cumulativeFreedBytes: 512 * 1024 * 1024,
                  elapsedMs: 1,
                );
              },
              runFreeSpaceOverride: (
                ctx, {
                required selectedPosts,
                required totalFiles,
                required totalBytes,
              }) async {
                freed = true;
                return const FreeSpaceResult(
                  freedCount: 2,
                  freedBytes: 1536 * 1024 * 1024,
                );
              },
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('可释放 2 项，共 1.50 GB'), findsOneWidget);
        expect(find.text('累计已释放 0.50 GB'), findsOneWidget);
        expect(find.text('释放 1.50 GB'), findsOneWidget);

        // Deselect all -> button disabled and shows 0.00 GB
        await tester.tap(find.byKey(const Key('free_space_select_toggle')));
        await tester.pump();
        expect(find.text('释放 0.00 GB'), findsOneWidget);
        expect(
          tester.widget<FilledButton>(
            find.byKey(const Key('free_space_submit_btn')),
          ).onPressed,
          isNull,
        );

        // Select all again & execute -> page refreshes and posts disappear
        await tester.tap(find.byKey(const Key('free_space_select_toggle')));
        await tester.pump();
        await tester.tap(find.byKey(const Key('free_space_submit_btn')));
        await tester.pumpAndSettle();

        expect(find.text('可释放 0 项，共 0.00 GB'), findsOneWidget);
        expect(find.text('累计已释放 2.00 GB'), findsOneWidget);
        expect(find.text('没有符合条件的可释放文件'), findsOneWidget);
      },
    );
  });
}
