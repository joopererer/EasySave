import 'package:easysave/widgets/cloud_video.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const commands = MethodChannel('easysave/playback');
  const events = MethodChannel('easysave/playback/events');
  final calls = <MethodCall>[];
  Iterable<String> names() => calls.map((c) => c.method);

  Future<void> start(WidgetTester tester) async {
    calls.clear();
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(commands, (call) async {
      calls.add(call);
      if (call.method == 'wifi') return true;
      if (call.method == 'create') return 42;
      return null;
    });
    messenger.setMockMethodCallHandler(events, (_) async => null);
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: CloudVideo(asset: 'x:p#1:main', file: 'mock'),
        ),
      ),
    );
    await tester.tap(find.byTooltip('播放云端视频'));
    await tester.pump();
    await messenger.handlePlatformMessage(
      events.name,
      const StandardMethodCodec().encodeSuccessEnvelope({
        'session': calls.last.arguments['session'],
        'playing': true,
        'first': true,
        'position': 25000,
        'duration': 100000,
        'buffered': 35000,
        'seekable': true,
        'ratio': 1.6,
      }),
      null,
    );
    await tester.pump();
  }

  testWidgets('drag previews locally, sends one seek, mute toggles', (
    tester,
  ) async {
    await start(tester);
    final rect = tester.getRect(
      find.byKey(const Key('gallery-video-progress')),
    );
    final drag = await tester.startGesture(rect.center);
    await drag.moveBy(const Offset(30, 0));
    await drag.moveTo(Offset(rect.left + rect.width * .8, rect.center.dy));
    await tester.pump();
    expect(names(), isNot(contains('seek')));
    await drag.up();
    await tester.pump();
    final seek = calls.singleWhere((c) => c.method == 'seek');
    expect(seek.arguments['position'], closeTo(80000, 50));
    await tester.tap(find.byTooltip('静音'));
    await tester.pump();
    expect(calls.last.method, 'mute');
    expect(calls.last.arguments['muted'], true);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'inactive and paused preserve position and require explicit play',
    (tester) async {
      await start(tester);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pump(const Duration(minutes: 4));
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      expect(names(), ['wifi', 'create', 'pause']);
      expect(find.byType(Texture), findsOneWidget);
      expect(
        tester
            .widgetList<LinearProgressIndicator>(
              find.byType(LinearProgressIndicator),
            )
            .last
            .value,
        .25,
      );
      await tester.tap(find.byTooltip('继续播放'));
      await tester.pump();
      expect(names(), ['wifi', 'create', 'pause', 'play']);
      await tester.pumpWidget(const SizedBox());
      expect(calls.last.method, 'release');
    },
  );

  testWidgets(
    'five minutes in background releases once, new click creates again',
    (tester) async {
      await start(tester);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pump(const Duration(minutes: 5));
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      expect(names(), ['wifi', 'create', 'pause', 'release']);
      expect(find.byType(Texture), findsNothing);
      await tester.tap(find.byTooltip('播放云端视频'));
      await tester.pump();
      expect(names(), ['wifi', 'create', 'pause', 'release', 'wifi', 'create']);
      await tester.pumpWidget(const SizedBox());
    },
  );
}
