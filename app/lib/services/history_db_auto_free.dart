part of 'history_db.dart';

/// Called within sqflite's atomic onCreate/onUpgrade transaction.
@visibleForTesting
Future<void> createAutoFreeSchema(DatabaseExecutor db) async {
  await db.execute(HistoryDb._createFreeSpaceJournalSql);
  await db.execute(
    'CREATE TABLE auto_free_rule('
    'account_key TEXT PRIMARY KEY, enabled INTEGER NOT NULL DEFAULT 0, '
    'revision INTEGER NOT NULL DEFAULT 0, weekly_enabled INTEGER NOT NULL DEFAULT 1, '
    "low_enabled INTEGER NOT NULL DEFAULT 1, threshold_unit TEXT NOT NULL DEFAULT 'percent', "
    'threshold_value REAL NOT NULL DEFAULT 10, charging_wifi_enabled INTEGER NOT NULL DEFAULT 1, '
    'saved_days INTEGER NOT NULL DEFAULT 90, backup_days INTEGER NOT NULL DEFAULT 7, '
    'updated_at INTEGER NOT NULL)',
  );
  await db.execute(
    'CREATE TABLE auto_free_schedule('
    'account_key TEXT PRIMARY KEY, revision INTEGER NOT NULL, '
    'last_weekly_scan_at INTEGER, last_charging_scan_at INTEGER, '
    'last_low_check_at INTEGER, low_latched INTEGER NOT NULL DEFAULT 0, '
    'last_notified_at INTEGER, last_scan_at INTEGER, last_error_code TEXT, pending_run_id TEXT)',
  );
  await db.execute(
    'CREATE TABLE auto_free_backup_evidence('
    'account_key TEXT NOT NULL, asset_id TEXT NOT NULL, content_version TEXT NOT NULL, '
    'drive_file_id TEXT NOT NULL, verified_success_at INTEGER NOT NULL, size INTEGER NOT NULL, '
    'md5 TEXT NOT NULL, dependency_kind TEXT NOT NULL, source TEXT NOT NULL, '
    'PRIMARY KEY(account_key, asset_id, content_version))',
  );
  await db.execute(
    'CREATE INDEX auto_free_evidence_date '
    'ON auto_free_backup_evidence(account_key, verified_success_at)',
  );
  await db.execute(
    'CREATE TABLE auto_free_run('
    'run_id TEXT PRIMARY KEY, account_key TEXT NOT NULL, rule_revision INTEGER NOT NULL, '
    'rule_snapshot TEXT NOT NULL, trigger_mask INTEGER NOT NULL, status TEXT NOT NULL, '
    'created_at INTEGER NOT NULL, notified_at INTEGER, started_at INTEGER, finished_at INTEGER, '
    'estimated_bytes INTEGER, freed_bytes INTEGER, group_count INTEGER, file_count INTEGER, '
    'skip_count INTEGER, failure_count INTEGER, unknown_count INTEGER)',
  );
  await db.execute(
    'CREATE INDEX auto_free_run_account_date ON auto_free_run(account_key, finished_at)',
  );
  await db.execute(
    'CREATE TABLE auto_free_run_item('
    'run_id TEXT NOT NULL, group_key TEXT NOT NULL, record_id INTEGER NOT NULL, '
    'item_index INTEGER NOT NULL, asset_id TEXT NOT NULL, media_id TEXT, original_uri TEXT, '
    'drive_file_id TEXT, md5 TEXT, size INTEGER, backup_success_at INTEGER, content_version TEXT, '
    'selected INTEGER NOT NULL DEFAULT 1, outcome TEXT, reason_code TEXT, batch_no INTEGER, '
    'restored_at INTEGER, PRIMARY KEY(run_id, asset_id))',
  );
  await db.execute(
    'CREATE INDEX auto_free_run_item_group ON auto_free_run_item(run_id, group_key)',
  );
  await db.execute(
    'CREATE TABLE auto_free_restore_guard('
    'account_key TEXT NOT NULL, group_key TEXT NOT NULL, content_version TEXT NOT NULL, '
    'restored_at INTEGER NOT NULL, source_run_id TEXT NOT NULL, PRIMARY KEY(account_key, group_key))',
  );
  await db.execute(
    'CREATE TABLE free_space_execution_lock('
    'singleton INTEGER PRIMARY KEY CHECK(singleton=1), owner_run_id TEXT NOT NULL, '
    'source TEXT NOT NULL, owner_instance TEXT NOT NULL, lease_until INTEGER NOT NULL, '
    'heartbeat INTEGER NOT NULL, phase TEXT NOT NULL)',
  );
  final columns = (await db.rawQuery(
    'PRAGMA table_info(free_space_journal)',
  )).map((row) => row['name']).toSet();
  for (final column in ['run_id', 'group_key', 'source']) {
    if (!columns.contains(column)) {
      await db.execute(
        'ALTER TABLE free_space_journal ADD COLUMN $column TEXT',
      );
    }
  }
}

