import 'dart:io';
import 'dart:ui' as ui;

import 'package:easysave/services/history_db.dart';
import 'package:easysave/theme/app_theme.dart';
import 'package:easysave/widgets/gallery_browser.dart';
import 'package:easysave/widgets/gallery_video_controls.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:video_player/video_player.dart';

const _frame = Key('viewer-frame');
const _methods = MethodChannel('easysave/playback');
const _events = MethodChannel('easysave/playback/events');
const _density = 440 / 160;
final _output = Platform.environment['EASYSAVE_181_SHOTS'];

// Use the normal local VideoPlayer branch, without depending on Android codecs.
class _TestMovie extends VideoPlayerController {
  _TestMovie()
    : super.file(
        File('../spec/fixtures/provenance_golden/live_1_video/input.mp4'),
      );

  @override
  Future<void> initialize() async {
    value = VideoPlayerValue(
      isInitialized: true,
      duration: const Duration(seconds: 3),
      position: const Duration(seconds: 1),
      size: const Size(320, 240),
      buffered: [DurationRange(Duration.zero, const Duration(seconds: 2))],
    );
  }

  @override
  Future<void> pause() async => value = value.copyWith(isPlaying: false);
  @override
  Future<void> play() async => value = value.copyWith(isPlaying: true);

  @override
  Future<void> seekTo(Duration position) async =>
      value = value.copyWith(position: position);

  @override
  Future<void> setVolume(double volume) async =>
      value = value.copyWith(volume: volume);
}

Future<void> _capture(WidgetTester tester, String name) async {
  if (_output == null) return;
  // The headless compositor has no native video textures. Supply the decoded
  // test frame only in the video surface, then restore it before pointer tests.
  final surface = tester.renderObject<RenderAspectRatio>(
    find
        .descendant(
          of: find.byType(GalleryVideoControls),
          matching: find.byType(AspectRatio),
        )
        .first,
  );
  final original = surface.child;
  final image = await tester.runAsync(() async {
    final bytes = await File('$_output/frame.png').readAsBytes();
    final codec = await ui.instantiateImageCodec(bytes);
    final frame = await codec.getNextFrame();
    codec.dispose();
    return frame.image;
  });
  final replacement = RenderImage(image: image, fit: BoxFit.contain);
  try {
    surface.child = replacement;
    await tester.pump();
    final boundary = tester.renderObject<RenderRepaintBoundary>(
      find.byKey(_frame),
    );
    await tester.runAsync(() async {
      final shot = await boundary.toImage(pixelRatio: _density);
      final png = await shot.toByteData(format: ui.ImageByteFormat.png);
      await File(
        '$_output/${Platform.environment['EASYSAVE_181_PHASE']}-$name.png',
      ).writeAsBytes(png!.buffer.asUint8List());
      shot.dispose();
    });
  } finally {
    surface.child = original;
    replacement.dispose();
    await tester.pump();
  }
}

