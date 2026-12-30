// The history database of a v1.19.1 install, opened by this version (build 223).
//
// The tables are copied from the v1.19.1 sources and must not follow later
// changes. v1.19.1 already had version 12, so nothing but the opening itself
// touches the data.

import 'dart:convert';
import 'dart:io';

import 'package:easysave/services/auto_free_service.dart';
import 'package:easysave/services/history_db.dart';
import 'package:easysave/services/settings.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _schema1191 = [
  'CREATE TABLE history_records(id INTEGER PRIMARY KEY AUTOINCREMENT,platform TEXT NOT NULL,platform_display_name TEXT,post_id TEXT NOT NULL,author_name TEXT,title TEXT,caption TEXT,ai_label TEXT,ai_label_source TEXT,thumbnail_url TEXT,post_url TEXT NOT NULL UNIQUE,file_count INTEGER NOT NULL,created_at INTEGER NOT NULL,items_json TEXT,files_json TEXT,is_deleted INTEGER DEFAULT 0,download_error TEXT,tags_updated_at INTEGER)',
  'CREATE TABLE IF NOT EXISTS download_delete_barriers(platform TEXT NOT NULL, post_id TEXT NOT NULL, deleted_at INTEGER NOT NULL,PRIMARY KEY(platform, post_id))',
  'CREATE TABLE IF NOT EXISTS removed_posts(platform TEXT NOT NULL, post_id TEXT NOT NULL, PRIMARY KEY(platform, post_id))',
  'CREATE TABLE IF NOT EXISTS resolved_post_links(link_key TEXT PRIMARY KEY, platform TEXT NOT NULL, post_id TEXT NOT NULL)',
  'CREATE TABLE IF NOT EXISTS free_space_journal(asset_id TEXT PRIMARY KEY,media_id TEXT NOT NULL,drive_file_id TEXT NOT NULL,platform TEXT NOT NULL,post_id TEXT NOT NULL,record_id INTEGER NOT NULL,file_key TEXT NOT NULL,freed_at INTEGER NOT NULL)',
  '''CREATE TABLE auto_free_rule(account_key TEXT PRIMARY KEY, enabled INTEGER NOT NULL DEFAULT 0, revision INTEGER NOT NULL DEFAULT 0, weekly_enabled INTEGER NOT NULL DEFAULT 1, low_enabled INTEGER NOT NULL DEFAULT 1, threshold_unit TEXT NOT NULL DEFAULT 'percent', threshold_value REAL NOT NULL DEFAULT 10, charging_wifi_enabled INTEGER NOT NULL DEFAULT 1, saved_days INTEGER NOT NULL DEFAULT 90, backup_days INTEGER NOT NULL DEFAULT 7, updated_at INTEGER NOT NULL)''',
  'CREATE TABLE auto_free_schedule(account_key TEXT PRIMARY KEY, revision INTEGER NOT NULL, last_weekly_scan_at INTEGER, last_charging_scan_at INTEGER, last_low_check_at INTEGER, low_latched INTEGER NOT NULL DEFAULT 0, last_notified_at INTEGER, last_scan_at INTEGER, last_error_code TEXT, pending_run_id TEXT)',
  'CREATE TABLE auto_free_backup_evidence(account_key TEXT NOT NULL, asset_id TEXT NOT NULL, content_version TEXT NOT NULL, drive_file_id TEXT NOT NULL, verified_success_at INTEGER NOT NULL, size INTEGER NOT NULL, md5 TEXT NOT NULL, dependency_kind TEXT NOT NULL, source TEXT NOT NULL, PRIMARY KEY(account_key, asset_id, content_version))',
  'CREATE TABLE auto_free_run(run_id TEXT PRIMARY KEY, account_key TEXT NOT NULL, rule_revision INTEGER NOT NULL, rule_snapshot TEXT NOT NULL, trigger_mask INTEGER NOT NULL, status TEXT NOT NULL, created_at INTEGER NOT NULL, notified_at INTEGER, started_at INTEGER, finished_at INTEGER, estimated_bytes INTEGER, freed_bytes INTEGER, group_count INTEGER, file_count INTEGER, skip_count INTEGER, failure_count INTEGER, unknown_count INTEGER)',
  'CREATE TABLE auto_free_run_item(run_id TEXT NOT NULL, group_key TEXT NOT NULL, record_id INTEGER NOT NULL, item_index INTEGER NOT NULL, asset_id TEXT NOT NULL, media_id TEXT, original_uri TEXT, drive_file_id TEXT, md5 TEXT, size INTEGER, backup_success_at INTEGER, content_version TEXT, selected INTEGER NOT NULL DEFAULT 1, outcome TEXT, reason_code TEXT, batch_no INTEGER, restored_at INTEGER, PRIMARY KEY(run_id, asset_id))',
  'CREATE TABLE auto_free_restore_guard(account_key TEXT NOT NULL, group_key TEXT NOT NULL, content_version TEXT NOT NULL, restored_at INTEGER NOT NULL, source_run_id TEXT NOT NULL, PRIMARY KEY(account_key, group_key))',
  'CREATE TABLE free_space_execution_lock(singleton INTEGER PRIMARY KEY CHECK(singleton=1), owner_run_id TEXT NOT NULL, source TEXT NOT NULL, owner_instance TEXT NOT NULL, lease_until INTEGER NOT NULL, heartbeat INTEGER NOT NULL, phase TEXT NOT NULL)',
  'CREATE TABLE tags(id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT NOT NULL, normalized_name TEXT NOT NULL UNIQUE, created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL, last_used_at INTEGER)',
  'CREATE TABLE post_tags(post_key TEXT NOT NULL, tag_id INTEGER NOT NULL, PRIMARY KEY(post_key, tag_id))',
  'CREATE TABLE IF NOT EXISTS download_tag_receipts(batch_id TEXT PRIMARY KEY, skipped INTEGER NOT NULL)',
  'CREATE INDEX IF NOT EXISTS history_visible_recent ON history_records(is_deleted, created_at DESC, id DESC)',
  'CREATE INDEX IF NOT EXISTS history_post_id_folded ON history_records(LOWER(post_id))',
  'CREATE INDEX auto_free_evidence_date ON auto_free_backup_evidence(account_key, verified_success_at)',
  'CREATE INDEX auto_free_run_account_date ON auto_free_run(account_key, finished_at)',
  'CREATE INDEX auto_free_run_item_group ON auto_free_run_item(run_id, group_key)',
  'CREATE INDEX post_tags_tag_id ON post_tags(tag_id)',
  '''CREATE INDEX history_post_key ON history_records((LOWER(TRIM(platform)) || ':' || post_id))''',
];

