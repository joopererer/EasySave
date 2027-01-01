// Copyright 2026 EasySave. All rights reserved.
// build139: a download tick or a history upsert that changes one post lands
// on that post's own notifiers: only its card rebuilds, the grid and the
// other cards are left alone. A structural change (post added or removed)
// is the only thing that rebuilds the grid, at most once per 500ms window.

import 'dart:async';
import 'dart:convert';

import 'package:easysave/pages/history_page.dart';
import 'package:easysave/services/download_manager.dart';
import 'package:easysave/services/frame_timing_log.dart';
import 'package:easysave/services/gallery_locator_service.dart';
import 'package:easysave/services/history_db.dart';
import 'package:easysave/services/thumbnail_diagnostics.dart';
import 'package:easysave/widgets/history_cards.dart';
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

HistoryRecord _post(int i, {String? title}) => HistoryRecord(
      platform: 'xhs',
      postId: 'post_$i',
      title: title ?? 'Post Title $i',
      authorName: 'Author $i',
      postUrl: 'https://example.com/post_$i',
      fileCount: 1,
      createdAt: DateTime.now().subtract(Duration(minutes: i)),
      itemsJson: jsonEncode([
        {'type': 'image', 'url': 'file_$i.jpg', 'width': 300, 'height': 400},
      ]),
      files: [
        HistoryFile(
          filename: 'file_$i.jpg',
          savedAt: 1000 + i,
          itemIndex: 1,
          isImage: true,
          status: FileStatus.found,
          mediaId: 'asset-$i',
        ),
      ],
    );

DownloadBatch _activeBatch(int i, double progress) => DownloadBatch(
      batchId: 'batch-$i',
      album: 'EasySave',
      postUrl: 'https://example.com/post_$i',
      platform: 'xhs',
      postId: 'post_$i',
      jobs: [
        DownloadJob(
          key: 'job-$i',
          label: '图片 1',
          filename: 'file_$i.jpg',
          urls: ['https://example.com/file_$i.jpg'],
          isImage: true,
          itemIndex: 1,
        )
          ..state = JobState.active
          ..progress = progress,
      ],
    );

/// An image provider that never produces a frame: cards build, thumbs don't.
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
  ) =>
      OneFrameImageStreamCompleter(Completer<ImageInfo>().future);
}

/// Lets real async work (DB reads, batch polls) finish between frames.
Future<void> _settle(WidgetTester tester, {int rounds = 12}) async {
  for (var i = 0; i < rounds; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 20)),
    );
    await tester.pump(const Duration(milliseconds: 50));
  }
}

