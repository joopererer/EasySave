// flutter_test_config.dart waits after every test for a history database that
// is still closing. Without it, the second test of each pair is given one that
// the first test left closing.
import 'dart:async';

import 'package:easysave/services/history_db.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  /// Opens the history and keeps its connection busy, so that closing takes
  /// far longer than going on to the next test.
  Future<void> openBusy(String name) async {
    await HistoryDb.instance(dbPath: name);
    // The same file, so sqflite gives the same connection.
    final connection = await databaseFactory.openDatabase(name);
    unawaited(
      connection.rawQuery(
        'WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n '
        'WHERE i < 3000000) SELECT COUNT(*) FROM n',
      ),
    );
  }

  group('a close that a test left under way', () {
    test('starts here and is not awaited', () async {
      await openBusy('close_wait_1.db');
      HistoryDb.resetInstanceForTesting();
      expect(HistoryDb.closingForTesting, isNotNull);
    });

    test('has ended before the next test', () {
      expect(HistoryDb.closingForTesting, isNull);
    });
  });

  group('a close from addTearDown', () {
    test('starts after the body', () async {
      await openBusy('close_wait_2.db');
      addTearDown(() {
        HistoryDb.resetInstanceForTesting();
      });
    });

    test('has ended before the next test', () {
      expect(HistoryDb.closingForTesting, isNull);
    });
  });

  group('a database that several tests share', () {
    late HistoryDb shared;
    setUpAll(() async {
      shared = await HistoryDb.instance(dbPath: ':memory:');
    });
    tearDownAll(() => HistoryDb.resetInstanceForTesting());

    for (final turn in ['first', 'second']) {
      test('stays open for the $turn test', () async {
        expect(HistoryDb.closingForTesting, isNull);
        expect(await HistoryDb.instance(dbPath: ':memory:'), same(shared));
        expect(await shared.postsByIds(['none']), isEmpty);
      });
    }
  });
}
