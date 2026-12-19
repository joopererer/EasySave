import 'dart:io';
import 'dart:ui' as ui;
import 'package:easysave/services/history_db.dart';
import 'package:easysave/theme/app_theme.dart';
import 'package:easysave/widgets/download_tags.dart';
import 'package:easysave/widgets/tag_batch_sheet.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

final output = Platform.environment['EASYSAVE_TAG_SCREENSHOTS'];
const frame = Key('frame');
Future<ThemeData> setupFrame(WidgetTester tester) async {
  tester.view.physicalSize = const Size(780, 1688);
  tester.view.devicePixelRatio = 2;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final theme = buildLightTheme();
  if (output == null) return theme;
  await tester.runAsync(() async {
    for (final (name, path) in [
      ('Screenshot', 'build/v117-screenshot-font.ttf'),
      (
        'MaterialIcons',
        'build/unit_test_assets/fonts/MaterialIcons-Regular.otf',
      ),
    ]) {
      await (FontLoader(
        name,
      )..addFont(File(path).readAsBytes().then(ByteData.sublistView))).load();
    }
  });
  return theme.copyWith(
    textTheme: theme.textTheme.apply(fontFamily: 'Screenshot'),
  );
}

Future<void> capture(WidgetTester tester, String name) async {
  if (output == null) return;
  final boundary = tester.renderObject<RenderRepaintBoundary>(
    find.byKey(frame),
  );
  await tester.runAsync(() async {
    final image = await boundary.toImage(pixelRatio: 2);
    try {
      final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
      await File(
        '$output/174-$name.png',
      ).writeAsBytes(bytes!.buffer.asUint8List());
    } finally {
      image.dispose();
    }
  });
}

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });
  for (final batch in [true, false]) {
    for (final mode in ['new', 'existing', 'enter', 'cancel']) {
      testWidgets('${batch ? "batch" : "download"} input $mode', (
        tester,
      ) async {
        final theme = await setupFrame(tester);
        final posts = [
          for (final id in ['a', 'b'])
            HistoryRecord(
              platform: 'xhs',
              postId: id,
              postUrl: 'https://www.xiaohongshu.com/explore/$id',
              fileCount: 0,
              createdAt: DateTime.now(),
            ),
        ];
        late HistoryDb db;
        late Directory dir;
        late HistoryTag tag;
        late HistoryTagCatalog catalog;
        await tester.runAsync(() async {
          HistoryDb.resetInstanceForTesting();
          dir = await Directory.systemTemp.createTemp('tag_input_');
          db = await HistoryDb.instance(dbPath: '${dir.path}/test.db');
          for (final post in posts) {
            await db.upsert(post);
          }
          tag = await db.createHistoryTag('ABC');
          await db.setHistoryTags({
            'xhs:b': {tag.id},
          });
          catalog = await db.readTagCatalog();
        });
        addTearDown(() async {
          await (await openDatabase('${dir.path}/test.db')).close();
          HistoryDb.resetInstanceForTesting();
          await dir.delete(recursive: true);
        });
        var choices = <Object>[];
        await tester.pumpWidget(
          MaterialApp(
            debugShowCheckedModeBanner: false,
            theme: theme,
            builder: (_, child) => RepaintBoundary(key: frame, child: child),
            home: Scaffold(
              body: Builder(
                builder: (context) => Align(
                  alignment: Alignment.bottomCenter,
                  child: batch
                      ? TextButton(
                          onPressed: () => showModalBottomSheet<int>(
                            context: context,
                            isScrollControlled: true,
                            builder: (_) => TagBatchSheet(
                              posts: posts,
                              database: db,
                              catalog: catalog,
                            ),
                          ),
                          child: const Text('标签'),
                        )
                      : DownloadConfirmation(
                          catalog: catalog,
                          postKey: 'xhs:a',
                          choices: choices,
                          onChanged: (v) => choices = v,
                          count: 2,
                          saving: false,
                          onSave: () {},
                        ),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text(batch ? '标签' : '全部标签'));
        await tester.pumpAndSettle();
        expect(find.widgetWithText(FilledButton, '完成'), findsOneWidget);
        if (!batch && mode == 'new') {
          await capture(tester, 'download-empty');
        }
        await tester.enterText(
          find.byType(EditableText),
          mode == 'existing' ? ' ａｂＣ ' : '城市漫步',
        );
        await tester.pumpAndSettle();
        if (mode == 'new') {
          await capture(tester, batch ? 'batch-input' : 'download-input');
        }
        final label = mode == 'existing' ? '完成' : '新建';
        expect(find.widgetWithText(FilledButton, label), findsOneWidget);
        if (mode == 'enter') {
          await tester.testTextInput.receiveAction(TextInputAction.done);
        } else {
          await tester.tap(find.text(mode == 'cancel' ? '取消' : label));
        }
        final watch = Stopwatch()..start();
        while (find.byType(EditableText).evaluate().isNotEmpty &&
            watch.elapsed.inSeconds < 8) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 10)),
          );
          await tester.pump(const Duration(milliseconds: 50));
        }
        await tester.pumpAndSettle();
        expect(find.byType(EditableText), findsNothing);
        final after = (await tester.runAsync(db.readTagCatalog))!;
        if (!batch || mode == 'cancel') {
          expect(after.tags, hasLength(1));
          expect(after.byPost.keys, ['xhs:b']);
          expect(
            choices,
            mode == 'cancel' ? [] : [mode == 'existing' ? tag.id : '城市漫步'],
          );
        } else {
          expect(after.tags, hasLength(mode == 'existing' ? 1 : 2));
          for (final post in posts) {
            expect(
              after.byPost[post.postKey]!.map((t) => t.name),
              contains(mode == 'existing' ? 'ABC' : '城市漫步'),
            );
          }
        }
      });
    }
  }
}
