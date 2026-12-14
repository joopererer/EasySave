import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:easysave/core/dev_log.dart';
import 'package:easysave/core/models.dart';
import 'package:easysave/pages/cloud_restore_page.dart';
import 'package:easysave/pages/history_page.dart';
import 'package:easysave/pages/preview_page.dart';
import 'package:easysave/services/drive_restore_catalog_service.dart';
import 'package:easysave/services/drive_restore_dry_run.dart';
import 'package:easysave/services/drive_upload_service.dart';
import 'package:easysave/services/drive_backup_state.dart';
import 'package:easysave/services/history_db.dart';
import 'package:easysave/services/gallery_locator_service.dart';
import 'package:easysave/widgets/gallery_browser.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'support/pump_until_ui.dart';

String _postJson({
  required String platform,
  required String postId,
  String? title,
  bool localDeleted = false,
  required List<Map<String, Object?>> files,
}) {
  return jsonEncode({
    'schema': 1,
    'platform': platform,
    'postId': postId,
    if (title != null) 'title': title,
    'downloadedAt': 1700000000000,
    if (localDeleted) 'localDeleted': true,
    'files': files,
  });
}

class _FakeCloudRestoreGateway implements CloudRestoreGateway {
  _FakeCloudRestoreGateway({required this.plan, required this.result});

  final RestorePlan plan;
  final RestoreApplyResult result;
  final ready = Completer<RestorePlan>();
  void Function(CatalogSyncProgress progress)? reportProgress;
  int applyCalls = 0;

  @override
  Future<RestorePlan> preparePlan({
    void Function(CatalogSyncProgress progress)? onProgress,
  }) {
    reportProgress = onProgress;
    return ready.future;
  }