const _version1191 = 12;
const _savedAt = 1700000000000;

Future<void> _seed(String path) async {
  final db = await openDatabase(
    path,
    version: _version1191,
    onCreate: (db, _) async {
      for (final sql in _schema1191) {
        await db.execute(sql);
      }
    },
  );
  Map<String, Object?> file(String post, int index, String status) => {
    'filename': '${post}_$index.jpg',
    'saved_at': _savedAt,
    'media_id': '$post$index',
    'item_index': index,
    'is_image': index == 1 ? 1 : 0,
    'status': status,
    'size': 10,
  };
  for (final (post, deleted, status) in [
    ('a', 0, 'found'),
    ('b', 0, 'cloudOnly'),
    ('gone', 1, 'deleted'),
  ]) {
    await db.insert('history_records', {
      'platform': 'xhs',
      'platform_display_name': '小红书',
      'post_id': post,
      'author_name': 'author',
      'title': 'title $post',
      'caption': 'caption $post',
      'post_url': 'https://example.com/$post',
      'file_count': 2,
      'created_at': _savedAt,
      'files_json': jsonEncode([file(post, 1, status), file(post, 2, status)]),
      'is_deleted': deleted,
      'tags_updated_at': 5,
    });
  }
  for (final (id, name) in [(1, '旅行'), (2, '收藏')]) {
    await db.insert('tags', {
      'id': id,
      'name': name,
      'normalized_name': name,
      'created_at': 1,
      'updated_at': 1,
      'last_used_at': 7,
    });
  }
  for (final (post, tag) in [('a', 1), ('a', 2), ('b', 1)]) {
    await db.insert('post_tags', {'post_key': 'xhs:$post', 'tag_id': tag});
  }
  await db.insert('auto_free_rule', {
    'account_key': 'account',
    'enabled': 1,
    'revision': 3,
    'saved_days': 30,
    'backup_days': 5,
    'updated_at': 1,
  });
  await db.insert('removed_posts', {'platform': 'xhs', 'post_id': 'removed'});
  await db.insert('resolved_post_links', {
    'link_key': 'k',
    'platform': 'xhs',
    'post_id': 'a',
  });
  await db.close();
}

Future<Map<String, List<Map<String, Object?>>>> _dump(String path) async {
  final db = await openDatabase(path, readOnly: true, singleInstance: false);
  try {
    return {
      for (final table in [
        'history_records',
        'tags',
        'post_tags',
        'auto_free_rule',
        'removed_posts',
        'resolved_post_links',
      ])
        table: await db.query(table),
    };
  } finally {
    await db.close();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late String path;

  setUp(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await HistoryDb.resetInstanceForTesting();
    dir = await Directory.systemTemp.createTemp('v120_from_1191_');
    path = '${dir.path}/history.db';
    await _seed(path);
  });
  tearDown(() async {
    await HistoryDb.resetInstanceForTesting();
    await dir.delete(recursive: true);
  });

  test('every row of a v1.19.1 history is still there', () async {
    final before = await _dump(path);
    final db = await HistoryDb.instance(dbPath: path);

    final active = await db.getAllActiveForBackup();
    expect({for (final r in active) r.postId}, {'a', 'b'});
    final a = active.singleWhere((r) => r.postId == 'a');
    expect(
      (a.title, a.caption, a.authorName),
      ('title a', 'caption a', 'author'),
    );
    expect([for (final f in a.files) f.mediaId], ['a1', 'a2']);
    expect({for (final f in a.files) f.status}, {FileStatus.found});
    expect(
      {
        for (final f in active.singleWhere((r) => r.postId == 'b').files)
          f.status,
      },
      {FileStatus.cloudOnly},
    );

    await HistoryDb.resetInstanceForTesting();
    expect(await _dump(path), before);
  });

  test('a tag called 收藏 becomes the built-in favourite', () async {
    final db = await HistoryDb.instance(dbPath: path);
    expect(await db.favoritePostKeys(), {'xhs:a'});
  });

  test('the reminder keeps its rule', () async {
    final db = await HistoryDb.instance(dbPath: path);
    final rule = AutoFreeRule.fromRow(await db.loadAutoFreeRule('account'));
    expect((rule.enabled, rule.revision), (true, 3));
    expect((rule.savedDays, rule.backupDays), (30, 5));
  });

  test('changed settings are kept', () async {
    SharedPreferences.setMockInitialValues({
      'driveAutoBackup': true,
      'driveWifiOnly': false,
    });
    final settings = await AppSettings.load();
    expect((settings.driveAutoBackup, settings.driveWifiOnly), (true, false));
  });
}
