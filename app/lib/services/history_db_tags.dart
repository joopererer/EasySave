part of 'history_db.dart';

const _historyPostKeySql = "(LOWER(TRIM(platform)) || ':' || post_id)";
const historyTagLimit = 20;

/// The built-in tag of favourites (v1.20 build 214). It is an ordinary row, so
/// sync, search and restore treat it like any other tag, but it cannot be
/// renamed, merged or deleted. An existing tag of this name is used as it is.
const historyFavoriteTag = '收藏';

/// Favourites first, the rest in the given order.
List<HistoryTag> _favoriteFirst(List<HistoryTag> tags) => [
  ...tags.where((tag) => tag.isFavorite),
  ...tags.where((tag) => !tag.isFavorite),
];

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

/// Gives tags without a time of use the latest time one of their posts was
/// saved. Restored tags come without one. Tags of no post stay without.
Future<void> _fillTagUseTimes(DatabaseExecutor db) async {
  final rows = await db.rawQuery(
    'SELECT tags.id AS tag_id, history_records.created_at AS created_at, '
    'history_records.files_json AS files_json FROM tags '
    'JOIN post_tags ON post_tags.tag_id = tags.id '
    'JOIN history_records ON $_historyPostKeySql = post_tags.post_key '
    'WHERE COALESCE(tags.last_used_at, 0) <= 0',
  );
  final latest = <int, int>{};
  for (final row in rows) {
    final id = row['tag_id'] as int;
    final time = max(
      (row['created_at'] as num).toInt(),
      _latestFileSave(row['files_json'] as String?),
    );
    if (time > (latest[id] ?? 0)) latest[id] = time;
  }
  for (final entry in latest.entries) {
    await db.rawUpdate(
      'UPDATE tags SET last_used_at = ? '
      'WHERE id = ? AND COALESCE(last_used_at, 0) <= 0',
      [entry.value, entry.key],
    );
  }
}

int _latestFileSave(String? filesJson) {
  if (filesJson == null) return 0;
  try {
    var latest = 0;
    for (final file in jsonDecode(filesJson) as List) {
      final time = (file as Map)['saved_at'];
      if (time is num && time > latest) latest = time.toInt();
    }
    return latest;
  } catch (_) {
    // The time of the post itself is still known.
    return 0;
  }
}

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

String normalizeHistoryTagName(String input) {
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

class HistoryTagLimitException implements Exception {
  const HistoryTagLimitException(this.postKeys);

  final Set<String> postKeys;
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

  bool get isFavorite => normalizedName == historyFavoriteTag;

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
    this.activePostKeys = const {},
  });

  final List<HistoryTag> tags;
  final Map<String, List<HistoryTag>> byPost;
  final Map<int, int> activeCounts;
  final Set<String> activePostKeys;

  bool isFavorite(String postKey) =>
      byPost[postKey]?.any((tag) => tag.isFavorite) ?? false;

  /// The tags a card names or counts; favourites have the star instead.
  List<HistoryTag> shownTags(String postKey) => [
    for (final tag in byPost[postKey] ?? const <HistoryTag>[])
      if (!tag.isFavorite) tag,
  ];

  bool sameLinksAs(HistoryTagCatalog other) =>
      tags.length == other.tags.length &&
      byPost.length == other.byPost.length &&
      tags.indexed.every(
        (e) =>
            e.$2.id == other.tags[e.$1].id && e.$2.name == other.tags[e.$1].name,
      ) &&
      mapEquals(activeCounts, other.activeCounts) &&
      byPost.entries.every(
        (e) => listEquals(
          [for (final tag in e.value) tag.id],
          [for (final tag in other.byPost[e.key] ?? const <HistoryTag>[]) tag.id],
        ),
      );
}

/// Positive IDs reference existing tags. Negative entries reference draft
/// names by -(index + 1), preserving taps across both kinds.
class DownloadTagDraft {
  const DownloadTagDraft._(this.order, this.newTagNames);
  static const empty = DownloadTagDraft._([], []);
  final List<int> order;
  final List<String> newTagNames;
  List<int> get tagIds => order.where((id) => id > 0).toList();

