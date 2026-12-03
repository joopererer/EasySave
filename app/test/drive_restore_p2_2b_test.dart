import 'dart:convert';
import 'dart:io';

import 'package:easysave/core/dev_log.dart';
import 'package:easysave/pages/cloud_restore_page.dart';
import 'package:easysave/pages/history_page.dart';
import 'package:easysave/services/drive_restore_catalog_service.dart';
import 'package:easysave/services/drive_restore_dry_run.dart';
import 'package:easysave/services/drive_upload_service.dart';
import 'package:easysave/services/history_db.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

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
  int applyCalls = 0;

  @override
  Future<RestorePlan> preparePlan({
    void Function(CatalogSyncProgress progress)? onProgress,
  }) async {
    onProgress?.call(const CatalogSyncProgress(stage: 'listing'));
    onProgress?.call(
      const CatalogSyncProgress(stage: 'fetching_json', completed: 1, total: 1),
    );
    return plan;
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
      filesDeletedHidden: 1,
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
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('restore_ready_view')), findsOneWidget);
    expect(find.text('显示已删除的帖子（1 条）'), findsOneWidget);

    await tester.tap(find.byKey(const Key('restore_show_deleted_switch')));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('restore_confirm_button')));
    await tester.pumpAndSettle();

    expect(gateway.applyCalls, 1);
    expect(find.byKey(const Key('restore_done_view')), findsOneWidget);
    expect(find.text('目录恢复完成'), findsOneWidget);
  });

  testWidgets('HistoryPage show-deleted toggle unhides post to cloudOnly and tapping cloudOnly shows prompt', (tester) async {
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
    final unhideBtn = find.byKey(const Key('unhide_post_p_hidden'));
    expect(unhideBtn, findsOneWidget);

    await tester.ensureVisible(unhideBtn);
    await tester.pump();
    await tester.tap(unhideBtn);
    for (var i = 0; i < 12; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pump(const Duration(milliseconds: 50));
      final rows = await tester.runAsync(() => db!.getAllIncludingDeletedReadOnly());
      if (rows != null && rows.isNotEmpty && !rows.single.isDeleted) break;
    }

    final rows = await tester.runAsync(() => db!.getAllIncludingDeletedReadOnly());
    expect(rows!.single.isDeleted, isFalse);
    expect(rows.single.files.single.status, FileStatus.cloudOnly);

    // Tapping the cloudOnly card shows "下载回手机的功能即将推出".
    await tester.ensureVisible(find.text('Hidden Post'));
    await tester.pump();
    await tester.tap(find.text('Hidden Post'));
    await tester.pump();
    expect(find.text('下载回手机的功能即将推出'), findsOneWidget);
  });
}
