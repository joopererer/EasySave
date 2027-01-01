import 'dart:async';
import 'dart:io';

import 'package:easysave/core/dev_log.dart';
import 'package:easysave/services/busy_retry_database.dart';
import 'package:easysave/services/history_db.dart';
import 'package:flutter_test/flutter_test.dart';
// The setter accepts only sqflite's own factory type.
// ignore: depend_on_referenced_packages, implementation_imports
import 'package:sqflite_common/src/factory.dart' show SqfliteDatabaseFactory;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'support/pump_until_ui.dart';

void main() {
  // Two factories in one isolate are like two engines in one process: each has
  // its own sqflite, and the native connection is common to both.
  late DatabaseFactory app;
  late DatabaseFactory other;
  late String path;
  var files = 0;
  final limit = HistoryDb.openLimit;
  final raw = OpenDatabaseOptions(singleInstance: false);

  setUpAll(sqfliteFfiInit);
  setUp(() {
    app = createDatabaseFactoryFfi(noIsolate: true);
    other = createDatabaseFactoryFfi(noIsolate: true);
    path = '${Directory.systemTemp.path}/build202_${files++}.db';
    DevLog.resetRecentForTesting();
  });
  tearDown(() async {
    HistoryDb.openLimit = limit;
    HistoryDb.ownConnection = false;
    await HistoryDb.resetInstanceForTesting();
    databaseFactory = databaseFactoryFfi;
  });

  /// Opens the history as the app does and returns its sqflite connection.
  Future<Database> openApp() async {
    final spy = _Factory(app);
    databaseFactory = spy;
    await HistoryDb.instance(dbPath: path);
    return spy.connections.single;
  }

  /// The same file for another engine: a store of its own.
  String otherPath() => path.replaceFirst('/build202_', '/./build202_');

  /// What a failed open in another engine does to the shared connection.
  Future<void> closeFromOtherEngine() async => (await other.openDatabase(
    path,
    options: OpenDatabaseOptions(singleInstance: true),
  )).close();

  Future<int> rows(DatabaseExecutor db) async =>
      (await db.rawQuery(
            'SELECT COUNT(*) AS n FROM history_records',
          )).single['n']
          as int;

  Iterable<String> reopens() => DevLog.recentLines(
    200,
  ).where((line) => line.contains('[HistoryDb] event=reopen reason=closed'));

  group('1: an open leaves the shared connection alone', () {
    test('while a writer is active for a moment', () async {
      final connection = await openApp();
      final writer = await app.openDatabase(path, options: raw);
      await writer.execute('BEGIN IMMEDIATE');
      final spy = _Factory(other);
      databaseFactory = spy;
      final opening = HistoryDb.instance(dbPath: otherPath());
      await Future<void>.delayed(const Duration(milliseconds: 400));
      await writer.execute('ROLLBACK');
      await opening;
      expect(spy.connections, hasLength(1));
      expect(await rows(connection), 0);
      await writer.close();
    });

    test('while a writer is active for too long', () async {
      final connection = await openApp();
      final writer = await app.openDatabase(path, options: raw);
      await writer.execute('BEGIN IMMEDIATE');
      HistoryDb.openLimit = const Duration(milliseconds: 500);
      databaseFactory = _Factory(other);
      await expectLater(
        HistoryDb.instance(dbPath: otherPath()),
        throwsA(anything),
      );
      expect(await rows(connection), 0);
      await writer.execute('ROLLBACK');
      await writer.close();
    });
  });

  for (final own in [true, false]) {
    test(
      '2: a step that fails after the open '
      '${own ? 'closes an own connection' : 'keeps the shared one'}',
      () async {
        await openApp();
        await HistoryDb.resetInstanceForTesting();
        final writer = await app.openDatabase(path, options: raw);
        await writer.execute('DROP TABLE removed_posts');
        final spy = _Factory(
          app,
          opened: () => writer.execute('BEGIN IMMEDIATE'),
        );
        databaseFactory = spy;
        HistoryDb.ownConnection = own;
        HistoryDb.openLimit = const Duration(milliseconds: 500);
        await expectLater(HistoryDb.instance(dbPath: path), throwsA(anything));
        // The caller hears of it first; the last statement ends after that.
        if (own) {
          await waitFor(
            () => !spy.connections.single.isOpen,
            description: 'the own connection is closed',
          );
        } else {
          // Nothing reports that a connection was left alone.
          await Future<void>.delayed(const Duration(seconds: 1));
        }
        expect(spy.connections.single.isOpen, !own);
        await writer.execute('ROLLBACK');

        databaseFactory = _Factory(app);
        expect(
          await (await HistoryDb.instance(dbPath: path)).recent(),
          isEmpty,
        );
        // The next open makes up for what this one could not do.
        expect(await writer.query('removed_posts'), isEmpty);
        await writer.close();
      },
    );

    test('3: an open that hangs ends in time; '
        '${own ? 'an own connection' : 'the shared one'} that comes late is '
        '${own ? 'closed' : 'kept'}', () async {
      await openApp();
      await HistoryDb.resetInstanceForTesting();
      final gate = Completer<void>();
      final spy = _Factory(app, opened: () => gate.future);
      databaseFactory = spy;
      HistoryDb.ownConnection = own;
      HistoryDb.openLimit = const Duration(milliseconds: 300);
      final clock = Stopwatch()..start();
      await expectLater(
        HistoryDb.instance(dbPath: path),
        throwsA(isA<TimeoutException>()),
      );
      expect(clock.elapsed, lessThan(const Duration(seconds: 3)));
      gate.complete();
      if (own) {
        await waitFor(
          () => !spy.connections.single.isOpen,
          description: 'the late connection is closed',
        );
      } else {
        // Nothing reports that a connection was left alone.
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      expect(spy.connections.single.isOpen, !own);

      databaseFactory = _Factory(app);
      expect(await (await HistoryDb.instance(dbPath: path)).recent(), isEmpty);
    });
  }

  test('3: creating the schema may take longer than the limit', () async {
    databaseFactory = _Factory(
      app,
      created: (_) => Future<void>.delayed(const Duration(milliseconds: 900)),
    );
    HistoryDb.openLimit = const Duration(milliseconds: 300);
    expect(await (await HistoryDb.instance(dbPath: path)).recent(), isEmpty);
  });

  test(
    '4: SQLite waits five seconds during the open, briefly after it',
    () async {
      // In an isolate of its own, so that its wait does not stop the writer.
      final waits = <Object?>[];
      Future<void> note(Database db) async => waits.add(
        (await db.rawQuery('PRAGMA busy_timeout')).single.values.single,
      );
      final spy = _Factory(databaseFactoryFfi, created: note);
      databaseFactory = spy;
      final writer = await app.openDatabase(path, options: raw);
      await writer.execute('BEGIN IMMEDIATE');
      final opening = HistoryDb.instance(dbPath: path);
      await Future<void>.delayed(const Duration(milliseconds: 1500));
      await writer.execute('ROLLBACK');
      await opening;
      expect(spy.attempts, 1);
      await note(spy.connections.single);
      expect(waits, [5000, BusyRetryDatabase.waitMs]);
      await writer.close();
    },
  );

  group('5: a connection closed by another engine is replaced', () {
    HistoryRecord post(String id) => HistoryRecord(
      platform: 'xhs',
      postId: id,
      postUrl: 'https://www.xiaohongshu.com/explore/$id',
      fileCount: 0,
      createdAt: DateTime.utc(2026, 12, 24),
      files: const [],
    );

    test('for reads, once for all of them, with one log line', () async {
      final old = await openApp();
      final db = await HistoryDb.instance(dbPath: path);
      await db.upsert(post('a'));
      await closeFromOtherEngine();
      final reads = await Future.wait([
        for (var i = 0; i < 5; i++) db.recent(),
      ]);
      expect(reads.map((list) => list.length), everyElement(1));
      expect((databaseFactory as _Factory).connections, hasLength(2));
      expect(old.isOpen, isFalse);
      expect(reopens(), hasLength(1));
      expect(reopens().single, contains('ok=1'));
    });

    test('for a transaction that has not begun, which runs once', () async {
      await openApp();
      final db = await HistoryDb.instance(dbPath: path);
      await closeFromOtherEngine();
      await db.upsert(post('a'));
      expect(await db.recent(), hasLength(1));
      expect(reopens(), hasLength(1));
    });

    test('for a single write, which runs once', () async {
      final db = await _table(app, path);
      await closeFromOtherEngine();
      await db.insert('t', {'a': 1});
      expect(await db.query('t'), hasLength(1));
    });

    test(
      'but a transaction that has begun fails and is not repeated',
      () async {
        final db = await _table(app, path);
        var runs = 0;
        await expectLater(
          db.transaction((txn) async {
            runs++;
            await txn.insert('t', {'a': 1});
            await closeFromOtherEngine();
            await txn.insert('t', {'a': 2});
          }),
          throwsA(isA<DatabaseException>()),
        );
        expect(runs, 1);
        // Read apart from the closed one: the test library, unlike Android,
        // keeps a statement waiting for the transaction that was cut off.
        final check = await app.openDatabase(path, options: raw);
        expect(await check.query('t'), isEmpty);
        await check.close();
      },
    );

    test(
      'and an error is reported only when that fails, then tried again',
      () async {
        await openApp();
        final db = await HistoryDb.instance(dbPath: path);
        await closeFromOtherEngine();
        final working = databaseFactory;
        databaseFactory = _Factory(app, opened: () => throw StateError('no'));
        await expectLater(db.recent(), throwsStateError);
        expect(reopens().single, contains('ok=0'));
        databaseFactory = working;
        expect(await db.recent(), isEmpty);
      },
    );

    test('also when it is closed during the open', () async {
      await openApp();
      await HistoryDb.resetInstanceForTesting();
      var first = true;
      databaseFactory = _Factory(
        app,
        opened: () async {
          if (first) await closeFromOtherEngine();
          first = false;
        },
      );
      expect(await (await HistoryDb.instance(dbPath: path)).recent(), isEmpty);
      expect(reopens(), hasLength(1));
    });

    test('but not after this engine closed it itself', () async {
      final db = await _table(app, path);
      await db.close();
      await expectLater(db.query('t'), throwsA(isA<DatabaseException>()));
      expect(db.isOpen, isFalse);
    });
  });
}

/// A wrapped connection to a table without a key: a repeated write would show.
Future<BusyRetryDatabase> _table(DatabaseFactory factory, String path) async {
  final db = await factory.openDatabase(path);
  await db.execute('CREATE TABLE t(a INTEGER)');
  final wrapped = BusyRetryDatabase(
    db,
    reopen: (lost) async {
      await lost.close();
      return factory.openDatabase(
        path,
        options: OpenDatabaseOptions(singleInstance: false),
      );
    },
  );
  addTearDown(wrapped.close);
  return wrapped;
}

/// Counts opens; [created] runs inside the open, [opened] before it returns.
class _Factory implements SqfliteDatabaseFactory {
  _Factory(this._inner, {this.created, this.opened});

  final DatabaseFactory _inner;
  final Future<void> Function(Database db)? created;
  final Future<void> Function()? opened;
  final connections = <Database>[];
  int attempts = 0;

  @override
  Future<Database> openDatabase(
    String path, {
    OpenDatabaseOptions? options,
  }) async {
    attempts++;
    final db = await _inner.openDatabase(
      path,
      options: OpenDatabaseOptions(
        version: options!.version,
        singleInstance: options.singleInstance,
        onConfigure: options.onConfigure,
        onCreate: (db, version) async {
          await options.onCreate!(db, version);
          await created?.call(db);
        },
        onUpgrade: options.onUpgrade,
        onOpen: options.onOpen,
      ),
    );
    connections.add(db);
    await opened?.call();
    return db;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
