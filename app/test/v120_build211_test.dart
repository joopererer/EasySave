// v1.20 (build 211): the manual Drive check has a visible label, and the slow
// raster record counts only the filters that are being applied.

import 'dart:ui' as ui;

import 'package:easysave/pages/cloud_backup_page.dart';
import 'package:easysave/widgets/raster_scene.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  testWidgets('the manual Drive check is labelled and forces a check', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(412, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    SharedPreferences.setMockInitialValues({'drive_post_backfill_done': true});
    const drive = MethodChannel('easysave/drive');
    final checks = <Object?>[];
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(drive, (call) async {
      if (call.method != 'reconcile') return null;
      checks.add((call.arguments as Map)['force']);
      return {'mode': 'skipped', 'checked': 3, 'missing': 0, 'requeued': 0};
    });
    addTearDown(() => messenger.setMockMethodCallHandler(drive, null));

    await tester.pumpWidget(const MaterialApp(home: CloudBackupPage()));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('立即检查'), findsOneWidget);
    expect(find.byTooltip('立即检查云端'), findsOneWidget);
    expect(tester.takeException(), isNull);

    checks.clear();
    await tester.tap(find.byKey(const Key('cloud_reconcile_now_button')));
    await tester.pump();
    expect(checks, [true]);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 6));
  });

  testWidgets('only filters that are applied are counted', (tester) async {
    Future<String> scene({required bool enabled}) async {
      final blur = ui.ImageFilter.blur(sigmaX: 1, sigmaY: 1);
      await tester.pumpWidget(
        MaterialApp(
          home: BackdropFilter(
            filter: blur,
            enabled: enabled,
            child: ImageFiltered(
              imageFilter: blur,
              enabled: enabled,
              child: ListView(children: const [Text('row')]),
            ),
          ),
        ),
      );
      return describeRasterScene();
    }

    expect(
      await scene(enabled: false),
      contains('backdrop_filter=0 image_filter=0'),
    );
    expect(
      await scene(enabled: true),
      contains('backdrop_filter=1 image_filter=1'),
    );
  });
}
