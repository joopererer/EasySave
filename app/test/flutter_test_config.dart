import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

Future<void> testExecutable(FutureOr<void> Function() testMain) async {
  // Flutter runs each test file in its own isolate. The FFI default path
  // would otherwise point all workers at the same database on disk.
  final dir = await Directory.systemTemp.createTemp('es-ffi-');
  await databaseFactoryFfi.setDatabasesPath(dir.absolute.path);
  await testMain();
  tearDownAll(() async {
    // Let sqflite release cached connections before removing Windows files.
    try {
      // Relative database names can include subdirectories.
      final files = dir.list(recursive: true, followLinks: false);
      await for (final file in files) {
        if (file is File && file.path.endsWith('.db')) {
          await databaseFactoryFfi.deleteDatabase(file.path);
        }
      }
    } catch (_) {
      stderr.writeln('[TEST_CLEANUP] type=sqlite count=1');
    }
    try {
      await dir.delete(recursive: true);
    } on FileSystemException {
      stderr.writeln('[TEST_CLEANUP] type=ffi_directory count=1');
    }
  });
}
