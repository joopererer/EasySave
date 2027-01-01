// v1.20 (build 214): the built-in 收藏 tag, and automatic release leaving
// favourites alone.

import 'dart:io';

import 'package:easysave/background/background_entry.dart'
    show nativeDownloadTags, newFavoriteTagId;
import 'package:easysave/services/auto_free_release.dart';
import 'package:easysave/services/auto_free_service.dart';
import 'package:easysave/services/drive_prototype_service.dart';
import 'package:easysave/services/drive_upload_service.dart';
import 'package:easysave/services/free_space_service.dart';
import 'package:easysave/services/history_db.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _day = Duration.millisecondsPerDay;

HistoryRecord _post(String id, int savedAt) => HistoryRecord(
  platform: 'xhs',
  postId: id,
  postUrl: 'https://example.com/$id',
  fileCount: 1,
  createdAt: DateTime.fromMillisecondsSinceEpoch(savedAt),
  files: [
    HistoryFile(
      filename: '$id.jpg',
      savedAt: savedAt,
      mediaId: 'media-$id',
      itemIndex: 1,
      status: FileStatus.found,
      size: 10,
    ),
  ],
);

DriveUploadJobStatus _job(String id, int at, {required bool post}) =>
    DriveUploadJobStatus(
      assetId: post ? 'post:xhs:$id' : 'xhs:$id#1:main',
      mediaId: post ? '' : 'media-$id',
      platform: 'xhs',
      postId: id,
      itemIndex: 1,
      role: post ? 'post' : 'main',
      fileName: 'file',
      mimeType: 'image/jpeg',
      downloadedAt: 1,
      expectedSize: 10,
      uploadedBytes: 10,
      state: DriveBackupState.done,
      driveFileId: 'drive-$id-$post',
      kind: post ? 'post' : 'media',
      md5: 'abc',
      uploadSuccessAt: at,
      uploadSuccessAccount: 'account-a',
      uploadSuccessFileId: 'drive-$id-$post',
      uploadSuccessMd5: 'abc',
      uploadSuccessSize: 10,
    );

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  const drive = MethodChannel('easysave/drive');
  late Directory dir;
  late HistoryDb db;
  late int savedAt;

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });
  setUp(() async {
    binding.defaultBinaryMessenger.setMockMethodCallHandler(
      drive,
      (_) async => null,
    );
    await HistoryDb.resetInstanceForTesting();
    dir = await Directory.systemTemp.createTemp('b214_');
    db = await HistoryDb.instance(dbPath: '${dir.path}/history.db');
    savedAt = DateTime.now().millisecondsSinceEpoch - 100 * _day;
    for (final id in ['a', 'b', 'c']) {
      await db.upsert(_post(id, savedAt));
    }
  });
  tearDown(() async {
    await HistoryDb.resetInstanceForTesting();
    binding.defaultBinaryMessenger.setMockMethodCallHandler(drive, null);
    await dir.delete(recursive: true);
  });

  Future<void> mark(Set<String> keys, {bool favorite = true}) =>
      db.setHistoryFavorite(keys, favorite: favorite);
  Future<HistoryTag> favoriteTag() async =>
      (await db.readTagCatalog()).tags.singleWhere((tag) => tag.isFavorite);

  group('the favourite tag', () {
    test('is an ordinary link, reported only where it changed', () async {
      await mark({'xhs:a'});
      final result = await db.setHistoryFavorite({
        'xhs:a',
        'xhs:b',
      }, favorite: true);
      expect(result.changed, {'xhs:b'});
      expect(await db.favoritePostKeys(), {'xhs:a', 'xhs:b'});

      // Undo touches exactly the posts of that change.
      await mark(result.changed, favorite: false);
      expect(await db.favoritePostKeys(), {'xhs:a'});
      expect((await favoriteTag()).name, '收藏');
    });

    test('uses a tag of that name that is already there', () async {
      final own = await db.createHistoryTag('收藏');
      await db.setHistoryTags({
        'xhs:a': {own.id},
      });
      await mark({'xhs:b'});
      expect((await favoriteTag()).id, own.id);
      expect(await db.favoritePostKeys(), {'xhs:a', 'xhs:b'});
    });

    test('cannot be renamed, merged into or deleted', () async {
      await mark({'xhs:a'});
      final favorite = await favoriteTag();
      final other = await db.createHistoryTag('旅行');
      await expectLater(db.renameHistoryTag(favorite.id, '最爱'), throwsArgumentError);
      await expectLater(
        db.renameHistoryTag(favorite.id, '旅行', merge: true),
        throwsArgumentError,
      );
      await expectLater(
        db.renameHistoryTag(other.id, ' 收藏 ', merge: true),
        throwsArgumentError,
      );
      await expectLater(db.deleteHistoryTag(favorite.id), throwsArgumentError);
      expect((await db.readTagCatalog()).tags.map((t) => t.name), ['收藏', '旅行']);
      expect(await db.favoritePostKeys(), {'xhs:a'});
      // Other tags still can.
      await db.renameHistoryTag(other.id, '出行');
      await db.deleteHistoryTag(other.id);
    });

    test('counts towards 20 but not on the card, and full posts are told', () async {
      final tags = [
        for (var i = 0; i < 20; i++) (await db.createHistoryTag('t$i')).id,
      ];
      await db.setHistoryTags({
        'xhs:a': tags.toSet(),
        'xhs:b': tags.take(19).toSet(),
      });
      final result = await db.setHistoryFavorite({
        'xhs:a',
        'xhs:b',
        'xhs:c',
      }, favorite: true);
      expect(result.full, {'xhs:a'});
      expect(result.changed, {'xhs:b', 'xhs:c'});
      final catalog = await db.readTagCatalog();
      expect(catalog.byPost['xhs:b'], hasLength(20));
      expect(catalog.shownTags('xhs:b'), hasLength(19));
      expect(catalog.isFavorite('xhs:b'), isTrue);
      expect(catalog.shownTags('xhs:c'), isEmpty);
    });

    test('comes first everywhere, used or not', () async {
      final used = await db.createHistoryTag('旅行');
      await mark({'xhs:c'});
      await db.setHistoryTags({
        'xhs:a': {used.id},
        'xhs:b': {used.id},
      });
      expect((await db.readTagCatalog()).tags.first.name, '收藏');
      expect((await db.downloadTagCatalog('xhs:a')).tags.first.name, '收藏');
    });

    test('is restored from the post data like any tag', () async {
      await db.applyRestoreTransactionally(
        await db.getAllIncludingDeletedReadOnly(),
        cloudTags: {
          'xhs:a': RestoreTags.parse({
            'schema': 2,
            'tags': ['收藏', '旅行'],
            'tagsUpdatedAt': savedAt,
          })!,
        },
        verifyInTxn: (_) async {},
      );
      expect(await db.favoritePostKeys(), {'xhs:a'});
      expect((await db.readTagCatalog()).shownTags('xhs:a').single.name, '旅行');
    });

    test('is synced by its plain name, which older versions show as a tag', () async {
      await mark({'xhs:a'});
      final raw = await databaseFactoryFfi.openDatabase(
        '${dir.path}/history.db',
        options: OpenDatabaseOptions(singleInstance: false),
      );
      final names = await raw.rawQuery(
        'SELECT name FROM tags JOIN post_tags ON tag_id = id '
        "WHERE post_key = 'xhs:a'",
      );
      final version = await raw.rawQuery(
        "SELECT tags_updated_at AS v FROM history_records WHERE post_id = 'a'",
      );
      await raw.close();
      expect(names.single['name'], '收藏');
      expect(version.single['v'], isNotNull, reason: 'queued for the sync');
    });

    test('picked in the native panel before it exists creates it', () async {
      final draft = nativeDownloadTags([newFavoriteTagId, 99], [
        newFavoriteTagId,
      ]);
      await db.appendDownloadTags('xhs:a', 'batch', draft);
      expect(await db.favoritePostKeys(), {'xhs:a'});
    });
  });

  group('automatic release', () {
    late List<DriveUploadJobStatus> jobs;
    late AutoFreeService service;
    late List<List<String>> released;

    Future<List<DriveFileMetadata>> metadata(List<String> ids) async => [
      for (final id in ids)
        DriveFileMetadata(
          fileId: id,
          ok: true,
          status: 'ok',
          size: 10,
          md5Checksum: 'abc',
        ),
    ];

    setUp(() async {
      jobs = [
        for (final id in ['a', 'b'])
          for (final post in [false, true]) _job(id, savedAt, post: post),
      ];
      released = [];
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
        metadataLoader: metadata,
        md5Loader: (_) async => MediaMd5Result(
          ok: true,
          size: 10,
          md5: 'abc',
          sidecarRequired: false,
        ),
      );
      await db.saveAutoFreeRule(
        'account-a',
        const AutoFreeRule(enabled: true, backupDays: 0).toRow(),
      );
    });

    AutoFreeRelease release({Future<void> Function()? whileAsking}) =>
        AutoFreeRelease(
          service: service,
          openDb: () async => db,
          release: (records, items, run, cancel) async {
            released.add([for (final record in records) record.postId]);
            return const FreeSpaceResult();
          },
          metadataLoader: (ids) async {
            await whileAsking?.call();
            return metadata(ids);
          },
          notify: (_) async {},
          recover: (_) async {},
        );

    test('does not offer favourites, stored lists included', () async {
      expect((await service.check(historyDb: db)).posts, 2);
      expect((await service.stored(historyDb: db))!.result.posts, 2);
      await mark({'xhs:a'});
      final stored = (await service.stored(historyDb: db))!.result;
      expect(stored.items.map((i) => i.record.postId), ['b']);
      expect((await db.autoFreeCandidates('account-a'))!.posts, 1);
      final list = await service.check(historyDb: db);
      expect(list.items.map((i) => i.record.postId), ['b']);

      await mark({'xhs:a'}, favorite: false);
      expect((await service.check(historyDb: db)).posts, 2);
    });

    test('leaves a post alone that was marked after the list was shown', () async {
      final list = await service.check(historyDb: db);
      final ids = {for (final item in list.items) item.record.id!};
      expect(ids, hasLength(2));
      await mark({'xhs:a'});
      final result = await release().run(list, ids);
      expect(released, [
        ['b'],
      ]);
      expect(result.groups['xhs:a#1'], autoFreeFavorite);
      expect(autoFreeSkipText(autoFreeFavorite), '已收藏，自动释放会跳过');
    });

    test('looks once more right before the system is asked', () async {
      final list = await service.check(historyDb: db);
      final ids = {for (final item in list.items) item.record.id!};
      final result = await release(
        whileAsking: () => mark({'xhs:a', 'xhs:b'}),
      ).run(list, ids);
      expect(released, isEmpty);
      expect(result.groups.values.toSet(), {autoFreeFavorite});
    });
  });
}
