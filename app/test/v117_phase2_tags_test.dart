import 'package:easysave/models/history_selection_model.dart';
import 'package:easysave/pages/history_page.dart'
    show HistoryPage, HistorySelectionBar;
import 'package:easysave/pages/tag_management_page.dart';
import 'package:easysave/services/gallery_locator_service.dart';
import 'package:easysave/services/history_db.dart';
import 'package:easysave/services/selection_bar_style.dart';
import 'package:easysave/theme/app_theme.dart';
import 'package:easysave/widgets/gallery_browser.dart';
import 'package:easysave/widgets/history_cards.dart';
import 'package:easysave/widgets/history_selection_bars.dart';
import 'package:easysave/widgets/history_search_widgets.dart';
import 'package:easysave/widgets/tag_batch_sheet.dart';
import 'package:easysave/widgets/tag_capsule.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'support/pump_until_ui.dart';

HistoryRecord _post(String id, {int files = 0}) => HistoryRecord(
  platform: 'xhs',
  postId: id,
  postUrl: 'https://www.xiaohongshu.com/explore/$id',
  title: '帖子 $id',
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

HistorySelectionModel _model({bool full = true}) =>
    HistorySelectionModel.fromIndices(
      totalSelectedCount: 3,
      postMode: true,
      showDeleted: full,
      shareIndices: const [0, 1, 2],
      backupIndices: const [0, 1, 2],
      freeSpaceIndices: const [0, 1, 2],
      downloadIndices: const [0, 1, 2],
      redownloadIndices: full ? const [1] : const [],
      recoverDeletedIndices: full ? const [2] : const [],
      tagPostIndices: selectionPostIndices(['xhs:A', 'xhs:A', 'instagram:A']),
    );

Finder _action(HistorySelectionActionKind kind) =>
    find.byKey(Key('selection_action_${kind.name}'));

Finder _tag(HistoryTag tag) => find.byKey(ValueKey('tag_batch_${tag.id}'));

String? _state(WidgetTester tester, HistoryTag tag) =>
    tester.widget<Semantics>(_tag(tag)).properties.label;

Future<void> _openSheet(WidgetTester tester, List<HistoryRecord> posts) async {
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () => TagBatchSheet.show(context, posts),
            child: const Text('打开标签面板'),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('打开标签面板'));
  await pumpUntilUi(
    tester,
    description: 'the tag sheet has read the tags',
    ready: () => find.byType(TagCapsule).evaluate().isNotEmpty,
    frameDuration: const Duration(milliseconds: 20),
  );
  await _settle(tester);
}

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  late HistoryDb db;
  Future<void> startDb(WidgetTester tester) async {
    HistoryDb.resetInstanceForTesting();
    SharedPreferences.setMockInitialValues({});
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
      await db.clear();
      for (final tag in (await db.readTagCatalog()).tags) {
        await db.deleteHistoryTag(tag.id);
      }
    });
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      GalleryLocatorService.instance.resetForTesting();
      SelectionBarStyleController.set(SelectionBarStyleController.defaultStyle);
      HistoryDb.resetInstanceForTesting();
    });
  }

  testWidgets(
    'A, B, C and D place the tag action and expose the distinct post count',
    (tester) async {
      const tag = HistorySelectionActionKind.tag;
      const label = '标签';
      final tagItem = _model().allActions.singleWhere((a) => a.kind == tag);
      expect(tagItem.targetIndices, [0, 2]);
      expect(tagItem.enabled, isTrue);
      Future<void> pumpBar(Widget bar) => tester.pumpWidget(
        MaterialApp(home: Scaffold(bottomNavigationBar: bar)),
      );

      await pumpBar(
        FixedIconSelectionBar(model: _model(full: false), onAction: (_) {}),
      );
      await tester.tap(find.byKey(const Key('selection_more_btn')));
      await tester.pumpAndSettle();
      final popup = tester
          .widgetList<PopupMenuItem<HistorySelectionActionItem>>(
            find.byWidgetPredicate(
              (w) => w is PopupMenuItem<HistorySelectionActionItem>,
            ),
          )
          .toList();
      expect(popup.map((item) => item.value!.kind), [
        HistorySelectionActionKind.redownload,
        HistorySelectionActionKind.recoverDeleted,
        tag,
      ]);
      expect(popup.map((item) => item.enabled), [false, false, true]);
      expect(find.text(label), findsOneWidget);
      Navigator.of(tester.element(find.text(label))).pop();
      await tester.pumpAndSettle();

      await pumpBar(
        AdaptiveIconSelectionBar(model: _model(), onAction: (_) {}),
      );
      expect(_action(tag), findsNothing);
      await tester.tap(find.byKey(const Key('selection_more_btn')));
      await tester.pumpAndSettle();
      expect(find.text(label), findsOneWidget);
      Navigator.of(tester.element(find.text(label))).pop();
      await tester.pumpAndSettle();

      await pumpBar(
        PanelSelectionBar(model: _model(), grid: true, onAction: (_) {}),
      );
      expect(_action(tag), findsOneWidget);
      expect(
        tester.getCenter(_action(tag)).dx,
        lessThan(
          tester.getCenter(_action(HistorySelectionActionKind.delete)).dx,
        ),
      );
      expect(tester.widget<IconButton>(_action(tag)).tooltip, '标签（2 个帖子）');

      await pumpBar(
        PanelSelectionBar(model: _model(), grid: false, onAction: (_) {}),
      );
      await tester.scrollUntilVisible(
        _action(HistorySelectionActionKind.delete),
        80,
      );
      expect(_action(tag), findsOneWidget);
      expect(
        tester.getCenter(_action(tag)).dy,
        lessThan(
          tester.getCenter(_action(HistorySelectionActionKind.delete)).dy,
        ),
      );
    },
  );

  testWidgets(
    'legacy media selection labels and edits one post for two selected files',
    (tester) async {
      await startDb(tester);
      SelectionBarStyleController.set(SelectionBarStyle.legacy);
      late HistoryRecord saved;
      await tester.runAsync(() async {
        await db.upsert(_post('A', files: 2));
        saved = (await db.getByPostId('A'))!;
      });
      await tester.pumpWidget(const MaterialApp(home: HistoryPage()));
      await pumpUntilUi(
        tester,
        description: 'the post is shown',
        ready: () => find.byType(WaterfallPostCard).evaluate().isNotEmpty,
        frameDuration: const Duration(milliseconds: 20),
      );
      await _settle(tester);
      await tester.tap(find.byKey(const ValueKey('view_switcher_all')));
      await pumpUntilUi(
        tester,
        description: 'the media are shown',
        ready: () =>
            find.byKey(ValueKey('all-${saved.id}-1')).evaluate().isNotEmpty,
        frameDuration: const Duration(milliseconds: 20),
      );
      await _settle(tester);
      await tester.longPress(find.byKey(ValueKey('all-${saved.id}-1')));
      await pumpUntilUi(
        tester,
        description: 'one file is selected',
        ready: () => find.text('已选 1 项').evaluate().isNotEmpty,
        frameDuration: const Duration(milliseconds: 20),
      );
      await _settle(tester);
      await tester.tap(find.byKey(ValueKey('all-${saved.id}-2')));
      await pumpUntilUi(
        tester,
        description: 'two files are selected',
        ready: () => find.text('已选 2 项').evaluate().isNotEmpty,
        frameDuration: const Duration(milliseconds: 20),
      );
      await _settle(tester);
      expect(find.byType(HistorySelectionBar), findsOneWidget);
      expect(find.text('已选 2 项'), findsOneWidget);
      await tester.tap(find.byKey(const Key('selection_more_btn')));
      await tester.pumpAndSettle();
      final label = find.descendant(
        of: find.byWidgetPredicate((widget) => widget is PopupMenuItem),
        matching: find.text('标签'),
      );
      expect(label, findsOneWidget);
      final icon = tester.widget<Icon>(
        find.descendant(
          of: find.ancestor(
            of: label,
            matching: find.byWidgetPredicate((w) => w is PopupMenuItem),
          ),
          matching: find.byIcon(Icons.label_outline),
        ),
      );
      final context = tester.element(label);
      expect(
        icon.color,
        AppTokens.selectionActionColor(context, HistorySelectionActionKind.tag),
      );
      expect(find.byTooltip('标签（1 个帖子）'), findsOneWidget);
      await tester.tap(label);
      await pumpUntilUi(
        tester,
        description: 'the tag sheet is open',
        ready: () => find.text('给 1 个帖子打标签').evaluate().isNotEmpty,
        frameDuration: const Duration(milliseconds: 20),
      );
      await _settle(tester);
      expect(find.text('给 1 个帖子打标签'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await pumpUntilUi(
        tester,
        description: 'the tag sheet is closed',
        ready: () => find.text('给 1 个帖子打标签').evaluate().isEmpty,
        frameDuration: const Duration(milliseconds: 20),
      );
      await _settle(tester);
    },
  );

  testWidgets(
    'batch toggles mixed, full and empty tags, preserves untouched tags and cancels drafts',
    (tester) async {
      await startDb(tester);
      final posts = [_post('A'), _post('B')];
      late HistoryTag mixed, full, empty, untouched;
      await tester.runAsync(() async {
        for (final post in posts) {
          await db.upsert(post);
        }
        mixed = await db.createHistoryTag('Mixed');
        full = await db.createHistoryTag('Full');
        empty = await db.createHistoryTag('Empty');
        untouched = await db.createHistoryTag('Untouched');
        await db.setHistoryTags({
          posts.first.postKey: {mixed.id, full.id, untouched.id},
          posts.last.postKey: {full.id},
        });
      });
      await _openSheet(tester, posts);
      expect(find.text('给 2 个帖子打标签'), findsOneWidget);
      expect(_state(tester, mixed), 'Mixed，部分有，1/2');
      expect(_state(tester, full), 'Full，全部有');
      expect(_state(tester, empty), 'Empty，都没有');
      await tester.tap(_tag(mixed));
      await tester.pump();
      expect(_state(tester, mixed), 'Mixed，全部有');
      await tester.tap(_tag(mixed));
      await tester.pump();
      expect(_state(tester, mixed), 'Mixed，都没有');
      await tester.tap(_tag(empty));
      await tester.tap(_tag(full));
      await tester.pump();
      expect(_state(tester, empty), 'Empty，全部有');
      expect(_state(tester, full), 'Full，都没有');
      final input = find.byKey(const ValueKey('tag_batch_input'));
      await tester.enterText(input, ' Ｆull　');
      await tester.pump();
      expect(find.widgetWithText(FilledButton, '完成'), findsOneWidget);
      await tester.enterText(input, '＃bad');
      await tester.pump();
      expect(find.textContaining('名称须为'), findsOneWidget);
      await tester.enterText(input, ' Ｎew　 Ｔag ');
      await tester.pump();
      expect(find.widgetWithText(FilledButton, '新建'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await pumpUntilUi(
        tester,
        description: 'the tag sheet is closed',
        ready: () => find.text('给 2 个帖子打标签').evaluate().isEmpty,
        frameDuration: const Duration(milliseconds: 20),
      );
      await _settle(tester);
      final cancelled = await tester.runAsync(db.readTagCatalog);
      expect(
        cancelled!.tags.map((tag) => tag.name),
        isNot(contains('New Tag')),
      );
      expect(cancelled.tags, hasLength(4));
      expect(
        cancelled.byPost[posts.first.postKey]!.map((tag) => tag.id),
        unorderedEquals([mixed.id, full.id, untouched.id]),
      );

      await tester.tap(find.text('打开标签面板'));
      await pumpUntilUi(
        tester,
        description: 'the tag sheet has read the tags',
        ready: () => _tag(mixed).evaluate().isNotEmpty,
        frameDuration: const Duration(milliseconds: 20),
      );
      await _settle(tester);
      await tester.tap(_tag(mixed));
      await tester.tap(_tag(full));
      await tester.tap(_tag(empty));
      await tester.enterText(input, 'New Tag');
      await tester.pump();
      await tester.tap(find.widgetWithText(FilledButton, '新建'));
      await pumpUntilUi(
        tester,
        description: 'the result is announced',
        ready: () => find.text('已更新 2 个帖子的标签').evaluate().isNotEmpty,
        frameDuration: const Duration(milliseconds: 20),
      );
      await _settle(tester);
      expect(find.text('已更新 2 个帖子的标签'), findsOneWidget);
      final saved = (await tester.runAsync(db.readTagCatalog))!;
      expect(
        saved.byPost[posts.first.postKey]!.map((tag) => tag.name),
        unorderedEquals(['Mixed', 'Empty', 'Untouched', 'New Tag']),
      );
      expect(
        saved.byPost[posts.last.postKey]!.map((tag) => tag.name),
        unorderedEquals(['Mixed', 'Empty', 'New Tag']),
      );
    },
  );

  testWidgets(
    'batch prevents completion and lists every post over the 20-tag limit',
    (tester) async {
      await startDb(tester);
      final posts = [_post('A'), _post('B')];
      await tester.runAsync(() async {
        final tags = <int>{};
        for (var i = 0; i < 20; i++) {
          tags.add((await db.createHistoryTag('Tag $i')).id);
        }
        for (final post in posts) {
          await db.upsert(post);
        }
        await db.setHistoryTags({for (final post in posts) post.postKey: tags});
      });
      await _openSheet(tester, posts);
      await tester.enterText(
        find.byKey(const ValueKey('tag_batch_input')),
        'Excess',
      );
      await tester.pump();
      expect(find.text('以下帖子将超过 20 个标签'), findsOneWidget);
      expect(find.text('帖子 A'), findsOneWidget);
      expect(find.text('帖子 B'), findsOneWidget);
      expect(
        tester
            .widget<FilledButton>(find.widgetWithText(FilledButton, '新建'))
            .onPressed,
        isNull,
      );
      final catalog = await tester.runAsync(db.readTagCatalog);
      expect(catalog!.tags, hasLength(20));
    },
  );

  testWidgets(
    'gallery edits only the displayed post through the shared sheet',
    (tester) async {
      await startDb(tester);
      final post = _post('Gallery');
      final other = _post('Other');
      late HistoryTag tag;
      await tester.runAsync(() async {
        await db.upsert(post);
        await db.upsert(other);
        tag = await db.createHistoryTag('Local');
      });
      await tester.pumpWidget(
        MaterialApp(
          home: GalleryBrowserPage(
            items: [
              GalleryBrowserItem(
                index: 0,
                type: 'image',
                url: '',
                missing: true,
              ),
            ],
            authorName: '',
            title: post.title!,
            platform: post.platform,
            postUrl: post.postUrl,
            tagPost: post,
          ),
        ),
      );
      await tester.tap(find.byKey(const ValueKey('gallery_edit_tags')));
      await pumpUntilUi(
        tester,
        description: 'the tag sheet has read the tags',
        ready: () => _tag(tag).evaluate().isNotEmpty,
        frameDuration: const Duration(milliseconds: 20),
      );
      await _settle(tester);
      expect(find.text('给 1 个帖子打标签'), findsOneWidget);
      expect(_state(tester, tag), 'Local，都没有');
      await tester.tap(_tag(tag));
      await tester.pump();
      expect(_state(tester, tag), 'Local，全部有');
      await tester.tap(find.text('完成'));
      await pumpUntilUi(
        tester,
        description: 'the tag sheet is saved and closed',
        ready: () => find.text('给 1 个帖子打标签').evaluate().isEmpty,
        frameDuration: const Duration(milliseconds: 20),
      );
      await _settle(tester);
      final catalog = (await tester.runAsync(db.readTagCatalog))!;
      expect(catalog.byPost[post.postKey]!.single.id, tag.id);
      expect(catalog.byPost[other.postKey], isNull);
    },
  );

  testWidgets(
    'management renames and previews merges inline, then deletes soft-deleted links',
    (tester) async {
      await startDb(tester);
      final posts = [_post('A'), _post('B')];
      late HistoryTag source, target;
      await tester.runAsync(() async {
        for (final post in posts) {
          await db.upsert(post);
        }
        source = await db.createHistoryTag('Travel');
        target = await db.createHistoryTag('Food');
        await db.setHistoryTags({
          posts[0].postKey: {source.id},
          posts[1].postKey: {source.id, target.id},
        });
        await db.delete((await db.getByPostId('B'))!.id!);
      });
      await tester.pumpWidget(
        MaterialApp(home: TagManagementPage(database: db)),
      );
      await pumpUntilUi(
        tester,
        description: 'the tag counts are shown',
        ready: () => find.text('1 个帖子').evaluate().isNotEmpty,
        frameDuration: const Duration(milliseconds: 20),
      );
      await _settle(tester);
      final sourceTile = find.byKey(ValueKey('managed_tag_${source.id}'));
      expect(
        find.descendant(of: sourceTile, matching: find.text('1 个帖子')),
        findsOneWidget,
      );

      Future<void> edit(String after) async {
        await tester.tap(
          find.descendant(of: sourceTile, matching: find.text('重命名')),
        );
        await tester.pumpAndSettle();
        await tester.enterText(
          find.byKey(const ValueKey('rename_history_tag_input')),
          after,
        );
        await tester.pump();
      }

      await edit('TRAVEL');
      await tester.tap(find.text('保存'));
      await pumpUntilUi(
        tester,
        description: 'the renaming ends and the tag shows its new name',
        // The input shows the new name before it is saved.
        ready: () =>
            find
                .byKey(const ValueKey('rename_history_tag_input'))
                .evaluate()
                .isEmpty &&
            find
                .descendant(of: sourceTile, matching: find.text('TRAVEL'))
                .evaluate()
                .isNotEmpty,
        frameDuration: const Duration(milliseconds: 20),
      );
      await _settle(tester);
      expect(
        find.descendant(of: sourceTile, matching: find.text('TRAVEL')),
        findsOneWidget,
      );
      await edit('ＦＯＯＤ');
      expect(find.text('「Food」已存在，保存后两个标签会合并（共 1 个帖子）'), findsOneWidget);
      await tester.tap(find.text('合并'));
      await pumpUntilUi(
        tester,
        description: 'the merged tag is gone',
        ready: () => sourceTile.evaluate().isEmpty,
        frameDuration: const Duration(milliseconds: 20),
      );
      await _settle(tester);
      final merged = (await tester.runAsync(db.readTagCatalog))!;
      expect(merged.tags.single.id, target.id);
      expect(merged.byPost[posts[1].postKey]!.single.id, target.id);
      await tester.tap(find.text('删除'));
      await tester.pumpAndSettle();
      expect(find.text('删除标签'), findsOneWidget);
      await tester.tap(find.text('删除').last);
      await pumpUntilUi(
        tester,
        description: 'the deleted tag is gone',
        ready: () =>
            find.byKey(ValueKey('managed_tag_${target.id}')).evaluate().isEmpty,
        frameDuration: const Duration(milliseconds: 20),
      );
      await _settle(tester);
      final deleted = (await tester.runAsync(db.readTagCatalog))!;
      expect(deleted.tags, isEmpty);
      expect(deleted.byPost, isEmpty);
    },
  );

  testWidgets(
    'search facets show active counts and cards display outlined purple tags',
    (tester) async {
      await startDb(tester);
      final posts = [_post('A', files: 1), _post('B')];
      late HistoryTag travel, food;
      await tester.runAsync(() async {
        for (final post in posts) {
          await db.upsert(post);
        }
        travel = await db.createHistoryTag('Travel');
        food = await db.createHistoryTag('Food');
        await db.setHistoryTags({
          posts[0].postKey: {travel.id},
          posts[1].postKey: {travel.id, food.id},
        });
        await db.delete((await db.getByPostId('B'))!.id!);
      });
      await tester.pumpWidget(const MaterialApp(home: HistoryPage()));
      await pumpUntilUi(
        tester,
        description: 'the post is shown',
        ready: () => find.byType(WaterfallPostCard).evaluate().isNotEmpty,
        frameDuration: const Duration(milliseconds: 20),
      );
      await _settle(tester);
      await tester.tap(find.byTooltip('搜索'));
      await pumpUntilUi(
        tester,
        description: 'the tag counts are shown',
        ready: () =>
            find.byKey(ValueKey('history_search_tag_${travel.id}')).evaluate().isNotEmpty,
        frameDuration: const Duration(milliseconds: 20),
      );
      await _settle(tester);
      final travelCapsule = find.byKey(
        ValueKey('history_search_tag_${travel.id}'),
      );
      final foodCapsule = find.byKey(ValueKey('history_search_tag_${food.id}'));
      expect(
        find.descendant(of: travelCapsule, matching: find.text('1')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: foodCapsule, matching: find.text('0')),
        findsOneWidget,
      );
      expect(
        tester.getCenter(travelCapsule).dx,
        lessThan(tester.getCenter(foodCapsule).dx),
      );
      await tester.tap(travelCapsule);
      await pumpUntilUi(
        tester,
        description: 'the card shows its tag',
        ready: () => find.byType(HistorySearchTags).evaluate().isNotEmpty,
        frameDuration: const Duration(milliseconds: 20),
      );
      await _settle(tester);
      final chip = find.descendant(
        of: find.byType(HistorySearchTags),
        matching: find.text('Travel'),
      );
      expect(chip, findsOneWidget);
      expect(
        tester.widget<Text>(chip).style?.color,
        AppTokens.tagLightPurple.$1,
      );
      await tester.tap(find.byKey(const ValueKey('history_manage_tags')));
      await pumpUntilUi(
        tester,
        description: 'tag management is open',
        ready: () => find.byType(TagManagementPage).evaluate().isNotEmpty,
        frameDuration: const Duration(milliseconds: 20),
      );
      await _settle(tester);
      expect(find.byType(TagManagementPage), findsOneWidget);
    },
  );

  testWidgets(
    'action colors meet icon and caption contrast on both rendered bar backgrounds',
    (tester) async {
      double contrast(Color a, Color b) {
        final x = a.computeLuminance();
        final y = b.computeLuminance();
        return x > y ? (x + .05) / (y + .05) : (y + .05) / (x + .05);
      }

      for (final theme in [buildLightTheme(), buildDarkTheme()]) {
        await tester.pumpWidget(
          MaterialApp(
            theme: theme,
            home: Scaffold(
              bottomNavigationBar: PanelSelectionBar(
                model: _model(),
                grid: true,
                onAction: (_) {},
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        final bar = find.ancestor(
          of: _action(HistorySelectionActionKind.share),
          matching: find.byWidgetPredicate(
            (w) =>
                w is Container &&
                w.decoration is BoxDecoration &&
                (w.decoration as BoxDecoration).color ==
                    theme.colorScheme.surface,
          ),
        );
        final surface =
            (tester.widget<Container>(bar.first).decoration! as BoxDecoration)
                .color!;
        expect(
          surface,
          theme.brightness == Brightness.dark
              ? const Color(0xFF26201C)
              : Colors.white,
        );
        for (final item in _model().allActions) {
          final root = _action(item.kind);
          final icon = tester.widget<Icon>(
            find.descendant(of: root, matching: find.byType(Icon)),
          );
          final caption = tester.widget<Text>(
            find.descendant(of: root, matching: find.byType(Text)),
          );
          expect(
            contrast(icon.color!, surface),
            greaterThanOrEqualTo(3),
            reason: item.label,
          );
          expect(
            contrast(caption.style!.color!, surface),
            greaterThanOrEqualTo(4.5),
            reason: item.label,
          );
        }
      }
    },
  );

  testWidgets(
    'queue glyphs use green and blue on their actual light and dark circles',
    (tester) async {
      await startDb(tester);
      for (final theme in [buildLightTheme(), buildDarkTheme()]) {
        await tester.pumpWidget(
          MaterialApp(theme: theme, home: const HistoryPage()),
        );
        await pumpUntilUi(
          tester,
          description: 'the queue buttons are shown',
          ready: () =>
              find.byKey(const Key('download_queue_button')).evaluate().isNotEmpty,
          frameDuration: const Duration(milliseconds: 20),
        );
        await _settle(tester);
        final dark = theme.brightness == Brightness.dark;
        for (final (button, glyph, expected) in [
          (
            'download_queue_button',
            Icons.download_for_offline_outlined,
            dark ? const Color(0xFF8BD46E) : const Color(0xFF3D7A24),
          ),
          (
            'upload_queue_button',
            Icons.cloud_upload_outlined,
            dark ? const Color(0xFF5AA9F0) : const Color(0xFF176BA9),
          ),
        ]) {
          final root = find.byKey(Key(button));
          final icon = tester.widget<Icon>(
            find.descendant(of: root, matching: find.byIcon(glyph)),
          );
          final circle = tester.widget<Container>(
            find
                .descendant(
                  of: root,
                  matching: find.byWidgetPredicate(
                    (w) =>
                        w is Container &&
                        w.decoration is BoxDecoration &&
                        (w.decoration as BoxDecoration).shape ==
                            BoxShape.circle,
                  ),
                )
                .first,
          );
          final bg = (circle.decoration! as BoxDecoration).color!;
          expect(bg, theme.colorScheme.surfaceContainerHighest);
          expect(icon.color, expected);
          final a = icon.color!.computeLuminance();
          final b = bg.computeLuminance();
          expect(
            a > b ? (a + .05) / (b + .05) : (b + .05) / (a + .05),
            greaterThanOrEqualTo(3),
          );
        }
      }
    },
  );
}
