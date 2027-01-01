// v1.20 (build 215): badges beside the title, what counts as new content, and
// a list that stays where it is when a selection starts and ends.

import 'package:easysave/pages/history_page.dart';
import 'package:easysave/services/gallery_locator_service.dart';
import 'package:easysave/services/history_db.dart';
import 'package:easysave/widgets/favorite_star.dart';
import 'package:easysave/widgets/history_cards.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'support/pump_until_ui.dart';

const _titles = [
  '',
  '短标题',
  '标题刚好在这个宽度附近换行的一条',
  '这是一个很长很长的标题，长到两行都放不下，需要在末尾用省略号截断才能显示完整的卡片',
  'AnUnbrokenLatinTitleWithoutAnySpacesThatIsLongerThanOneLine',
];

HistoryRecord _post(
  String id, {
  String title = '标题',
  DateTime? at,
  int files = 1,
  double? ratio,
  int deleted = 0,
}) => HistoryRecord(
  platform: 'xhs',
  postId: id,
  postUrl: 'https://www.xiaohongshu.com/explore/$id',
  title: title,
  authorName: '作者',
  fileCount: files,
  createdAt: at ?? DateTime(2026, 12, 1),
  itemsJson: ratio == null
      ? null
      : '[{"type":"image","url":"a.jpg","width":${(ratio * 100).round()},"height":100}]',
  files: [
    for (var i = 1; i <= files; i++)
      HistoryFile(
        filename: '$id-$i.jpg',
        savedAt: i,
        itemIndex: i,
        mediaId: '$id-$i',
        status: i <= deleted ? FileStatus.deleted : FileStatus.found,
      ),
  ],
);

Future<void> _settle(WidgetTester tester, {int steps = 10}) async {
  for (var i = 0; i < steps; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 20)),
    );
    await tester.pump(const Duration(milliseconds: 40));
  }
}

