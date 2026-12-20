import 'dart:async';
import 'package:easysave/services/drive_upload_service.dart';
import 'package:easysave/services/history_db.dart';
import 'package:easysave/widgets/gallery_browser.dart';
import 'package:easysave/widgets/gallery_video_controls.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const methods = MethodChannel('easysave/playback');
  const events = MethodChannel('easysave/playback/events');
  final calls = <MethodCall>[];
  late int session;
  Future<void> open(
    WidgetTester tester,
    Object network, {
    Completer<int>? creating,
    bool ambiguous = false,
  }) async {
    calls.clear();
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(events, (_) async => null);
    messenger.setMockMethodCallHandler(methods, (call) async {
      calls.add(call);
      if (call.method == 'wifi') return network;
      if (call.method == 'create') {
        session = call.arguments['session'] as int;
        return creating == null ? 42 : await creating.future;
      }
      return null;
    });
    await tester.pumpWidget(
      MaterialApp(
        home: GalleryBrowserPage(
          authorName: 'a',
          title: 't',
          platform: 'xhs',
          postUrl: '',
          loadDriveOriginalOverride:
              ({
                required String assetId,
                required String driveFileId,
                bool allowMobile = false,
              }) async => const DriveOriginalResult(status: 'failed'),
          items: [
            GalleryBrowserItem(
              index: 0,
              itemIndex: 1,
              type: 'live',
              url: '',
              status: FileStatus.cloudOnly,
              cloudAssetId: 'xhs:p#1:main',
              cloudDriveFileId: 'photo',
              cloudMotionAsset: 'xhs:p#1:live_video',
              cloudMotionFile: 'movie',
              ambiguousMotion: ambiguous,
            ),
          ],
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 2));
    expect(find.text('长按播放实况'), findsOneWidget);
    expect(calls, isEmpty);
  }

  Future<TestGesture> hold(WidgetTester tester) async {
    final gesture = await tester.startGesture(
      tester.getCenter(find.byType(PageView)),
    );
    await tester.pump(const Duration(milliseconds: 600));
    await tester.pump();
    return gesture;
  }

  Future<void> frame(WidgetTester tester) async {
    await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
      events.name,
      const StandardMethodCodec().encodeSuccessEnvelope({
        'session': session,
        'first': true,
        'ratio': 1.5,
        'playing': true,
      }),
      null,
    );
    await tester.pump();
  }

  for (final route in [true, 'cached']) {
    testWidgets('live hold uses muted motion only, release stops ($route)', (
      tester,
    ) async {
      await open(tester, route);
      final gesture = await hold(tester);
      expect(calls.map((c) => c.method), ['wifi', 'create']);
      expect(calls.last.arguments['asset'], 'xhs:p#1:live_video');
      expect(calls.last.arguments['file'], 'movie');
      expect(calls.last.arguments['muted'], true);
      expect(calls.last.arguments['accepted'], false);
      expect(find.byType(CircularProgressIndicator), findsWidgets);
      await frame(tester);
      expect(find.byType(Texture), findsOneWidget);
      await gesture.up();
      await tester.pump();
      expect(calls.last.method, 'release');
      expect(find.byType(Texture), findsNothing);
      await tester.pumpWidget(const SizedBox());
    });
  }

  testWidgets('early lift drops a late live texture', (tester) async {
    final creating = Completer<int>();
    await open(tester, true, creating: creating);
    final gesture = await hold(tester);
    await gesture.up();
    await tester.pump();
    expect(calls.last.method, 'release');
    creating.complete(9);
    await tester.pump();
    expect(find.byType(Texture), findsNothing);
    expect(calls.last.arguments['reason'], 'late');
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'cellular acceptance arms only the next hold, moving away cancels',
    (tester) async {
      await open(tester, 'cellular');
      await (await hold(tester)).up();
      await tester.pumpAndSettle();
      await tester.tap(find.text('仅本次播放'));
      await tester.pumpAndSettle();
      expect(find.text('再次长按播放'), findsOneWidget);
      expect(calls.single.method, 'wifi');
      final gesture = await hold(tester);
      expect(calls.last.method, 'create');
      expect(calls.last.arguments['accepted'], true);
      await gesture.moveBy(const Offset(80, 0));
      await tester.pump();
      expect(calls.last.method, 'release');
      await gesture.up();
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('unused live permission expires without a media request', (
    tester,
  ) async {
    await open(tester, 'cellular');
    await (await hold(tester)).up();
    await tester.pumpAndSettle();
    await tester.tap(find.text('仅本次播放'));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 16));
    await tester.pump();
    expect(calls.map((c) => c.method), ['wifi', 'release']);
    await (await hold(tester)).up();
    await tester.pumpAndSettle();
    expect(find.text('使用移动数据播放？'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(calls.where((c) => c.method == 'create'), isEmpty);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('ambiguous group never probes or plays', (tester) async {
    await open(tester, true, ambiguous: true);
    await (await hold(tester)).up();
    await tester.pump();
    expect(find.text('暂时无法匹配实况视频'), findsOneWidget);
    expect(calls, isEmpty);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('time follows drag before seek is committed', (tester) async {
    Duration? seek;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: GalleryVideoControls(
            ready: true,
            playing: true,
            muted: false,
            position: const Duration(seconds: 754),
            duration: const Duration(seconds: 1145),
            buffered: Duration.zero,
            onPause: () {},
            onPlay: () {},
            onMute: () {},
            onSeek: (d) => seek = d,
            child: const SizedBox.expand(),
          ),
        ),
      ),
    );
    expect(find.text('12:34 / 19:05'), findsOneWidget);
    final rect = tester.getRect(
      find.byKey(const Key('gallery-video-progress')),
    );
    final drag = await tester.startGesture(rect.centerLeft);
    await drag.moveBy(const Offset(32, 0));
    await drag.moveTo(rect.center);
    await tester.pump();
    expect(find.text('9:32 / 19:05'), findsOneWidget);
    expect(seek, isNull);
    await drag.up();
    expect(seek, const Duration(milliseconds: 572500));
    await tester.pumpWidget(const SizedBox());
  });
}
