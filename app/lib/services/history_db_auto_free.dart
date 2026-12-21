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
}