  factory DownloadTagDraft.fromChoices(Iterable<Object> choices) {
    final names = <String>[];
    final order = <int>[];
    for (final choice in choices) {
      if (choice is int && choice > 0) {
        order.add(choice);
      } else if (choice is String) {
        names.add(normalizeHistoryTagName(choice));
        order.add(-names.length);
      }
    }
    return DownloadTagDraft._(
      List.unmodifiable(order),
      List.unmodifiable(names),
    );
  }

  Map<String, Object> toJson() => {'order': order, 'newTagNames': newTagNames};
  factory DownloadTagDraft.fromJson(Map? json) {
    if (json == null) return empty;
    final names = (json['newTagNames'] as List).cast<String>();
    return DownloadTagDraft.fromChoices([
      for (final id in (json['order'] as List).cast<int>())
        if (id > 0) id else if (id < 0 && -id <= names.length) names[-id - 1],
    ]);
  }
}

String downloadTagLimitMessage(int n) => '$n 个标签未添加（每个帖子最多 20 个）';

enum DownloadTagReason {
  none,
  applied,
  unchanged,
  deleted,
  limit,
  replay,
  failed,
  canceled,
  incomplete,
}

void logDownloadTags(
  DownloadTagReason reason, {
  int applied = 0,
  int unchanged = 0,
  int skipped = 0,
}) {
  unawaited(
    DevLog.write(
      'V16DL',
      'download_tags applied=$applied unchanged=$unchanged skipped=$skipped reason=${reason.name}',
    ),
  );
}

extension HistoryDbTags on HistoryDb {
  /// Every tag, the last used first. Tags without a time of use follow, by the
  /// number of their posts.
  Future<HistoryTagCatalog> downloadTagCatalog(
    String key,
  ) async => _db.transaction((txn) async {
    final rows = (await txn.rawQuery(
      'SELECT tags.* FROM tags LEFT JOIN '
      '(SELECT tag_id, COUNT(*) AS posts FROM post_tags GROUP BY tag_id) used '
      'ON used.tag_id = tags.id ORDER BY COALESCE(tags.last_used_at, 0) DESC, '
      'COALESCE(used.posts, 0) DESC, tags.id DESC',
    )).map(HistoryTag._fromRow).toList();
    final tags = _favoriteFirst(rows);
    final ids = (await txn.query(
      'post_tags',
      columns: ['tag_id'],
      where: 'post_key = ?',
      whereArgs: [key],
    )).map((r) => r['tag_id']).toSet();
    return HistoryTagCatalog(
      tags: tags,
      byPost: {key: tags.where((t) => ids.contains(t.id)).toList()},
    );
  });

  /// Commit the receipt with the links. A replay after a crash must not
  /// restore a tag the user has since removed.
  Future<int> appendDownloadTags(
    String postKey,
    String batchId,
    DownloadTagDraft draft,
  ) async {
    if (draft.order.isEmpty) {
      logDownloadTags(DownloadTagReason.none);
      return 0;
    }
    var applied = 0;
    var unchanged = 0;
    var deleted = 0;
    var replay = false;
    var changed = false;
    final skipped = await _writeTransaction((txn) async {
      await txn.execute(
        'CREATE TABLE IF NOT EXISTS download_tag_receipts('
        'batch_id TEXT PRIMARY KEY, skipped INTEGER NOT NULL)',
      );
      final receipt = await txn.query(
        'download_tag_receipts',
        where: 'batch_id = ?',
        whereArgs: [batchId],
      );
      if (receipt.isNotEmpty) {
        replay = true;
        return receipt.single['skipped'] as int;
      }
      final previous = await _readPostTagIds(txn, postKey);
      final next = {...previous};
      final now = DateTime.now().millisecondsSinceEpoch;
      final seen = <String>{};
      var overflow = 0;
      for (final ref in draft.order) {
        final name = ref < 0 ? draft.newTagNames[-ref - 1] : null;
        final rows = await txn.query(
          'tags',
          where: name == null ? 'id = ?' : 'normalized_name = ?',
          whereArgs: [name == null ? ref : historyTagKey(name)],
        );
        if (rows.isEmpty && name == null) {
          deleted++;
          continue;
        }
        final id = rows.isEmpty ? null : rows.single['id'] as int;
        final key = rows.isEmpty
            ? historyTagKey(name!)
            : rows.single['normalized_name'] as String;
        if (!seen.add(key)) continue;
        if (previous.contains(id)) {
          unchanged++;
          continue;
        }
        if (next.length >= historyTagLimit) {
          overflow++;
          continue;
        }
        next.add(
          id ??
              await txn.insert('tags', {
                'name': name,
                'normalized_name': key,
                'created_at': now,
                'updated_at': now,
              }),
        );
      }
      applied = next.length - previous.length;
      changed = await _writePostTagIds(txn, postKey, previous, next, now);
      await txn.insert('download_tag_receipts', {
        'batch_id': batchId,
        'skipped': overflow,
      });
      return overflow;
    });
    logDownloadTags(
      replay
          ? DownloadTagReason.replay
          : skipped > 0
          ? DownloadTagReason.limit
          : deleted > 0
          ? DownloadTagReason.deleted
          : applied > 0
          ? DownloadTagReason.applied
          : DownloadTagReason.unchanged,
      applied: applied,
      unchanged: unchanged,
      skipped: replay ? draft.order.length : skipped + deleted,
    );
    if (changed) _tagsChanged('append download tags', [postKey]);
    return skipped;
  }

