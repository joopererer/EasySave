// Copyright 2026 EasySave. All rights reserved.
// build138: every long-press menu of a history card shows an icon next to
// each label, the icon of an action is the one the selection bar uses, the
// delete row is painted in the error color, and the rows follow the order
// of the selection bar.

import 'dart:async';
import 'dart:convert';

import 'package:easysave/core/dev_log.dart';
import 'package:easysave/pages/history_page.dart';
import 'package:easysave/services/download_manager.dart';
import 'package:easysave/services/gallery_locator_service.dart';
import 'package:easysave/services/history_db.dart';
import 'package:easysave/services/selection_bar_style.dart';
import 'package:easysave/services/thumbnail_diagnostics.dart';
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

HistoryRecord _post(String id, String title, {required FileStatus status}) =>
    HistoryRecord(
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
          mediaId: status == FileStatus.found ? 'media-$id' : null,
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

  test('redownload, delete, download and recoverDeleted use expected icons', () {
    expect(historySelectionActionIcon(HistorySelectionActionKind.redownload), Icons.refresh);
    expect(historySelectionActionIcon(HistorySelectionActionKind.delete), Icons.delete_outline);
    expect(historySelectionActionIcon(HistorySelectionActionKind.download), Icons.cloud_download_outlined);
    expect(
      historySelectionActionIcon(HistorySelectionActionKind.recoverDeleted),
      Icons.restore_from_trash_outlined,
    );
  });

  testWidgets('the selection bar draws the fixed four icons and more overflow icon', (tester) async {
    await tester.pumpWidget(MaterialApp(home: Scaffold(
      bottomNavigationBar: HistorySelectionBar(
        actions: historySelectionActions(
          recoverable: [false],
          cloudOnly: [false],
          cloudOnlyFilter: false,
          postMode: true,
        ),
        moreActions: historySelectionMoreActions(
          recoverable: [false],
          cloudOnly: [false],
          showDeleted: false,
        ),
        onAction: (_) {},
      ),
    )));
    final icons = tester.widgetList<Icon>(find.descendant(
      of: find.byType(HistorySelectionBar),
      matching: find.byType(Icon),
    )).map((icon) => icon.icon).toList();
    expect(icons, [
      Icons.share,
      Icons.cloud_upload_outlined,
      Icons.cleaning_services_outlined,
      Icons.delete_outline,
      Icons.more_vert,
    ]);
  });

  testWidgets('long-pressing a post that lost both copies enters multi-select directly', (tester) async {
    installHarness(tester);
    SelectionBarStyleController.set(SelectionBarStyle.legacy);
    addTearDown(() => SelectionBarStyleController.set(SelectionBarStyleController.defaultStyle));
    tester.view.physicalSize = const Size(1170, 2532);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    await tester.runAsync(() async {
      final db = await HistoryDb.instance(dbPath: ':memory:');
      HistoryDb.setInstanceForTesting(db);
      await db.clear();
      await db.upsert(_post('lost_1', '丢失的帖子', status: FileStatus.notFound));
    });

    await tester.pumpWidget(const MaterialApp(home: HistoryPage()));
    await pumpUntilUi(
      tester,
      description: 'the lost post is shown',
      ready: () => find.text('丢失的帖子').evaluate().isNotEmpty,
      frameDuration: const Duration(milliseconds: 20),
    );
    await settle(tester, steps: 12);

    await tester.longPress(find.text('丢失的帖子'));
    await pumpUntilUi(
      tester,
      description: 'the post is selected',
      ready: () => find.text('已选 1 项').evaluate().isNotEmpty,
      frameDuration: const Duration(milliseconds: 20),
    );
    await settle(tester, steps: 6);

    expect(find.byType(HistorySelectionBar), findsOneWidget);
    expect(find.text('已选 1 项'), findsOneWidget);
    expect(find.byKey(const Key('selection_more_btn')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('long-pressing a downloading post enters multi-select directly', (tester) async {
    installHarness(tester);
    SelectionBarStyleController.set(SelectionBarStyle.legacy);
    addTearDown(() => SelectionBarStyleController.set(SelectionBarStyleController.defaultStyle));
    tester.view.physicalSize = const Size(1170, 2532);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    await tester.runAsync(() async {
      final db = await HistoryDb.instance(dbPath: ':memory:');
      HistoryDb.setInstanceForTesting(db);
      await db.clear();
      await db.upsert(_post('dl_1', '下载中的帖子', status: FileStatus.found));
    });
    final job = DownloadJob(
      key: 'dl_1',
      label: 'file',
      filename: 'dl_1.jpg',
      urls: ['https://cdn.example/dl_1.jpg'],
      isImage: true,
      itemIndex: 1,
    )..state = JobState.active;
    DownloadManager.instance.setBatchForTesting(DownloadBatch(
      batchId: 'batch-dl_1',
      album: 'EasySave',
      postUrl: 'https://www.xiaohongshu.com/explore/dl_1',
      platform: 'xhs',
      postId: 'dl_1',
      jobs: [job],
      updatedAt: DateTime.now().millisecondsSinceEpoch,
    ));

    await tester.pumpWidget(const MaterialApp(home: HistoryPage()));
    await pumpUntilUi(
      tester,
      description: 'the downloading post is shown',
      ready: () => find.text('下载中的帖子').evaluate().isNotEmpty,
      frameDuration: const Duration(milliseconds: 20),
    );
    await settle(tester, steps: 12);

    await tester.longPress(find.text('下载中的帖子'));
    await pumpUntilUi(
      tester,
      description: 'the post is selected',
      ready: () => find.text('已选 1 项').evaluate().isNotEmpty,
      frameDuration: const Duration(milliseconds: 20),
    );
    await settle(tester, steps: 6);

    expect(find.byType(HistorySelectionBar), findsOneWidget);
    expect(find.text('已选 1 项'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
