// v1.20 (build 213): the panel of the bubble and the share entry offers every
// tag, and restored tags get back a time of use.

import 'package:easysave/background/background_entry.dart'
    show downloadTagToast, nativeDownloadTags;
import 'package:easysave/services/download_manager.dart';
import 'package:easysave/services/history_db.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

HistoryRecord _post(String id, DateTime created, [List<int> saves = const []]) =>
    HistoryRecord(
      platform: 'xhs',
      postId: id,
      postUrl: 'https://example.test/$id',
      fileCount: saves.length,
      createdAt: created,
      files: [
        for (final (i, time) in saves.indexed)
          HistoryFile(
            filename: '$id-$i.jpg',
            savedAt: time,
            itemIndex: i + 1,
            isImage: true,
          ),
      ],
    );

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  const drive = MethodChannel('easysave/drive');
  final day = DateTime.utc(2026, 12, 1);
  final ms = day.millisecondsSinceEpoch;
  late String path;
  late HistoryDb db;

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() async {
    binding.defaultBinaryMessenger.setMockMethodCallHandler(
      drive,
      (_) async => null,
    );
    // The app's own history: only that one is filled in at the start.
    path = '${await getDatabasesPath()}/easysave_history.db';
    db = await HistoryDb.instance();
  });

  tearDown(() async {
    await HistoryDb.resetInstanceForTesting();
    binding.defaultBinaryMessenger.setMockMethodCallHandler(drive, null);
    await databaseFactoryFfi.deleteDatabase(path);
  });

  Future<Map<String, int?>> uses() async => {
    for (final tag in (await db.downloadTagCatalog('xhs:a')).tags)
      tag.name: tag.lastUsedAt,
  };

  /// Works on the file while the history is closed.
  Future<void> whileClosed(Future<void> Function(Database raw) change) async {
    await HistoryDb.resetInstanceForTesting();
    final raw = await databaseFactoryFfi.openDatabase(path);
    await change(raw);
    await raw.close();
    db = await HistoryDb.instance();
  }

  test('offers every tag, by use, then by number of posts', () async {
    for (final id in ['a', 'b', 'c']) {
      await db.upsert(_post(id, day));
    }
    final tags = [
      for (var i = 0; i < 12; i++) await db.createHistoryTag('tag$i'),
    ];
    await db.setHistoryTags({
      'xhs:a': {tags[3].id},
      'xhs:b': {tags[3].id, tags[5].id},
      'xhs:c': {tags[3].id, tags[5].id, tags[7].id},
    });
    final raw = await databaseFactoryFfi.openDatabase(path);
    await raw.update('tags', {'last_used_at': null});
    await raw.update(
      'tags',
      {'last_used_at': 5},
      where: 'id = ?',
      whereArgs: [tags[1].id],
    );

    final catalog = await db.downloadTagCatalog('xhs:a');
    expect(catalog.tags, hasLength(12));
    expect(catalog.tags.take(4).map((t) => t.name), [
      'tag1',
      'tag3',
      'tag5',
      'tag7',
    ]);
    expect(catalog.byPost['xhs:a']!.single.name, 'tag3');
  });

  test('a start fills in the time of tags restored earlier, once', () async {
    await db.upsert(_post('a', day, [ms + 10, ms + 900]));
    await db.upsert(_post('b', day.add(const Duration(seconds: 5))));
    final both = await db.createHistoryTag('both');
    final first = await db.createHistoryTag('first');
    final used = await db.createHistoryTag('used');
    await db.createHistoryTag('alone');
    await db.setHistoryTags({
      'xhs:a': {both.id, first.id, used.id},
      'xhs:b': {both.id},
    });
    await whileClosed((raw) async {
      await raw.update('tags', {'last_used_at': null});
      await raw.update(
        'tags',
        {'last_used_at': 7},
        where: 'id = ?',
        whereArgs: [used.id],
      );
    });
    final expected = {
      'both': ms + 5000,
      // The post was downloaded again after it was first saved.
      'first': ms + 900,
      'used': 7,
      'alone': null,
    };
    expect(await uses(), expected);
    expect((await uses()).keys.last, 'alone');

    await whileClosed((_) async {});
    expect(await uses(), expected);
  });

  test('a restore gives new tags the time their posts were saved', () async {
    await db.upsert(_post('a', day, [ms + 40]));
    await db.upsert(_post('b', day.subtract(const Duration(days: 9))));
    final used = await db.createHistoryTag('used');
    await db.setHistoryTags({
      'xhs:b': {used.id},
    });
    final before = (await uses())['used'];
    await db.applyRestoreTransactionally(
      await db.getAllIncludingDeletedReadOnly(),
      cloudTags: {
        'xhs:a': RestoreTags.parse({
          'schema': 2,
          'tags': ['cloud', 'used'],
          'tagsUpdatedAt': ms,
        })!,
      },
      verifyInTxn: (_) async {},
    );
    expect(await uses(), {'used': before, 'cloud': ms + 40});
  });

  test('a panel choice over the limit of a post is told, not dropped', () async {
    await db.upsert(_post('a', day));
    final tags = [
      for (var i = 0; i < 25; i++) await db.createHistoryTag('tag$i'),
    ];
    final ids = tags.map((t) => t.id).toList();
    final draft = nativeDownloadTags(ids, ids);
    expect(draft.tagIds, ids, reason: 'nothing is lost before the check');

    final batch = DownloadBatch(
      batchId: 'batch',
      album: '',
      postUrl: '',
      platform: 'xhs',
      postId: 'a',
      jobs: [
        DownloadJob(
            key: '1',
            label: '',
            filename: 'a.jpg',
            urls: [],
            isImage: true,
            itemIndex: 1,
          )
          ..state = JobState.done
          ..saved = true
          ..mediaId = '1',
      ],
    )..historyWritten = true;
    expect(downloadTagToast(batch, toasts: true), isNull);
    batch.pendingTags = draft;
    await batch.settleTags(database: db);
    expect((await db.readTagCatalog()).byPost['xhs:a'], hasLength(20));
    for (final toasts in [true, false]) {
      expect(
        downloadTagToast(batch, toasts: toasts),
        '5 个标签未添加（每个帖子最多 20 个）',
      );
    }
  });
}
