// Build 204: a date group outside the viewport is a box, not cards. The box has
// to be exactly as tall as the group, or the page moves when it is reached.

import 'dart:async';
import 'dart:convert';

import 'package:easysave/pages/history_page.dart';
import 'package:easysave/services/gallery_locator_service.dart';
import 'package:easysave/services/history_db.dart';
import 'package:easysave/services/host_bridge.dart';
import 'package:easysave/widgets/balanced_masonry_view.dart';
import 'package:easysave/widgets/history_cards.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/pump_until_ui.dart';
import 'support/scroll_position_support.dart';

const _count = 120;

/// Sizes a real library mixes, one of them unknown and two past the limits.
const List<(int, int)?> _sizes = [
  (1200, 1600),
  (1080, 1920),
  null,
  (1600, 900),
  (1080, 1080),
  (800, 4000),
  (3000, 700),
];

/// Three posts a day. The picture the page loads for them is square, so a
/// height that followed the picture instead of the record would show.
HistoryRecord _post(int i, DateTime newest, {(int, int)? size}) {
  final at = newest.subtract(Duration(days: i ~/ 3, minutes: i % 3));
  final shape = size ?? _sizes[i % _sizes.length];
  return HistoryRecord(
    platform: 'xhs',
    postId: 'post-$i',
    postUrl: 'https://example.test/$i',
    title: 'Post $i',
    authorName: 'author-${i % 9}',
    fileCount: 1,
    createdAt: at,
    itemsJson: jsonEncode([
      {
        'type': 'image',
        'url': 'https://example.test/$i.jpg',
        'width': ?shape?.$1,
        'height': ?shape?.$2,
      },
    ]),
    files: [
      HistoryFile(
        filename: 'f_$i.jpg',
        savedAt: at.millisecondsSinceEpoch,
        itemIndex: 1,
        mediaId: 'media-$i',
        status: FileStatus.found,
        relativePath: 'Pictures/EasySave/',
      ),
    ],
  );
}

Future<HistoryPageState> _open(WidgetTester tester) async {
  await pumpHistory(tester, count: 1);
  await tester.pumpWidget(const SizedBox.shrink());
  SharedPreferences.setMockInitialValues({
    'historyView': 'posts',
    'historyLayout': 'waterfall',
  });
  final assets = [
    for (var i = 0; i < _count; i++)
      AssetEntity(
        id: 'media-$i',
        typeInt: AssetType.image.index,
        width: 1200,
        height: 1600,
      ),
  ];
  GalleryLocatorService.instance
    ..albumReaderForTesting = (() async => assets)
    ..setScannedForTesting(
      scanned: true,
      permission: PermissionState.authorized,
      assets: assets,
    );
  final today = DateTime.now();
  final newest = DateTime(today.year, today.month, today.day, 12);
  await tester.runAsync(() async {
    final db = await HistoryDb.instance();
    await db.clear();
    for (var i = 0; i < _count; i++) {
      await db.upsert(_post(i, newest));
    }
  });
  final key = GlobalKey<HistoryPageState>();
  await tester.pumpWidget(MaterialApp(home: HistoryPage(key: key)));
  await pumpUntilUi(
    tester,
    description: 'all posts are read',
    ready: () => key.currentState!.recordCountForTesting == _count,
    frameDuration: const Duration(milliseconds: 20),
  );
  await settle(tester);
  expect(key.currentState!.recordCountForTesting, _count);
  return key.currentState!;
}

Future<void> _close(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump(const Duration(seconds: 30));
}

Future<void> _show(WidgetTester tester, String view) async {
  await tester.tap(find.byKey(ValueKey('view_switcher_$view')));
  await settle(tester);
}

ScrollPosition _position(WidgetTester tester) => tester
    .widget<CustomScrollView>(find.byType(CustomScrollView).hitTestable().first)
    .controller!
    .position;

/// Every group of the list on screen, the ones far away included.
Iterable<Element> _groups(WidgetTester tester) => find
    .descendant(
      of: find.byType(CustomScrollView).hitTestable().first,
      matching: find.byType(LazyMasonrySliver, skipOffstage: false),
      skipOffstage: false,
    )
    .evaluate();

