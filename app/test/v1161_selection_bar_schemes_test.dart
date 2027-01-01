import 'dart:convert';

import 'package:easysave/core/dev_log.dart';
import 'package:easysave/pages/history_page.dart';
import 'package:easysave/services/download_manager.dart';
import 'package:easysave/services/gallery_locator_service.dart';
import 'package:easysave/services/history_db.dart';
import 'package:easysave/services/selection_bar_style.dart';
import 'package:easysave/services/thumbnail_diagnostics.dart';
import 'package:easysave/theme/app_theme.dart';
import 'package:easysave/widgets/history_selection_bars.dart';
import 'package:easysave/widgets/verified_asset_image.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'support/pump_until_ui.dart';

const _mediaChannel = MethodChannel('easysave/media');
const _driveChannel = MethodChannel('easysave/drive');
const _driveEventChannel = MethodChannel('easysave/drive/events');
const _devLogChannel = MethodChannel('easysave/dev_log');

HistoryRecord _post(
  String id,
  String title, {
  required FileStatus status,
  String? mediaId,
}) => HistoryRecord(
  platform: 'xhs',
  postId: id,
  postUrl: 'https://www.xiaohongshu.com/explore/$id',
  title: title,
  fileCount: 1,
  createdAt: DateTime.utc(2026, 12, 3),
  itemsJson: jsonEncode([
    {'type': 'image', 'url': 'https://cdn.example/$id.jpg'},
  ]),
  files: [
    HistoryFile(
      itemIndex: 1,
      isImage: true,
      filename: '$id.jpg',
      savedAt: 1700000000000,
      status: status,
      mediaId: mediaId,
    ),
  ],
);

Future<void> _settle(WidgetTester tester, {int steps = 10}) async {
  for (var i = 0; i < steps; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 25)),
    );
    await tester.pump(const Duration(milliseconds: 50));
  }
}

void _installHarness(WidgetTester tester) {
  SharedPreferences.setMockInitialValues({});
  HistoryDb.resetInstanceForTesting();
  GalleryLocatorService.instance.resetForTesting();
  ThumbnailDiagnostics.instance.resetForTesting();
  VerifiedAssetImage.resetKnownPresentForTesting();
  DownloadManager.instance.clearBatchesForTesting();
  DevLog.resetRecentForTesting();
  for (final channel in [
    _mediaChannel,
    _driveChannel,
    _driveEventChannel,
    _devLogChannel,
  ]) {
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      channel,
      (_) async => null,
    );
  }
  addTearDown(() async {
    await tester.pumpWidget(const SizedBox());
    for (final channel in [
      _mediaChannel,
      _driveChannel,
      _driveEventChannel,
      _devLogChannel,
    ]) {
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        channel,
        null,
      );
    }
    HistoryDb.resetInstanceForTesting();
    GalleryLocatorService.instance.resetForTesting();
    ThumbnailDiagnostics.instance.resetForTesting();
    VerifiedAssetImage.resetKnownPresentForTesting();
    DownloadManager.instance.clearBatchesForTesting();
    DevLog.resetRecentForTesting();
  });
}

