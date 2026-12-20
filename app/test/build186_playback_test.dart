import 'package:easysave/widgets/cloud_video.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const methods = MethodChannel('easysave/playback');
  const events = MethodChannel('easysave/playback/events');
  const message = '播放中断，请重试';
  late int session;

  Future<void> start(WidgetTester tester) async {
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(events, (_) async => null);
    messenger.setMockMethodCallHandler(methods, (call) async {
      if (call.method == 'wifi') return true;
      if (call.method == 'create') {
        session = call.arguments['session'] as int;
        return 12;
      }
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
  }

  Future<void> send(WidgetTester tester, Map<String, Object> event) async {
    await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
      events.name,
      const StandardMethodCodec().encodeSuccessEnvelope({
        'session': session,
        ...event,
      }),
      null,
    );
    await tester.pump();
  }

  for (final event in [
    {'released': true, 'reason': 'memory'},
    {'released': true},
    {'error': 'decoder'},
    {'error': 'wifi'},
  ]) {
    testWidgets('unexpected interruption shows one bottom hint $event', (
      tester,
    ) async {
      await start(tester);
      await send(tester, event);
      await tester.pumpAndSettle();
      expect(find.text(message), findsOneWidget);
      expect(find.byTooltip('播放云端视频'), findsOneWidget);
      expect(
        tester.widget<SnackBar>(find.byType(SnackBar)).behavior,
        SnackBarBehavior.fixed,
      );
      await tester.pump(const Duration(seconds: 3));
      await tester.pumpAndSettle();
      expect(find.text(message), findsNothing);
    });
  }

  testWidgets('background release reports once when the viewer resumes', (
    tester,
  ) async {
    await start(tester);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump();
    await send(tester, {'released': true, 'reason': 'memory'});
    await tester.pump(const Duration(seconds: 4));
    expect(find.text(message), findsNothing);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(find.text(message), findsOneWidget);
    await tester.pump(const Duration(seconds: 3));
    await tester.pumpAndSettle();
    expect(find.text(message), findsNothing);
  });

  testWidgets('normal end and leaving the page are silent', (tester) async {
    await start(tester);
    await send(tester, {
      'ended': true,
      'playing': false,
      'first': true,
      'ratio': 1.5,
    });
    expect(find.text(message), findsNothing);
    await tester.pumpWidget(const MaterialApp(home: Scaffold()));
    await tester.pump();
    expect(find.text(message), findsNothing);
  });
}