/// The height each of them reports, top to bottom.
List<double> _groupHeights(WidgetTester tester) => [
  for (final element in _groups(tester))
    (element.renderObject! as RenderSliver).geometry!.scrollExtent,
];

/// How many of them are boxes, i.e. without cards.
int _boxes(WidgetTester tester) {
  bool hasCards(Element element) {
    var found = element.widget is SliverCrossAxisGroup;
    element.visitChildren((child) => found = found || hasCards(child));
    return found;
  }

  return _groups(tester).where((group) => !hasCards(group)).length;
}

void main() {
  installScrollPositionHooks();

  group('one group', () {
    const heights = [180.0, 95.5, 260.25, 90.0, 141.0, 200.0, 77.75, 310.0];
    Widget list(ScrollController controller, {required bool balanced}) =>
        MaterialApp(
          home: CustomScrollView(
            controller: controller,
            slivers: [
              const SliverToBoxAdapter(child: SizedBox(height: 2000)),
              LazyMasonrySliver(
                balanced: balanced,
                itemKeys: [for (var i = 0; i < heights.length; i++) '$i'],
                estimatedHeightOf: (i, _) => heights[i],
                itemBuilder: (_, i) => Container(key: ValueKey('card-$i')),
              ),
              const SliverToBoxAdapter(child: SizedBox(height: 2000)),
            ],
          ),
        );

    for (final balanced in [true, false]) {
      testWidgets('is as tall before, while and after it is on screen '
          '(balanced: $balanced)', (tester) async {
        tester.view.physicalSize = const Size(400, 300);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        final controller = ScrollController();
        addTearDown(controller.dispose);
        await tester.pumpWidget(list(controller, balanced: balanced));

        final box = _groupHeights(tester).single;
        expect(_boxes(tester), 1);
        expect(find.byKey(const ValueKey('card-0')), findsNothing);
        final end = controller.position.maxScrollExtent;

        var bottom = 0.0;
        for (var offset = 0.0; offset < 3400; offset += 40) {
          controller.jumpTo(offset);
          await tester.pump();
          expect(_groupHeights(tester).single, moreOrLessEquals(box));
          expect(controller.position.maxScrollExtent, moreOrLessEquals(end));
          for (var i = 0; i < heights.length; i++) {
            final card = find.byKey(ValueKey('card-$i'), skipOffstage: false);
            if (card.evaluate().isEmpty) continue;
            expect(tester.getSize(card).height, moreOrLessEquals(heights[i]));
            final edge = tester.getBottomLeft(card).dy + offset - 2000 + 12;
            if (edge > bottom) bottom = edge;
          }
        }
        // The cards themselves end where the box said the group ends.
        expect(bottom, moreOrLessEquals(box));
        expect(_boxes(tester), 1, reason: 'a box again once it is behind');
      });
    }
  });

  testWidgets('no group of the page changes its height on the way down', (
    tester,
  ) async {
    final page = await _open(tester);
    for (final view in ['posts', 'all']) {
      if (view != 'posts') await _show(tester, view);
      final before = _groupHeights(tester);
      expect(_boxes(tester), greaterThan(30));
      final end = _position(tester).maxScrollExtent;
      while (page.scrollOffsetForTesting < end - 1) {
        page.scrollToForTesting(page.scrollOffsetForTesting + 170);
        await tester.pump();
        final now = _groupHeights(tester);
        for (var i = 0; i < before.length; i++) {
          expect(now[i], moreOrLessEquals(before[i], epsilon: .01));
        }
        expect(
          _position(tester).maxScrollExtent,
          moreOrLessEquals(end, epsilon: .01),
        );
        // The cards on screen have the height the layout gave them.
        for (final element in find.byType(WaterfallPostCard).evaluate()) {
          final record = (element.widget as WaterfallPostCard).record;
          final size = element.size!;
          expect(
            size.height,
            moreOrLessEquals(
              waterfallCardHeight(record, size.width),
              epsilon: .01,
            ),
          );
        }
        for (final element in find.byType(AllMediaCard).evaluate()) {
          final card = element.widget as AllMediaCard;
          final size = element.size!;
          expect(
            size.height,
            moreOrLessEquals(
              allMediaCardHeight(
                allMediaItemFor(card.record, card.itemIndex),
                size.width,
              ),
              epsilon: .01,
            ),
          );
        }
      }
    }
    await _close(tester);
  });

  testWidgets('dragging the scrollbar shows the group that was computed to be '
      'there', (tester) async {
    final page = await _open(tester);
    final titles = <String>[];
    final groupOf = <String, int>{};
    for (final entry in page.postGroupsForTesting) {
      if (titles.lastOrNull != entry.group) titles.add(entry.group);
      groupOf[entry.postId] = titles.length - 1;
    }
    // Where each group starts, from the heights before anything was built.
    final tops = <double>[];
    var top = 8.0;
    for (final height in _groupHeights(tester)) {
      tops.add(top);
      top += 34 + height;
    }
    expect(tops, hasLength(titles.length));
    page.scrollToForTesting(1);
    await tester.pump();
    final gesture = await tester.startGesture(
      tester.getCenter(find.byKey(const ValueKey('fast_scrollbar_thumb'))),
    );
    for (var i = 0; i < 12; i++) {
      await gesture.moveBy(const Offset(0, 25));
      await tester.pump();
      final offset = page.scrollOffsetForTesting;
      final group = tops.lastIndexWhere((start) => start <= offset + 34);
      final shown = [
        for (final element in find.byType(WaterfallPostCard).evaluate())
          (element.widget as WaterfallPostCard).record.postId,
      ];
      expect(shown.map((id) => groupOf[id]), contains(group));
      for (final id in shown) {
        final card = find.byWidgetPredicate(
          (w) => w is WaterfallPostCard && w.record.postId == id,
        );
        final list = tester.getTopLeft(find.byType(CustomScrollView).first).dy;
        final y = tester.getTopLeft(card).dy - list + offset;
        final start = tops[groupOf[id]!] + 34;
        expect(y, greaterThanOrEqualTo(start - .1));
        expect(y, lessThan(start + _groupHeights(tester)[groupOf[id]!]));
      }
    }
    expect(page.scrollOffsetForTesting, greaterThan(2000));
    await gesture.up();
    await tester.pump(const Duration(milliseconds: 300));
    await _close(tester);
  });

  testWidgets('the position survives other modes and an opened page', (
    tester,
  ) async {
    final page = await _open(tester);
    final offsets = <String, double>{};
    final cards = <String, String>{};
    for (final (view, offset) in [('posts', 4321.0), ('all', 2222.0)]) {
      if (view != 'posts') await _show(tester, view);
      page.scrollToForTesting(offset);
      await settle(tester);
      offsets[view] = page.scrollOffsetForTesting;
      cards[view] = page.firstVisibleKeyForTesting!;
    }
    Future<void> check(String view) async {
      expect(page.scrollOffsetForTesting, closeTo(offsets[view]!, .5));
      expect(page.firstVisibleKeyForTesting, cards[view]);
    }

    for (final view in ['posts', 'all', 'creators', 'all', 'posts']) {
      await _show(tester, view);
      if (view != 'creators') await check(view);
    }
    // Another page on top, as a post or another tab is, and back.
    final navigator = Navigator.of(tester.element(find.byType(HistoryPage)));
    unawaited(
      navigator.push(
        MaterialPageRoute<void>(builder: (_) => const Scaffold()),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    navigator.pop();
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    await settle(tester);
    await check('posts');
    await _close(tester);
  });

  testWidgets('new posts keep the card in view, are announced, and the button '
      'goes to them', (tester) async {
    final page = await _open(tester);
    const button = ValueKey('history_scroll_to_top_button');
    // Both stay in the tree and fade.
    double opacityOf(Finder finder) => tester
        .widget<AnimatedOpacity>(
          find.ancestor(of: finder, matching: find.byType(AnimatedOpacity)).first,
        )
        .opacity;
    page.scrollToForTesting(3000);
    await settle(tester);
    for (final (round, offset) in [3000.0, 3150.0, 3500.0].indexed) {
      page.scrollToForTesting(offset);
      await settle(tester);
      final key = page.firstVisibleKeyForTesting!;
      final before = page.itemPlacementForTesting(key)!;
      await tester.runAsync(() async {
        final db = await HistoryDb.instance();
        final now = DateTime.now().add(Duration(days: round + 1));
        for (var i = 0; i < 2; i++) {
          final post = _post(0, now.add(Duration(minutes: i)));
          await db.upsert(
            HistoryRecord(
              platform: 'xhs',
              postId: 'new-$round-$i',
              postUrl: 'https://example.test/n$round$i',
              title: 'new',
              fileCount: 1,
              createdAt: post.createdAt,
              itemsJson: post.itemsJson,
              files: post.files,
            ),
          );
        }
      });
      HostBridge.historyRevision.value++;
      unawaited(page.reload());
      await pumpUntilUi(
        tester,
        description: 'the new posts are read and announced',
        ready: () => page.recordCountForTesting == _count + 2 * (round + 1) &&
          find
              .textContaining('${2 * (round + 1)} 条新内容')
              .evaluate()
              .isNotEmpty,
        frameDuration: const Duration(milliseconds: 20),
      );
      await settle(tester, frames: 40);
      expect(page.recordCountForTesting, _count + 2 * (round + 1));
      final after = page.itemPlacementForTesting(key);
      expect(after, isNotNull, reason: 'round $round: $key left the screen');
      expect(after!.$1, closeTo(before.$1, 1));
      expect(find.textContaining('${2 * (round + 1)} 条新内容'), findsOneWidget);
    }
    expect(opacityOf(find.byKey(button)), 1);
    expect(opacityOf(find.textContaining('条新内容')), 1);
    await tester.tap(find.textContaining('条新内容'));
    for (var i = 0; i < 40; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(page.scrollOffsetForTesting, 0);
    final newest = page.recordsForTesting.first;
    expect(newest.postId, startsWith('new-2'));
    expect(page.firstVisibleKeyForTesting, 'p${newest.id}');
    await settle(tester);
    expect(opacityOf(find.textContaining('条新内容')), 0);
    expect(opacityOf(find.byKey(button)), 0);
    await _close(tester);
  });

  testWidgets('one date title at a time sticks to the top', (tester) async {
    final page = await _open(tester);
    final end = _position(tester).maxScrollExtent;
    final list = tester.getTopLeft(find.byType(CustomScrollView).first).dy;
    for (var offset = 100.0; offset < end; offset += 731) {
      page.scrollToForTesting(offset);
      await tester.pump();
      final pinned = find.byType(SliverPersistentHeader).evaluate().where((e) {
        final render = e.renderObject! as RenderSliver;
        return render.geometry!.paintExtent > 0 &&
            render.constraints.scrollOffset > 0;
      }).toList();
      expect(pinned, hasLength(1));
      final box = find.descendant(
        of: find.byElementPredicate((e) => e == pinned.single),
        matching: find.byType(Text),
      );
      expect(tester.getTopLeft(box).dy, lessThan(list + 34));
    }
    await _close(tester);
  });

  testWidgets('a size learned later moves the cards once, not the page', (
    tester,
  ) async {
    final page = await _open(tester);
    // Post 2 has no size and sits above what is on screen.
    page.scrollToForTesting(2600);
    await settle(tester);
    final heights = _groupHeights(tester);
    final key = page.firstVisibleKeyForTesting!;
    final before = page.itemPlacementForTesting(key)!;
    final stored = page.recordsForTesting.firstWhere(
      (r) => r.postId == 'post-2',
    );
    await tester.runAsync(() async {
      final db = await HistoryDb.instance();
      await db.upsert(
        HistoryRecord(
          platform: stored.platform,
          postId: stored.postId,
          postUrl: stored.postUrl,
          title: stored.title,
          authorName: stored.authorName,
          fileCount: 1,
          createdAt: stored.createdAt,
          itemsJson: jsonEncode([
            {
              'type': 'image',
              'url': 'https://example.test/2.jpg',
              'width': 500,
              'height': 1000,
            },
          ]),
          files: stored.files,
        ),
      );
    });
    unawaited(page.reload());
    await pumpUntilUi(
      tester,
      description: 'the learned size changes the first group',
      ready: () => (_groupHeights(tester).first - heights.first).abs() > 1,
      frameDuration: const Duration(milliseconds: 20),
    );
    await settle(tester, frames: 40);
    expect(_groupHeights(tester).first, isNot(closeTo(heights.first, 1)));
    expect(page.itemPlacementForTesting(key)!.$1, closeTo(before.$1, 1));
    await _close(tester);
  });
}
