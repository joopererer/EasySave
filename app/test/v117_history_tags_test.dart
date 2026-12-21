import 'dart:io';

import 'package:easysave/services/clipboard_guard.dart' show linkKey;
import 'package:easysave/services/history_db.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

HistoryRecord _post(String id, {String platform = 'xhs', String? url}) =>
    HistoryRecord(
      platform: platform,
      postId: id,
      postUrl: url ?? 'https://www.xiaohongshu.com/explore/$id',
      fileCount: 0,
      createdAt: DateTime(2026, 12, 12),
    );

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  late Directory dir;
  late String path;
  setUp(() async {
    HistoryDb.resetInstanceForTesting();
    final build = await Directory('build').create(recursive: true);
    dir = await build.createTemp('history_tags_');
    path = '${dir.path}/history.db';
  });
  tearDown(() async {
    if (await File(path).exists()) {
      final raw = await openDatabase(path);
      await raw.close();
    }
    HistoryDb.resetInstanceForTesting();
    await dir.delete(recursive: true);
  });

  test('fresh install creates the v11 tables and a NULL version', () async {
    final db = await HistoryDb.instance(dbPath: path);
    await db.upsert(_post('A'));
    final raw = await openDatabase(path);
    expect(await raw.getVersion(), 12);
    final tables = await raw.rawQuery(
      "SELECT name FROM sqlite_master WHERE name IN ('tags', 'post_tags', 'post_tags_tag_id')",
    );
    expect(
      tables.map((row) => row['name']),
      unorderedEquals(['tags', 'post_tags', 'post_tags_tag_id']),
    );
    expect((await db.getByPostId('A'))!.tagsUpdatedAt, isNull);
  });

  test(
    'v10 migration preserves existing records and leaves their tag version NULL',
    () async {
      final raw = await openDatabase(
        path,
        version: 10,
        onCreate: (db, _) async {
          await db.execute(
            'CREATE TABLE history_records(id INTEGER PRIMARY KEY AUTOINCREMENT, '
            'platform TEXT NOT NULL, platform_display_name TEXT, post_id TEXT NOT NULL, '
            'author_name TEXT, title TEXT, caption TEXT, ai_label TEXT, ai_label_source TEXT, '
            'thumbnail_url TEXT, post_url TEXT NOT NULL UNIQUE, file_count INTEGER, '
            'created_at INTEGER NOT NULL, items_json TEXT, files_json TEXT, '
            'is_deleted INTEGER DEFAULT 0, download_error TEXT)',
          );
          await db.insert(
            'history_records',
            _post('Old').toMap()..remove('tags_updated_at'),
          );
        },
      );
      await raw.close();
      final db = await HistoryDb.instance(dbPath: path);
      final old = (await db.getByPostId('Old'))!;
      expect(old.postId, 'Old');
      expect(old.tagsUpdatedAt, isNull);
      expect((await db.readTagCatalog()).tags, isEmpty);
    },
  );

  test(
    'upsert, reinsert and restore keep canonical key associations and versions',
    () async {
      final db = await HistoryDb.instance(dbPath: path);
      final post = _post('CaseSensitive');
      await db.upsert(post);
      final tag = await db.createHistoryTag('Travel');
      await db.setHistoryTags({
        post.postKey: {tag.id},
      });
      final before = (await db.getByPostId(post.postId))!;
      await db.upsert(post);
      expect(
        (await db.getByPostId(post.postId))!.tagsUpdatedAt,
        before.tagsUpdatedAt,
      );
      await db.reinsert(post);
      final reinserted = (await db.getByPostId(post.postId))!;
      expect(reinserted.id, isNot(before.id));
      expect(reinserted.tagsUpdatedAt, before.tagsUpdatedAt);
      await db.applyRestoreTransactionally(
        [post],
        verifyInTxn: (written) async {
          expect(written.single.tagsUpdatedAt, before.tagsUpdatedAt);
        },
      );
      final catalog = await db.readTagCatalog();
      expect(catalog.byPost[post.postKey]?.single.id, tag.id);
      expect(post.postKey, 'xhs:CaseSensitive');
    },
  );

  test(
    'physical deletes and label deletes remove links transactionally',
    () async {
      final db = await HistoryDb.instance(dbPath: path);
      final posts = [_post('A'), _post('B'), _post('C')];
      for (final post in posts) {
        await db.upsert(post);
      }
      final shared = await db.createHistoryTag('Shared');
      final other = await db.createHistoryTag('Other');
      await db.setHistoryTags({
        for (final post in posts) post.postKey: {shared.id, other.id},
      });
      final a = (await db.getByPostId('A'))!;
      final b = (await db.getByPostId('B'))!;
      await db.delete(a.id!);
      expect((await db.readTagCatalog()).activeCounts[shared.id], 2);
      expect((await db.readTagCatalog()).byPost[a.postKey]?.length, 2);

      final raw = await openDatabase(path);
      await raw.execute(
        "CREATE TRIGGER reject_tag_delete BEFORE DELETE ON tags BEGIN SELECT RAISE(ABORT, 'stop'); END",
      );
      await expectLater(
        db.deleteHistoryTag(shared.id),
        throwsA(isA<DatabaseException>()),
      );
      expect((await db.readTagCatalog()).byPost[a.postKey]?.length, 2);
      await raw.execute('DROP TRIGGER reject_tag_delete');
      await db.deleteHistoryTag(shared.id);
      expect((await db.readTagCatalog()).byPost[a.postKey]?.map((t) => t.id), [
        other.id,
      ]);

      await db.delete(a.id!);
      await db.permanentlyDelete(b.id!);
      expect((await db.readTagCatalog()).byPost.keys, ['xhs:C']);
      await db.clear();
      expect(await raw.query('post_tags'), isEmpty);
    },
  );

  test(
    'onOpen removes missing tag IDs and missing post keys, retaining soft-deleted posts',
    () async {
      final db = await HistoryDb.instance(dbPath: path);
      final post = _post('A');
      await db.upsert(post);
      final tag = await db.createHistoryTag('Local');
      await db.setHistoryTags({
        post.postKey: {tag.id},
      });
      await db.delete((await db.getByPostId('A'))!.id!);
      final raw = await openDatabase(path);
      await raw.insert('post_tags', {'post_key': post.postKey, 'tag_id': 999});
      await raw.insert('post_tags', {
        'post_key': 'xhs:missing',
        'tag_id': tag.id,
      });
      await raw.close();
      HistoryDb.resetInstanceForTesting();
      final reopened = await HistoryDb.instance(dbPath: path);
      expect(
        (await reopened.readTagCatalog()).byPost[post.postKey]?.single.id,
        tag.id,
      );
      final inspected = await openDatabase(path);
      expect(await inspected.query('post_tags'), [
        {'post_key': post.postKey, 'tag_id': tag.id},
      ]);
    },
  );

  test('tag normalization, case-only rename, merge and 20-tag limit', () async {
    final db = await HistoryDb.instance(dbPath: path);
    final post = _post('A');
    await db.upsert(post);
    final tag = await db.createHistoryTag('  Ｔravel　　Ｃafé  ');
    expect(tag.name, 'Travel Café');
    expect(tag.normalizedName, 'travel café');
    await expectLater(
      db.createHistoryTag('travel café'),
      throwsA(isA<DatabaseException>()),
    );
    for (final invalid in [
      '',
      '　 ',
      '＃topic',
      '＠user',
      List.filled(21, '字').join(),
    ]) {
      await expectLater(db.createHistoryTag(invalid), throwsArgumentError);
    }
    await db.createHistoryTag(List.filled(20, '👩‍💻').join());
    final other = await db.createHistoryTag('Other');
    await db.setHistoryTags({
      post.postKey: {tag.id, other.id},
    });
    final old = (await db.getByPostId('A'))!.tagsUpdatedAt!;
    await db.renameHistoryTag(tag.id, 'TRAVEL CAFÉ');
    expect((await db.getByPostId('A'))!.tagsUpdatedAt, greaterThan(old));
    final renamed = (await db.readTagCatalog()).tags.firstWhere(
      (t) => t.id == tag.id,
    );
    expect(renamed.name, 'TRAVEL CAFÉ');
    await db.renameHistoryTag(other.id, 'Travel Café', merge: true);
    expect((await db.readTagCatalog()).byPost[post.postKey]?.single.id, tag.id);
    final ids = {tag.id};
    for (var i = 0; i < 20; i++) {
      ids.add((await db.createHistoryTag('Tag $i')).id);
    }
    await db.setHistoryTags({post.postKey: ids.take(20).toSet()});
    await expectLater(
      db.setHistoryTags({post.postKey: ids}),
      throwsArgumentError,
    );
    expect((await db.readTagCatalog()).byPost[post.postKey], hasLength(20));
  });

  test(
    'link lookup prioritizes an exact URL and isolates platform aliases',
    () async {
      final db = await HistoryDb.instance(dbPath: path);
      final reel = _post(
        'AbC',
        platform: 'instagram',
        url: 'https://www.instagram.com/reel/AbC/',
      );
      final other = _post('AbC');
      await db.upsert(other);
      await db.upsert(reel);
      final raw = await openDatabase(path);
      const short = 'https://xhslink.com/a/saved';
      for (final link in [short, reel.postUrl]) {
        await raw.insert('resolved_post_links', {
          'link_key': linkKey(link),
          'platform': 'xhs',
          'post_id': 'AbC',
        });
      }
      expect(await db.findSavedPostKeyByLink(reel.postUrl), reel.postKey);
      expect(await db.findSavedPostKeyByLink(short), other.postKey);
    },
  );
}
