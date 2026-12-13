part of 'history_db.dart';

const _historyPostKeySql = "(LOWER(TRIM(platform)) || ':' || post_id)";
const _maxHistoryTags = 20;

Future<void> _createHistoryTagTables(DatabaseExecutor db) async {
  await db.execute(
    'CREATE TABLE tags('
    'id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT NOT NULL, '
    'normalized_name TEXT NOT NULL UNIQUE, created_at INTEGER NOT NULL, '
    'updated_at INTEGER NOT NULL, last_used_at INTEGER)',
  );
  await db.execute(
    'CREATE TABLE post_tags(post_key TEXT NOT NULL, tag_id INTEGER NOT NULL, '
    'PRIMARY KEY(post_key, tag_id))',
  );
  await db.execute('CREATE INDEX post_tags_tag_id ON post_tags(tag_id)');
  await db.execute(
    'CREATE INDEX history_post_key ON history_records($_historyPostKeySql)',
  );
}

Future<void> _deleteOrphanPostTags(DatabaseExecutor db) => db.execute(
  'DELETE FROM post_tags WHERE tag_id NOT IN (SELECT id FROM tags) '
  'OR post_key NOT IN (SELECT $_historyPostKeySql FROM history_records)',
);

Future<int> _hardDeleteHistoryPost(Transaction txn, int id) async {
  final rows = await txn.rawQuery(
    'SELECT $_historyPostKeySql AS post_key FROM history_records WHERE id = ?',
    [id],
  );
  if (rows.isEmpty) return 0;
  final key = rows.single['post_key'];
  final deleted = await txn.delete(
    'history_records',
    where: 'id = ?',
    whereArgs: [id],
  );
  await txn.rawDelete(
    'DELETE FROM post_tags WHERE post_key = ? AND NOT EXISTS '
    '(SELECT 1 FROM history_records WHERE $_historyPostKeySql = ?)',
    [key, key],
  );
  return deleted;
}

Future<int?> _historyTagVersion(DatabaseExecutor db, String key) async {
  final rows = await db.rawQuery(
    'SELECT MAX(tags_updated_at) AS version FROM history_records '
    'WHERE $_historyPostKeySql = ?',
    [key],
  );
  return rows.single['version'] as int?;
}

Future<Map<String, int>> _historyTagVersions(DatabaseExecutor db) async {
  final rows = await db.rawQuery(
    'SELECT $_historyPostKeySql AS post_key, MAX(tags_updated_at) AS version '
    'FROM history_records WHERE tags_updated_at IS NOT NULL GROUP BY post_key',
  );
  return {
    for (final row in rows) row['post_key'] as String: row['version'] as int,
  };
}

Future<void> _touchPostTags(Transaction txn, String key, int now) async {
  await txn.rawUpdate(
    'UPDATE history_records SET tags_updated_at = '
    'MAX(COALESCE(tags_updated_at, 0) + 1, ?) WHERE $_historyPostKeySql = ?',
    [now, key],
  );
}

String _historyTagDisplayName(String input) {
  final name = collapseHistoryWhitespace(foldHistoryWidth(input));
  if (name.isEmpty ||
      name.characters.length > 20 ||
      name.contains(RegExp(r'[#@]'))) {
    throw ArgumentError.value(
      input,
      'name',
      'Expected 1–20 characters without # or @',
    );
  }
  return name;
}

class HistoryTag {
  const HistoryTag({
    required this.id,
    required this.name,
    required this.normalizedName,
    this.lastUsedAt,
  });

  final int id;
  final String name;
  final String normalizedName;
  final int? lastUsedAt;

  static HistoryTag _fromRow(Map<String, Object?> row) => HistoryTag(
    id: row['id'] as int,
    name: row['name'] as String,
    normalizedName: row['normalized_name'] as String,
    lastUsedAt: row['last_used_at'] as int?,
  );
}

class HistoryTagCatalog {
  const HistoryTagCatalog({
    this.tags = const [],
    this.byPost = const {},
    this.activeCounts = const {},
  });

  final List<HistoryTag> tags;
  final Map<String, List<HistoryTag>> byPost;
  final Map<int, int> activeCounts;
}

extension HistoryDbTags on HistoryDb {
  Future<HistoryTagCatalog> readTagCatalog() => _db.transaction((txn) async {
    final tags = (await txn.query(
      'tags',
      orderBy: 'normalized_name',
    )).map(HistoryTag._fromRow).toList();
    if (tags.isEmpty) return const HistoryTagCatalog();
    final tagsById = {for (final tag in tags) tag.id: tag};
    final active = {
      for (final row in await txn.rawQuery(
        'SELECT $_historyPostKeySql AS post_key FROM history_records '
        'WHERE is_deleted = 0',
      ))
        row['post_key'] as String,
    };
    final byPost = <String, List<HistoryTag>>{};
    final counts = <int, int>{};
    for (final row in await txn.query(
      'post_tags',
      orderBy: 'post_key, tag_id',
    )) {
      final tag = tagsById[row['tag_id']];
      if (tag == null) continue;
      final key = row['post_key'] as String;
      byPost.putIfAbsent(key, () => []).add(tag);
      if (active.contains(key)) {
        counts.update(tag.id, (n) => n + 1, ifAbsent: () => 1);
      }
    }
    tags.sort((a, b) {
      final count = (counts[b.id] ?? 0).compareTo(counts[a.id] ?? 0);
      return count != 0 ? count : a.normalizedName.compareTo(b.normalizedName);
    });
    return HistoryTagCatalog(tags: tags, byPost: byPost, activeCounts: counts);
  });