void main() {
  HistorySelectionModel panelModel({bool postMode = true, bool full = false}) =>
      HistorySelectionModel.fromIndices(
        totalSelectedCount: 2,
        postMode: postMode,
        showDeleted: full,
        shareIndices: const [0],
        backupIndices: full ? const [0] : const [],
        freeSpaceIndices: full ? const [0] : const [],
        downloadIndices: full ? const [0] : const [],
        redownloadIndices: full ? const [0] : const [],
        recoverDeletedIndices: full ? const [0] : const [],
      );

  Finder action(HistorySelectionActionKind kind) =>
      find.byKey(Key('selection_action_${kind.name}'));

  testWidgets('A and B fit short captions below their icons at 320dp', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(320, 720);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    for (final (bar, model) in [
      (
        FixedIconSelectionBar(model: panelModel(full: true), onAction: (_) {}),
        panelModel(full: true),
      ),
      (
        AdaptiveIconSelectionBar(
          model: panelModel(full: true),
          onAction: (_) {},
        ),
        panelModel(full: true),
      ),
    ]) {
      await tester.pumpWidget(
        MaterialApp(home: Scaffold(bottomNavigationBar: bar)),
      );
      for (final (kind, short) in [
        (HistorySelectionActionKind.share, '分享'),
        (HistorySelectionActionKind.backup, '上传'),
        (HistorySelectionActionKind.freeSpace, '释放'),
        (HistorySelectionActionKind.download, '本地化'),
        (HistorySelectionActionKind.delete, '删除'),
      ]) {
        final button = action(kind);
        final glyph = find.descendant(of: button, matching: find.byType(Icon));
        final caption = find.descendant(of: button, matching: find.text(short));
        expect(
          tester.getBottomLeft(glyph).dy,
          lessThan(tester.getTopLeft(caption).dy),
        );
        expect(
          tester.getRect(button).contains(tester.getCenter(caption)),
          isTrue,
        );
        expect(
          tester.renderObject<RenderParagraph>(caption).didExceedMaxLines,
          isFalse,
        );
        final item = model.allActions.firstWhere((item) => item.kind == kind);
        final tooltip = item.badgeCount == null
            ? item.label
            : '${item.label} (${item.badgeCount}/${model.totalSelectedCount})';
        expect(find.byTooltip(tooltip), findsOneWidget);
      }
      final more = find.byKey(const Key('selection_more_btn'));
      expect(
        find.descendant(of: more, matching: find.text('更多')),
        findsOneWidget,
      );
      expect(
        tester.getSize(find.byWidget(bar)).height,
        kBottomNavigationBarHeight,
      );
      expect(tester.takeException(), isNull);
    }
  });

  testWidgets(
    'A keeps fixed disabled slots, partial tooltip and both overflow actions',
    (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            bottomNavigationBar: FixedIconSelectionBar(
              model: panelModel(postMode: false),
              onAction: (_) {},
            ),
          ),
        ),
      );
      final kinds = [
        HistorySelectionActionKind.share,
        HistorySelectionActionKind.backup,
        HistorySelectionActionKind.freeSpace,
        HistorySelectionActionKind.download,
        HistorySelectionActionKind.delete,
      ];
      expect(find.byType(IconButton), findsWidgets);
      for (final kind in kinds) {
        final button = tester.widget<IconButton>(action(kind));
        expect(
          button.onPressed != null,
          kind == HistorySelectionActionKind.share,
        );
      }
      expect(find.byType(SelectionCountBadge), findsOneWidget);
      await tester.longPress(action(HistorySelectionActionKind.share));
      await tester.pumpAndSettle();
      expect(find.text('分享 (1/2)'), findsOneWidget);
      await tester.tap(find.byKey(const Key('selection_more_btn')));
      await tester.pumpAndSettle();
      for (final label in ['重下', '找回']) {
        expect(
          tester
              .widget<PopupMenuItem>(
                find.ancestor(
                  of: find.text(label),
                  matching: find.byType(
                    PopupMenuItem<HistorySelectionActionItem>,
                  ),
                ),
              )
              .enabled,
          isFalse,
        );
      }
    },
  );

  testWidgets(
    'C aligns eight actions in a two by four grid with tag seventh and delete eighth',
    (tester) async {
      HistorySelectionActionItem? tapped;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            bottomNavigationBar: PanelSelectionBar(
              model: panelModel(),
              onAction: (item) => tapped = item,
              grid: true,
            ),
          ),
        ),
      );
      final share = action(HistorySelectionActionKind.share);
      final redownload = action(HistorySelectionActionKind.redownload);
      expect(tester.getCenter(share).dx, tester.getCenter(redownload).dx);
      expect(
        tester.getCenter(share).dy,
        lessThan(tester.getCenter(redownload).dy),
      );
      expect(find.text('找回'), findsOneWidget);
      expect(find.byType(SelectionCountBadge), findsOneWidget);
      expect(find.byType(IconButton), findsNWidgets(8));
      expect(tester.widget<IconButton>(redownload).onPressed, isNull);
      await tester.tap(redownload);
      expect(tapped, isNull);
      final tag = action(HistorySelectionActionKind.tag);
      final delete = action(HistorySelectionActionKind.delete);
      expect(
        tester.getCenter(tag).dx,
        tester.getCenter(action(HistorySelectionActionKind.freeSpace)).dx,
      );
      expect(
        tester.getCenter(delete).dx,
        tester.getCenter(action(HistorySelectionActionKind.download)).dx,
      );
      expect(tester.getCenter(tag).dy, tester.getCenter(redownload).dy);
      expect(tester.getCenter(delete).dy, tester.getCenter(redownload).dy);
      await tester.tap(delete);
      expect(tapped?.kind, HistorySelectionActionKind.delete);
    },
  );

  testWidgets('D animates available rows and shows post and media counts', (
    tester,
  ) async {
    var model = panelModel();
    late StateSetter update;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          bottomNavigationBar: StatefulBuilder(
            builder: (context, setState) {
              update = setState;
              return PanelSelectionBar(
                model: model,
                onAction: (_) {},
                grid: false,
              );
            },
          ),
        ),
      ),
    );
    final panel = find.byType(PanelSelectionBar);
    final before = tester.getSize(panel).height;
    expect(find.text('1 个帖子可用'), findsOneWidget);
    update(() => model = panelModel(full: true));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 80));
    final during = tester.getSize(panel).height;
    await tester.pumpAndSettle();
    expect(during, greaterThan(before));
    expect(tester.getSize(panel).height, greaterThan(during));
    final list = find.descendant(of: panel, matching: find.byType(Scrollable));
    final delete = action(HistorySelectionActionKind.delete);
    await tester.scrollUntilVisible(delete, 100, scrollable: list);
    expect(
      tester.getCenter(delete).dy,
      greaterThan(
        tester.getCenter(action(HistorySelectionActionKind.recoverDeleted)).dy,
      ),
    );
    update(() => model = panelModel(postMode: false));
    await tester.pumpAndSettle();
    expect(find.text('1 项可用'), findsOneWidget);
    expect(find.text('删除'), findsNothing);
  });

  testWidgets('all eight action icons use the theme color or disabled grey', (
    tester,
  ) async {
    for (final theme in [buildLightTheme(), buildDarkTheme()]) {
      for (final full in [true, false]) {
        await tester.pumpWidget(
          MaterialApp(
            theme: theme,
            themeAnimationDuration: Duration.zero,
            home: Scaffold(
              bottomNavigationBar: PanelSelectionBar(
                model: panelModel(full: full),
                onAction: (_) {},
                grid: true,
              ),
            ),
          ),
        );
        for (final item in panelModel(full: full).allActions) {
          final finder = action(item.kind);
          final icon = tester.widget<Icon>(
            find.descendant(of: finder, matching: find.byType(Icon)),
          );
          expect(
            icon.color,
            AppTokens.selectionActionColor(
              tester.element(finder),
              item.kind,
              enabled: item.enabled,
            ),
          );
          if (item.enabled) {
            final dark = theme.brightness == Brightness.dark;
            final expected = switch (item.kind) {
              HistorySelectionActionKind.share =>
                dark ? AppTokens.darkTextPrimary : AppTokens.textPrimary,
              HistorySelectionActionKind.backup =>
                dark ? const Color(0xFF5AA9F0) : const Color(0xFF176BA9),
              HistorySelectionActionKind.download =>
                dark ? const Color(0xFF8BD46E) : const Color(0xFF3D7A24),
              HistorySelectionActionKind.tag =>
                dark ? const Color(0xFFA98BF5) : const Color(0xFF6B3FCC),
              _ => null,
            };
            if (expected != null) expect(icon.color, expected);
          }
          if (!item.enabled) {
            expect(
              icon.color,
              Theme.of(
                tester.element(finder),
              ).colorScheme.onSurface.withValues(alpha: 0.38),
            );
          } else {
            final foreground = icon.color!.computeLuminance();
            final background = theme.colorScheme.surface.computeLuminance();
            final contrast = foreground > background
                ? (foreground + 0.05) / (background + 0.05)
                : (background + 0.05) / (foreground + 0.05);
            expect(contrast, greaterThanOrEqualTo(3), reason: item.label);
            if (item.kind == HistorySelectionActionKind.redownload) {
              if (theme.brightness == Brightness.dark) {
                expect(icon.color, const Color(0xFFF28CB1));
              }
              expect(
                HSLColor.fromColor(icon.color!).hue,
                inInclusiveRange(330, 345),
              );
            }
          }
        }
      }
    }
  });

  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  group('v1.16.1 Scheme B (AdaptiveIconSelectionBar)', () {
    testWidgets(
      'shows only enabled actions in global order with delete far right and no more when <= 5',
      (tester) async {
        final model = HistorySelectionModel.fromIndices(
          totalSelectedCount: 3,
          postMode: true,
          showDeleted: false,
          shareIndices: const [0, 1],
          backupIndices: const [],
          freeSpaceIndices: const [0],
          downloadIndices: const [],
          redownloadIndices: const [2],
          recoverDeletedIndices: const [],
        );
        HistorySelectionActionItem? tapped;

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              bottomNavigationBar: AdaptiveIconSelectionBar(
                model: model,
                onAction: (item) => tapped = item,
              ),
            ),
          ),
        );

        expect(find.byKey(const Key('selection_action_share')), findsOneWidget);
        expect(find.byKey(const Key('selection_action_backup')), findsNothing);
        expect(
          find.byKey(const Key('selection_action_freeSpace')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('selection_action_download')),
          findsNothing,
        );
        expect(
          find.byKey(const Key('selection_action_redownload')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('selection_action_delete')),
          findsOneWidget,
        );
        expect(find.byKey(const Key('selection_more_btn')), findsNothing);

        final shareX = tester
            .getTopLeft(find.byKey(const Key('selection_action_share')))
            .dx;
        final freeX = tester
            .getTopLeft(find.byKey(const Key('selection_action_freeSpace')))
            .dx;
        final redownloadX = tester
            .getTopLeft(find.byKey(const Key('selection_action_redownload')))
            .dx;
        final deleteX = tester
            .getTopLeft(find.byKey(const Key('selection_action_delete')))
            .dx;
        expect(shareX, lessThan(freeX));
        expect(freeX, lessThan(redownloadX));
        expect(redownloadX, lessThan(deleteX));

        await tester.tap(find.byKey(const Key('selection_action_freeSpace')));
        expect(tapped?.kind, HistorySelectionActionKind.freeSpace);
      },
    );

    testWidgets('fits six equal touch slots of at least 48dp at 320dp', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(320, 640);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final model = HistorySelectionModel.fromIndices(
        totalSelectedCount: 120,
        postMode: true,
        showDeleted: true,
        shareIndices: List<int>.generate(105, (i) => i),
        backupIndices: const [0, 1],
        freeSpaceIndices: const [0],
        downloadIndices: const [2],
        redownloadIndices: const [3],
        recoverDeletedIndices: const [4],
      );
      HistorySelectionActionItem? tapped;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            bottomNavigationBar: AdaptiveIconSelectionBar(
              model: model,
              onAction: (item) => tapped = item,
            ),
          ),
        ),
      );

      expect(find.byKey(const Key('selection_action_share')), findsOneWidget);
      expect(find.byKey(const Key('selection_action_backup')), findsOneWidget);
      expect(
        find.byKey(const Key('selection_action_freeSpace')),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('selection_action_download')),
        findsOneWidget,
      );
      expect(find.byKey(const Key('selection_more_btn')), findsOneWidget);
      expect(find.byKey(const Key('selection_action_delete')), findsOneWidget);
      expect(
        find.byKey(const Key('selection_action_redownload')),
        findsNothing,
      );
      expect(
        find.byKey(const Key('selection_action_recoverDeleted')),
        findsNothing,
      );

      final slots = [
        for (final name in ['share', 'backup', 'freeSpace', 'download'])
          find.byKey(Key('selection_action_$name')),
        find.byKey(const Key('selection_more_btn')),
        find.byKey(const Key('selection_action_delete')),
      ].map(tester.getRect).toList();
      for (var i = 0; i < slots.length; i++) {
        expect(slots[i].width, closeTo(slots.first.width, 0.001));
        expect(slots[i].width, greaterThanOrEqualTo(48));
        expect(slots[i].height, greaterThanOrEqualTo(48));
        if (i > 0) expect(slots[i].left, closeTo(slots[i - 1].right, 0.001));
      }

      // Badge 105 renders as 99+.
      expect(find.text('99+'), findsOneWidget);
      // Tooltip includes count for partial actions.
      expect(find.byTooltip('分享 (105/120)'), findsOneWidget);
      expect(find.byTooltip('删除'), findsOneWidget);

      // More sits immediately left of delete.
      final downloadX = tester
          .getTopLeft(find.byKey(const Key('selection_action_download')))
          .dx;
      final moreX = tester
          .getTopLeft(find.byKey(const Key('selection_more_btn')))
          .dx;
      final deleteX = tester
          .getTopLeft(find.byKey(const Key('selection_action_delete')))
          .dx;
      expect(downloadX, lessThan(moreX));
      expect(moreX, lessThan(deleteX));

      await tester.tap(find.byKey(const Key('selection_more_btn')));
      await tester.pumpAndSettle();
      expect(find.text('重下 (1)'), findsOneWidget);
      expect(find.text('找回 (1)'), findsOneWidget);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.text('重下 (1)'), findsNothing);
      expect(find.byType(AdaptiveIconSelectionBar), findsOneWidget);
      expect(tapped, isNull);
      await tester.tap(find.byKey(const Key('selection_more_btn')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('找回 (1)'));
      await tester.pumpAndSettle();
      expect(tapped?.kind, HistorySelectionActionKind.recoverDeleted);
      expect(tester.takeException(), isNull);
    });

    testWidgets(
      'media grid mode shows up to 5 actions directly and overflows > 5 to far-right more',
      (tester) async {
        final fiveModel = HistorySelectionModel.fromIndices(
          totalSelectedCount: 3,
          postMode: false,
          showDeleted: false,
          shareIndices: const [0],
          backupIndices: const [0],
          freeSpaceIndices: const [0],
          downloadIndices: const [1],
          redownloadIndices: const [2],
          recoverDeletedIndices: const [],
        );
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              bottomNavigationBar: AdaptiveIconSelectionBar(
                model: fiveModel,
                onAction: (_) {},
              ),
            ),
          ),
        );
        expect(find.byKey(const Key('selection_action_share')), findsOneWidget);
        expect(
          find.byKey(const Key('selection_action_freeSpace')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('selection_action_download')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('selection_action_redownload')),
          findsOneWidget,
        );
        expect(find.byKey(const Key('selection_action_delete')), findsNothing);
        expect(find.byKey(const Key('selection_more_btn')), findsNothing);
      },
    );

    testWidgets(
      'keeps delete fixed on far right and preceding buttons stationary when actions change',
      (tester) async {
        tester.view.physicalSize = const Size(360, 640);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final before = HistorySelectionModel.fromIndices(
          totalSelectedCount: 2,
          postMode: true,
          showDeleted: false,
          shareIndices: const [0],
          backupIndices: const [0],
          freeSpaceIndices: const [0],
          downloadIndices: const [],
          redownloadIndices: const [],
          recoverDeletedIndices: const [],
        );
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              bottomNavigationBar: AdaptiveIconSelectionBar(
                model: before,
                onAction: (_) {},
              ),
            ),
          ),
        );
        final shareBefore = tester
            .getTopLeft(find.byKey(const Key('selection_action_share')))
            .dx;
        final freeBefore = tester
            .getTopLeft(find.byKey(const Key('selection_action_freeSpace')))
            .dx;
        final deleteBefore = tester
            .getTopLeft(find.byKey(const Key('selection_action_delete')))
            .dx;

        // Remove backup (in between share and freeSpace); share and delete must not move.
        final after = HistorySelectionModel.fromIndices(
          totalSelectedCount: 2,
          postMode: true,
          showDeleted: false,
          shareIndices: const [0],
          backupIndices: const [],
          freeSpaceIndices: const [0],
          downloadIndices: const [],
          redownloadIndices: const [],
          recoverDeletedIndices: const [],
        );
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              bottomNavigationBar: AdaptiveIconSelectionBar(
                model: after,
                onAction: (_) {},
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final shareAfter = tester
            .getTopLeft(find.byKey(const Key('selection_action_share')))
            .dx;
        final freeAfter = tester
            .getTopLeft(find.byKey(const Key('selection_action_freeSpace')))
            .dx;
        final deleteAfter = tester
            .getTopLeft(find.byKey(const Key('selection_action_delete')))
            .dx;
        expect(shareAfter, shareBefore);
        expect(deleteAfter, deleteBefore);
        expect(freeAfter, lessThan(freeBefore));
      },
    );

    testWidgets(
      'long-pressing icon buttons shows tooltip overlay including partial count',
      (tester) async {
        final model = HistorySelectionModel.fromIndices(
          totalSelectedCount: 5,
          postMode: true,
          showDeleted: false,
          shareIndices: const [0, 2],
          backupIndices: const [],
          freeSpaceIndices: const [],
          downloadIndices: const [],
          redownloadIndices: const [],
          recoverDeletedIndices: const [],
        );

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              bottomNavigationBar: AdaptiveIconSelectionBar(
                model: model,
                onAction: (_) {},
              ),
            ),
          ),
        );

        await tester.longPress(find.byKey(const Key('selection_action_share')));
        await tester.pump(const Duration(milliseconds: 800));
        expect(find.text('分享 (2/5)'), findsOneWidget);

        await tester.longPress(
          find.byKey(const Key('selection_action_delete')),
        );
        await tester.pump(const Duration(milliseconds: 800));
        expect(find.text('删除', findRichText: true), findsNWidgets(2));
      },
    );
  });

  group('v1.16.1 HistoryPage Scheme B integration', () {
    testWidgets(
      'HistoryPage with explicit Scheme B shows adaptive bar: lost post shows redownload and delete, and select all opens batch delete',
      (tester) async {
        SelectionBarStyleController.set(SelectionBarStyle.b);
        addTearDown(() => SelectionBarStyleController.set(SelectionBarStyleController.defaultStyle));
        _installHarness(tester);
        tester.view.physicalSize = const Size(1170, 2532);
        tester.view.devicePixelRatio = 3;
        addTearDown(tester.view.reset);

        await tester.runAsync(() async {
          final db = await HistoryDb.instance(dbPath: ':memory:');
          HistoryDb.setInstanceForTesting(db);
          await db.clear();
          await db.upsert(
            _post('lost_b1', '丢失帖子B', status: FileStatus.notFound),
          );
          await db.upsert(
            _post('lost_b2', '第二个丢失帖子', status: FileStatus.notFound),
          );
        });

        await tester.pumpWidget(const MaterialApp(home: HistoryPage()));
        await pumpUntilUi(
          tester,
          description: 'the lost post is shown',
          ready: () => find.text('丢失帖子B').evaluate().isNotEmpty,
          frameDuration: const Duration(milliseconds: 20),
        );
        await _settle(tester, steps: 12);

        await tester.longPress(find.text('丢失帖子B'));
        await pumpUntilUi(
          tester,
          description: 'the selection bar is shown',
          ready: () =>
              find.byType(AdaptiveIconSelectionBar).evaluate().isNotEmpty,
          frameDuration: const Duration(milliseconds: 20),
        );
        await _settle(tester, steps: 6);

        expect(find.byType(AdaptiveIconSelectionBar), findsOneWidget);
        expect(
          find.byKey(const Key('selection_action_redownload')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('selection_action_delete')),
          findsOneWidget,
        );
        expect(find.byKey(const Key('selection_action_share')), findsNothing);
        expect(find.byKey(const Key('selection_more_btn')), findsNothing);
        expect(find.byTooltip('重下'), findsOneWidget);
        expect(find.byTooltip('删除'), findsOneWidget);
        await tester.tap(find.text('全选'));
        await tester.pump();
        expect(find.text('已选 2 项'), findsOneWidget);
        await tester.tap(find.byKey(const Key('selection_action_delete')));
        await pumpUntilUi(
          tester,
          description: 'the confirmation is open',
          ready: () => find.text('删除 2 条记录？').evaluate().isNotEmpty,
          frameDuration: const Duration(milliseconds: 20),
        );
        await _settle(tester, steps: 6);
        expect(find.text('删除 2 条记录？'), findsOneWidget);
        await tester.tap(find.text('取消'));
        await pumpUntilUi(
          tester,
          description: 'the confirmation is closed',
          ready: () => find.text('删除 2 条记录？').evaluate().isEmpty,
          frameDuration: const Duration(milliseconds: 20),
        );
        await _settle(tester, steps: 6);
        expect(find.text('删除 2 条记录？'), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );
  });
}
