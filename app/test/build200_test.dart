import 'dart:async';
import 'dart:io';

import 'package:easysave/core/dev_log.dart';
import 'package:easysave/pages/auto_free_preview_page.dart';
import 'package:easysave/pages/storage_usage_page.dart';
import 'package:easysave/services/auto_free_service.dart';
import 'package:easysave/services/drive_prototype_service.dart';
import 'package:easysave/services/drive_upload_service.dart';
import 'package:easysave/services/free_space_service.dart';
import 'package:easysave/services/history_db.dart';
import 'package:easysave/widgets/drive_backup_badge.dart';
import 'package:easysave/widgets/history_cards.dart';
import 'package:easysave/widgets/shared.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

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
      size: 5000000,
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('待核对 is neither backed up nor waiting for the user', () {
    final map = <Object?, Object?>{
      'assetId': 'xhs:a#1:main',
      'platform': 'xhs',
      'postId': 'a',
      'itemIndex': 1,
      'role': 'main',
      'state': 'skipped',
      'reason': 'pending_check',
    };
    final job = DriveUploadJobStatus.fromMap(map);
    expect(job.state, DriveBackupState.unchecked);
    expect(DriveBackupBadge.labelFor(job.state), '待核对');
    expect(job.differsFromCloud, isFalse);
    expect(
      DriveBackupState.fromJob('skipped', 'local_md5'),
      DriveBackupState.skipped,
    );
  });

  test('only fewer pixels suggest a compressed replacement', () {
    expect(autoFreeBlockedReason('local_smaller'), '本地文件与云端备份不一致（本地较小），已跳过');
    expect(autoFreeBlockedReason('local_lower'), contains('优化存储空间'));
  });

  group('checks', () {
    late Directory dir;
    late HistoryDb db;
    late int savedAt;
    final jobs = <DriveUploadJobStatus>[];
    final local = <String, int>{};
    ({int width, int height})? frame;
    late AutoFreeService service;

    setUp(() async {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
      await HistoryDb.resetInstanceForTesting();
      dir = await Directory.systemTemp.createTemp('b200_');
      db = await HistoryDb.instance(dbPath: '${dir.path}/history.db');
      savedAt = DateTime.now().millisecondsSinceEpoch - 100 * _day;
      jobs.clear();
      local.clear();
      frame = (width: 3000, height: 4000);
      await db.saveAutoFreeRule(
        _account,
        const AutoFreeRule(enabled: true, backupDays: 0).toRow(),
      );
      service = AutoFreeService(
        authLoader: () async => DriveAuthState(
          signedIn: true,
          hasDriveScope: true,
          accountKey: _account,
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
              size: id.endsWith('-post') ? 10 : 5000000,
              md5Checksum: 'abc',
              width: 3000,
              height: 4000,
            ),
        ],
        md5Loader: (id) async => MediaMd5Result(
          ok: true,
          size: local[id] ?? 5000000,
          md5: local.containsKey(id) ? 'zzz' : 'abc',
          sidecarRequired: false,
        ),
        frameLoader: (_) async => frame,
      );
    });
    tearDown(() async {
      await HistoryDb.resetInstanceForTesting();
      await dir.delete(recursive: true);
    });

    Future<void> add(String id, {DriveBackupState? state}) async {
      await db.upsert(_post(id, [_file(id, savedAt)]));
      jobs.addAll([
        DriveUploadJobStatus.fromMap({
          'assetId': 'xhs:$id#1:main',
          'mediaId': 'media-$id',
          'platform': 'xhs',
          'postId': id,
          'itemIndex': 1,
          'role': 'main',
          'fileName': 'n',
          'mimeType': 'image/jpeg',
          'expectedSize': 5000000,
          'state': state == DriveBackupState.unchecked ? 'skipped' : 'done',
          'reason': state == DriveBackupState.unchecked
              ? 'pending_check'
              : null,
          'driveFileId': 'drive-$id',
          'kind': 'media',
          'md5': 'abc',
        }),
        _job(id, 'post'),
      ]);
    }

    test('a file still to be compared is not offered', () async {
      await add('a', state: DriveBackupState.unchecked);
      await add('b');
      final result = await service.check(historyDb: db);
      expect(result.items.map((e) => e.record.postId), ['b']);
      expect(result.blocked, isEmpty);
    });

    test('reason follows the resolution; the log has counts only', () async {
      await add('a');
      await add('b');
      local['media-a'] = 4999000;
      local['media-b'] = 3000000;
      final from = DevLog.totalLines;
      var result = await service.check(historyDb: db);
      expect(result.blocked.map((b) => b.reason), [
        'local_smaller',
        'local_smaller',
      ]);
      final line = DevLog.linesInRange(
        from,
        DevLog.totalLines,
      ).lastWhere((l) => l.contains('scan_end'));
      expect(line, contains('image/under_10k:1'));
      expect(line, contains('image/over_1m:1'));
      expect(line, isNot(contains('media-a')));

      frame = (width: 1500, height: 2000);
      result = await service.check(historyDb: db);
      expect(result.blocked.map((b) => b.reason).toSet(), {'local_lower'});
      // Remembered with that reason.
      final stored = await service.stored(historyDb: db);
      expect(stored!.result.blocked.map((b) => b.reason).toSet(), {
        'local_lower',
      });
    });

    test('stored rows: what a check found, less what has left', () async {
      expect(await service.stored(historyDb: db), isNull);
      await add('a');
      await add('b');
      final checked = await service.check(historyDb: db);
      final stored = (await service.stored(historyDb: db))!.result;
      expect((stored.posts, stored.files), (2, 2));
      expect(stored.accountKey, checked.accountKey);
      expect(stored.revision, checked.revision);
      Map<String, Object?> key(Map<String, Object?> row) => {
        for (final name in checked.assets.first.keys) name: row[name],
      };
      expect(
        stored.assets.map(key).toList()
          ..sort((a, b) => '${a['asset_id']}'.compareTo('${b['asset_id']}')),
        checked.assets.map(key).toList()
          ..sort((a, b) => '${a['asset_id']}'.compareTo('${b['asset_id']}')),
      );
      expect(stored.assets.first.containsKey('outcome'), isFalse);

      final gone = (await db.getByPostId('a', platform: 'xhs'))!;
      await db.delete(gone.id!);
      expect((await service.stored(historyDb: db))!.result.posts, 1);
      await db.saveAutoFreeRule(
        _account,
        const AutoFreeRule(enabled: true, backupDays: 30).toRow(),
      );
      expect(await service.stored(historyDb: db), isNull);
    });

    test('posts arrive one by one and add up to the whole result', () async {
      for (final id in ['a', 'b', 'c']) {
        await add(id);
      }
      // Old backups must have been verified once.
      await service.check(historyDb: db);
      final seen = <String>[];
      var ended = false;
      final result = await service
          .checkLive(
            historyDb: db,
            onPost: (update) {
              expect(ended, isFalse);
              expect(update.items, hasLength(1));
              expect(update.assets, hasLength(1));
              seen.add(update.postKey);
            },
          )
          .whenComplete(() => ended = true);
      expect(seen, hasLength(3));
      expect(result.posts, 3);
      expect((await service.stored(historyDb: db))!.result.posts, 3);
      // Leaving the page ends the check without losing the stored result.
      final cancelled = await service.checkLive(
        historyDb: db,
        onPost: (_) {},
        cancelled: () => true,
      );
      expect(cancelled.completed, isFalse);
      expect((await service.stored(historyDb: db))!.result.posts, 3);
    });
  });

  group('page', () {
    ({HistoryRecord record, FreeSpaceCandidateItem item}) entry(
      int id,
      String name, {
      String? title,
      String? author,
    }) {
      final file = _file(name, 1);
      return (
        record: HistoryRecord(
          id: id,
          platform: 'xhs',
          postId: name,
          postUrl: 'https://example.com/$name',
          title: title ?? '标题$name',
          authorName: author,
          fileCount: 1,
          createdAt: DateTime(2026),
          files: [file],
        ),
        item: FreeSpaceCandidateItem(
          itemIndex: 1,
          isLive: false,
          isVideo: false,
          files: [file],
          totalBytes: 120000000,
          coverFile: file,
        ),
      );
    }

    AutoFreeScanResult list(
      List<({HistoryRecord record, FreeSpaceCandidateItem item})> items, {
      List<AutoFreeBlockedItem>? blocked,
    }) =>
        const AutoFreeScanResult(0, 0, 0, 0).withItems(items, blocked: blocked);

    AutoFreePostUpdate update(
      ({HistoryRecord record, FreeSpaceCandidateItem item}) e, {
      bool gone = false,
    }) => (
      accountKey: _account,
      revision: 1,
      postKey: e.record.postKey,
      items: gone ? [] : [e],
      blocked: [],
      assets: [],
    );

    Future<void> open(WidgetTester tester, _LiveService service) async {
      await tester.pumpWidget(
        MaterialApp(home: AutoFreePreviewPage(service: service)),
      );
      await tester.pump();
      await tester.pump();
    }

    testWidgets('stored rows at once, then only the changed ones move', (
      tester,
    ) async {
      final a = entry(1, 'a'), b = entry(2, 'b'), c = entry(3, 'c');
      final at = DateTime.now().copyWith(hour: 0, minute: 7);
      final service = _LiveService(
        saved: (result: list([a, b]), at: at.millisecondsSinceEpoch),
      );
      await open(tester, service);
      expect(find.text('上次检查于 00:07，正在更新'), findsOneWidget);
      expect(find.text('标题a'), findsOneWidget);
      await tester.tap(find.text('标题b'));
      await tester.pump();

      service.onPost!(update(a, gone: true));
      service.onPost!(update(c));
      await tester.pump(const Duration(milliseconds: 250));
      await tester.pump();
      expect(find.text('标题a'), findsNothing);
      expect(find.text('标题c'), findsOneWidget);
      expect(find.textContaining('释放所选（1 篇帖子'), findsOneWidget);

      service.answer.complete(list([c, b]));
      await tester.pumpAndSettle();
      expect(find.textContaining('上次检查于'), findsNothing);
      double y(String text) => tester.getTopLeft(find.text(text)).dy;
      expect(y('标题b') < y('标题c'), isTrue);
      expect(find.textContaining('释放所选（1 篇帖子'), findsOneWidget);
    });

    testWidgets('without a stored result posts show as they are found', (
      tester,
    ) async {
      final service = _LiveService();
      await open(tester, service);
      expect(find.byType(CircularProgressIndicator), findsOneWidget);
      service.onPost!(update(entry(1, 'a')));
      await tester.pump();
      expect(find.text('标题a'), findsOneWidget);
      expect(find.byKey(const Key('auto_free_refreshing')), findsOneWidget);
      service.answer.complete(list([]));
      await tester.pumpAndSettle();
      expect(find.text('暂无可释放内容'), findsOneWidget);
    });

    testWidgets('a failed first check offers a retry, a later one the list', (
      tester,
    ) async {
      var service = _LiveService();
      await open(tester, service);
      service.answer.completeError(StateError('offline'));
      await tester.pumpAndSettle();
      expect(find.text('重试'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      service = _LiveService(saved: (result: list([entry(1, 'a')]), at: 1));
      await open(tester, service);
      service.answer.completeError(StateError('offline'));
      await tester.pumpAndSettle();
      expect(find.text('标题a'), findsOneWidget);
      expect(find.text('状态更新失败，点按重试'), findsOneWidget);
    });

    testWidgets('capsule under the title, author alone, blocked rows open', (
      tester,
    ) async {
      final opened = <(String, int)>[];
      final kept = entry(3, 'c');
      await tester.pumpWidget(
        MaterialApp(
          home: AutoFreePreviewPage(
            initial: list(
              [entry(1, 'a'), entry(2, 'b', title: ' ', author: '小林')],
              blocked: [
                (record: kept.record, item: kept.item, reason: 'local_smaller'),
              ],
            ),
            openPost: (record, item) async {
              opened.add((record.postId, item));
              return true;
            },
          ),
        ),
      );
      await tester.pump();
      expect(find.text('小林'), findsOneWidget);
      expect(find.textContaining('· 小红书'), findsNothing);
      expect(find.byType(PlatformTag), findsNWidgets(3));
      expect(find.byType(PlatformIcon), findsNWidgets(3));
      final title = find.text('标题a');
      final capsule = find.byType(PlatformTag).first;
      expect(tester.getTopLeft(capsule).dx, tester.getTopLeft(title).dx);
      expect(
        tester.getTopLeft(capsule).dy,
        greaterThanOrEqualTo(tester.getBottomLeft(title).dy),
      );
      await tester.tap(find.text('标题c'));
      await tester.pumpAndSettle();
      expect(opened, [('c', 1)]);
      expect(find.textContaining('释放所选（'), findsNothing);
    });
  });

  test('a post without title and author still has a name', () {
    expect(
      autoFreeTitle(
        HistoryRecord(
          platform: 'xhs',
          postId: 'a',
          postUrl: '',
          fileCount: 0,
          createdAt: DateTime(2026),
        ),
      ),
      '无标题',
    );
  });

  testWidgets('storage: 清理 stands in the title row next to the name', (
    tester,
  ) async {
    const channel = MethodChannel('easysave/storage_usage');
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      channel,
      (call) async => {
        'bytes': {'hd': 2048},
        'counts': {'hd': 1},
        'available': 1,
        'skipped': 0,
      },
    );
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    tester.view.physicalSize = const Size(1080, 24000);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const MaterialApp(home: StorageUsagePage()));
    await tester.pump(const Duration(seconds: 6));
    await tester.pumpAndSettle();
    final button = find.byKey(const Key('clear_hd'));
    final row = find.ancestor(of: button, matching: find.byType(Row)).first;
    final name = find.descendant(of: row, matching: find.byType(Text)).first;
    expect(
      (tester.getCenter(name).dy - tester.getCenter(button).dy).abs() < 1,
      isTrue,
    );
    expect(tester.getTopLeft(button).dx - tester.getTopRight(name).dx, 0);
  });
}

class _LiveService extends AutoFreeService {
  _LiveService({this.saved});
  final ({AutoFreeScanResult result, int at})? saved;
  final answer = Completer<AutoFreeScanResult>();
  void Function(AutoFreePostUpdate)? onPost;

  @override
  Future<AutoFreeStatus> status() async => const AutoFreeStatus(
    connected: true,
    autoBackup: true,
    rule: AutoFreeRule(enabled: true),
    accountKey: _account,
  );

  @override
  Future<({AutoFreeScanResult result, int at})?> stored({
    HistoryDb? historyDb,
  }) async => saved;

  @override
  Future<AutoFreeScanResult> checkLive({
    required void Function(AutoFreePostUpdate) onPost,
    HistoryDb? historyDb,
    void Function(int done, int total)? onProgress,
    bool Function()? cancelled,
  }) {
    this.onPost = onPost;
    return answer.future;
  }
}
