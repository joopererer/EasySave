import 'dart:async';
import 'dart:io';

import 'package:easysave/core/models.dart';
import 'package:easysave/pages/mine_page.dart';
import 'package:easysave/services/update_service.dart';
import 'package:easysave/widgets/gallery_browser.dart';
import 'package:easysave/widgets/shared.dart';
import 'package:easysave/widgets/viewer_gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:video_player/video_player.dart';

class _Movie extends VideoPlayerController {
  _Movie() : super.file(File('unused.mp4'));
  int plays = 0;
  bool disposed = false;

  @override
  Future<void> initialize() async => value = const VideoPlayerValue(
    isInitialized: true,
    duration: Duration(seconds: 10),
    size: Size(320, 240),
  );
  @override
  Future<void> pause() async => value = value.copyWith(isPlaying: false);
  @override
  Future<void> play() async {
    plays++;
    value = value.copyWith(isPlaying: true);
  }

  @override
  Future<void> dispose() async => disposed = true;
}

GalleryBrowserItem _video(int index, {String? cover}) => GalleryBrowserItem(
  index: index,
  type: 'video',
  url: 'https://video.twimg.com/test$index.mp4',
  thumbnailUrl: cover,
  isImage: false,
  width: 320,
  height: 240,
);

GalleryBrowserItem _image(int index) => GalleryBrowserItem(
  index: index,
  type: 'image',
  url: 'https://pbs.twimg.com/media/test$index.jpg',
  width: 320,
  height: 240,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final original = galleryNetworkPreview;
  late List<Completer<VideoPlayerController>> loads;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    GalleryBrowserPage.remoteSizeFetcherForTesting = (_) async => 1;
    loads = [];
    galleryNetworkPreview = (url, platform, {item}) {
      loads.add(Completer());
      return loads.last.future;
    };
  });
  tearDown(() {
    galleryNetworkPreview = original;
    GalleryBrowserPage.remoteSizeFetcherForTesting = null;
  });

  Future<void> open(
    WidgetTester tester,
    List<GalleryBrowserItem> items, {
    bool play = false,
    bool save = true,
    int initialIndex = 0,
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        home: GalleryBrowserPage(
          authorName: 'a',
          title: 't',
          platform: 'x',
          postUrl: '',
          showSave: save,
          playInitialVideo: play,
          initialIndex: initialIndex,
          items: items,
        ),
      ),
    );
    await tester.pump();
  }

  Future<void> close(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 5));
  }

  group('video loading', () {
    testWidgets('plays by itself once loaded, from a single download', (
      tester,
    ) async {
      await open(tester, [_video(0)], play: true);
      expect(loads, hasLength(1));
      final movie = _Movie();
      loads.single.complete(movie);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(movie.value.isPlaying, isTrue);
      expect(movie.plays, 1);
      await tester.pump(const Duration(seconds: 1));
      expect(loads, hasLength(1));
      await close(tester);
      expect(movie.disposed, isTrue);
    });

    testWidgets('stays paused when playback was cancelled while loading', (
      tester,
    ) async {
      await open(tester, [_video(0)], play: true);
      await tester.tap(find.byTooltip('取消自动播放'));
      await tester.pump();
      final movie = _Movie();
      loads.single.complete(movie);
      await tester.pump();
      await tester.pump();
      expect(movie.plays, 0);
      expect(find.byTooltip('继续播放'), findsWidgets);
      await close(tester);
    });

    testWidgets('never plays after the page or the app was left', (
      tester,
    ) async {
      await open(tester, [_video(0)], play: true);
      for (final state in [
        AppLifecycleState.inactive,
        AppLifecycleState.hidden,
        AppLifecycleState.paused,
        AppLifecycleState.hidden,
        AppLifecycleState.inactive,
        AppLifecycleState.resumed,
      ]) {
        tester.binding.handleAppLifecycleStateChanged(state);
      }
      await tester.pump();
      final background = _Movie();
      loads.single.complete(background);
      await tester.pump();
      await tester.pump();
      expect(background.plays, 0);
      await close(tester);

      await open(tester, [_video(0)], play: true);
      final closed = _Movie();
      await close(tester);
      loads.last.complete(closed);
      await tester.pump();
      expect(closed.plays, 0);
      expect(closed.disposed, isTrue);
    });

    testWidgets('a video reached by swiping can be started while loading', (
      tester,
    ) async {
      await open(tester, [_image(0), _video(1)]);
      expect(loads, isEmpty);
      await tester.fling(find.byType(PageView), const Offset(-500, 0), 1500);
      for (var i = 0; i < 12; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(loads, hasLength(1));
      await tester.tap(find.byTooltip('加载后播放'));
      await tester.pump();
      final movie = _Movie();
      loads.single.complete(movie);
      await tester.pump();
      await tester.pump();
      expect(movie.plays, 1);
      await close(tester);
    });

    testWidgets('a failure does not survive leaving the page', (tester) async {
      await open(tester, [_video(0), _image(1)]);
      loads.single.completeError(StateError('synthetic'));
      await tester.pump();
      await tester.pump();
      expect(find.text('重试'), findsOneWidget);
      for (final dx in [-500.0, 500.0]) {
        await tester.fling(find.byType(PageView), Offset(dx, 0), 1500);
        for (var i = 0; i < 12; i++) {
          await tester.pump(const Duration(milliseconds: 100));
        }
      }
      expect(loads, hasLength(2));
      expect(find.text('重试'), findsNothing);
      expect(find.text('正在加载…'), findsOneWidget);
      await close(tester);
    });

    testWidgets('keeps the cover under a dim layer, black only without one', (
      tester,
    ) async {
      const cover = Key('viewer_video_cover');
      await open(tester, [
        _video(0, cover: 'https://pbs.twimg.com/media/cover.jpg'),
      ], play: true);
      expect(find.byKey(cover), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(cover),
          matching: find.byWidgetPredicate(
            (widget) => widget is CoverImage && widget.fit == BoxFit.contain,
          ),
        ),
        findsOneWidget,
      );
      expect(
        find.byWidgetPredicate(
          (widget) => widget is ColoredBox && widget.color == Colors.black54,
        ),
        findsOneWidget,
      );
      expect(find.text('正在加载…'), findsOneWidget);
      await close(tester);
      await open(tester, [_video(0)], play: true);
      expect(find.byKey(cover), findsNothing);
      await close(tester);
    });
  });

  for (final save in [true, false]) {
    group(save ? 'download preview gestures' : 'saved viewer gestures', () {
      double page(WidgetTester tester) =>
          tester.widget<PageView>(find.byType(PageView)).controller!.page!;
      double scale(WidgetTester tester) => tester
          .widget<InteractiveViewer>(find.byType(InteractiveViewer).first)
          .transformationController!
          .value
          .getMaxScaleOnAxis();
      Offset translation(WidgetTester tester) {
        final value = tester
            .widget<InteractiveViewer>(find.byType(InteractiveViewer).first)
            .transformationController!
            .value
            .getTranslation();
        return Offset(value.x, value.y);
      }

      Future<void> settle(WidgetTester tester) async {
        for (var i = 0; i < 12; i++) {
          await tester.pump(const Duration(milliseconds: 100));
        }
      }

      Future<void> start(WidgetTester tester) => open(
        tester,
        [_image(0), _image(1), _image(2)],
        save: save,
        initialIndex: 1,
      );

      Future<void> swipe(WidgetTester tester, Offset travel) async {
        final finger = await tester.startGesture(const Offset(400, 300));
        for (var i = 1; i <= 10; i++) {
          await finger.moveTo(
            const Offset(400, 300) + travel * (i / 10),
            timeStamp: Duration(milliseconds: i * 16),
          );
          await tester.pump(const Duration(milliseconds: 16));
        }
        await finger.up(timeStamp: const Duration(milliseconds: 176));
        await settle(tester);
      }

      Future<void> pinch(WidgetTester tester) async {
        final one = await tester.startGesture(const Offset(370, 300));
        final two = await tester.startGesture(const Offset(430, 300));
        for (var i = 1; i <= 10; i++) {
          await one.moveBy(const Offset(-6, 0));
          await two.moveBy(const Offset(6, 0));
          await tester.pump(const Duration(milliseconds: 16));
        }
        await one.up();
        await two.up();
        await settle(tester);
      }

      testWidgets('one flat finger turns the page both ways', (tester) async {
        await start(tester);
        await swipe(tester, const Offset(-300, 100));
        expect(page(tester), 2);
        await swipe(tester, const Offset(300, -100));
        expect(page(tester), 1);
        await close(tester);
      });

      testWidgets('more than 30 degrees never turns the page', (tester) async {
        await start(tester);
        await swipe(tester, const Offset(-250, -170));
        expect(page(tester), 1);
        await swipe(tester, const Offset(-60, -250));
        expect(page(tester), 1);
        await close(tester);
      });

      testWidgets('a swipe that ends too steep springs back', (tester) async {
        await start(tester);
        final finger = await tester.startGesture(const Offset(400, 300));
        for (var i = 0; i < 10; i++) {
          await finger.moveBy(const Offset(-20, 0));
          await tester.pump(const Duration(milliseconds: 16));
        }
        expect(page(tester), greaterThan(1.1));
        for (var i = 0; i < 10; i++) {
          await finger.moveBy(const Offset(0, -20));
          await tester.pump(const Duration(milliseconds: 16));
        }
        await finger.up();
        await settle(tester);
        expect(page(tester), 1);
        await close(tester);
      });

      testWidgets('two fingers lock the gesture to zoom until all lift', (
        tester,
      ) async {
        await start(tester);
        final one = await tester.startGesture(const Offset(380, 300));
        final two = await tester.startGesture(const Offset(420, 300));
        await tester.pump();
        await two.up();
        for (var i = 0; i < 15; i++) {
          await one.moveBy(const Offset(-20, 0));
          await tester.pump(const Duration(milliseconds: 16));
        }
        await one.up();
        await settle(tester);
        expect(page(tester), 1);
        // The next gesture starts fresh.
        await swipe(tester, const Offset(-300, 0));
        expect(page(tester), 2);
        await close(tester);
      });

      testWidgets('a second finger during a swipe cancels the page turn', (
        tester,
      ) async {
        await start(tester);
        final one = await tester.startGesture(const Offset(600, 300));
        for (var i = 0; i < 10; i++) {
          await one.moveBy(const Offset(-20, 0));
          await tester.pump(const Duration(milliseconds: 16));
        }
        expect(page(tester), greaterThan(1.1));
        final two = await tester.startGesture(const Offset(300, 300));
        await two.up();
        for (var i = 0; i < 15; i++) {
          await one.moveBy(const Offset(-20, 0));
          await tester.pump(const Duration(milliseconds: 16));
        }
        await one.up();
        await settle(tester);
        expect(page(tester), 1);
        await close(tester);
      });

      // Zoomed 2.5 times, moved left by [x]. The left end is at 0 and the right
      // end at -1.5 page widths.
      Future<void> zoomTo(WidgetTester tester, double x) async {
        final viewer = find.byType(InteractiveViewer).first;
        final width = tester.getSize(viewer).width;
        tester
            .widget<InteractiveViewer>(viewer)
            .transformationController!
            .value = Matrix4.identity()
          ..translateByDouble(x * width, 0, 0, 1)
          ..scaleByDouble(2.5, 2.5, 1, 1);
        await tester.pump();
      }

      testWidgets('pinching zooms without turning the page', (tester) async {
        await start(tester);
        await pinch(tester);
        expect(scale(tester), greaterThan(1.5));
        expect(page(tester), 1);
        await close(tester);
      });

      testWidgets('a zoomed picture pans before its edge', (tester) async {
        await start(tester);
        await zoomTo(tester, -0.5);
        final before = translation(tester).dx;
        await swipe(tester, const Offset(-200, 0));
        expect(translation(tester).dx, lessThan(before - 100));
        expect(page(tester), 1);
        await close(tester);
      });

      testWidgets('sliding on past the edge turns the page', (tester) async {
        await start(tester);
        await zoomTo(tester, -1.5);
        await swipe(tester, const Offset(-300, 0));
        expect(page(tester), 2);
        // The other direction, from the left end.
        await zoomTo(tester, 0);
        await swipe(tester, const Offset(300, 0));
        expect(page(tester), 1);
        await close(tester);
      });

      testWidgets('a steep drag at the edge of a zoomed picture stays', (
        tester,
      ) async {
        await start(tester);
        await zoomTo(tester, -1.5);
        await swipe(tester, const Offset(-250, -200));
        expect(page(tester), 1);
        await close(tester);
      });
    });
  }

  test('30 degrees is the limit in every direction', () {
    expect(isPageSwipe(const Offset(100, 57)), isTrue);
    expect(isPageSwipe(const Offset(-100, -57)), isTrue);
    expect(isPageSwipe(const Offset(100, 58)), isFalse);
    expect(isPageSwipe(Offset.zero), isFalse);
  });

  testWidgets('a failed card without actions is one centred line', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Center(
            child: ErrorCard(
              code: ParseErrorCode.privateOrUnavailable,
              message: '作者账号已被暂停',
              onAction: (_) async {},
            ),
          ),
        ),
      ),
    );
    final close = find.byKey(const Key('parse_error_close'));
    final text = find.text('作者账号已被暂停');
    expect(
      tester.getCenter(text).dy,
      closeTo(tester.getCenter(close).dy, 0.5),
    );
    expect(tester.widget<Text>(text).maxLines, 1);
    expect(
      tester.getSize(find.byType(Card)).height,
      lessThanOrEqualTo(tester.getSize(close).height + 9),
    );
  });

  test('the parser check entry is for debug and -dev packages only', () {
    expect(showParserCheckEntry('1.19.0-dev+193', debug: false), isTrue);
    expect(showParserCheckEntry('1.19.0+193', debug: false), isFalse);
    expect(showParserCheckEntry('1.19.0-rc.1+193', debug: false), isFalse);
    expect(showParserCheckEntry('', debug: false), isFalse);
    expect(showParserCheckEntry('1.19.0+193', debug: true), isTrue);
    expect(
      parserCheckSummary(
        const ParserCheckOutcome(
          'older',
          remoteManifest: 14,
          code: 'parser_rollback',
        ),
      ),
      '远端较旧，保留本地版本 · result=older · remote=14 · parser_rollback',
    );
  });
}
