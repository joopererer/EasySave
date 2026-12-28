import 'dart:convert';
import 'dart:io';

import 'package:easysave/pages/history_page.dart';
import 'package:easysave/services/gallery_locator_service.dart';
import 'package:easysave/services/history_db.dart';
import 'package:easysave/services/history_search.dart';
import 'package:easysave/widgets/history_cards.dart';
import 'package:easysave/widgets/history_search_widgets.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'support/pump_until_ui.dart';

HistoryRecord _post(
  String id, {
  String? title,
  String? caption,
  String? author,
  String? filename,
  int date = 1,
}) => HistoryRecord(
  platform: 'xhs',
  postId: id,
  postUrl: 'https://www.xiaohongshu.com/explore/$id',
  title: title,
  caption: caption,
  authorName: author,
  fileCount: filename == null ? 0 : 1,
  createdAt: DateTime(2026, 12, date),
  files: [
    if (filename != null)
      HistoryFile(filename: filename, savedAt: 1, itemIndex: 2, isImage: true),
  ],
);

void main() {
  testWidgets('summary keeps early, middle and final matches visible', (
    tester,
  ) async {
    const lead = '没有命中的正文内容';
    final captions = [
      '袜子放在第一行，${lead * 8}',
      '${lead * 8}袜子在中间，${lead * 8}',
      '${lead * 8}袜子',
    ];
    for (final (index, caption) in captions.indexed) {
      final summary = await _pumpSearchSummary(tester, caption, '袜子');
      final text = summary.textSpan!.toPlainText();
      expect(text.startsWith('…'), index != 0);
      expect(text.startsWith('...'), isFalse);
      _expectSummaryHighlight(tester, '袜子');
    }
  });

  testWidgets('summary uses the earliest caption position in either scope', (
    tester,
  ) async {
    const lead = '与关键词无关的铺垫文字';
    final caption = '${lead * 6}甲乙丙丁戊己庚辛壬癸子#袜子[话题]#${lead * 6}再次提到袜子';
    final summary = await _pumpSearchSummary(
      tester,
      caption,
      '#袜子',
      scope: HistorySearchScope.topic,
    );
    expect(summary.textSpan!.toPlainText(), startsWith('…甲乙丙丁戊己庚辛壬癸子#'));
    _expectSummaryHighlight(tester, '袜子');
    await _pumpSearchSummary(
      tester,
      '${lead * 6}袜子在正文${lead * 6}#袜子[话题]#',
      '袜子',
    );
    _expectSummaryHighlight(tester, '袜子');
  });

  testWidgets(
    'summary crops at complete emoji and combining-character boundaries',
    (tester) async {
      const context = '👩‍💻é甲乙丙丁戊己庚辛壬癸';
      final summary = await _pumpSearchSummary(
        tester,
        '省略这部分$context袜子',
        '袜子',
        width: 390,
      );
      expect(summary.textSpan!.toPlainText(), startsWith('…$context'));
      _expectSummaryHighlight(tester, '袜子');
    },
  );

  testWidgets(
    'a title-only match leaves the summary starting at the caption opening',
    (tester) async {
      final caption = '这是正文的开头，${'后续内容' * 16}';
      final summary = await _pumpSearchSummary(
        tester,
        caption,
        '袜子',
        title: '袜子',
      );
      expect(summary.textSpan!.toPlainText(), caption);
      expect(
        (summary.textSpan! as TextSpan).children!.whereType<WidgetSpan>(),
        isEmpty,
      );
    },
  );

  testWidgets(
    'saved page debounces for 200ms and keeps ranked results across its two views',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
      HistoryDb.resetInstanceForTesting();
      final locator = GalleryLocatorService.instance;
      locator.resetForTesting();
      locator.permissionReaderForTesting = () async => PermissionState.denied;
      locator.setScannedForTesting(
        scanned: true,
        permission: PermissionState.denied,
        assets: const [],
      );
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        locator.resetForTesting();
        HistoryDb.resetInstanceForTesting();
      });
      await tester.runAsync(() async {
        final db = await HistoryDb.instance(dbPath: ':memory:');
        HistoryDb.setInstanceForTesting(db);
        final r = _post(
          'one',
          title: 'Weekend',
          caption: '海岸',
          filename: 'shore.jpg',
        );
        await db.upsert(
          HistoryRecord(
            platform: r.platform,
            postId: r.postId,
            postUrl: r.postUrl,
            title: r.title,
            caption: r.caption,
            fileCount: 1,
            createdAt: r.createdAt,
            files: [
              r.files.single.copyWith(
                status: FileStatus.found,
                mediaId: 'shore',
              ),
            ],
          ),
        );
        await db.upsert(_post('two', title: 'Other'));
      });
      await tester.pumpWidget(const MaterialApp(home: HistoryPage()));
      await pumpUntilUi(
        tester,
        description: 'both posts are read',
        ready: () => tester
            .state<HistoryPageState>(find.byType(HistoryPage))
            .recordCountForTesting == 2,
        frameDuration: const Duration(milliseconds: 20),
      );
      for (var i = 0; i < 10; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
      }
      final state = tester.state<HistoryPageState>(find.byType(HistoryPage));
      expect(state.filteredCountForTesting, 2);
      await tester.tap(find.byTooltip('搜索'));
      await tester.pump();
      await tester.enterText(find.byType(TextField), '海岸');
      await tester.pump(const Duration(milliseconds: 199));
      expect(state.filteredCountForTesting, 2);
      await tester.pump(const Duration(milliseconds: 1));
      expect(state.filteredCountForTesting, 1);
      expect(find.text('正文'), findsOneWidget);
      expect(find.byType(ListPostRow), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('view_switcher_all')));
      await tester.pump();
      expect(state.filteredCountForTesting, 1);
      expect(find.byType(AllMediaCard), findsOneWidget);
      expect(find.text('正文'), findsOneWidget);
    },
  );

  test('caption topics use offline XHS and Instagram fixtures', () {
    final xhs =
        jsonDecode(
              File(
                '../spec/fixtures/xhs/xhs_live.expected.json',
              ).readAsStringSync(),
            )
            as Map<String, dynamic>;
    expect(historyCaptionTopics('xhs', xhs['caption'] as String), [
      '职业装穿搭',
      '职业装',
      '秘书',
    ]);

    final html = File(
      '../spec/fixtures/instagram/ig_reel.html',
    ).readAsStringSync();
    final rawCaption = RegExp(
      r'"caption":\{"text":("[^"\r\n]*#fyp")',
    ).firstMatch(html)!.group(1)!;
    final caption = jsonDecode(rawCaption) as String;
    expect(historyCaptionTopics('instagram', caption), ['かき氷', 'fyp']);
    final expected =
        jsonDecode(
              File(
                '../spec/fixtures/instagram/ig_reel.expected.json',
              ).readAsStringSync(),
            )
            as Map<String, dynamic>;
    expect(
      historyCaptionTopics('instagram', expected['caption'] as String),
      isEmpty,
    );
    expect(
      historyCaptionTopics(
        'instagram',
        'url https://example.com/#fragment name@example.com#no @name#no ＃ＦＯＯ #foo',
      ),
      ['ＦＯＯ'],
    );
    expect(historyCaptionTopics('xhs', '#a[话题]# ＃好　朋友［话题］＃ #plain'), [
      'a',
      '好　朋友',
    ]);
    expect(historyCaptionTopics('x', '#topic'), isEmpty);
  });

  test(
    'searches each field and maps width, case, and expansions to original offsets',
    () {
      final r = _post(
        'one',
        title: '👩‍💻 Ｓtraße ＆ AI',
        caption: '正文 #ＡＩ[话题]#',
        author: 'Ａlice',
        filename: 'ＡＩ.JPG',
      );
      const tag = HistoryTag(id: 1, name: 'Ai', normalizedName: 'ai');
      final index = HistorySearchIndex(
        [r],
        HistoryTagCatalog(
          byPost: {
            r.postKey: [tag],
          },
        ),
      );
      final hits = index.search('ａＩ').single;
      expect(
        hits.matches.map((m) => m.field),
        unorderedEquals([
          HistorySearchField.title,
          HistorySearchField.caption,
          HistorySearchField.filename,
          HistorySearchField.tag,
          HistorySearchField.topic,
        ]),
      );
      final titleHit = hits.matches.firstWhere(
        (m) => m.field == HistorySearchField.title,
      );
      expect(titleHit.start, r.title!.indexOf('AI'));
      expect(titleHit.matchedText, 'AI');
      expect(
        index.search('STRASSE').single.matches.single.matchedText,
        'Ｓtraße',
      );
      expect(
        index
            .search('alice', scope: HistorySearchScope.author)
            .single
            .matches
            .single
            .matchedText,
        'Ａlice',
      );
      expect(
        index
            .search('＃ai', scope: HistorySearchScope.topic)
            .single
            .matches
            .single
            .matchedText,
        'ＡＩ',
      );
      final file = index
          .search('ai.jpg', scope: HistorySearchScope.filename)
          .single
          .matches
          .single;
      expect(file.itemIndex, 2);
      expect(file.matchedText, 'ＡＩ.JPG');
      expect(
        index
            .search('正文', scope: HistorySearchScope.titleAndCaption)
            .single
            .matches
            .single
            .field,
        HistorySearchField.caption,
      );
      expect(index.search('正文', scope: HistorySearchScope.author), isEmpty);
      expect(
        index.search('ai', scope: HistorySearchScope.tag).single.weight,
        5,
      );
    },
  );

  test(
    'ranks fields by weight and timestamp and intersects tag chips with every scope',
    () {
      final tagged = _post('tagged', author: 'needle', date: 3);
      final title = _post('title', title: 'needle');
      final newer = _post('newer', title: 'needle', date: 2);
      final caption = _post('caption', caption: 'needle');
      const exact = HistoryTag(id: 1, name: 'NEEDLE', normalizedName: 'needle');
      const other = HistoryTag(id: 2, name: 'Other', normalizedName: 'other');
      final index = HistorySearchIndex(
        [caption, title, newer, tagged],
        HistoryTagCatalog(
          byPost: {
            tagged.postKey: [exact, other],
            caption.postKey: [exact],
          },
        ),
      );
      expect(index.search('needle').map((r) => r.record.postId), [
        'tagged',
        'caption',
        'newer',
        'title',
      ]);
      expect(
        index
            .search('needle', scope: HistorySearchScope.author, tagIds: {1, 2})
            .single
            .record,
        tagged,
      );
      expect(
        index.search(
          'needle',
          scope: HistorySearchScope.titleAndCaption,
          tagIds: {1, 2},
        ),
        isEmpty,
      );
      expect(index.search('', tagIds: {1, 2}).single.record, tagged);
      expect(
        index
            .search(
              caption.postUrl,
              linkedPostKey: caption.postKey,
              tagIds: {1},
            )
            .single
            .record,
        caption,
      );
      expect(
        index.search(
          caption.postUrl,
          linkedPostKey: caption.postKey,
          tagIds: {2},
        ),
        isEmpty,
      );
      expect(index.search(caption.postUrl), isEmpty);
    },
  );

  testWidgets(
    'tag row shows its empty state and match capsules share the amber highlight',
    (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Column(
              children: [
                HistorySearchFacets(
                  scope: HistorySearchScope.topic,
                  catalog: const HistoryTagCatalog(),
                  selectedTags: const {},
                  onScope: (_) {},
                  onTag: (_) {},
                ),
                const HistorySearchMatches(
                  matches: [
                    HistoryFieldMatch(HistorySearchField.topic, '优美海岸线', 2, 4),
                  ],
                ),
              ],
            ),
          ),
        ),
      );
      expect(
        find.byKey(const ValueKey('history_tag_search_filters')),
        findsOneWidget,
      );
      expect(find.text('暂无可筛选的标签'), findsOneWidget);
      expect(find.text('话题'), findsNWidgets(2));
      final context = tester.element(find.byType(HistorySearchMatches));
      final fill = HistorySearchMatches.amber(context).withValues(alpha: .14);
      expect(
        tester
            .widgetList<DecoratedBox>(
              find.ancestor(
                of: find.descendant(
                  of: find.byType(HistorySearchMatches),
                  matching: find.text('话题'),
                ),
                matching: find.byType(DecoratedBox),
              ),
            )
            .any((box) => (box.decoration as BoxDecoration).color == fill),
        isTrue,
      );
    },
  );
}

