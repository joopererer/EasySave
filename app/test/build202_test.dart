import 'package:easysave/pages/storage_usage_page.dart';
import 'package:easysave/services/history_db.dart';
import 'package:easysave/widgets/history_cards.dart';
import 'package:easysave/widgets/shared.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('release rows: one-line title, then capsule, kinds and size', (
    tester,
  ) async {
    for (final platform in ['xhs', 'instagram', 'x', 'tiktok']) {
      final record = HistoryRecord(
        platform: platform,
        postId: 'a',
        postUrl: '',
        title: '标题\n很长' * 40,
        fileCount: 1,
        createdAt: DateTime(2026),
      );
      await tester.pumpWidget(
        MaterialApp(
          home: Material(
            child: ListView(
              children: [
                ListTile(
                  title: AutoFreeRowTitle(record: record),
                  subtitle: AutoFreeRowSummary(
                    record: record,
                    text: '图片 1 · 不到 1 MB',
                  ),
                ),
                const ListTile(
                  title: Text('标题', style: TextStyle(fontSize: 15)),
                  subtitle: Text('图片 1 · 不到 1 MB'),
                ),
              ],
            ),
          ),
        ),
      );
      final title = tester.widget<Text>(
        find.descendant(
          of: find.byType(AutoFreeRowTitle),
          matching: find.byType(Text),
        ),
      );
      expect(title.data, isNot(contains('\n')));
      expect((title.maxLines, title.overflow), (1, TextOverflow.ellipsis));
      final tag = find.byType(PlatformTag);
      final summary = find.text('图片 1 · 不到 1 MB').first;
      expect(tag, findsOneWidget);
      expect(
        tester.getTopLeft(tag).dx,
        tester.getTopLeft(find.byType(AutoFreeRowTitle)).dx,
      );
      expect(
        tester.getTopRight(tag).dx,
        lessThan(tester.getTopLeft(summary).dx),
      );
      expect(
        tester.getTopLeft(tag).dy,
        greaterThanOrEqualTo(
          tester.getBottomLeft(find.byType(AutoFreeRowTitle)).dy,
        ),
      );
      // The capsule does not make the row higher.
      expect(
        tester.getSize(find.byType(ListTile).first).height,
        tester.getSize(find.byType(ListTile).last).height,
      );
    }
  });

  testWidgets('storage: 清理 is a tinted capsule in a 40 px tap area', (
    tester,
  ) async {
    const channel = MethodChannel('easysave/storage_usage');
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      channel,
      (call) async => {
        'bytes': {'hd': 2048},
        'counts': {'hd': 1},
        'available': 1,
        'skipped': 0,
      },
    );
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    tester.view.physicalSize = const Size(1080, 24000);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const MaterialApp(home: StorageUsagePage()));
    await tester.pump(const Duration(seconds: 6));
    await tester.pumpAndSettle();
    final button = find.byKey(const Key('clear_hd'));
    expect(tester.getSize(button).height, 40);
    final capsule = find.descendant(
      of: button,
      matching: find.byWidgetPredicate(
        (w) => w is Container && w.decoration is ShapeDecoration,
      ),
    );
    expect(tester.getSize(capsule).height, lessThan(36));
    final primary = Theme.of(tester.element(button)).colorScheme.primary;
    final shape =
        tester.widget<Container>(capsule).decoration! as ShapeDecoration;
    expect(shape.shape, const StadiumBorder());
    expect(shape.color, primary.withValues(alpha: 0.14));
    final label = tester.renderObject<RenderParagraph>(
      find.descendant(of: button, matching: find.text('清理')),
    );
    expect(label.text.style?.color, primary);
    await tester.tapAt(tester.getTopLeft(button) + const Offset(24, 2));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);
  });
}
