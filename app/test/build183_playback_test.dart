import 'package:easysave/widgets/cloud_video.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const methods = MethodChannel('easysave/playback');
  const events = MethodChannel('easysave/playback/events');
  final calls = <MethodCall>[];
  Object network = 'cellular';

  Future<void> start(WidgetTester tester, Object route) async {
    network = route;
    calls.clear();
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(events, (_) async => null);
    messenger.setMockMethodCallHandler(methods, (call) async {
      calls.add(call);
      if (call.method == 'wifi') return network;
      if (call.method == 'create') return 42;
      return null;
    });
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: CloudVideo(asset: 'x:p#1:main', file: 'mock'),
        ),
      ),
    );
    await tester.tap(find.byTooltip('播放云端视频'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
  }

  Future<void> restart(WidgetTester tester, {bool force = false}) async {
    final session = calls.last.arguments['session'];
    await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
      events.name,
      const StandardMethodCodec().encodeSuccessEnvelope({
        'session': session,
        'restart': true,
        'position': 73000,
        'muted': true,
        'forceConfirm': force,
      }),
      null,
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
  }

  testWidgets('cancel cellular before creating a player', (tester) async {
    await start(tester, 'cellular');
    expect(find.text('使用移动数据播放？'), findsOneWidget);
    expect(find.text('播放和拖动进度会消耗流量'), findsOneWidget);
    expect(calls.single.method, 'wifi');
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(calls.map((c) => c.method), ['wifi', 'release']);
    await tester.tap(find.byTooltip('播放云端视频'));
    await tester.pump();
    expect(find.text('仅本次播放'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
  });

  testWidgets('handoff requires consent and restores position and volume', (
    tester,
  ) async {
    await start(tester, true);
    final old = calls.last.arguments['session'];
    network = 'cellular';
    await restart(tester);
    expect(calls.map((c) => c.method), ['wifi', 'create', 'release', 'wifi']);
    await tester.tap(find.text('仅本次播放'));
    await tester.pump();
    expect(calls.last.method, 'create');
    expect(calls.last.arguments['session'], isNot(old));
    expect(calls.last.arguments['position'], 73000);
    expect(calls.last.arguments['muted'], true);
    expect(calls.last.arguments['accepted'], true);
    await tester.pump(const Duration(milliseconds: 400));
    await restart(tester);
    expect(find.text('使用移动数据播放？'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
  });

  testWidgets(
    'complete cache grants no media permission, gap requires confirmation',
    (tester) async {
      await start(tester, 'cached');
      expect(find.text('使用移动数据播放？'), findsNothing);
      expect(calls.last.method, 'create');
      expect(calls.last.arguments['accepted'], false);
      network = 'cellular';
      await restart(tester, force: true);
      expect(calls.last.arguments['forceConfirm'], true);
      expect(find.text('仅本次播放'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
    },
  );

  testWidgets('background dismisses a pending prompt without playback', (
    tester,
  ) async {
    await start(tester, 'cellular');
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(find.text('使用移动数据播放？'), findsNothing);
    expect(calls.map((c) => c.method), ['wifi', 'release']);
  });
}