  @override
  Future<RestoreApplyResult> applyRestore(RestorePlan plan) async {
    applyCalls++;
    return result;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  testWidgets('History re-download preview marks local files and selects only missing items', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final gallery = GalleryLocatorService.instance;
    gallery.resetForTesting();
    addTearDown(gallery.resetForTesting);
    gallery.setScannedForTesting(
      scanned: true,
      permission: PermissionState.authorized,
      assets: [
        AssetEntity(id: '3001', title: 'custom.jpg', typeInt: 1, width: 100, height: 100),
      ],
    );
    gallery.presenceProbeForTesting = (_) async => true;
    final post = ParsedPost(
      platform: 'xhs', id: 'preview-missing', url: 'https://xhslink.com/preview-missing',
      author: PostAuthor(),
      items: [MediaItem(type: 'image', url: ''), MediaItem(type: 'image', url: '')],
    );
    await tester.runAsync(() async {
      final db = await HistoryDb.instance(dbPath: ':memory:');
      HistoryDb.setInstanceForTesting(db);
      await db.upsert(HistoryRecord(
        platform: post.platform, postId: post.id, postUrl: post.url,
        fileCount: 0, createdAt: DateTime(2026), isDeleted: true,
        files: [
          HistoryFile(filename: 'custom.jpg', savedAt: 1, itemIndex: 1,
              isImage: true, mediaId: '3001', status: FileStatus.deleted),
        ],
      ));
    });
    await tester.pumpWidget(MaterialApp(home: PreviewPage(post: post, preferMissing: true)));
    for (var attempt = 0; attempt < 30 && find.text('已保存').evaluate().isEmpty; attempt++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
      await tester.pump(const Duration(milliseconds: 25));
    }
    expect(find.text('已保存'), findsOneWidget);
    expect(find.text('保存到相册（1）'), findsOneWidget);
    await tester.tap(find.text('全选'));
    await tester.pump();
    expect(find.text('保存到相册（2）'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });

  tearDown(() {
    DriveRestoreCatalogService.snapshotFetcherForTesting = null;
    DriveRestoreCatalogService.realRecordsLoaderForTesting = null;
    DriveRestoreCatalogService.galleryLoaderForTesting = null;
    DriveRestoreCatalogService.provenanceReaderForTesting = null;
    DriveRestoreCatalogService.md5ReaderForTesting = null;
    DriveRestoreCatalogService.shadowWriterForTesting = null;
    DriveRestoreCatalogService.backupDirProviderForTesting = null;
    DriveRestoreCatalogService.backupExporterForTesting = null;
    DriveRestoreCatalogService.verifyOverrideForTesting = null;
    DriveRestoreCatalogService.driveRegisterOverrideForTesting = null;
    HistoryDb.resetInstanceForTesting();
    DevLog.resetRecentForTesting();
  });

  test('applyRestore aborts when local safety backup fails and keeps real DB intact', () async {
    SharedPreferences.setMockInitialValues({});
    final tempDir = await Directory.systemTemp.createTemp('p2_2b_backup_fail_');
    addTearDown(() async {
      try {
        if (await tempDir.exists()) await tempDir.delete(recursive: true);
      } catch (_) {}
    });

    final realDb = await HistoryDb.instance(dbPath: '${tempDir.path}/real.db');
    HistoryDb.setInstanceForTesting(realDb);
    await realDb.upsert(
      HistoryRecord(
        platform: 'xhs',
        postId: 'p_keep',
        postUrl: 'https://xhslink.com/p_keep',
        fileCount: 1,
        createdAt: DateTime.fromMillisecondsSinceEpoch(1700000000000),
        files: [
          HistoryFile(
            filename: 'k.jpg',
            savedAt: 1700000000000,
            mediaId: 'm_keep',
            itemIndex: 1,
            isImage: true,
            status: FileStatus.found,
          ),
        ],
      ),
    );

    DriveRestoreCatalogService.snapshotFetcherForTesting = () async => {
      'postJsons': [
        {
          'driveFileId': 'df_p_new',
          'postKey': 'xhs:p_new',
          'json': _postJson(
            platform: 'xhs',
            postId: 'p_new',
            files: [
              {
                'itemIndex': 1,
                'role': 'main',
                'assetId': 'xhs:p_new#1:main',
                'driveFileId': 'df_n1',
                'fileName': 'n1.jpg',
                'mime': 'image/jpeg',
                'size': 512,
              },
            ],
          ),
        },
      ],
      'mediaFiles': [
        {
          'assetId': 'xhs:p_new#1:main',
          'fileId': 'df_n1',
          'size': 512,
          'platform': 'xhs',
          'postId': 'p_new',
          'itemIndex': 1,
          'role': 'main',
        },
      ],
    };
    DriveRestoreCatalogService.galleryLoaderForTesting = () async => (
      permission: 'granted',
      assets: const <DryRunGalleryAsset>[],
      sidecars: const <String>{},
    );

    final plan = await DriveRestoreCatalogService.prepareRestorePlan(
      shadowDbPath: '${tempDir.path}/${DriveRestoreCatalogService.shadowDbFileName}',
    );

    DriveRestoreCatalogService.backupDirProviderForTesting = () async =>
        '${tempDir.path}/backups';
    DriveRestoreCatalogService.backupExporterForTesting = (_) async =>
        throw StateError('disk full');

    await expectLater(
      () => DriveRestoreCatalogService.applyRestore(plan, targetDb: realDb),
      throwsA(
        isA<RestoreApplyException>().having((e) => e.stage, 'stage', 'backup'),
      ),
    );

    final after = await realDb.getAllIncludingDeletedReadOnly();
    expect(after.map((r) => r.postId), ['p_keep']);
    expect(
      DevLog.recentLines(50).any(
        (l) => l.contains('[DRIVE] restore_apply ') && l.contains('backup=fail'),
      ),
      isTrue,
    );
  });

  test('applyRestore rolls back transaction when post-write verification fails', () async {
    SharedPreferences.setMockInitialValues({});
    final tempDir = await Directory.systemTemp.createTemp('p2_2b_rollback_');
    addTearDown(() async {
      try {
        if (await tempDir.exists()) await tempDir.delete(recursive: true);
      } catch (_) {}
    });

    final realDb = await HistoryDb.instance(dbPath: '${tempDir.path}/real.db');
    HistoryDb.setInstanceForTesting(realDb);
    await realDb.upsert(
      HistoryRecord(
        platform: 'xhs',
        postId: 'p_orig',
        postUrl: 'https://xhslink.com/p_orig',
        fileCount: 1,
        createdAt: DateTime.fromMillisecondsSinceEpoch(1700000000000),
        files: [
          HistoryFile(
            filename: 'orig.jpg',
            savedAt: 1700000000000,
            mediaId: 'm_orig',
            itemIndex: 1,
            isImage: true,
            status: FileStatus.found,
          ),
        ],
      ),
    );

    DriveRestoreCatalogService.snapshotFetcherForTesting = () async => {
      'postJsons': [
        {
          'driveFileId': 'df_p_new2',
          'postKey': 'xhs:p_new2',
          'json': _postJson(
            platform: 'xhs',
            postId: 'p_new2',
            files: [
              {
                'itemIndex': 1,
                'role': 'main',
                'assetId': 'xhs:p_new2#1:main',
                'driveFileId': 'df_n2',
                'fileName': 'n2.jpg',
                'mime': 'image/jpeg',
                'size': 512,
              },
            ],
          ),
        },
      ],
      'mediaFiles': [
        {
          'assetId': 'xhs:p_new2#1:main',
          'fileId': 'df_n2',
          'size': 512,
          'platform': 'xhs',
          'postId': 'p_new2',
          'itemIndex': 1,
          'role': 'main',
        },
      ],
    };
    DriveRestoreCatalogService.galleryLoaderForTesting = () async => (
      permission: 'granted',
      assets: const <DryRunGalleryAsset>[],
      sidecars: const <String>{},
    );

    final plan = await DriveRestoreCatalogService.prepareRestorePlan(
      shadowDbPath: '${tempDir.path}/${DriveRestoreCatalogService.shadowDbFileName}',
    );

    DriveRestoreCatalogService.backupDirProviderForTesting = () async =>
        '${tempDir.path}/backups';
    DriveRestoreCatalogService.backupExporterForTesting = (_) async =>
        '{"schema":2,"posts":[]}';
    DriveRestoreCatalogService.verifyOverrideForTesting = (_) async =>
        throw const RestoreApplyException(
          stage: 'verify',
          message: 'forced diff mismatch',
          logLine: '',
        );

    await expectLater(
      () => DriveRestoreCatalogService.applyRestore(plan, targetDb: realDb),
      throwsA(
        isA<RestoreApplyException>().having((e) => e.stage, 'stage', 'verify'),
      ),
    );

    // Real DB was rolled back to original state.
    final after = await realDb.getAllIncludingDeletedReadOnly();
    expect(after.map((r) => r.postId), ['p_orig']);
    expect(
      DevLog.recentLines(50).any(
        (l) =>
            l.contains('[DRIVE] restore_apply ') &&
            l.contains('backup=ok verify=rollback'),
      ),
      isTrue,
    );
  });

  test('applyRestore merges into existing DB, preserves found files, rotates 3 backups, and registers drive_upload.db', () async {
    SharedPreferences.setMockInitialValues({});
    final tempDir = await Directory.systemTemp.createTemp('p2_2b_apply_');
    addTearDown(() async {
      try {
        if (await tempDir.exists()) await tempDir.delete(recursive: true);
      } catch (_) {}
    });

    final realDb = await HistoryDb.instance(dbPath: '${tempDir.path}/real.db');
    HistoryDb.setInstanceForTesting(realDb);
    await realDb.upsert(
      HistoryRecord(
        platform: 'xhs',
        postId: 'p_exist',
        postUrl: 'https://xhslink.com/p_exist',
        fileCount: 1,
        createdAt: DateTime.fromMillisecondsSinceEpoch(1700000000000),
        files: [
          HistoryFile(
            filename: 'e1.jpg',
            savedAt: 1700000000000,
            mediaId: 'gal_e1',
            itemIndex: 1,
            isImage: true,
            status: FileStatus.found,
          ),
        ],
      ),
    );

    final backupDir = Directory('${tempDir.path}/backups')..createSync();
    for (var i = 1; i <= 3; i++) {
      File('${backupDir.path}/restore_backup_100$i.json').writeAsStringSync('{}');
    }

    DriveRestoreCatalogService.snapshotFetcherForTesting = () async => {
      'postJsons': [
        {
          'driveFileId': 'df_p_exist',
          'postKey': 'xhs:p_exist',
          'json': _postJson(
            platform: 'xhs',
            postId: 'p_exist',
            title: 'Restored Title',
            files: [
              {
                'itemIndex': 1,
                'role': 'main',
                'assetId': 'xhs:p_exist#1:main',
                'driveFileId': 'df_e1',
                'fileName': 'e1.jpg',
                'mime': 'image/jpeg',
                'size': 1000,
                'md5': 'md5_e1',
              },
            ],
          ),
        },
        {
          'driveFileId': 'df_p_cloud',
          'postKey': 'xhs:p_cloud',
          'json': _postJson(
            platform: 'xhs',
            postId: 'p_cloud',
            title: 'Cloud Post',
            files: [
              {
                'itemIndex': 1,
                'role': 'main',
                'assetId': 'xhs:p_cloud#1:main',
                'driveFileId': 'df_c1',
                'fileName': 'c1.jpg',
                'mime': 'image/jpeg',
                'size': 2000,
                'md5': 'md5_c1',
              },
            ],
          ),
        },
      ],
      'mediaFiles': [
        {
          'assetId': 'xhs:p_exist#1:main',
          'fileId': 'df_e1',
          'size': 1000,
          'platform': 'xhs',
          'postId': 'p_exist',
          'itemIndex': 1,
          'role': 'main',
        },
        {
          'assetId': 'xhs:p_cloud#1:main',
          'fileId': 'df_c1',
          'size': 2000,
          'platform': 'xhs',
          'postId': 'p_cloud',
          'itemIndex': 1,
          'role': 'main',
        },
      ],
    };
    DriveRestoreCatalogService.galleryLoaderForTesting = () async => (
      permission: 'granted',
      assets: const [
        DryRunGalleryAsset(
          id: 'gal_e1',
          title: 'e1.jpg',
          size: 1000,
          isVideo: false,
        ),
      ],
      sidecars: const <String>{},
    );

    final registered = <Map<String, Object?>>[];
    DriveRestoreCatalogService.backupDirProviderForTesting = () async =>
        backupDir.path;
    DriveRestoreCatalogService.backupExporterForTesting = (_) async =>
        '{"schema":2,"posts":[]}';
    DriveRestoreCatalogService.driveRegisterOverrideForTesting = (files) async {
      registered.addAll(files);
      return files.length;
    };

    final plan = await DriveRestoreCatalogService.prepareRestorePlan(
      shadowDbPath: '${tempDir.path}/${DriveRestoreCatalogService.shadowDbFileName}',
    );
    final res = await DriveRestoreCatalogService.applyRestore(plan, targetDb: realDb);

    expect(res.postsAdded, 1);
    expect(res.registeredDriveFiles, 2);
    expect(registered.map((m) => m['assetId']), containsAll([
      'xhs:p_exist#1:main',
      'xhs:p_cloud#1:main',
    ]));

    // Only 3 most recent safety backups retained.
    final remainingBackups = backupDir
        .listSync()
        .whereType<File>()
        .where((f) => f.path.endsWith('.json'))
        .toList();
    expect(remainingBackups, hasLength(3));

    final realRows = await realDb.getAllIncludingDeletedReadOnly();
    expect(realRows, hasLength(2));
    final existRow = realRows.firstWhere((r) => r.postId == 'p_exist');
    expect(existRow.files.single.status, FileStatus.found);
    expect(existRow.files.single.driveFileId, 'df_e1');
    final cloudRow = realRows.firstWhere((r) => r.postId == 'p_cloud');
    expect(cloudRow.files.single.status, FileStatus.cloudOnly);
  });

  test('empty DB (fresh install) restore recovers all posts as cloudOnly or found', () async {
    SharedPreferences.setMockInitialValues({});
    final tempDir = await Directory.systemTemp.createTemp('p2_2b_empty_');
    addTearDown(() async {
      try {
        if (await tempDir.exists()) await tempDir.delete(recursive: true);
      } catch (_) {}
    });

    final realDb = await HistoryDb.instance(dbPath: '${tempDir.path}/real.db');
    HistoryDb.setInstanceForTesting(realDb);

    DriveRestoreCatalogService.snapshotFetcherForTesting = () async => {
      'postJsons': [
        {
          'driveFileId': 'df_p_fresh',
          'postKey': 'xhs:p_fresh',
          'json': _postJson(
            platform: 'xhs',
            postId: 'p_fresh',
            files: [
              {
                'itemIndex': 1,
                'role': 'main',
                'assetId': 'xhs:p_fresh#1:main',
                'driveFileId': 'df_f1',
                'fileName': 'f1.jpg',
                'mime': 'image/jpeg',
                'size': 1000,
                'md5': 'md5_f1',
              },
              {
                'itemIndex': 2,
                'role': 'main',
                'assetId': 'xhs:p_fresh#2:main',
                'driveFileId': 'df_f2',
                'fileName': 'f2.jpg',
                'mime': 'image/jpeg',
                'size': 2000,
              },
            ],
          ),
        },
      ],
      'mediaFiles': [
        {
          'assetId': 'xhs:p_fresh#1:main',
          'fileId': 'df_f1',
          'size': 1000,
          'platform': 'xhs',
          'postId': 'p_fresh',
          'itemIndex': 1,
          'role': 'main',
        },
        {
          'assetId': 'xhs:p_fresh#2:main',
          'fileId': 'df_f2',
          'size': 2000,
          'platform': 'xhs',
          'postId': 'p_fresh',
          'itemIndex': 2,
          'role': 'main',
        },
      ],
    };
    DriveRestoreCatalogService.galleryLoaderForTesting = () async => (
      permission: 'granted',
      assets: const [
        DryRunGalleryAsset(
          id: 'gal_f1',
          title: 'f1.jpg',
          size: 1000,
          isVideo: false,
        ),
      ],
      sidecars: const <String>{},
    );
    DriveRestoreCatalogService.md5ReaderForTesting = (ga) async =>
        ga.id == 'gal_f1' ? 'md5_f1' : null;
    DriveRestoreCatalogService.backupDirProviderForTesting = () async =>
        '${tempDir.path}/backups';
    DriveRestoreCatalogService.backupExporterForTesting = (_) async =>
        '{"schema":2,"posts":[]}';
    DriveRestoreCatalogService.driveRegisterOverrideForTesting = (f) async =>
        f.length;

    final plan = await DriveRestoreCatalogService.prepareRestorePlan(
      shadowDbPath: '${tempDir.path}/${DriveRestoreCatalogService.shadowDbFileName}',
    );
    await DriveRestoreCatalogService.applyRestore(plan, targetDb: realDb);

    final rows = await realDb.getAllIncludingDeletedReadOnly();
    expect(rows, hasLength(1));
    expect(rows.single.files[0].status, FileStatus.found);
    expect(rows.single.files[1].status, FileStatus.cloudOnly);
  });

  testWidgets('CloudRestorePage flows syncing -> ready -> confirm -> done', (tester) async {
    const plan = RestorePlan(
      mergedRecords: [],
      realRecords: [],
      shadowReport: ShadowRestoreDiffReport(
        shadowPosts: 2,
        shadowActivePosts: 1,
        shadowDeletedPosts: 1,
        realActivePosts: 0,
        realDeletedPosts: 0,
        shadowFiles: 2,
        addedCount: 2,
        missingCount: 0,
        statusDiffCount: 0,
        metaDiffCount: 1,
        addedDetails: [],
        missingDetails: [],
        statusDiffDetails: [],
        metaDiffDetails: [],
        elapsedMs: 12,
      ),
      postsAdded: 2,
      postsAddedVisible: 1,
      postsAddedHidden: 1,
      filesMeta: 1,
      filesDeletedHidden: 3,
      deletedPostsFilesCount: 2,
      deletedFilesInActivePostsCount: 1,
      filesCloudOnlyVisible: 1,
      filesCloudOnlyAll: 2,
      filesFound: 0,
      deletedPostsCount: 1,
      driveRegisterPayloads: [],
      syncMode: 'incremental',
      fetchedCount: 1,
      cachedCount: 1,
      elapsedMs: 12,
    );
    final gateway = _FakeCloudRestoreGateway(
      plan: plan,
      result: const RestoreApplyResult(
        postsAdded: 2,
        filesMeta: 1,
        filesDeletedHidden: 1,
        filesCloudOnly: 2,
        registeredDriveFiles: 2,
        backupPath: '/tmp/b.json',
        elapsedMs: 25,
        logLine: '[DRIVE] restore_apply ...',
      ),
    );

    await tester.pumpWidget(
      MaterialApp(home: CloudRestorePage(gateway: gateway)),
    );
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
    expect(find.text('同步目录…'), findsOneWidget);
    gateway.reportProgress!(
      const CatalogSyncProgress(stage: 'fetching_json', completed: 1, total: 2),
    );
    await tester.pump();
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
    expect(find.text('同步目录（1/2）'), findsOneWidget);
    gateway.reportProgress!(
      const CatalogSyncProgress(stage: 'comparing_local'),
    );
    await tester.pump();
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
    expect(find.text('对比本地…'), findsOneWidget);
    gateway.reportProgress!(
      const CatalogSyncProgress(stage: 'building_summary'),
    );
    await tester.pump();
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
    expect(find.text('生成摘要…'), findsOneWidget);
    gateway.ready.complete(gateway.plan);
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('restore_ready_view')), findsOneWidget);
    expect(find.text('已删除的帖子'), findsOneWidget);
    expect(find.text('1 个（含 2 个文件）'), findsOneWidget);
    expect(find.text('帖子内已删除的文件'), findsOneWidget);
    expect(find.text('1 个'), findsOneWidget);
    expect(find.text('显示已删除的帖子（1 条）'), findsOneWidget);

    await tester.tap(find.byKey(const Key('restore_show_deleted_switch')));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('restore_confirm_button')));
    await tester.pumpAndSettle();

