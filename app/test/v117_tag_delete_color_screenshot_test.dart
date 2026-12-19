@Tags(['screenshots'])
library;

import 'dart:io';
import 'dart:ui' as ui;

import 'package:easysave/pages/tag_management_page.dart';
import 'package:easysave/services/history_db.dart';
import 'package:easysave/theme/app_theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'support/pump_until_ui.dart';

void main() {
  final output = Platform.environment['EASYSAVE_SCREENSHOT_DIR']?.trim();
  final font = Platform.environment['EASYSAVE_SCREENSHOT_FONT']?.trim();
  final icons = File('build/unit_test_assets/fonts/MaterialIcons-Regular.otf');
  if (output == null ||
      output.isEmpty ||
      font == null ||
      !File(font).existsSync() ||
      !icons.existsSync()) {
    test(
      'tag deletion screenshots',
      () {},
      skip:
          'Set EASYSAVE_SCREENSHOT_DIR and EASYSAVE_SCREENSHOT_FONT and provide Material Icons.',
    );
    return;
  }
  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    for (final (name, file) in [
      ('Screenshot', File(font)),
      ('MaterialIcons', icons),
    ]) {
      await (FontLoader(
        name,
      )..addFont(file.readAsBytes().then(ByteData.sublistView))).load();
    }
  });
  for (final mode in ['dark', 'light']) {
    testWidgets('tag deletion uses the action color in $mode', (tester) async {
      await tester.binding.setSurfaceSize(const Size(390, 844));
      HistoryDb.resetInstanceForTesting();
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.binding.setSurfaceSize(null);
        HistoryDb.resetInstanceForTesting();
      });
      final db = await tester.runAsync(() async {
        final history = await HistoryDb.instance(dbPath: ':memory:');
        if ((await history.readTagCatalog()).tags.isEmpty) {
          await history.createHistoryTag('旅行灵感');
        }
        return history;
      });
      final theme = mode == 'dark' ? buildDarkTheme() : buildLightTheme();
      const frame = ValueKey('tag-colors');
      await tester.pumpWidget(
        MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: theme.copyWith(
            textTheme: theme.textTheme.apply(fontFamily: 'Screenshot'),
          ),
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(
              context,
            ).copyWith(textScaler: TextScaler.noScaling),
            child: RepaintBoundary(key: frame, child: child),
          ),
          home: TagManagementPage(database: db!),
        ),
      );
      await pumpUntilUi(
        tester,
        description: 'delete action rendered',
        ready: () => find.text('删除').evaluate().isNotEmpty,
      );
      await tester.pumpAndSettle();
      final action = find.text('删除').first;
      expect(
        DefaultTextStyle.of(tester.element(action)).style.color,
        const Color(0xFFEA3B48),
      );
      final boundary = tester.renderObject<RenderRepaintBoundary>(
        find.byKey(frame),
      );
      final rect = tester.getRect(action);
      await tester.runAsync(() async {
        final image = await boundary.toImage();
        try {
          final png = await image.toByteData(format: ui.ImageByteFormat.png);
          final file = File.fromUri(
            Directory(output).uri.resolve('tag_delete_$mode.png'),
          );
          await file.create(recursive: true);
          await file.writeAsBytes(png!.buffer.asUint8List());
          final rgba = await image.toByteData();
          var pixels = 0;
          for (var y = rect.top.floor(); y < rect.bottom; y++) {
            for (var x = rect.left.floor(); x < rect.right; x++) {
              if (rgba!.getUint32((y * image.width + x) * 4) == 0xEA3B48FF) {
                pixels++;
              }
            }
          }
          expect(pixels, greaterThan(0));
        } finally {
          image.dispose();
        }
      });
      expect(tester.takeException(), isNull);
    });
  }
}
