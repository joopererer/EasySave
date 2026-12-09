// Copyright 2026 EasySave. All rights reserved.
// build139: visibility admission for local thumbnail requests —
//   * a card that leaves the visible area never starts the loads it owes,
//     and leaving the tree drops them for good (the cancellation point is
//     before the native request, which cannot be cancelled once issued);
//   * a card that becomes visible starts everything it owes at once, so
//     visible cards never wait behind off-screen ones;
//   * a thumbnail that timed out retries on its own after the late-retry
//     delay, and an off-screen one retries the moment it is admitted again;
//   * a real list reports visibility on its own, so dragging a card out of
//     view and back drives the same cancellation and priority (no test ever
//     calls `setVisibleAdmission` there);
//   * the scroll-top probe counts only the first-screen card slots.

import 'dart:async';

import 'package:easysave/core/dev_log.dart';
import 'package:easysave/services/thumbnail_diagnostics.dart';
import 'package:easysave/services/viewport_admission.dart';
import 'package:easysave/widgets/verified_asset_image.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:shared_preferences/shared_preferences.dart';

AssetEntity _asset(String id) => AssetEntity(
      id: id,
      typeInt: AssetType.image.index,
      width: 100,
      height: 100,
      title: '$id.jpg',
    );

/// A provider that never produces a frame and counts every decode request
/// (each `loadImage` is one issued native thumbnail call in production).
class _CountingProvider extends ImageProvider<_CountingProvider> {
  _CountingProvider(this.id, this.loads);

  final String id;
  final Map<String, int> loads;

  @override
  Future<_CountingProvider> obtainKey(ImageConfiguration configuration) =>
      SynchronousFuture<_CountingProvider>(this);

  @override
  ImageStreamCompleter loadImage(
    _CountingProvider key,
    ImageDecoderCallback decode,
  ) {
    loads[id] = (loads[id] ?? 0) + 1;
    return OneFrameImageStreamCompleter(Completer<ImageInfo>().future);
  }
}

Widget _card(AssetEntity asset) => MaterialApp(
      home: Center(
        child: SizedBox(
          width: 120,
          height: 160,
          child: VerifiedAssetImage(
            asset,
            fallback: const SizedBox.shrink(),
            width: 120,
            height: 160,
          ),
        ),
      ),
    );

/// The admission host behind the card (the State class is private).
VisibilityAdmissionHost _host(WidgetTester tester) {
  final state =
      tester.state<State<VerifiedAssetImage>>(find.byType(VerifiedAssetImage));
  return state as VisibilityAdmissionHost;
}