extension HistoryDbAutoFree on HistoryDb {
  Future<void> deactivateOtherAutoFreeAccounts(String accountKey) async {
    await _db.transaction((txn) async {
      await txn.rawUpdate(
        'UPDATE auto_free_rule SET enabled=0, revision=revision+1 '
        'WHERE account_key != ? AND enabled=1',
        [accountKey],
      );
      await txn.delete(
        'auto_free_schedule',
        where: 'account_key != ?',
        whereArgs: [accountKey],
      );
      await txn.update(
        'auto_free_run',
        {'status': 'cancelled'},
        where: "account_key != ? AND status IN ('pending', 'preview')",
        whereArgs: [accountKey],
      );
    });
  }

  Future<Map<String, Object?>?> loadAutoFreeRule(String accountKey) async {
    final rows = await _db.query(
      'auto_free_rule',
      where: 'account_key = ?',
      whereArgs: [accountKey],
      limit: 1,
    );
    return rows.isEmpty ? null : rows.first;
  }

  Future<void> saveAutoFreeRule(
    String accountKey,
    Map<String, Object?> values,
  ) async {
    await _db.transaction((txn) async {
      final rows = await txn.query(
        'auto_free_rule',
        where: 'account_key = ?',
        whereArgs: [accountKey],
      );
      final revision = ((rows.firstOrNull?['revision'] as int?) ?? 0) + 1;
      await txn.insert('auto_free_rule', {
        ...values,
        'account_key': accountKey,
        'revision': revision,
        'updated_at': DateTime.now().millisecondsSinceEpoch,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
      await txn.update(
        'auto_free_schedule',
        {'revision': revision, 'pending_run_id': null, 'low_latched': 0},
        where: 'account_key = ?',
        whereArgs: [accountKey],
      );
      await txn.update(
        'auto_free_run',
        {'status': 'cancelled'},
        where: "account_key = ? AND status IN ('pending', 'preview')",
        whereArgs: [accountKey],
      );
    });
  }

  Future<List<Map<String, Object?>>> autoFreeEvidence(
    String accountKey,
    String assetId,
  ) => _db.query(
    'auto_free_backup_evidence',
    where: 'account_key = ? AND asset_id = ?',
    whereArgs: [accountKey, assetId],
  );

  Future<bool> saveAutoFreeEvidenceForRule(
    String account,
    int revision,
    List<Map<String, Object?>> rows,
  ) async {
    return _db.transaction((txn) async {
      final current = await txn.query(
        'auto_free_rule',
        where: 'account_key = ? AND revision = ? AND enabled = 1',
        whereArgs: [account, revision],
      );
      if (current.isEmpty) return false;
      for (final row in rows) {
        await txn.delete(
          'auto_free_backup_evidence',
          where: 'account_key = ? AND asset_id = ? AND content_version != ?',
          whereArgs: [account, row['asset_id'], row['content_version']],
        );
        await txn.insert(
          'auto_free_backup_evidence',
          row,
          conflictAlgorithm: ConflictAlgorithm.ignore,
        );
      }
      return true;
    });
  }

  Future<bool> autoFreeRestoreProtected(
    String account,
    String group,
    int now,
  ) async {
    final rows = await _db.query(
      'auto_free_restore_guard',
      where: 'account_key = ? AND group_key = ? AND restored_at > ?',
      whereArgs: [account, group, now - 90 * Duration.millisecondsPerDay],
    );
    return rows.isNotEmpty;
  }

  Future<int?> autoFreeLastScan(String account) async {
    final rows = await _db.query(
      'auto_free_schedule',
      columns: ['last_scan_at'],
      where: 'account_key = ?',
      whereArgs: [account],
      limit: 1,
    );
    return rows.firstOrNull?['last_scan_at'] as int?;
  }

  Future<void> recordAutoFreeScan(String account, int revision, int at) async {
    await _db.transaction((txn) async {
      final rules = await txn.query(
        'auto_free_rule',
        where: 'account_key = ? AND revision = ? AND enabled = 1',
        whereArgs: [account, revision],
      );
      if (rules.isEmpty) return;
      await txn.insert('auto_free_schedule', {
        'account_key': account,
        'revision': revision,
      }, conflictAlgorithm: ConflictAlgorithm.ignore);
      await txn.update(
        'auto_free_schedule',
        {'revision': revision, 'last_scan_at': at, 'last_error_code': null},
        where: 'account_key = ?',
        whereArgs: [account],
      );
    });
  }

  Future<Map<String, Object?>?> autoFreeSchedule(String account) async =>
      (await _db.query(
        'auto_free_schedule',
        where: 'account_key = ?',
        whereArgs: [account],
      )).firstOrNull;

  /// Writes only while [revision] is still the enabled rule.
  Future<bool> updateAutoFreeSchedule(
    String account,
    int revision,
    Map<String, Object?> values,
  ) => _db.transaction((txn) async {
    if (!await _autoFreeRuleIs(txn, account, revision)) return false;
    await txn.insert('auto_free_schedule', {
      'account_key': account,
      'revision': revision,
    }, conflictAlgorithm: ConflictAlgorithm.ignore);
    await txn.update(
      'auto_free_schedule',
      {...values, 'revision': revision},
      where: 'account_key = ?',
      whereArgs: [account],
    );
    return true;
  });

  Future<bool> _autoFreeRuleIs(
    DatabaseExecutor db,
    String account,
    int revision,
  ) async => (await db.query(
    'auto_free_rule',
    columns: ['revision'],
    where: 'account_key = ? AND revision = ? AND enabled = 1',
    whereArgs: [account, revision],
  )).isNotEmpty;

  /// Replaces the waiting candidates. The run behind the last reminder stays:
  /// the next reminder compares its counts with it.
  Future<String?> saveAutoFreeCandidates(
    String account,
    int revision, {
    required String ruleSnapshot,
    required int triggers,
    required int at,
    required int groups,
    required int bytes,
    required List<Map<String, Object?>> items,
  }) => _db.transaction((txn) async {
    if (!await _autoFreeRuleIs(txn, account, revision)) return null;
    await _deleteAutoFreeRuns(
      txn,
      'account_key = ? AND notified_at IS NULL AND started_at IS NULL',
      [account],
    );
    final id = '$at-${Random.secure().nextInt(1 << 32).toRadixString(16)}';
    await txn.insert('auto_free_run', {
      'run_id': id,
      'account_key': account,
      'rule_revision': revision,
      'rule_snapshot': ruleSnapshot,
      'trigger_mask': triggers,
      'status': 'pending',
      'created_at': at,
      'estimated_bytes': bytes,
      'group_count': groups,
      'file_count': items.length,
    });
    final batch = txn.batch();
    for (final item in items) {
      batch.insert('auto_free_run_item', {...item, 'run_id': id});
    }
    await batch.commit(noResult: true);
    await txn.update(
      'auto_free_schedule',
      {'pending_run_id': id},
      where: 'account_key = ?',
      whereArgs: [account],
    );
    return id;
  });

  Future<void> _deleteAutoFreeRuns(
    DatabaseExecutor db,
    String where,
    List<Object?> args,
  ) async {
    await db.rawDelete(
      'DELETE FROM auto_free_run_item WHERE run_id IN '
      '(SELECT run_id FROM auto_free_run WHERE $where)',
      args,
    );
    await db.delete('auto_free_run', where: where, whereArgs: args);
  }

  /// The waiting candidates that are still on the phone.
  Future<({int posts, int files, int bytes})?> autoFreeCandidates(
    String account,
  ) async {
    final items = await _db.rawQuery(
      'SELECT i.record_id, i.media_id, i.size FROM auto_free_run_item i '
      'JOIN auto_free_schedule s ON s.pending_run_id = i.run_id '
      'WHERE s.account_key = ?',
      [account],
    );
    if (items.isEmpty) return null;
    final ids = {for (final item in items) item['record_id'] as int}.toList();
    final present = <int, Set<String>>{};
    for (var i = 0; i < ids.length; i += 500) {
      final part = ids.skip(i).take(500).toList();
      for (final row in await _db.query(
        'history_records',
        where:
            'is_deleted = 0 AND id IN (${List.filled(part.length, '?').join(',')})',
        whereArgs: part,
      )) {
        final record = HistoryRecord.fromMap(row);
        present[record.id!] = {
          for (final file in record.files)
            if (file.status == FileStatus.found && file.mediaId != null)
              file.mediaId!,
        };
      }
    }
    final posts = <Object?>{};
    var files = 0, bytes = 0;
    for (final item in items) {
      if (!(present[item['record_id']]?.contains(item['media_id']) ?? false)) {
        continue;
      }
      posts.add(item['record_id']);
      files++;
      bytes += item['size'] as int? ?? 0;
    }
    return (posts: posts.length, files: files, bytes: bytes);
  }

  Future<({int at, int posts, int files})?> autoFreeLastNotice(
    String account,
  ) async {
    final row = (await _db.rawQuery(
      'SELECT notified_at, file_count, '
      '(SELECT COUNT(DISTINCT record_id) FROM auto_free_run_item i '
      'WHERE i.run_id = r.run_id) AS posts FROM auto_free_run r '
      'WHERE account_key = ? AND notified_at IS NOT NULL '
      'ORDER BY notified_at DESC LIMIT 1',
      [account],
    )).firstOrNull;
    if (row == null) return null;
    return (
      at: row['notified_at'] as int,
      posts: row['posts'] as int,
      files: row['file_count'] as int? ?? 0,
    );
  }

  /// Starts the cooldown and drops the runs no reminder needs any more.
  Future<void> markAutoFreeNotified(String account, String runId, int at) =>
      _db.transaction((txn) async {
        await txn.update(
          'auto_free_run',
          {'notified_at': at},
          where: 'run_id = ? AND account_key = ?',
          whereArgs: [runId, account],
        );
        await txn.update(
          'auto_free_schedule',
          {'last_notified_at': at},
          where: 'account_key = ?',
          whereArgs: [account],
        );
        await _deleteAutoFreeRuns(
          txn,
          'account_key = ? AND run_id != ? AND started_at IS NULL',
          [account, runId],
        );
      });
}
