import 'package:easysave/services/history_db.dart';
import 'package:easysave/widgets/download_tags.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'build174_tag_input_test.dart' show setupFrame, capture, frame;

void main() {
  testWidgets('recent tags keep order and mark only hidden edges', (
    tester,
  ) async {
    final theme = await setupFrame(tester);
    final tags = [
      for (final (i, name) in ['城市漫步', '日常穿搭', '摄影灵感', '旅行计划', '周末美食'].indexed)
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
    final strip = find.byType(SingleChildScrollView);
    void edges(bool l, bool r) {
      expect(
        find.byIcon(Icons.chevron_left),
        l ? findsOneWidget : findsNothing,
      );
      expect(
        find.byIcon(Icons.chevron_right),
        r ? findsOneWidget : findsNothing,
      );
    }

    double x(String name) => tester.getTopLeft(find.text(name)).dx;
    edges(false, true);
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
    edges(true, true);
    await capture(tester, 'overflow');
    await tester.drag(strip, const Offset(-600, 0));
    await tester.pumpAndSettle();
    edges(true, false);
    await tester.tap(find.textContaining('全部标签'));
    await tester.pumpAndSettle();
    final cancel = find.widgetWithText(OutlinedButton, '取消');
    expect(
      tester.widget<OutlinedButton>(cancel).style!.foregroundColor!.resolve({}),
      theme.colorScheme.onSurface,
    );
    await capture(tester, 'cancel');
  });
}
