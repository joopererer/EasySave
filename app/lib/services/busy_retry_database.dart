import 'dart:async';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:sqflite/sqflite.dart';

/// SQLITE_BUSY: another connection holds the write lock.
bool databaseBusy(DatabaseException error) =>
    ((error.getResultCode() ?? 0) & 0xff) == 5 ||
    '$error'.contains('database is locked');

/// Tries [action] again while another connection writes, for [limit] or until
/// [expired] says so.
Future<T> retryWhileBusy<T>(
  Future<T> Function() action, {
  bool Function()? started,
  Duration limit = const Duration(seconds: 10),
  bool Function()? expired,
}) async {
  final clock = Stopwatch()..start();
  while (true) {
    try {
      return await action();
    } on DatabaseException catch (error) {
      if (!databaseBusy(error) ||
          (started?.call() ?? false) ||
          (expired?.call() ?? clock.elapsed >= limit)) {
        rethrow;
      }
    }
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }
}

/// One time limit for all steps of an open together. It ends the wait of the
/// caller; a native call that never returns cannot be ended from here.
class OpenBudget {
  OpenBudget(this.limit);

  final Duration limit;
  final _clock = Stopwatch()..start();
  bool _abandoned = false;

  bool get expired => _abandoned || _clock.elapsed >= limit;

  /// Creating or upgrading the schema takes the time it needs.
  void pause() => _clock.stop();
  void resume() => _clock.start();

  void check() {
    if (expired) throw TimeoutException('database open', limit);
  }

  /// Fails with a [TimeoutException] when the budget runs out. A result that
  /// arrives after that goes to [late].
  Future<T> run<T>(
    Future<T> Function() open, {
    required void Function(T result) late,
  }) {
    final done = Completer<T>.sync();
    final zone = Zone.current;
    Timer? timer;
    void arm() {
      final left = limit - _clock.elapsed;
      const least = Duration(milliseconds: 50);
      // Not a timer of the caller's zone: a widget test counts those.
      timer = Zone.root.run(
        () => Timer(left < least ? least : left, () {
          if (!expired) return arm();
          zone.scheduleMicrotask(() {
            if (done.isCompleted) return;
            _abandoned = true;
            done.completeError(TimeoutException('database open', limit));
          });
        }),
      );
    }

    arm();
    open().then(
      (result) {
        timer?.cancel();
        done.isCompleted ? late(result) : done.complete(result);
      },
      onError: (Object error, StackTrace stack) {
        timer?.cancel();
        if (!done.isCompleted) done.completeError(error, stack);
      },
    );
    return done.future;
  }
}

/// The connections of all engines share sqflite's worker threads. One that
/// waits inside SQLite for the write lock can block the very commit that would
/// free it, until it fails with SQLITE_BUSY. So SQLite waits only [waitMs] at a
/// time, and the rest of the waiting happens here, with the thread free.
///
/// Nothing runs twice: a busy statement wrote nothing, and a transaction is
/// repeated only when its BEGIN failed.
///
/// Another engine can close the connection it shares with this one. Then the
/// first call to notice opens a new one with [reopen] and runs once more. That
/// is safe too: SQLite never saw a statement that failed because of it.
class BusyRetryDatabase implements Database {
  BusyRetryDatabase(this._db, {this.reopen, this.expired});

  static const waitMs = 100;

  Database _db;
  final Future<Database> Function(Database lost)? reopen;

  /// Replaces the usual limit of ten seconds for each statement.
  final bool Function()? expired;

  /// [close] was called: stay closed.
  bool _closed = false;

  /// A reopen has begun and not succeeded yet.
  bool _lost = false;
  Future<void>? _reopening;

