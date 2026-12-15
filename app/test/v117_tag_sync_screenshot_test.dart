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
      'tag sync screenshots',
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
  const channel = MethodChannel('easysave/drive');
  for (final (mode, counts, title, color) in [
    ('synced', <String, int>{}, '标签已全部同步到 Google Drive', 0xff2ec4b6),
    ('pending', {'pending': 2}, '2 个帖子的标签待同步', 0xff5aa9f0),
    ('active', {'active': 1}, '正在同步 1 个帖子…', 0xff5aa9f0),
    ('waiting', {'waiting': 3}, '3 个帖子的标签等待备份', 0xff5aa9f0),
    ('wifi', {'pending': 2}, '2 个帖子的标签待同步', 0xff5aa9f0),
    ('disabled', {'pending': 2, 'disabled': 1}, '2 个帖子的标签待同步', 0xff5aa9f0),
    ('failed', {'failed': 2, 'waiting': 1}, '2 个帖子的标签同步失败', 0xffea3b48),
  ]) {
    testWidgets('sync status $mode', (tester) async {
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (mode == 'wifi' && call.method == 'reconcilePostTags') {
          return {...counts, 'waitingWifi': 1};
        }
        expect(call.method, 'postTagSyncStatus');
        return counts;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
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
          for (final tag in ['旅行灵感', '穿搭', '美食']) {
            await history.createHistoryTag(tag);
          }
        }
        return history;
      });
      HistoryDb.setInstanceForTesting(db!);
      final theme = buildDarkTheme();
      const frame = ValueKey('tag-sync');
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
          home: Builder(
            builder: (context) => TextButton(
              onPressed: () => TagManagementPage.open(context),
              child: const Text('打开标签管理'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('打开标签管理'));
      await pumpUntilUi(
        tester,
        description: title,
        ready: () => find.text(title).evaluate().isNotEmpty,
      );
      await tester.pumpAndSettle();
      expect(tester.widget<Text>(find.text(title)).style?.color, Color(color));
      expect(find.byType(BackButton), findsOneWidget);
      if (mode == 'waiting') {
        expect(find.text('备份时标签会一起上传'), findsOneWidget);
        expect(find.textContaining('另有'), findsNothing);
        expect(find.text('重试'), findsNothing);
        expect(find.text('立即同步'), findsNothing);
      } else if (mode == 'wifi') {
        await tester.tap(find.text('立即同步'));
        await tester.pumpAndSettle();
        expect(find.text('连上 Wi-Fi 后会自动同步'), findsOneWidget);
        expect(find.text('立即同步'), findsNothing);
      } else if (mode == 'failed') {
        expect(find.text('另有 1 个帖子还没备份，备份时一起上传'), findsOneWidget);
      } else if (mode == 'disabled') {
        expect(find.text('立即同步'), findsNothing);
        expect(find.text('连接 Drive 并开启自动备份后同步'), findsOneWidget);
      }
      final boundary = tester.renderObject<RenderRepaintBoundary>(
        find.byKey(frame),
      );
      await tester.runAsync(() async {
        final image = await boundary.toImage();
        try {
          final png = await image.toByteData(format: ui.ImageByteFormat.png);
          final file = File.fromUri(
            Directory(output).uri.resolve('tag_sync_$mode.png'),
          );
          await file.create(recursive: true);
          await file.writeAsBytes(png!.buffer.asUint8List());
        } finally {
          image.dispose();
        }
      });
      expect(tester.takeException(), isNull);
    });
  }
}
