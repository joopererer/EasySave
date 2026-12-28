// v1.20 (build 216): the tag view of the saved page, and searching a saved
// post by its link or ID.

import 'dart:async';

import 'package:easysave/core/dev_log.dart';
import 'package:easysave/pages/history_page.dart';
import 'package:easysave/services/gallery_locator_service.dart';
import 'package:easysave/services/history_db.dart';
import 'package:easysave/services/history_tag_groups.dart';
import 'package:easysave/services/network_status.dart';
import 'package:easysave/services/settings.dart';
import 'package:easysave/widgets/history_cards.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'support/pump_until_ui.dart';

const _noteId = '66aabbccddeeff0011223344';
const _noteLink = 'https://www.xiaohongshu.com/explore/$_noteId';
const _shortLink = 'https://xhslink.com/a/AbCd';

HistoryRecord _post(
  String id, {
  String platform = 'xhs',
  String? title,
  int minute = 0,
  int files = 1,
  int deleted = 0,
}) => HistoryRecord(
  platform: platform,
  postId: id,
  postUrl: platform == 'xhs'
      ? 'https://www.xiaohongshu.com/explore/$id'
      : 'https://www.instagram.com/p/$id/',
  title: title ?? '帖子 $id',
  authorName: '作者',
  fileCount: files,
  createdAt: DateTime(2026, 12, 1, 0, minute),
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

bool _shows(Finder finder) => finder.evaluate().isNotEmpty;

Finder _view(HistoryView view) =>
    find.byKey(ValueKey('view_switcher_${view.name}'));

final _tagChip = find.byKey(const ValueKey('filter_tag_tag'));

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  late HistoryDb db;
  late Map<String, int> tagIds;
  final redownloads = <String>[];

  /// [tags] maps a tag to its posts.
  Future<HistoryPageState> open(
    WidgetTester tester,
    List<HistoryRecord> posts, {
    Map<String, List<String>> tags = const {},
    Set<String> deleted = const {},
    HistoryView view = HistoryView.posts,
    Size size = const Size(393, 851),
    double textScale = 1,
    Future<String> Function(String)? resolver,
  }) async {
    await tester.binding.setSurfaceSize(size);
    addTearDown(() => tester.binding.setSurfaceSize(null));
    redownloads.clear();
    HistoryDb.resetInstanceForTesting();
    SharedPreferences.setMockInitialValues({
      'historyView': view.name,
      'historyLayout': 'list',
    });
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
      final keys = {for (final post in posts) post.postId: post.postKey};
      for (final entry in tags.entries) {
        await db.applyHistoryTagEdits(
          {for (final id in entry.value) keys[id]!},
          addIds: const {},
          removeIds: const {},
          newNames: [entry.key],
        );
      }
      tagIds = {
        for (final tag in (await db.readTagCatalog()).tags) tag.name: tag.id,
      };
      for (final id in deleted) {
        await db.delete((await db.getByPostId(id))!.id!);
      }
    });
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      locator.resetForTesting();
      NetworkStatus.instance.resetForTesting();
      HistoryDb.resetInstanceForTesting();
    });
    await tester.pumpWidget(
      MaterialApp(
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(textScaler: TextScaler.linear(textScale)),
          child: child!,
        ),
        home: HistoryPage(
          onRedownloadPost: redownloads.add,
          shortLinkResolver:
              resolver ?? (_) async => throw StateError('not expected'),
        ),
      ),
    );
    final page = tester.state<HistoryPageState>(find.byType(HistoryPage));
    await _until(
      tester,
      'the saved posts are read',
      () => page.recordCountForTesting > 0,
    );
    return page;
  }

  /// The cards in display order: the name and the count of each.
  List<(String, int)> cards(WidgetTester tester) => [
    for (final card in tester.widgetList<TagCard>(find.byType(TagCard)))
      (card.name, card.postCount),
  ];

  Finder card(String name) =>
      find.byKey(ValueKey('tag_card_${tagIds[name] ?? untaggedHistoryTagId}'));

  Future<void> openTags(WidgetTester tester) async {
    await tester.tap(_view(HistoryView.tags));
    await _until(
      tester,
      'the tag cards are shown',
      () => _shows(find.byType(TagCard)),
    );
  }

  Future<void> choose(WidgetTester tester, String menu, Finder item) async {
    await tester.tap(find.byKey(ValueKey(menu)));
    await tester.pumpAndSettle();
    await tester.tap(item);
    await tester.pumpAndSettle();
    await _settle(tester);
  }

  final samplePosts = [
    _post('a', minute: 1),
    _post('b', minute: 2),
    _post('c', minute: 3),
    _post('d', minute: 4, platform: 'instagram'),
    _post('e', minute: 5),
    _post('f', minute: 6),
  ];
  const sampleTags = {
    '旅行': ['a', 'b', 'c', 'd'],
    '美食': ['d'],
    'Art': ['b', 'c'],
    historyFavoriteTag: ['e', 'a'],
  };

  group('the tag view', () {
    testWidgets('shows 收藏 first, 未加标签 last and sorts the rest', (tester) async {
      await open(tester, samplePosts, tags: sampleTags);
      await openTags(tester);
      // e is only a favourite, f has no tag at all.
      const favorite = (historyFavoriteTag, 2), untagged = ('未加标签', 2);
      final byName = {'Art': ('Art', 2), '旅行': ('旅行', 4), '美食': ('美食', 1)};
      void expectOrder(List<String> names) => expect(cards(tester), [
        favorite,
        for (final name in names) byName[name],
        untagged,
      ]);
      expect(cards(tester).first, favorite);
      expect(cards(tester).last, untagged);
      for (final (label, names) in [
        ('帖子数 · 降序', ['旅行', 'Art', '美食']),
        ('帖子数 · 升序', ['美食', 'Art', '旅行']),
        ('名称 · 升序', ['Art', '旅行', '美食']),
        ('名称 · 降序', ['美食', '旅行', 'Art']),
      ]) {
        await choose(tester, 'tag-sort-menu', find.text(label));
        expectOrder(names);
      }
      final saved = await tester.runAsync(AppSettings.load);
      expect(saved!.tagSort, TagSort.name);
      expect(saved.tagSortDescending, isTrue);
      expect(saved.historyView, HistoryView.tags);
      expect(tester.takeException(), isNull);
    });

    testWidgets('covers are one picture of each of the four newest posts', (
      tester,
    ) async {
      await open(
        tester,
        [for (var i = 0; i < 6; i++) _post('p$i', minute: i, files: 3)],
        tags: {
          '旅行': [for (var i = 0; i < 6; i++) 'p$i'],
        },
      );
      await openTags(tester);
      final travel = tester.widget<TagCard>(card('旅行'));
      expect(travel.postCount, 6);
      expect(
        [for (final thumb in travel.thumbs) thumb.record.postId],
        ['p5', 'p4', 'p3', 'p2'],
      );
      // Every post has a tag, so there is no card for the others.
      expect(find.text('未加标签'), findsNothing);
    });

    testWidgets('a card opens its posts, and the chip clears the filter', (
      tester,
    ) async {
      final page = await open(tester, samplePosts, tags: sampleTags);
      await openTags(tester);
      for (final (name, count) in [
        ('旅行', 4),
        (historyFavoriteTag, 2),
        ('未加标签', 2),
      ]) {
        await tester.tap(card(name));
        await _settle(tester);
        expect(_shows(find.byType(TagCard)), isFalse);
        expect(page.filteredCountForTesting, count);
        expect(
          find.descendant(of: _tagChip, matching: find.textContaining(name)),
          findsOneWidget,
        );
        expect(find.textContaining('$count 个帖子 · '), findsOneWidget);
        // Back in the tag view, all cards are there again.
        await openTags(tester);
        expect(_tagChip, findsNothing);
        expect(cards(tester), hasLength(5));
      }
      await tester.tap(card('旅行'));
      await _settle(tester);
      await tester.tap(
        find.descendant(of: _tagChip, matching: find.byIcon(Icons.close)),
      );
      await _settle(tester);
      expect(_tagChip, findsNothing);
      expect(page.filteredCountForTesting, samplePosts.length);
    });

    testWidgets('platform, favourites and deleted posts change the cards', (
      tester,
    ) async {
      final page = await open(
        tester,
        samplePosts,
        tags: sampleTags,
        deleted: {'b'},
      );
      await openTags(tester);
      final all = {
        (historyFavoriteTag, 2),
        ('旅行', 3),
        ('Art', 1),
        ('美食', 1),
        ('未加标签', 2),
      };
      expect(cards(tester).toSet(), all);

      await choose(
        tester,
        'backup-status-filter',
        find.byKey(const ValueKey('toggle_show_deleted')),
      );
      await _until(
        tester,
        'the deleted post is read',
        () => page.recordCountForTesting == samplePosts.length,
      );
      expect(cards(tester).toSet(), {
        (historyFavoriteTag, 2),
        ('旅行', 4),
        ('Art', 2),
        ('美食', 1),
        ('未加标签', 2),
      });
      // The cards open what they count.
      await tester.tap(card('Art'));
      await _settle(tester);
      expect(page.filteredCountForTesting, 2);
      await openTags(tester);
      await tester.tap(
        find.descendant(
          of: find.byKey(const ValueKey('filter_tag_deleted')),
          matching: find.byIcon(Icons.close),
        ),
      );
      await _until(
        tester,
        'the deleted post is gone',
        () => page.recordCountForTesting == samplePosts.length - 1,
      );

      await choose(
        tester,
        'canonical-platform-filter',
        find.text('Instagram').last,
      );
      expect(cards(tester).toSet(), {('旅行', 1), ('美食', 1)});
      await choose(tester, 'canonical-platform-filter', find.text('全部').last);
      expect(cards(tester).toSet(), all);

      await choose(
        tester,
        'backup-status-filter',
        find.byKey(const ValueKey('toggle_only_favorites')),
      );
      expect(cards(tester), [(historyFavoriteTag, 2), ('旅行', 1), ('未加标签', 1)]);
    });

    testWidgets('a long press renames, merges and deletes', (tester) async {
      await open(tester, samplePosts, tags: sampleTags);
      await openTags(tester);

      Future<void> act(String name, String action) async {
        await tester.longPress(card(name));
        await _until(
          tester,
          'the menu is open',
          () => _shows(find.byKey(ValueKey('tag_action_$action'))),
        );
        await tester.tap(find.byKey(ValueKey('tag_action_$action')));
        await tester.pumpAndSettle();
      }

      Future<void> untilCards(Set<(String, int)> expected) async {
        await _until(
          tester,
          'the cards follow the change',
          () => cards(tester).toSet().containsAll(expected),
        );
        expect(cards(tester).toSet(), expected);
      }

      await act('旅行', 'rename');
      final input = find.byKey(const ValueKey('tag_rename_input'));
      expect(find.text('修改后会更新 4 个帖子'), findsOneWidget);
      await tester.enterText(input, historyFavoriteTag);
      await tester.pump();
      await tester.tap(find.text('合并'));
      await tester.pump();
      expect(find.textContaining('「收藏」是内置标签'), findsWidgets);
      await tester.enterText(input, 'a#b');
      await tester.pump();
      await tester.tap(find.text('保存'));
      await tester.pump();
      expect(find.textContaining('名称须为 1–20 个字'), findsOneWidget);
      await tester.enterText(input, '出行');
      await tester.pump();
      await tester.tap(find.text('保存'));
      const favorite = (historyFavoriteTag, 2), untagged = ('未加标签', 2);
      await untilCards({favorite, ('出行', 4), ('Art', 2), ('美食', 1), untagged});

      await act('Art', 'merge');
      expect(
        find.byKey(ValueKey('tag_merge_target_${tagIds[historyFavoriteTag]}')),
        findsNothing,
      );
      await tester.tap(
        find.byKey(ValueKey('tag_merge_target_${tagIds['美食']}')),
      );
      await tester.pumpAndSettle();
      expect(find.text('把「Art」合并到「美食」？合并后共 3 个帖子。'), findsOneWidget);
      await tester.tap(find.text('合并'));
      await untilCards({favorite, ('出行', 4), ('美食', 3), untagged});

      await act('美食', 'delete');
      expect(find.text('删除「美食」，并从所有帖子中移除该标签？'), findsOneWidget);
      await tester.tap(find.text('删除'));
      await untilCards({favorite, ('出行', 4), untagged});
    });

    testWidgets('the built-in cards cannot be edited', (tester) async {
      await open(tester, samplePosts, tags: sampleTags);
      await openTags(tester);
      await tester.longPress(card(historyFavoriteTag));
      await _until(
        tester,
        'the notice is shown',
        () => _shows(find.text('内置标签，不能编辑')),
      );
      expect(find.byKey(const ValueKey('tag_action_rename')), findsNothing);
      expect(tester.widget<TagCard>(card('未加标签')).onLongPress, isNull);
    });

    testWidgets('each view keeps its place', (tester) async {
      final page = await open(
        tester,
        [for (var i = 0; i < 40; i++) _post('p$i', minute: i)],
        tags: {
          for (var i = 0; i < 20; i++) '标签$i': ['p$i'],
        },
      );
      await openTags(tester);
      page.scrollToForTesting(700);
      await _settle(tester, steps: 3);
      final offset = page.scrollOffsetForTesting;
      expect(offset, greaterThan(0));
      await tester.tap(_view(HistoryView.posts));
      await _settle(tester);
      expect(page.scrollOffsetForTesting, 0);
      await openTags(tester);
      expect(page.scrollOffsetForTesting, moreOrLessEquals(offset, epsilon: 1));
      // Opening a card and coming back as well.
      await tester.tap(find.byType(TagCard).hitTestable().first);
      await _settle(tester);
      expect(_tagChip, findsOneWidget);
      expect(page.scrollOffsetForTesting, 0);
      await openTags(tester);
      expect(page.scrollOffsetForTesting, moreOrLessEquals(offset, epsilon: 1));
    });

    testWidgets('a large history is grouped in the background', (tester) async {
      await open(
        tester,
        [for (var i = 0; i < 150; i++) _post('p$i', minute: i)],
        tags: {
          '旅行': [for (var i = 0; i < 120; i++) 'p$i'],
        },
        view: HistoryView.tags,
      );
      await _until(
        tester,
        'the tag cards are shown',
        () => _shows(find.byType(TagCard)),
      );
      expect(cards(tester), [('旅行', 120), ('未加标签', 30)]);
      expect(tester.takeException(), isNull);
    });

    for (final scale in [1.0, 1.3]) {
      testWidgets('the switcher fits 360 dp at font scale $scale', (
        tester,
      ) async {
        await open(
          tester,
          [
            for (final post in samplePosts)
              if (post.platform == 'xhs') post,
          ],
          tags: const {
            '旅行': ['a', 'b'],
            historyFavoriteTag: ['c'],
          },
          size: const Size(360, 780),
          textScale: scale,
        );
        expect(tester.takeException(), isNull);
        await openTags(tester);
        expect(tester.takeException(), isNull);
        final upload = tester.getRect(
          find.byKey(const Key('upload_queue_button')),
        );
        for (final (view, label) in [
          (HistoryView.posts, '帖子'),
          (HistoryView.all, '全部'),
          (HistoryView.creators, '创作者'),
          (HistoryView.tags, '标签'),
        ]) {
          final text = find.descendant(
            of: _view(view),
            matching: find.text(label),
          );
          final paragraph = tester.renderObject<RenderParagraph>(
            find.descendant(of: text, matching: find.byType(RichText)),
          );
          expect(paragraph.didExceedMaxLines, isFalse);
          expect(
            paragraph.getMaxIntrinsicWidth(double.infinity),
            lessThanOrEqualTo(paragraph.size.width + 0.01),
            reason: label,
          );
          final rect = tester.getRect(text);
          // Shown at its own size, not shrunk to fit.
          expect(rect.width, moreOrLessEquals(paragraph.size.width));
          expect(rect.left, greaterThanOrEqualTo(16));
          expect(rect.right, lessThan(upload.left));
        }
        expect(
          tester.getRect(find.byKey(const Key('download_queue_button'))).right,
          lessThanOrEqualTo(360),
        );
      });
    }
  });

  group('searching a link or ID', () {
    Future<void> search(WidgetTester tester, String input) async {
      if (!_shows(find.byType(TextField))) {
        await tester.tap(find.byTooltip('搜索'));
        await tester.pump();
      }
      await tester.enterText(find.byType(TextField), input);
      await tester.pump(const Duration(milliseconds: 250));
      await _settle(tester);
    }

    Finder row(String title) => find.byWidgetPredicate(
      (widget) => widget is ListPostRow && widget.record.title == title,
    );

    testWidgets('finds the post in spite of the filters', (tester) async {
      final page = await open(tester, [
        _post(_noteId, title: '目标'),
        _post('DAbc_1-x', platform: 'instagram', title: '别的', minute: 1),
      ]);
      await choose(
        tester,
        'canonical-platform-filter',
        find.text('Instagram').last,
      );
      expect(page.filteredCountForTesting, 1);
      for (final input in [_noteLink, '$_noteLink?xsec_token=1', _noteId]) {
        await search(tester, input);
        expect(row('目标'), findsOneWidget, reason: input);
        expect(find.byType(ListPostRow), findsOneWidget);
        expect(find.text('重新下载'), findsNothing);
      }
      // A word still obeys the filter.
      await search(tester, '目标');
      expect(page.filteredCountForTesting, 0);
      expect(find.text('没有找到匹配的记录'), findsOneWidget);
    });

    testWidgets('a word that is also an ID keeps its text results', (
      tester,
    ) async {
      await open(tester, [
        _post('Summer1', platform: 'instagram', title: '按 ID'),
        _post('other', title: 'my summer1 trip', minute: 9),
      ]);
      await search(tester, 'Summer1');
      expect(find.byType(ListPostRow), findsNWidgets(2));
      expect(
        tester.getTopLeft(row('按 ID')).dy,
        lessThan(tester.getTopLeft(row('my summer1 trip')).dy),
      );
      await search(tester, 'summer');
      expect(find.byType(ListPostRow), findsNWidgets(2));
      await search(tester, 'trip');
      expect(find.byType(ListPostRow), findsOneWidget);
    });

    testWidgets('shows a deleted post with its actions', (tester) async {
      final page = await open(
        tester,
        [_post(_noteId, title: '已删的帖子'), _post('keep', minute: 1)],
        deleted: {_noteId},
      );
      expect(page.recordCountForTesting, 1);
      for (final view in [HistoryView.posts, HistoryView.all]) {
        await search(tester, _noteLink);
        await tester.tap(_view(view));
        await _settle(tester);
        expect(row('已删的帖子'), findsOneWidget);
        expect(
          find.byKey(const Key('search_deleted_$_noteId')),
          findsOneWidget,
        );
        expect(find.byKey(const Key('unhide_post_$_noteId')), findsOneWidget);
        await tester.tap(find.byKey(const Key('search_redownload_$_noteId')));
        expect(redownloads, [_noteLink]);
        redownloads.clear();
        // It is not in the loaded list, so it cannot be selected.
        await tester.longPress(row('已删的帖子'));
        await _settle(tester, steps: 3);
        expect(find.textContaining('已选'), findsNothing);
      }
      // A word does not bring it back.
      await search(tester, '已删的帖子');
      expect(find.byType(ListPostRow), findsNothing);
    });

    testWidgets('a restored post turns back into a normal result', (
      tester,
    ) async {
      await open(
        tester,
        [_post(_noteId, title: '找回我'), _post('keep', minute: 1)],
        deleted: {_noteId},
      );
      await search(tester, _noteId);
      final mark = find.byKey(const Key('search_deleted_$_noteId'));
      expect(mark, findsOneWidget);
      await tester.runAsync(
        () => db.upsert(
          _post(_noteId, title: '找回我'),
          userSave: true,
          restoreDeleted: true,
          source: 'test',
        ),
      );
      await _until(tester, 'the post is saved again', () => !_shows(mark));
      expect(row('找回我'), findsOneWidget);
      expect(find.text('重新下载'), findsNothing);
    });

    testWidgets('says that some files of a post are deleted', (tester) async {
      await open(tester, [_post(_noteId, title: '部分', files: 3, deleted: 1)]);
      await search(tester, _noteId);
      expect(find.text('含 1 个已删除'), findsOneWidget);
      expect(find.text('重新下载'), findsOneWidget);
      expect(find.byKey(const Key('search_deleted_$_noteId')), findsNothing);
    });

    testWidgets('an unknown post can be parsed when there is a link', (
      tester,
    ) async {
      await open(tester, [_post('keep')]);
      await search(tester, _noteId);
      expect(find.text('没有保存过这个帖子'), findsOneWidget);
      expect(find.text('解析这个链接'), findsNothing);
      await search(tester, _noteLink);
      expect(find.text('没有保存过这个帖子'), findsOneWidget);
      await tester.tap(find.text('解析这个链接'));
      expect(redownloads, [_noteLink]);
    });

    testWidgets('a post deleted for good is not called unknown', (
      tester,
    ) async {
      await open(tester, [_post(_noteId), _post('keep')], deleted: {_noteId});
      await tester.runAsync(() async {
        final record = await db.findPostsById(_noteId);
        await db.delete(record.single.id!);
      });
      await search(tester, _noteLink);
      expect(find.text('这个帖子的记录已彻底删除'), findsOneWidget);
      expect(find.text('解析这个链接'), findsOneWidget);
      await search(tester, _noteId);
      expect(find.text('这个帖子的记录已彻底删除'), findsOneWidget);
      expect(find.text('解析这个链接'), findsNothing);
    });

    testWidgets('a short link needs the network only once', (tester) async {
      final answer = Completer<String>();
      await open(tester, [
        _post(_noteId, title: '短链目标'),
        _post('keep', minute: 1),
      ], resolver: (_) => answer.future);
      NetworkStatus.instance.setOnlineForTesting(false);
      await search(tester, _shortLink);
      expect(find.text('需要联网才能识别短链接'), findsOneWidget);
      expect(tester.takeException(), isNull);

      NetworkStatus.instance.setOnlineForTesting(true);
      await tester.tap(find.text('重试'));
      await tester.pump(const Duration(milliseconds: 250));
      await _until(
        tester,
        'the link is being opened',
        () => _shows(find.text('正在识别短链接…')),
      );
      answer.complete(_noteLink);
      await _until(tester, 'the post is found', () => _shows(row('短链目标')));

      NetworkStatus.instance.setOnlineForTesting(false);
      await search(tester, '');
      await search(tester, _shortLink);
      expect(row('短链目标'), findsOneWidget);
    });

    testWidgets('a short link that cannot be opened can be parsed', (
      tester,
    ) async {
      await open(tester, [
        _post('keep'),
      ], resolver: (_) async => throw TimeoutException('slow'));
      NetworkStatus.instance.setOnlineForTesting(true);
      await search(tester, _shortLink);
      expect(find.text('短链接暂时无法识别'), findsOneWidget);
      expect(find.text('重试'), findsOneWidget);
      await tester.tap(find.text('解析这个链接'));
      expect(redownloads, [_shortLink]);
    });

    testWidgets('an older answer does not replace a newer search', (
      tester,
    ) async {
      final answer = Completer<String>();
      await open(tester, [
        _post(_noteId, title: '慢'),
        _post('keep', title: '快', minute: 1),
      ], resolver: (_) => answer.future);
      NetworkStatus.instance.setOnlineForTesting(true);
      await search(tester, _shortLink);
      await search(tester, '快');
      answer.complete(_noteLink);
      await _settle(tester);
      expect(row('快'), findsOneWidget);
      expect(find.byType(ListPostRow), findsOneWidget);
    });

    testWidgets('the log has no link, ID or word', (tester) async {
      await open(tester, [_post(_noteId, title: '秘密标题')]);
      DevLog.resetRecentForTesting();
      NetworkStatus.instance.setOnlineForTesting(false);
      for (final input in [_noteLink, _noteId, _shortLink, '秘密标题']) {
        await search(tester, input);
      }
      final searches = [
        for (final line in DevLog.recentLines(4000))
          if (line.contains('search platform=')) line,
      ];
      expect(searches, hasLength(4));
      for (final (i, kind) in ['link', 'id', 'short_link', 'text'].indexed) {
        expect(searches[i], contains('match=$kind results='));
      }
      final log = DevLog.recentLines(4000).join('\n');
      for (final secret in [_noteId, _shortLink, 'AbCd', '秘密标题']) {
        expect(log, isNot(contains(secret)));
      }
    });
  });
}