/// Waits for real database work, then for the animations. The caller asserts.
Future<void> _until(
  WidgetTester tester,
  String description,
  bool Function() ready,
) async {
  await pumpUntilUi(
    tester,
    description: description,
    ready: ready,
    frameDuration: const Duration(milliseconds: 40),
  );
  await _settle(tester);
}

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  late HistoryDb db;

  Future<HistoryPageState> open(
    WidgetTester tester,
    List<HistoryRecord> posts, {
    String layout = 'waterfall',
    Set<String> deleted = const {},
  }) async {
    await tester.binding.setSurfaceSize(const Size(393, 851));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    HistoryDb.resetInstanceForTesting();
    SharedPreferences.setMockInitialValues({'historyLayout': layout});
    final locator = GalleryLocatorService.instance;
    locator.resetForTesting();
    locator.permissionReaderForTesting = () async => PermissionState.denied;
    locator.setScannedForTesting(
      scanned: true,
      permission: PermissionState.denied,
      assets: const [],
    );
    await tester.runAsync(() async {
      db = await HistoryDb.instance(dbPath: ':memory:');
      HistoryDb.setInstanceForTesting(db);
      for (final post in posts) {
        await db.upsert(post, userSave: true, source: 'test');
      }
      for (final id in deleted) {
        await db.delete((await db.getByPostId(id))!.id!);
      }
    });
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      locator.resetForTesting();
      HistoryDb.resetInstanceForTesting();
    });
    await tester.pumpWidget(const MaterialApp(home: HistoryPage()));
    final page = tester.state<HistoryPageState>(find.byType(HistoryPage));
    await _until(tester, 'the saved posts are read', () => page.recordCountForTesting > 0);
    return page;
  }

  group('the badges of a partly saved post', () {
    for (final (name, texts) in [
      ('cloud', ['含 12 项仅在云端']),
      ('deleted', ['含 12 个已删除']),
      ('both', ['含 12 项仅在云端', '含 12 个已删除']),
    ]) {
      testWidgets('$name: never touch the title', (tester) async {
        // 160: a column of a phone 360 wide.
        for (final width in [160.0, 176.0, 210.0]) {
          for (final ratio in [0.5, 0.75, 1.0, 2.0]) {
            for (final title in _titles) {
              for (final selecting in [false, true]) {
                await tester.pumpWidget(
                  MaterialApp(
                    home: Scaffold(
                      body: Center(
                        child: SizedBox(
                          width: width,
                          child: WaterfallPostCard(
                            record: _post('a', title: title, ratio: ratio),
                            partialBadges: [
                              for (final text in texts)
                                PartialFilesBadge(text: text),
                            ],
                            selectionMode: selecting,
                            onTap: () {},
                            onToggleFavorite: () {},
                          ),
                        ),
                      ),
                    ),
                  ),
                );
                expect(tester.takeException(), isNull);
                final shown = tester.getRect(
                  find.text(title.isEmpty ? '无标题' : title),
                );
                final card = tester.getRect(find.byType(WaterfallPostCard));
                final reason = '$width $ratio $selecting "$title"';
                for (final badge in tester.widgetList(
                  find.byType(PartialFilesBadge),
                )) {
                  final rect = tester.getRect(find.byWidget(badge));
                  expect(
                    rect.bottom,
                    lessThanOrEqualTo(shown.top),
                    reason: reason,
                  );
                  expect(
                    rect.top,
                    greaterThanOrEqualTo(card.top),
                    reason: reason,
                  );
                  expect(rect.right, lessThan(card.right), reason: reason);
                  if (!selecting) {
                    // The drawn star, not its larger tap area.
                    expect(
                      rect.overlaps(tester.getRect(find.byType(FavoriteStar))),
                      isFalse,
                      reason: reason,
                    );
                  }
                }
              }
            }
          }
        }
      });
    }

    testWidgets('the list row keeps its title free as well', (tester) async {
      final posts = [
        for (final (i, title) in _titles.indexed)
          _post(
            'p$i',
            title: title,
            files: 3,
            deleted: 1,
            at: DateTime(2026, 12, 1, 0, i),
          ),
      ];
      await open(tester, posts, layout: 'list');
      await tester.tap(find.byKey(const ValueKey('backup-status-filter')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('toggle_show_deleted')));
      await _until(
        tester, 'the badges are shown', () => find.byType(PartialFilesBadge).evaluate().isNotEmpty,
      );
      void check() {
        for (final (i, title) in _titles.indexed) {
          expect(
            tester
                .getRect(find.byKey(Key('deleted_files_badge_p$i')))
                .overlaps(
                  tester.getRect(find.text(title.isEmpty ? '无标题' : title)),
                ),
            isFalse,
            reason: title,
          );
        }
      }

      check();
      await tester.longPress(find.text('短标题'));
      await pumpUntilUi(
        tester,
        description: 'the post is selected',
        ready: () => find.text('已选 1 项').evaluate().isNotEmpty,
        frameDuration: const Duration(milliseconds: 20),
      );
      await _settle(tester);
      check();
    });
  });

  group('new content', () {
    double notice(WidgetTester tester) => tester
        .widget<AnimatedOpacity>(
          find
              .ancestor(
                of: find.byKey(const ValueKey('history_new_content_banner')),
                matching: find.byType(AnimatedOpacity),
              )
              .first,
        )
        .opacity;

    Future<void> scrollAway(WidgetTester tester, HistoryPageState page) async {
      page.scrollToForTesting(1500);
      await _settle(tester);
      expect(page.scrollOffsetForTesting, greaterThan(1000));
    }

    Future<HistoryPageState> openMany(WidgetTester tester, String layout) =>
        open(
          tester,
          layout: layout,
          [
            for (var i = 0; i < 60; i++)
              _post('p$i', at: DateTime(2026, 12, 1, 12, -i)),
          ],
          deleted: {for (var i = 0; i < 60; i += 3) 'p$i'},
        );

    for (final layout in ['waterfall', 'list']) {
      testWidgets('$layout: deleted posts and view changes are none', (
        tester,
      ) async {
        final page = await openMany(tester, layout);
        expect(page.recordCountForTesting, 40);
        Future<void> pick(String menu, Finder item) async {
          await tester.tap(find.byKey(ValueKey(menu)));
          await tester.pumpAndSettle();
          await tester.tap(item);
        }

        final toggle = find.byKey(const ValueKey('toggle_show_deleted'));
        for (final count in [60, 40, 60]) {
          await pick('backup-status-filter', toggle);
          // Away from the top before the read lands, as on a slow phone.
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 20));
          page.scrollToForTesting(1500);
          await _until(tester, 'the page lists $count posts', () => page.recordCountForTesting == count);
          expect(page.recordCountForTesting, count);
          expect(notice(tester), 0, reason: '$count');
          await scrollAway(tester, page);
          expect(notice(tester), 0, reason: '$count');
        }

        // Other filters, the order, the layout and the view.
        final steps = <Future<void> Function()>[
          () => pick('sort-menu', find.text('最早保存')),
          () => pick('canonical-platform-filter', find.text('小红书').last),
          () => tester.tap(find.byKey(const ValueKey('view_switcher_all'))),
          () => tester.tap(find.byKey(const ValueKey('view_switcher_posts'))),
        ];
        for (final (i, step) in steps.indexed) {
          await step();
          await _settle(tester);
          await scrollAway(tester, page);
          expect(notice(tester), 0, reason: 'step $i');
        }
      });
    }

    testWidgets('a new post is, also after 显示已删除 set a new baseline', (
      tester,
    ) async {
      final page = await openMany(tester, 'list');
      await tester.tap(find.byKey(const ValueKey('backup-status-filter')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('toggle_show_deleted')));
      await _until(tester, 'the deleted posts are listed', () => page.recordCountForTesting == 60);
      await scrollAway(tester, page);
      await tester.runAsync(
        () => db.upsert(
          _post('new', at: DateTime(2026, 12, 2)),
          userSave: true,
          source: 'test',
        ),
      );
      await _until(tester, 'the new post is announced', () => notice(tester) == 1);
      expect(notice(tester), 1);
      expect(find.textContaining('有 1 条新内容'), findsOneWidget);
    });

    testWidgets('a deletion that is undone is none, a new save is', (
      tester,
    ) async {
      final page = await openMany(tester, 'waterfall');
      await scrollAway(tester, page);
      final post = (await tester.runAsync(() => db.getByPostId('p1')))!;
      await tester.runAsync(() => db.delete(post.id!));
      await _until(tester, 'the deleted post is gone', () => page.recordCountForTesting == 39);
      await tester.runAsync(() => db.unhideRestoredRecord(post.id!));
      await _until(tester, 'the post is back', () => page.recordCountForTesting == 40);
      expect(page.recordCountForTesting, 40);
      expect(notice(tester), 0);

      await tester.runAsync(() => db.delete(post.id!));
      await _until(tester, 'the deleted post is gone', () => page.recordCountForTesting == 39);
      await tester.runAsync(
        () => db.upsert(
          _post('p1', at: DateTime(2026, 12, 3)),
          restoreDeleted: true,
          userSave: true,
          source: 'test',
        ),
      );
      await _until(tester, 'the new save is announced', () => notice(tester) == 1);
      expect(find.textContaining('有 1 条新内容'), findsOneWidget);
    });
  });

  group('starting and ending a selection', () {
    List<HistoryRecord> posts() => [
      for (var i = 0; i < 150; i++)
        _post(
          'p$i',
          title: _titles[i % _titles.length],
          at: DateTime(
            2026,
            12,
            1,
          ).subtract(Duration(days: i ~/ 4, minutes: i)),
        ),
    ];

    for (final layout in ['list', 'waterfall']) {
      testWidgets('$layout: every visible card keeps its place', (
        tester,
      ) async {
        final page = await open(tester, posts(), layout: layout);
        final cards = find.byType(
          layout == 'list' ? ListPostRow : WaterfallPostCard,
        );
        for (final offset in [0.0, 400.0, 3000.0, 6500.0]) {
          page.scrollToForTesting(offset);
          await _settle(tester);
          final from = page.scrollOffsetForTesting;
          Map<String, Rect> places() => {
            for (final element in cards.hitTestable().evaluate())
              (element.widget is ListPostRow
                      ? (element.widget as ListPostRow).record
                      : (element.widget as WaterfallPostCard).record)
                  .postId: tester.getRect(
                find.byElementPredicate((e) => identical(e, element)),
              ),
          };
          final before = places();
          expect(before.length, greaterThan(2));
          // A card near the top: one behind the panel is scrolled into view.
          await tester.longPress(cards.hitTestable().first);
          await tester.pump();
          for (final entry in places().entries) {
            expect(entry.value, before[entry.key] ?? entry.value);
          }
          await _settle(tester);
          expect(page.scrollOffsetForTesting, from);
          final during = places();
          expect(
            during.keys.toSet().intersection(before.keys.toSet()).length,
            greaterThan(1),
          );
          for (final entry in during.entries) {
            expect(
              entry.value,
              before[entry.key] ?? entry.value,
              reason: '$offset ${entry.key}',
            );
          }
          await tester.binding.handlePopRoute();
          await _settle(tester);
          expect(places(), before);
          expect(page.scrollOffsetForTesting, from);
        }
      });
    }

    testWidgets('search results hold the first row', (tester) async {
      final page = await open(tester, posts());
      await tester.tap(find.byTooltip('搜索'));
      await pumpUntilUi(
        tester,
        description: 'the search results are shown',
        ready: () => find.byType(ListPostRow).evaluate().isNotEmpty,
        frameDuration: const Duration(milliseconds: 20),
      );
      await _settle(tester);
      page.scrollToForTesting(3000);
      await _settle(tester);
      final first = page.firstVisibleKeyForTesting!;
      final top = page.itemPlacementForTesting(first)!.$1;
      await tester.longPress(find.byType(ListPostRow).hitTestable().at(1));
      await pumpUntilUi(
        tester,
        description: 'the post is selected',
        ready: () => find.text('已选 1 项').evaluate().isNotEmpty,
        frameDuration: const Duration(milliseconds: 20),
      );
      await _settle(tester);
      expect(page.itemPlacementForTesting(first)!.$1, closeTo(top, 1));
      await tester.binding.handlePopRoute();
      await _settle(tester);
      expect(page.itemPlacementForTesting(first)!.$1, closeTo(top, 1));
    });
  });
}