  Future<HistoryTag> createHistoryTag(String input) async {
    final name = _historyTagDisplayName(input);
    final key = historyTagKey(name);
    final now = DateTime.now().millisecondsSinceEpoch;
    final id = await _writeTransaction(
      (txn) => txn.insert('tags', {
        'name': name,
        'normalized_name': key,
        'created_at': now,
        'updated_at': now,
      }),
    );
    notifyChanged('create history tag');
    return HistoryTag(id: id, name: name, normalizedName: key);
  }

  /// Replace the selected posts' complete sets, validating the batch atomically.
  Future<void> setHistoryTags(Map<String, Set<int>> tagIdsByPost) async {
    if (tagIdsByPost.isEmpty) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    var changed = false;
    await _writeTransaction((txn) async {
      final knownIds = {
        for (final row in await txn.query('tags', columns: ['id']))
          row['id'] as int,
      };
      for (final entry in tagIdsByPost.entries) {
        final key = entry.key;
        final ids = entry.value;
        if (ids.length > _maxHistoryTags || !knownIds.containsAll(ids)) {
          throw ArgumentError.value(
            ids,
            'tagIds',
            'Expected up to 20 existing tags',
          );
        }
        final rows = await txn.rawQuery(
          'SELECT 1 FROM history_records WHERE $_historyPostKeySql = ? LIMIT 1',
          [key],
        );
        if (rows.isEmpty) {
          throw ArgumentError.value(key, 'postKey', 'Unknown post');
        }
        final previous = {
          for (final row in await txn.query(
            'post_tags',
            columns: ['tag_id'],
            where: 'post_key = ?',
            whereArgs: [key],
          ))
            row['tag_id'] as int,
        };
        if (setEquals(ids, previous)) continue;
        final batch = txn.batch();
        for (final id in previous.difference(ids)) {
          batch.delete(
            'post_tags',
            where: 'post_key = ? AND tag_id = ?',
            whereArgs: [key, id],
          );
        }
        for (final id in ids.difference(previous)) {
          batch.insert('post_tags', {'post_key': key, 'tag_id': id});
          batch.update(
            'tags',
            {'last_used_at': now},
            where: 'id = ?',
            whereArgs: [id],
          );
        }
        await batch.commit(noResult: true);
        await _touchPostTags(txn, key, now);
        changed = true;
      }
    });
    if (changed) notifyChanged('set post tags');
  }

  Future<void> renameHistoryTag(
    int id,
    String input, {
    bool merge = false,
  }) async {
    final name = _historyTagDisplayName(input);
    final key = historyTagKey(name);
    final now = DateTime.now().millisecondsSinceEpoch;
    final changed = await _writeTransaction((txn) async {
      final source = await txn.query('tags', where: 'id = ?', whereArgs: [id]);
      if (source.isEmpty) throw ArgumentError.value(id, 'id', 'Unknown tag');
      if (source.single['name'] == name) return false;
      final matches = await txn.query(
        'tags',
        where: 'normalized_name = ? AND id != ?',
        whereArgs: [key, id],
      );
      final posts = await _tagPostKeys(txn, id);
      if (matches.isEmpty) {
        await txn.update(
          'tags',
          {'name': name, 'normalized_name': key, 'updated_at': now},
          where: 'id = ?',
          whereArgs: [id],
        );
      } else {
        if (!merge) {
          throw ArgumentError.value(input, 'name', 'Tag already exists');
        }
        final target = matches.single;
        final targetId = target['id'] as int;
        await txn.rawInsert(
          'INSERT OR IGNORE INTO post_tags(post_key, tag_id) '
          'SELECT post_key, ? FROM post_tags WHERE tag_id = ?',
          [targetId, id],
        );
        final sourceUsed = source.single['last_used_at'] as int?;
        if (sourceUsed != null &&
            sourceUsed > (target['last_used_at'] as int? ?? 0)) {
          await txn.update(
            'tags',
            {'last_used_at': sourceUsed},
            where: 'id = ?',
            whereArgs: [targetId],
          );
        }
        await _deleteTagRows(txn, id);
      }
      for (final post in posts) {
        await _touchPostTags(txn, post, now);
      }
      return true;
    });
    if (changed) notifyChanged('rename history tag');
  }

  Future<void> deleteHistoryTag(int id) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final removed = await _writeTransaction((txn) async {
      final posts = await _tagPostKeys(txn, id);
      final deleted = await _deleteTagRows(txn, id);
      for (final post in posts) {
        await _touchPostTags(txn, post, now);
      }
      return deleted;
    });
    if (removed > 0) notifyChanged('delete history tag');
  }
}

Future<List<String>> _tagPostKeys(Transaction txn, int id) async => [
  for (final row in await txn.query(
    'post_tags',
    columns: ['post_key'],
    where: 'tag_id = ?',
    whereArgs: [id],
  ))
    row['post_key'] as String,
];

Future<int> _deleteTagRows(Transaction txn, int id) async {
  await txn.delete('post_tags', where: 'tag_id = ?', whereArgs: [id]);
  return txn.delete('tags', where: 'id = ?', whereArgs: [id]);
}
