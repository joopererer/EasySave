import 'dart:convert';
import 'dart:io';

import 'package:easysave/services/history_db.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

Future<void> seedV11(String path, {bool failMigration = false}) async {
  final db = await openDatabase(
    path,
    version: 11,
    onCreate: (db, _) async {
      await db.execute(
        'CREATE TABLE history_records('
        'id INTEGER PRIMARY KEY AUTOINCREMENT, platform TEXT NOT NULL, '
        'platform_display_name TEXT, post_id TEXT NOT NULL, author_name TEXT, '
        'title TEXT, caption TEXT, ai_label TEXT, ai_label_source TEXT, thumbnail_url TEXT, '
        'post_url TEXT NOT NULL UNIQUE, file_count INTEGER, created_at INTEGER NOT NULL, '
        'items_json TEXT, files_json TEXT, is_deleted INTEGER DEFAULT 0, '
        'download_error TEXT, tags_updated_at INTEGER)',
      );
      await db.execute(
        'CREATE TABLE tags(id INTEGER PRIMARY KEY, name TEXT NOT NULL, '
        'normalized_name TEXT NOT NULL UNIQUE, created_at INTEGER NOT NULL, '
        'updated_at INTEGER NOT NULL, last_used_at INTEGER)',
      );
      await db.execute(
        'CREATE TABLE post_tags(post_key TEXT NOT NULL, tag_id INTEGER NOT NULL, '
        'PRIMARY KEY(post_key, tag_id))',
      );
      await db.execute(
        'CREATE TABLE free_space_journal(asset_id TEXT PRIMARY KEY, '
        'media_id TEXT NOT NULL, drive_file_id TEXT NOT NULL, platform TEXT NOT NULL, '
        'post_id TEXT NOT NULL, record_id INTEGER NOT NULL, file_key TEXT NOT NULL, freed_at INTEGER NOT NULL)',
      );
      await db.insert('history_records', {
        'id': 42,
        'platform': 'xhs',
        'platform_display_name': 'XHS',
        'post_id': 'post',
        'post_url': 'https://example.com/post',
        'file_count': 1,
        'created_at': 100,
        'tags_updated_at': 321,
        'files_json': jsonEncode([
          {
            'item_index': 1,
            'is_image': 1,
            'saved_at': 100,
            'filename': 'test.jpg',
            'status': 'cloudOnly',
            'drive_file_id': 'drive-1',
            'freed_at': 200,
            'md5': 'abc',
            'size': 100,
          },
        ]),
      });
      await db.insert('tags', {
        'id': 7,
        'name': 'Travel',
        'normalized_name': 'travel',
        'created_at': 1,
        'updated_at': 2,
      });
      await db.insert('post_tags', {'post_key': 'xhs:post', 'tag_id': 7});
      await db.insert('free_space_journal', {
        'asset_id': 'xhs:post#1:main',
        'media_id': 'media-1',
        'drive_file_id': 'drive-1',
        'platform': 'xhs',
        'post_id': 'post',
        'record_id': 42,
        'file_key': '1_true',
        'freed_at': 200,
      });
      if (failMigration) {
        await db.execute('CREATE TABLE auto_free_run(conflict TEXT)');
      }
    },
  );
  await db.close();
}

Future<Map<String, List<Map<String, Object?>>>> snapshot(String path) async {
  final raw = await openDatabase(path);
  try {
    return {
      for (final table in [
        'history_records',
        'tags',
        'post_tags',
        'free_space_journal',
      ])
        table: (await raw.query(table))
            .map(
              (row) => Map<String, Object?>.of(row)
                ..remove('run_id')
                ..remove('group_key')
                ..remove('source'),
            )
            .toList(),
    };
  } finally {
    await raw.close();
  }
}

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });
  late Directory dir;
  late String path;
  setUp(() async {
    await HistoryDb.resetInstanceForTesting();
    dir = await Directory.systemTemp.createTemp('v119_history_');
    path = '${dir.path}/history.db';
  });
  tearDown(() async {
    await HistoryDb.resetInstanceForTesting();
    await dir.delete(recursive: true);
  });

  test(
    'v11 to v12 preserves history, tags, cloud references, freed state and journal',
    () async {
      await seedV11(path);
      final before = await snapshot(path);
      final history = await HistoryDb.instance(dbPath: path);
      expect(await history.loadAutoFreeRule('account-a'), isNull);
      await HistoryDb.resetInstanceForTesting();
      expect(await snapshot(path), before);
      final raw = await openDatabase(path);
      expect(await raw.getVersion(), 12);
      expect(await raw.query('auto_free_backup_evidence'), isEmpty);
      await raw.close();
    },
  );

  test(
    'migration error rolls back all partial schema changes and original data',
    () async {
      await seedV11(path, failMigration: true);
      final before = await snapshot(path);
      await expectLater(HistoryDb.instance(dbPath: path), throwsA(anything));
      await HistoryDb.resetInstanceForTesting();
      final raw = await openDatabase(path);
      expect(await raw.getVersion(), 11);
      final newTables = await raw.rawQuery(
        "SELECT name FROM sqlite_master WHERE name IN ('auto_free_rule', 'auto_free_schedule', 'auto_free_backup_evidence')",
      );
      expect(newTables, isEmpty);
      await raw.close();
      expect(await snapshot(path), before);
    },
  );

  test(
    'rules and backup evidence are account scoped and old revisions cannot write',
    () async {
      final history = await HistoryDb.instance(dbPath: path);
      await history.saveAutoFreeRule('a', {'enabled': 1});
      final revision =
          (await history.loadAutoFreeRule('a'))!['revision'] as int;
      final row = {
        'account_key': 'a',
        'asset_id': 'asset',
        'content_version': 'version',
        'drive_file_id': 'drive',
        'verified_success_at': 100,
        'size': 10,
        'md5': 'abc',
        'dependency_kind': 'main',
        'source': 'legacy_verified',
      };
      expect(
        await history.saveAutoFreeEvidenceForRule('a', revision, [row]),
        isTrue,
      );
      expect(await history.autoFreeEvidence('b', 'asset'), isEmpty);
      await history.deactivateOtherAutoFreeAccounts('b');
      expect((await history.loadAutoFreeRule('a'))!['enabled'], 0);
      expect(
        await history.saveAutoFreeEvidenceForRule('a', revision, [row]),
        isFalse,
      );
      expect(
        (await history.autoFreeEvidence(
          'a',
          'asset',
        )).single['verified_success_at'],
        100,
      );
    },
  );
}
