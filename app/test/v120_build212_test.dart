// v1.20 (build 212): files of other origin are asked for in batches while the
// checks of a returning app wait, and a file that only got source information
// still counts as its backup.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:easysave/core/foreground_checks.dart';
import 'package:easysave/metadata/metadata_service.dart';
import 'package:easysave/services/drive_restore_catalog_service.dart';
import 'package:easysave/services/drive_restore_dry_run.dart';
import 'package:easysave/services/drive_restore_request.dart';
import 'package:easysave/services/drive_upload_service.dart';
import 'package:easysave/services/free_space_service.dart';
import 'package:easysave/services/gallery_locator_service.dart';
import 'package:easysave/services/history_backfill_service.dart';
import 'package:easysave/services/history_db.dart';
import 'package:easysave/services/media_delete_service.dart';
import 'package:easysave/services/media_header_service.dart';
import 'package:easysave/widgets/backfill_progress.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _drive = MethodChannel('easysave/drive');

HistoryRecord _post(String id, List<HistoryFile> files) => HistoryRecord(
  platform: 'xhs',
  postId: id,
  postUrl: 'https://www.xiaohongshu.com/explore/$id',
  authorName: 'Author',
  title: 'Title',
  fileCount: files.length,
  createdAt: DateTime.utc(2026, 12, 1),
  files: files,
);

