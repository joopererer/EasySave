import 'package:easysave/widgets/cloud_video.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('a fresh live hold rechecks cache after a failed cached session', (
    tester,
  ) async {
    const methods = MethodChannel('easysave/playback');
    const events = MethodChannel('easysave/playback/events');
    final messenger = tester.binding.defaultBinaryMessenger;
    final probes = <bool>[];
    final creates = <MethodCall>[];
    messenger.setMockMethodCallHandler(events, (_) async => null);
    messenger.setMockMethodCallHandler(methods, (call) async {
      if (call.method == 'wifi') {
        final forced = call.arguments['forceConfirm'] == true;
        probes.add(forced);
        return forced ? 'cellular' : 'cached';
      }
      if (call.method == 'create') {
        creates.add(call);
        return 42;
      }
      return null;
    });
    await tester.pumpWidget(
      const MaterialApp(
        home: CloudVideo(
          asset: 'x:p#1:live_video',
          file: 'movie',
          liveCover: SizedBox.expand(),
        ),
      ),
    );
    Future<TestGesture> hold() async {
      final gesture = await tester.startGesture(
        tester.getCenter(find.byType(CloudVideo)),
      );
      await tester.pump(const Duration(milliseconds: 600));
      await tester.pump();
      return gesture;
    }

    final first = await hold();
    await messenger.handlePlatformMessage(
      events.name,
      const StandardMethodCodec().encodeSuccessEnvelope({
        'session': creates.single.arguments['session'],
        'restart': true,
        'forceConfirm': true,
      }),
      null,
    );
    await tester.pump();
    await first.up();
    await tester.pump();
    final second = await hold();
    expect(probes, [false, false]);
    expect(creates, hasLength(2));
    expect(creates.last.arguments['accepted'], false);
    expect(find.text('使用移动数据播放？'), findsNothing);
    await second.up();
    await tester.pumpWidget(const SizedBox());
  });
}
