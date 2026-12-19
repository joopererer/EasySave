import 'dart:async';
import 'dart:io';

import 'package:easysave/services/history_db.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  test('redirected temp supports native directory type probes', () async {
    final path = '${Directory.systemTemp.path}/nested';
    await Directory(path).create();
    expect(
      await FileSystemEntity.type(path, followLinks: false),
      FileSystemEntityType.directory,
    );
    expect(
      FileSystemEntity.typeSync(path, followLinks: false),
      FileSystemEntityType.directory,
    );
  });

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  test(
    'reset closes shared handles before returning and permits reopen',
    () async {
      final directory = Directory.systemTemp;
      expect(directory.path, contains('easysave-flutter-'));
      final path = '${directory.path}/close.db';
      final db = await HistoryDb.instance(dbPath: path);
      HistoryDb.setInstanceForTesting(db);
      final handle = await openDatabase(path);
      expect(handle.isOpen, isTrue);
      await HistoryDb.resetInstanceForTesting();
      expect(handle.isOpen, isFalse);
      final next = await HistoryDb.instance(dbPath: path);
      expect(next, isNot(same(db)));
      await next.clear();
      await HistoryDb.resetInstanceForTesting();
    },
  );

  test(
    'a synchronous reset followed by an open waits for real connections only',
    () async {
      final path = '${Directory.systemTemp.path}/reopen.db';
      final opening = HistoryDb.instance(dbPath: path);
      HistoryDb.setOpeningForTesting(Completer<HistoryDb>().future);
      final closing = HistoryDb.resetInstanceForTesting();
      final next = HistoryDb.instance(dbPath: path);
      await closing;
      expect(await next, isNot(same(await opening)));
      await (await next).clear();
      await HistoryDb.resetInstanceForTesting();
    },
  );
}
