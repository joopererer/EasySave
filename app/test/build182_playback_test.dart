import 'package:easysave/widgets/cloud_video.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  for (final state in [AppLifecycleState.paused, AppLifecycleState.hidden]) {
    testWidgets('inactive keeps playing until $state', (tester) async {
      const methods = MethodChannel('easysave/playback');
      const events = MethodChannel('easysave/playback/events');
      final calls = <String>[];
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(events, (_) async => null);
      messenger.setMockMethodCallHandler(methods, (call) async {
        calls.add(call.method);
        if (call.method == 'wifi') return true;
        if (call.method == 'create') return 42;
        return null;
      });
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(body: CloudVideo(asset: 'x:p#1:main', file: 'mock')),
        ),
      );
      await tester.tap(find.byTooltip('播放云端视频'));
      await tester.pump();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pump(const Duration(minutes: 6));
      expect(calls, ['wifi', 'create']);
      tester.binding.handleAppLifecycleStateChanged(state);
      await tester.pump();
      expect(calls, ['wifi', 'create', 'pause']);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      expect(calls, ['wifi', 'create', 'pause']);
      await tester.pumpWidget(const SizedBox());
      expect(calls.last, 'release');
    });
  }
}
