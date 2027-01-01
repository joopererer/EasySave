import 'dart:async';
import 'dart:io';

import 'package:easysave/core/dev_log.dart';
import 'package:easysave/pages/auto_free_preview_page.dart';
import 'package:easysave/pages/auto_free_run_page.dart';
import 'package:easysave/pages/mine_page.dart';
import 'package:easysave/pages/storage_usage_page.dart';
import 'package:easysave/pages/upload_queue_page.dart';
import 'package:easysave/services/auto_free_release.dart';
import 'package:easysave/services/auto_free_restore.dart';
import 'package:easysave/services/auto_free_service.dart';
import 'package:easysave/services/drive_backup_state.dart';
import 'package:easysave/services/drive_prototype_service.dart';
import 'package:easysave/services/drive_upload_service.dart';
import 'package:easysave/services/free_space_service.dart';
import 'package:easysave/services/history_db.dart';
import 'package:easysave/services/transfer_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'support/pump_until_ui.dart';

const _account = 'account-a';
const _day = Duration.millisecondsPerDay;

HistoryFile _file(String id, int savedAt, {bool image = true, String? pair}) =>
    HistoryFile(
      filename: '$id.${image ? 'jpg' : 'mp4'}',
      savedAt: savedAt,
      mediaId: 'media-$id',
      itemIndex: 1,
      isImage: image,
      pairId: pair,
      status: FileStatus.found,
      size: 10,
    );

HistoryRecord _post(String id, List<HistoryFile> files, {int? recordId}) =>
    HistoryRecord(
      id: recordId,
      platform: 'xhs',
      postId: id,
      postUrl: 'https://example.com/$id',
      title: '标题$id',
      fileCount: files.length,
      createdAt: DateTime.fromMillisecondsSinceEpoch(files.first.savedAt),
      files: files,
    );

DriveUploadJobStatus _job(
  String post,
  String role, {
  DriveBackupState state = DriveBackupState.done,
  String? reason,
  String media = '',
}) => DriveUploadJobStatus(
  assetId: role == 'post' ? 'post:xhs:$post' : 'xhs:$post#1:$role',
  mediaId: media,
  platform: 'xhs',
  postId: post,
  itemIndex: 1,
  role: role,
  fileName: 'secret-name',
  mimeType: 'image/jpeg',
  downloadedAt: 1,
  expectedSize: 10,
  uploadedBytes: 10,
  state: state,
  reason: reason,
  driveFileId: 'drive-$post-$role',
  kind: role == 'post' ? 'post' : 'media',
  md5: 'abc',
);