List<String> _scrollTopLines() =>
    DevLog.recentLines(100).where((l) => l.contains('[PERF] scroll_top')).toList();

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Map<String, int> loads;
  late List<String> creates;

  setUp(() {
    ThumbnailDiagnostics.instance.resetForTesting();
    DevLog.resetRecentForTesting();
    SharedPreferences.setMockInitialValues({});
    VerifiedAssetImage.resetKnownPresentForTesting();
    VerifiedAssetImage.lateRetryDelay = const Duration(seconds: 2);
    loads = <String, int>{};
    creates = <String>[];
    // The existence check never answers, so the build path keeps drawing the
    // empty box and every counted request comes from the stream listen —
    // the point admission gates.
    VerifiedAssetImage.existenceForTesting = (_) => Completer<bool>().future;
    VerifiedAssetImage.providerForTesting = (asset, original, size) {
      creates.add(asset.id);
      return _CountingProvider(asset.id, loads);
    };
  });

  tearDown(() {
    VerifiedAssetImage.existenceForTesting = null;
    VerifiedAssetImage.providerForTesting = null;
    VerifiedAssetImage.resetKnownPresentForTesting();
    ThumbnailDiagnostics.instance.resetForTesting();
  });

  group('visibility admission', () {
    testWidgets('a card that never reports visibility loads at once '
        '(mount contract)', (tester) async {
      await tester.pumpWidget(_card(_asset('a')));
      expect(loads['a'], 1);
      expect(ThumbnailDiagnostics.instance.inflight, 1);

      // Leaving the tree closes the request and cancels the deadline.
      await tester.pumpWidget(const SizedBox.shrink());
      expect(ThumbnailDiagnostics.instance.inflight, 0);
    });

    testWidgets('leaving the visible area cancels the loads that have not '
        'started', (tester) async {
      await tester.pumpWidget(_card(_asset('a')));
      expect(loads['a'], 1);

      _host(tester).setVisibleAdmission(false);
      // The slot is recycled to another asset while the card is off-screen.
      await tester.pumpWidget(_card(_asset('b')));
      expect(creates, contains('b')); // the provider object exists ...
      expect(loads['b'], isNull); // ... but no request was issued.
      // Only the old request of 'a' is open; the off-screen card started none.
      expect(ThumbnailDiagnostics.instance.inflight, 1);

      // The card leaves the tree: the queued loads are dropped for good.
      await tester.pumpWidget(const SizedBox.shrink());
      expect(loads['b'], isNull);
      expect(ThumbnailDiagnostics.instance.inflight, 0);
    });

    testWidgets('a card that becomes visible starts everything it owes at '
        'once (visible first)', (tester) async {
      await tester.pumpWidget(_card(_asset('a')));
      _host(tester).setVisibleAdmission(false);
      await tester.pumpWidget(_card(_asset('b')));
      expect(loads['b'], isNull);

      _host(tester).setVisibleAdmission(true);
      // Synchronously: a visible card never waits behind off-screen work.
      expect(loads['b'], 1);
      await tester.pump();
      // The stale request of 'a' was abandoned and 'b' opened its own.
      expect(ThumbnailDiagnostics.instance.inflight, 1);

      await tester.pumpWidget(const SizedBox.shrink());
      expect(ThumbnailDiagnostics.instance.inflight, 0);
    });

    testWidgets('a timed-out thumbnail retries on its own after the late '
        'retry delay', (tester) async {
      await tester.pumpWidget(_card(_asset('a')));
      expect(loads['a'], 1);

      // The card's own deadline (5s) expires without a frame.
      await tester.pump(const Duration(seconds: 5));
      expect(ThumbnailDiagnostics.instance.inflight, 0);
      final failedLine = DevLog.recentLines(100)
          .lastWhere((l) => l.contains('event=local_decode_failed'));
      expect(failedLine, contains('reason=system_timeout'));

      // ... and it retries by itself: no blank box left behind.
      await tester.pump(const Duration(seconds: 2));
      expect(loads['a'], 2);

      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('a thumbnail that timed out off-screen retries the moment '
        'the card is admitted', (tester) async {
      await tester.pumpWidget(_card(_asset('a')));
      expect(loads['a'], 1);
      _host(tester).setVisibleAdmission(false);

      await tester.pump(const Duration(seconds: 5)); // deadline expires
      await tester.pump(const Duration(seconds: 2)); // retry comes due ...
      expect(loads['a'], 1); // ... but the card is off-screen: nothing issued.

      _host(tester).setVisibleAdmission(true);
      expect(loads['a'], 2); // admitted: the owed retry runs at once.

      await tester.pumpWidget(const SizedBox.shrink());
    });
  });

  group('a real list drives visibility admission', () {
    /// A list of cards taller in total than the viewport, so one card can be
    /// scrolled out of view while it stays mounted inside the cache extent —
    /// the situation a browser produces and the only place a load that has
    /// not started yet can still be cancelled.
    Widget listCards(int count) => MaterialApp(
          home: ListView.builder(
            itemExtent: 200,
            cacheExtent: 1000,
            itemCount: count,
            itemBuilder: (context, index) => SizedBox(
              key: ValueKey('slot-$index'),
              height: 200,
              child: VerifiedAssetImage(
                _asset('i$index'),
                fallback: const SizedBox.shrink(),
                width: 120,
                height: 160,
              ),
            ),
          ),
        );

    Rect slotRect(WidgetTester tester, int index) => tester.getRect(
          find.byKey(ValueKey('slot-$index'), skipOffstage: false),
        );

    State<VerifiedAssetImage> slotState(WidgetTester tester, int index) =>
        tester.state<State<VerifiedAssetImage>>(find.descendant(
          of: find.byKey(ValueKey('slot-$index'), skipOffstage: false),
          matching: find.byType(VerifiedAssetImage, skipOffstage: false),
        ));

    testWidgets('scrolling a card out cancels what it owes; scrolling it back '
        'starts it — driven by the list, not by a direct call',
        (tester) async {
      await tester.pumpWidget(listCards(40));
      await tester.pump();

      // Mount contract: a card that is built starts its own request at once.
      expect(slotRect(tester, 0).top, 0.0);
      expect(loads['i0'], 1);
      final firstState = slotState(tester, 0);

      // A real drag moves the first card fully above the viewport. It stays
      // mounted inside the cache extent, so the list reports it invisible.
      await tester.drag(find.byType(ListView), const Offset(0, -400));
      await tester.pumpAndSettle();
      expect(slotRect(tester, 0).bottom, lessThanOrEqualTo(0.0));
      expect(identical(slotState(tester, 0), firstState), isTrue,
          reason: 'the same card stayed mounted: nothing was rebuilt');

      // Its own deadline (5s) expires while nobody can see it ...
      await tester.pump(const Duration(seconds: 5));
      // ... and the retry comes due 2s later: nothing may be issued for it.
      await tester.pump(const Duration(seconds: 2));
      expect(loads['i0'], 1,
          reason: 'an off-screen card never starts a request it owes');

      // Scrolling back makes the card visible again: what it owes starts now.
      await tester.drag(find.byType(ListView), const Offset(0, 400));
      await tester.pumpAndSettle();
      expect(slotRect(tester, 0).top, 0.0);
      expect(identical(slotState(tester, 0), firstState), isTrue,
          reason: 'the retry belongs to the same card, not to a fresh mount');
      expect(loads['i0'], 2, reason: 'a visible card is served first');

      await tester.pumpWidget(const SizedBox.shrink());
      expect(ThumbnailDiagnostics.instance.inflight, 0);
    });
  });

  group('scroll-top first-screen counting', () {
    test('counts only first-screen keys, and only those close the probe',
        () {
      final diagnostics = ThumbnailDiagnostics.instance;
      diagnostics.scrollTopStarted({'1|a'});
      expect(diagnostics.scrollTopKeysActive, isTrue);

      // The first screen: one cached slot and one that must decode.
      diagnostics.noteCacheHit(key: '1|a');
      final hit = diagnostics.begin('a/thumb', countKey: '1|a');
      expect(hit.countsForScrollTop, isTrue);
      diagnostics.noteCacheMiss(key: '1|a');
      final miss = diagnostics.begin('a2/thumb', countKey: '1|a');

      // Cards outside the first screen: ignored by the probe.
      diagnostics.noteCacheHit(key: '2|b');
      diagnostics.noteCacheHit(); // no key at all
      final off = diagnostics.begin('b/thumb', countKey: '2|b');
      expect(off.countsForScrollTop, isFalse);
      final unkeyed = diagnostics.begin('c/thumb');
      expect(unkeyed.countsForScrollTop, isFalse);

      diagnostics.scrollTopSettled();
      // Two counted requests are still outstanding: no line yet.
      expect(_scrollTopLines(), isEmpty);

      // Uncounted requests ending must not decrement the probe's pending.
      diagnostics.succeeded(off);
      diagnostics.abandon(unkeyed);
      expect(_scrollTopLines(), isEmpty);

      diagnostics.succeeded(hit);
      expect(_scrollTopLines(), isEmpty); // pending 1

      diagnostics.succeeded(miss);
      final line = _scrollTopLines().last;
      expect(line, contains('cache_hit=1/2'));
      expect(line, contains('pending=0'));
      expect(diagnostics.scrollTopMeasuring, isFalse);
      expect(diagnostics.scrollTopKeysActive, isFalse);
    });
  });
}