HistoryFile _file(String mediaId, int index, {int size = 100, String? assetId}) =>
    HistoryFile(
      filename: '$mediaId.jpg',
      savedAt: 1700000000000,
      mediaId: mediaId,
      status: FileStatus.found,
      itemIndex: index,
      isImage: true,
      size: size,
      assetId: assetId,
    );

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = binding.defaultBinaryMessenger;

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    HistoryDb.resetInstanceForTesting();
    HistoryDb.setInstanceForTesting(
      await HistoryDb.instance(dbPath: ':memory:'),
    );
    await (await HistoryDb.instance()).clear();
  });

  tearDown(() {
    DriveUploadService.sameAsBackupOverride = null;
    HistoryDb.resetInstanceForTesting();
  });

  group('backfill', () {
    late Directory dir;
    late Uint8List picture;
    late List<List<String>> requests;
    late Map<String, String> md5s;
    late List<MethodCall> links;
    late List<MethodCall> postJobs;
    final locator = GalleryLocatorService.instance;
    final delete = MediaDeleteService.instance;

    setUp(() {
      dir = Directory.systemTemp.createTempSync('backfill212_');
      picture = File(
        '../spec/fixtures/provenance_golden/jpeg_1_no_metadata/input.jpg',
      ).readAsBytesSync();
      requests = [];
      md5s = {};
      links = [];
      postJobs = [];
      locator.resetForTesting();
      MediaHeaderService.scanner = (path, mime) async => null;
      HistoryBackfillService.assetFileResolver = (asset) async =>
          File('${dir.path}/${asset.id}.jpg');
      messenger.setMockMethodCallHandler(_drive, (call) async {
        final id = '${(call.arguments as Map?)?['mediaId']}';
        switch (call.method) {
          case 'computeMediaMd5':
            final size = File('${dir.path}/$id.jpg').lengthSync();
            return {'ok': true, 'md5': 'md5-$id-$size', 'size': size};
          case 'recordContentLink':
            links.add(call);
            return true;
          case 'enqueuePostJson':
            postJobs.add(call);
            return {'queued': true};
        }
        return null;
      });
    });

    tearDown(() {
      messenger.setMockMethodCallHandler(_drive, null);
      MediaHeaderService.scanner = null;
      HistoryBackfillService.assetFileResolver = null;
      delete.requestWriteAccessOverride = null;
      delete.needsWriteAccessOverride = null;
      locator.resetForTesting();
      dir.deleteSync(recursive: true);
    });

    Future<void> album(List<String> ids) async {
      for (final id in ids) {
        File('${dir.path}/$id.jpg').writeAsBytesSync(picture);
      }
      locator.setScannedForTesting(
        scanned: true,
        permission: PermissionState.authorized,
        assets: [
          for (final id in ids)
            AssetEntity(
              id: id,
              typeInt: AssetType.image.index,
              width: 10,
              height: 10,
              title: '$id.jpg',
              mimeType: 'image/jpeg',
            ),
        ],
      );
    }

    int sizeOf(String id) => File('${dir.path}/$id.jpg').lengthSync();

    test('asks for up to 100 files at once and never for own files', () async {
      final foreign = [for (var i = 0; i < 205; i++) 'f$i'];
      final own = ['own1', 'own2'];
      final all = [...foreign, ...own];
      await album(all);
      final db = await HistoryDb.instance();
      await db.upsert(
        _post('p1', [for (var i = 0; i < all.length; i++) _file(all[i], i + 1)]),
      );
      var candidates = <String>{};
      delete.needsWriteAccessOverride = (ids) async {
        candidates = ids.toSet();
        return foreign.toSet();
      };
      delete.requestWriteAccessOverride = (media) async {
        requests.add([for (final ref in media) ref.mediaId]);
        // Own files are written before anything is asked.
        expect(own.every((id) => sizeOf(id) > picture.length), isTrue);
        return requests.length != 2;
      };
      final batches = <String>[];
      final result = await HistoryBackfillService.instance.backfill(
        onBatch: (batch, count, files) => batches.add('$batch/$count:$files'),
      );

      expect(candidates, all.toSet());
      expect([for (final request in requests) request.length], [100, 100, 5]);
      expect(requests.expand((ids) => ids).toSet(), foreign.toSet());
      expect(batches, ['1/3:100', '2/3:100', '3/3:5']);
      expect(result.success, 107);
      expect(result.authRequired, 100, reason: 'the refused batch as a whole');
      expect(result.otherError, 0);
      final refused = requests[1].toSet();
      for (final id in all) {
        expect(sizeOf(id) > picture.length, !refused.contains(id), reason: id);
      }

      // Every written file of the post kept its own id.
      final record = (await db.getByPostId('p1', platform: 'xhs'))!;
      for (final file in record.files) {
        expect(
          file.assetId?.isNotEmpty == true,
          !refused.contains(file.mediaId),
          reason: file.mediaId,
        );
      }

      // What Drive has and what the phone has now, with one post task.
      expect(links, hasLength(107));
      final link = links.first.arguments as Map;
      expect(link['assetId'], startsWith('xhs:p1#'));
      expect(link['originalSize'], picture.length);
      expect(link['writtenSize'], greaterThan(picture.length));
      expect(link['originalMd5'], isNot(link['writtenMd5']));
      expect(postJobs, hasLength(1));

      // Only the refused ones are still candidates.
      requests.clear();
      await HistoryBackfillService.instance.backfill();
      expect(requests.single.toSet(), refused);
      // Reads and writes 207 files, which takes long on a busy machine.
    }, timeout: const Timeout(Duration(minutes: 2)));

    test('nothing is asked for when all files are own', () async {
      await album(['a', 'b']);
      final db = await HistoryDb.instance();
      await db.upsert(_post('p1', [_file('a', 1), _file('b', 2)]));
      delete.needsWriteAccessOverride = (_) async => {};
      delete.requestWriteAccessOverride = (_) async => fail('no request');
      final result = await HistoryBackfillService.instance.backfill();
      expect(result.success, 2);
    });

    test('a change of the record during the run is kept', () async {
      await album(['a', 'b']);
      final db = await HistoryDb.instance();
      await db.upsert(_post('p1', [_file('a', 1), _file('b', 2)]));
      delete.needsWriteAccessOverride = (_) async => {'a', 'b'};
      delete.requestWriteAccessOverride = (_) async {
        final now = (await db.getByPostId('p1', platform: 'xhs'))!;
        await db.updateFiles(now.id!, [
          now.files.first.copyWith(md5: 'noted'),
          now.files.last,
        ]);
        return true;
      };
      await HistoryBackfillService.instance.backfill();
      final files = (await db.getByPostId('p1', platform: 'xhs'))!.files;
      expect(files.first.md5, 'noted');
      expect(files.every((f) => f.assetId?.isNotEmpty == true), isTrue);
    });

    testWidgets('the dialog names the batch, and cancelling leaves the page', (
      tester,
    ) async {
      final answer = Completer<bool>();
      await tester.runAsync(() async {
        await album(['a']);
        await (await HistoryDb.instance()).upsert(_post('p1', [_file('a', 1)]));
      });
      delete.needsWriteAccessOverride = (_) async => {'a'};
      delete.requestWriteAccessOverride = (_) => answer.future;
      late BuildContext page;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) {
                page = context;
                return const Text('page');
              },
            ),
          ),
        ),
      );
      Future<void> until(Finder finder) async {
        for (var i = 0; i < 100 && finder.evaluate().isEmpty; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 20));
        }
        expect(finder, findsOneWidget);
      }

      var finished = false;
      unawaited(runBackfillWithProgress(page).whenComplete(() => finished = true));
      await tester.pump();
      await until(find.textContaining('第 1 批，共 1 批'));
      expect(ForegroundChecks.held, isTrue);
      await tester.tap(find.text('取消'));
      await tester.pump(const Duration(milliseconds: 300));
      answer.complete(true);
      await until(find.textContaining('已完成'));
      expect(finished, isTrue);
      expect(find.text('page'), findsOneWidget);
      expect(sizeOf('a'), picture.length, reason: 'cancelled before the write');
      expect(ForegroundChecks.held, isFalse);
    });
  });

  group('checks of a returning app', () {
    tearDown(() => binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed));

    test('wait during the work and then run once', () async {
      final ran = <String>[];
      void back() {
        ForegroundChecks.run('shell', () => ran.add('shell'));
        ForegroundChecks.run('history', () => ran.add('history'));
      }

      back();
      expect(ran, ['shell', 'history']);
      ran.clear();
      await ForegroundChecks.hold(() async {
        for (var i = 0; i < 5; i++) {
          back();
          await Future<void>.delayed(Duration.zero);
        }
        expect(ran, isEmpty);
      });
      expect(ran, ['shell', 'history']);
      ran.clear();
      await ForegroundChecks.hold(() async {});
      expect(ran, isEmpty, reason: 'nothing was missed');
    });

    test('are left to the return that is still to come', () async {
      var ran = 0;
      await ForegroundChecks.hold(() async {
        ForegroundChecks.run('shell', () => ran++);
        binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      });
      expect(ran, 0);
      ForegroundChecks.run('shell', () => ran++);
      expect(ran, 1);
    });

    test('also run after a failure, but not for a closed page', () async {
      final ran = <String>[];
      await expectLater(
        ForegroundChecks.hold<void>(() async {
          ForegroundChecks.run('shell', () => ran.add('shell'));
          ForegroundChecks.run('closed', () => ran.add('closed'));
          ForegroundChecks.drop('closed');
          throw StateError('x');
        }),
        throwsStateError,
      );
      expect(ran, ['shell']);
      expect(ForegroundChecks.held, isFalse);
    });
  });

  test('a restore brings the source information of the history along', () async {
    final record = _post('p1', [_file('a', 1, assetId: 'kept-id')]);
    late List<Map<String, Object?>> rows;
    await enqueueRestoreGroups(
      [(record, record.files.single)],
      enqueue: (value) async {
        rows = value;
        return ['job'];
      },
      confirmMissingXmp: () async => fail('no prompt'),
    );
    final provenance = XmpProvenance.fromJson(
      (rows.single['provenance']! as Map).cast<String, dynamic>(),
    );
    expect(provenance.assetId, 'kept-id');
    expect(provenance.sourceId, 'p1');
    expect(provenance.capturedBy, startsWith('EasySave/'));
  });

  group('cloud history', () {
    RestoreCloudPost post({bool link = false}) => RestoreCloudPost(
      driveFileId: 'd',
      platform: 'xhs',
      postId: 'p1',
      files: [
        RestoreCloudPostFile.fromMap({
          'itemIndex': 1,
          'role': 'main',
          'assetId': 'xhs:p1#1:main',
          'driveFileId': 'drv1',
          'fileName': 'saved.jpg',
          'mime': 'image/jpeg',
          'size': 100,
          'md5': 'cloud',
          if (link) 'contentLink': {'writtenMd5': 'phone', 'writtenSize': 160},
        }),
      ],
    );
    const phone = DryRunGalleryAsset(
      id: '7',
      title: 'saved.jpg',
      size: 160,
      isVideo: false,
    );
    const renamed = DryRunGalleryAsset(
      id: '7',
      title: 'other.jpg',
      size: 160,
      isVideo: false,
    );

    Future<FileStatus> restore(
      RestoreCloudPost post,
      DryRunGalleryAsset asset, {
      bool same = false,
      String md5 = 'phone',
    }) async {
      final merged = await DriveRestoreCatalogService.buildMergedRecords(
        cloudPosts: [post],
        cloudMedia: const [],
        realRecords: const [],
        galleryAssets: [asset],
        readProvenance: (_) async => XmpProvenance(
          schema: '0.1',
          assetId: 'x',
          capturedAt: DateTime.utc(2026),
          capturedBy: 'EasySave/1.20.0',
          metadataDate: DateTime.utc(2026),
          platform: 'xhs',
          sourceId: 'p1',
          itemIndex: 1,
        ),
        readMd5: (_) async => md5,
        sameAsBackup: (asset, md5, size) async {
          expect((asset.id, md5, size), ('7', 'cloud', 100));
          return same;
        },
      );
      return merged.single.files.single.status;
    }

    test('finds the changed file by comparing without the information', () async {
      expect(await restore(post(), phone, same: true), FileStatus.found);
      expect(await restore(post(), phone), isNot(FileStatus.found));
    });

    test('finds it by the link kept on Drive', () async {
      expect(await restore(post(link: true), renamed), FileStatus.found);
      expect(
        await restore(post(link: true), renamed, md5: 'edited'),
        isNot(FileStatus.found),
      );
    });
  });

  group('releasing', () {
    Future<(FreeSpaceResult, List<String>)> release({required bool same}) async {
      final db = await HistoryDb.instance();
      await db.upsert(_post('p1', [_file('m1', 1, size: 160)]));
      final record = (await db.getByPostId('p1', platform: 'xhs'))!;
      final asked = <String>[];
      final deleted = <String>[];
      DriveUploadService.sameAsBackupOverride = (id, md5, size) async {
        asked.add('$id/$md5/$size');
        return same;
      };
      final result = await FreeSpaceService.instance.freeSpaceForRecords(
        [record],
        db: db,
        supportsBatchDelete: () async => true,
        loadDriveSnapshot: () async => [
          DriveUploadJobStatus(
            assetId: 'xhs:p1#1:main',
            mediaId: 'm1',
            platform: 'xhs',
            postId: 'p1',
            itemIndex: 1,
            role: 'main',
            fileName: 'saved.jpg',
            mimeType: 'image/jpeg',
            downloadedAt: 1700000000000,
            expectedSize: 100,
            uploadedBytes: 100,
            state: DriveBackupState.done,
            driveFileId: 'drv1',
          ),
        ],
        isMediaPresent: (id) async => !deleted.contains(id),
        isRestoringAsset: (_) => false,
        hasActiveDownload: (_, _, _, _) async => false,
        verifyDriveFiles: (ids) async => [
          for (final id in ids)
            DriveFileMetadata(
              fileId: id,
              ok: true,
              status: 'ok',
              size: 100,
              md5Checksum: 'cloud',
            ),
        ],
        computeMediaMd5: (_) async =>
            const MediaMd5Result(ok: true, md5: 'phone', size: 160),
        generateFreedThumbs: (items) async => FreedThumbGenBatchResult(
          total: items.length,
          ok: items.length,
          failed: 0,
          ms: 0,
          results: [
            for (final item in items)
              FreedThumbGenItemResult(
                assetId: item['assetId']!,
                mediaId: item['mediaId']!,
                ok: true,
              ),
          ],
        ),
        deleteMedia: (refs) async {
          deleted.addAll([for (final ref in refs) ref.mediaId]);
          return MediaDeleteOutcome(approved: true, requested: refs.length);
        },
      );
      expect(asked, ['m1/cloud/100']);
      return (result, deleted);
    }

    test('goes on when only source information was added', () async {
      final (result, deleted) = await release(same: true);
      expect(deleted, ['m1']);
      expect(result.freedCount, 1);
    });

    test('stops when the content differs', () async {
      final (result, deleted) = await release(same: false);
      expect(deleted, isEmpty);
      expect(result.freedCount, 0);
    });
  });
}
