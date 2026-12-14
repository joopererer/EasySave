import 'dart:convert';
import 'dart:io';

import 'package:easysave/core/dev_log.dart';
import 'package:easysave/services/drive_upload_service.dart';
import 'package:easysave/services/free_space_service.dart';
import 'package:easysave/services/gallery_locator_service.dart';
import 'package:easysave/services/history_db.dart';
import 'package:easysave/widgets/free_space_sheet.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final service = FreeSpaceService.instance;
  late HistoryDb db;
  late Directory temp;
  late HistoryRecord record;
  late Database observer;

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    SharedPreferences.setMockInitialValues({});
    temp = await Directory.systemTemp.createTemp('release_f1_');
    final path = '${temp.path}/release.db';
    db = await HistoryDb.instance(dbPath: path);
    observer = await databaseFactory.openDatabase(
      path,
      options: OpenDatabaseOptions(singleInstance: false),
    );
  });

  tearDownAll(() async {
    await observer.close();
    await (await databaseFactory.openDatabase(
      '${temp.path}/release.db',
    )).close();
    await temp.delete(recursive: true);
  });

  setUp(() async {
    await db.clear();
    await db.upsert(
      HistoryRecord(
        platform: 'xhs',
        postId: 'private-post',
        postUrl: 'https://example.test/private',
        fileCount: 1,
        createdAt: DateTime.utc(2026),
        files: [
          HistoryFile(
            filename: 'secret.jpg',
            itemIndex: 1,
            mediaId: 'm_1',
            savedAt: 123,
            status: FileStatus.found,
          ),
        ],
      ),
    );
    record = (await db.getByPostId('private-post', platform: 'xhs'))!;
    DevLog.resetRecentForTesting();
  });

  Future<int> version() async =>
      (await observer.rawQuery('PRAGMA data_version')).single.values.single
          as int;

  List<String> logs() =>
      DevLog.recentLines(100).where((line) => line.contains('[FREE]')).toList();
  String terminal() =>
      logs().where((line) => line.contains('result state=')).single;

  test(
    'unknown preserves found without committing any database write',
    () async {
      final before = await version();
      final result = await service.freeSpaceForRecords(
        [record],
        db: db,
        supportsBatchDelete: () async => true,
        loadDriveSnapshot: () async => [],
        probeReleasePresence: (id) async {
          expect(id, 'm_1');
          return ReleasePresence.unknown;
        },
      );
      expect(await version(), before);
      expect(
        (await db.getById(record.id!))!.files.single.status,
        FileStatus.found,
      );
      expect(result.summary.blockedPostCount, 1);
      expect(result.skipReasons, {FreeSpaceSkipReason.albumUnknown: 1});
      final skip = logs().singleWhere((line) => line.contains('verify_skip'));
      expect(
        skip,
        contains('post=${FreeSpaceService.shortHash(record.postKey)}'),
      );
      expect(skip, contains('role=main stage=precheck reason=album_unknown'));
      expect(skip, matches(RegExp(r'run=[a-f0-9]+ ')));
      expect(
        terminal(),
        contains('album_unknown_files=1 album_unknown_posts=1'),
      );
      for (final sensitive in [
        'private-post',
        'secret.jpg',
        'm_1',
        'https://',
      ]) {
        expect(logs().join(), isNot(contains(sensitive)));
      }
    },
  );

  test('legacy false cannot establish absence in precheck', () async {
    final before = await version();
    final result = await service.freeSpaceForRecords(
      [record],
      db: db,
      supportsBatchDelete: () async => true,
      loadDriveSnapshot: () async => [],
      isMediaPresent: (_) async => false,
    );
    expect(result.skipReasons, {FreeSpaceSkipReason.albumUnknown: 1});
    expect(await version(), before);
  });

  for (final state in [
    FileStatus.found,
    FileStatus.cloudOnly,
    FileStatus.deleted,
  ]) {
    test(
      'a stale absence verdict cannot overwrite a newer ${state.name} row',
      () async {
        final current = record.files.single.copyWith(
          mediaId: 'replacement',
          status: state,
        );
        await observer.update(
          'history_records',
          {
            'files_json': jsonEncode([current.toMap()]),
          },
          where: 'id = ?',
          whereArgs: [record.id],
        );
        final before = await version();
        await db.markReleaseAbsent(record, record.files.single);
        expect(await version(), before);
        final saved = (await db.getById(record.id!))!.files.single;
        expect(saved.status, state);
        expect(saved.mediaId, 'replacement');
      },
    );
  }

  test('zero candidates and exceptions each log one summary', () async {
    await service.freeSpaceForRecords(
      [],
      db: db,
      supportsBatchDelete: () async => true,
      loadDriveSnapshot: () async => [],
    );
    expect(terminal(), contains('state=empty released_files=0'));
    DevLog.resetRecentForTesting();
    await expectLater(
      service.freeSpaceForRecords(
        [record],
        db: db,
        supportsBatchDelete: () async => true,
        loadDriveSnapshot: () async => throw StateError('sensitive'),
      ),
      throwsStateError,
    );
    expect(terminal(), contains('state=error'));
    expect(terminal(), isNot(contains('sensitive')));
  });

  test(
    'release probe maps missing, unreadable and malformed replies to unknown',
    () async {
      const channel = MethodChannel('easysave/media');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      for (final reply in ['present', 'absent', 'unknown', 'invalid', null]) {
        messenger.setMockMethodCallHandler(channel, (call) async {
          expect(call.method, 'probeReleasePresence');
          return reply;
        });
        expect(
          await GalleryLocatorService.instance.probeReleasePresence('123'),
          reply == 'present'
              ? ReleasePresence.present
              : reply == 'absent'
              ? ReleasePresence.absent
              : ReleasePresence.unknown,
        );
      }
    },
  );

  DriveUploadJobStatus job(String role, DriveBackupState state) =>
      DriveUploadJobStatus(
        assetId: '${record.postKey}#1:$role',
        mediaId: 'm_1',
        platform: record.platform,
        postId: record.postId,
        itemIndex: 1,
        role: role,
        fileName: 'secret.jpg',
        mimeType: 'image/jpeg',
        downloadedAt: 123,
        expectedSize: 1,
        uploadedBytes: 1,
        state: state,
        driveFileId: 'remote-$role',
      );

  test(
    'cancelled verification records one pending file and one terminal result',
    () async {
      final token = FreeSpaceCancelToken();
      final result = await service.freeSpaceForRecords(
        [record],
        db: db,
        cancelToken: token,
        supportsBatchDelete: () async => true,
        loadDriveSnapshot: () async => [job('main', DriveBackupState.done)],
        probeReleasePresence: (_) async => ReleasePresence.present,
        isRestoringAsset: (_) => false,
        hasActiveDownload: (_, _, _, _) async => false,
        verifyDriveFiles: (_) async {
          token.cancel();
          return [];
        },
      );
      expect(result.cancelled, isTrue);
      expect(result.summary.blockedPostCount, 0);
      expect(result.summary.fileCounts[FreeSpaceSkipReason.userCancelled], 1);
      expect(terminal(), contains('state=cancelled'));
      expect(terminal(), contains('not_attempted=1'));
    },
  );

  test(
    'an unbacked sidecar identifies xmp and both healthy members are blocked',
    () async {
      record.files[0] = record.files.first.copyWith(pairId: 'pair');
      record.files.add(
        HistoryFile(
          filename: 'video.mp4',
          mediaId: 'm_2',
          isImage: false,
          pairId: 'pair',
          savedAt: 123,
          itemIndex: 1,
          status: FileStatus.found,
        ),
      );
      final result = await service.freeSpaceForRecords(
        [record],
        db: db,
        supportsBatchDelete: () async => true,
        loadDriveSnapshot: () async => [
          job('main', DriveBackupState.done),
          job('live_video', DriveBackupState.done),
          job('xmp', DriveBackupState.failed),
        ],
        probeReleasePresence: (_) async => ReleasePresence.present,
        isRestoringAsset: (_) => false,
        hasActiveDownload: (_, _, _, _) async => false,
      );
      expect(result.skippedCount, 2);
      expect(result.summary.groupBlockedCount, 2);
      expect(result.summary.directFailureCount, 1);
      expect(result.summary.incompleteLiveGroupCount, 1);
      expect(
        logs().where(
          (line) =>
              line.contains('role=xmp stage=precheck reason=not_backed_up'),
        ),
        hasLength(1),
      );
      expect(terminal(), contains('blocked_posts=1'));
    },
  );

  testWidgets(
    'counts partial posts once and separates absent, unknown and cancelled',
    (tester) async {
      FreeSpaceFileOutcome item(int post, int index, [String? reason]) =>
          FreeSpaceFileOutcome(
            recordId: post,
            assetId: 'xhs:$post#$index:main',
            fileKey: '${index}_true',
            freed: reason == null,
            skipReason: reason,
          );
      final result = FreeSpaceResult(
        freedCount: 2,
        freedBytes: 1048576,
        fileOutcomes: [
          item(1, 1),
          item(1, 2, FreeSpaceSkipReason.notBackedUp),
          item(1, 3, FreeSpaceSkipReason.notBackedUp),
          item(2, 1, FreeSpaceSkipReason.notFoundInAlbum),
          item(3, 1, FreeSpaceSkipReason.albumUnknown),
          item(4, 1, FreeSpaceSkipReason.userCancelled),
          item(4, 2, FreeSpaceSkipReason.notAttempted),
          item(5, 1),
        ],
      );
      expect(result.summary.releasedPostCount, 2);
      expect(result.summary.blockedPostCount, 2);
      expect(result.summary.directFailureCount, 3);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: FreeSpaceResultSheet(
              result: result,
              records: const [],
              skippedThumbBuilder: (_) => const Icon(Icons.photo),
            ),
          ),
        ),
      );
      for (final label in [
        '已释放 2 个文件，节省 1.00 MB',
        '2 个帖子有项目未释放',
        '1 个帖子还没备份',
        '1 个文件已不在相册',
        '1 个文件无法确认相册状态',
        '2 个文件已取消或未执行',
      ]) {
        expect(find.text(label), findsOneWidget);
      }
    },
  );
}
