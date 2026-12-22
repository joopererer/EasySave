import 'dart:async';
import 'dart:io';

import 'package:easysave/core/models.dart';
import 'package:easysave/pages/preview_page.dart';
import 'package:easysave/services/preview_video.dart';
import 'package:easysave/services/shared_preview_cache.dart';
import 'package:easysave/widgets/gallery_browser.dart';
import 'package:easysave/widgets/shared.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:video_player/video_player.dart';

class _Movie extends VideoPlayerController {
  _Movie() : super.file(File('unused.mp4'));
  @override
  Future<void> initialize() async => value = const VideoPlayerValue(
    isInitialized: true,
    duration: Duration(seconds: 10),
    size: Size(320, 240),
  );
  @override
  Future<void> pause() async => value = value.copyWith(isPlaying: false);
  @override
  Future<void> play() async => value = value.copyWith(isPlaying: true);
  @override
  Future<void> dispose() async {}
}

GalleryBrowserItem _item(int index, {String type = 'video'}) =>
    GalleryBrowserItem(
      index: index,
      type: type,
      url: type == 'video'
          ? 'https://video.twimg.com/test$index.mp4'
          : 'https://pbs.twimg.com/media/test$index.jpg',
      isImage: type != 'video',
      width: 320,
      height: 240,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const connectivity = MethodChannel('easysave/connectivity');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final original = galleryPreviewLoader;
  late List<PreviewAsk?> asks;
  late List<Completer<VideoPlayerController>> loads;
  String? metered;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    GalleryBrowserPage.remoteSizeFetcherForTesting = (_) async => 1;
    asks = [];
    loads = [];
    metered = '101';
    messenger.setMockMethodCallHandler(
      connectivity,
      (call) async => {'online': true, 'metered': metered},
    );
    galleryPreviewLoader =
        (url, platform, {item, transfer, ask, onProgress}) {
          asks.add(ask);
          loads.add(Completer());
          return loads.last.future;
        };
  });
  tearDown(() {
    messenger.setMockMethodCallHandler(connectivity, null);
    galleryPreviewLoader = original;
    GalleryBrowserPage.remoteSizeFetcherForTesting = null;
  });

  Future<List<Set<int>>> open(
    WidgetTester tester,
    List<GalleryBrowserItem> items, {
    bool play = false,
    bool save = true,
    Set<int> selected = const {},
  }) async {
    final changes = <Set<int>>[];
    await tester.pumpWidget(
      MaterialApp(
        home: GalleryBrowserPage(
          authorName: 'a',
          title: 't',
          platform: 'x',
          postUrl: '',
          showSave: save,
          playInitialVideo: play,
          selectedIndices: selected,
          onSelectionChanged: (value) => changes.add({...value}),
          items: items,
        ),
      ),
    );
    await tester.pump();
    return changes;
  }

  Future<void> close(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 5));
  }

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  testWidgets('a video with a grid thumbnail never loads on plain black', (
    tester,
  ) async {
    final picture = File('test/fixtures/build24/portrait.png').absolute.path;
    messenger.setMockMethodCallHandler(sharedPreviewChannel, (call) async {
      if (call.method == 'thumbnailRead') return picture;
      if (call.method == 'thumbnailAcquire') return true;
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(sharedPreviewChannel, null),
    );
    // What the X parser returns: the cover is only in posterUrl.
    final post = ParsedPost(
      platform: 'x',
      id: 'cover-194',
      url: 'https://x.com/i/status/1',
      author: PostAuthor(),
      items: [
        MediaItem(
          type: 'video',
          url: 'https://video.twimg.com/amplify_video/1/a.mp4',
          posterUrl: 'https://pbs.twimg.com/amplify_video_thumb/1/a.jpg',
        ),
      ],
    );
    await tester.pumpWidget(MaterialApp(home: PreviewPage(post: post)));
    await tester.pump(const Duration(milliseconds: 400));
    bool painted(Finder scope) => tester
        .widgetList<RawImage>(
          find.descendant(of: scope, matching: find.byType(RawImage)),
        )
        .any((image) => image.image != null);
    final grid = find.byType(PreviewItemCover);
    for (var i = 0; i < 100 && !painted(grid); i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump();
    }
    expect(painted(grid), isTrue);

    // From here on nothing can be read any more: only the grid's own picture
    // can fill the viewer.
    messenger.setMockMethodCallHandler(
      sharedPreviewChannel,
      (call) => Completer<Object?>().future,
    );
    await tester.tap(find.byKey(const ValueKey('preview_item_0')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    final cover = find.byKey(const Key('viewer_video_cover'));
    expect(cover, findsOneWidget);
    expect(painted(cover), isTrue);
    expect(
      find.byWidgetPredicate(
        (widget) => widget is ColoredBox && widget.color == Colors.black54,
      ),
      findsOneWidget,
    );
    expect(find.text('正在加载…'), findsOneWidget);
    await close(tester);
    PaintingBinding.instance.imageCache.clear();
    PaintingBinding.instance.imageCache.clearLiveImages();
  });

  for (final save in [true, false]) {
    testWidgets(
      'long-pressing a strip thumbnail toggles it (${save ? 'download' : 'saved'})',
      (tester) async {
        final changes = await open(
          tester,
          [for (var i = 0; i < 3; i++) _item(i, type: 'image')],
          save: save,
          selected: {0},
        );
        final thumb = find.byKey(const Key('thumb_1'));
        final check = find.descendant(
          of: thumb,
          matching: find.byIcon(Icons.check),
        );
        expect(check, findsNothing);
        await tester.longPress(thumb);
        await settle(tester);
        expect(changes.last, {0, 1});
        expect(tester.widget<Icon>(check).size, 9);
        expect(
          tester.getSize(
            find.ancestor(of: check, matching: find.byType(Container)).first,
          ),
          const Size(12, 12),
        );
        await tester.longPress(thumb);
        await settle(tester);
        expect(changes.last, {0});
        expect(check, findsNothing);
        // The page in view did not move.
        expect(
          tester.widget<PageView>(find.byType(PageView)).controller!.page,
          0,
        );
        // A tap still only jumps.
        await tester.tap(thumb);
        await settle(tester);
        expect(
          tester.widget<PageView>(find.byType(PageView)).controller!.page,
          1,
        );
        expect(changes, hasLength(2));
        await close(tester);
      },
    );
  }

  const whole = PreviewHold(
    metered: true,
    receivedBytes: 0,
    totalBytes: 291 * 1024 * 1024,
  );
  const partial = PreviewHold(
    metered: true,
    receivedBytes: 91 * 1024 * 1024,
    totalBytes: 291 * 1024 * 1024,
  );

  testWidgets('playing on mobile data asks with the size, each time', (
    tester,
  ) async {
    await open(tester, [_item(0)], play: true);
    var allowed = false;
    unawaited(asks.single!(whole).then((_) => allowed = true));
    await settle(tester);
    expect(find.text('使用移动数据播放？'), findsOneWidget);
    expect(find.text('视频大小 291 MB，加载会消耗流量'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await settle(tester);
    expect(allowed, isFalse);
    expect(find.text('正在使用移动数据 · 291 MB'), findsOneWidget);
    // Asking again takes a tap, and a new answer.
    await tester.tap(find.byTooltip('使用移动数据播放'));
    await settle(tester);
    expect(allowed, isFalse);
    await tester.tap(find.text('仅本次播放'));
    await settle(tester);
    expect(allowed, isTrue);
    final movie = _Movie();
    loads.single.complete(movie);
    await settle(tester);
    expect(movie.value.isPlaying, isTrue);
    await close(tester);
  });

  testWidgets('swiping to a video on mobile data waits for a tap', (
    tester,
  ) async {
    await open(tester, [_item(0)]);
    var allowed = false;
    unawaited(asks.single!(whole).then((_) => allowed = true));
    await settle(tester);
    expect(find.text('使用移动数据播放？'), findsNothing);
    expect(find.byTooltip('使用移动数据播放'), findsOneWidget);
    // Back on Wi-Fi a tap simply goes on.
    metered = null;
    await tester.tap(find.byTooltip('使用移动数据播放'));
    await settle(tester);
    expect(find.text('使用移动数据播放？'), findsNothing);
    expect(allowed, isTrue);
    await close(tester);
  });

  testWidgets('a switch midway pauses and names what is left', (tester) async {
    await open(tester, [_item(0)], play: true);
    var allowed = false;
    unawaited(asks.single!(partial).then((_) => allowed = true));
    await settle(tester);
    expect(find.text('视频大小 291 MB，还需下载 200 MB，会消耗流量'), findsOneWidget);
    expect(find.text('已切换到移动数据，加载已暂停'), findsOneWidget);
    expect(allowed, isFalse);
    await tester.tap(find.text('仅本次播放'));
    await settle(tester);
    expect(allowed, isTrue);
    await close(tester);
  });

  testWidgets('the question goes away with its page or the app', (
    tester,
  ) async {
    await open(tester, [_item(0), _item(1, type: 'image')], play: true);
    Object? error;
    unawaited(asks.single!(whole).catchError((Object e) => error = e));
    await settle(tester);
    expect(find.text('使用移动数据播放？'), findsOneWidget);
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
    await settle(tester);
    expect(find.text('使用移动数据播放？'), findsNothing);
    expect(find.byTooltip('使用移动数据播放'), findsOneWidget);
    await tester.tap(find.byKey(const Key('thumb_1')));
    await settle(tester);
    expect(error, isNotNull);
    await close(tester);
  });

  testWidgets('a live photo is prepared on mobile data only after a press', (
    tester,
  ) async {
    await open(tester, [
      GalleryBrowserItem(
        index: 0,
        type: 'live',
        url: 'https://pbs.twimg.com/media/live.jpg',
        videoUrl: 'https://video.twimg.com/live.mp4',
        isImage: false,
        width: 320,
        height: 240,
      ),
    ]);
    await tester.pump(const Duration(seconds: 1));
    expect(asks, hasLength(1));
    await expectLater(asks.single!(whole), throwsA(isA<PreviewDeclined>()));
    loads.single.completeError(const PreviewDeclined());
    await settle(tester);
    expect(find.text('使用移动数据播放？'), findsNothing);

    final finger = await tester.startGesture(
      tester.getCenter(find.byType(PageView)),
    );
    await tester.pump(const Duration(milliseconds: 700));
    expect(asks, hasLength(2));
    var allowed = false;
    unawaited(asks.last!(whole).then((_) => allowed = true));
    await settle(tester);
    expect(find.text('使用移动数据播放？'), findsOneWidget);
    await finger.up();
    await settle(tester);
    await tester.tap(find.text('仅本次播放'));
    await settle(tester);
    expect(allowed, isTrue);
    expect(find.text('再次长按播放'), findsOneWidget);
    await close(tester);
  });
}