  Future<T> _run<T>(
    Future<T> Function(Database db) action, {
    bool Function()? started,
  }) async {
    final db = _db;
    Future<T> attempt(Database db) =>
        retryWhileBusy(() => action(db), started: started, expired: expired);
    try {
      return await attempt(db);
    } on DatabaseException catch (error) {
      if (!error.isDatabaseClosedError() ||
          (started?.call() ?? false) ||
          reopen == null ||
          _closed) {
        rethrow;
      }
      // sqflite itself knows it as closed: this engine closed it on purpose.
      if (identical(db, _db) && !db.isOpen && !_lost) rethrow;
    }
    if (identical(db, _db)) {
      await (_reopening ??= _reopen(db).whenComplete(() => _reopening = null));
    }
    return attempt(_db);
  }

  Future<void> _reopen(Database lost) async {
    _lost = true;
    final db = await reopen!(lost);
    _db = db;
    _lost = false;
    if (_closed) await db.close();
  }

  /// Each store has its own wrapper, also when sqflite gives them all the same
  /// connection. Compare this one to tell whether they share it.
  @visibleForTesting
  Database get connection => _db;

  @override
  Future<T> transaction<T>(
    Future<T> Function(Transaction txn) action, {
    bool? exclusive,
  }) {
    var started = false;
    return _run(
      (db) => db.transaction((txn) {
        started = true;
        return action(txn);
      }, exclusive: exclusive),
      started: () => started,
    );
  }

  @override
  Future<T> readTransaction<T>(Future<T> Function(Transaction txn) action) {
    var started = false;
    return _run(
      (db) => db.readTransaction((txn) {
        started = true;
        return action(txn);
      }),
      started: () => started,
    );
  }

  @override
  Future<void> execute(String sql, [List<Object?>? arguments]) =>
      _run((db) => db.execute(sql, arguments));

  @override
  Future<int> rawInsert(String sql, [List<Object?>? arguments]) =>
      _run((db) => db.rawInsert(sql, arguments));

  @override
  Future<int> rawUpdate(String sql, [List<Object?>? arguments]) =>
      _run((db) => db.rawUpdate(sql, arguments));

  @override
  Future<int> rawDelete(String sql, [List<Object?>? arguments]) =>
      _run((db) => db.rawDelete(sql, arguments));

  @override
  Future<List<Map<String, Object?>>> rawQuery(
    String sql, [
    List<Object?>? arguments,
  ]) => _run((db) => db.rawQuery(sql, arguments));

  @override
  Future<int> insert(
    String table,
    Map<String, Object?> values, {
    String? nullColumnHack,
    ConflictAlgorithm? conflictAlgorithm,
  }) => _run(
    (db) => db.insert(
      table,
      values,
      nullColumnHack: nullColumnHack,
      conflictAlgorithm: conflictAlgorithm,
    ),
  );

  @override
  Future<int> update(
    String table,
    Map<String, Object?> values, {
    String? where,
    List<Object?>? whereArgs,
    ConflictAlgorithm? conflictAlgorithm,
  }) => _run(
    (db) => db.update(
      table,
      values,
      where: where,
      whereArgs: whereArgs,
      conflictAlgorithm: conflictAlgorithm,
    ),
  );

  @override
  Future<int> delete(String table, {String? where, List<Object?>? whereArgs}) =>
      _run((db) => db.delete(table, where: where, whereArgs: whereArgs));

  @override
  Future<List<Map<String, Object?>>> query(
    String table, {
    bool? distinct,
    List<String>? columns,
    String? where,
    List<Object?>? whereArgs,
    String? groupBy,
    String? having,
    String? orderBy,
    int? limit,
    int? offset,
  }) => _run(
    (db) => db.query(
      table,
      distinct: distinct,
      columns: columns,
      where: where,
      whereArgs: whereArgs,
      groupBy: groupBy,
      having: having,
      orderBy: orderBy,
      limit: limit,
      offset: offset,
    ),
  );

  @override
  Database get database => this;
  @override
  String get path => _db.path;
  @override
  bool get isOpen => _db.isOpen;
  @override
  Future<void> close() {
    _closed = true;
    return _db.close();
  }

  // Cursors, plain batches and developer calls are not used on it.
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