  void _tagsChanged(String reason, Iterable<String> keys) {
    notifyChanged(reason);
    if (!isShadowInstance ||
        identical(this, HistoryDb._readyInstances[HistoryDb._defaultKey])) {
      unawaited(DriveUploadService.notifyPostTagsChanged(keys));
    }
  }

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
    return HistoryTagCatalog(
      tags: _favoriteFirst(tags),
      byPost: byPost,
      activeCounts: counts,
      activePostKeys: active,
    );
  });

  /// The posts marked as favourites, deleted ones included.
  Future<Set<String>> favoritePostKeys() async => {
    for (final row in await _db.rawQuery(
      'SELECT post_tags.post_key AS post_key FROM post_tags '
      'JOIN tags ON tags.id = post_tags.tag_id WHERE tags.normalized_name = ?',
      [historyFavoriteTag],
    ))
      row['post_key'] as String,
  };

  /// Marks or unmarks [postKeys] and returns the posts that changed, so the
  /// change can be undone exactly. Posts that already carry
  /// [historyTagLimit] tags are left out and returned as `full`.
  Future<({Set<String> changed, Set<String> full})> setHistoryFavorite(
    Set<String> postKeys, {
    required bool favorite,
  }) async {
    final marked = await favoritePostKeys();
    var changed = {
      for (final key in postKeys)
        if (marked.contains(key) != favorite) key,
    };
    var full = <String>{};
    if (changed.isEmpty) return (changed: changed, full: full);
    if (!favorite) {
      final rows = await _db.query(
        'tags',
        columns: ['id'],
        where: 'normalized_name = ?',
        whereArgs: [historyFavoriteTag],
      );
      await applyHistoryTagEdits(
        changed,
        addIds: const {},
        removeIds: {for (final row in rows) row['id'] as int},
        newNames: const [],
      );
      return (changed: changed, full: full);
    }
    Future<void> add() => applyHistoryTagEdits(
      changed,
      addIds: const {},
      removeIds: const {},
      newNames: const [historyFavoriteTag],
    );
    try {
      await add();
    } on HistoryTagLimitException catch (error) {
      full = error.postKeys;
      changed = changed.difference(full);
      await add();
    }
    return (changed: changed, full: full);
  }

  Future<HistoryTag> createHistoryTag(String input) async {
    final name = normalizeHistoryTagName(input);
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
    final changed = <String>{};
    await _writeTransaction((txn) async {
      final knownIds = {
        for (final row in await txn.query('tags', columns: ['id']))
          row['id'] as int,
      };
      for (final entry in tagIdsByPost.entries) {
        final key = entry.key;
        final ids = entry.value;
        if (ids.length > historyTagLimit || !knownIds.containsAll(ids)) {
          throw ArgumentError.value(
            ids,
            'tagIds',
            'Expected up to 20 existing tags',
          );
        }
        final previous = await _readPostTagIds(txn, key);
        if (await _writePostTagIds(txn, key, previous, ids, now)) {
          changed.add(key);
        }
      }
    });
    if (changed.isNotEmpty) _tagsChanged('set post tags', changed);
  }

  /// Apply only the tags edited in the sheet, preserving concurrent edits to
  /// the other tags. Names drafted in the UI are created in the same commit.
  Future<int> applyHistoryTagEdits(
    Set<String> postKeys, {
    required Set<int> addIds,
    required Set<int> removeIds,
    required Iterable<String> newNames,
  }) async {
    final names = {
      for (final name in newNames)
        historyTagKey(name): normalizeHistoryTagName(name),
    };
    if (postKeys.isEmpty ||
        (addIds.isEmpty && removeIds.isEmpty && names.isEmpty)) {
      return 0;
    }
    final now = DateTime.now().millisecondsSinceEpoch;
    final affected = <String>{};
    final count = await _writeTransaction((txn) async {
      final tags = await txn.query('tags', columns: ['id', 'normalized_name']);
      final existingIds = {for (final tag in tags) tag['id'] as int};
      if (!existingIds.containsAll(addIds)) {
        throw StateError('A selected tag no longer exists');
      }
      final idsByName = {
        for (final tag in tags)
          tag['normalized_name'] as String: tag['id'] as int,
      };
      final additions = {...addIds};
      for (final entry in names.entries) {
        additions.add(
          idsByName[entry.key] ??
              await txn.insert('tags', {
                'name': entry.value,
                'normalized_name': entry.key,
                'created_at': now,
                'updated_at': now,
              }),
        );
      }
      final previous = <String, Set<int>>{};
      final next = <String, Set<int>>{};
      final overLimit = <String>{};
      for (final key in postKeys) {
        final current = previous[key] = await _readPostTagIds(txn, key);
        final updated = next[key] = current.difference(removeIds)
          ..addAll(additions);
        if (updated.length > historyTagLimit) overLimit.add(key);
      }
      if (overLimit.isNotEmpty) throw HistoryTagLimitException(overLimit);
      var changed = 0;
      for (final key in postKeys) {
        if (await _writePostTagIds(txn, key, previous[key]!, next[key]!, now)) {
          affected.add(key);
          changed++;
        }
      }
      return changed;
    });
    if (count > 0) _tagsChanged('edit post tags', affected);
    return count;
  }

  Future<void> renameHistoryTag(
    int id,
    String input, {
    bool merge = false,
  }) async {
    final name = normalizeHistoryTagName(input);
    final key = historyTagKey(name);
    final now = DateTime.now().millisecondsSinceEpoch;
    final affected = <String>{};
    final changed = await _writeTransaction((txn) async {
      final source = await txn.query('tags', where: 'id = ?', whereArgs: [id]);
      if (source.isEmpty) throw ArgumentError.value(id, 'id', 'Unknown tag');
      if (source.single['name'] == name) return false;
      if (source.single['normalized_name'] == historyFavoriteTag ||
          key == historyFavoriteTag) {
        throw ArgumentError.value(input, 'name', 'The favourite tag is fixed');
      }
      final matches = await txn.query(
        'tags',
        where: 'normalized_name = ? AND id != ?',
        whereArgs: [key, id],
      );
      final posts = await _tagPostKeys(txn, id);
      affected.addAll(posts);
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
    if (changed) _tagsChanged('rename history tag', affected);
  }

  Future<void> deleteHistoryTag(int id) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final affected = <String>{};
    final removed = await _writeTransaction((txn) async {
      if ((await txn.query(
        'tags',
        where: 'id = ? AND normalized_name = ?',
        whereArgs: [id, historyFavoriteTag],
      )).isNotEmpty) {
        throw ArgumentError.value(id, 'id', 'The favourite tag is fixed');
      }
      final posts = await _tagPostKeys(txn, id);
      affected.addAll(posts);
      final deleted = await _deleteTagRows(txn, id);
      for (final post in posts) {
        await _touchPostTags(txn, post, now);
      }
      return deleted;
    });
    if (removed > 0) _tagsChanged('delete history tag', affected);
  }
}

