// Scroll position on the real page: data updates.
// The rules are listed in v111_batch3_scroll_position_test.dart.

@Timeout(Duration(seconds: 90))
library;

import 'dart:async';

import 'package:easysave/services/history_db.dart';
import 'package:easysave/services/host_bridge.dart';
import 'package:easysave/services/thumbnail_diagnostics.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/pump_until_ui.dart';
import 'support/scroll_position_support.dart';

const _postCount = scrollPostCount;
const _record = scrollRecord;

void main() {
  installScrollPositionHooks();

  group('the real page', () {
    testWidgets('a refresh keeps the position', (tester) async {
      final page = await pumpHistory(tester);

      page.scrollToForTesting(300);
      await settle(tester);

      await tester.runAsync(() => page.reload());
      await settle(tester);

      expect(
        page.scrollOffsetForTesting,
        300,
        reason: 'the same records, the same place',
      );

      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('a record added at the top keeps the same card in view', (
      tester,
    ) async {
      final page = await pumpHistory(tester);

      page.scrollToForTesting(300);
      await settle(tester);
      final anchorKey = page.firstVisibleKeyForTesting;
      expect(anchorKey, isNotNull);
      final before = page.itemPlacementForTesting(anchorKey!)!;

      // A background download writes a newer post: it is inserted above.
      await tester.runAsync(() async {
        final db = await HistoryDb.instance();
        await db.upsert(_record(999, DateTime.now(), author: 'newcomer'));
      });
      HostBridge.historyRevision.value++;
      unawaited(page.reload());
      await pumpUntilUi(
        tester,
        description: 'the new record reached the page and the anchor is laid out',
        ready: () => page.recordCountForTesting > _postCount &&
            page.itemPlacementForTesting(anchorKey) != null,
        frameDuration: const Duration(milliseconds: 20),
      );
      await settle(tester, frames: 16);

      expect(
        page.recordCountForTesting,
        greaterThan(_postCount),
        reason: 'the new record reached the page',
      );
      final after = page.itemPlacementForTesting(anchorKey);
      expect(
        after,
        isNotNull,
        reason: 'the card the user was looking at is still on screen',
      );
      expect(
        after!.$1,
        closeTo(before.$1, 1.0),
        reason: 'that card did not move: the list moved instead',
      );
      expect(
        after.$1 + after.$2,
        greaterThan(0),
        reason: 'the card is still visible',
      );

      await tester.pumpWidget(const SizedBox.shrink());
      // The reload leaves deadline timers behind: let them fire once the tree
      // is gone instead of failing the test for a pending timer.
      await tester.pump(const Duration(seconds: 30));
      ThumbnailDiagnostics.instance.resetForTesting();
    });

    testWidgets('a shrinking list lands at the top, never at the end', (
      tester,
    ) async {
      final page = await pumpHistory(tester);
      // The page's own album scan writes to the same rows: let it finish before
      // the records are cut down, or the two deadlock on the database lock.
      await settle(tester, frames: 220);

      page.scrollToForTesting(600);
      await settle(tester);

      await tester.runAsync(() async {
        final db = await HistoryDb.instance();
        await db.clear();
        for (var i = 0; i < 2; i++) {
          await db.upsert(_record(i, DateTime.now()));
        }
      });
      HostBridge.historyRevision.value++;
      unawaited(page.reload());
      // Cross the page's 500 ms structural refresh window. SQLite runs on
      // real time, so yield to it while advancing any late refresh timers.
      await tester.pump(const Duration(milliseconds: 501));
      await pumpUntilUi(
        tester,
        description: 'the page shows the two records that are left',
        ready: () => page.recordCountForTesting == 2,
        frameDuration: const Duration(milliseconds: 20),
      );
      // Scroll restoration retries the missing anchor in post-frame callbacks.
      await pumpUntilUi(
        tester,
        description: 'the list is at the top',
        ready: () => page.scrollOffsetForTesting == 0,
        frameDuration: const Duration(milliseconds: 16),
      );

      expect(
        page.recordCountForTesting,
        2,
        reason: 'the records are gone',
      );
      expect(
        page.scrollOffsetForTesting,
        0,
        reason: 'the old position is outside the list',
      );

      await tester.pumpWidget(const SizedBox.shrink());
    });
  });
}
