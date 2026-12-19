import 'package:easysave/services/history_db.dart';
import 'package:easysave/widgets/download_tags.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'build174_tag_input_test.dart' show capture, frame, setupFrame;

void main() {
  testWidgets(
    'download cancel stays neutral before and after entering a new name',
    (tester) async {
      final theme = await setupFrame(tester);
      await tester.pumpWidget(
        MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: theme,
          builder: (_, child) => RepaintBoundary(key: frame, child: child),
          home: Scaffold(
            body: Align(
              alignment: Alignment.bottomCenter,
              child: DownloadConfirmation(
                catalog: HistoryTagCatalog(
                  tags: [
                    HistoryTag(
                      id: 1,
                      name: 'ABC',
                      normalizedName: 'abc',
                      lastUsedAt: 1,
                    ),
                  ],
                ),
                postKey: 'xhs:a',
                choices: const [],
                onChanged: (_) => fail('cancel must discard the draft'),
                count: 2,
                saving: false,
                onSave: () {},
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('全部标签'));
      await tester.pumpAndSettle();
      for (final input in ['', '城市漫步']) {
        if (input.isNotEmpty) {
          await tester.enterText(find.byType(EditableText), input);
          await tester.pumpAndSettle();
        }
        final cancel = find.text('取消');
        final label = tester.widget<RichText>(
          find.descendant(of: cancel, matching: find.byType(RichText)),
        );
        expect(label.text.style?.color, theme.colorScheme.onSurface);
        expect(
          find.widgetWithText(FilledButton, input.isEmpty ? '完成' : '新建'),
          findsOneWidget,
        );
        await capture(
          tester,
          input.isEmpty ? 'download-empty' : 'download-input',
        );
      }
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(find.byType(EditableText), findsNothing);
    },
  );
}