Future<Set<int>> _readPostTagIds(Transaction txn, String key) async {
  final rows = await txn.rawQuery(
    'SELECT 1 FROM history_records WHERE $_historyPostKeySql = ? LIMIT 1',
    [key],
  );
  if (rows.isEmpty) throw ArgumentError.value(key, 'postKey', 'Unknown post');
  return {
    for (final row in await txn.query(
      'post_tags',
      columns: ['tag_id'],
      where: 'post_key = ?',
      whereArgs: [key],
    ))
      row['tag_id'] as int,
  };
}

Future<bool> _writePostTagIds(
  Transaction txn,
  String key,
  Set<int> previous,
  Set<int> next,
  int now,
) async {
  if (setEquals(next, previous)) return false;
  final batch = txn.batch();
  for (final id in previous.difference(next)) {
    batch.delete(
      'post_tags',
      where: 'post_key = ? AND tag_id = ?',
      whereArgs: [key, id],
    );
  }
  for (final id in next.difference(previous)) {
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
  return true;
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

/// Only validated schema-2 snapshots can enter a restore transaction.
class RestoreTags {
  const RestoreTags._(this.names, this.version);
  final Map<String, String> names;
  final int version;

  static RestoreTags? parse(Map<String, dynamic> post) {
    if (post['schema'] != 2) return null;
    final raw = post['tags'];
    final version = post['tagsUpdatedAt'];
    try {
      if (raw is! List ||
          version is! int ||
          version < 0 ||
          version >= 0x7fffffffffffffff ||
          (version == 0 && raw.isNotEmpty)) {
        throw const FormatException();
      }
      final names = <String, String>{};
      for (final item in raw) {
        if (item is! String) throw const FormatException();
        final name = normalizeHistoryTagName(item);
        names.putIfAbsent(historyTagKey(name), () => name);
        if (names.length > historyTagLimit) throw const FormatException();
      }
      return RestoreTags._(Map.unmodifiable(names), version);
    } on Exception {
      DevLog.write('DRIVE', 'tags_invalid count=1');
    } on ArgumentError {
      DevLog.write('DRIVE', 'tags_invalid count=1');
    }
    return null;
  }
}

// Only replace associations after the actual retained rows are known. Compare
// against the versions read inside this transaction, never the preview.
Future<Set<String>> _restoreTags(
  Transaction txn,
  Map<String, int> versions,
  Map<String, RestoreTags> cloud,
) async {
  final changed = <String>{};
  if (cloud.isEmpty) return changed;
  final existing = {
    for (final row in await txn.rawQuery(
      'SELECT $_historyPostKeySql AS k FROM history_records',
    ))
      row['k'] as String,
  };
  final accepted =
      cloud.entries
          .where(
            (e) =>
                existing.contains(e.key) &&
                e.value.version > (versions[e.key] ?? 0),
          )
          .toList()
        ..sort((a, b) => b.value.version.compareTo(a.value.version));
  final renamed = <int, int>{};
  for (final entry in accepted) {
    final post = entry.key;
    final version = entry.value.version;
    await txn.delete('post_tags', where: 'post_key = ?', whereArgs: [post]);
    for (final name in entry.value.names.entries) {
      final rows = await txn.query(
        'tags',
        where: 'normalized_name = ?',
        whereArgs: [name.key],
      );
      final int id;
      if (rows.isEmpty) {
        id = await txn.insert('tags', {
          'name': name.value,
          'normalized_name': name.key,
          'created_at': version,
          'updated_at': version,
        });
      } else {
        final row = rows.single;
        id = row['id'] as int;
        if (version > (row['updated_at'] as int)) {
          if (row['name'] != name.value) renamed[id] = version;
          await txn.update(
            'tags',
            {'name': name.value, 'updated_at': version},
            where: 'id = ?',
            whereArgs: [id],
          );
        }
      }
      await txn.insert('post_tags', {'post_key': post, 'tag_id': id});
    }
    await txn.update(
      'history_records',
      {'tags_updated_at': version},
      where: '$_historyPostKeySql = ?',
      whereArgs: [post],
    );
    changed.add(post);
  }
  for (final rename in renamed.entries) {
    for (final post in await _tagPostKeys(txn, rename.key)) {
      if (changed.contains(post) && cloud[post]?.version == rename.value) {
        continue;
      }
      await _touchPostTags(txn, post, rename.value);
      changed.add(post);
    }
  }
  await _fillTagUseTimes(txn);
  return changed;
}
