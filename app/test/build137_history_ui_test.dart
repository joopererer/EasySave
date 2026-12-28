// Copyright 2026 EasySave. All rights reserved.
// build137: the multi-select bar offers only what the selection can run, the
// scrollbar label follows the sort order, and the masonry grid stops
// rebuilding visible cards on every scroll frame.

import 'dart:async';
import 'dart:convert';

import 'package:easysave/core/dev_log.dart';
import 'package:easysave/pages/history_page.dart';
import 'package:easysave/services/download_manager.dart';
import 'package:easysave/services/gallery_locator_service.dart';
import 'package:easysave/services/history_db.dart';
import 'package:easysave/services/selection_bar_style.dart';
import 'package:easysave/services/thumbnail_diagnostics.dart';
import 'package:easysave/widgets/balanced_masonry_view.dart';
import 'package:easysave/widgets/verified_asset_image.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'support/pump_until_ui.dart';

const _mediaChannel = MethodChannel('easysave/media');
const _driveChannel = MethodChannel('easysave/drive');
const _driveEventChannel = MethodChannel('easysave/drive/events');
const _devLogChannel = MethodChannel('easysave/dev_log');
const _photosChannel = MethodChannel('com.fluttercandies/photo_manager');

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

/// An image provider that never produces a frame, so a thumbnail request stays
/// in flight exactly as long as its card is mounted.
class _NeverLoadingProvider extends ImageProvider<_NeverLoadingProvider> {
  _NeverLoadingProvider(this.id);

  final String id;

  @override
  Future<_NeverLoadingProvider> obtainKey(ImageConfiguration configuration) =>
      SynchronousFuture<_NeverLoadingProvider>(this);

  @override
  ImageStreamCompleter loadImage(
    _NeverLoadingProvider key,
    ImageDecoderCallback decode,
  ) => OneFrameImageStreamCompleter(Completer<ImageInfo>().future);
}

/// Lets the page read its records and lay the cards out.
Future<void> settle(WidgetTester tester, {int steps = 10}) async {
  for (var i = 0; i < steps; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 25)),
    );
    await tester.pump(const Duration(milliseconds: 50));
  }
}

