import 'dart:async';
import 'dart:io';

import 'package:easysave/pages/history_page.dart';
import 'package:easysave/services/gallery_locator_service.dart';
import 'package:easysave/services/history_db.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'support/pump_until_ui.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(sqfliteFfiInit);
  Future<void> exhaustReadRetries(WidgetTester tester) async {
    await tester.pump();
    await tester.pump(const Duration(seconds: 6));
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pump(const Duration(seconds: 6));
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump(const Duration(seconds: 6));
    await tester.pump();
  }
  testWidgets('HistoryPage retry starts a fresh database read after timed-out open', (tester) async {
    SharedPreferences.setMockInitialValues({});
    HistoryDb.resetInstanceForTesting();
    GalleryLocatorService.instance.resetForTesting();
    databaseFactory = databaseFactoryFfi;
    late String originalPath;
    final directory = Directory('build/v1410/history-retry')
      ..createSync(recursive: true);
    await tester.runAsync(() async {
      originalPath = await databaseFactoryFfi.getDatabasesPath();
      await databaseFactoryFfi.setDatabasesPath(directory.absolute.path);
    });
    final opening = Completer<HistoryDb>();
    HistoryDb.setOpeningForTesting(opening.future);
    const photos = MethodChannel('com.fluttercandies/photo_manager');
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(photos, (_) async => 0);
    try {
      await tester.pumpWidget(const MaterialApp(home: HistoryPage()));
      await tester.pump();
      await exhaustReadRetries(tester);
      expect(find.text('重试'), findsOneWidget);
      expect(opening.isCompleted, isFalse);
      // Storage becomes available. The pending first native operation never
      // answers, so retry must not reuse the poisoned singleton future.
      await tester.tap(find.text('重试'));
      await pumpUntilUi(
        tester,
        description: 'empty history after retrying the database open',
        ready: () => find.text('还没有下载记录，去首页解析第一条帖子吧').evaluate().isNotEmpty,
      );
      expect(opening.isCompleted, isFalse);
      expect(find.textContaining('记录读取失败'), findsNothing);
      expect(find.text('还没有下载记录，去首页解析第一条帖子吧'), findsOneWidget);
      await waitForHistoryCatalogTransactions(tester);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(photos, null);
      GalleryLocatorService.instance.resetForTesting();
      HistoryDb.resetInstanceForTesting();
      await tester.runAsync(() => databaseFactoryFfi.setDatabasesPath(originalPath));
      databaseFactory = databaseFactoryFfi;
    }
  });

  testWidgets('HistoryPage retains saved content across timeout and refreshes after recovery', (tester) async {
    SharedPreferences.setMockInitialValues({});
    databaseFactory = databaseFactoryFfi;
    HistoryDb.resetInstanceForTesting();
    GalleryLocatorService.instance.resetForTesting();
    late HistoryDb ready;
    await tester.runAsync(() async {
      ready = await HistoryDb.instance(dbPath: ':memory:');
      await ready.upsert(HistoryRecord(
        platform: 'instagram',
        postId: 'history-error-recovery',
        postUrl: 'https://www.instagram.com/p/HistoryErrorRecovery/',
        title: 'Saved after retry',
        fileCount: 0,
        createdAt: DateTime(2026),
      ));
      HistoryDb.setInstanceForTesting(ready);
    });
    const photos = MethodChannel('com.fluttercandies/photo_manager');
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(photos, (_) async => 0);
    try {
      await tester.pumpWidget(const MaterialApp(home: HistoryPage()));
      await pumpUntilUi(
        tester,
        description: 'the saved post is shown',
        ready: () => find.text('Saved after retry').evaluate().isNotEmpty,
        frameDuration: const Duration(milliseconds: 20),
      );
      for (var i = 0; i < 10; i++) {
        await tester.pump();
        await tester.runAsync(() async {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        });
      }
      await tester.pump();
      expect(find.text('Saved after retry'), findsOneWidget);
      final hung = Completer<HistoryDb>();
      HistoryDb.setOpeningForTesting(hung.future);
      final refresh = tester.state<HistoryPageState>(find.byType(HistoryPage)).reload();
      await exhaustReadRetries(tester);
      await refresh;
      expect(find.textContaining('记录读取失败'), findsNothing);
      expect(find.text('Saved after retry'), findsOneWidget,
          reason: 'Exhausted transient retries must retain the last successful content.');
      // A subsequent refresh has a healthy data source and reloads the saved
      // content without leaving the failed native read attached to the page.
      HistoryDb.setInstanceForTesting(ready);
      final retry = tester.state<HistoryPageState>(find.byType(HistoryPage)).reload();
      var reloaded = false;
      unawaited(retry.whenComplete(() => reloaded = true));
      await pumpUntilUi(
        tester,
        description: 'the reload finishes',
        ready: () => reloaded,
        frameDuration: const Duration(milliseconds: 20),
      );
      for (var i = 0; i < 10; i++) {
        await tester.pump();
        await tester.runAsync(() async {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        });
      }
      await tester.pump();
      await retry;
      expect(find.textContaining('记录读取失败'), findsNothing);
      expect(find.text('Saved after retry'), findsOneWidget);
      expect(hung.isCompleted, isFalse);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(photos, null);
      GalleryLocatorService.instance.resetForTesting();
      HistoryDb.resetInstanceForTesting();
    }
  });
}
