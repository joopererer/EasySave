import 'dart:convert';

import 'package:easysave/core/dev_log.dart';
import 'package:easysave/pages/history_page.dart';
import 'package:easysave/pages/mine_page.dart';
import 'package:easysave/services/auth.dart';
import 'package:easysave/services/download_manager.dart';
import 'package:easysave/services/gallery_locator_service.dart';
import 'package:easysave/services/history_db.dart';
import 'package:easysave/services/selection_bar_style.dart';
import 'package:easysave/services/settings.dart';
import 'package:easysave/services/thumbnail_diagnostics.dart';
import 'package:easysave/widgets/verified_asset_image.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() {
    SelectionBarStyleController.set(SelectionBarStyle.b);
    SharedPreferences.setMockInitialValues({});
  });

  tearDown(() {
    SelectionBarStyleController.set(SelectionBarStyle.b);
  });

  group('v1.16.1 SelectionBarStyle persistence & developer option', () {
    test('AppSettings defaults to SelectionBarStyle.b and persists selectionBarStyle', () async {
      final initial = await AppSettings.load();
      expect(initial.selectionBarStyle, SelectionBarStyle.b);
      expect(SelectionBarStyleController.current, SelectionBarStyle.b);

      initial.selectionBarStyle = SelectionBarStyle.legacy;
      await initial.save();

      SelectionBarStyleController.set(SelectionBarStyle.b);
      final reloaded = await AppSettings.load();
      expect(reloaded.selectionBarStyle, SelectionBarStyle.legacy);
      expect(SelectionBarStyleController.current, SelectionBarStyle.legacy);
    });

    test('AppSettings.load leaves SelectionBarStyleController unchanged when key is absent', () async {
      SelectionBarStyleController.set(SelectionBarStyle.legacy);
      SharedPreferences.setMockInitialValues({});
      final settings = await AppSettings.load();
      expect(settings.selectionBarStyle, SelectionBarStyle.b);
      expect(SelectionBarStyleController.current, SelectionBarStyle.legacy);
    });

    test('AppSettings.load sets SelectionBarStyleController for every valid stored value', () async {
      for (final style in SelectionBarStyle.values) {
        SharedPreferences.setMockInitialValues({'selectionBarStyle': style.name});
        final settings = await AppSettings.load();
        expect(settings.selectionBarStyle, style);
        expect(SelectionBarStyleController.current, style);
      }
    });

    test('AppSettings.load falls back to b without throwing on invalid stored value', () async {
      SelectionBarStyleController.set(SelectionBarStyle.legacy);
      SharedPreferences.setMockInitialValues({'selectionBarStyle': 'invalid_style_xyz'});
      final settings = await AppSettings.load();
      expect(settings.selectionBarStyle, SelectionBarStyle.b);
      expect(SelectionBarStyleController.current, SelectionBarStyle.b);
    });

    testWidgets('MinePage developer option opens single-choice dialog on 320dp narrow screen without overflow', (tester) async {
      tester.view.physicalSize = const Size(320, 720);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      SharedPreferences.setMockInitialValues({
        'developerOptionsVisible': true,
      });

      const packageInfoChannel = MethodChannel('dev.fluttercommunity.plus/package_info');
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        packageInfoChannel,
        (call) async {
          if (call.method == 'getAll') {
            return {
              'appName': 'EasySave',
              'packageName': 'com.easysave.app',
              'version': '1.16.1',
              'buildNumber': '159',
            };
          }
          return null;
        },
      );
      addTearDown(() {
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          packageInfoChannel,
          null,
        );
      });

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: MinePage(
              xhsSessionProbe: ({String entry = ''}) async => SessionStatus.invalid,
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      // Scroll until the developer option tile is visible (avoid pumpAndSettle
      // because DriveBackupBadge uploading/restoring previews spin continuously).
      final scrollable = find.byType(Scrollable).first;
      await tester.scrollUntilVisible(
        find.byKey(const Key('selection_bar_style_tile')),
        300,
        scrollable: scrollable,
      );
      await tester.pump(const Duration(milliseconds: 200));

      expect(find.byKey(const Key('selection_bar_style_tile')), findsOneWidget);
      await tester.tap(find.byKey(const Key('selection_bar_style_tile')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      // Dialog lists all 5 options with 开发中 annotations on A/C/D.
      expect(find.byKey(const Key('selection_bar_style_opt_legacy')), findsOneWidget);
      expect(find.byKey(const Key('selection_bar_style_opt_a')), findsOneWidget);
      expect(find.byKey(const Key('selection_bar_style_opt_b')), findsOneWidget);
      expect(find.byKey(const Key('selection_bar_style_opt_c')), findsOneWidget);
      expect(find.byKey(const Key('selection_bar_style_opt_d')), findsOneWidget);
      expect(find.textContaining('开发中'), findsNWidgets(3));

      await tester.tap(find.byKey(const Key('selection_bar_style_opt_legacy')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      expect(SelectionBarStyleController.current, SelectionBarStyle.legacy);
      final saved = await tester.runAsync(() => AppSettings.load());
      expect(saved!.selectionBarStyle, SelectionBarStyle.legacy);
      expect(tester.takeException(), isNull);
    });

    testWidgets('selecting A, C, or D falls back to legacy HistorySelectionBar on HistoryPage', (tester) async {
      tester.view.physicalSize = const Size(1170, 2532);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      SharedPreferences.setMockInitialValues({'historyLayout': 'list'});
      HistoryDb.resetInstanceForTesting();
      GalleryLocatorService.instance.resetForTesting();
      ThumbnailDiagnostics.instance.resetForTesting();
      VerifiedAssetImage.resetKnownPresentForTesting();
      DownloadManager.instance.clearBatchesForTesting();
      DevLog.resetRecentForTesting();
      for (final ch in const [
        MethodChannel('easysave/media'),
        MethodChannel('easysave/drive'),
        MethodChannel('easysave/drive/events'),
        MethodChannel('easysave/dev_log'),
      ]) {
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(ch, (_) async => null);
      }
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox());
        for (final ch in const [
          MethodChannel('easysave/media'),
          MethodChannel('easysave/drive'),
          MethodChannel('easysave/drive/events'),
          MethodChannel('easysave/dev_log'),
        ]) {
          tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(ch, null);
        }
        HistoryDb.resetInstanceForTesting();
      });

      await tester.runAsync(() async {
        final db = await HistoryDb.instance(dbPath: ':memory:');
        HistoryDb.setInstanceForTesting(db);
        await db.clear();
        await db.upsert(
          HistoryRecord(
            platform: 'xhs',
            postId: 'fb_1',
            postUrl: 'https://www.xiaohongshu.com/explore/fb_1',
            title: '回退对照帖',
            fileCount: 1,
            createdAt: DateTime.utc(2026, 12, 3),
            itemsJson: jsonEncode([{'type': 'image', 'url': 'https://cdn.example/fb_1.jpg'}]),
            files: [
              HistoryFile(
                itemIndex: 1,
                isImage: true,
                filename: 'fb_1.jpg',
                savedAt: 1700000000000,
                status: FileStatus.notFound,
              ),
            ],
          ),
        );
      });

      await tester.pumpWidget(const MaterialApp(home: HistoryPage()));
      for (var i = 0; i < 12; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
        await tester.pump(const Duration(milliseconds: 50));
      }

      await tester.longPress(find.text('回退对照帖'));
      for (var i = 0; i < 6; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
        await tester.pump(const Duration(milliseconds: 50));
      }

      for (final style in [SelectionBarStyle.a, SelectionBarStyle.c, SelectionBarStyle.d]) {
        SelectionBarStyleController.set(style);
        await tester.pump();
        expect(find.byType(HistorySelectionBar), findsOneWidget);
      }
      expect(tester.takeException(), isNull);
    });
  });
}
