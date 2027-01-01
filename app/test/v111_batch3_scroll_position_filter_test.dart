// Scroll position on the real page: filter and sort changes.
// The rules are listed in v111_batch3_scroll_position_test.dart.

@Timeout(Duration(seconds: 90))
library;

import 'package:easysave/widgets/history_cards.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/pump_until_ui.dart';
import 'support/scroll_position_support.dart';

void main() {
  installScrollPositionHooks();

  group('the real page', () {
    testWidgets('clearing the filter returns to the unfiltered position', (
      tester,
    ) async {
      final page = await pumpHistory(tester);

      page.scrollToForTesting(300);
      await settle(tester);

      // Pick an author in 创作者: that adds a filter, so 帖子 starts at the top.
      await tester.tap(find.byKey(const ValueKey('view_switcher_creators')));
      await pumpUntilUi(
        tester,
        description: 'the creators are shown',
        ready: () => find.byType(CreatorCard).evaluate().isNotEmpty,
        frameDuration: const Duration(milliseconds: 20),
      );
      await settle(tester);
      await tester.tap(find.byType(CreatorCard).first);
      await pumpUntilUi(
        tester,
        description: 'the author filter is set',
        ready: () => page.scrollKeyForTesting.author != null,
        frameDuration: const Duration(milliseconds: 20),
      );
      await settle(tester);
      expect(page.scrollKeyForTesting.author, isNotNull);
      expect(
        page.scrollOffsetForTesting,
        0,
        reason: 'a filter change starts at the top',
      );

      // Clear the filter chip: back to where the unfiltered list was left.
      await tester.tap(find.byIcon(Icons.close).first);
      await pumpUntilUi(
        tester,
        description: 'the filter is cleared',
        ready: () => page.scrollKeyForTesting.unfiltered,
        frameDuration: const Duration(milliseconds: 20),
      );
      await settle(tester);
      expect(page.scrollKeyForTesting.unfiltered, isTrue);
      expect(
        page.scrollOffsetForTesting,
        300,
        reason: 'the unfiltered list returns to where it was left',
      );

      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('a sort change starts at the top', (tester) async {
      final page = await pumpHistory(tester);

      page.scrollToForTesting(300);
      await settle(tester);

      await tester.tap(find.byKey(const ValueKey('sort-menu')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('最早保存').last);
      await pumpUntilUi(
        tester,
        description: 'the new order starts at the top',
        ready: () => page.scrollOffsetForTesting == 0,
        frameDuration: const Duration(milliseconds: 20),
      );
      await settle(tester);

      expect(page.scrollOffsetForTesting, 0);

      await tester.pumpWidget(const SizedBox.shrink());
    });
  });
}