TransferJobSnapshot _transfer(
  String asset,
  String state, {
  int at = 1,
  String? failure,
}) => TransferJobSnapshot(
  jobId: 'drive-restore-$at-$asset',
  direction: 'download',
  state: state,
  retryCount: 0,
  category: 'image',
  createdAt: at,
  updatedAt: at,
  driveAssetId: asset,
  restoreFailure: failure,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late HistoryDb db;
  late int savedAt;

  setUp(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await HistoryDb.resetInstanceForTesting();
    dir = await Directory.systemTemp.createTemp('b199_');
    db = await HistoryDb.instance(dbPath: '${dir.path}/history.db');
    savedAt = DateTime.now().millisecondsSinceEpoch - 100 * _day;
  });
  tearDown(() async {
    await HistoryDb.resetInstanceForTesting();
    await dir.delete(recursive: true);
  });

  final auth = DriveAuthState(
    signedIn: true,
    hasDriveScope: true,
    accountKey: _account,
  );

  group('files that differ from Drive', () {
    AutoFreeService service(
      List<DriveUploadJobStatus> jobs, {
      ({int width, int height})? frame,
      int localSize = 10,
    }) => AutoFreeService(
      authLoader: () async => auth,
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
            width: 3000,
            height: 4000,
          ),
      ],
      md5Loader: (_) async => MediaMd5Result(
        ok: true,
        size: localSize,
        md5: localSize == 10 ? 'abc' : 'zzz',
        sidecarRequired: false,
      ),
      frameLoader: (_) async => frame,
    );

    setUp(
      () => db.saveAutoFreeRule(
        _account,
        const AutoFreeRule(enabled: true, backupDays: 0).toRow(),
      ),
    );

    test('a skipped upload shows under 暂不能释放 and in the queue', () async {
      await db.upsert(_post('a', [_file('a', savedAt)]));
      final result = await service([
        _job(
          'a',
          'main',
          state: DriveBackupState.skipped,
          reason: 'local_smaller',
          media: 'media-a',
        ),
        _job('a', 'post'),
      ]).check(historyDb: db);
      expect(result.posts, 0);
      expect(result.blocked.single.reason, 'local_smaller');
      expect(driveDiffersText('local_smaller'), contains('与云端不一致'));
      expect(driveDiffersText('local_md5'), contains('大小相同但内容不同'));
      expect(driveDiffersText('source_missing'), isNull);
    });

    for (final (frame, word) in [
      ((width: 1000, height: 750), 'local_lower'),
      ((width: 4000, height: 3000), 'same'),
      (null, 'unknown'),
    ]) {
      test('old backups are counted by resolution: $word', () async {
        await db.upsert(_post('a', [_file('a', savedAt)]));
        final from = DevLog.totalLines;
        await service(
          [_job('a', 'main', media: 'media-a'), _job('a', 'post')],
          frame: frame,
          localSize: 4,
        ).check(historyDb: db);
        final log = DevLog.linesInRange(from, DevLog.totalLines).join('\n');
        expect(log, contains('resolution=$word:1'));
        for (final text in ['media-a', 'secret', 'drive-a', 'zzz']) {
          expect(log, isNot(contains(text)));
        }
      });
    }
  });

  group('restore', () {
    late Set<String> album;
    late Map<String, String> cloud;
    late List<List<Map<String, Object?>>> requests;
    late List<TransferJobSnapshot> transfers;
    late String? account, reject, byName;
    late int free;
    late String run;

    AutoFreeRestore restore() => AutoFreeRestore(
      openDb: () async => db,
      authLoader: () async => DriveAuthState(
        signedIn: true,
        hasDriveScope: true,
        accountKey: account,
      ),
      metadataLoader: (ids) async => [
        for (final id in ids)
          DriveFileMetadata(
            fileId: id,
            ok: !cloud.containsKey(id),
            status: cloud[id] ?? 'ok',
            size: 10,
            md5Checksum: 'abc',
          ),
      ],
      enqueue: (rows) async {
        requests.add(rows);
        if (reject != null) throw PlatformException(code: reject!);
        return [
          for (final row in rows)
            if (row['present'] != true) 'job',
        ];
      },
      transfers: () async => transfers,
      isPresent: (id) async => album.contains(id),
      findByName: (_) async => byName,
      md5Loader: (_) async =>
          const MediaMd5Result(ok: true, size: 10, md5: 'abc'),
      freeBytes: () async => free,
    );

    Future<String?> start() =>
        restore().start(run, confirmMissingXmp: () async => fail('asked'));

    /// What the transfer service does when a file has been published.
    Future<void> arrives(String post, String role, {String md5 = 'abc'}) async {
      final asset = 'xhs:$post#1:$role';
      await db.recordDriveRestore(
        platform: 'xhs',
        postId: post,
        assetId: asset,
        driveFileId: 'drive-$post-$role',
        mediaId: 'new-$post-$role',
        filename: 'x',
        startedAt: DateTime.now().millisecondsSinceEpoch,
        md5: md5,
      );
      DriveBackupCoordinator.instance.clearRestorePending([asset]);
    }

    Future<Map<String, Object?>> outcomes() async => {
      for (final item in await db.autoFreeRunItems(run))
        item['asset_id'] as String: item['outcome'],
    };
    Future<bool> guarded(String group) => db.autoFreeRestoreProtected(
      _account,
      group,
      DateTime.now().millisecondsSinceEpoch + 89 * _day,
    );

    /// One single image `a` and one live photo `b`, both released.
    setUp(() async {
      album = {};
      cloud = {};
      requests = [];
      transfers = [];
      account = _account;
      reject = byName = null;
      free = 1000000;
      await db.saveAutoFreeRule(
        _account,
        const AutoFreeRule(enabled: true).toRow(),
      );
      await db.upsert(_post('a', [_file('a', savedAt)]));
      await db.upsert(
        _post('b', [
          _file('b', savedAt, pair: 'p'),
          _file('bv', savedAt, image: false, pair: 'p'),
        ]),
      );
      final items = <Map<String, Object?>>[];
      for (final (post, roles) in [
        ('a', {'main': 'a'}),
        ('b', {'main': 'b', 'live_video': 'bv'}),
      ]) {
        final id = (await db.getByPostId(post, platform: 'xhs'))!.id!;
        for (final MapEntry(key: role, value: media) in roles.entries) {
          items.add({
            'group_key': 'xhs:$post#1',
            'record_id': id,
            'item_index': 1,
            'asset_id': 'xhs:$post#1:$role',
            'media_id': 'media-$media',
            'drive_file_id': 'drive-$post-$role',
            'md5': 'abc',
            'size': 10,
            'content_version': 'v1',
          });
        }
        await db.markFilesFreed(
          id,
          driveFileIdsByFileKey: {
            for (final role in roles.keys)
              '1_${role == 'main'}': 'drive-$post-$role',
          },
        );
      }
      run = (await db.startAutoFreeRun(
        _account,
        1,
        ruleSnapshot: '{"saved_days":90,"backup_days":7}',
        at: 5,
        bytes: 30,
        items: items,
      ))!;
      await db.settleAutoFreeItems(run, {
        for (final item in items)
          item['asset_id']! as String: (outcome: 'freed', reason: null),
      });
      await db.finishAutoFreeRun(run, 6);
    });
    tearDown(
      () => DriveBackupCoordinator.instance.clearRestorePending([
        'xhs:a#1:main',
        'xhs:b#1:main',
        'xhs:b#1:live_video',
      ]),
    );

    test('brings back whole groups and protects them for 90 days', () async {
      expect(await start(), isNull);
      expect(requests, hasLength(2));
      expect(requests.last.map((row) => row['role']), ['main', 'live_video']);
      expect((await outcomes()).values.toSet(), {'restoring'});
      expect(await guarded('xhs:a#1'), isFalse);

      await arrives('a', 'main');
      await arrives('b', 'main');
      await arrives('b', 'live_video');
      expect((await outcomes()).values.toSet(), {'restored'});
      final file = (await db.getByPostId('a', platform: 'xhs'))!.files.single;
      expect((file.status, file.mediaId), (FileStatus.found, 'new-a-main'));
      expect(await guarded('xhs:a#1'), isTrue);
      expect(await guarded('xhs:b#1'), isTrue);
      expect(await start(), '没有需要恢复的内容');
      expect(requests, hasLength(2));
      // What the run released stays what it was.
      await db.finishAutoFreeRun(run, 7);
      expect((await db.autoFreeRun(run))!['freed_bytes'], 30);
    });

    test('a retry leaves out what is back already', () async {
      await start();
      await arrives('a', 'main');
      DriveBackupCoordinator.instance.clearRestorePending([
        'xhs:b#1:main',
        'xhs:b#1:live_video',
      ]);
      transfers = [
        _transfer('xhs:b#1:main', 'failed', failure: 'md5_mismatch'),
        _transfer('xhs:b#1:live_video', 'interrupted'),
      ];
      expect(await restore().refresh(run), isEmpty);
      expect((await outcomes())['xhs:b#1:main'], 'restore_failed');
      requests.clear();
      expect(await start(), isNull);
      expect(requests.single.map((row) => row['postId']).toSet(), {'b'});
      // The failed download is still listed next to the new one.
      transfers = [
        _transfer('xhs:b#1:main', 'running', at: 2),
        _transfer('xhs:b#1:live_video', 'waiting_network', at: 2),
        ...transfers,
      ];
      expect((await restore().refresh(run))['xhs:b#1:live_video'], '等待网络');
      expect((await outcomes())['xhs:b#1:main'], 'restoring');
    });

    test('half a live photo on the phone: only the other half', () async {
      final record = (await db.getByPostId('b', platform: 'xhs'))!;
      await db.recoverFreedFiles(record.id!, [
        record.files.first.copyWith(
          status: FileStatus.found,
          mediaId: 'media-b',
        ),
        record.files.last,
      ]);
      album.add('media-b');
      await start();
      final rows = requests.last;
      expect(rows, hasLength(2));
      expect(
        rows.where((row) => row['present'] == true).single['role'],
        'main',
      );
      expect((await outcomes())['xhs:b#1:main'], 'restored');
      expect((await outcomes())['xhs:b#1:live_video'], 'restoring');
      expect(await guarded('xhs:b#1'), isTrue);
    });

    test('an identical file on the phone is linked, not downloaded', () async {
      byName = 'copy';
      album.add('copy');
      await start();
      expect(requests, isEmpty);
      expect((await outcomes()).values.toSet(), {'restored'});
      expect(
        (await db.getByPostId('a', platform: 'xhs'))!.files.single.mediaId,
        'copy',
      );
    });

    test('Drive is checked first; one lost group stops no other', () async {
      cloud['drive-b-live_video'] = 'cloud_not_found';
      await start();
      expect(requests, hasLength(1));
      final items = await db.autoFreeRunItems(run);
      expect(
        items.where((i) => i['reason_code'] == 'cloud_not_found'),
        hasLength(2),
      );
      expect((await outcomes())['xhs:a#1:main'], 'restoring');
    });

    test('another account or a full phone starts nothing', () async {
      account = 'account-b';
      expect(await start(), contains('不是释放时使用的'));
      account = _account;
      free = 31;
      expect(await start(), '手机空间不足，恢复未开始');
      expect(requests, isEmpty);
      free = 1000;
      reject = 'needs_auth';
      expect(await start(), isNull);
      expect((await outcomes()).values.toSet(), {'restore_failed'});
      reject = null;
      requests.clear();
      expect(await start(), isNull);
      expect(requests, hasLength(2));
    });

    test('a file with other content does not count as restored', () async {
      await start();
      await arrives('a', 'main', md5: 'other');
      expect((await outcomes())['xhs:a#1:main'], 'restore_failed');
      expect(await guarded('xhs:a#1'), isFalse);
    });

    test('logs of a restore have counts and short hashes only', () async {
      final from = DevLog.totalLines;
      await start();
      final log = DevLog.linesInRange(
        from,
        DevLog.totalLines,
      ).where((line) => line.contains('stage=restore')).join('\n');
      expect(log, contains('groups=2 queued=2'));
      for (final text in ['xhs:', 'drive-', 'media-', _account, run]) {
        expect(log, isNot(contains(text)));
      }
    });

    testWidgets('the page shows date, rule, results and the way back', (
      tester,
    ) async {
      await tester.runAsync(() async {
        await tester.pumpWidget(
          MaterialApp(
            home: AutoFreeRunPage(
              openDb: () async => db,
              service: AutoFreeService(authLoader: () async => auth),
              restore: restore(),
            ),
          ),
        );
      });
      await pumpUntilUi(
        tester,
        description: 'the page shows the results of the run',
        ready: () => find.textContaining('释放成功 3 个文件').evaluate().isNotEmpty,
        frameDuration: const Duration(milliseconds: 20),
      );
      await tester.pump();
      expect(find.textContaining('释放成功 3 个文件'), findsOneWidget);
      expect(find.textContaining('保存满 90 天，且云端备份满 7 天'), findsOneWidget);
      expect(find.text('图片 1 · 不到 1 MB'), findsOneWidget);
      expect(find.text('实况 1 · 不到 1 MB'), findsOneWidget);
      expect(find.text('已释放'), findsNWidgets(2));
      expect(find.textContaining('从 Drive 恢复本次内容（2 组'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    });
  });

  group('待释放内容', () {
    ({HistoryRecord record, FreeSpaceCandidateItem item}) entry(
      int id,
      String name, {
      bool video = false,
    }) {
      final file = _file(name, 1, image: !video);
      return (
        record: _post(name, [file], recordId: id),
        item: FreeSpaceCandidateItem(
          itemIndex: 1,
          isLive: false,
          isVideo: video,
          files: [file],
          totalBytes: 120000000,
          coverFile: file,
        ),
      );
    }

    AutoFreeScanResult list(
      List<({HistoryRecord record, FreeSpaceCandidateItem item})> items,
    ) => const AutoFreeScanResult(0, 0, 0, 0).withItems(items);

    testWidgets('stays in place after a release and updates changed rows', (
      tester,
    ) async {
      final a = entry(1, 'a'), b = entry(2, 'b', video: true);
      final service = _FakeService();
      await tester.pumpWidget(
        MaterialApp(
          home: AutoFreePreviewPage(
            service: service,
            initial: list([a, b, entry(3, 'c')]),
            release: _FakeRelease({
              'xhs:a#1': null,
              'xhs:b#1': 'user_cancelled',
            }),
          ),
        ),
      );
      expect(find.textContaining('以下内容均已完整备份到 Google Drive'), findsOneWidget);
      expect(find.text('视频 1 · 约 120 MB'), findsOneWidget);
      await tester.tap(find.text('标题a'));
      await tester.tap(find.text('标题b'));
      await tester.pump();
      await tester.tap(find.byKey(const Key('auto_free_release')));
      await tester.pump();
      await tester.pump();
      // The check is still running: the rest of the list is there and usable.
      expect(find.text('标题a'), findsNothing);
      expect(find.text('标题b'), findsOneWidget);
      expect(find.textContaining('上次未释放：你在系统确认中选择了取消'), findsOneWidget);
      expect(find.byKey(const Key('auto_free_refreshing')), findsOneWidget);
      await tester.tap(find.text('标题c'));
      await tester.pump();

      service.answer.complete(list([entry(4, 'd'), entry(3, 'c'), b]));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('auto_free_refreshing')), findsNothing);
      double y(String text) => tester.getTopLeft(find.text(text)).dy;
      expect(y('标题b') < y('标题c') && y('标题c') < y('标题d'), isTrue);
      expect(find.textContaining('释放所选（1 篇帖子'), findsOneWidget);
    });

    testWidgets('a failed update keeps the list', (tester) async {
      final service = _FakeService();
      await tester.pumpWidget(
        MaterialApp(
          home: AutoFreePreviewPage(
            service: service,
            initial: list([entry(1, 'a'), entry(2, 'b')]),
            release: _FakeRelease({'xhs:a#1': null}),
          ),
        ),
      );
      await tester.tap(find.text('标题a'));
      await tester.pump();
      await tester.tap(find.byKey(const Key('auto_free_release')));
      await tester.pump();
      service.answer.completeError(StateError('offline'));
      await tester.pumpAndSettle();
      expect(find.text('标题b'), findsOneWidget);
      expect(find.text('状态更新失败，点按重试'), findsOneWidget);
    });
  });

  test('kinds count a live photo once', () {
    expect(
      autoFreeKinds([
        for (var i = 0; i < 3; i++) (live: false, video: false),
        (live: false, video: true),
        (live: true, video: false),
      ]),
      '图片 3 · 视频 1 · 实况 1',
    );
  });

  testWidgets('storage: only caches that can be made again have a button', (
    tester,
  ) async {
    const channel = MethodChannel('easysave/storage_usage');
    const clearable = [
      'preview',
      'hd',
      'playback',
      'original',
      'cloud',
      'video',
      'freed',
    ];
    final cleared = <Object?>[];
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'clear') {
        cleared.add((call.arguments as Map)['category']);
        return 2048;
      }
      return {
        'bytes': {
          for (final key in [...clearable, 'sites', 'shadow', 'logs'])
            key: 2048,
        },
        'counts': {
          for (final key in [...clearable, 'sites', 'shadow', 'logs']) key: 1,
        },
        'available': 1,
        'skipped': 0,
      };
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    tester.view.physicalSize = const Size(2400, 24000);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const MaterialApp(home: StorageUsagePage()));
    await tester.pump(const Duration(seconds: 6));
    await tester.pumpAndSettle();
    for (final key in clearable) {
      expect(find.byKey(Key('clear_$key')), findsOneWidget);
    }
    for (final key in ['sites', 'shadow', 'logs']) {
      expect(find.byKey(Key('clear_$key')), findsNothing);
    }
    await tester.tap(find.byKey(const Key('clear_freed')));
    await tester.pumpAndSettle();
    expect(find.textContaining('已释放的内容在离线时没有预览'), findsWidgets);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('clear_hd')));
    await tester.pumpAndSettle();
    expect(find.textContaining('重新下载，消耗流量'), findsOneWidget);
    expect(cleared, isEmpty);
    await tester.tap(find.widgetWithText(FilledButton, '清理'));
    await tester.pump(const Duration(seconds: 6));
    expect(cleared, ['hd']);
    await tester.pumpAndSettle();
  });

  test('one file that differs keeps the post from looking backed up', () async {
    final done = _job('a', 'main', media: 'media-a');
    final other = DriveUploadJobStatus.fromMap({
      'assetId': 'xhs:a#2:main',
      'platform': 'xhs',
      'postId': 'a',
      'itemIndex': 2,
      'role': 'main',
      'state': 'skipped',
      'reason': 'local_md5',
      'kind': 'media',
    });
    for (final (jobs, state) in [
      ([done], DriveBackupState.done),
      ([done, other], DriveBackupState.skipped),
    ]) {
      final coordinator = DriveBackupCoordinator.forTest(
        eventStream: const Stream.empty(),
        snapshotLoader: () async => jobs,
        queueStatusLoader: () async =>
            DriveQueueStatus(pausedReason: null, wifiOnly: true),
      );
      await coordinator.ensureInitialized();
      expect(coordinator.statusForPost('xhs', 'a'), state);
      coordinator.dispose();
    }
    final groups = groupAndSortUploadJobs([done, other]);
    expect(groups.completedGroups.single.worstState, DriveBackupState.skipped);
  });

  test('the revision check reports counts and days', () async {
    const channel = MethodChannel('easysave/drive');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    messenger.setMockMethodCallHandler(
      channel,
      (call) async => call.method == 'scanRevisions'
          ? {'files': 900, 'multiple': 3, 'oldestDays': 21, 'failed': 1}
          : null,
    );
    expect(
      await DriveUploadService.scanRevisions(),
      '共 900 个文件，3 个有多个历史版本，最早的版本在 21 天前，1 个未能读取',
    );
  });

  test('a release package has no developer entries', () {
    expect(showParserCheckEntry('1.19.0+199', debug: false), isFalse);
    final before = AutoFreeRule.development;
    addTearDown(() => AutoFreeRule.development = before);
    AutoFreeRule.development = false;
    expect(AutoFreeRule.savedDayChoices, isNot(contains(0)));
    expect(AutoFreeRule.fromRow({'saved_days': 0}).savedDays, 90);
  });
}

class _FakeService extends AutoFreeService {
  final answer = Completer<AutoFreeScanResult>();

  @override
  Future<AutoFreeScanResult> check({
    int? nowMs,
    HistoryDb? historyDb,
    void Function(int done, int total)? onProgress,
    Future<bool> Function()? mayVerify,
    bool Function()? cancelled,
    int triggers = 0,
    Map<int, Set<String>>? only,
  }) => answer.future;
}

class _FakeRelease extends AutoFreeRelease {
  _FakeRelease(this.outcome) : super(service: AutoFreeService());
  final Map<String, String?> outcome;

  @override
  Future<AutoFreeReleaseResult> run(
    AutoFreeScanResult shown,
    Set<int> recordIds, {
    FreeSpaceCancelToken? cancel,
    void Function(int batch, int batches)? onBatch,
  }) async => AutoFreeReleaseResult(freed: 1, skipped: 1, groups: outcome);
}
