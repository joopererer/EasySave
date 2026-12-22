import 'dart:async';
import 'dart:io';

import 'package:easysave/core/models.dart';
import 'package:easysave/services/media_request_policy.dart';
import 'package:easysave/services/preview_stream.dart';
import 'package:easysave/widgets/gallery_browser.dart';
import 'package:easysave/widgets/gallery_video_controls.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:video_player/video_player.dart';

const _mb = 1024 * 1024;

GalleryBrowserItem _item(int index, {String type = 'video'}) =>
    GalleryBrowserItem(
      index: index,
      type: type,
      url: type == 'video'
          ? 'https://video.twimg.com/test$index.mp4?token=secret'
          : 'https://pbs.twimg.com/media/test$index.jpg',
      videoUrl: type == 'live' ? 'https://video.twimg.com/live.mp4' : null,
      isImage: type == 'image',
      width: 320,
      height: 240,
      cachePostId: 'post-195',
      cacheItemIndex: index,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const connectivity = MethodChannel('easysave/connectivity');
  final eventMethods = MethodChannel(previewPlaybackEvents.name);
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final loader = galleryPreviewLoader;
  final opener = galleryPreviewStream;
  late List<MethodCall> calls;
  late List<String> downloads;
  String? metered;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    GalleryBrowserPage.remoteSizeFetcherForTesting = (_) async => 1;
    calls = [];
    downloads = [];
    metered = null;
    messenger.setMockMethodCallHandler(
      connectivity,
      (call) async => {'online': true, 'metered': metered},
    );
    messenger.setMockMethodCallHandler(previewPlaybackChannel, (call) async {
      calls.add(call);
      return call.method == 'create' ? 7 : null;
    });
    messenger.setMockMethodCallHandler(eventMethods, (_) async => null);
    galleryPreviewLoader =
        (url, platform, {item, transfer, ask, onProgress}) {
          downloads.add(url);
          return Completer<VideoPlayerController>().future;
        };
    // Not the production function itself: see [galleryPreviewStream].
    galleryPreviewStream =
        (
          url,
          platform, {
          required item,
          required load,
          required ask,
          position = Duration.zero,
          muted = false,
          onIdle,
          onProceed,
          onReleased,
        }) => openPreviewStream(
          url,
          platform,
          item: item,
          load: load,
          ask: ask,
          position: position,
          muted: muted,
          onIdle: onIdle,
          onProceed: onProceed,
          onReleased: onReleased,
        );
  });
  tearDown(() {
    messenger.setMockMethodCallHandler(connectivity, null);
    messenger.setMockMethodCallHandler(previewPlaybackChannel, null);
    messenger.setMockMethodCallHandler(eventMethods, null);
    galleryPreviewLoader = loader;
    galleryPreviewStream = opener;
    GalleryBrowserPage.remoteSizeFetcherForTesting = null;
  });

  List<String> methods() => [for (final call in calls) call.method];
  Map arguments(String method) =>
      calls.lastWhere((call) => call.method == method).arguments as Map;

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> send(WidgetTester tester, Map<String, Object?> event) async {
    await messenger.handlePlatformMessage(
      previewPlaybackEvents.name,
      const StandardMethodCodec().encodeSuccessEnvelope({
        'session': arguments('create')['session'],
        ...event,
      }),
      (_) {},
    );
    await settle(tester);
  }

  Future<void> state(
    WidgetTester tester, {
    bool playing = false,
    int position = 0,
    double volume = 1,
  }) => send(tester, {
    'first': true,
    'width': 320,
    'height': 240,
    'position': position,
    'duration': 10000,
    'playing': playing,
    'waiting': false,
    'buffering': false,
    'buffered': 3000,
    'volume': volume,
    'ended': false,
    'error': null,
  });

  Future<void> hold(
    WidgetTester tester,
    String reason, {
    int received = 0,
    int? total,
    bool idleMetered = false,
  }) => send(tester, {
    'hold': reason,
    'network': reason == 'metered' ? metered : null,
    'received': received,
    'total': total,
    'idleMetered': idleMetered,
  });

  Future<void> open(
    WidgetTester tester,
    List<GalleryBrowserItem> items, {
    bool play = false,
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        home: GalleryBrowserPage(
          authorName: 'a',
          title: 't',
          platform: 'x',
          postUrl: '',
          showSave: true,
          playInitialVideo: play,
          items: items,
        ),
      ),
    );
    await settle(tester);
  }

  Future<void> close(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 5));
    expect(
      methods().where((m) => m == 'release').length,
      methods().where((m) => m == 'create').length,
    );
  }

  testWidgets('opening a video streams it and leaving releases the player', (
    tester,
  ) async {
    await open(tester, [_item(0), _item(1, type: 'image')], play: true);
    expect(methods(), ['create', 'start']);
    final create = arguments('create');
    expect(create['load'], isTrue);
    expect(create['key'], 'x|post-195|0');
    final request = create['request'] as Map;
    expect(request['url'], 'https://video.twimg.com/test0.mp4?token=secret');
    expect(
      (request['headers'] as Map).keys.map((k) => '$k'.toLowerCase()),
      isNot(contains('cookie')),
    );
    expect(request['mediaHosts'], isNotEmpty);
    expect(find.text('正在加载…'), findsOneWidget);

    await state(tester);
    expect(methods().last, 'play');
    expect(find.byType(Texture), findsOneWidget);
    expect(
      tester.widget<GalleryVideoControls>(find.byType(GalleryVideoControls)),
      isA<GalleryVideoControls>()
          .having((c) => c.duration, 'duration', const Duration(seconds: 10))
          .having((c) => c.buffered, 'buffered', const Duration(seconds: 3)),
    );
    tester
        .widget<GalleryVideoControls>(find.byType(GalleryVideoControls))
        .onSeek!(const Duration(seconds: 6));
    await settle(tester);
    expect(arguments('seek')['position'], 6000);

    await tester.tap(find.byKey(const Key('thumb_1')));
    await settle(tester);
    expect(methods().last, 'release');
    expect(downloads, isEmpty);
    await close(tester);
  });

  testWidgets('swiping to a video on Wi-Fi only reads ahead', (tester) async {
    await open(tester, [_item(0)]);
    expect(arguments('create')['load'], isFalse);
    await state(tester);
    expect(methods(), isNot(contains('load')));
    expect(methods(), isNot(contains('play')));
    await tester.tap(find.byTooltip('继续播放'));
    await settle(tester);
    expect(methods().last, 'play');
    await close(tester);
  });

  testWidgets('a spent read-ahead without a picture waits for a tap', (
    tester,
  ) async {
    await open(tester, [_item(0)]);
    await hold(tester, 'idle');
    expect(methods(), ['create', 'start']);
    await tester.tap(find.byTooltip('播放'));
    await settle(tester);
    expect(methods().last, 'load');
    await state(tester);
    expect(methods().last, 'play');
    await close(tester);
  });

  testWidgets('swiping to a video on mobile data asks only after a tap', (
    tester,
  ) async {
    metered = '101';
    await open(tester, [_item(0)]);
    expect(arguments('create')['load'], isFalse);
    await hold(tester, 'idle', idleMetered: true);
    expect(find.text('使用移动数据播放？'), findsNothing);
    expect(methods(), ['create', 'start']);

    await tester.tap(find.byTooltip('使用移动数据播放'));
    await settle(tester);
    expect(methods().last, 'load');
    expect(arguments('load')['approved'], isNull);
    await hold(tester, 'metered', total: 291 * _mb);
    expect(find.text('视频大小 291 MB，加载会消耗流量'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await settle(tester);
    expect(methods().where((m) => m == 'load'), hasLength(1));
    await tester.tap(find.byTooltip('使用移动数据播放'));
    await settle(tester);
    await tester.tap(find.text('仅本次播放'));
    await settle(tester);
    expect(arguments('load')['approved'], '101');
    await state(tester);
    expect(methods().last, 'play');
    expect(downloads, isEmpty);
    await close(tester);
  });

  testWidgets('a partly cached video names only what is left', (tester) async {
    metered = '101';
    await open(tester, [_item(0)], play: true);
    await hold(tester, 'metered', received: 91 * _mb, total: 291 * _mb);
    expect(find.text('视频大小 291 MB，还需下载 200 MB，会消耗流量'), findsOneWidget);
    await close(tester);
  });

  testWidgets('switching to mobile data pauses playback and asks', (
    tester,
  ) async {
    await open(tester, [_item(0)], play: true);
    await state(tester, playing: true);
    metered = '101';
    await hold(tester, 'metered', received: 100 * _mb, total: 291 * _mb);
    expect(find.text('使用移动数据播放？'), findsOneWidget);
    expect(find.text('已切换到移动数据，加载已暂停'), findsOneWidget);
    // The last picture stays.
    expect(find.byType(Texture), findsOneWidget);
    // Back on Wi-Fi the player goes on by itself.
    metered = null;
    await state(tester, playing: true, position: 2000);
    expect(find.text('使用移动数据播放？'), findsNothing);
    expect(find.text('已切换到移动数据，加载已暂停'), findsNothing);
    expect(find.byType(GalleryVideoControls), findsOneWidget);
    await close(tester);
  });

  testWidgets('only leaving the app pauses it', (tester) async {
    await open(tester, [_item(0)], play: true);
    await state(tester, playing: true);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await settle(tester);
    expect(methods(), isNot(contains('pause')));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    await tester.pump();
    expect(arguments('pause')['reason'], 'background');
    for (final next in [AppLifecycleState.inactive, AppLifecycleState.resumed]) {
      tester.binding.handleAppLifecycleStateChanged(next);
    }
    await settle(tester);
    await close(tester);
  });

  testWidgets('a player taken back resumes where it was', (tester) async {
    await open(tester, [_item(0)], play: true);
    await state(tester, playing: true, position: 4000, volume: 0);
    await send(tester, {'released': 'memory'});
    expect(find.byType(Texture), findsNothing);
    expect(methods().where((m) => m == 'create'), hasLength(1));
    await tester.tap(find.byTooltip('播放'));
    await settle(tester);
    expect(methods().where((m) => m == 'create'), hasLength(2));
    expect(arguments('create')['position'], 4000);
    expect(arguments('create')['muted'], isTrue);
    expect(arguments('create')['load'], isTrue);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 5));
  });

  testWidgets('a stream that cannot start falls back to the download', (
    tester,
  ) async {
    await open(tester, [_item(0)], play: true);
    await send(tester, {'error': 'range'});
    expect(downloads, hasLength(1));
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 5));
  });

  testWidgets('a video nobody asked for is never downloaded whole', (
    tester,
  ) async {
    await open(tester, [_item(0)]);
    await send(tester, {'error': 'range'});
    expect(downloads, isEmpty);
    await tester.tap(find.byTooltip('播放'));
    await settle(tester);
    expect(downloads, hasLength(1));
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 5));
  });

  testWidgets('a stream that breaks midway can be retried from there', (
    tester,
  ) async {
    await open(tester, [_item(0)], play: true);
    await state(tester, playing: true, position: 5000);
    await send(tester, {'error': 'io'});
    expect(tester.takeException(), isNull);
    expect(downloads, isEmpty);
    await tester.tap(find.text('重试'));
    await settle(tester);
    expect(arguments('create')['position'], 5000);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 5));
  });

  testWidgets('a live clip is read ahead, then plays on a press', (
    tester,
  ) async {
    await open(tester, [_item(0, type: 'live')]);
    await tester.pump(const Duration(seconds: 1));
    expect(arguments('create')['load'], isFalse);
    expect(arguments('create')['muted'], isTrue);
    await state(tester, volume: 0);
    expect(methods(), isNot(contains('play')));
    final finger = await tester.startGesture(
      tester.getCenter(find.byType(PageView)),
    );
    await tester.pump(const Duration(milliseconds: 700));
    await settle(tester);
    expect(methods(), containsAllInOrder(['loop', 'volume', 'play']));
    expect(find.byType(Texture), findsOneWidget);
    await finger.up();
    await settle(tester);
    expect(methods(), contains('release'));
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 5));
  });

  testWidgets('a live clip on mobile data asks on the press and then waits', (
    tester,
  ) async {
    metered = '101';
    await open(tester, [_item(0, type: 'live')]);
    await tester.pump(const Duration(seconds: 1));
    await hold(tester, 'idle', idleMetered: true);
    expect(find.text('使用移动数据播放？'), findsNothing);
    expect(methods().last, 'release');
    final finger = await tester.startGesture(
      tester.getCenter(find.byType(PageView)),
    );
    await tester.pump(const Duration(milliseconds: 700));
    await settle(tester);
    expect(arguments('create')['load'], isTrue);
    await hold(tester, 'metered', total: 3 * _mb);
    expect(find.text('视频大小 3.0 MB，加载会消耗流量'), findsOneWidget);
    await finger.up();
    await settle(tester);
    await tester.tap(find.text('仅本次播放'));
    await settle(tester);
    expect(arguments('load')['approved'], '101');
    expect(find.text('再次长按播放'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 5));
  });

  test('a site that needs cookies is not streamed', () async {
    const url = 'https://v16-webapp.tiktok.com/a.mp4';
    await expectLater(
      previewStreamRequest(
        url,
        'tiktok',
        MediaItem(type: 'video', url: url),
      ),
      throwsA(
        isA<PreviewStreamUnavailable>().having(
          (e) => e.needsCookie,
          'needsCookie',
          isTrue,
        ),
      ),
    );
  });

  test('an undeclared host is refused before the native player', () async {
    const url = 'https://evil.example/a.mp4';
    await expectLater(
      previewStreamRequest(url, 'x', MediaItem(type: 'video', url: url)),
      throwsA(isA<MediaPolicyException>()),
    );
  });

  test('the cache key holds no part of the address', () {
    final item = MediaItem(type: 'video', url: 'https://a.example/v.mp4?sig=1')
      ..cachePostId = 'p'
      ..cacheItemIndex = 2;
    expect(previewStreamKey('x', item), 'x|p|2');
    expect(previewStreamKey('x', MediaItem(type: 'video', url: 'u')), '');
  });

  test('streaming never touches the Drive player', () {
    for (final path in [
      'android/app/src/main/kotlin/com/james/easysave/playback/PreviewDataSource.kt',
      'android/app/src/main/kotlin/com/james/easysave/playback/PreviewPlaybackChannel.kt',
      'lib/services/preview_stream.dart',
    ]) {
      final source = File(path).readAsStringSync();
      for (final name in ['DriveAuth', 'DriveToken', 'DriveStream', 'DriveApi']) {
        expect(source, isNot(contains(name)), reason: path);
      }
    }
  });
}