    expect(gateway.applyCalls, 1);
    expect(find.byKey(const Key('restore_done_view')), findsOneWidget);
    expect(find.text('目录恢复完成'), findsOneWidget);
  });

  testWidgets('Deleted post card queues Drive restore without unhiding missing files', (tester) async {
    SharedPreferences.setMockInitialValues({});
    const bubbleChannel = MethodChannel('easysave/bubble');
    const devLogChannel = MethodChannel('easysave/dev_log');
    const transferChannel = MethodChannel('easysave/transfer');
    const driveChannel = MethodChannel('easysave/drive');
    var driveState = 'done';
    List<Object?> restoreRequests = [];
    for (final ch in [bubbleChannel, devLogChannel, transferChannel, driveChannel]) {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(ch, (call) async {
            if (call.method == 'ping') return false;
            if (ch == transferChannel && call.method == 'enqueueDriveRestore') {
              restoreRequests = (call.arguments as List).cast<Object?>();
              return ['drive-restore-test'];
            }
            if (ch == driveChannel && call.method == 'snapshot') {
              return [
                {
                  'assetId': 'xhs:p_hidden#1:main',
                  'platform': 'xhs',
                  'postId': 'p_hidden',
                  'state': driveState,
                  'driveFileId': 'df_h1',
                },
              ];
            }
            if (call.method == 'queryHistoryPending' || call.method == 'snapshot') {
              return <Object?>[];
            }
            return null;
          });
    }
    addTearDown(() {
      for (final ch in [bubbleChannel, devLogChannel, transferChannel, driveChannel]) {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(ch, null);
      }
    });

    final db = await tester.runAsync(() async {
      final d = await HistoryDb.instance(dbPath: ':memory:');
      HistoryDb.setInstanceForTesting(d);
      await d.upsert(
        HistoryRecord(
          platform: 'xhs',
          postId: 'p_hidden',
          postUrl: 'https://xhslink.com/p_hidden',
          title: 'Hidden Post',
          fileCount: 0,
          createdAt: DateTime.fromMillisecondsSinceEpoch(1700000000000),
          isDeleted: true,
          files: [
            HistoryFile(
              filename: 'h1.jpg',
              savedAt: 1700000000000,
              itemIndex: 1,
              isImage: true,
              status: FileStatus.deleted,
              driveFileId: 'df_h1',
            ),
          ],
        ),
      );
      return d;
    });

    await tester.binding.setSurfaceSize(const Size(412, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    await tester.pumpWidget(
      const MaterialApp(home: Scaffold(body: HistoryPage())),
    );
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 300)));
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }

    // Hidden by default.
    expect(find.text('Hidden Post'), findsNothing);

    // Open backup status menu & toggle "显示已删除".
    await tester.tap(find.byKey(const ValueKey('backup-status-filter')));
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    await tester.tap(find.byKey(const ValueKey('toggle_show_deleted')));
    for (var i = 0; i < 12; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pump(const Duration(milliseconds: 50));
      if (find.text('Hidden Post').evaluate().isNotEmpty) break;
    }

    expect(find.text('Hidden Post'), findsOneWidget);
    await tester.tap(find.text('Hidden Post'));
    await tester.pumpAndSettle();
    expect(find.byType(GalleryBrowserPage), findsOneWidget);
    expect(find.text('已删除 · 云端有备份'), findsOneWidget);
    expect(find.text('未找到可查看的媒体文件'), findsNothing);
    driveState = 'cloud_missing';
    await DriveBackupCoordinator.instance.refresh();
    await tester.pump();
    expect(find.text('已删除 · 无法找回'), findsOneWidget);
    expect(find.text('已删除 · 云端有备份'), findsNothing);
    Navigator.of(tester.element(find.byType(GalleryBrowserPage))).pop();
    await tester.pumpAndSettle();
    expect(find.text('无法找回'), findsOneWidget);
    driveState = 'done';
    await DriveBackupCoordinator.instance.refresh();
    await tester.pump();
    final unhideBtn = find.byKey(const Key('unhide_post_p_hidden'));
    expect(unhideBtn, findsOneWidget);

    await tester.ensureVisible(unhideBtn);
    await tester.pump();
    await tester.tap(unhideBtn);
    for (var i = 0; i < 12; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pump(const Duration(milliseconds: 50));
      if (restoreRequests.isNotEmpty) break;
    }

    final row = await tester.runAsync(() => db!.getByPostId('p_hidden', platform: 'xhs'));
    expect(row!.isDeleted, isTrue);
    expect(row.files.single.status, FileStatus.deleted);
    expect(restoreRequests.single, containsPair('postId', 'p_hidden'));
    expect(restoreRequests.single, containsPair('itemIndex', 1));

    // Simulate a post already unhidden by build134.
    await tester.runAsync(() => db!.unhideRestoredRecord(row.id!, isLocalPresent: (_) => false));
    for (var i = 0; i < 12; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pump(const Duration(milliseconds: 50));
      if (find.byKey(const Key('unhide_post_p_hidden')).evaluate().isEmpty) break;
    }
    await tester.ensureVisible(find.text('Hidden Post'));
    await tester.pump();
    await tester.tap(find.text('Hidden Post'));
    await tester.pumpAndSettle();
    expect(find.byType(GalleryBrowserPage), findsOneWidget);
    expect(find.byKey(const Key('cloud_only_download_pill')), findsOneWidget);
  });

  test('unhide a deleted post using the DONE upload asset ID', () async {
    SharedPreferences.setMockInitialValues({});
    final db = await HistoryDb.instance(dbPath: ':memory:');
    final backup = DriveBackupCoordinator.instance;
    const channel = MethodChannel('easysave/drive');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method != 'snapshot') return <String, Object?>{};
      return [
        {
          'assetId': 'xhs:p_done#1:main',
          'platform': 'xhs',
          'postId': 'p_done',
          'state': 'done',
          'driveFileId': 'df_done',
        },
      ];
    });
    addTearDown(() async {
      messenger.setMockMethodCallHandler(channel, (call) async =>
          call.method == 'snapshot' ? <Object?>[] : <String, Object?>{});
      await backup.refresh();
      messenger.setMockMethodCallHandler(channel, null);
    });
    expect(await backup.refresh(), isTrue);
    await db.upsert(
      HistoryRecord(
        platform: 'xhs',
        postId: 'p_done',
        postUrl: 'https://xhslink.com/p_done',
        title: 'Deleted post',
        fileCount: 0,
        createdAt: DateTime.fromMillisecondsSinceEpoch(1700000000000),
        isDeleted: true,
        files: [
          HistoryFile(
            filename: 'cloud.jpg',
            savedAt: 1700000000000,
            itemIndex: 1,
            isImage: true,
            status: FileStatus.deleted,
          ),
        ],
      ),
    );
    final before = (await db.getAllIncludingDeletedReadOnly())
        .singleWhere((r) => r.postId == 'p_done');
    expect(before.isDeleted, isTrue);
    expect(before.files.single.driveFileId, isNull);
    expect(backup.statusForRecord(before), DriveBackupState.done);
    expect(
      HistoryDb.canRecoverFile(before, before.files.single, localPresent: false),
      isTrue,
    );
    expect(
      await db.unhideRestoredRecord(before.id!, isLocalPresent: (_) => false),
      isTrue,
    );
    final after = (await db.getAllIncludingDeletedReadOnly())
        .singleWhere((r) => r.postId == 'p_done');
    expect(after.isDeleted, isFalse);
    expect(after.files.single.status, FileStatus.cloudOnly);
    expect(after.files.single.driveFileId, 'df_done');
  });

  test('unhide rules: local -> found, cloud-only -> cloudOnly, neither -> refused', () async {
    SharedPreferences.setMockInitialValues({});
    final db = await HistoryDb.instance(dbPath: ':memory:');
    await db.upsert(
      HistoryRecord(
        platform: 'xhs',
        postId: 'p_rules',
        postUrl: 'https://xhslink.com/p_rules',
        title: 'Rules Post',
        fileCount: 0,
        createdAt: DateTime.fromMillisecondsSinceEpoch(1700000000000),
        isDeleted: false,
        files: [
          HistoryFile(
            filename: 'local.jpg',
            savedAt: 1700000000000,
            mediaId: 'm_local',
            itemIndex: 1,
            isImage: true,
            status: FileStatus.deleted,
          ),
          HistoryFile(
            filename: 'cloud.jpg',
            savedAt: 1700000000000,
            itemIndex: 2,
            isImage: true,
            status: FileStatus.deleted,
            driveFileId: 'df_cloud',
          ),
          HistoryFile(
            filename: 'none.jpg',
            savedAt: 1700000000000,
            itemIndex: 3,
            isImage: true,
            status: FileStatus.deleted,
          ),
        ],
      ),
    );
    final rec = (await db.getAllIncludingDeletedReadOnly())
        .firstWhere((r) => r.postId == 'p_rules');

    expect(
      await db.unhideRestoredFile(rec.id!, 1, true, localPresent: true),
      isTrue,
    );
    expect(
      await db.unhideRestoredFile(rec.id!, 2, true, localPresent: false),
      isTrue,
    );
    expect(
      await db.unhideRestoredFile(rec.id!, 3, true, localPresent: false),
      isFalse,
    );

    final after = (await db.getAllIncludingDeletedReadOnly())
        .firstWhere((r) => r.postId == 'p_rules');
    expect(after.files[0].status, FileStatus.found);
    expect(after.files[1].status, FileStatus.cloudOnly);
    expect(after.files[2].status, FileStatus.deleted);
  });

  testWidgets('HistoryPage show-deleted works for both active post with deleted files and soft-deleted post', (tester) async {
    SharedPreferences.setMockInitialValues({});
    const bubbleChannel = MethodChannel('easysave/bubble');
    const devLogChannel = MethodChannel('easysave/dev_log');
    const transferChannel = MethodChannel('easysave/transfer');
    const driveChannel = MethodChannel('easysave/drive');
    for (final ch in [bubbleChannel, devLogChannel, transferChannel, driveChannel]) {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(ch, (call) async {
            if (call.method == 'ping') return false;
            if (call.method == 'queryHistoryPending' || call.method == 'snapshot') {
              return <Object?>[];
            }
            return null;
          });
    }
    addTearDown(() {
      for (final ch in [bubbleChannel, devLogChannel, transferChannel, driveChannel]) {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(ch, null);
      }
    });

    await tester.runAsync(() async {
      final d = await HistoryDb.instance(dbPath: ':memory:');
      HistoryDb.setInstanceForTesting(d);
      // 1) Active post containing 1 found + 1 deleted (cloud) + 1 deleted (unrecoverable).
      await d.upsert(
        HistoryRecord(
          platform: 'xhs',
          postId: 'p_mixed',
          postUrl: 'https://xhslink.com/p_mixed',
          title: 'Mixed Post',
          fileCount: 1,
          createdAt: DateTime.fromMillisecondsSinceEpoch(1700000002000),
          isDeleted: false,
          files: [
            HistoryFile(
              filename: 'm1.jpg',
              savedAt: 1700000002000,
              mediaId: 'gal_m1',
              itemIndex: 1,
              isImage: true,
              status: FileStatus.found,
            ),
            HistoryFile(
              filename: 'm2.jpg',
              savedAt: 1700000002000,
              itemIndex: 2,
              isImage: true,
              status: FileStatus.deleted,
              driveFileId: 'df_m2',
            ),
            HistoryFile(
              filename: 'm3.jpg',
              savedAt: 1700000002000,
              itemIndex: 3,
              isImage: true,
              status: FileStatus.deleted,
            ),
          ],
        ),
      );
      // 2) Soft-deleted post (isDeleted = 1) with cloud-backed file.
      await d.upsert(
        HistoryRecord(
          platform: 'xhs',
          postId: 'p_soft_del',
          postUrl: 'https://xhslink.com/p_soft_del',
          title: 'Soft Deleted Post',
          fileCount: 0,
          createdAt: DateTime.fromMillisecondsSinceEpoch(1700000001000),
          isDeleted: true,
          files: [
            HistoryFile(
              filename: 'sd1.jpg',
              savedAt: 1700000001000,
              itemIndex: 1,
              isImage: true,
              status: FileStatus.deleted,
              driveFileId: 'df_sd1',
            ),
          ],
        ),
      );
      for (final (postId, title, deleted) in [
        ('p_empty_active', 'Empty Active Post', false),
        ('p_empty_deleted', 'Empty Deleted Post', true),
      ]) {
        await d.upsert(
          HistoryRecord(
            platform: 'xhs',
            postId: postId,
            postUrl: 'https://xhslink.com/$postId',
            title: title,
            fileCount: 0,
            createdAt: DateTime.fromMillisecondsSinceEpoch(1700000003000),
            isDeleted: deleted,
          ),
        );
      }
    });

    await tester.binding.setSurfaceSize(const Size(412, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final redownloadLinks = <String>[];
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: HistoryPage(
        onRedownloadPost: redownloadLinks.add,
      )),
    ));
    await pumpUntilUi(
      tester,
      description: 'active Mixed Post card after loading history',
      ready: () => find.text('Mixed Post').evaluate().isNotEmpty,
    );

    // Switch OFF: active post visible, deleted post hidden, no deleted-files badge.
    expect(find.text('Mixed Post'), findsOneWidget);
    expect(find.text('Soft Deleted Post'), findsNothing);
    expect(find.byKey(const Key('deleted_files_badge_p_mixed')), findsNothing);
    await tester.tap(find.text('Empty Active Post'));
    await tester.pumpAndSettle();
    expect(find.text('未找到可查看的媒体文件'), findsOneWidget);
    expect(redownloadLinks, isEmpty);
    await tester.tap(find.widgetWithText(SnackBarAction, '重新下载'));
    await tester.pumpAndSettle();
    expect(redownloadLinks, ['https://xhslink.com/p_empty_active']);

    // Toggle "显示已删除" ON.
    await tester.tap(find.byKey(const ValueKey('backup-status-filter')));
    await tester.pumpAndSettle();
    final deletedOption = find.byKey(const ValueKey('toggle_show_deleted'));
    final checkbox = find.descendant(
      of: deletedOption,
      matching: find.byType(Checkbox),
    );
    final uncheckedSize = tester.getSize(deletedOption);
    expect(tester.widget<Checkbox>(checkbox).value, isFalse);
    final otherOption = find.ancestor(
      of: find.text('全部（当前）'),
      matching: find.byType(PopupMenuItem<Object>),
    );
    expect(uncheckedSize.height, tester.getSize(otherOption).height);
    await tester.tap(deletedOption);
    await pumpUntilUi(
      tester,
      description: 'soft-deleted card after enabling the filter',
      ready: () => find.text('Soft Deleted Post').evaluate().isNotEmpty,
      frameDuration: const Duration(milliseconds: 16),
    );

    // Switch ON: both posts visible, mixed post shows "含 2 个已删除", soft-deleted post has "找回".
    expect(find.text('Soft Deleted Post'), findsOneWidget);
    expect(find.byKey(const Key('deleted_files_badge_p_mixed')), findsOneWidget);
    expect(find.text('含 2 个已删除'), findsOneWidget);
    expect(find.byKey(const Key('unhide_post_p_soft_del')), findsOneWidget);
    await tester.tap(find.text('Empty Deleted Post'));
    await tester.pumpAndSettle();
    expect(find.text('未找到可查看的媒体文件'), findsOneWidget);
    await tester.tap(find.widgetWithText(SnackBarAction, '重新下载'));
    await tester.pumpAndSettle();
    expect(redownloadLinks.last, 'https://xhslink.com/p_empty_deleted');

    // Switch to "全部" view: deleted media items appear with 找回 / 无法找回.
    await tester.tap(find.text('全部'));
    await pumpUntilUi(
      tester,
      description: 'both deleted-media actions after changing views',
      ready: () =>
          find.byKey(const Key('unhide_media_p_mixed_2')).evaluate().isNotEmpty &&
          find.byKey(const Key('unhide_media_p_mixed_3')).evaluate().isNotEmpty,
    );
    expect(find.byKey(const Key('unhide_media_p_mixed_2')), findsOneWidget);
    expect(find.byKey(const Key('unhide_media_p_mixed_3')), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('backup-status-filter')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('仅在云端').last);
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('unhide_media_p_mixed_2')), findsOneWidget);
    expect(find.byKey(const Key('unhide_media_p_mixed_3')), findsNothing);

    // Toggle "显示已删除" OFF again: deleted media disappear from "全部".
    final history = tester.state<HistoryPageState>(find.byType(HistoryPage));
    await tester.tap(find.byKey(const ValueKey('backup-status-filter')));
    await tester.pumpAndSettle();
    expect(tester.widget<Checkbox>(checkbox).value, isTrue);
    expect(tester.getSize(deletedOption), uncheckedSize);
    await tester.tap(deletedOption);
    await pumpUntilUi(
      tester,
      description: 'deleted-media actions disappear and history refresh completes',
      ready: () =>
          find.byKey(const Key('unhide_media_p_mixed_2')).evaluate().isEmpty &&
          find.byKey(const Key('unhide_media_p_mixed_3')).evaluate().isEmpty &&
          // The filter hides the actions before the database read finishes.
          !history.recordsForTesting.any((record) => record.isDeleted),
      frameDuration: const Duration(milliseconds: 16),
    );
    expect(find.byKey(const Key('unhide_media_p_mixed_2')), findsNothing);
    expect(find.byKey(const Key('unhide_media_p_mixed_3')), findsNothing);
  });
}
