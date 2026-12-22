import 'package:sqflite/sqflite.dart';

/// SQLITE_BUSY: another connection holds the write lock.
bool databaseBusy(DatabaseException error) =>
    ((error.getResultCode() ?? 0) & 0xff) == 5 ||
    '$error'.contains('database is locked');

/// Tries [action] again while another connection writes.
Future<T> retryWhileBusy<T>(
  Future<T> Function() action, {
  bool Function()? started,
  Duration limit = const Duration(seconds: 10),
}) async {
  final clock = Stopwatch()..start();
  while (true) {
    try {
      return await action();
    } on DatabaseException catch (error) {
      if (!databaseBusy(error) ||
          (started?.call() ?? false) ||
          clock.elapsed >= limit) {
        rethrow;
      }
    }
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }
}

/// The connections of all engines share sqflite's worker threads. One that
/// waits inside SQLite for the write lock can block the very commit that would
/// free it, until it fails with SQLITE_BUSY. So SQLite waits only [waitMs] at a
/// time, and the rest of the waiting happens here, with the thread free.
///
/// Nothing runs twice: a busy statement wrote nothing, and a transaction is
/// repeated only when its BEGIN failed.
class BusyRetryDatabase implements Database {
  BusyRetryDatabase(this._db);

  static const waitMs = 100;

  final Database _db;

  @override
  Future<T> transaction<T>(
    Future<T> Function(Transaction txn) action, {
    bool? exclusive,
  }) {
    var started = false;
    return retryWhileBusy(
      () => _db.transaction((txn) {
        started = true;
        return action(txn);
      }, exclusive: exclusive),
      started: () => started,
    );
  }

  @override
  Future<T> readTransaction<T>(Future<T> Function(Transaction txn) action) =>
      _db.readTransaction(action);

  @override
  Future<void> execute(String sql, [List<Object?>? arguments]) =>
      retryWhileBusy(() => _db.execute(sql, arguments));

  @override
  Future<int> rawInsert(String sql, [List<Object?>? arguments]) =>
      retryWhileBusy(() => _db.rawInsert(sql, arguments));

  @override
  Future<int> rawUpdate(String sql, [List<Object?>? arguments]) =>
      retryWhileBusy(() => _db.rawUpdate(sql, arguments));

  @override
  Future<int> rawDelete(String sql, [List<Object?>? arguments]) =>
      retryWhileBusy(() => _db.rawDelete(sql, arguments));

  @override
  Future<List<Map<String, Object?>>> rawQuery(
    String sql, [
    List<Object?>? arguments,
  ]) => retryWhileBusy(() => _db.rawQuery(sql, arguments));

  @override
  Future<int> insert(
    String table,
    Map<String, Object?> values, {
    String? nullColumnHack,
    ConflictAlgorithm? conflictAlgorithm,
  }) => retryWhileBusy(
    () => _db.insert(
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
  }) => retryWhileBusy(
    () => _db.update(
      table,
      values,
      where: where,
      whereArgs: whereArgs,
      conflictAlgorithm: conflictAlgorithm,
    ),
  );

  @override
  Future<int> delete(String table, {String? where, List<Object?>? whereArgs}) =>
      retryWhileBusy(
        () => _db.delete(table, where: where, whereArgs: whereArgs),
      );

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
  }) => retryWhileBusy(
    () => _db.query(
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
  Future<void> close() => _db.close();

  // Cursors, plain batches and developer calls are not used on it.
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
