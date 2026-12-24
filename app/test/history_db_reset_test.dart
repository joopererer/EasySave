import 'dart:async';
import 'dart:io';

import 'package:easysave/services/history_db.dart';
import 'package:flutter_test/flutter_test.dart';
// The setter accepts only sqflite's own factory type.
// ignore: depend_on_referenced_packages, implementation_imports
import 'package:sqflite_common/src/factory.dart' show SqfliteDatabaseFactory;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  setUpAll(sqfliteFfiInit);

  for (final reopened in [true, false]) {
    test(
      reopened
          ? 'an open that reset gave up on leaves the reopened connection alone'
          : 'an open that reset gave up on is closed when nobody reopened it',
      () async {
        final factory = _GatedFactory();
        databaseFactory = factory;
        addTearDown(() => databaseFactory = databaseFactoryFfi);
        final path = '${Directory.systemTemp.path}/abandoned_$reopened.db';

        final slow = HistoryDb.instance(dbPath: path);
        // Gives up waiting for the slow open.
        await HistoryDb.resetInstanceForTesting();
        final next = reopened ? HistoryDb.instance(dbPath: path) : null;
        await pumpEventQueue();

        // sqflite hands the same connection to both opens. The old one arrives
        // first, before the new one is known to be ready.
        factory.gates.first.complete();
        await slow;
        await pumpEventQueue();
        await Future<void>.delayed(const Duration(milliseconds: 100));
        final connection = await factory.connections.first;
        expect(connection.isOpen, reopened);

        if (next != null) {
          factory.gates.last.complete();
          await (await next).clear();
          expect(await factory.connections.last, same(connection));
          await HistoryDb.resetInstanceForTesting();
          expect(connection.isOpen, isFalse);
        }
      },
    );
  }
}

/// Opens at once, but holds back each result until its gate is completed.
class _GatedFactory implements SqfliteDatabaseFactory {
  final gates = <Completer<void>>[];
  final connections = <Future<Database>>[];

  @override
  Future<Database> openDatabase(
    String path, {
    OpenDatabaseOptions? options,
  }) async {
    final gate = Completer<void>();
    gates.add(gate);
    final opening = databaseFactoryFfi.openDatabase(path, options: options);
    connections.add(opening);
    final db = await opening;
    await gate.future;
    return db;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
