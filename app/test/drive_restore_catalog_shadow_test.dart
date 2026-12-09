import 'dart:convert';
import 'dart:io';

import 'package:easysave/core/dev_log.dart';
import 'package:easysave/metadata/metadata_service.dart';
import 'package:easysave/pages/mine_page.dart';
import 'package:easysave/services/auth.dart';
import 'package:easysave/services/drive_restore_catalog_service.dart';
import 'package:easysave/services/drive_restore_dry_run.dart';
import 'package:easysave/services/history_db.dart';
import 'package:easysave/services/settings.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

String _makePostJson({
  required String platform,
  required String postId,
  String? title,
  String? author,
  String? sourceUrl,
  String? aiLabel,
  String? aiLabelSource,
  int downloadedAt = 1700000000000,
  bool localDeleted = false,
  required List<Map<String, Object?>> files,
}) {
  return jsonEncode({
    'schema': 1,
    'platform': platform,
    'postId': postId,
    if (sourceUrl != null) 'sourceUrl': sourceUrl,
    if (title != null) 'title': title,
    if (author != null) 'author': {'name': author},
    'downloadedAt': downloadedAt,
    if (aiLabel != null) 'aiLabel': aiLabel,
    if (aiLabelSource != null) 'aiLabelSource': aiLabelSource,
    if (localDeleted) 'localDeleted': true,
    'files': files,
  });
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
    HistoryDb.resetInstanceForTesting();
    DevLog.resetRecentForTesting();
  });

  test('empty DB restore creates cloudOnly files, itemsJson, and metadata', () async {
    final posts = [
      RestoreCloudPost.tryParse(
        driveFileId: 'df_post_1',
        rawJson: _makePostJson(
          platform: 'xhs',
          postId: 'p_empty_1',
          title: 'Cloud Title',
          author: 'Alice',
          sourceUrl: 'https://xhslink.com/p_empty_1',
          aiLabel: '疑似AI生成',
          aiLabelSource: 'platform',
          files: [
            {
              'itemIndex': 1,
              'role': 'main',
              'assetId': 'xhs:p_empty_1#1:main',
              'driveFileId': 'df_img_1',
              'fileName': 'p1_1.jpg',
              'mime': 'image/jpeg',
              'size': 2048,
              'md5': 'md5_1',
            },
            {
              'itemIndex': 1,
              'role': 'live_video',
              'assetId': 'xhs:p_empty_1#1:live_video',
              'driveFileId': 'df_vid_1',
              'fileName': 'p1_1.mp4',
              'mime': 'video/mp4',
              'size': 4096,
              'md5': 'md5_2',
            },
          ],
        ),
      )!,
    ];

    final media = const [
      DryRunCloudMedia(
        assetId: 'xhs:p_empty_1#1:main',
        fileId: 'df_img_1',
        size: 2048,
        md5Checksum: 'md5_1',
        platform: 'xhs',
        postId: 'p_empty_1',
        itemIndex: 1,
        role: 'main',
      ),
      DryRunCloudMedia(
        assetId: 'xhs:p_empty_1#1:live_video',
        fileId: 'df_vid_1',
        size: 4096,
        md5Checksum: 'md5_2',
        platform: 'xhs',
        postId: 'p_empty_1',
        itemIndex: 1,
        role: 'live_video',
      ),
    ];

    final merged = await DriveRestoreCatalogService.buildMergedRecords(
      cloudPosts: posts,
      cloudMedia: media,
      realRecords: const [],
      galleryAssets: const [],
    );

    expect(merged, hasLength(1));
    final rec = merged.single;
    expect(rec.postId, 'p_empty_1');
    expect(rec.title, 'Cloud Title');
    expect(rec.authorName, 'Alice');
    expect(rec.postUrl, 'https://xhslink.com/p_empty_1');
    expect(rec.aiLabel, '疑似AI生成');
    expect(rec.isDeleted, isFalse);
    expect(rec.files, hasLength(2));
    expect(rec.files.every((f) => f.status == FileStatus.cloudOnly), isTrue);
    expect(rec.itemsJson, contains('"type":"live"'));
  });

  test('merges with existing DB (Decision 3), keeps local deleted & local-only posts', () async {
    final realRecords = [
      HistoryRecord(
        id: 1,
        platform: 'xhs',
        postId: 'p_merge',
        postUrl: '',
        title: null,
        authorName: 'LocalAuthor',
        fileCount: 1,
        createdAt: DateTime.fromMillisecondsSinceEpoch(1700000005000),
        files: [
          HistoryFile(
            filename: 'm1.jpg',
            savedAt: 1700000005000,
            mediaId: 'gal_1',
            itemIndex: 1,
            isImage: true,
            status: FileStatus.found,
          ),
          HistoryFile(
            filename: 'm2.jpg',
            savedAt: 1700000005000,
            itemIndex: 2,
            isImage: true,
            status: FileStatus.notFound,
          ),
        ],
      ),
      HistoryRecord(
        id: 2,
        platform: 'xhs',
        postId: 'p_local_deleted',
        postUrl: 'https://example.com/del',
        fileCount: 0,
        createdAt: DateTime.fromMillisecondsSinceEpoch(1700000000000),
        files: const [],
        isDeleted: true,
      ),
      HistoryRecord(
        id: 3,
        platform: 'instagram',
        postId: 'p_local_only',
        postUrl: 'https://instagram.com/p/local_only',
        fileCount: 1,
        createdAt: DateTime.fromMillisecondsSinceEpoch(1700000000000),
        files: [
          HistoryFile(
            filename: 'ig.jpg',
            savedAt: 1700000000000,
            mediaId: 'gal_ig',
            itemIndex: 1,
            isImage: true,
            status: FileStatus.found,
          ),
        ],
      ),
    ];

    final cloudPosts = [
      RestoreCloudPost.tryParse(
        driveFileId: 'df_p_merge',
        rawJson: _makePostJson(
          platform: 'xhs',
          postId: 'p_merge',
          title: 'Filled Cloud Title',
          sourceUrl: 'https://xhslink.com/p_merge',
          downloadedAt: 1700000001000,
          files: [
            {
              'itemIndex': 1,
              'role': 'main',
              'assetId': 'xhs:p_merge#1:main',
              'driveFileId': 'df_m1',
              'fileName': 'm1.jpg',
              'mime': 'image/jpeg',
              'size': 1000,
              'md5': 'md5_m1',
            },
            {
              'itemIndex': 2,
              'role': 'main',
              'assetId': 'xhs:p_merge#2:main',
              'driveFileId': 'df_m2',
              'fileName': 'm2.jpg',
              'mime': 'image/jpeg',
              'size': 2000,
              'md5': 'md5_m2',
            },
          ],
        ),
      )!,
      RestoreCloudPost.tryParse(
        driveFileId: 'df_p_del',
        rawJson: _makePostJson(
          platform: 'xhs',
          postId: 'p_local_deleted',
          localDeleted: false,
          files: [
            {
              'itemIndex': 1,
              'role': 'main',
              'assetId': 'xhs:p_local_deleted#1:main',
              'driveFileId': 'df_del_1',
              'fileName': 'del1.jpg',
              'mime': 'image/jpeg',
              'size': 500,
            },
          ],
        ),
      )!,
    ];

    final merged = await DriveRestoreCatalogService.buildMergedRecords(
      cloudPosts: cloudPosts,
      cloudMedia: const [
        DryRunCloudMedia(
          assetId: 'xhs:p_merge#1:main',
          fileId: 'df_m1',
          size: 1000,
          md5Checksum: 'md5_m1',
          platform: 'xhs',
          postId: 'p_merge',
          itemIndex: 1,
          role: 'main',
        ),
        DryRunCloudMedia(
          assetId: 'xhs:p_merge#2:main',
          fileId: 'df_m2',
          size: 2000,
          md5Checksum: 'md5_m2',
          platform: 'xhs',
          postId: 'p_merge',
          itemIndex: 2,
          role: 'main',
        ),
      ],
      realRecords: realRecords,
      galleryAssets: const [
        DryRunGalleryAsset(
          id: 'gal_1',
          title: 'm1.jpg',
          size: 1000,
          isVideo: false,
        ),
      ],
    );

    expect(merged, hasLength(3));
    final mergedPost = merged.firstWhere((r) => r.postId == 'p_merge');
    expect(mergedPost.title, 'Filled Cloud Title');
    expect(mergedPost.authorName, 'LocalAuthor');
    expect(mergedPost.postUrl, 'https://xhslink.com/p_merge');
    expect(mergedPost.createdAt.millisecondsSinceEpoch, 1700000001000);
    expect(mergedPost.files[0].status, FileStatus.found);
    expect(mergedPost.files[0].driveFileId, 'df_m1');
    expect(mergedPost.files[1].status, FileStatus.cloudOnly);
    expect(mergedPost.files[1].driveFileId, 'df_m2');

    // Local deleted stays deleted.
    final delPost = merged.firstWhere((r) => r.postId == 'p_local_deleted');
    expect(delPost.isDeleted, isTrue);

    // Local-only post is preserved.
    expect(merged.any((r) => r.postId == 'p_local_only'), isTrue);
  });

  test('handles post-level and file-level localDeleted and L2/L3 gallery matching', () async {
    final cloudPosts = [
      RestoreCloudPost.tryParse(
        driveFileId: 'df_p_post_del',
        rawJson: _makePostJson(
          platform: 'xhs',
          postId: 'p_post_del',
          localDeleted: true,
          files: [
            {
              'itemIndex': 1,
              'role': 'main',
              'assetId': 'xhs:p_post_del#1:main',
              'driveFileId': 'df_pd1',
              'fileName': 'pd1.jpg',
              'mime': 'image/jpeg',
              'size': 800,
            },
          ],
        ),
      )!,
      RestoreCloudPost.tryParse(
        driveFileId: 'df_p_mixed',
        rawJson: _makePostJson(
          platform: 'xhs',
          postId: 'p_mixed',
          files: [
            // File 1: file-level localDeleted -> FileStatus.deleted
            {
              'itemIndex': 1,
              'role': 'main',
              'assetId': 'xhs:p_mixed#1:main',
              'driveFileId': 'df_f1',
              'fileName': 'f1.jpg',
              'mime': 'image/jpeg',
              'size': 1111,
              'md5': 'md5_f1',
              'localDeleted': true,
            },
            // File 2: matched via L2 provenance -> FileStatus.found
            {
              'itemIndex': 2,
              'role': 'main',
              'assetId': 'xhs:p_mixed#2:main',
              'driveFileId': 'df_f2',
              'fileName': 'f2.jpg',
              'mime': 'image/jpeg',
              'size': 2222,
            },
            // File 3: matched via L3 size + md5 -> FileStatus.found
            {
              'itemIndex': 3,
              'role': 'main',
              'assetId': 'xhs:p_mixed#3:main',
              'driveFileId': 'df_f3',
              'fileName': 'f3.mp4',
              'mime': 'video/mp4',
              'size': 3333,
              'md5': 'md5_f3',
            },
          ],
        ),
      )!,
    ];

    final merged = await DriveRestoreCatalogService.buildMergedRecords(
      cloudPosts: cloudPosts,
      cloudMedia: const [],
      realRecords: const [],
      galleryAssets: const [
        DryRunGalleryAsset(
          id: 'gal_l2',
          title: 'f2.jpg',
          size: 2222,
          isVideo: false,
        ),
        DryRunGalleryAsset(
          id: 'gal_l3',
          title: 'renamed_video.mp4',
          size: 3333,
          isVideo: true,
        ),
      ],
      readProvenance: (ga) async {
        if (ga.id == 'gal_l2') {
          return XmpProvenance(
            schema: '0.1',
            assetId: 'uuid-l2',
            platform: 'xiaohongshu',
            sourceId: 'p_mixed',
            itemIndex: 2,
            capturedAt: DateTime.utc(2026, 12, 1),
            capturedBy: 'EasySave/1.15.0',
            metadataDate: DateTime.utc(2026, 12, 1),
          );
        }
        return null;
      },
      readMd5: (ga) async => ga.id == 'gal_l3' ? 'md5_f3' : null,
    );

    final postDel = merged.firstWhere((r) => r.postId == 'p_post_del');
    expect(postDel.isDeleted, isTrue);

    final mixed = merged.firstWhere((r) => r.postId == 'p_mixed');
    expect(mixed.isDeleted, isFalse);
    expect(mixed.files[0].status, FileStatus.deleted);
    expect(mixed.files[0].driveFileId, 'df_f1');
    expect(mixed.files[1].status, FileStatus.found);
    expect(mixed.files[1].mediaId, 'gal_l2');
    expect(mixed.files[2].status, FileStatus.found);
    expect(mixed.files[2].mediaId, 'gal_l3');
  });

  test('restoreToShadow writes ONLY shadow DB and leaves real DB file untouched', () async {
    final tempDir = await Directory.systemTemp.createTemp('shadow_restore_test_');
    addTearDown(() async {
      try {
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      } catch (_) {}
    });

    final realDbPath = '${tempDir.path}/easysave_history.db';
    final shadowDbPath = '${tempDir.path}/${DriveRestoreCatalogService.shadowDbFileName}';

    // Seed real DB on disk.
    final realDb = await HistoryDb.instance(dbPath: realDbPath);
    HistoryDb.setInstanceForTesting(realDb);
    await realDb.upsert(
      HistoryRecord(
        platform: 'xhs',
        postId: 'p_real_1',
        postUrl: 'https://xhslink.com/p_real_1',
        fileCount: 0,
        createdAt: DateTime.fromMillisecondsSinceEpoch(1700000000000),
        files: [
          HistoryFile(
            filename: 'r1.jpg',
            savedAt: 1700000000000,
            mediaId: 'm_missing_from_album',
            itemIndex: 1,
            isImage: true,
            status: FileStatus.found,
          ),
        ],
      ),
    );

    // Guard check: default/real DB instance must refuse replaceAllForShadow.
    await expectLater(
      () => HistoryDb.instance().then((db) => db.replaceAllForShadow(const [])),
      throwsStateError,
    );
    // Guard check: restoreToShadow must refuse non-shadow DB path.
    await expectLater(
      () => DriveRestoreCatalogService.restoreToShadow(shadowDbPath: realDbPath),
      throwsArgumentError,
    );

    final realFile = File(realDbPath);
    final beforeBytes = realFile.readAsBytesSync();
    final beforeMtime = realFile.lastModifiedSync();

    DriveRestoreCatalogService.snapshotFetcherForTesting = () async => {
      'postJsons': [
        {
          'driveFileId': 'df_p_real_1',
          'postKey': 'xhs:p_real_1',
          'json': _makePostJson(
            platform: 'xhs',
            postId: 'p_real_1',
            title: 'Restored Title',
            files: [
              {
                'itemIndex': 1,
                'role': 'main',
                'assetId': 'xhs:p_real_1#1:main',
                'driveFileId': 'df_r1',
                'fileName': 'r1.jpg',
                'mime': 'image/jpeg',
                'size': 1024,
              },
            ],
          ),
        },
      ],
      'mediaFiles': [
        {
          'assetId': 'xhs:p_real_1#1:main',
          'fileId': 'df_r1',
          'size': 1024,
          'platform': 'xhs',
          'postId': 'p_real_1',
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

    final report = await DriveRestoreCatalogService.restoreToShadow(
      shadowDbPath: shadowDbPath,
    );

    // Real DB file bytes & mtime are completely unchanged.
    expect(realFile.readAsBytesSync(), beforeBytes);
    expect(realFile.lastModifiedSync(), beforeMtime);

    // Diff report reflects status_diff (found -> cloudOnly) & meta_diff (title).
    expect(report.shadowPosts, 1);
    expect(report.shadowFiles, 1);
    expect(report.addedCount, 0);
    expect(report.missingCount, 0);
    expect(report.statusDiffCount, 1);
    expect(report.statusDiffDetails.single.realState, 'found');
    expect(report.statusDiffDetails.single.shadowState, 'cloudOnly');
    expect(report.metaDiffCount, 1);
    expect(
      DevLog.recentLines(50).any((l) => l.contains('[DRIVE] restore_shadow ')),
      isTrue,
    );
  });

  testWidgets('Developer Options shows shadow restore button and diff report', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final settings = AppSettings()..developerOptionsVisible = true;
    await settings.save();
    PackageInfo.setMockInitialValues(
      appName: 'EasySave',
      packageName: 'com.joopererer.easysave',
      version: '1.15.0-dev',
      buildNumber: '123',
      buildSignature: '',
    );
    const bubbleChannel = MethodChannel('easysave/bubble');
    const devLogChannel = MethodChannel('easysave/dev_log');
    const mediaChannel = MethodChannel('easysave/media');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(bubbleChannel, (_) async => false);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(devLogChannel, (_) async => null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(mediaChannel, (call) async {
          if (call.method == 'getPermissionState') return 'granted';
          return null;
        });
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(bubbleChannel, null);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(devLogChannel, null);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(mediaChannel, null);
    });

    DriveRestoreCatalogService.realRecordsLoaderForTesting = () async =>
        const [];
    DriveRestoreCatalogService.shadowWriterForTesting = (path, merged) async =>
        merged;
    DriveRestoreCatalogService.snapshotFetcherForTesting = () async => {
      'postJsons': [
        {
          'driveFileId': 'df_p1',
          'postKey': 'xhs:p_ui',
          'json': _makePostJson(
            platform: 'xhs',
            postId: 'p_ui',
            files: [
              {
                'itemIndex': 1,
                'role': 'main',
                'assetId': 'xhs:p_ui#1:main',
                'driveFileId': 'df_ui_1',
                'fileName': 'ui1.jpg',
                'mime': 'image/jpeg',
                'size': 512,
              },
            ],
          ),
        },
      ],
      'mediaFiles': [
        {
          'assetId': 'xhs:p_ui#1:main',
          'fileId': 'df_ui_1',
          'size': 512,
          'platform': 'xhs',
          'postId': 'p_ui',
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

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: MinePage(
            xhsSessionProbe: ({String entry = 'test'}) async =>
                SessionStatus.invalid,
          ),
        ),
      ),
    );
    for (var i = 0; i < 15; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }

    final button = find.byKey(const Key('restore_shadow_button'));
    await tester.scrollUntilVisible(button, 300);
    await tester.pump();
    await tester.tap(button);
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }

    expect(find.byKey(const Key('restore_shadow_stats')), findsOneWidget);
    expect(
      find.textContaining('restore_shadow posts=1 active=1 deleted=0 files=1'),
      findsOneWidget,
    );
  });

  test('missing file in existing local post becomes deleted (absent -> deleted) and diff includes role', () async {
    // Local post exists with only item #1, while cloud JSON has #1 + #5 (live main & live_video)
    // without localDeleted flags (e.g. pre-build111 single-item delete).
    final realRecords = [
      HistoryRecord(
        id: 1,
        platform: 'xhs',
        postId: 'p_live_del',
        postUrl: 'https://xhslink.com/p_live_del',
        fileCount: 1,
        createdAt: DateTime.fromMillisecondsSinceEpoch(1700000000000),
        files: [
          HistoryFile(
            filename: 'item1.jpg',
            savedAt: 1700000000000,
            mediaId: 'gal_1',
            itemIndex: 1,
            isImage: true,
            status: FileStatus.found,
          ),
        ],
      ),
    ];

    final cloudPosts = [
      RestoreCloudPost.tryParse(
        driveFileId: 'df_p_live_del',
        rawJson: _makePostJson(
          platform: 'xhs',
          postId: 'p_live_del',
          files: [
            {
              'itemIndex': 1,
              'role': 'main',
              'assetId': 'xhs:p_live_del#1:main',
              'driveFileId': 'df_1',
              'fileName': 'item1.jpg',
              'mime': 'image/jpeg',
              'size': 1000,
            },
            {
              'itemIndex': 5,
              'role': 'main',
              'assetId': 'xhs:p_live_del#5:main',
              'driveFileId': 'df_5_main',
              'fileName': 'item5.jpg',
              'mime': 'image/jpeg',
              'size': 2000,
            },
            {
              'itemIndex': 5,
              'role': 'live_video',
              'assetId': 'xhs:p_live_del#5:live_video',
              'driveFileId': 'df_5_vid',
              'fileName': 'item5.mp4',
              'mime': 'video/mp4',
              'size': 3000,
            },
          ],
        ),
      )!,
    ];

    final merged = await DriveRestoreCatalogService.buildMergedRecords(
      cloudPosts: cloudPosts,
      cloudMedia: const [
        DryRunCloudMedia(
          assetId: 'xhs:p_live_del#5:main',
          fileId: 'df_5_main',
          size: 2000,
          platform: 'xhs',
          postId: 'p_live_del',
          itemIndex: 5,
          role: 'main',
        ),
        DryRunCloudMedia(
          assetId: 'xhs:p_live_del#5:live_video',
          fileId: 'df_5_vid',
          size: 3000,
          platform: 'xhs',
          postId: 'p_live_del',
          itemIndex: 5,
          role: 'live_video',
        ),
      ],
      realRecords: realRecords,
      galleryAssets: const [
        DryRunGalleryAsset(
          id: 'gal_1',
          title: 'item1.jpg',
          size: 1000,
          isVideo: false,
        ),
      ],
    );

    final rec = merged.single;
    expect(rec.files, hasLength(3));
    expect(rec.files[1].itemIndex, 5);
    expect(rec.files[1].isImage, isTrue);
    expect(rec.files[1].status, FileStatus.deleted);
    expect(rec.files[2].itemIndex, 5);
    expect(rec.files[2].isImage, isFalse);
    expect(rec.files[2].status, FileStatus.deleted);

    final report = DriveRestoreCatalogService.computeDiffReport(
      realRecords: realRecords,
      shadowRecords: merged,
      elapsedMs: 10,
    );
    expect(report.addedCount, 2);
    expect(report.shadowActivePosts, 1);
    expect(report.shadowDeletedPosts, 0);
    final lines = report.addedDetails.map((d) => d.toDisplayLine()).toList();
    expect(lines[0], contains('#5 (main): absent → deleted'));
    expect(lines[1], contains('#5 (live_video): absent → deleted'));
  });
}