Future<void> _setUpPage(WidgetTester tester) async {
  SharedPreferences.setMockInitialValues({
    'historyView': 'posts',
    'historyLayout': 'waterfall',
  });
  HistoryDb.resetInstanceForTesting();
  GalleryLocatorService.instance.resetForTesting();
  ThumbnailDiagnostics.instance.resetForTesting();
  VerifiedAssetImage.resetKnownPresentForTesting();
  DownloadManager.instance.clearBatchesForTesting();
  for (final channel in [
    _mediaChannel,
    _driveChannel,
    _driveEventChannel,
    _devLogChannel,
  ]) {
    tester.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (_) async => null);
  }
  tester.binding.defaultBinaryMessenger
      .setMockMethodCallHandler(_photosChannel, (_) async => 0);
  VerifiedAssetImage.existenceForTesting = (_) async => true;
  VerifiedAssetImage.providerForTesting =
      (asset, original, size) => _NeverLoadingProvider(asset.id);
  addTearDown(() async {
    await tester.pumpWidget(const SizedBox.shrink());
    FrameTimingLog.instance.setCountingForTesting(false);
    for (final channel in [
      _mediaChannel,
      _driveChannel,
      _driveEventChannel,
      _devLogChannel,
      _photosChannel,
    ]) {
      tester.binding.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    }
    VerifiedAssetImage.providerForTesting = null;
    VerifiedAssetImage.existenceForTesting = null;
    GalleryLocatorService.instance.resetForTesting();
    HistoryDb.resetInstanceForTesting();
    ThumbnailDiagnostics.instance.resetForTesting();
    DownloadManager.instance.clearBatchesForTesting();
  });

  await tester.runAsync(() async {
    final db = await HistoryDb.instance(dbPath: ':memory:');
    HistoryDb.setInstanceForTesting(db);
    await db.clear();
    for (var i = 0; i < 2; i++) {
      await db.upsert(_post(i), restoreDeleted: true, userSave: true, source: 'test');
    }
  });

  tester.view.physicalSize = const Size(800, 1600);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);

  await tester.pumpWidget(const MaterialApp(home: HistoryPage()));
  await pumpUntilUi(
    tester,
    description: 'both saved posts are shown',
    ready: () => find.byType(WaterfallPostCard).evaluate().length == 2,
    frameDuration: const Duration(milliseconds: 20),
  );
  await _settle(tester);
  expect(find.byType(WaterfallPostCard), findsNWidgets(2));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  testWidgets('a download tick that moves one post rebuilds only its card',
      (tester) async {
    await _setUpPage(tester);
    final manager = DownloadManager.instance;
    final batchA = _activeBatch(0, 0.42);
    final batchB = _activeBatch(1, 0.55);
    manager.setBatchForTesting(batchA);
    manager.setBatchForTesting(batchB);
    await pumpUntilUi(
      tester,
      description: 'both cards show their download',
      ready: () => find.byType(DownloadingOverlay).evaluate().length == 2,
      frameDuration: const Duration(milliseconds: 20),
    );
    await _settle(tester);
    expect(find.byType(DownloadingOverlay), findsNWidgets(2));

    final timings = FrameTimingLog.instance..setCountingForTesting(true);
    // One download moves; the other stands still.
    batchA.jobs.first.progress = 0.7;
    manager.setBatchForTesting(batchA);
    await pumpUntilUi(
      tester,
      description: 'the moved download reaches its card',
      ready: () => tester
        .widgetList<DownloadingOverlay>(find.byType(DownloadingOverlay))
        .any((o) => (o.progress - 0.7).abs() < 0.001),
      frameDuration: const Duration(milliseconds: 20),
    );
    await _settle(tester);

    expect(timings.gridsForTesting, 0,
        reason: 'a progress tick must not rebuild the grid');
    expect(timings.cardsForTesting, 1,
        reason: 'only the card of the moved post rebuilds');
    final progresses = tester
        .widgetList<DownloadingOverlay>(find.byType(DownloadingOverlay))
        .map((o) => o.progress)
        .toList();
    expect(progresses, contains(closeTo(0.7, 0.001)));
    expect(progresses, contains(closeTo(0.55, 0.001)));
    expect(tester.takeException(), isNull);
  });

  testWidgets('a download tick that changes nothing rebuilds no card',
      (tester) async {
    await _setUpPage(tester);
    final manager = DownloadManager.instance;
    manager.setBatchForTesting(_activeBatch(0, 0.42));
    manager.setBatchForTesting(_activeBatch(1, 0.55));
    await pumpUntilUi(
      tester,
      description: 'both cards show their download',
      ready: () => find.byType(DownloadingOverlay).evaluate().length == 2,
      frameDuration: const Duration(milliseconds: 20),
    );
    await _settle(tester);

    final timings = FrameTimingLog.instance..setCountingForTesting(true);
    // The poll re-reads the same downloads: fresh objects, identical state.
    manager.setBatchForTesting(_activeBatch(0, 0.42));
    manager.setBatchForTesting(_activeBatch(1, 0.55));
    await pumpUntilUi(
      tester,
      description: 'the page has read the downloads again',
      ready: () => timings.countForTesting('batch_calls') > 0,
      frameDuration: const Duration(milliseconds: 20),
    );
    await _settle(tester);

    expect(timings.gridsForTesting, 0);
    expect(timings.cardsForTesting, 0,
        reason: 'an unchanged poll leaves every card alone');
    expect(tester.takeException(), isNull);
  });

  testWidgets('a history upsert of one post rebuilds only its card',
      (tester) async {
    await _setUpPage(tester);

    final timings = FrameTimingLog.instance..setCountingForTesting(true);
    await tester.runAsync(() async {
      final db = await HistoryDb.instance();
      await db.upsert(_post(0, title: 'Post Title 0 updated'),
          restoreDeleted: true, userSave: true, source: 'test');
    });
    await pumpUntilUi(
      tester,
      description: 'the new title is shown',
      ready: () => find.text('Post Title 0 updated').evaluate().isNotEmpty,
      frameDuration: const Duration(milliseconds: 20),
    );
    await _settle(tester);

    expect(timings.gridsForTesting, 0,
        reason: 'same posts in the same order: no grid rebuild');
    expect(timings.cardsForTesting, 1,
        reason: 'only the card of the upserted post rebuilds');
    expect(find.text('Post Title 0 updated'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