void installHarness(WidgetTester tester) {
  SharedPreferences.setMockInitialValues({});
  HistoryDb.resetInstanceForTesting();
  GalleryLocatorService.instance.resetForTesting();
  ThumbnailDiagnostics.instance.resetForTesting();
  VerifiedAssetImage.resetKnownPresentForTesting();
  DownloadManager.instance.clearBatchesForTesting();
  DevLog.resetRecentForTesting();
  for (final channel in [_mediaChannel, _driveChannel, _driveEventChannel, _devLogChannel]) {
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (_) async => null);
  }
  // A saved post resolves its thumbnail through photo_manager.
  tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
    _photosChannel,
    (_) async => 0,
  );
  VerifiedAssetImage.existenceForTesting = (_) async => true;
  VerifiedAssetImage.providerForTesting = (asset, original, size) =>
      _NeverLoadingProvider(asset.id);
  addTearDown(() async {
    await tester.pumpWidget(const SizedBox.shrink());
    for (final channel in [_mediaChannel, _driveChannel, _driveEventChannel, _devLogChannel, _photosChannel]) {
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
    }
    VerifiedAssetImage.providerForTesting = null;
    VerifiedAssetImage.existenceForTesting = null;
    GalleryLocatorService.instance.resetForTesting();
    HistoryDb.resetInstanceForTesting();
    ThumbnailDiagnostics.instance.resetForTesting();
    DownloadManager.instance.clearBatchesForTesting();
  });
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  test('item count labels follow quantity ranges', () {
    expect([1, 2, 4, 5, 9, 10, 50].map(historyItemCountRange),
        ['1 项', '2–4 项', '2–4 项', '5–9 项', '5–9 项', '10 项以上', '10 项以上']);
  });

  testWidgets('scroll keeps already visible masonry cards built', (tester) async {
    final builds = <int, int>{};
    final controller = ScrollController();
    await tester.pumpWidget(MaterialApp(home: CustomScrollView(
      controller: controller,
      slivers: [LazyMasonrySliver(
        itemKeys: List.generate(100, (i) => '$i'),
        estimatedHeightOf: (_, _) => 200,
        itemBuilder: (_, i) {
          builds.update(i, (n) => n + 1, ifAbsent: () => 1);
          return SizedBox(height: 200, child: Text('card $i'));
        },
      )],
    )));
    final firstBuilds = builds[2];
    for (var offset = 1; offset <= 50; offset++) {
      controller.jumpTo(offset.toDouble());
      await tester.pump();
    }
    expect(builds[2], firstBuilds);
    await tester.pumpWidget(const SizedBox());
    controller.dispose();
  });

  group('multi-select bar', () {
    List<HistorySelectionAction> actions({
      required List<bool> recoverable,
      List<bool>? cloudOnly,
      bool cloudOnlyFilter = false,
      bool postMode = true,
    }) => historySelectionActions(
      recoverable: recoverable,
      cloudOnly: cloudOnly ?? List.filled(recoverable.length, false),
      cloudOnlyFilter: cloudOnlyFilter,
      postMode: postMode,
    );

    test('posts that lost both copies disable share/backup/free and enable delete, with redownload in more menu', () {
      final bar = actions(recoverable: [false, false]);
      expect(bar.map((a) => a.label), ['分享', '备份', '释放', '删除']);
      expect(bar.map((a) => a.enabled), [false, false, false, true]);
      expect(bar[3].targetIndices, [0, 1]);
      final more = historySelectionMoreActions(
        recoverable: [false, false],
        cloudOnly: [false, false],
        showDeleted: false,
      );
      expect(more.firstWhere((a) => a.kind == HistorySelectionActionKind.redownload).enabled, isTrue);
      expect(more.firstWhere((a) => a.kind == HistorySelectionActionKind.redownload).targetIndices, [0, 1]);
    });

    test('a selection that can all be recovered keeps the fixed four-button set', () {
      final bar = actions(recoverable: [true, true, true]);
      expect(bar.map((a) => a.label), ['分享', '备份', '释放', '删除']);
      expect(bar.map((a) => a.kind), [
        HistorySelectionActionKind.share,
        HistorySelectionActionKind.backup,
        HistorySelectionActionKind.freeSpace,
        HistorySelectionActionKind.delete,
      ]);
      expect(bar[0].enabled, true);
      expect(bar[1].enabled, true);
      expect(bar[2].enabled, false);
      expect(bar[3].enabled, true);
    });

    test('a mixed selection labels each action with the items it runs on', () {
      final bar = actions(recoverable: [true, false, true]);
      expect(bar.map((a) => a.label), ['分享', '备份', '释放', '删除']);
      expect(bar.map((a) => a.badgeCount), [2, 2, null, null]);
      expect(bar.map((a) => a.enabled), [true, true, false, true]);
      expect(bar[0].targetIndices, [0, 2]);
      expect(bar[1].targetIndices, [0, 2]);
      expect(bar[3].targetIndices, [0, 1, 2]);
      final more = historySelectionMoreActions(
        recoverable: [true, false, true],
        cloudOnly: [false, false, false],
        showDeleted: false,
      );
      final redownload = more.firstWhere((a) => a.kind == HistorySelectionActionKind.redownload);
      expect(redownload.badgeCount, isNull);
      expect(redownload.targetIndices, [0, 1, 2]);
    });

    test('the media grid offers share for recoverable items but no post actions', () {
      final bar = actions(recoverable: [false, true], postMode: false);
      expect(bar.map((a) => a.label), ['分享']);
      expect(bar.map((a) => a.badgeCount), [1]);
    });

    test('the cloud-only filter keeps the four main buttons and puts download in more menu', () {
      final bar = actions(
        recoverable: [true, true],
        cloudOnly: [true, false],
        cloudOnlyFilter: true,
      );
      expect(bar.map((a) => a.label), ['分享', '备份', '释放', '删除']);
      expect(bar.map((a) => a.badgeCount), [null, null, null, null]);
      final more = historySelectionMoreActions(
        recoverable: [true, true],
        cloudOnly: [true, false],
        showDeleted: false,
      );
      final download = more.firstWhere((a) => a.kind == HistorySelectionActionKind.download);
      expect(download.badgeCount, 1);
      expect(download.targetIndices, [0]);
    });

    test('an empty selection offers nothing', () {
      expect(actions(recoverable: []), isEmpty);
    });

    testWidgets('four buttons fit a narrow phone and tap the right action', (tester) async {
      tester.view.physicalSize = const Size(320, 640);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final bar = actions(recoverable: [true, false, true]);
      HistorySelectionAction? tapped;
      await tester.pumpWidget(MaterialApp(home: Scaffold(
        bottomNavigationBar: HistorySelectionBar(
          actions: bar,
          moreActions: historySelectionMoreActions(
            recoverable: [true, false, true],
            cloudOnly: [false, false, false],
            showDeleted: false,
          ),
          onAction: (action) => tapped = action,
        ),
      )));
      expect(find.text('分享'), findsOneWidget);
      expect(find.text('备份'), findsOneWidget);
      expect(find.text('释放'), findsOneWidget);
      expect(find.text('删除'), findsOneWidget);
      expect(find.byKey(const Key('selection_more_btn')), findsOneWidget);
      expect(find.text('2'), findsNWidgets(2));
      await tester.tap(find.byKey(const Key('selection_more_btn')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('重下'));
      await tester.pumpAndSettle();
      expect(tapped?.kind, HistorySelectionActionKind.redownload);
      expect(tapped?.targetIndices, [0, 1, 2]);
      expect(tester.takeException(), isNull);
    });

    testWidgets('more menu fits with four main buttons on a narrow phone', (tester) async {
      tester.view.physicalSize = const Size(320, 640);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(MaterialApp(home: Scaffold(
        bottomNavigationBar: HistorySelectionBar(
          actions: actions(
            recoverable: [true, false, true],
            cloudOnly: [true, false, false],
            cloudOnlyFilter: true,
          ),
          moreActions: historySelectionMoreActions(
            recoverable: [true, false, true],
            cloudOnly: [true, false, false],
            showDeleted: false,
          ),
          onAction: (_) {},
        ),
      )));
      expect(find.byKey(const Key('selection_more_btn')), findsOneWidget);
      expect(find.text('删除'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  testWidgets('a post with no local or cloud copy offers redownload instead of '
      'share and backup', (tester) async {
    installHarness(tester);
    SelectionBarStyleController.set(SelectionBarStyle.legacy);
    addTearDown(() => SelectionBarStyleController.set(SelectionBarStyleController.defaultStyle));
    // A phone-sized screen, so both cards sit inside the viewport.
    tester.view.physicalSize = const Size(1170, 2532);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    await tester.runAsync(() async {
      final db = await HistoryDb.instance(dbPath: ':memory:');
      HistoryDb.setInstanceForTesting(db);
      await db.clear();
      await db.upsert(_post('lost_1', '丢失的帖子', status: FileStatus.notFound));
      await db.upsert(_post('kept_1', '本机还在的帖子',
          status: FileStatus.found, mediaId: 'media-kept'));
    });

    await tester.pumpWidget(const MaterialApp(home: HistoryPage()));
    await pumpUntilUi(
      tester,
      description: 'the lost post is shown',
      ready: () => find.text('丢失的帖子').evaluate().isNotEmpty,
      frameDuration: const Duration(milliseconds: 20),
    );
    await settle(tester, steps: 12);

    // Long-press on the lost post enters multi-select directly.
    await tester.longPress(find.text('丢失的帖子'));
    await pumpUntilUi(
      tester,
      description: 'one post is selected',
      ready: () => find.text('已选 1 项').evaluate().isNotEmpty,
      frameDuration: const Duration(milliseconds: 20),
    );
    await settle(tester, steps: 6);
    expect(find.byType(HistorySelectionBar), findsOneWidget);
    expect(find.text('已选 1 项'), findsOneWidget);
    expect(find.text('删除'), findsOneWidget);
    expect(find.byKey(const Key('selection_more_btn')), findsOneWidget);
    expect(
      tester.widget<OutlinedButton>(find.widgetWithText(OutlinedButton, '分享')).onPressed,
      isNull,
    );
    expect(
      tester.widget<OutlinedButton>(find.widgetWithText(OutlinedButton, '备份')).onPressed,
      isNull,
    );
    expect(
      tester.widget<OutlinedButton>(find.widgetWithText(OutlinedButton, '释放')).onPressed,
      isNull,
    );

    // Adding a post that is still on the device enables share and backup
    // with corner badges for the one post they apply to.
    await tester.tap(find.text('本机还在的帖子'));
    await pumpUntilUi(
      tester,
      description: 'two posts are selected',
      ready: () => find.text('已选 2 项').evaluate().isNotEmpty,
      frameDuration: const Duration(milliseconds: 20),
    );
    await settle(tester, steps: 6);
    expect(find.text('已选 2 项'), findsOneWidget);
    expect(
      tester.widget<OutlinedButton>(find.widgetWithText(OutlinedButton, '分享')).onPressed,
      isNotNull,
    );
    expect(
      tester.widget<OutlinedButton>(find.widgetWithText(OutlinedButton, '备份')).onPressed,
      isNotNull,
    );
    expect(find.text('删除'), findsOneWidget);
    expect(find.text('1'), findsNWidgets(2));
    await tester.tap(find.byKey(const Key('selection_more_btn')));
    await tester.pumpAndSettle();
    expect(find.text('重下'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
