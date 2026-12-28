import 'dart:convert';
import 'dart:io';

import 'package:easysave/core/dev_log.dart';
import 'package:easysave/pages/auto_free_preview_page.dart';
import 'package:easysave/services/auto_free_checker.dart';
import 'package:easysave/services/auto_free_release.dart';
import 'package:easysave/services/auto_free_scheduler.dart';
import 'package:easysave/services/auto_free_service.dart';
import 'package:easysave/services/busy_retry_database.dart';
import 'package:easysave/services/drive_prototype_service.dart';
import 'package:easysave/services/drive_upload_service.dart';
import 'package:easysave/services/free_space_service.dart';
import 'package:easysave/services/gallery_locator_service.dart';
import 'package:easysave/services/history_db.dart';
import 'package:easysave/services/links.dart';
import 'package:easysave/services/media_delete_service.dart';
import 'package:easysave/services/parse_service.dart';
import 'package:easysave/services/site_registry.dart';
import 'package:easysave/widgets/shared.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'build197_test.dart' show phone, post;
import 'v119_auto_free_candidates_test.dart' show day, job;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('release', () {
    late Directory dir;
    late HistoryDb db;
    late int now, savedAt;
    late List<DriveUploadJobStatus> jobs;
    late Set<String> album, trashed;
    late Map<String, ({int size, String md5})> local;
    late List<List<String>> requests;
    late bool approve, backup;
    late AutoFreeReleaseResult? notified;
    late AutoFreeService service;
    void Function()? onRequest;

    Future<List<DriveFileMetadata>> metadata(List<String> ids) async => [
      for (final id in ids)
        DriveFileMetadata(
          fileId: id,
          ok: !trashed.contains(id),
          trashed: trashed.contains(id),
          status: trashed.contains(id) ? 'cloud_trashed' : 'ok',
          size: 10,
          md5Checksum: 'abc',
          createdAt: savedAt + day,
          modifiedAt: savedAt + day,
        ),
    ];
    Future<MediaMd5Result> md5(String id) async => MediaMd5Result(
      ok: true,
      size: local[id]?.size ?? 10,
      md5: local[id]?.md5 ?? 'abc',
      sidecarRequired: false,
      modifiedAt: savedAt + 2 * day,
      hasProvenance: id == 'media-b',
    );

    // The real release engine on a made-up album: no media is touched.
    Future<FreeSpaceResult> engine(
      List<HistoryRecord> records,
      Map<int, Set<int>> items,
      FreeSpaceRun run,
      FreeSpaceCancelToken cancel,
    ) => FreeSpaceService.instance.freeSpaceForRecords(
      records,
      onlyItemIndicesByRecordId: items,
      autoRun: run,
      cancelToken: cancel,
      db: db,
      supportsBatchDelete: () async => true,
      loadDriveSnapshot: () async => jobs,
      probeReleasePresence: (id) async =>
          album.contains(id) ? ReleasePresence.present : ReleasePresence.absent,
      forceRescanAlbum: () async {},
      isRestoringAsset: (_) => false,
      hasActiveDownload: (_, _, _, _) async => false,
      verifyDriveFiles: metadata,
      computeMediaMd5: md5,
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
        requests.add([for (final ref in refs) ref.mediaId]);
        onRequest?.call();
        if (approve) album.removeAll(requests.last);
        return MediaDeleteOutcome(approved: approve, requested: refs.length);
      },
      handleCloudMissing: (_) async => fail('the reminder never uploads'),
      refreshDriveBackupState: () async {},
    );

    AutoFreeRelease release({int maxUris = 200}) => AutoFreeRelease(
      service: service,
      openDb: () async => db,
      release: engine,
      metadataLoader: metadata,
      notify: (result) async => notified = result,
      recover: (db) => FreeSpaceService.instance.recoverJournal(
        db: db,
        canVerifyPresence: true,
        isMediaPresent: (id) async => album.contains(id),
      ),
      clock: () => now,
      maxUris: maxUris,
    );

    Future<int> add(String id, {bool receipt = true}) async {
      await db.upsert(post(id, savedAt));
      album.add('media-$id');
      for (final (asset, role, media) in [
        ('xhs:$id#1:main', 'main', 'media-$id'),
        ('post:xhs:$id', 'post', ''),
      ]) {
        final base = job(
          asset: asset,
          role: role,
          media: media,
          drive: 'drive-$asset',
          kind: role == 'post' ? 'post' : 'media',
          receiptAt: receipt ? savedAt : null,
        );
        jobs.add(
          DriveUploadJobStatus(
            assetId: asset,
            mediaId: media,
            platform: 'xhs',
            postId: id,
            itemIndex: 1,
            role: role,
            fileName: 'file',
            mimeType: 'image/jpeg',
            downloadedAt: 1,
            expectedSize: 10,
            uploadedBytes: 10,
            state: base.state,
            driveFileId: base.driveFileId,
            kind: base.kind,
            md5: 'abc',
            uploadSuccessAt: base.uploadSuccessAt,
            uploadSuccessAccount: base.uploadSuccessAccount,
            uploadSuccessFileId: base.uploadSuccessFileId,
            uploadSuccessMd5: base.uploadSuccessMd5,
            uploadSuccessSize: base.uploadSuccessSize,
          ),
        );
      }
      return (await db.getByPostId(id, platform: 'xhs'))!.id!;
    }

    Future<List<Map<String, Object?>>> rows(String table) async {
      final raw = await databaseFactoryFfi.openDatabase(
        '${dir.path}/history.db',
        options: OpenDatabaseOptions(singleInstance: false),
      );
      try {
        return await raw.query(table);
      } finally {
        await raw.close();
      }
    }

    Future<AutoFreeScanResult> shown() =>
        service.check(historyDb: db, mayVerify: () async => false);
    Future<FileStatus> status(int id) async =>
        (await db.getById(id))!.files.single.status;

    setUp(() async {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
      await HistoryDb.resetInstanceForTesting();
      dir = await Directory.systemTemp.createTemp('b198_');
      db = await HistoryDb.instance(dbPath: '${dir.path}/history.db');
      now = DateTime.now().millisecondsSinceEpoch;
      savedAt = now - 100 * day;
      jobs = [];
      album = {};
      trashed = {};
      local = {};
      requests = [];
      approve = backup = true;
      notified = null;
      onRequest = null;
      service = AutoFreeService(
        authLoader: () async => DriveAuthState(
          signedIn: true,
          hasDriveScope: true,
          accountKey: 'account-a',
        ),
        backupEnabled: () async => backup,
        snapshotLoader: () async => jobs,
        activePostLoader: () async => {},
        presenceProbe: (id) async => album.contains(id),
        restoringProbe: (_) => false,
        metadataLoader: metadata,
        md5Loader: md5,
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

    test('releases the ticked posts only, and records the run', () async {
      final a = await add('a');
      final b = await add('b');
      final list = await shown();
      expect(list.posts, 2);
      // Found after the list was shown: never added.
      final c = await add('c');
      final from = DevLog.totalLines;
      final result = await release().run(list, {a, c});
      expect(requests, [
        ['media-a'],
      ]);
      expect((result.freed, result.skipped, result.freedBytes), (1, 0, 10));
      expect(await status(a), FileStatus.cloudOnly);
      expect(await status(b), FileStatus.found);
      expect(notified, same(result));
      expect(result.summary, '释放成功 1 个文件（不到 1 MB）');
      final run = (await rows(
        'auto_free_run',
      )).singleWhere((r) => r['started_at'] != null);
      expect((run['status'], run['file_count']), ('completed', 1));
      expect(await rows('free_space_journal'), isEmpty);
      expect(await rows('free_space_execution_lock'), isEmpty);
      final log = DevLog.linesInRange(from, DevLog.totalLines).join('\n');
      expect(log, contains('stage=end freed=1 bytes=10'));
      for (final text in ['media-a', 'account-a', 'drive-', 'secret', 'abc']) {
        expect(log, isNot(contains(text)));
      }
    });

    test('journal and run are stored before the system is asked', () async {
      final a = await add('a');
      final list = await shown();
      late Future<List<Map<String, Object?>>> journal, items;
      onRequest = () {
        journal = rows('free_space_journal');
        items = rows('auto_free_run_item');
      };
      await release().run(list, {a});
      expect((await journal).single['source'], 'auto');
      expect((await journal).single['run_id'], isNotNull);
      expect(
        (await items)
            .where((i) => i['outcome'] == 'requested')
            .single['batch_no'],
        1,
      );
    });

    test('a declined request stops the batches after it', () async {
      final ids = {await add('a'), await add('b'), await add('c')};
      final list = await shown();
      approve = false;
      final result = await release(maxUris: 1).run(list, ids);
      expect(requests, hasLength(1));
      expect((result.freed, result.skipped), (0, 3));
      expect(result.stopped, 'user_cancelled');
      expect(album, hasLength(3));
      for (final id in ids) {
        expect(await status(id), FileStatus.found);
      }
      expect(await rows('free_space_journal'), isEmpty);
      // Asking again works.
      approve = true;
      expect((await release().run(await shown(), ids)).freed, 3);
    });

    test('a changed local file is never released, and says why', () async {
      final a = await add('a');
      final b = await add('b');
      final list = await shown();
      local['media-a'] = (size: 4, md5: 'zzz');
      final result = await release().run(list, {a, b});
      expect(requests, [
        ['media-b'],
      ]);
      expect((result.freed, result.skipped), (1, 1));
      expect(await status(a), FileStatus.found);
      final after = await shown();
      expect(after.posts, 0);
      expect(after.blocked.single.reason, 'local_smaller');
      expect(
        autoFreeBlockedReason(after.blocked.single.reason),
        contains('本地文件与云端备份不一致（本地较小）'),
      );
      // Remembered by later lists, until the files agree again.
      expect((await shown()).blocked, hasLength(1));
      expect((await service.scan(historyDb: db)).posts, 0);
      local.clear();
      expect((await service.scan(historyDb: db)).posts, 1);
      expect((await shown()).blocked, isEmpty);
    });

    test('cloud changes after the list skip the whole group', () async {
      final a = await add('a');
      final b = await add('b');
      final c = await add('c');
      final list = await shown();
      trashed.addAll({'drive-xhs:a#1:main', 'drive-post:xhs:b'});
      final result = await release().run(list, {a, b, c});
      expect(requests, [
        ['media-c'],
      ]);
      expect((result.freed, result.skipped), (1, 2));
    });

    test('a new backup version is not what was confirmed', () async {
      final a = await add('a');
      final list = await shown();
      final old = jobs.first;
      jobs[0] = DriveUploadJobStatus(
        assetId: old.assetId,
        mediaId: old.mediaId,
        platform: 'xhs',
        postId: 'a',
        itemIndex: 1,
        role: 'main',
        fileName: 'file',
        mimeType: 'image/jpeg',
        downloadedAt: 1,
        expectedSize: 10,
        uploadedBytes: 10,
        state: old.state,
        driveFileId: 'another-file',
        kind: old.kind,
        md5: 'abc',
      );
      final result = await release().run(list, {a});
      expect(requests, isEmpty);
      expect(result.skipped, 1);
    });

    test('backup switched off between batches stops the rest', () async {
      final ids = {await add('a'), await add('b')};
      final list = await shown();
      onRequest = () => backup = false;
      final result = await release(maxUris: 1).run(list, ids);
      expect(requests, hasLength(1));
      expect((result.freed, result.skipped), (1, 1));
      expect(result.stopped, 'backup_off');
      final run = (await rows(
        'auto_free_run',
      )).singleWhere((r) => r['started_at'] != null);
      expect(run['status'], 'partial');
    });

    test('manual release and the reminder exclude each other', () async {
      final a = await add('a');
      final list = await shown();
      final lock = (await FreeSpaceLock.acquire(db, 'manual'))!;
      final result = await release().run(list, {a});
      expect(result.message, contains('正在进行'));
      expect(requests, isEmpty);
      final manual = await FreeSpaceService.instance.freeSpaceForRecords([
        (await db.getById(a))!,
      ], db: db);
      expect(manual.message, contains('正在进行'));
      await lock.release();
      expect((await release().run(list, {a})).freed, 1);
    });

    test('a lock left by a dead process ends with its lease', () async {
      Future<bool> take(int at) async => (await db.lockFreeSpace(
        owner: 'o$at',
        source: 'auto',
        instance: 'i$at',
        now: at,
        leaseMs: 1000,
      )).acquired;
      expect(await take(5000), isTrue);
      expect(await take(5999), isFalse);
      expect(await take(6000), isTrue);
      // The clock was set back by an hour.
      expect(await take(6000 - Duration.millisecondsPerHour), isTrue);
    });

    test('killed after the approval: the journal settles the run', () async {
      final a = await add('a');
      final list = await shown();
      final runId = await db.startAutoFreeRun(
        'account-a',
        list.revision,
        ruleSnapshot: '{}',
        at: now,
        bytes: 10,
        items: list.assets,
      );
      await db.insertFreeSpaceJournalEntries([
        FreeSpaceJournalEntry(
          assetId: 'xhs:a#1:main',
          mediaId: 'media-a',
          driveFileId: 'drive-xhs:a#1:main',
          platform: 'xhs',
          postId: 'a',
          recordId: a,
          fileKey: '1_true',
          freedAt: now,
          runId: runId,
          groupKey: 'xhs:a#1',
          source: 'auto',
          batchNo: 1,
        ),
      ]);
      album.remove('media-a');
      await FreeSpaceService.instance.recoverJournal(
        db: db,
        canVerifyPresence: true,
        isMediaPresent: (id) async => album.contains(id),
      );
      expect(await status(a), FileStatus.cloudOnly);
      final run = (await rows(
        'auto_free_run',
      )).singleWhere((r) => r['run_id'] == runId);
      expect((run['status'], run['freed_bytes']), ('completed', 10));
      expect(await rows('free_space_journal'), isEmpty);
      expect(requests, isEmpty);
    });

    test('reasons of old posts are counted in the log', () async {
      await add('a', receipt: false);
      await add('b', receipt: false);
      local['media-a'] = (size: 4, md5: 'abc');
      local['media-b'] = (size: 10, md5: 'zzz');
      await add('c', receipt: false);
      local['media-c'] = (size: 12, md5: 'zzz');
      final from = DevLog.totalLines;
      final result = await service.scan(historyDb: db);
      expect(
        {for (final entry in result.blocked) entry.reason},
        {'local_smaller', 'local_md5', 'local_larger'},
      );
      expect(
        DevLog.linesInRange(from, DevLog.totalLines).join(),
        allOf(
          contains('blocked=local_'),
          contains('local_smaller:1'),
          contains('local_md5:1'),
          contains('local_larger:1'),
          contains('local_smaller/after_upload/source_none:1'),
          contains('local_md5/after_upload/source_added_later:1'),
          contains('local_larger/after_upload/source_none:1'),
        ),
      );
      // Not candidates, so not in the counts shown elsewhere.
      expect((await db.autoFreeCandidates('account-a'))?.posts ?? 0, 0);
    });

    test('the background check waits for the app and tries again', () async {
      await add('a');
      var waits = 0, calls = 0;
      final checker = AutoFreeChecker(
        service: AutoFreeService(
          authLoader: () async => DriveAuthState(
            // The second look, inside the scan, finds a signed-out account.
            signedIn: ++calls != 2,
            hasDriveScope: true,
            accountKey: 'account-a',
          ),
          backupEnabled: () async => true,
          snapshotLoader: () async => jobs,
          activePostLoader: () async => {},
          presenceProbe: (_) async => true,
          restoringProbe: (_) => false,
          metadataLoader: metadata,
          md5Loader: md5,
          clock: () => now,
        ),
        db: db,
        notify: (_) async => true,
        dismiss: () async {},
        waitForForeground: () async => ++waits == 1,
        clock: () => now,
      );
      final from = DevLog.totalLines;
      expect(await checker.run(phone(source: 'dev')), 'sent');
      expect(waits, 2);
      final log = DevLog.linesInRange(from, DevLog.totalLines).join('\n');
      expect(log, contains('cause=disconnected notify=skipped reason=changed'));
      expect(log, contains('check_retry source=dev reason=changed'));
    });
  });

  test('a busy database is told by its code, without data', () async {
    sqfliteFfiInit();
    final dir = await Directory.systemTemp.createTemp('b198_busy_');
    Future<Database> open() => databaseFactoryFfi.openDatabase(
      '${dir.path}/x.db',
      options: OpenDatabaseOptions(singleInstance: false),
    );
    final one = await open(), two = await open();
    await one.execute('CREATE TABLE auto_free_run(a TEXT)');
    await two.rawQuery('PRAGMA busy_timeout=1');
    await one.transaction((txn) async {
      await txn.insert('auto_free_run', {'a': 'x'});
      try {
        await two.insert('auto_free_run', {'a': 'secret'});
        fail('not busy');
      } on DatabaseException catch (error) {
        expect(databaseBusy(error), isTrue);
        expect(autoFreeErrorDetail(error), ' code=5 table=auto_free_run');
      }
    });
    // The wrapper lets the first writer finish, then runs once.
    final waiting = BusyRetryDatabase(two);
    var runs = 0;
    late final Future<void> second;
    await one.transaction((txn) async {
      await txn.insert('auto_free_run', {'a': 'y'});
      second = waiting.transaction((txn) async {
        runs++;
        await txn.insert('auto_free_run', {'a': 'z'});
      });
      // Nothing reports a write that is still waiting.
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(runs, 0);
    });
    await second;
    expect(runs, 1);
    expect(await one.query('auto_free_run'), hasLength(3));
    // Writes outside a transaction wait as well, each of them once.
    late final Future<List<Object?>> singles;
    await one.transaction((txn) async {
      await txn.insert('auto_free_run', {'a': 'held'});
      singles = Future.wait<Object?>([
        waiting.insert('auto_free_run', {'a': 'i'}),
        waiting.rawInsert("INSERT INTO auto_free_run VALUES('ri')"),
        waiting.update('auto_free_run', {'a': 'u'}, where: "a = 'x'"),
        waiting.rawUpdate("UPDATE auto_free_run SET a = 'ru' WHERE a = 'y'"),
        waiting.delete('auto_free_run', where: "a = 'z'"),
        waiting.rawDelete("DELETE FROM auto_free_run WHERE a = 'none'"),
        waiting.execute('CREATE TABLE other(a TEXT)'),
      ]);
      // Nothing reports a write that is still waiting.
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(await txn.query('auto_free_run'), hasLength(4));
    });
    final counts = await singles;
    expect(counts.sublist(2, 6), [1, 1, 1, 0]);
    expect(
      {for (final row in await one.query('auto_free_run')) row['a']},
      {'held', 'i', 'ri', 'u', 'ru'},
    );
    // A failure inside a transaction is not repeated.
    await expectLater(
      waiting.transaction((txn) async {
        runs++;
        await txn.rawQuery('SELECT * FROM missing');
      }),
      throwsA(isA<DatabaseException>()),
    );
    expect(runs, 2);
    await one.close();
    await two.close();
    await dir.delete(recursive: true);
  });

  test('batches keep groups whole at the 200 file limit', () {
    final batches = AutoFreeRelease.batchesOf([
      for (var i = 0; i < 199; i++) {'group_key': 'g$i'},
      {'group_key': 'live'},
      {'group_key': 'live'},
      {'group_key': 'last'},
    ], 200);
    expect([for (final batch in batches) batch.length], [199, 2]);
    expect(batches.last, {'live', 'last'});
  });

  test('0 saved days exist in development packages only', () {
    addTearDown(() => AutoFreeRule.development = true);
    expect(const AutoFreeRule(savedDays: 0).valid, isTrue);
    expect(AutoFreeRule.savedDayChoices, [0, 30, 90, 180]);
    AutoFreeRule.development = false;
    expect(const AutoFreeRule(savedDays: 0).valid, isFalse);
    expect(AutoFreeRule.savedDayChoices, [30, 90, 180]);
    expect(AutoFreeRule.fromRow({'saved_days': 0}).savedDays, 90);
  });

  test('developer results name the reason or the stage', () {
    expect(AutoFreeScheduler.outcomeText('sent'), '检查完成，已发通知');
    expect(AutoFreeScheduler.outcomeText('cooldown'), contains('冷却'));
    expect(
      AutoFreeScheduler.outcomeText('error:scan_save'),
      '检查失败，阶段：scan_save',
    );
  });

  group('page', () {
    ({HistoryRecord record, FreeSpaceCandidateItem item}) entry(
      int id,
      String name,
    ) {
      final base = post(name, 1, title: '标题$name');
      return (
        record: HistoryRecord(
          id: id,
          platform: 'xhs',
          postId: name,
          postUrl: base.postUrl,
          title: base.title,
          fileCount: 1,
          createdAt: base.createdAt,
          files: base.files,
        ),
        item: FreeSpaceCandidateItem(
          itemIndex: 1,
          isLive: false,
          isVideo: false,
          files: base.files,
          totalBytes: 120000000,
          coverFile: base.files.first,
        ),
      );
    }

    testWidgets('nothing is ticked at first; the button follows', (
      tester,
    ) async {
      final kept = entry(3, 'c');
      final fake = _FakeRelease();
      await tester.pumpWidget(
        MaterialApp(
          home: AutoFreePreviewPage(
            release: fake,
            initial: AutoFreeScanResult(
              2,
              2,
              240000000,
              0,
              items: [entry(1, 'a'), entry(2, 'b')],
              blocked: [
                (record: kept.record, item: kept.item, reason: 'local_smaller'),
              ],
            ),
          ),
        ),
      );
      await tester.pump();
      FilledButton button() =>
          tester.widget(find.byKey(const Key('auto_free_release')));
      expect(button().onPressed, isNull);
      expect(find.byType(CheckboxListTile), findsNWidgets(2));
      expect(find.byType(PlatformIcon), findsNWidgets(3));
      expect(find.byType(PlatformTag), findsNWidgets(3));
      expect(find.text('暂不能释放'), findsOneWidget);
      expect(find.textContaining('本地较小'), findsOneWidget);
      await tester.tap(find.text('标题a'));
      await tester.pump();
      expect(find.text('释放所选（1 篇帖子 / 1 个文件，约 120 MB）'), findsOneWidget);
      await tester.tap(find.text('标题b'));
      await tester.tap(find.text('标题a'));
      await tester.pump();
      await tester.tap(find.byKey(const Key('auto_free_release')));
      await tester.pump();
      expect(fake.ids, {2});
      expect(find.text('另一项释放正在进行，请稍后再试'), findsOneWidget);
    });
  });

  test('r.rednote.com share links open as xiaohongshu posts', () async {
    SharedPreferences.setMockInitialValues({});
    SiteRegistry.useBuiltin();
    final cases =
        (jsonDecode(
                  File(
                    '../spec/fixtures/xhs/rednote_short_links.json',
                  ).readAsStringSync(),
                )
                as Map)['cases']
            as List;
    for (final entry in cases.cast<Map>()) {
      final input = entry['input'] as String;
      expect(extractLink('看看 $input 复制'), input);
      final site = SiteRegistry.current.match(input)!;
      expect(site.id, 'xhs');
      await resolveAndEnterParse(input, site, (load, canonical) async {
        expect(load, contains('xsec_token=example'));
        expect(canonical, entry['canonical']);
      }, readRedirect: (_) async => entry['location'] as String);
    }
    expect(SiteRegistry.current.match('https://r.rednote.com/'), isNull);
  });
}

class _FakeRelease extends Fake implements AutoFreeRelease {
  Set<int>? ids;
  @override
  Future<AutoFreeReleaseResult> run(
    AutoFreeScanResult shown,
    Set<int> recordIds, {
    FreeSpaceCancelToken? cancel,
    void Function(int batch, int batches)? onBatch,
  }) async {
    ids = recordIds;
    return const AutoFreeReleaseResult(message: '另一项释放正在进行，请稍后再试');
  }
}
