import 'package:easysave/core/dev_log.dart';
import 'package:easysave/metadata/metadata_service.dart';
import 'package:easysave/pages/mine_page.dart';
import 'package:easysave/services/auth.dart';
import 'package:easysave/services/drive_backup_state.dart';
import 'package:easysave/services/drive_restore_dry_run.dart';
import 'package:easysave/services/drive_upload_service.dart';
import 'package:easysave/services/history_db.dart';
import 'package:easysave/services/settings.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'support/pump_until_ui.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    DevLog.resetRecentForTesting();
    DriveRestoreDryRunService.snapshotFetcherForTesting = null;
    DriveRestoreDryRunService.localRecordsLoaderForTesting = null;
    DriveRestoreDryRunService.galleryLoaderForTesting = null;
    DriveRestoreDryRunService.provenanceReaderForTesting = null;
    DriveRestoreDryRunService.md5ReaderForTesting = null;
  });

  tearDown(() {
    DriveRestoreDryRunService.snapshotFetcherForTesting = null;
    DriveRestoreDryRunService.localRecordsLoaderForTesting = null;
    DriveRestoreDryRunService.galleryLoaderForTesting = null;
    DriveRestoreDryRunService.provenanceReaderForTesting = null;
    DriveRestoreDryRunService.md5ReaderForTesting = null;
  });

  test('computeRestoreDryRun classifies posts, gallery matches (L1/L2/L3/sidecar), cloud-only, and orphans', () async {
    final cloudPosts = <DryRunCloudPost>[
      // Post 1: active locally, file 1 in gallery via L1 history_db, file 2 missing from gallery (cloud-only)
      DryRunCloudPost(
        driveFileId: 'pj_1',
        platform: 'xhs',
        postId: 'p1',
        files: const [
          DryRunCloudPostFile(
            itemIndex: 1,
            role: 'main',
            assetId: 'xhs:p1#1:main',
            driveFileId: 'drv_p1_1',
            fileName: 'p1_1.jpg',
            mime: 'image/jpeg',
            size: 1000,
            md5: 'md5_p1_1',
          ),
          DryRunCloudPostFile(
            itemIndex: 2,
            role: 'main',
            assetId: 'xhs:p1#2:main',
            driveFileId: 'drv_p1_2',
            fileName: 'p1_2.jpg',
            mime: 'image/jpeg',
            size: 2000,
            md5: 'md5_p1_2',
          ),
        ],
      ),
      // Post 2: new to history_db, file 1 matched directly in gallery via L2 provenance (xiaohongshu -> xhs),
      // file 1 xmp sidecar matched in Download/EasySave/, file 2 video matched via L3 size+md5
      DryRunCloudPost(
        driveFileId: 'pj_2',
        platform: 'xhs',
        postId: 'p2',
        files: const [
          DryRunCloudPostFile(
            itemIndex: 1,
            role: 'main',
            assetId: 'xhs:p2#1:main',
            driveFileId: 'drv_p2_1',
            fileName: 'p2_1.jpg',
            mime: 'image/jpeg',
            size: 3000,
            md5: 'md5_p2_1',
          ),
          DryRunCloudPostFile(
            itemIndex: 1,
            role: 'xmp',
            assetId: 'xhs:p2#1:xmp',
            driveFileId: 'drv_p2_1_xmp',
            fileName: 'p2_1.jpg.xmp',
            mime: 'application/rdf+xml',
            size: 500,
            md5: 'md5_p2_1_xmp',
          ),
          DryRunCloudPostFile(
            itemIndex: 2,
            role: 'main',
            assetId: 'xhs:p2#2:main',
            driveFileId: 'drv_p2_2',
            fileName: 'p2_2.mp4',
            mime: 'video/mp4',
            size: 4000,
            md5: 'md5_p2_2',
          ),
        ],
      ),
      // Post 3: marked localDeleted in JSON, file not in gallery
      DryRunCloudPost(
        driveFileId: 'pj_3',
        platform: 'instagram',
        postId: 'p3',
        localDeleted: true,
        files: const [
          DryRunCloudPostFile(
            itemIndex: 1,
            role: 'main',
            assetId: 'instagram:p3#1:main',
            driveFileId: 'drv_p3_1',
            fileName: 'p3_1.jpg',
            mime: 'image/jpeg',
            size: 5000,
            md5: 'md5_p3_1',
          ),
        ],
      ),
      // Post 4: locally soft-deleted in history_db (isDeleted = true)
      DryRunCloudPost(
        driveFileId: 'pj_4',
        platform: 'x',
        postId: 'p4',
        files: const [
          DryRunCloudPostFile(
            itemIndex: 1,
            role: 'main',
            assetId: 'x:p4#1:main',
            driveFileId: 'drv_p4_1',
            fileName: 'p4_1.jpg',
            mime: 'image/jpeg',
            size: 6000,
            md5: 'md5_p4_1',
          ),
        ],
      ),
    ];

    final cloudMedia = <DryRunCloudMedia>[
      const DryRunCloudMedia(
        assetId: 'xhs:p1#1:main',
        fileId: 'drv_p1_1',
        size: 1000,
        md5Checksum: 'md5_p1_1',
        platform: 'xhs',
        postId: 'p1',
        itemIndex: 1,
        role: 'main',
      ),
      const DryRunCloudMedia(
        assetId: 'xhs:p1#2:main',
        fileId: 'drv_p1_2',
        size: 2000,
        md5Checksum: 'md5_p1_2',
        platform: 'xhs',
        postId: 'p1',
        itemIndex: 2,
        role: 'main',
      ),
      const DryRunCloudMedia(
        assetId: 'xhs:p2#1:main',
        fileId: 'drv_p2_1',
        size: 3000,
        md5Checksum: 'md5_p2_1',
        platform: 'xhs',
        postId: 'p2',
        itemIndex: 1,
        role: 'main',
      ),
      const DryRunCloudMedia(
        assetId: 'xhs:p2#1:xmp',
        fileId: 'drv_p2_1_xmp',
        size: 500,
        md5Checksum: 'md5_p2_1_xmp',
        platform: 'xhs',
        postId: 'p2',
        itemIndex: 1,
        role: 'xmp',
      ),
      const DryRunCloudMedia(
        assetId: 'xhs:p2#2:main',
        fileId: 'drv_p2_2',
        size: 4000,
        md5Checksum: 'md5_p2_2',
        platform: 'xhs',
        postId: 'p2',
        itemIndex: 2,
        role: 'main',
      ),
      const DryRunCloudMedia(
        assetId: 'instagram:p3#1:main',
        fileId: 'drv_p3_1',
        size: 5000,
        md5Checksum: 'md5_p3_1',
        platform: 'instagram',
        postId: 'p3',
        itemIndex: 1,
        role: 'main',
      ),
      const DryRunCloudMedia(
        assetId: 'x:p4#1:main',
        fileId: 'drv_p4_1',
        size: 6000,
        md5Checksum: 'md5_p4_1',
        platform: 'x',
        postId: 'p4',
        itemIndex: 1,
        role: 'main',
      ),
      // Orphan media not referenced in any posts/*.json
      const DryRunCloudMedia(
        assetId: 'xhs:orphan_post#1:main',
        fileId: 'drv_orphan',
        size: 9000,
        md5Checksum: 'md5_orphan',
        platform: 'xhs',
        postId: 'orphan_post',
        itemIndex: 1,
        role: 'main',
      ),
    ];

    final localRecords = <HistoryRecord>[
      HistoryRecord(
        id: 1,
        platform: 'xhs',
        postId: 'p1',
        postUrl: 'https://www.xiaohongshu.com/explore/p1',
        fileCount: 1,
        createdAt: DateTime(2026, 12, 1),
        files: [
          HistoryFile(
            filename: 'p1_1.jpg',
            savedAt: 1000,
            mediaId: '101',
            status: FileStatus.found,
            itemIndex: 1,
            isImage: true,
            md5: 'md5_p1_1',
            size: 1000,
          ),
        ],
      ),
      HistoryRecord(
        id: 2,
        platform: 'x',
        postId: 'p4',
        postUrl: 'https://x.com/u/status/p4',
        fileCount: 0,
        createdAt: DateTime(2026, 12, 1),
        isDeleted: true,
        files: const [],
      ),
      // Extra local-only post
      HistoryRecord(
        id: 3,
        platform: 'instagram',
        postId: 'local_only',
        postUrl: 'https://www.instagram.com/p/local_only/',
        fileCount: 1,
        createdAt: DateTime(2026, 12, 2),
        files: [
          HistoryFile(
            filename: 'local_only_1.jpg',
            savedAt: 2000,
            mediaId: '199',
            status: FileStatus.found,
            itemIndex: 1,
          ),
        ],
      ),
    ];

    final galleryAssets = <DryRunGalleryAsset>[
      const DryRunGalleryAsset(id: '101', title: 'p1_1.jpg', size: 1000, isVideo: false),
      const DryRunGalleryAsset(id: '102', title: 'p2_1.jpg', size: 3000, isVideo: false),
      const DryRunGalleryAsset(id: '103', title: 'p2_2.mp4', size: 4000, isVideo: true),
    ];

    final res = await computeRestoreDryRun(
      cloudPosts: cloudPosts,
      cloudMedia: cloudMedia,
      localRecords: localRecords,
      galleryAssets: galleryAssets,
      sidecarNamesLower: {'p2_1.jpg.xmp'},
      readProvenance: (ga) async {
        if (ga.id == '102') {
          return XmpProvenance(
            schema: '0.1',
            assetId: 'uuid-p2-1',
            capturedAt: DateTime.utc(2026, 12, 1),
            capturedBy: 'EasySave/1.14.0',
            metadataDate: DateTime.utc(2026, 12, 1),
            platform: 'xiaohongshu',
            sourceId: 'p2',
            itemIndex: 1,
          );
        }
        return null;
      },
      readMd5: (ga) async {
        if (ga.id == '103') return 'md5_p2_2';
        return null;
      },
    );

    expect(res.postsCloud, 4);
    expect(res.postsLocal, 2); // p1 + local_only (excludes p4 isDeleted=true)
    expect(res.postsNew, 1); // p2
    expect(res.postsLocalDeleted, 2); // p3 (JSON) + p4 (local DB)
    expect(res.filesCloud, 8);
    expect(res.filesInGallery, 4); // p1#1, p2#1, p2#1:xmp, p2#2
    expect(res.filesCloudOnly, 3); // p1#2 (2000) + p3#1 (5000) + p4#1 (6000)
    expect(res.filesOrphan, 1); // drv_orphan
    expect(res.bytesToDownload, 2000 + 5000 + 6000);
    expect(
      res.toLogLine(),
      '[DRIVE] restore_dryrun posts_cloud=4 posts_local=2 posts_new=1 '
      'posts_local_deleted=2 files_cloud=8 files_in_gallery=4 '
      'files_cloud_only=3 files_orphan=1 bytes_to_download=13000',
    );
  });

  test('HistoryDb.getAllIncludingDeletedReadOnly returns all rows without mutating deleted flag', () async {
    final db = await HistoryDb.instance(dbPath: inMemoryDatabasePath);
    addTearDown(() async {
      HistoryDb.resetInstanceForTesting();
    });

    await db.upsert(
      HistoryRecord(
        platform: 'xhs',
        postId: 'active1',
        postUrl: 'https://www.xiaohongshu.com/explore/active1',
        fileCount: 1,
        createdAt: DateTime(2026, 12, 1),
        files: [
          HistoryFile(
            filename: 'a.jpg',
            savedAt: 1000,
            mediaId: '1',
            status: FileStatus.found,
            itemIndex: 1,
          ),
        ],
      ),
      restoreDeleted: true,
    );
    await db.upsert(
      HistoryRecord(
        platform: 'x',
        postId: 'del1',
        postUrl: 'https://x.com/u/status/del1',
        fileCount: 1,
        createdAt: DateTime(2026, 12, 1),
        files: [
          HistoryFile(
            filename: 'b.jpg',
            savedAt: 1000,
            mediaId: '2',
            status: FileStatus.found,
            itemIndex: 1,
          ),
        ],
      ),
      restoreDeleted: true,
    );
    final delRec = await db.getByPostId('del1');
    await db.delete(delRec!.id!);

    final all = await db.getAllIncludingDeletedReadOnly();
    expect(all.length, 2);
    expect(all.where((r) => !r.isDeleted).length, 1);
    expect(all.where((r) => r.isDeleted).length, 1);
    // Ensure countActive is unchanged (read-only)
    expect(await db.countActive(), 1);
  });

  testWidgets('Developer Options restore dry-run displays stats and logs [DRIVE] restore_dryrun', (tester) async {
    final settings = AppSettings()..developerOptionsVisible = true;
    await settings.save();

    PackageInfo.setMockInitialValues(
      appName: 'EasySave',
      packageName: 'com.joopererer.easysave',
      version: '1.15.0-dev',
      buildNumber: '117',
      buildSignature: '',
    );
    const bubbleChannel = MethodChannel('easysave/bubble');
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      bubbleChannel,
      (_) async => false,
    );
    addTearDown(() => tester.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(bubbleChannel, null));

    DriveRestoreDryRunService.snapshotFetcherForTesting = () async => {
          'postJsons': [
            {
              'driveFileId': 'pj1',
              'postKey': 'xhs:p1',
              'json': '{"schema":1,"platform":"xhs","postId":"p1","files":[{"itemIndex":1,"role":"main","assetId":"xhs:p1#1:main","driveFileId":"m1","fileName":"p1_1.jpg","mime":"image/jpeg","size":1048576,"md5":"abc"}]}',
            },
          ],
          'mediaFiles': [
            {
              'assetId': 'xhs:p1#1:main',
              'fileId': 'm1',
              'size': 1048576,
              'md5Checksum': 'abc',
              'platform': 'xhs',
              'postId': 'p1',
              'itemIndex': 1,
              'role': 'main',
            },
          ],
        };
    DriveRestoreDryRunService.localRecordsLoaderForTesting = () async => const [];
    DriveRestoreDryRunService.galleryLoaderForTesting = () async => (
          permission: 'granted',
          assets: const <DryRunGalleryAsset>[],
          sidecars: const <String>{},
        );

    const devLogChannel = MethodChannel('easysave/dev_log');
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      devLogChannel,
      (_) async => null,
    );
    addTearDown(() => tester.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(devLogChannel, null));

    await tester.pumpWidget(
      MaterialApp(
        home: MinePage(
          xhsSessionProbe: ({String entry = 'test'}) async => SessionStatus.invalid,
        ),
      ),
    );
    for (var i = 0; i < 15; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    // The page counts the tags. Left on the stopped test clock, that open
    // outlives the test and fails it once the test takes ten seconds.
    await waitForHistoryCatalogTransactions(tester);

    await tester.scrollUntilVisible(
      find.byKey(const Key('restore_dryrun_tile')),
      300,
    );
    await tester.pump();
    expect(find.byKey(const Key('restore_dryrun_tile')), findsOneWidget);

    await tester.tap(find.byKey(const Key('restore_dryrun_tile')));
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }

    expect(find.byKey(const Key('restore_dryrun_stats')), findsOneWidget);
    await tester.ensureVisible(find.byKey(const Key('restore_dryrun_stats')));
    await tester.pump();
    expect(
      find.textContaining('[DRIVE] restore_dryrun posts_cloud=1 posts_local=0 posts_new=1'),
      findsOneWidget,
    );
    expect(
      DevLog.recentLines(20).any(
        (line) => line.contains(
          '[DRIVE] restore_dryrun posts_cloud=1 posts_local=0 posts_new=1 '
          'posts_local_deleted=0 files_cloud=1 files_in_gallery=0 '
          'files_cloud_only=1 files_orphan=0 bytes_to_download=1048576',
        ),
      ),
      isTrue,
    );

    await tester.pumpWidget(const SizedBox.shrink());
  });

  test('DriveRestoreDryRunService invokes syncRestoreCatalog and forwards progress stages', () async {
    const driveChannel = MethodChannel('easysave/drive');
    const driveEventChannel = MethodChannel('easysave/drive/events');
    const devLogChannel = MethodChannel('easysave/dev_log');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

    DriveUploadService.resetNativeAvailableForTesting();
    final calledMethods = <String>[];

    messenger.setMockMethodCallHandler(devLogChannel, (_) async => null);
    messenger.setMockMethodCallHandler(driveEventChannel, (call) async {
      if (call.method == 'listen' || call.method == 'cancel') {
        return null;
      }
      return null;
    });
    messenger.setMockMethodCallHandler(driveChannel, (call) async {
      calledMethods.add(call.method);
      if (call.method == 'ping') {
        return true;
      }
      if (call.method == 'syncRestoreCatalog') {
        const codec = StandardMethodCodec();
        for (final evt in [
          <String, Object?>{
            'type': 'catalog_sync_progress',
            'assetId': '',
            'state': 'done',
            'uploadedBytes': 0,
            'totalBytes': 0,
            'reason': 'listing',
          },
          <String, Object?>{
            'type': 'catalog_sync_progress',
            'assetId': '',
            'state': 'done',
            'uploadedBytes': 1,
            'totalBytes': 2,
            'reason': 'fetching_json',
          },
          <String, Object?>{
            'type': 'catalog_sync_progress',
            'assetId': '',
            'state': 'done',
            'uploadedBytes': 2,
            'totalBytes': 2,
            'reason': 'fetching_json',
          },
        ]) {
          await messenger.handlePlatformMessage(
            driveEventChannel.name,
            codec.encodeSuccessEnvelope(evt),
            (_) {},
          );
        }
        return <String, Object?>{
          'mode': 'incremental',
          'fetched': 2,
          'cached': 10,
          'postJsons': <Map<String, Object?>>[
            {
              'driveFileId': 'pj1',
              'postKey': 'xhs:p1',
              'json':
                  '{"schema":1,"platform":"xhs","postId":"p1","files":[{"itemIndex":1,"role":"main","assetId":"xhs:p1#1:main","driveFileId":"m1","fileName":"p1_1.jpg","mime":"image/jpeg","size":1024,"md5":"abc"}]}',
            },
          ],
          'mediaFiles': <Map<String, Object?>>[
            {
              'assetId': 'xhs:p1#1:main',
              'fileId': 'm1',
              'size': 1024,
              'md5Checksum': 'abc',
              'platform': 'xhs',
              'postId': 'p1',
              'itemIndex': 1,
              'role': 'main',
            },
          ],
          'elapsedMs': 42,
        };
      }
      return null;
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(driveChannel, null);
      messenger.setMockMethodCallHandler(driveEventChannel, null);
      messenger.setMockMethodCallHandler(devLogChannel, null);
      DriveUploadService.resetNativeAvailableForTesting();
    });

    DriveRestoreDryRunService.localRecordsLoaderForTesting = () async => const [];
    DriveRestoreDryRunService.galleryLoaderForTesting = () async => (
          permission: 'granted',
          assets: const <DryRunGalleryAsset>[],
          sidecars: const <String>{},
        );

    final stages = <String>[];
    final result = await DriveRestoreDryRunService.run(
      onProgress: (p) => stages.add('${p.stage}:${p.completed}/${p.total}'),
    );

    expect(calledMethods, contains('syncRestoreCatalog'));
    expect(stages.first, 'listing:0/0');
    expect(stages, contains('fetching_json:1/2'));
    expect(stages, contains('fetching_json:2/2'));
    expect(stages.last, 'comparing_local:0/0');
    expect(result.syncMode, 'incremental');
    expect(result.fetchedCount, 2);
    expect(result.cachedCount, 10);
    expect(result.postsCloud, 1);
    expect(result.filesCloudOnly, 1);
  });

  test('DriveBackupCoordinator ignores catalog_sync_progress without extra refresh', () async {
    var snapshots = 0;
    final coordinator = DriveBackupCoordinator.forTest(
      eventStream: Stream.fromIterable([
        DriveUploadEvent(
          type: 'catalog_sync_progress',
          assetId: '',
          state: DriveBackupState.done,
          uploadedBytes: 1,
          totalBytes: 5,
          reason: 'fetching_json',
        ),
      ]),
      snapshotLoader: () async {
        snapshots++;
        return const [];
      },
      queueStatusLoader: () async =>
          DriveQueueStatus(pausedReason: null, wifiOnly: true),
      enqueueFn: (_) async => 0,
    );

    await coordinator.ensureInitialized();
    // The event is taken in and answered within these turns: no timer follows.
    await pumpEventQueue();
    expect(snapshots, 1);
    coordinator.dispose();
  });

  test('computeRestoreDryRun classifies and logs orphan details (no_post, no_item, bad_asset_id)', () async {
    final orphanLogs = <String>[];
    final result = await computeRestoreDryRun(
      cloudPosts: [
        DryRunCloudPost(
          driveFileId: 'df_post_p1',
          platform: 'xhs',
          postId: 'p1',
          files: const [
            DryRunCloudPostFile(
              itemIndex: 1,
              role: 'main',
              assetId: 'xhs:p1#1:main',
              driveFileId: 'df_1',
              fileName: 'p1_1.jpg',
              mime: 'image/jpeg',
              size: 1000,
            ),
          ],
        ),
      ],
      cloudMedia: const [
        // 1. no_post: post p2 has no posts/*.json
        DryRunCloudMedia(
          assetId: 'xhs:p2#1:main',
          fileId: 'df_no_post',
          size: 500,
          platform: 'xhs',
          postId: 'p2',
          itemIndex: 1,
          role: 'main',
        ),
        // 2. no_item: post p1 exists, but item #2 is not in p1's JSON
        DryRunCloudMedia(
          assetId: 'xhs:p1#2:main',
          fileId: 'df_no_item',
          size: 500,
          platform: 'xhs',
          postId: 'p1',
          itemIndex: 2,
          role: 'main',
        ),
        // 3. bad_asset_id: unparseable assetId
        DryRunCloudMedia(
          assetId: 'malformed_id',
          fileId: 'df_bad',
          size: 500,
          platform: '',
          postId: '',
          itemIndex: 1,
          role: 'main',
        ),
      ],
      localRecords: const [],
      galleryAssets: const [],
      orphanLogs: orphanLogs,
    );

    expect(result.filesOrphan, 3);
    expect(orphanLogs, hasLength(3));
    expect(
      orphanLogs[0],
      allOf(
        contains('[DRIVE] restore_dryrun_orphan '),
        contains('platform=xhs'),
        contains('postId=${DevLog.shortHash('p2')}'),
        isNot(contains('p2')),
        contains('reason=no_post'),
      ),
    );
    expect(
      orphanLogs[1],
      allOf(
        contains('[DRIVE] restore_dryrun_orphan '),
        contains('platform=xhs'),
        contains('postId=${DevLog.shortHash('p1')}'),
        isNot(contains('p1')),
        contains('reason=no_item'),
      ),
    );
    expect(
      orphanLogs[2],
      allOf(
        contains('[DRIVE] restore_dryrun_orphan '),
        contains('reason=bad_asset_id'),
      ),
    );
  });
}
