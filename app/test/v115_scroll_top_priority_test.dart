import 'dart:async';
import 'dart:ui' as ui;

import 'package:easysave/core/dev_log.dart';
import 'package:easysave/services/local_thumbnail_queue.dart';
import 'package:easysave/services/local_thumbnail_tiers.dart';
import 'package:easysave/services/thumbnail_diagnostics.dart';
import 'package:easysave/theme/app_theme.dart';
import 'package:easysave/widgets/history_fast_scrollbar.dart';
import 'package:easysave/widgets/verified_asset_image.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:photo_manager/photo_manager.dart';

class _RecordingImageProvider extends ImageProvider<_RecordingImageProvider> {
  _RecordingImageProvider(
    this.id,
    this.size, {
    required this.onLoad,
    required this.image,
  });

  final String id;
  final ThumbnailSize size;
  final Future<void> Function(String id, ThumbnailSize size) onLoad;
  final ui.Image image;

  @override
  Future<_RecordingImageProvider> obtainKey(ImageConfiguration configuration) {
    return SynchronousFuture<_RecordingImageProvider>(this);
  }

  @override
  ImageStreamCompleter loadImage(
    _RecordingImageProvider key,
    ImageDecoderCallback decode,
  ) {
    return OneFrameImageStreamCompleter(_loadAsync());
  }

