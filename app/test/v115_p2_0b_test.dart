import 'dart:convert';
import 'dart:io';

import 'package:easysave/pages/history_page.dart';
import 'package:easysave/services/backup/backup_model.dart';
import 'package:easysave/services/backup/backup_service.dart';
import 'package:easysave/services/badge_style.dart';
import 'package:easysave/services/download_manager.dart';
import 'package:easysave/services/drive_backup_state.dart';
import 'package:easysave/services/drive_upload_service.dart';
import 'package:easysave/services/gallery_locator_service.dart';
import 'package:easysave/services/history_db.dart';
import 'package:easysave/services/history_scroll_memory.dart';
import 'package:easysave/widgets/backup_badge_painter.dart';
import 'package:easysave/widgets/drive_backup_badge.dart';
import 'package:easysave/widgets/history_cards.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'support/pump_until_ui.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const mediaChannel = MethodChannel('easysave/media');
  const transferChannel = MethodChannel('easysave/transfer');
  const transferEventChannel = MethodChannel('easysave/transfer/events');
  const driveChannel = MethodChannel('easysave/drive');
  const driveEventChannel = MethodChannel('easysave/drive/events');
  const hostChannel = MethodChannel('easysave/host');
  const devLogChannel = MethodChannel('easysave/dev_log');
  const pathProviderChannel = MethodChannel('plugins.flutter.io/path_provider');
  const photoManagerChannel = MethodChannel('com.fluttercandies/photo_manager');

  late Directory tempDir;
  var driveSnapshotPayload = <Map<String, Object?>>[];

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    tempDir = await Directory.systemTemp.createTemp('v115_p2_0b_');
    PackageInfo.setMockInitialValues(
      appName: 'EasySave',
      packageName: 'com.james.easysave',
      version: '1.15.0',
      buildNumber: '120',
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
    driveSnapshotPayload = [];
    HistoryDb.resetInstanceForTesting();
    GalleryLocatorService.instance.resetForTesting();
    DownloadManager.instance.clearBatchesForTesting();
    DownloadManager.instance.resetInitForTesting();
    DownloadManager.instance.downloaderStartForTesting = () async {};
    DownloadManager.instance.allRecordsForTesting = (_) async => const [];

    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(devLogChannel, (_) async => null);
    messenger.setMockMethodCallHandler(
      pathProviderChannel,
      (_) async => tempDir.path,
    );
    messenger.setMockMethodCallHandler(photoManagerChannel, (call) async {
      if (call.method == 'getPermissionState' ||
          call.method == 'requestPermissionExtend') {
        return 0;
      }
      return null;
    });
    messenger.setMockMethodCallHandler(mediaChannel, (call) async {
      if (call.method == 'checkMediaPresent') {
        return <String, Object?>{'present': true};
      }
      return null;
    });
    messenger.setMockMethodCallHandler(transferChannel, (call) async {
      if (call.method == 'queryHistoryPending' ||
          call.method == 'queryBatchSnapshot' ||
          call.method == 'snapshot') {
        return <Object?>[];
      }
      return null;
    });
    messenger.setMockMethodCallHandler(transferEventChannel, (_) async => null);
    messenger.setMockMethodCallHandler(driveChannel, (call) async {
      if (call.method == 'snapshot') return driveSnapshotPayload;
      if (call.method == 'getQueueStatus') {
        return <String, Object?>{'pausedReason': null, 'wifiOnly': true};
      }
      if (call.method == 'listPostStates') return <String, Object?>{};
      if (call.method == 'getSummary') return <String, Object?>{};
      return null;
    });
    messenger.setMockMethodCallHandler(driveEventChannel, (_) async => null);
    messenger.setMockMethodCallHandler(hostChannel, (_) async => null);
    messenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (_) async => null,
    );
  });

  tearDown(() async {
    DownloadManager.instance.downloaderStartForTesting = null;
    DownloadManager.instance.allRecordsForTesting = null;
    DownloadManager.instance.resetInitForTesting();
    DownloadManager.instance.clearBatchesForTesting();
    GalleryLocatorService.instance.resetForTesting();
    HistoryDb.resetInstanceForTesting();
  });

  group('Catalog model, v9 migration, and backup compatibility', () {
    test('FileStatus.cloudOnly, driveFileId, and mimeType round-trip via SQLite v9', () async {
      final dbPath = '${tempDir.path}/cloud_only_v9.db';
      final db = await HistoryDb.instance(dbPath: dbPath);
      HistoryDb.setInstanceForTesting(db);

      final cloudFiles = [
        HistoryFile(
          filename: 'post1_1.jpg',
          savedAt: 1700000001000,
          status: FileStatus.cloudOnly,
          itemIndex: 1,
          isImage: true,
          assetId: 'xhs:p1#1:main',
          pairId: 'p1#1',
          size: 123456,
          md5: 'abc123',
          driveFileId: 'drive_img_1',
          mimeType: 'image/jpeg',
          rowVer: 'drive_restore',
        ),
        HistoryFile(
          filename: 'post1_1_live.mp4',
          savedAt: 1700000001000,
          status: FileStatus.cloudOnly,
          itemIndex: 1,
          isImage: false,
          assetId: 'xhs:p1#1:live_video',
          pairId: 'p1#1',
          size: 234567,
          md5: 'def456',
          driveFileId: 'drive_vid_1',
          mimeType: 'video/mp4',
          rowVer: 'drive_restore',
        ),
      ];
      final itemsJson = buildItemsJsonFromFiles(
        cloudFiles,
        metadataByIndex: {
          1: (width: 1080, height: 1440, duration: 2.5, thumbnailUrl: null),
        },
      );
      expect(itemsJson, isNotNull);

      final record = HistoryRecord(
        platform: 'xhs',
        postId: 'p1',
        postUrl: 'https://www.xiaohongshu.com/explore/p1',
        title: 'Cloud Only Post',
        authorName: 'Alice',
        fileCount: 1,
        createdAt: DateTime.utc(2026, 12, 3),
        itemsJson: itemsJson,
        files: cloudFiles,
      );

      expect(record.savedFiles, isEmpty);
      expect(record.missingFiles, isEmpty);
      expect(record.cloudOnlyFiles, hasLength(2));
      expect(record.catalogFiles, hasLength(2));
      expect(record.visibleFiles, hasLength(2));

      await db.upsert(record);
      final loaded = await db.getByPostId('p1', platform: 'xhs');
      expect(loaded, isNotNull);
      expect(loaded!.files, hasLength(2));
      expect(loaded.files[0].status, FileStatus.cloudOnly);
      expect(loaded.files[0].driveFileId, 'drive_img_1');
      expect(loaded.files[0].mimeType, 'image/jpeg');
      expect(loaded.files[1].status, FileStatus.cloudOnly);
      expect(loaded.files[1].driveFileId, 'drive_vid_1');
      expect(loaded.files[1].mimeType, 'video/mp4');

      final post = loaded.toPost();
      expect(post.items, hasLength(1));
      expect(post.items.first.type, 'live');
      expect(post.items.first.width, 1080);
      expect(post.items.first.height, 1440);
    });

    test('HistoryDb migrates v8 database cleanly to v9', () async {
      final dbPath = '${tempDir.path}/migrate_v8_to_v9.db';
      final rawV8 = await openDatabase(
        dbPath,
        version: 8,
        onCreate: (db, _) async {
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
      );
      await rawV8.insert('history_records', {
        'platform': 'xhs',
        'post_id': 'legacy_v8',
        'author_name': 'Legacy',
        'title': 'Legacy Post',
        'post_url': 'https://www.xiaohongshu.com/explore/legacy_v8',
        'file_count': 1,
        'created_at': DateTime.utc(2026, 11, 1).millisecondsSinceEpoch,
        'files_json': jsonEncode([
          {
            'filename': 'legacy_v8_1.jpg',
            'saved_at': 1700000000000,
            'media_id': '9001',
            'status': 'found',
            'item_index': 1,
            'is_image': 1,
          },
        ]),
      });
      await rawV8.close();

      HistoryDb.resetInstanceForTesting();
      final db = await HistoryDb.instance(dbPath: dbPath);
      final migrated = await db.getByPostId('legacy_v8', platform: 'xhs');
      expect(migrated, isNotNull);
      expect(migrated!.files.single.status, FileStatus.found);
      expect(migrated.files.single.driveFileId, isNull);
      HistoryDb.resetInstanceForTesting();
      final verifyRaw = await openDatabase(dbPath, readOnly: true);
      expect(await verifyRaw.getVersion(), greaterThanOrEqualTo(9));
      await verifyRaw.close();
    });

    test('Unknown status in HistoryFile/BackupFile falls back safely and cloudOnly survives backup round-trip', () async {
      final unknownHistory = HistoryFile.fromMap({
        'filename': 'future.jpg',
        'saved_at': 1700000000000,
        'status': 'futureUnknownEnum',
        'item_index': 1,
        'is_image': 1,
      });
      expect(unknownHistory.status, FileStatus.unknown);

      final unknownBackup = BackupFile.fromMap({
        'itemIndex': 1,
        'mediaType': 'image',
        'filename': 'future.jpg',
        'savedAt': '2026-12-03T00:00:00Z',
        'status': 'futureUnknownEnum',
      });
      expect(unknownBackup.status, BackupFileStatus.unknown);

      final db = await HistoryDb.instance(
        dbPath: '${tempDir.path}/backup_roundtrip.db',
      );
      HistoryDb.setInstanceForTesting(db);
      await db.upsert(
        HistoryRecord(
          platform: 'xhs',
          postId: 'bk_cloud_1',
          postUrl: 'https://www.xiaohongshu.com/explore/bk_cloud_1',
          title: 'Cloud Backup Post',
          fileCount: 0,
          createdAt: DateTime.utc(2026, 12, 3),
          files: [
            HistoryFile(
              filename: 'bk_cloud_1_1.jpg',
              savedAt: 1700000000000,
              status: FileStatus.cloudOnly,
              itemIndex: 1,
              isImage: true,
              assetId: 'xhs:bk_cloud_1#1:main',
              driveFileId: 'drv_bk_1',
              mimeType: 'image/jpeg',
            ),
          ],
        ),
      );
      final exportedJson = await BackupService.exportBackup(db: db);
      final decoded = jsonDecode(exportedJson) as Map<String, dynamic>;
      final posts = decoded['posts'] as List;
      expect(posts, hasLength(1));
      final files = (posts.first as Map)['files'] as List;
      expect((files.first as Map)['status'], 'cloudOnly');

      // Import into fresh DB with empty album keeps cloudOnly status.
      GalleryLocatorService.instance.albumReaderForTesting = () async => [];
      final db2 = await HistoryDb.instance(
        dbPath: '${tempDir.path}/backup_import_target.db',
      );
      HistoryDb.setInstanceForTesting(db2);
      await BackupService.importBackup(exportedJson, db: db2);
      final restored = await db2.getByPostId('bk_cloud_1', platform: 'xhs');
      expect(restored, isNotNull);
      expect(restored!.files.single.status, FileStatus.cloudOnly);
    });
  });

  group('DriveBackupBadge & BackupBadgePainter new v1.15 states', () {
    testWidgets('cloudOnly is static hollow cloud outline and restoring spins like uploading', (tester) async {
      BadgeStyleController.set(BadgeStyle.b);
      addTearDown(() => BadgeStyleController.set(BadgeStyle.b));

      expect(DriveBackupBadge.isVisibleState(DriveBackupState.cloudOnly), isTrue);
      expect(DriveBackupBadge.isVisibleState(DriveBackupState.restoring), isTrue);
      expect(DriveBackupBadge.labelFor(DriveBackupState.cloudOnly), '仅在云端');
      expect(
        DriveBackupBadge.labelFor(DriveBackupState.restoring),
        '正在下载回手机',
      );
      expect(
        BackupBadgePainter.kindFor(DriveBackupState.cloudOnly),
        BackupBadgeKind.cloudOnly,
      );
      expect(
        BackupBadgePainter.kindFor(DriveBackupState.restoring),
        BackupBadgeKind.restoring,
      );

      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: Row(
              children: [
                DriveBackupBadge(state: DriveBackupState.cloudOnly),
                DriveBackupBadge(state: DriveBackupState.restoring),
              ],
            ),
          ),
        ),
      );

      final cloudOnlyState = tester.state<DriveBackupBadgeState>(
        find.byWidgetPredicate(
          (w) =>
              w is DriveBackupBadge && w.state == DriveBackupState.cloudOnly,
        ),
      );
      final restoringState = tester.state<DriveBackupBadgeState>(
        find.byWidgetPredicate(
          (w) =>
              w is DriveBackupBadge && w.state == DriveBackupState.restoring,
        ),
      );
      expect(cloudOnlyState.isAnimatingForTesting, isFalse);
      expect(restoringState.isAnimatingForTesting, isTrue);

      await tester.pumpWidget(const SizedBox.shrink());
    });
  });

  group('HistoryPage backup-status filter, HistoryFilterBar, and scroll memory', () {
    test('HistoryScrollKey includes backup filter and restores unfiltered scroll', () {
      const base = HistoryScrollKey(
        view: 'posts',
        author: null,
        platform: 'all',
        backup: 'all',
        query: '',
        sort: 'latest',
        creatorSort: 'postCount',
        creatorSortDescending: true,
      );
      const filtered = HistoryScrollKey(
        view: 'posts',
        author: null,
        platform: 'all',
        backup: 'cloudOnly',
        query: '',
        sort: 'latest',
        creatorSort: 'postCount',
        creatorSortDescending: true,
      );

      expect(base.unfiltered, isTrue);
      expect(filtered.unfiltered, isFalse);
      expect(base, isNot(equals(filtered)));

      final memory = HistoryScrollMemory();
      memory.remember(base, 420.0);
      expect(
        destinationForChange(filtered, remembered: memory.offsetFor(filtered)),
        ScrollDestination.top,
      );
      expect(
        destinationForChange(base, remembered: memory.offsetFor(base)),
        ScrollDestination.remembered,
      );
      expect(memory.offsetFor(base), 420.0);
    });

    Future<void> pumpAndSettleHistory(WidgetTester tester) async {
      for (var i = 0; i < 10; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump(const Duration(milliseconds: 40));
      }
    }

    testWidgets(
      'HistoryPage filters all 5 backup states, supports combined filters & clearing tags, and restores scroll position',
      (tester) async {
        tester.view.physicalSize = const Size(1080, 1920);
        tester.view.devicePixelRatio = 2.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        driveSnapshotPayload = [
          {
            'assetId': 'xhs:post_backed#1:main',
            'platform': 'xhs',
            'postId': 'post_backed',
            'itemIndex': 1,
            'role': 'main',
            'fileName': 'post_backed_1.jpg',
            'mimeType': 'image/jpeg',
            'expectedSize': 1000,
            'uploadedBytes': 1000,
            'state': 'done',
            'driveFileId': 'df_1',
          },
          {
            'assetId': 'xhs:post_missing#1:main',
            'platform': 'xhs',
            'postId': 'post_missing',
            'itemIndex': 1,
            'role': 'main',
            'fileName': 'post_missing_1.jpg',
            'mimeType': 'image/jpeg',
            'expectedSize': 1000,
            'uploadedBytes': 0,
            'state': 'cloud_missing',
          },
        ];

        final records = <HistoryRecord>[
          HistoryRecord(
            platform: 'xhs',
            postId: 'post_backed',
            postUrl: 'https://www.xiaohongshu.com/explore/post_backed',
            title: 'Backed Up XHS Post',
            authorName: 'Alice',
            fileCount: 1,
            createdAt: DateTime(2026, 12, 3, 12, 0),
            files: [
              HistoryFile(
                filename: 'post_backed_1.jpg',
                savedAt: 1700000004000,
                mediaId: 'm_1',
                status: FileStatus.found,
                itemIndex: 1,
              ),
            ],
          ),
          HistoryRecord(
            platform: 'instagram',
            postId: 'post_unbacked',
            postUrl: 'https://www.instagram.com/p/post_unbacked/',
            title: 'Unbacked IG Post',
            authorName: 'Bob',
            fileCount: 1,
            createdAt: DateTime(2026, 12, 3, 11, 0),
            files: [
              HistoryFile(
                filename: 'post_unbacked_1.jpg',
                savedAt: 1700000003000,
                mediaId: 'm_2',
                status: FileStatus.found,
                itemIndex: 1,
              ),
            ],
          ),
          HistoryRecord(
            platform: 'xhs',
            postId: 'post_missing',
            postUrl: 'https://www.xiaohongshu.com/explore/post_missing',
            title: 'Missing XHS Post',
            authorName: 'Alice',
            fileCount: 1,
            createdAt: DateTime(2026, 12, 3, 10, 0),
            files: [
              HistoryFile(
                filename: 'post_missing_1.jpg',
                savedAt: 1700000002000,
                mediaId: 'm_3',
                status: FileStatus.found,
                itemIndex: 1,
              ),
            ],
          ),
          HistoryRecord(
            platform: 'tiktok',
            postId: 'post_cloud_only',
            postUrl: 'https://www.tiktok.com/@carol/video/post_cloud_only',
            title: 'Cloud Only TikTok Post',
            authorName: 'Carol',
            fileCount: 0,
            createdAt: DateTime(2026, 12, 3, 9, 0),
            files: [
              HistoryFile(
                filename: 'post_cloud_only_1.mp4',
                savedAt: 1700000001000,
                status: FileStatus.cloudOnly,
                itemIndex: 1,
                isImage: false,
                driveFileId: 'df_cloud_only',
                mimeType: 'video/mp4',
              ),
            ],
          ),
          // Extra unbacked XHS posts so unfiltered list is tall enough to scroll.
          for (var i = 0; i < 8; i++)
            HistoryRecord(
              platform: 'xhs',
              postId: 'filler_$i',
              postUrl: 'https://www.xiaohongshu.com/explore/filler_$i',
              title: 'Filler Post $i',
              authorName: 'FillerAuthor',
              fileCount: 1,
              createdAt: DateTime(2026, 12, 2, 8, i),
              files: [
                HistoryFile(
                  filename: 'filler_${i}_1.jpg',
                  savedAt: 1699000000000 + i,
                  mediaId: 'mf_$i',
                  status: FileStatus.found,
                  itemIndex: 1,
                ),
              ],
            ),
        ];

        await tester.runAsync(() async {
          SharedPreferences.setMockInitialValues({'historyLayout': 'list'});
          HistoryDb.resetInstanceForTesting();
          final db = await HistoryDb.instance(dbPath: ':memory:');
          HistoryDb.setInstanceForTesting(db);
          await db.clear();
          for (final r in records) {
            await db.upsert(r);
          }
          await DriveBackupCoordinator.instance.refresh();
        });

        await tester.pumpWidget(const MaterialApp(home: HistoryPage()));
        await pumpUntilUi(
          tester,
          description: 'all posts are read',
          ready: () => tester
            .state<HistoryPageState>(find.byType(HistoryPage))
            .recordCountForTesting > 0,
          frameDuration: const Duration(milliseconds: 20),
        );
        await pumpAndSettleHistory(tester);

        // Scroll unfiltered list down so scroll memory captures a non-zero offset.
        final state = tester.state<HistoryPageState>(find.byType(HistoryPage));
        expect(state.scrollKeyForTesting.backup, 'all');
        state.scrollToForTesting(250);
        await tester.pump();
        final rememberedBeforeFilter = state.scrollOffsetForTesting;
        expect(rememberedBeforeFilter, greaterThan(100));

        Future<void> selectBackupFilter(String label) async {
          await tester.tap(find.byKey(const ValueKey('backup-status-filter')));
          await tester.pumpAndSettle();
          await tester.tap(find.text(label).last);
          await pumpAndSettleHistory(tester);
        }

        // 1) 已备份 -> only Backed Up XHS Post; scroll jumped back to 0.
        await selectBackupFilter('已备份');
        await pumpUntilUi(
          tester,
          description: '1 posts match the filter',
          ready: () => state.filteredCountForTesting == 1,
          frameDuration: const Duration(milliseconds: 20),
        );
        expect(find.byKey(const ValueKey('filter_tag_backup')), findsOneWidget);
        expect(find.text('备份：'), findsOneWidget);
        expect(state.filteredCountForTesting, 1);
        expect(find.text('Backed Up XHS Post'), findsOneWidget);
        expect(find.text('Unbacked IG Post'), findsNothing);
        expect(state.scrollOffsetForTesting, 0.0);

        // 2) 未备份 -> Unbacked IG Post + 8 Filler Posts = 9.
        await selectBackupFilter('未备份');
        await pumpUntilUi(
          tester,
          description: '9 posts match the filter',
          ready: () => state.filteredCountForTesting == 9,
          frameDuration: const Duration(milliseconds: 20),
        );
        expect(state.filteredCountForTesting, 9);
        expect(find.text('Unbacked IG Post'), findsOneWidget);
        expect(find.text('Backed Up XHS Post'), findsNothing);
        expect(find.text('Cloud Only TikTok Post'), findsNothing);

        // 3) 云端缺失 -> Missing XHS Post only.
        await selectBackupFilter('云端缺失');
        await pumpUntilUi(
          tester,
          description: '1 posts match the filter',
          ready: () => state.filteredCountForTesting == 1,
          frameDuration: const Duration(milliseconds: 20),
        );
        expect(state.filteredCountForTesting, 1);
        expect(find.text('Missing XHS Post'), findsOneWidget);
        expect(find.text('Backed Up XHS Post'), findsNothing);

        // 4) 仅在云端 -> Cloud Only TikTok Post only.
        await selectBackupFilter('仅在云端');
        await pumpUntilUi(
          tester,
          description: '1 posts match the filter',
          ready: () => state.filteredCountForTesting == 1,
          frameDuration: const Duration(milliseconds: 20),
        );
        expect(state.filteredCountForTesting, 1);
        expect(find.text('Cloud Only TikTok Post'), findsOneWidget);
        expect(find.text('Backed Up XHS Post'), findsNothing);

        // Check "全部" view with 仅在云端 shows the cloud-only AllMediaCard.
        await tester.tap(find.byKey(const ValueKey('view_switcher_all')));
        await pumpAndSettleHistory(tester);
        expect(find.byType(AllMediaCard), findsOneWidget);
        await tester.tap(find.byKey(const ValueKey('view_switcher_posts')));
        await pumpAndSettleHistory(tester);

        // 5) Clear backup filter tag -> returns to unfiltered list AND restores scroll position!
        final clearIcon = find.descendant(
          of: find.byKey(const ValueKey('filter_tag_backup')),
          matching: find.byIcon(Icons.close),
        );
        await tester.tap(clearIcon);
        await pumpUntilUi(
          tester,
          description: '12 posts match the filter',
          ready: () => state.filteredCountForTesting == 12,
          frameDuration: const Duration(milliseconds: 20),
        );
        await pumpAndSettleHistory(tester);
        expect(find.byKey(const ValueKey('filter_tag_backup')), findsNothing);
        expect(state.filteredCountForTesting, 12);
        expect(state.scrollOffsetForTesting, closeTo(rememberedBeforeFilter, 2.0));

        // 6) Combined filter: platform xhs + backup cloudMissing -> Missing XHS Post only.
        await tester.tap(find.byKey(const ValueKey('canonical-platform-filter')));
        await tester.pumpAndSettle();
        await tester.tap(find.text('小红书').last);
        await pumpAndSettleHistory(tester);
        await selectBackupFilter('云端缺失');
        await pumpUntilUi(
          tester,
          description: '1 posts match the filter',
          ready: () => state.filteredCountForTesting == 1,
          frameDuration: const Duration(milliseconds: 20),
        );
        expect(find.byKey(const ValueKey('filter_tag_platform')), findsOneWidget);
        expect(find.byKey(const ValueKey('filter_tag_backup')), findsOneWidget);
        expect(state.filteredCountForTesting, 1);
        expect(find.text('Missing XHS Post'), findsOneWidget);

        // Clearing only the backup tag keeps the platform tag active (1 backed + 1 missing + 8 filler = 10 XHS posts).
        await tester.tap(
          find.descendant(
            of: find.byKey(const ValueKey('filter_tag_backup')),
            matching: find.byIcon(Icons.close),
          ),
        );
        await pumpUntilUi(
          tester,
          description: '10 posts match the filter',
          ready: () => state.filteredCountForTesting == 10,
          frameDuration: const Duration(milliseconds: 20),
        );
        await pumpAndSettleHistory(tester);
        expect(find.byKey(const ValueKey('filter_tag_backup')), findsNothing);
        expect(find.byKey(const ValueKey('filter_tag_platform')), findsOneWidget);
        expect(state.filteredCountForTesting, 10);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 4));
      },
    );
  });
}
