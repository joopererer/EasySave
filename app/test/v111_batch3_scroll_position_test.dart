// Copyright 2026 EasySave. All rights reserved.
// v1.11 batch 3: where the history list stands after every kind of change.
//
// Build 55 device report:
//   * 创作者 came back to the top after a few switches;
//   * picking an author there and switching to 帖子 / 全部 landed at the end.
//
// The rules, for all three modes (帖子 / 全部 / 创作者):
//   * switching mode keeps each mode's own position;
//   * the position is restored only once the target list has a real height;
//   * a filter or sort change starts at the top;
//   * going back to the unfiltered list returns to the position it had;
//   * a data update (refresh, background add/delete) keeps the card the user is
//     looking at in place, and so does returning from the viewer;
//   * a layout switch (瀑布流 ↔ 列表) keeps the first visible post on screen;
//   * a position outside the list becomes the top, never the end.
//
// The pure rules are asserted here; the rest goes through the real HistoryPage,
// because that is where build 55 went wrong, in the files next to this one:
// _modes, _filter, _data and _layout.

@Timeout(Duration(seconds: 90))
library;

import 'package:easysave/services/history_scroll_memory.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/scroll_position_support.dart';

HistoryScrollKey _key({
  String view = 'posts',
  String? author,
  String platform = 'all',
  String query = '',
  String sort = 'latest',
  String creatorSort = 'postCount',
  bool desc = true,
}) => HistoryScrollKey(
  view: view,
  author: author,
  platform: platform,
  query: query,
  sort: sort,
  creatorSort: creatorSort,
  creatorSortDescending: desc,
);

void main() {
  installScrollPositionHooks();

  group('the position rules, on their own', () {
    test('a position belongs to mode + filter + sort', () {
      expect(_key(), _key(query: '  '), reason: 'a blank search is no search');
      expect(_key(query: 'Cat'), _key(query: ' cat '));
      expect(_key(), isNot(_key(view: 'all')));
      expect(_key(), isNot(_key(author: 'a')));
      expect(_key(), isNot(_key(platform: 'xhs')));
      expect(_key(), isNot(_key(sort: 'earliest')));
      expect(
        _key(view: 'creators'),
        isNot(_key(view: 'creators', creatorSort: 'name')),
      );
      expect(
        _key(view: 'creators'),
        isNot(_key(view: 'creators', desc: false)),
      );
      expect(_key().unfiltered, isTrue);
      expect(_key(author: 'a').unfiltered, isFalse);
      expect(_key(query: 'x').unfiltered, isFalse);
      expect(_key(platform: 'xhs').unfiltered, isFalse);
    });

    test('a filter change starts at the top, clearing it returns', () {
      expect(
        destinationForChange(_key(author: 'a'), remembered: 120),
        ScrollDestination.top,
      );
      expect(
        destinationForChange(_key(query: 'cat'), remembered: 120),
        ScrollDestination.top,
      );
      expect(
        destinationForChange(_key(), remembered: 480),
        ScrollDestination.remembered,
        reason: 'back to the unfiltered list: where it was left',
      );
      expect(
        destinationForChange(_key(), remembered: null),
        ScrollDestination.top,
        reason: 'nothing was ever remembered, so there is nothing to return to',
      );
    });

    test('a position outside the list becomes the top, never the end', () {
      expect(resolveOffset(320, 1000), 320);
      expect(resolveOffset(-40, 1000), 0);
      expect(resolveOffset(double.nan, 1000), 0);
      expect(
        resolveOffset(1400, 420),
        0,
        reason: 'the record that was there is gone: stand at the top',
      );
      expect(resolveOffset(420.4, 420), 420, reason: 'a rounding overshoot');
      expect(resolveOffset(120, 0), 0, reason: 'a list with no extent');
    });

    test('the anchor is the card under the top edge', () {
      final anchor = pickAnchor(const [
        ScrollAnchor(key: 'p3', top: -800),
        ScrollAnchor(key: 'p4', top: -120),
        ScrollAnchor(key: 'p5', top: 40),
        ScrollAnchor(key: 'p6', top: 300),
      ]);
      expect(anchor?.key, 'p4');
      expect(anchor?.top, -120);

      // Everything is below the edge (the list is at its top).
      expect(
        pickAnchor(const [
          ScrollAnchor(key: 'p1', top: 8),
          ScrollAnchor(key: 'p2', top: 200),
        ])?.key,
        'p1',
      );
      expect(pickAnchor(const []), isNull);
    });

    test('a data update keeps what is on screen, a layout switch the first '
        'fully visible card', () {
      const candidates = [
        // Straddles the top edge: half of it is above the screen.
        ScrollAnchor(key: 'p1', top: -292, height: 300),
        ScrollAnchor(key: 'p2', top: 8, height: 300),
        ScrollAnchor(key: 'p3', top: 320, height: 300),
      ];
      expect(
        pickAnchor(candidates)?.key,
        'p1',
        reason: 'a record added above must not move what the user sees',
      );
      expect(
        pickAnchor(candidates, preference: AnchorPreference.aligned)?.key,
        'p2',
        reason: 'a layout switch cannot keep a half-scrolled card in place',
      );
      expect(
        pickAnchor(const [
          ScrollAnchor(key: 'p1', top: -292),
        ], preference: AnchorPreference.aligned)?.key,
        'p1',
        reason: 'with no fully visible card the straddling one is used',
      );
    });

    test('the anchored offset keeps the card where it was', () {
      // The card started 120 px above the edge and now starts 900 px in: the
      // list has to move 1020 px further to put it back.
      expect(anchorRestoreOffset(reveal: 900, delta: -120), 1020);
      expect(anchorRestoreOffset(reveal: 0, delta: 0), 0);
    });

    test('the memory keeps one offset per key', () {
      final memory = HistoryScrollMemory();
      memory.remember(_key(), 300);
      memory.remember(_key(view: 'all'), 90);
      expect(memory.offsetFor(_key()), 300);
      expect(memory.offsetFor(_key(view: 'all')), 90);
      expect(memory.offsetFor(_key(author: 'a')), isNull);
      expect(memory.length, 2);
      memory.remember(_key(), -5);
      expect(memory.offsetFor(_key()), 300, reason: 'not a position');
      memory.clear();
      expect(memory.length, 0);
    });
  });
}