  Future<ImageInfo> _loadAsync() async {
    await onLoad(id, size);
    return ImageInfo(image: image.clone());
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is _RecordingImageProvider &&
          id == other.id &&
          size.width == other.size.width &&
          size.height == other.size.height;

  @override
  int get hashCode => Object.hash(id, size.width, size.height);
}

void main() {
  late ui.Image testImage;

  setUpAll(() async {
    final recorder = ui.PictureRecorder();
    Canvas(recorder).drawRect(
      const Rect.fromLTWH(0, 0, 4, 4),
      Paint()..color = Colors.teal,
    );
    final picture = recorder.endRecording();
    testImage = await picture.toImage(4, 4);
    picture.dispose();
  });

  tearDownAll(() {
    testImage.dispose();
  });

  setUp(() {
    PaintingBinding.instance.imageCache.clear();
    PaintingBinding.instance.imageCache.clearLiveImages();
    VerifiedAssetImage.resetKnownPresentForTesting();
    ThumbnailDiagnostics.instance.resetForTesting();
    LocalThumbnailQueue.instance.resetForTesting();
    DevLog.clear();
  });

  tearDown(() {
    VerifiedAssetImage.providerForTesting = null;
    VerifiedAssetImage.existenceForTesting = null;
    PaintingBinding.instance.imageCache.clear();
    PaintingBinding.instance.imageCache.clearLiveImages();
    VerifiedAssetImage.resetKnownPresentForTesting();
    ThumbnailDiagnostics.instance.resetForTesting();
    LocalThumbnailQueue.instance.resetForTesting();
  });

  test('LocalThumbnailQueue prioritizes high-priority jobs ahead of normal backlog', () async {
    final queue = LocalThumbnailQueue.instance;
    final started = <String>[];
    final normalHandles = <LocalThumbJobHandle>[];

    // Saturate normal concurrency (4) and queue 10 more normal jobs.
    for (var i = 0; i < 14; i++) {
      final h = queue.enqueue(
        highPriority: false,
        onStart: (_, _) => started.add('normal-$i'),
      );
      normalHandles.add(h);
    }
    expect(queue.inFlight, LocalThumbnailQueue.normalMaxConcurrent);
    expect(queue.normalQueued, 10);

    // Enqueue 2 high-priority jobs: they must start immediately in fast-lane slots
    // without waiting behind the 10 queued normal jobs.
    final highHandles = <LocalThumbJobHandle>[];
    for (var i = 0; i < 2; i++) {
      highHandles.add(
        queue.enqueue(
          highPriority: true,
          onStart: (_, _) => started.add('high-$i'),
        ),
      );
    }
    expect(started.contains('high-0'), isTrue);
    expect(started.contains('high-1'), isTrue);
    expect(started.contains('normal-4'), isFalse);
    expect(queue.inFlight, LocalThumbnailQueue.highMaxConcurrent);

    // Cancel remaining queued normal jobs (simulating off-screen disposal).
    for (var i = 4; i < normalHandles.length; i++) {
      normalHandles[i].cancel();
    }
    expect(queue.normalQueued, 0);

    for (final h in highHandles) {
      h.complete();
    }
    for (var i = 0; i < 4; i++) {
      normalHandles[i].complete();
    }
    await Future<void>.delayed(Duration.zero);
    expect(queue.inFlight, 0);
  });

  testWidgets(
    '900-record list scroll to bottom then back to top prioritizes first screen and hits preload cache',
    (tester) async {
      const totalRecords = 900;
      final assets = List<AssetEntity>.generate(
        totalRecords,
        (i) => AssetEntity(id: 'asset-$i', typeInt: 1, width: 400, height: 400),
      );
      final loadOrder = <String>[];
      final pendingDecodes = <String, Completer<void>>{};

      VerifiedAssetImage.existenceForTesting = (_) async => true;
      VerifiedAssetImage.providerForTesting = (asset, isOriginal, size) {
        return _RecordingImageProvider(
          asset.id,
          size,
          image: testImage,
          onLoad: (id, sz) {
            loadOrder.add('$id@${sz.width}x${sz.height}');
            final c = pendingDecodes[id];
            if (c != null) return c.future;
            return Future<void>.value();
          },
        );
      };

      final controller = ScrollController();
      addTearDown(controller.dispose);

      late BuildContext capturedContext;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) {
                capturedContext = context;
                return ListView.builder(
                  controller: controller,
                  itemCount: totalRecords,
                  itemExtent: 120,
                  itemBuilder: (context, index) {
                    final a = assets[index];
                    return SizedBox(
                      height: 120,
                      child: VerifiedAssetImage(
                        a,
                        thumbnailSize: LocalThumbnailTiers.medium,
                        diagnosticsKey: 'rec-$index|${a.id}',
                        fallback: const SizedBox.shrink(),
                      ),
                    );
                  },
                );
              },
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump();

      // Clear initial top cards from cache and scroll all the way to the bottom
      // with pending decodes simulating a busy backlog.
      PaintingBinding.instance.imageCache.clear();
      for (var i = totalRecords - 15; i < totalRecords; i++) {
        pendingDecodes['asset-$i'] = Completer<void>();
      }

      controller.jumpTo(controller.position.maxScrollExtent);
      await tester.pump();
      await tester.pump();

      // Now trigger scroll-to-top with first-screen keys & preloadFirstScreen.
      final firstScreenAssets = assets.take(8).toList();
      final firstScreenKeys = {for (var i = 0; i < 8; i++) 'rec-$i|asset-$i'};
      loadOrder.clear();

      ThumbnailDiagnostics.instance.scrollTopStarted(firstScreenKeys);
      final preloadFuture = VerifiedAssetImage.preloadFirstScreen(
        capturedContext,
        firstScreenAssets,
        thumbnailSize: LocalThumbnailTiers.medium,
      );
      await tester.pump();
      await preloadFuture;

      // Jump back to top: mounted first-screen cards must hit the preloaded
      // ImageCache immediately!
      controller.jumpTo(0.0);
      await tester.pump();
      await tester.pump();
      ThumbnailDiagnostics.instance.scrollTopSettled();
      await tester.pump();

      // Complete any remaining bottom decodes so no timers/completers leak.
      for (final c in pendingDecodes.values) {
        if (!c.isCompleted) c.complete();
      }
      await tester.pump();

      // 1. First-screen items ran in loadOrder at the exact 400x400 tier.
      for (var i = 0; i < 6; i++) {
        expect(
          loadOrder.contains('asset-$i@400x400'),
          isTrue,
          reason: 'first-screen asset-$i must preload at 400x400',
        );
      }

      // 2. Cache hits occurred for the first screen and zero queue_timeouts.
      final logs = DevLog.recentLines(200);
      final itemLogs = logs.where((l) => l.contains('[PERF] first_screen_item')).toList();
      expect(itemLogs, isNotEmpty);
      expect(
        itemLogs.any((l) => l.contains('mem_hit=y') && l.contains('size=400x400')),
        isTrue,
        reason: 'expected first_screen_item with mem_hit=y and size=400x400, got: $itemLogs',
      );
      expect(ThumbnailDiagnostics.instance.queueTimeouts, 0);
    },
  );

