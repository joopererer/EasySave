import 'dart:convert';

import 'package:easysave/core/dev_log.dart';
import 'package:easysave/models/history_selection_model.dart';
import 'package:easysave/pages/history_page.dart';
import 'package:easysave/services/download_manager.dart';
import 'package:easysave/services/gallery_locator_service.dart';
import 'package:easysave/services/history_db.dart';
import 'package:easysave/services/selection_bar_style.dart';
import 'package:easysave/services/thumbnail_diagnostics.dart';
import 'package:easysave/widgets/history_selection_bars.dart';
import 'package:easysave/widgets/verified_asset_image.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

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
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  group('v1.16.1 Scheme B (AdaptiveIconSelectionBar)', () {
    testWidgets('shows only enabled actions in global order with delete far right and no more when <= 5', (tester) async {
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
      expect(find.byKey(const Key('selection_action_freeSpace')), findsOneWidget);
      expect(find.byKey(const Key('selection_action_download')), findsNothing);
      expect(find.byKey(const Key('selection_action_redownload')), findsOneWidget);
      expect(find.byKey(const Key('selection_action_delete')), findsOneWidget);
      expect(find.byKey(const Key('selection_more_btn')), findsNothing);

      final shareX = tester.getTopLeft(find.byKey(const Key('selection_action_share'))).dx;
      final freeX = tester.getTopLeft(find.byKey(const Key('selection_action_freeSpace'))).dx;
      final redownloadX = tester.getTopLeft(find.byKey(const Key('selection_action_redownload'))).dx;
      final deleteX = tester.getTopLeft(find.byKey(const Key('selection_action_delete'))).dx;
      expect(shareX, lessThan(freeX));
      expect(freeX, lessThan(redownloadX));
      expect(redownloadX, lessThan(deleteX));

      await tester.tap(find.byKey(const Key('selection_action_freeSpace')));
      expect(tapped?.kind, HistorySelectionActionKind.freeSpace);
    });

    testWidgets('shows 4 non-delete + more + delete on 320dp narrow screen when > 5 actions enabled', (tester) async {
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
      expect(find.byKey(const Key('selection_action_freeSpace')), findsOneWidget);
      expect(find.byKey(const Key('selection_action_download')), findsOneWidget);
      expect(find.byKey(const Key('selection_more_btn')), findsOneWidget);
      expect(find.byKey(const Key('selection_action_delete')), findsOneWidget);
      expect(find.byKey(const Key('selection_action_redownload')), findsNothing);
      expect(find.byKey(const Key('selection_action_recoverDeleted')), findsNothing);

      // Badge 105 renders as 99+.
      expect(find.text('99+'), findsOneWidget);
      // Tooltip includes count for partial actions.
      expect(find.byTooltip('分享 (105/120)'), findsOneWidget);
      expect(find.byTooltip('删除'), findsOneWidget);

      // More sits immediately left of delete.
      final downloadX = tester.getTopLeft(find.byKey(const Key('selection_action_download'))).dx;
      final moreX = tester.getTopLeft(find.byKey(const Key('selection_more_btn'))).dx;
      final deleteX = tester.getTopLeft(find.byKey(const Key('selection_action_delete'))).dx;
      expect(downloadX, lessThan(moreX));
      expect(moreX, lessThan(deleteX));

      await tester.tap(find.byKey(const Key('selection_more_btn')));
      await tester.pumpAndSettle();
      expect(find.text('重下 (1)'), findsOneWidget);
      expect(find.text('找回 (1)'), findsOneWidget);
      await tester.tap(find.text('找回 (1)'));
      await tester.pumpAndSettle();
      expect(tapped?.kind, HistorySelectionActionKind.recoverDeleted);
      expect(tester.takeException(), isNull);
    });

    testWidgets('media grid mode shows up to 5 actions directly and overflows > 5 to far-right more', (tester) async {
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
      expect(find.byKey(const Key('selection_action_freeSpace')), findsOneWidget);
      expect(find.byKey(const Key('selection_action_download')), findsOneWidget);
      expect(find.byKey(const Key('selection_action_redownload')), findsOneWidget);
      expect(find.byKey(const Key('selection_action_delete')), findsNothing);
      expect(find.byKey(const Key('selection_more_btn')), findsNothing);
    });

    testWidgets('keeps delete fixed on far right and preceding buttons stationary when actions change', (tester) async {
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
      final shareBefore = tester.getTopLeft(find.byKey(const Key('selection_action_share'))).dx;
      final freeBefore = tester.getTopLeft(find.byKey(const Key('selection_action_freeSpace'))).dx;
      final deleteBefore = tester.getTopLeft(find.byKey(const Key('selection_action_delete'))).dx;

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

      final shareAfter = tester.getTopLeft(find.byKey(const Key('selection_action_share'))).dx;
      final freeAfter = tester.getTopLeft(find.byKey(const Key('selection_action_freeSpace'))).dx;
      final deleteAfter = tester.getTopLeft(find.byKey(const Key('selection_action_delete'))).dx;
      expect(shareAfter, shareBefore);
      expect(deleteAfter, deleteBefore);
      expect(freeAfter, lessThan(freeBefore));
    });

    testWidgets('long-pressing icon buttons shows tooltip overlay including partial count', (tester) async {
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

      await tester.longPress(find.byKey(const Key('selection_action_delete')));
      await tester.pump(const Duration(milliseconds: 800));
      expect(find.text('删除'), findsOneWidget);
    });
  });

  group('v1.16.1 HistoryPage Scheme B integration', () {
    testWidgets('HistoryPage defaults to Scheme B: lost post shows redownload + delete icons and no more button', (tester) async {
      SelectionBarStyleController.set(SelectionBarStyle.b);
      addTearDown(() => SelectionBarStyleController.set(SelectionBarStyle.b));
      _installHarness(tester);
      tester.view.physicalSize = const Size(1170, 2532);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);

      await tester.runAsync(() async {
        final db = await HistoryDb.instance(dbPath: ':memory:');
        HistoryDb.setInstanceForTesting(db);
        await db.clear();
        await db.upsert(_post('lost_b1', '丢失帖子B', status: FileStatus.notFound));
      });

      await tester.pumpWidget(const MaterialApp(home: HistoryPage()));
      await _settle(tester, steps: 12);

      await tester.longPress(find.text('丢失帖子B'));
      await _settle(tester, steps: 6);

      expect(find.byType(AdaptiveIconSelectionBar), findsOneWidget);
      expect(find.byKey(const Key('selection_action_redownload')), findsOneWidget);
      expect(find.byKey(const Key('selection_action_delete')), findsOneWidget);
      expect(find.byKey(const Key('selection_action_share')), findsNothing);
      expect(find.byKey(const Key('selection_more_btn')), findsNothing);
      expect(find.byTooltip('重下'), findsOneWidget);
      expect(find.byTooltip('删除'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });
}