void main() {
  final calls = <MethodCall>[];
  late int session;
  final original = galleryNetworkPreview;
  setUp(() {
    calls.clear();
    galleryNetworkPreview = (url, platform, {item}) async => _TestMovie();
    GalleryBrowserPage.remoteSizeFetcherForTesting = (_) async => 18344;
  });
  tearDown(() {
    galleryNetworkPreview = original;
    GalleryBrowserPage.remoteSizeFetcherForTesting = null;
  });

  Future<void> open(
    WidgetTester tester, {
    required bool cloud,
    required int count,
  }) async {
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_methods, (call) async {
      calls.add(call);
      if (call.method == 'wifi') return true;
      if (call.method == 'create') {
        session = call.arguments['session'] as int;
        return 12;
      }
      return null;
    });
    messenger.setMockMethodCallHandler(_events, (_) async => null);
    tester.view.physicalSize = const Size(1080, 2400);
    tester.view.devicePixelRatio = _density;
    tester.view.padding = const FakeViewPadding(top: 69, bottom: 130);
    tester.view.viewPadding = tester.view.padding;
    addTearDown(tester.view.reset);
    var theme = buildLightTheme();
    if (_output != null) {
      await tester.runAsync(() async {
        for (final (name, path) in [
          ('Screenshot', 'build/v117-screenshot-font.ttf'),
          (
            'MaterialIcons',
            'build/unit_test_assets/fonts/MaterialIcons-Regular.otf',
          ),
        ]) {
          await (FontLoader(name)
                ..addFont(File(path).readAsBytes().then(ByteData.sublistView)))
              .load();
        }
      });
      theme = theme.copyWith(
        textTheme: theme.textTheme.apply(fontFamily: 'Screenshot'),
      );
    }
    await tester.pumpWidget(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: theme,
        builder: (_, child) => RepaintBoundary(key: _frame, child: child),
        home: GalleryBrowserPage(
          authorName: '视频测试',
          title: '测试素材',
          platform: 'xhs',
          postUrl: '',
          onRecoverItem: (_) async => FileStatus.cloudOnly,
          items: List.generate(
            count,
            (i) => GalleryBrowserItem(
              index: i,
              itemIndex: i + 1,
              type: 'video',
              isImage: false,
              width: 320,
              height: 240,
              sizeBytes: 18344,
              filename: 'test.mp4',
              url: cloud ? '' : 'https://example.invalid/test.mp4',
              status: cloud ? FileStatus.cloudOnly : FileStatus.found,
              cloudAssetId: cloud ? 'xhs:test#${i + 1}:main' : null,
              cloudDriveFileId: cloud ? 'file$i' : null,
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 5));
    await tester.pump();
    if (!cloud) {
      await tester.tap(find.byTooltip('继续播放').first);
    } else {
      await tester.tap(find.byTooltip('播放云端视频'));
      await tester.pump();
      await messenger.handlePlatformMessage(
        _events.name,
        const StandardMethodCodec().encodeSuccessEnvelope({
          'session': session,
          'first': true,
          'playing': true,
          'seekable': true,
          'position': 1000,
          'duration': 3000,
          'buffered': 2000,
          'ratio': 4 / 3,
        }),
        null,
      );
    }
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
  }

  for (final cloud in [true, false]) {
    for (final count in [1, 2]) {
      final name = cloud ? 'cloud' : 'local';
      testWidgets('$name video in full gallery with $count items', (
        tester,
      ) async {
        await open(tester, cloud: cloud, count: count);
        final pause = find.byTooltip('暂停').first;
        final progress = find.byKey(const Key('gallery-video-progress')).first;
        final volume = find.byTooltip('静音').first;
        final info = find.byKey(const Key('browser_info_toggle'));
        final badge = find.byKey(const Key('cloud_only_collapsed_icon'));
        expect(info, findsOneWidget);
        if (cloud) expect(badge, findsOneWidget);
        await _capture(tester, '$name-$count');
        expect(pause.hitTestable(), findsOneWidget);
        await tester.tap(pause);
        await tester.pump();
        final rect = tester.getRect(progress);
        final drag = await tester.startGesture(rect.center);
        await drag.moveBy(const Offset(24, 0));
        await drag.moveTo(Offset(rect.left + rect.width * .8, rect.center.dy));
        await drag.up();
        await tester.pump();
        if (cloud) {
          expect(calls.map((c) => c.method), [
            'wifi',
            'create',
            'pause',
            'seek',
          ]);
          expect(calls[2].arguments['reason'], 'user');
          expect(calls[3].arguments['position'], closeTo(2400, 3));
        }
        expect(tester.getRect(volume).overlaps(tester.getRect(info)), isFalse);
        if (cloud) {
          expect(
            tester.getRect(volume).overlaps(tester.getRect(badge)),
            isFalse,
          );
        }
        await tester.tap(volume);
        await tester.pump();
        if (cloud) {
          expect(calls.last.method, 'mute');
          await tester.tap(badge);
          await tester.pump();
          expect(
            find.byKey(const Key('cloud_only_download_pill')),
            findsOneWidget,
          );
        } else {
          expect(find.byIcon(Icons.volume_off), findsOneWidget);
        }
        await tester.tap(info);
        await tester.pump();
        expect(find.byKey(const Key('browser_info_strip')), findsOneWidget);
        expect(progress.hitTestable(), findsOneWidget);
        expect(
          find.byTooltip(cloud ? '静音' : '取消静音').hitTestable(),
          findsOneWidget,
        );
        await tester.pumpWidget(const SizedBox());
      });
    }
  }

  testWidgets('losing Wi-Fi stops playback and leaves an explicit retry', (
    tester,
  ) async {
    await open(tester, cloud: true, count: 1);
    await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
      _events.name,
      const StandardMethodCodec().encodeSuccessEnvelope({
        'session': session,
        'error': 'wifi',
      }),
      null,
    );
    await tester.pumpAndSettle();
    expect(find.text('请连接 Wi-Fi 后播放'), findsOneWidget);
    expect(find.byTooltip('播放云端视频'), findsOneWidget);
    await tester.pump(const Duration(seconds: 3));
    await tester.pumpAndSettle();
    expect(find.text('请连接 Wi-Fi 后播放'), findsNothing);
    expect(calls.map((c) => c.method), ['wifi', 'create', 'release']);
    await tester.tap(find.byTooltip('播放云端视频'));
    await tester.pump();
    expect(calls.map((c) => c.method), [
      'wifi',
      'create',
      'release',
      'wifi',
      'create',
    ]);
    await tester.pumpWidget(const SizedBox());
  });
}