  testWidgets(
    'preloadFirstScreen respects LocalThumbnailTiers.small for creators mode key match',
    (tester) async {
      final creatorAssets = List<AssetEntity>.generate(
        4,
        (i) => AssetEntity(id: 'creator-$i', typeInt: 1, width: 160, height: 160),
      );
      final requestedSizes = <String>[];
      VerifiedAssetImage.existenceForTesting = (_) async => true;
      VerifiedAssetImage.providerForTesting = (asset, isOriginal, size) {
        return _RecordingImageProvider(
          asset.id,
          size,
          image: testImage,
          onLoad: (id, sz) async {
            requestedSizes.add('$id@${sz.width}x${sz.height}');
          },
        );
      };

      late BuildContext ctx;
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) {
              ctx = context;
              return const SizedBox.shrink();
            },
          ),
        ),
      );

      await VerifiedAssetImage.preloadFirstScreen(
        ctx,
        creatorAssets,
        thumbnailSize: LocalThumbnailTiers.small,
      );

      expect(requestedSizes, [
        'creator-0@160x160',
        'creator-1@160x160',
        'creator-2@160x160',
        'creator-3@160x160',
      ]);
      for (final asset in creatorAssets) {
        final provider = VerifiedAssetImage.providerFor(
          asset,
          thumbnailSize: LocalThumbnailTiers.small,
        );
        expect(
          PaintingBinding.instance.imageCache.statusForKey(provider).keepAlive,
          isTrue,
        );
      }
    },
  );

  test('placeholder colors have clear contrast against light and dark backgrounds', () {
    // Dark mode: darkThumbPlaceholder must be noticeably lighter than darkBackground & darkCard.
    final darkDeltaBg = AppTokens.darkThumbPlaceholder.computeLuminance() -
        AppTokens.darkBackground.computeLuminance();
    final darkDeltaCard = AppTokens.darkThumbPlaceholder.computeLuminance() -
        AppTokens.darkCard.computeLuminance();
    expect(darkDeltaBg, greaterThan(0.02));
    expect(darkDeltaCard, greaterThan(0.015));

    // Light mode: thumbPlaceholder must be noticeably darker than white card & background.
    final lightDeltaCard = AppTokens.card.computeLuminance() -
        AppTokens.thumbPlaceholder.computeLuminance();
    final lightDeltaBg = AppTokens.background.computeLuminance() -
        AppTokens.thumbPlaceholder.computeLuminance();
    expect(lightDeltaCard, greaterThan(0.15));
    expect(lightDeltaBg, greaterThan(0.10));
  });

  testWidgets(
    'VerifiedAssetImage renders visible placeholder while decoding and shows 160x160 cache fallback during drag',
    (tester) async {
      final asset = AssetEntity(id: 'ph-asset', typeInt: 1, width: 400, height: 400);
      final pending = Completer<void>();
      VerifiedAssetImage.existenceForTesting = (_) async => true;
      VerifiedAssetImage.providerForTesting = (a, isOriginal, size) {
        return _RecordingImageProvider(
          a.id,
          size,
          image: testImage,
          onLoad: (_, _) => pending.future,
        );
      };

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(),
          home: Scaffold(
            body: SizedBox(
              width: 120,
              height: 160,
              child: VerifiedAssetImage(
                asset,
                thumbnailSize: LocalThumbnailTiers.medium,
                fallback: const Text('fallback'),
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      // Must render a visible ColoredBox with darkThumbPlaceholder, never an empty transparent box.
      final coloredBoxes = tester.widgetList<ColoredBox>(find.byType(ColoredBox));
      expect(
        coloredBoxes.any((b) => b.color == AppTokens.darkThumbPlaceholder),
        isTrue,
      );

      // Now seed the 160x160 small tier into ImageCache and mount a second card during drag:
      // it must display the 160x160 cached image immediately without starting a 400x400 request.
      final smallProvider = VerifiedAssetImage.providerFor(
        asset,
        thumbnailSize: LocalThumbnailTiers.small,
      );
      PaintingBinding.instance.imageCache.putIfAbsent(
        smallProvider,
        () => OneFrameImageStreamCompleter(
          SynchronousFuture(ImageInfo(image: testImage.clone())),
        ),
      );
      LocalThumbnailQueue.instance.setScrollDragActive(true);
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(),
          home: Scaffold(
            body: SizedBox(
              width: 120,
              height: 160,
              child: VerifiedAssetImage(
                asset,
                key: const ValueKey('dragged-card'),
                thumbnailSize: LocalThumbnailTiers.medium,
                fallback: const Text('fallback'),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.byKey(const ValueKey('small-preview-ph-asset')), findsOneWidget);
      LocalThumbnailQueue.instance.setScrollDragActive(false, settleDelay: Duration.zero);

      pending.complete();
      await tester.pumpAndSettle();
    },
  );

  testWidgets(
    'fast scrollbar drag issues zero requests during drag and only loads visible cards after 150ms settle',
    (tester) async {
      const total = 100;
      final assets = List<AssetEntity>.generate(
        total,
        (i) => AssetEntity(id: 'drag-$i', typeInt: 1, width: 400, height: 400),
      );
      final requestedIds = <String>[];
      VerifiedAssetImage.existenceForTesting = (_) async => true;
      VerifiedAssetImage.providerForTesting = (asset, isOriginal, size) {
        return _RecordingImageProvider(
          asset.id,
          size,
          image: testImage,
          onLoad: (id, _) async {
            requestedIds.add(id);
          },
        );
      };

      final controller = ScrollController();
      addTearDown(controller.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              height: 600,
              child: HistoryFastScrollbar(
                controller: controller,
                visibleMonth: () => '2026-12',
                child: ListView.builder(
                  controller: controller,
                  itemCount: total,
                  cacheExtent: 600,
                  itemExtent: 150,
                  itemBuilder: (context, index) => SizedBox(
                    height: 150,
                    child: VerifiedAssetImage(
                      assets[index],
                      thumbnailSize: LocalThumbnailTiers.medium,
                      fallback: const SizedBox.shrink(),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Startup only loaded visible cards (4 items in 600px viewport), NOT cacheExtent offscreen cards.
      expect(requestedIds.length, lessThanOrEqualTo(5));
      requestedIds.clear();

      // Start fast scrollbar drag and jump across multiple positions.
      LocalThumbnailQueue.instance.setScrollDragActive(true);
      controller.jumpTo(3000);
      await tester.pump();
      controller.jumpTo(6000);
      await tester.pump();
      controller.jumpTo(9000);
      await tester.pump();

      // Zero requests issued during drag, and zero queued in normalQueue.
      expect(requestedIds, isEmpty);
      expect(LocalThumbnailQueue.instance.normalQueued, 0);

      // End drag: still suppressed before 150ms, then resumes only visible cards after 150ms.
      LocalThumbnailQueue.instance.setScrollDragActive(false);
      await tester.pump(const Duration(milliseconds: 50));
      expect(requestedIds, isEmpty);

      await tester.pump(const Duration(milliseconds: 120));
      await tester.pumpAndSettle();

      // At offset 9000 (items 60..63 in 600px viewport), only visible items are requested.
      expect(requestedIds, isNotEmpty);
      expect(requestedIds.length, lessThanOrEqualTo(5));
      expect(requestedIds.every((id) => int.parse(id.split('-').last) >= 59), isTrue);
    },
  );

  testWidgets(
    'All-mode 14-item first screen logs first_screen_item for every visible card',
    (tester) async {
      const total = 40;
      final assets = List<AssetEntity>.generate(
        total,
        (i) => AssetEntity(id: 'all-$i', typeInt: 1, width: 400, height: 400),
      );
      VerifiedAssetImage.existenceForTesting = (_) async => true;
      VerifiedAssetImage.providerForTesting = (asset, isOriginal, size) {
        return _RecordingImageProvider(
          asset.id,
          size,
          image: testImage,
          onLoad: (_, _) async {},
        );
      };

      final controller = ScrollController();
      addTearDown(controller.dispose);
      late BuildContext capturedContext;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              height: 1400,
              child: Builder(
                builder: (context) {
                  capturedContext = context;
                  return GridView.builder(
                    controller: controller,
                    gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                      crossAxisCount: 2,
                      childAspectRatio: 2.0,
                    ),
                    itemCount: total,
                    itemBuilder: (context, index) => VerifiedAssetImage(
                      assets[index],
                      thumbnailSize: LocalThumbnailTiers.medium,
                      diagnosticsKey: 'allrec-$index|${assets[index].id}',
                      fallback: const SizedBox.shrink(),
                    ),
                  );
                },
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      PaintingBinding.instance.imageCache.clear();
      controller.jumpTo(controller.position.maxScrollExtent);
      await tester.pumpAndSettle();

      DevLog.clear();
      final firstKeys = {for (var i = 0; i < 14; i++) 'allrec-$i|all-$i'};
      ThumbnailDiagnostics.instance.scrollTopStarted(firstKeys);
      await VerifiedAssetImage.preloadFirstScreen(
        capturedContext,
        assets.take(14).toList(),
        thumbnailSize: LocalThumbnailTiers.medium,
      );
      controller.jumpTo(0.0);
      await tester.pump();
      await tester.pump();
      ThumbnailDiagnostics.instance.scrollTopSettled();
      await tester.pump();

      final logs = DevLog.recentLines(200);
      final itemLogs = logs.where((l) => l.contains('[PERF] first_screen_item')).toList();
      expect(itemLogs.length, greaterThanOrEqualTo(6));
      expect(itemLogs.every((l) => l.contains('mem_hit=y')), isTrue);
      expect(ThumbnailDiagnostics.instance.queueTimeouts, 0);
    },
  );
}
