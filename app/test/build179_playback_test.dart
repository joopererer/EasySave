import 'package:easysave/widgets/cloud_video.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const methods = MethodChannel('easysave/playback');
  const events = MethodChannel('easysave/playback/events');
  final calls = <String>[];
  late int session;
  var wifi = true;

  Future<void> start(WidgetTester tester) async {
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(methods, (call) async {
      calls.add(call.method);
      if (call.method == 'wifi') return wifi;
      if (call.method == 'create') {
        session = call.arguments['session'] as int;
        return 12;
      }
      return null;
    });
    messenger.setMockMethodCallHandler(events, (call) async => null);
    calls.clear();
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: CloudVideo(asset: 'x:p#1:main', file: 'mock'),
        ),
      ),
    );
    expect(calls, isEmpty);
    await tester.tap(find.byTooltip('播放云端视频'));
    await tester.pump();
  }

  testWidgets('metered network blocks before create', (tester) async {
    wifi = false;
    await start(tester);
    expect(calls, ['wifi']);
    expect(find.text('请连接 Wi-Fi 后播放（下个版本支持移动数据确认）'), findsOneWidget);
  });

  testWidgets('Wi-Fi shows texture and progress, pauses and releases on exit', (
    tester,
  ) async {
    wifi = true;
    await start(tester);
    expect(calls, ['wifi', 'create']);
    await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
      events.name,
      const StandardMethodCodec().encodeSuccessEnvelope({
        'session': session,
        'first': true,
        'ratio': 1.5,
        'playing': true,
        'duration': 61000,
        'position': 2000,
      }),
      null,
    );
    await tester.pump();
    expect(find.byType(Texture), findsOneWidget);
    expect(find.text('0:02 / 1:01'), findsOneWidget);
    await tester.tap(find.byTooltip('暂停'));
    await tester.pumpWidget(const SizedBox());
    expect(calls, ['wifi', 'create', 'pause', 'release']);
  });

  testWidgets('background cancels a pending first frame', (tester) async {
    wifi = true;
    await start(tester);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(calls, ['wifi', 'create', 'release']);
    expect(find.byTooltip('播放云端视频'), findsOneWidget);
  });
}
