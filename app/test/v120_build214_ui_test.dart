// v1.20 (build 214): the star on cards, in the viewer, in selections, filters
// and release dialogs.

import 'package:easysave/models/history_selection_model.dart';
import 'package:easysave/pages/history_page.dart' show HistoryPage;
import 'package:easysave/pages/tag_management_page.dart';
import 'package:easysave/services/gallery_locator_service.dart';
import 'package:easysave/services/history_db.dart';
import 'package:easysave/services/selection_bar_style.dart';
import 'package:easysave/theme/app_theme.dart';
import 'package:easysave/widgets/download_tags.dart';
import 'package:easysave/widgets/favorite_star.dart';
import 'package:easysave/widgets/free_space_sheet.dart';
import 'package:easysave/widgets/gallery_browser.dart';
import 'package:easysave/widgets/history_cards.dart';
import 'package:easysave/widgets/history_selection_bars.dart';
import 'package:easysave/widgets/tag_batch_sheet.dart';
import 'package:easysave/widgets/tag_capsule.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'support/pump_until_ui.dart';

HistoryRecord _post(String id, {int files = 1}) => HistoryRecord(
  platform: 'xhs',
  postId: id,
  postUrl: 'https://www.xiaohongshu.com/explore/$id',
  title: '帖子 $id，标题写得很长，长到卡片上一行放不下，需要第二行才能写完',
  fileCount: files,
  createdAt: DateTime(2026, 12, 12),
  files: [
    for (var i = 1; i <= files; i++)
      HistoryFile(
        filename: '$id-$i.jpg',
        savedAt: i,
        itemIndex: i,
        mediaId: '$id-$i',
        status: FileStatus.found,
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

/// Waits for a change that depends on real database work, then lets the
/// animations finish. The caller still asserts the result.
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
  late List<String> haptics;

  Future<Map<String, int>> open(
    WidgetTester tester, {
    List<String> posts = const ['A', 'B', 'C'],
    Set<String> favorites = const {},
    Map<String, Object> prefs = const {},
    int files = 1,
  }) async {
    // Tall enough for every card to be built.
    await tester.binding.setSurfaceSize(const Size(420, 1500));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    HistoryDb.resetInstanceForTesting();
    SharedPreferences.setMockInitialValues(prefs);
    final locator = GalleryLocatorService.instance;
    locator.resetForTesting();
    locator.permissionReaderForTesting = () async => PermissionState.denied;
    locator.setScannedForTesting(
      scanned: true,
      permission: PermissionState.denied,
      assets: const [],
    );
    haptics = [];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'HapticFeedback.vibrate') {
          haptics.add('${call.arguments}');
        }
        return null;
      },
    );
    final ids = <String, int>{};
    await tester.runAsync(() async {
      db = await HistoryDb.instance(dbPath: ':memory:');
      HistoryDb.setInstanceForTesting(db);
      for (final id in posts) {
        await db.upsert(_post(id, files: files));
        ids[id] = (await db.getByPostId(id))!.id!;
      }
      if (favorites.isNotEmpty) {
        await db.setHistoryFavorite({
          for (final id in favorites) 'xhs:$id',
        }, favorite: true);
      }
    });
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      );
      GalleryLocatorService.instance.resetForTesting();
      SelectionBarStyleController.set(SelectionBarStyleController.defaultStyle);
      HistoryDb.resetInstanceForTesting();
    });
    return ids;
  }

  Future<void> openPage(WidgetTester tester) async {
    await tester.pumpWidget(const MaterialApp(home: HistoryPage()));
    await _until(
      tester, 'the saved posts are shown', () => find.byType(FavoriteStarButton).evaluate().isNotEmpty,
    );
  }

  Future<Set<String>> marked(WidgetTester tester) async =>
      (await tester.runAsync(db.favoritePostKeys))!;
  Finder star(int? id) => find.byKey(ValueKey('favorite_$id'));
  bool filled(WidgetTester tester, int? id) =>
      tester.widget<FavoriteStarButton>(star(id)).favorite;

  bool shows(String text) => find.text(text).evaluate().isNotEmpty;
  bool starIs(WidgetTester tester, int? id, bool on) =>
      star(id).evaluate().isNotEmpty && filled(tester, id) == on;

  for (final layout in ['waterfall', 'list']) {
    testWidgets('$layout: the star toggles, vibrates and can be undone', (
      tester,
    ) async {
      final ids = await open(tester, prefs: {'historyLayout': layout});
      await openPage(tester);
      expect(
        find.byType(layout == 'list' ? ListPostRow : WaterfallPostCard),
        findsNWidgets(3),
      );
      Future<void> tap(Finder target, bool on, [String? notice]) async {
        await tester.tap(target);
        await _until(
          tester, 'the star is ${on ? 'set' : 'cleared'}', () =>
              starIs(tester, ids['A'], on) && (notice == null || shows(notice)),
        );
      }

      expect(filled(tester, ids['A']), isFalse);
      await tap(star(ids['A']), true, '已收藏');
      expect(haptics, ['HapticFeedbackType.lightImpact']);
      expect(find.byType(GalleryBrowserPage), findsNothing);
      expect(await marked(tester), {'xhs:A'});
      expect(filled(tester, ids['A']), isTrue);
      expect(find.text('已收藏'), findsOneWidget);

      await tap(find.text('撤销'), false);
      expect(await marked(tester), isEmpty);
      expect(filled(tester, ids['A']), isFalse);

      await tap(star(ids['A']), true, '已收藏');
      await tap(star(ids['A']), false, '已取消收藏');
      expect(find.text('已取消收藏'), findsOneWidget);
      expect(find.text('已收藏'), findsNothing, reason: 'notices never queue');
      await tap(find.text('撤销'), true);
      expect(await marked(tester), {'xhs:A'});
      await tester.pump(const Duration(seconds: 5));
      await _settle(tester);
      expect(find.byType(SnackBar), findsNothing);
    });
  }

  testWidgets('the star area and the card never take each other\'s taps', (
    tester,
  ) async {
    var opened = 0, toggled = 0, pressed = 0;
    Future<void> check(Widget card) async {
      opened = toggled = pressed = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: Center(child: SizedBox(width: 340, child: card))),
        ),
      );
      final area = tester.getRect(find.byType(FavoriteStarButton));
      expect(area.shortestSide, greaterThanOrEqualTo(40));
      for (final at in [
        area.center,
        area.topLeft + const Offset(1, 1),
        area.topRight + const Offset(-1, 1),
        area.bottomLeft + const Offset(1, -1),
      ]) {
        await tester.tapAt(at);
        await tester.pump(const Duration(milliseconds: 400));
      }
      expect((opened, toggled), (0, 4));
      for (final at in [
        area.topLeft - const Offset(3, -20),
        area.topRight - const Offset(20, 3),
      ]) {
        await tester.tapAt(at);
        await tester.pump(const Duration(milliseconds: 400));
      }
      expect((opened, toggled), (2, 4));
      await tester.longPressAt(area.center);
      expect((pressed, toggled), (1, 4), reason: 'a long press still selects');
    }

    await check(
      WaterfallPostCard(
        record: _post('A'),
        onTap: () => opened++,
        onLongPress: () => pressed++,
        onToggleFavorite: () => toggled++,
      ),
    );
    final title = tester.getRect(find.textContaining('帖子 A'));
    expect(
      title.overlaps(tester.getRect(find.byType(FavoriteStarButton))),
      isFalse,
    );
    await check(
      ListPostRow(
        record: _post('A'),
        onTap: () => opened++,
        onLongPress: () => pressed++,
        onReparse: () {},
        onOpenOriginal: () {},
        onToggleFavorite: () => toggled++,
      ),
    );
    final area = tester.getRect(find.byType(FavoriteStarButton));
    for (final tip in ['重新解析', '打开原帖']) {
      expect(area.overlaps(tester.getRect(find.byTooltip(tip))), isFalse);
    }
  });

  testWidgets('no star while downloading or selecting', (tester) async {
    for (final (progress, selecting) in [(0.5, false), (null, true)]) {
      for (final card in [
        WaterfallPostCard(
          record: _post('A'),
          onTap: () {},
          favorite: true,
          downloadProgress: progress,
          selectionMode: selecting,
          onToggleFavorite: () {},
        ),
        ListPostRow(
          record: _post('A'),
          onTap: () {},
          onReparse: () {},
          onOpenOriginal: () {},
          favorite: true,
          downloadProgress: progress,
          selectionMode: selecting,
          onToggleFavorite: () {},
        ),
      ]) {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Center(child: SizedBox(width: 340, child: card)),
            ),
          ),
        );
        expect(find.byType(FavoriteStarButton), findsNothing);
      }
    }
  });

  testWidgets('favourites are not part of the number on the card', (
    tester,
  ) async {
    final ids = await open(tester, posts: ['A'], favorites: {'A'});
    await openPage(tester);
    expect(filled(tester, ids['A']), isTrue);
    WaterfallPostCard card() =>
        tester.widget<WaterfallPostCard>(find.byType(WaterfallPostCard));
    expect(card().tagCount, 0);
    await tester.runAsync(
      () => db.applyHistoryTagEdits(
        {'xhs:A'},
        addIds: {},
        removeIds: {},
        newNames: ['旅行'],
      ),
    );
    await pumpUntilUi(
      tester,
      description: 'the tag count is shown',
      ready: () => card().tagCount == 1,
      frameDuration: const Duration(milliseconds: 20),
    );
    await _settle(tester);
    expect(card().tagCount, 1);
  });

  testWidgets('a batch marks, unmarks and undoes only what it changed', (
    tester,
  ) async {
    final ids = await open(tester, favorites: {'B'});
    await openPage(tester);
    Future<void> selectAll() async {
      await tester.longPress(find.byKey(ValueKey('wf-${ids['A']}')));
      await pumpUntilUi(
        tester,
        description: 'selecting hides the stars',
        ready: () => find.byType(FavoriteStarButton).evaluate().isEmpty,
        frameDuration: const Duration(milliseconds: 20),
      );
      await _settle(tester);
      for (final id in ['B', 'C']) {
        await tester.tap(find.byKey(ValueKey('wf-${ids[id]}')));
        await _settle(tester, steps: 3);
      }
    }

    final action = find.byKey(const Key('selection_action_favorite'));
    await selectAll();
    expect(find.byType(FavoriteStarButton), findsNothing);
    expect(
      find.descendant(of: action, matching: find.text('收藏')),
      findsOneWidget,
    );
    await tester.tap(action);
    await _until(
      tester, 'the batch is marked', () => shows('撤销') && starIs(tester, ids['A'], true),
    );
    expect(await marked(tester), {'xhs:A', 'xhs:B', 'xhs:C'});
    expect(find.textContaining('已收藏 '), findsOneWidget);
    await tester.tap(find.text('撤销'));
    await _until(tester, 'the batch is undone', () => starIs(tester, ids['A'], false));
    expect(await marked(tester), {'xhs:B'});

    await tester.runAsync(
      () => db.setHistoryFavorite({'xhs:A', 'xhs:C'}, favorite: true),
    );
    await _until(tester, 'the marks reach the page', () => starIs(tester, ids['A'], true));
    await selectAll();
    expect(
      find.descendant(of: action, matching: find.text('取消收藏')),
      findsOneWidget,
    );
    await tester.tap(action);
    await _until(tester, 'the batch is unmarked', () => shows('已取消收藏 3 个帖子'));
    expect(await marked(tester), isEmpty);
    expect(find.text('已取消收藏 3 个帖子'), findsOneWidget);
  });

  testWidgets('nine actions keep the panel two rows high, delete last', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(360, 740));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    HistorySelectionModel model({required bool favorite}) =>
        HistorySelectionModel.fromIndices(
          totalSelectedCount: 2,
          postMode: true,
          showDeleted: true,
          shareIndices: const [0, 1],
          backupIndices: const [0, 1],
          freeSpaceIndices: const [0, 1],
          downloadIndices: const [0, 1],
          redownloadIndices: const [0, 1],
          recoverDeletedIndices: const [0, 1],
          favoriteIndices: favorite ? const [0, 1] : null,
        );
    double height = 0;
    for (final favorite in [false, true]) {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            bottomNavigationBar: PanelSelectionBar(
              model: model(favorite: favorite),
              grid: true,
              onAction: (_) {},
            ),
          ),
        ),
      );
      final now = tester.getSize(find.byType(PanelSelectionBar)).height;
      if (favorite) expect(now, height);
      height = now;
      expect(tester.takeException(), isNull);
    }
    final all = model(favorite: true).allActions;
    expect(all, hasLength(9));
    for (final item in all) {
      expect(find.byKey(Key('selection_action_${item.kind.name}')), findsOneWidget);
    }
    expect(all[all.length - 2].kind, HistorySelectionActionKind.tag);
    expect(all.last.kind, HistorySelectionActionKind.delete);
  });

  testWidgets('只看收藏 filters every view and follows changes', (tester) async {
    final ids = await open(tester, favorites: {'B'}, files: 2);
    await openPage(tester);
    await tester.tap(find.byKey(const ValueKey('backup-status-filter')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('toggle_only_favorites')));
    await pumpUntilUi(
      tester,
      description: 'only the favourite is shown',
      ready: () => find.byType(WaterfallPostCard).evaluate().length == 1,
      frameDuration: const Duration(milliseconds: 20),
    );
    await _settle(tester);
    expect(find.byType(WaterfallPostCard), findsOneWidget);
    expect(find.byKey(ValueKey('wf-${ids['B']}')), findsOneWidget);
    expect(find.byKey(const ValueKey('filter_tag_favorites')), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('view_switcher_all')));
    await pumpUntilUi(
      tester,
      description: 'the media of the favourite are shown',
      ready: () => find.byType(AllMediaCard).evaluate().length == 2,
      frameDuration: const Duration(milliseconds: 20),
    );
    await _settle(tester);
    expect(find.byType(AllMediaCard), findsNWidgets(2));
    for (final card in tester.widgetList<AllMediaCard>(
      find.byType(AllMediaCard),
    )) {
      expect(card.favorite, isTrue);
    }
    // Shown only: a tap on this star opens the picture.
    expect(find.byType(FavoriteStarButton), findsNothing);
    expect(find.byType(FavoriteStar), findsNWidgets(2));

    await tester.tap(find.byKey(const ValueKey('view_switcher_posts')));
    await pumpUntilUi(
      tester,
      description: 'the favourite is shown again',
      ready: () => star(ids['B']).evaluate().isNotEmpty,
      frameDuration: const Duration(milliseconds: 20),
    );
    await _settle(tester);
    await tester.tap(star(ids['B']));
    await _until(
      tester, 'the post leaves the list', () => shows('撤销') && star(ids['B']).evaluate().isEmpty,
    );
    expect(find.byType(WaterfallPostCard), findsNothing);
    await tester.tap(find.text('撤销'));
    await _until(tester, 'the post is back', () => starIs(tester, ids['B'], true));
    expect(find.byKey(ValueKey('wf-${ids['B']}')), findsOneWidget);

    await tester.tap(
      find.descendant(
        of: find.byKey(const ValueKey('filter_tag_favorites')),
        matching: find.byIcon(Icons.close),
      ),
    );
    await pumpUntilUi(
      tester,
      description: 'every post is shown again',
      ready: () => find.byType(WaterfallPostCard).evaluate().length == 3,
      frameDuration: const Duration(milliseconds: 20),
    );
    await _settle(tester);
    expect(find.byType(WaterfallPostCard), findsNWidgets(3));
  });

  testWidgets('a mark written by another engine shows after its refresh', (
    tester,
  ) async {
    final ids = await open(tester);
    await openPage(tester);
    await tester.runAsync(
      () => db.appendDownloadTags(
        'xhs:A',
        'batch',
        DownloadTagDraft.fromChoices(['收藏']),
      ),
    );
    await _until(tester, 'the mark of the other engine is shown', () => starIs(tester, ids['A'], true));
    expect(filled(tester, ids['A']), isTrue);
  });

  testWidgets('the viewer has the star left of the tags', (tester) async {
    await open(tester, posts: ['A']);
    final record = (await tester.runAsync(() => db.getByPostId('A')))!;
    await tester.pumpWidget(
      MaterialApp(
        home: GalleryBrowserPage(
          items: [
            GalleryBrowserItem(index: 0, itemIndex: 1, type: 'image', url: ''),
          ],
          initialIndex: 0,
          authorName: '',
          title: '',
          platform: 'xhs',
          postUrl: record.postUrl,
          tagPost: record,
        ),
      ),
    );
    await pumpUntilUi(
      tester,
      description: 'the star is shown',
      ready: () =>
          find.byKey(const ValueKey('gallery_favorite')).evaluate().isNotEmpty,
      frameDuration: const Duration(milliseconds: 20),
    );
    await _settle(tester);
    final button = find.byKey(const ValueKey('gallery_favorite'));
    final tags = find.byKey(const ValueKey('gallery_edit_tags'));
    expect(
      tester.getRect(button).right,
      lessThanOrEqualTo(tester.getRect(tags).left),
    );
    bool on() => tester.widget<FavoriteStarButton>(button).favorite;
    await tester.tap(button);
    await _until(tester, 'the star is set', () => on() && shows('撤销'));
    expect(await marked(tester), {'xhs:A'});
    expect(tester.widget<FavoriteStarButton>(button).favorite, isTrue);
    expect(find.text('已收藏'), findsOneWidget);
    expect(find.byTooltip('标签'), findsOneWidget, reason: 'not counted');
    await tester.tap(find.text('撤销'));
    await _until(tester, 'the star is cleared', () => !on());
    expect(tester.widget<FavoriteStarButton>(button).favorite, isFalse);
  });

  testWidgets('the tag sheet starts with 收藏 before it exists', (tester) async {
    await open(tester, posts: ['A']);
    await tester.runAsync(() => db.createHistoryTag('旅行'));
    final record = (await tester.runAsync(() => db.getByPostId('A')))!;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => TagBatchSheet.show(context, [record]),
              child: const Text('打开'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开'));
    await pumpUntilUi(
      tester,
      description: 'the tag sheet has read the tags',
      ready: () => find.byType(TagCapsule).evaluate().isNotEmpty,
      frameDuration: const Duration(milliseconds: 20),
    );
    await _settle(tester);
    final capsules = tester
        .widgetList<TagCapsule>(find.byType(TagCapsule))
        .toList();
    expect(capsules.map((c) => c.name), ['收藏', '旅行']);
    expect(capsules.map((c) => c.star), [true, false]);
    await tester.tap(find.byKey(const ValueKey('tag_batch_favorite')));
    await tester.pump();
    await tester.tap(find.text('完成'));
    await pumpUntilUi(
      tester,
      description: 'the tag sheet is saved and closed',
      ready: () => find.byType(TagBatchSheet).evaluate().isEmpty,
      frameDuration: const Duration(milliseconds: 20),
    );
    await _settle(tester);
    expect(await marked(tester), {'xhs:A'});
  });

  testWidgets('the download page offers 收藏 first', (tester) async {
    var choices = <Object>[];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: StatefulBuilder(
            builder: (context, refresh) => DownloadConfirmation(
              catalog: const HistoryTagCatalog(
                tags: [
                  HistoryTag(
                    id: 7,
                    name: '旅行',
                    normalizedName: '旅行',
                    lastUsedAt: 5,
                  ),
                ],
              ),
              postKey: 'xhs:A',
              choices: choices,
              onChanged: (next) => refresh(() => choices = next),
              count: 1,
              saving: false,
              onSave: () {},
            ),
          ),
        ),
      ),
    );
    expect(
      tester.widgetList<TagCapsule>(find.byType(TagCapsule)).map((c) => c.name),
      ['收藏', '旅行'],
    );
    await tester.tap(find.text('收藏'));
    await tester.pump();
    expect(DownloadTagDraft.fromChoices(choices).newTagNames, ['收藏']);
  });

  testWidgets('tag management cannot change 收藏 or take its name', (
    tester,
  ) async {
    await open(tester, posts: ['A'], favorites: {'A'});
    await tester.runAsync(() => db.createHistoryTag('旅行'));
    await tester.pumpWidget(
      MaterialApp(home: TagManagementPage(database: db)),
    );
    await pumpUntilUi(
      tester,
      description: 'the tags are listed',
      ready: () => find.text('内置').evaluate().isNotEmpty,
      frameDuration: const Duration(milliseconds: 20),
    );
    await _settle(tester);
    expect(find.text('内置'), findsOneWidget);
    expect(find.text('重命名'), findsOneWidget);
    expect(find.text('删除'), findsOneWidget);
    await tester.tap(find.text('重命名'));
    await tester.pump();
    await tester.enterText(
      find.byKey(const ValueKey('rename_history_tag_input')),
      '收藏',
    );
    await tester.pump();
    expect(find.textContaining('「收藏」是内置标签'), findsOneWidget);
    await tester.tap(find.text('合并'));
    // The name is taken: nothing reports a merge that does not happen.
    await _settle(tester);
    final names = (await tester.runAsync(db.readTagCatalog))!.tags;
    expect(names.map((t) => t.name), ['收藏', '旅行']);
  });

  testWidgets('a manual release says how much is a favourite', (tester) async {
    bool? answer;
    Future<void> ask(int favorites) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => TextButton(
              onPressed: () async => answer = await showFreeSpaceConfirmDialog(
                context,
                fileCount: 5,
                estimatedBytes: 100,
                favoriteFiles: favorites,
              ),
              child: const Text('释放空间'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('释放空间'));
      await tester.pumpAndSettle();
    }

    await ask(2);
    expect(find.text('其中 2 个文件属于已收藏的帖子'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(answer, isFalse);
    await ask(0);
    expect(find.textContaining('已收藏的帖子'), findsNothing);
    await tester.tap(find.widgetWithText(FilledButton, '释放'));
    await tester.pumpAndSettle();
    expect(answer, isTrue);
  });

  testWidgets('the star keeps enough contrast in both themes', (tester) async {
    double luminance(Color color) => color.computeLuminance();
    double contrast(Color a, Color b) {
      final values = [luminance(a), luminance(b)]..sort();
      return (values[1] + .05) / (values[0] + .05);
    }

    expect(contrast(AppTokens.favorite.$1, Colors.white), greaterThan(2.9));
    expect(
      contrast(AppTokens.favorite.$2, AppTokens.darkCard),
      greaterThan(3),
    );
  });
}
