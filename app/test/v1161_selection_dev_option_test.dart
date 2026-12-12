import 'dart:convert';

import 'package:easysave/core/dev_log.dart';
import 'package:easysave/pages/cloud_backup_page.dart';
import 'package:easysave/pages/history_page.dart';
import 'package:easysave/pages/mine_page.dart';
import 'package:easysave/services/auth.dart';
import 'package:easysave/services/download_manager.dart';
import 'package:easysave/services/drive_prototype_service.dart';
import 'package:easysave/services/drive_upload_service.dart';
import 'package:easysave/services/free_space_service.dart';
import 'package:easysave/services/gallery_locator_service.dart';
import 'package:easysave/services/history_db.dart';
import 'package:easysave/services/selection_bar_style.dart';
import 'package:easysave/services/settings.dart';
import 'package:easysave/services/thumbnail_diagnostics.dart';
import 'package:easysave/theme/app_theme.dart';
import 'package:easysave/widgets/history_selection_bars.dart';
import 'package:easysave/widgets/verified_asset_image.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _QueueEntryGateway implements CloudBackupGateway {
  @override
  Future<AppSettings> loadSettings() async => AppSettings();

  @override
  Future<DriveAuthState> getAuthState() async =>
      DriveAuthState(signedIn: false, hasDriveScope: false);

  @override
  Future<List<HistoryRecord>> loadAllRecords() async => const [];

  @override
  Future<List<DriveUploadJobStatus>> getQueueSnapshot() async => const [];

  @override
  Future<DriveQueueStatus> getQueueStatus() async =>
      DriveQueueStatus(pausedReason: null, wifiOnly: false);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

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

  testWidgets('cloud backup queue entry uses the backup color in both themes', (
    tester,
  ) async {
    for (final theme in [buildLightTheme(), buildDarkTheme()]) {
      await tester.pumpWidget(
        MaterialApp(
          theme: theme,
          themeAnimationDuration: Duration.zero,
          home: CloudBackupPage(
            gateway: _QueueEntryGateway(),
            freeSpaceEstimateOverride: () async =>
                const FreeSpaceCandidateScanResult(
                  posts: [],
                  allPlatforms: [],
                  totalItems: 0,
                  totalFiles: 0,
                  totalBytes: 0,
                  cumulativeFreedBytes: 0,
                  elapsedMs: 0,
                ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final entry = find.byKey(const Key('cloud_upload_queue_entry'));
      await tester.scrollUntilVisible(entry, 180);
      final icon = find.descendant(
        of: entry,
        matching: find.byIcon(Icons.queue_outlined),
      );
      expect(
        tester.widget<Icon>(icon).color,
        AppTokens.selectionActionColor(
          tester.element(icon),
          HistorySelectionActionKind.backup,
        ),
      );
    }
  });

  group('v1.16.1 SelectionBarStyle persistence & developer option', () {
    test(
      'AppSettings defaults to SelectionBarStyle.b and persists selectionBarStyle',
      () async {
        final initial = await AppSettings.load();
        expect(initial.selectionBarStyle, SelectionBarStyle.b);
        expect(SelectionBarStyleController.current, SelectionBarStyle.b);

        initial.selectionBarStyle = SelectionBarStyle.legacy;
        await initial.save();

        SelectionBarStyleController.set(SelectionBarStyle.b);
        final reloaded = await AppSettings.load();
        expect(reloaded.selectionBarStyle, SelectionBarStyle.legacy);
        expect(SelectionBarStyleController.current, SelectionBarStyle.legacy);
      },
    );

    test(
      'AppSettings.load leaves SelectionBarStyleController unchanged when key is absent',
      () async {
        SelectionBarStyleController.set(SelectionBarStyle.legacy);
        SharedPreferences.setMockInitialValues({});
        final settings = await AppSettings.load();
        expect(settings.selectionBarStyle, SelectionBarStyle.b);
        expect(SelectionBarStyleController.current, SelectionBarStyle.legacy);
      },
    );

    test(
      'AppSettings.load sets SelectionBarStyleController for every valid stored value',
      () async {
        for (final style in SelectionBarStyle.values) {
          SharedPreferences.setMockInitialValues({
            'selectionBarStyle': style.name,
          });
          final settings = await AppSettings.load();
          expect(settings.selectionBarStyle, style);
          expect(SelectionBarStyleController.current, style);
        }
      },
    );

    test(
      'AppSettings.load falls back to b without throwing on invalid stored value',
      () async {
        SelectionBarStyleController.set(SelectionBarStyle.legacy);
        SharedPreferences.setMockInitialValues({
          'selectionBarStyle': 'invalid_style_xyz',
        });
        final settings = await AppSettings.load();
        expect(settings.selectionBarStyle, SelectionBarStyle.b);
        expect(SelectionBarStyleController.current, SelectionBarStyle.b);
      },
    );

    testWidgets(
      'MinePage developer option opens single-choice dialog on 320dp narrow screen without overflow',
      (tester) async {
        tester.view.physicalSize = const Size(320, 720);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        SharedPreferences.setMockInitialValues({
          'developerOptionsVisible': true,
        });

        const packageInfoChannel = MethodChannel(
          'dev.fluttercommunity.plus/package_info',
        );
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
                xhsSessionProbe: ({String entry = ''}) async =>
                    SessionStatus.invalid,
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

        expect(
          find.byKey(const Key('selection_bar_style_tile')),
          findsOneWidget,
        );
        await tester.tap(find.byKey(const Key('selection_bar_style_tile')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));

        expect(
          find.byKey(const Key('selection_bar_style_opt_legacy')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('selection_bar_style_opt_a')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('selection_bar_style_opt_b')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('selection_bar_style_opt_c')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('selection_bar_style_opt_d')),
          findsOneWidget,
        );
        expect(find.textContaining('开发中'), findsNothing);
        expect(find.textContaining('当前回退为现行'), findsNothing);

        for (final style in SelectionBarStyle.values) {
          if (style != SelectionBarStyle.values.first) {
            await tester.tap(find.byKey(const Key('selection_bar_style_tile')));
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 300));
          }
          final option = find.byKey(
            Key('selection_bar_style_opt_${style.name}'),
          );
          await tester.ensureVisible(option);
          await tester.pump();
          await tester.tap(option);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 300));
          expect(SelectionBarStyleController.current, style);
          final saved = await tester.runAsync(() => AppSettings.load());
          expect(saved!.selectionBarStyle, style);
        }
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'selecting A, C, or D renders its bar, remembers collapse, and reveals the focused card',
      (tester) async {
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
          tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            ch,
            (_) async => null,
          );
        }
        addTearDown(() async {
          await tester.pumpWidget(const SizedBox());
          for (final ch in const [
            MethodChannel('easysave/media'),
            MethodChannel('easysave/drive'),
            MethodChannel('easysave/drive/events'),
            MethodChannel('easysave/dev_log'),
          ]) {
            tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
              ch,
              null,
            );
          }
          HistoryDb.resetInstanceForTesting();
        });

        await tester.runAsync(() async {
          final db = await HistoryDb.instance(dbPath: ':memory:');
          HistoryDb.setInstanceForTesting(db);
          await db.clear();
          for (var index = 0; index < 12; index++) {
            await db.upsert(
              HistoryRecord(
                platform: 'xhs',
                postId: 'panel_$index',
                postUrl: 'https://www.xiaohongshu.com/explore/panel_$index',
                title: index == 0 ? '多选方案测试帖' : '多选测试帖 $index',
                fileCount: 1,
                createdAt: DateTime.utc(2026, 12, 3, 12, 0, 12 - index),
                itemsJson: jsonEncode([
                  {
                    'type': 'image',
                    'url': 'https://cdn.example/panel_$index.jpg',
                  },
                ]),
                files: [
                  HistoryFile(
                    itemIndex: 1,
                    isImage: true,
                    filename: 'panel_$index.jpg',
                    savedAt: 1700000000000,
                    status: index == 7 ? FileStatus.found : FileStatus.notFound,
                  ),
                ],
              ),
            );
          }
        });

        for (final theme in [buildLightTheme(), buildDarkTheme()]) {
          await tester.pumpWidget(
            MaterialApp(
              theme: theme,
              themeAnimationDuration: Duration.zero,
              home: const HistoryPage(),
            ),
          );
          await tester.pump();
          for (final (button, glyph, kind) in [
            (
              'upload_queue_button',
              Icons.cloud_upload_outlined,
              HistorySelectionActionKind.backup,
            ),
            (
              'download_queue_button',
              Icons.download_for_offline_outlined,
              HistorySelectionActionKind.download,
            ),
          ]) {
            final icon = find.descendant(
              of: find.byKey(Key(button)),
              matching: find.byIcon(glyph),
            );
            expect(
              tester.widget<Icon>(icon).color,
              AppTokens.selectionActionColor(tester.element(icon), kind),
            );
          }
        }
        for (var i = 0; i < 12; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump(const Duration(milliseconds: 50));
        }

        await tester.longPress(find.text('多选方案测试帖'));
        for (var i = 0; i < 6; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump(const Duration(milliseconds: 50));
        }

        SelectionBarStyleController.set(SelectionBarStyle.legacy);
        await tester.pump();
        expect(find.byType(HistorySelectionBar), findsOneWidget);
        final deleteIcon = tester.widget<Icon>(
          find.descendant(
            of: find.byType(HistorySelectionBar),
            matching: find.byIcon(
              historySelectionActionIcon(HistorySelectionActionKind.delete),
            ),
          ),
        );
        expect(deleteIcon.color, isNull);

        SelectionBarStyleController.set(SelectionBarStyle.a);
        await tester.pump();
        expect(find.byType(FixedIconSelectionBar), findsOneWidget);

        for (final style in [SelectionBarStyle.c, SelectionBarStyle.d]) {
          SelectionBarStyleController.set(style);
          await tester.pumpAndSettle();
          final panel = find.byType(PanelSelectionBar);
          expect(
            tester.widget<PanelSelectionBar>(panel).grid,
            style == SelectionBarStyle.c,
          );
          expect(tester.widget<PanelSelectionBar>(panel).expanded, isTrue);
          await tester.binding.handlePopRoute();
          await tester.pumpAndSettle();
          expect(tester.widget<PanelSelectionBar>(panel).expanded, isFalse);
          await tester.tap(find.text('多选方案测试帖'));
          await tester.pumpAndSettle();
          expect(tester.widget<PanelSelectionBar>(panel).expanded, isFalse);
          await tester.binding.handlePopRoute();
          await tester.pumpAndSettle();
          expect(panel, findsNothing);
          await tester.longPress(find.text('多选方案测试帖'));
          await tester.pumpAndSettle();
          expect(tester.widget<PanelSelectionBar>(panel).expanded, isTrue);
        }
        final panel = find.byType(PanelSelectionBar);
        await tester.binding.handlePopRoute();
        await tester.pumpAndSettle();
        await tester.binding.handlePopRoute();
        await tester.pumpAndSettle();

        SelectionBarStyleController.set(SelectionBarStyle.c);
        final scrollView = find.byKey(
          const PageStorageKey<String>('history_scroll_posts_list'),
        );
        final scrollable = find
            .descendant(of: scrollView, matching: find.byType(Scrollable))
            .first;
        Future<void> putNearBottom(Finder card) async {
          await tester.scrollUntilVisible(card, 160, scrollable: scrollable);
          await tester.pumpAndSettle();
          final position = tester.state<ScrollableState>(scrollable).position;
          final bottom = tester.getBottomLeft(scrollView).dy;
          position.jumpTo(
            position.pixels + tester.getCenter(card).dy - (bottom - 32),
          );
          await tester.pumpAndSettle();
          expect(tester.getCenter(card).dy, greaterThan(bottom - 80));
        }

        final focused = find.text('多选测试帖 6');
        await putNearBottom(focused);
        await tester.longPress(focused);
        await tester.pumpAndSettle();
        expect(tester.widget<PanelSelectionBar>(panel).expanded, isTrue);
        expect(
          tester.getBottomLeft(focused).dy,
          lessThan(tester.getTopLeft(panel).dy),
        );

        await tester.binding.handlePopRoute();
        await tester.pumpAndSettle();
        await tester.binding.handlePopRoute();
        await tester.pumpAndSettle();
        SelectionBarStyleController.set(SelectionBarStyle.d);
        await tester.longPress(focused);
        await tester.pumpAndSettle();
        final before = tester.getSize(panel).height;
        final tapped = find.text('多选测试帖 7');
        await putNearBottom(tapped);
        await tester.tap(tapped);
        await tester.pumpAndSettle();
        expect(tester.getSize(panel).height, greaterThan(before));
        expect(
          tester.getBottomLeft(tapped).dy,
          lessThan(tester.getTopLeft(panel).dy),
        );
        expect(tester.takeException(), isNull);
      },
    );
  });
}