Future<Text> _pumpSearchSummary(
  WidgetTester tester,
  String caption,
  String query, {
  String? title,
  double width = 250,
  HistorySearchScope scope = HistorySearchScope.all,
}) async {
  final post = _post('summary', title: title, caption: caption);
  final result = HistorySearchIndex([
    post,
  ], const HistoryTagCatalog()).search(query, scope: scope).single;
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: Align(
          alignment: Alignment.topLeft,
          child: SizedBox(
            width: width,
            child: HistorySearchSummary(
              caption: caption,
              matches: result.matches,
              style: const TextStyle(fontSize: 13, height: 1.45),
            ),
          ),
        ),
      ),
    ),
  );
  return tester.widget<Text>(
    find.descendant(
      of: find.byType(HistorySearchSummary),
      matching: find.byWidgetPredicate(
        (widget) => widget is Text && widget.maxLines == 2,
      ),
    ),
  );
}

void _expectSummaryHighlight(WidgetTester tester, String label) {
  final highlight = find
      .descendant(
        of: find.byType(HistorySearchSummary),
        matching: find.text(label),
      )
      .first;
  final summary = tester.getRect(find.byType(HistorySearchSummary));
  final span = tester.getRect(highlight);
  expect(span.top, greaterThanOrEqualTo(summary.top));
  expect(span.bottom, lessThanOrEqualTo(summary.bottom));
  expect(span.width, greaterThan(0));
}
