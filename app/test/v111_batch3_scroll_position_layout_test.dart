// Scroll position on the real page: layout switches and late layout.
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
    testWidgets('a layout switch keeps the first visible post on screen', (
      tester,
    ) async {
      final page = await pumpHistory(tester);

      page.scrollToForTesting(400);
      await settle(tester);
      final anchorKey = page.firstAlignedKeyForTesting;
      expect(anchorKey, isNotNull);
      final before = page.itemPlacementForTesting(anchorKey!)!;
      expect(before.$1, greaterThanOrEqualTo(0));

      await tester.tap(find.byTooltip('切换列表'));
      await pumpUntilUi(
        tester,
        description: 'the list layout is shown',
        ready: () => find.byTooltip('切换瀑布流').evaluate().isNotEmpty,
        frameDuration: const Duration(milliseconds: 20),
      );
      await settle(tester, frames: 12);
      await tester.pumpAndSettle();

      final after = page.itemPlacementForTesting(anchorKey);
      expect(after, isNotNull, reason: 'the post is still on screen');
      expect(
        after!.$1,
        closeTo(before.$1, 1.0),
        reason: 'the first fully visible post stayed exactly where it was',
      );
      expect(after.$1 + after.$2, greaterThan(0));

      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('the position is restored only once the list has height', (
      tester,
    ) async {
      final page = await pumpHistory(tester);

      page.scrollToForTesting(300);
      await settle(tester);

      await tester.tap(find.byKey(const ValueKey('view_switcher_creators')));
      await pumpUntilUi(
        tester,
        description: 'the creators are shown',
        ready: () => find.byType(CreatorCard).evaluate().isNotEmpty,
        frameDuration: const Duration(milliseconds: 20),
      );
      await settle(tester);
      // Switch back and look at the very next frame: the restore must not have
      // been clamped away by a list that had not been laid out yet.
      await tester.tap(find.byKey(const ValueKey('view_switcher_posts')));
      await tester.pump();
      await pumpUntilUi(
        tester,
        description: 'the posts are shown again',
        ready: () => page.scrollKeyForTesting.view == 'posts' &&
          page.scrollOffsetForTesting == 300,
        frameDuration: const Duration(milliseconds: 20),
      );
      await settle(tester);

      expect(page.scrollOffsetForTesting, 300);

      await tester.pumpWidget(const SizedBox.shrink());
    });
  });
}
