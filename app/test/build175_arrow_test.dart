import 'dart:io';
import 'dart:ui' as ui;
import 'package:flutter/rendering.dart';
import 'package:easysave/theme/app_theme.dart';
import 'package:easysave/services/history_db.dart';
import 'package:easysave/widgets/download_tags.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'build174_tag_input_test.dart' show setupFrame, frame, output;

void main() {
  for (final dark in [false, true]) {
    final mode = dark ? 'dark' : 'light';
    testWidgets('outlined arrows without discs on $mode panel', (tester) async {
      final light = await setupFrame(tester);
      final base = buildDarkTheme();
      final theme = !dark
          ? light
          : output == null
          ? base
          : base.copyWith(
              textTheme: base.textTheme.apply(fontFamily: 'Screenshot'),
            );
      final tags = [
        for (final (i, name) in [
          '城市漫步',
          '日常穿搭',
          '摄影灵感',
          '旅行计划',
          '周末美食',
        ].indexed)
          HistoryTag(
            id: i + 1,
            name: name,
            normalizedName: name,
            lastUsedAt: 100 - i,
          ),
      ];
      var choices = <Object>[5];
      await tester.pumpWidget(
        MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: theme,
          builder: (_, child) => RepaintBoundary(key: frame, child: child),
          home: Scaffold(
            body: Align(
              alignment: Alignment.bottomCenter,
              child: StatefulBuilder(
                builder: (_, refresh) => DownloadConfirmation(
                  catalog: HistoryTagCatalog(tags: tags),
                  postKey: 'xhs:a',
                  choices: choices,
                  onChanged: (v) => refresh(() => choices = v),
                  count: 2,
                  saving: false,
                  onSave: () {},
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      double x(String name) => tester.getTopLeft(find.text(name)).dx;
      expect(x('周末美食'), lessThan(x('城市漫步')));
      await tester.tap(find.text('日常穿搭'));
      await tester.pumpAndSettle();
      expect(choices, [5, 2]);
      expect(x('城市漫步'), lessThan(x('日常穿搭')));
      final scroll = tester
          .state<ScrollableState>(find.byType(Scrollable))
          .position;
      scroll.jumpTo(scroll.maxScrollExtent / 2);
      await tester.pumpAndSettle();
      for (final icon in [Icons.chevron_left, Icons.chevron_right]) {
        final arrow = find.byIcon(icon);
        final disc = find.ancestor(
          of: arrow,
          matching: find.byWidgetPredicate(
            (w) =>
                w is Container &&
                w.decoration is BoxDecoration &&
                (w.decoration as BoxDecoration).shape == BoxShape.circle,
          ),
        );
        expect(disc, findsNothing);
        final box = find
            .ancestor(of: arrow, matching: find.byType(SizedBox))
            .first;
        expect(tester.getSize(box), const Size.square(24));
        final stroke = find.descendant(
          of: box,
          matching: find.byWidgetPredicate(
            (w) => w is RichText && w.text.style?.foreground != null,
          ),
        );
        final glyph = tester.widget<RichText>(stroke).text;
        expect(glyph.toPlainText(), String.fromCharCode(icon.codePoint));
        final paint = glyph.style!.foreground!;
        expect(paint.style, PaintingStyle.stroke);
        expect(paint.strokeWidth, 2);
        expect(paint.color, dark ? Colors.black : Colors.white);
        expect(
          tester.widget<Icon>(arrow).color,
          dark ? Colors.white : Colors.black,
        );
      }
      if (output != null) {
        final boundary = tester.renderObject<RenderRepaintBoundary>(
          find.byKey(frame),
        );
        await tester.runAsync(() async {
          final image = await boundary.toImage(pixelRatio: 2);
          try {
            final bytes = await image.toByteData(
              format: ui.ImageByteFormat.png,
            );
            await File(
              '$output/177-app-$mode.png',
            ).writeAsBytes(bytes!.buffer.asUint8List());
          } finally {
            image.dispose();
          }
        });
      }
    });
  }
}
