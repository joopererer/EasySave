// Scroll position on the real page: switching the mode.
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
    testWidgets('each mode keeps its own position', (tester) async {
      final page = await pumpHistory(tester);

      page.scrollToForTesting(300);
      await settle(tester);
      final postsOffset = page.scrollOffsetForTesting;
      expect(postsOffset, 300);

      await tester.tap(find.byKey(const ValueKey('view_switcher_creators')));
      await pumpUntilUi(
        tester,
        description: 'the creators are shown',
        ready: () => find.byType(CreatorCard).evaluate().isNotEmpty,
        frameDuration: const Duration(milliseconds: 20),
      );
      await settle(tester);
      expect(
        page.scrollOffsetForTesting,
        0,
        reason: 'creators was never scrolled',
      );
      page.scrollToForTesting(120);
      await settle(tester);

      await tester.tap(find.byKey(const ValueKey('view_switcher_posts')));
      await pumpUntilUi(
        tester,
        description: 'the posts are shown again',
        ready: () => page.scrollKeyForTesting.view == 'posts' &&
          page.scrollOffsetForTesting == postsOffset,
        frameDuration: const Duration(milliseconds: 20),
      );
      await settle(tester);
      expect(
        page.scrollOffsetForTesting,
        postsOffset,
        reason: '帖子 comes back where it was left',
      );

      await tester.tap(find.byKey(const ValueKey('view_switcher_creators')));
      await pumpUntilUi(
        tester,
        description: 'the creators are shown again',
        ready: () => page.scrollKeyForTesting.view == 'creators' &&
          page.scrollOffsetForTesting == 120,
        frameDuration: const Duration(milliseconds: 20),
      );
      await settle(tester);
      expect(
        page.scrollOffsetForTesting,
        120,
        reason: '创作者 comes back where it was left',
      );

      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('创作者 → 帖子 with an author starts at the top', (tester) async {
      final page = await pumpHistory(tester);

      await tester.tap(find.byKey(const ValueKey('view_switcher_creators')));
      await pumpUntilUi(
        tester,
        description: 'the creators are shown',
        ready: () => find.byType(CreatorCard).evaluate().isNotEmpty,
        frameDuration: const Duration(milliseconds: 20),
      );
      await settle(tester);
      // The user scrolled the creator grid before picking one.
      page.scrollToForTesting(200);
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
        reason: 'a filter change starts at the top, not at the end',
      );

      await tester.pumpWidget(const SizedBox.shrink());
    });
  });
}
