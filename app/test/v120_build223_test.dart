import 'dart:io';

import 'package:easysave/services/auto_free_service.dart';
import 'package:easysave/services/drive_prototype_service.dart';
import 'package:easysave/services/drive_upload_service.dart';
import 'package:easysave/services/free_space_service.dart';
import 'package:easysave/services/history_db.dart';
import 'package:easysave/widgets/free_space_sheet.dart';
import 'package:easysave/widgets/legacy_check_tile.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'v119_auto_free_candidates_test.dart' show day;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late HistoryDb db;
  late int now, savedAt;
  late List<DriveUploadJobStatus> jobs;
  late Map<String, int> sizes;
  late List<({List<Map<String, String>> files, Set<String> cleared})> recorded;
  late AutoFreeService service;

  Future<void> add(String post, {bool image = true}) async {
    await db.upsert(
      HistoryRecord(
        platform: 'xhs',
        postId: post,
        postUrl: 'https://example.com/$post',
        fileCount: 1,
        createdAt: DateTime.fromMillisecondsSinceEpoch(savedAt),
        files: [
          HistoryFile(
            filename: image ? '$post.jpg' : '$post.mp4',
            savedAt: savedAt,
            mediaId: 'media-$post',
            itemIndex: 1,
            isImage: image,
            status: FileStatus.found,
            size: 10,
          ),
        ],
      ),
    );
    DriveUploadJobStatus of(Map<String, Object?> changes) =>
        DriveUploadJobStatus.fromMap({
          'platform': 'xhs',
          'postId': post,
          'state': 'done',
          'expectedSize': 10,
          'md5': 'abc',
          'fileName': post,
          ...changes,
        });
    jobs.addAll([
      of({
        'assetId': 'xhs:$post#1:main',
        'mediaId': 'media-$post',
        'mimeType': image ? 'image/jpeg' : 'video/mp4',
        'driveFileId': 'drive-$post',
      }),
      of({
        'assetId': 'post:xhs:$post',
        'role': 'post',
        'kind': 'post',
        'driveFileId': 'json-$post',
      }),
    ]);
  }

  setUp(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await HistoryDb.resetInstanceForTesting();
    dir = await Directory.systemTemp.createTemp('v120_build223_');
    db = await HistoryDb.instance(dbPath: '${dir.path}/history.db');
    now = DateTime.utc(2026, 12, 30).millisecondsSinceEpoch;
    savedAt = now - 100 * day;
    jobs = [];
    sizes = {};
    recorded = [];
    service = AutoFreeService(
      authLoader: () async => DriveAuthState(
        signedIn: true,
        hasDriveScope: true,
        accountKey: 'account-a',
      ),
      backupEnabled: () async => true,
      snapshotLoader: () async => jobs,
      activePostLoader: () async => {},
      presenceProbe: (_) async => true,
      restoringProbe: (_) => false,
      metadataLoader: (ids) async => [
        for (final id in ids)
          DriveFileMetadata(
            fileId: id,
            ok: true,
            status: 'ok',
            size: 10,
            md5Checksum: 'abc',
            createdAt: savedAt + day,
            modifiedAt: savedAt + day,
          ),
      ],
      md5Loader: (id) async => MediaMd5Result(
        ok: true,
        size: sizes[id] ?? 10,
        md5: 'abc',
        sidecarRequired: false,
        modifiedAt: savedAt + 2 * day,
        hasProvenance: false,
      ),
      frameLoader: (_) async => null,
      mismatchRecorder: (files, cleared) async =>
          recorded.add((files: files, cleared: cleared)),
      clock: () => now,
    );
    await db.saveAutoFreeRule(
      'account-a',
      const AutoFreeRule(enabled: true, backupDays: 0).toRow(),
    );
  });
  tearDown(() async {
    await HistoryDb.resetInstanceForTesting();
    await dir.delete(recursive: true);
  });

  group('files that differ from their backup', () {
    test('are named, with what this check read', () async {
      await add('a', image: false);
      await add('same');
      sizes['media-a'] = 4;
      await service.scan(historyDb: db);

      expect(recorded.single.files, [
        {
          'assetId': 'xhs:a#1:main',
          'driveFileId': 'drive-a',
          'postKey': 'xhs:a',
          'type': 'video',
          'reason': 'local_smaller',
          'time': 'after_upload',
          'source': 'none',
        },
      ]);
    });

    test('are still named when a later check does not read them', () async {
      await add('a');
      sizes['media-a'] = 4;
      await service.scan(historyDb: db);
      await service.check(historyDb: db, mayVerify: () async => false);

      final file = recorded.last.files.single;
      expect(file['assetId'], 'xhs:a#1:main');
      expect(file['reason'], 'local_smaller');
      expect((file['time'], file['source']), ('cached', 'cached'));
    });

    test('are reported as cleared once they agree again', () async {
      await add('a');
      sizes['media-a'] = 4;
      await service.scan(historyDb: db);
      sizes.clear();
      await service.scan(historyDb: db);

      expect(recorded.last.files, isEmpty);
      expect(recorded.last.cleared, {'xhs:a#1'});
    });

    test('include those the uploader marked, except favourites', () async {
      for (final post in ['a', 'fav']) {
        await add(post);
        final at = jobs.indexWhere((j) => j.assetId == 'xhs:$post#1:main');
        jobs[at] = jobs[at].copyWith(
          state: DriveBackupState.skipped,
          reason: 'local_md5',
        );
      }
      await db.setHistoryFavorite({'xhs:fav'}, favorite: true);
      await service.scan(historyDb: db);

      final file = recorded.single.files.single;
      expect(file['assetId'], 'xhs:a#1:main');
      expect((file['type'], file['reason']), ('image', 'local_md5'));
    });

    test('a failing log never fails the check', () async {
      const channel = MethodChannel('easysave/drive');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(
        channel,
        (_) async => throw PlatformException(code: 'x'),
      );
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      await DriveUploadService.recordMismatches([
        {'assetId': 'a'},
      ], {});
    });
  });

  group('old backups that wait for the comparison', () {
    Future<void> waiting(String post, {String role = 'main'}) async {
      if (role == 'xmp') {
        final main = jobs.singleWhere((j) => j.assetId == 'xhs:$post#1:main');
        jobs.add(
          DriveUploadJobStatus.fromMap({
            'assetId': 'xhs:$post#1:xmp',
            'mediaId': 'xmp-$post',
            'platform': main.platform,
            'postId': post,
            'role': 'xmp',
            'state': 'done',
            'driveFileId': 'xmp-drive-$post',
            'fileName': '$post.xmp',
            'needsCheck': true,
          }),
        );
        return;
      }
      final at = jobs.indexWhere((j) => j.assetId == 'xhs:$post#1:main');
      jobs[at] = DriveUploadJobStatus.fromMap({
        'assetId': 'xhs:$post#1:main',
        'mediaId': 'media-$post',
        'platform': 'xhs',
        'postId': post,
        'mimeType': 'image/jpeg',
        'state': 'done',
        'driveFileId': 'drive-$post',
        'fileName': post,
        'expectedSize': 10,
        'md5': 'abc',
        'needsCheck': true,
      });
    }

    test('are no candidates, nor blocked, until it is done', () async {
      await add('a');
      await add('b');
      await add('c');
      await waiting('a');
      await waiting('b', role: 'xmp');
      expect((await service.scan(historyDb: db)).posts, 1);
      expect(recorded.expand((r) => r.files), isEmpty);

      final at = jobs.indexWhere((j) => j.assetId == 'xhs:a#1:main');
      jobs[at] = DriveUploadJobStatus.fromMap({
        'assetId': 'xhs:a#1:main',
        'mediaId': 'media-a',
        'platform': 'xhs',
        'postId': 'a',
        'mimeType': 'image/jpeg',
        'state': 'done',
        'driveFileId': 'drive-a',
        'fileName': 'a',
        'expectedSize': 10,
        'md5': 'abc',
      });
      expect((await service.scan(historyDb: db)).posts, 2);
    });

    test('are refused by every release, with the reason', () async {
      await add('a');
      await add('b');
      await waiting('a');
      await waiting('b', role: 'xmp');
      Map<String, String> blockers(HistoryRecord record) =>
          FreeSpaceService.recoveryBlockers(
            record,
            1,
            (asset) => jobs.where((j) => j.assetId == asset).firstOrNull,
            (_) => false,
          );
      final records = {
        for (final r in await db.getAllActiveForBackup()) r.postId: r,
      };
      expect(blockers(records['a']!), {'xhs:a#1:main': 'pending_check'});
      expect(blockers(records['b']!), {'xhs:b#1:xmp': 'pending_check'});
      expect(freeSpaceSkipReasonLabel('pending_check'), '正在与云端文件核对，完成后可释放');
      expect(autoFreeSkipText('pending_check'), '正在与云端文件核对，完成后可释放');
    });

    test('still count as backed up, and a copy keeps the mark', () async {
      await add('a');
      await waiting('a');
      final job = jobs.firstWhere((j) => j.assetId == 'xhs:a#1:main');
      expect((job.state, job.needsCheck), (DriveBackupState.done, true));
      expect(job.copyWith(uploadedBytes: 10).needsCheck, isTrue);
      expect(DriveUploadJobStatus.fromMap({}).needsCheck, isFalse);
    });
  });

  testWidgets('the backup page tells how many are left, until none is', (
    tester,
  ) async {
    var status = (left: 12, state: 'running');
    var loads = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: LegacyCheckTile(
            load: () async {
              loads++;
              return status;
            },
          ),
        ),
      ),
    );
    await tester.pump();
    expect(find.text('正在核对旧备份：还剩 12 个，完成前暂不能释放'), findsOneWidget);

    Future<void> next(int left, String state) async {
      status = (left: left, state: state);
      await tester.pump(const Duration(seconds: 3));
      await tester.pump();
    }

    await next(9, 'battery');
    expect(find.textContaining('已暂停（电量低）：还剩 9 个'), findsOneWidget);
    await next(9, 'transfer');
    expect(find.textContaining('已暂停（正在上传或下载）：还剩 9 个'), findsOneWidget);
    await next(2, 'idle');
    expect(find.text('还有 2 个旧备份等待核对，完成前暂不能释放'), findsOneWidget);
    await next(0, 'idle');
    expect(find.byKey(const Key('cloud_legacy_check')), findsNothing);
    final done = loads;
    await tester.pump(const Duration(minutes: 1));
    expect(loads, done, reason: 'nothing left to ask for');
  });
}
