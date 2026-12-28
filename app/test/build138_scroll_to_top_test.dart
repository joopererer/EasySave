// Copyright 2026 EasySave. All rights reserved.
// build138: the back-to-top button jumps to one screen below the top and
// animates only the last screen, so the cards in between are never built,
// and the scroll-top probe logs how long the first screen took to fill in
// and how many of its thumbnails came from the image cache.

import 'dart:async';
import 'dart:convert';

import 'package:easysave/core/dev_log.dart';
import 'package:easysave/pages/history_page.dart';
import 'package:easysave/services/download_manager.dart';
import 'package:easysave/services/gallery_locator_service.dart';
import 'package:easysave/services/history_db.dart';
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

HistoryRecord _post(int i) => HistoryRecord(
      platform: 'xhs',
      postId: 'post_$i',
      title: 'Post Title $i with some text to fill space',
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

/// An image provider that never produces a frame.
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  group('scroll-top probe', () {
    setUp(() {
      ThumbnailDiagnostics.instance.resetForTesting();
      DevLog.resetRecentForTesting();
    });
    // A request left open keeps the summary timer of the diagnostics alive.
    tearDown(() => ThumbnailDiagnostics.instance.resetForTesting());

    test('counts cache hits over all thumbnails and closes on the last frame',
        () async {
      final diagnostics = ThumbnailDiagnostics.instance;
      diagnostics.scrollTopStarted();
      expect(diagnostics.scrollTopMeasuring, isTrue);

      // A cached thumbnail: hit, and its frame arrives at once.
      diagnostics.noteCacheHit();
      diagnostics.succeeded(diagnostics.begin('a/thumb'));
      // One that had to decode: miss, frame later.
      diagnostics.noteCacheMiss();
      final miss = diagnostics.begin('b/thumb');

      diagnostics.scrollTopSettled();
      // The decoded one is still outstanding: no line yet.
      expect(DevLog.recentLines(50).where((l) => l.contains('[PERF] scroll_top')), isEmpty);

      diagnostics.succeeded(miss);
      final line = DevLog.recentLines(50)
          .lastWhere((l) => l.contains('[PERF] scroll_top'));
      expect(line, contains('cache_hit=1/2'));
      expect(line, matches(RegExp(r'first_screen_ms=\d+')));
      expect(line, contains('pending=0'));
      expect(diagnostics.scrollTopMeasuring, isFalse);
    });

    testWidgets('a thumbnail that never answers still gets the line at the '
        'deadline', (tester) async {
      final diagnostics = ThumbnailDiagnostics.instance;
      diagnostics.scrollTopStarted();
      diagnostics.noteCacheMiss();
      diagnostics.begin('x/thumb');
      diagnostics.scrollTopSettled();
      await tester.pump(const Duration(seconds: 3));
      expect(DevLog.recentLines(50).where((l) => l.contains('[PERF] scroll_top')), isEmpty);

      await tester.pump(const Duration(seconds: 3));
      final line = DevLog.recentLines(50)
          .lastWhere((l) => l.contains('[PERF] scroll_top'));
      expect(line, contains('cache_hit=0/1'));
      expect(line, contains('pending=1'));
      expect(diagnostics.scrollTopMeasuring, isFalse);
      // The open request keeps the summary timer alive; close it before the
      // framework checks for pending timers.
      diagnostics.resetForTesting();
    });

    test('a card that scrolls away closes its request without a frame', () {
      final diagnostics = ThumbnailDiagnostics.instance;
      diagnostics.scrollTopStarted();
      diagnostics.noteCacheMiss();
      diagnostics.abandon(diagnostics.begin('x/thumb'));
      diagnostics.scrollTopSettled();
      final line = DevLog.recentLines(50)
          .lastWhere((l) => l.contains('[PERF] scroll_top'));
      expect(line, contains('cache_hit=0/1'));
      expect(line, contains('pending=0'));
    });
  });

  testWidgets('back to top from far away jumps to one screen and only builds '
      'the cards near the top', (tester) async {
    SharedPreferences.setMockInitialValues({
      'historyView': 'posts',
      'historyLayout': 'waterfall',
    });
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
    final requested = <String>{};
    VerifiedAssetImage.existenceForTesting = (_) async => true;
    VerifiedAssetImage.providerForTesting = (asset, original, size) {
      requested.add(asset.id);
      return _NeverLoadingProvider(asset.id);
    };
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

    await tester.runAsync(() async {
      final db = await HistoryDb.instance(dbPath: ':memory:');
      HistoryDb.setInstanceForTesting(db);
      await db.clear();
      for (var i = 0; i < 80; i++) {
        await db.upsert(_post(i), restoreDeleted: true, userSave: true, source: 'test');
      }
    });

    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(const MaterialApp(home: HistoryPage()));
    await pumpUntilUi(
      tester,
      description: 'all posts are read',
      ready: () => tester
            .state<HistoryPageState>(find.byType(HistoryPage))
            .recordCountForTesting == 80,
      frameDuration: const Duration(milliseconds: 20),
    );
    for (var i = 0; i < 12; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
      await tester.pump(const Duration(milliseconds: 50));
    }

    final position = tester
        .state<ScrollableState>(find.descendant(
          of: find.byType(CustomScrollView),
          matching: find.byType(Scrollable),
        ))
        .position;
    final viewport = position.viewportDimension;
    position.jumpTo(25 * viewport);
    await tester.pump(const Duration(milliseconds: 300));
    final before = requested.length;

    final btn = find.byKey(const ValueKey('history_scroll_to_top_button'));
    await tester.tap(btn, warnIfMissed: false);
    await tester.pump();

    // One screen below the top, right away: not a long animation through
    // every card in between.
    expect(position.pixels, closeTo(viewport, 1.0));

    for (var i = 0; i < 100 && position.pixels != 0.0; i++) {
      await tester.pump(const Duration(milliseconds: 20));
    }
    expect(position.pixels, 0.0);

    // Only the cards within reach of the last screen asked for a thumbnail.
    expect(requested.length - before, lessThan(20));
    expect(tester.takeException(), isNull);

    // Nothing answered (the test provider never loads), so the probe closes
    // on its deadline and reports what is outstanding.
    await tester.pump(const Duration(seconds: 6));
    final line = DevLog.recentLines(200)
        .lastWhere((l) => l.contains('[PERF] scroll_top'));
    expect(line, matches(RegExp(r'cache_hit=0/\d+')));
  });
}
