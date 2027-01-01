import 'dart:async';
import 'dart:io';

import 'package:easysave/services/history_db.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
// The only place that knows which test file is running.
// ignore: depend_on_referenced_packages, implementation_imports
import 'package:test_api/src/backend/invoker.dart' show Invoker;

/// Each test file runs in a separate isolate. Never sweep the shared TEMP:
/// other files may still have live databases there.
final class _SuiteTemp extends IOOverrides {
  _SuiteTemp(this.root);
  // Delegate type probes to dart:io itself. On Windows the inherited
  // IOOverrides probe can report notFound for an existing directory.
  T _native<T>(T Function() probe) {
    IOOverrides.global = null;
    try {
      return probe();
    } finally {
      IOOverrides.global = this;
    }
  }

  @override
  Future<FileSystemEntityType> fseGetType(String path, bool followLinks) =>
      _native(() => FileSystemEntity.type(path, followLinks: followLinks));

  @override
  FileSystemEntityType fseGetTypeSync(String path, bool followLinks) =>
      _native(() => FileSystemEntity.typeSync(path, followLinks: followLinks));

  final Directory root;
  Directory? directory;

  @override
  Directory getSystemTempDirectory() =>
      directory ??= root.createTempSync('easysave-flutter-');
}

const _deleteLimit = Duration(seconds: 8);
const _closeLimit = Duration(seconds: 8);

/// An open that never finished holds sqflite's lock, and a delete then waits
/// forever. Go on, but say so: tools/gate.ps1 counts these warnings.
Future<void> _deleteDatabase(String path) async {
  final clock = Stopwatch()..start();
  await databaseFactoryFfi.deleteDatabase(path).timeout(
    _deleteLimit,
    onTimeout: () {
      final suite = Invoker.current?.liveTest.suite.path ?? 'unknown';
      stderr.writeln(
        '[TEST_CLEANUP] WARNING delete_database_timeout '
        'file=${suite.split(RegExp(r'[/\\]')).last} '
        'stage=tearDownAll/delete_database '
        'waited_ms=${clock.elapsedMilliseconds}',
      );
    },
  );
}

Future<void> testExecutable(FutureOr<void> Function() testMain) async {
  // Flutter runs each test file in its own isolate. The FFI default path
  // would otherwise point all workers at the same database on disk.
  final dir = await Directory.systemTemp.createTemp('es-ffi-');
  await databaseFactoryFfi.setDatabasesPath(dir.absolute.path);
  final temp = _SuiteTemp(Directory.systemTemp);
  IOOverrides.global = temp;
  // Many tests start closing the history database and do not wait for it. The
  // next test could then be given one that is still closing. Declared first, so
  // it runs after the test's own cleanup. It closes nothing itself: some files
  // share one database between their tests.
  tearDown(() async {
    await HistoryDb.closingForTesting?.timeout(
      _closeLimit,
      onTimeout: () =>
          stderr.writeln('[TEST_CLEANUP] type=sqlite_test_end count=1'),
    );
  });
  await testMain();
  tearDownAll(() async {
    // A worker can finish while an in-memory operation is still parked on
    // a widget's stopped clock. Keep reset awaiting close, but bound the
    // suite's final wait so that worker shutdown can release native handles.
    await HistoryDb.resetInstanceForTesting().timeout(
      _closeLimit,
      onTimeout: () => stderr.writeln('[TEST_CLEANUP] type=sqlite count=1'),
    );
    IOOverrides.global = null;
    // Let sqflite release cached connections before removing Windows files.
    try {
      // Relative database names can include subdirectories.
      final files = dir.list(recursive: true, followLinks: false);
      await for (final file in files) {
        if (file is File && file.path.endsWith('.db')) {
          await _deleteDatabase(file.path);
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
    final suiteDir = temp.directory;
    if (suiteDir == null) return;
    for (var attempt = 0; attempt < 5; attempt++) {
      try {
        if (await suiteDir.exists()) await suiteDir.delete(recursive: true);
        return;
      } on FileSystemException {
        if (attempt < 4) {
          await Future<void>.delayed(Duration(milliseconds: 25 << attempt));
        }
      }
    }
    stderr.writeln('[TEST_CLEANUP] type=flutter count=1');
  });
}
