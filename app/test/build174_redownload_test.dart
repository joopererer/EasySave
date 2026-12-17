import 'dart:convert';
import 'package:easysave/pages/history_page.dart';
import 'package:easysave/services/history_db.dart';
import 'package:easysave/services/selection_bar_style.dart';
import 'package:easysave/widgets/gallery_browser.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'build137_history_ui_test.dart' show installHarness, settle;
import 'build174_tag_input_test.dart' show setupFrame, capture, frame;

HistoryRecord _post(
  String id,
  String title, {
  required FileStatus status,
  String? mediaId,
}) => HistoryRecord(
  platform: 'xhs',
  postId: id,
  postUrl: 'https://www.xiaohongshu.com/explore/$id',
  title: title,
  fileCount: 1,
  createdAt: DateTime.utc(2026, 12, 3),
  itemsJson: jsonEncode([
    {'type': 'image', 'url': 'https://cdn.example/$id.jpg'},
  ]),
  files: [
    HistoryFile(
      itemIndex: 1,
      isImage: true,
      filename: '$id.jpg',
      savedAt: 1700000000000,
      status: status,
      mediaId: mediaId,
    ),
  ],
);

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });
  const question = '已在本机，仍要重新下载？';
  test('only a partial redownload has a count badge', () {
    HistorySelectionAction action(bool cloud) => historySelectionMoreActions(
      recoverable: [true, false, true],
      cloudOnly: [false, false, cloud],
      showDeleted: false,
    ).firstWhere((a) => a.kind == HistorySelectionActionKind.redownload);
    expect(action(false).targetIndices, [0, 1, 2]);
    expect(action(false).badgeCount, isNull);
    expect(action(true).targetIndices, [0, 1]);
    expect(action(true).badgeCount, 2);
  });
  testWidgets('multi-select asks once and cancel leaves local post alone', (
    tester,
  ) async {
    installHarness(tester);
    final theme = await setupFrame(tester);
    SelectionBarStyleController.set(SelectionBarStyle.legacy);
    addTearDown(
      () => SelectionBarStyleController.set(
        SelectionBarStyleController.defaultStyle,
      ),
    );
    await tester.runAsync(() async {
      final db = await HistoryDb.instance(dbPath: ':memory:');
      HistoryDb.setInstanceForTesting(db);
      await db.clear();
      await db.upsert(
        _post(
          'kept_1',
          '城市漫步',
          status: FileStatus.found,
          mediaId: 'media-kept',
        ),
      );
      await db.upsert(_post('lost_1', '周末旅行', status: FileStatus.notFound));
    });
    await tester.pumpWidget(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: theme,
        builder: (_, child) => RepaintBoundary(key: frame, child: child),
        home: const HistoryPage(),
      ),
    );
    await settle(tester, steps: 12);
    await tester.longPress(find.text('周末旅行'));
    await settle(tester, steps: 6);
    await tester.tap(find.text('城市漫步'));
    await settle(tester, steps: 6);
    expect(find.text('已选 2 项'), findsOneWidget);
    await tester.tap(find.byKey(const Key('selection_more_btn')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('重下'));
    await tester.pumpAndSettle();
    expect(find.text(question), findsOneWidget);
    await capture(tester, 'redownload');
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(find.text(question), findsNothing);
    expect(find.text('正在重新解析...'), findsNothing);
  });
  for (final missing in [false, true]) {
    testWidgets(
      'viewer checks local status before redownload missing=$missing',
      (tester) async {
        installHarness(tester);
        var calls = 0;
        await tester.pumpWidget(
          MaterialApp(
            home: GalleryBrowserPage(
              items: [
                GalleryBrowserItem(
                  index: 0,
                  type: 'image',
                  url: '',
                  missing: missing,
                  status: missing ? FileStatus.notFound : FileStatus.found,
                ),
              ],
              initialIndex: 0,
              authorName: 'a',
              title: 't',
              platform: 'xhs',
              postUrl: 'https://www.xiaohongshu.com/explore/example',
              onReparse: () => calls++,
            ),
          ),
        );
        await tester.pump();
        final button = find.byKey(const Key('redownload'));
        await tester.tap(button);
        await tester.pumpAndSettle();
        if (!missing) {
          expect(calls, 0);
          expect(find.text(question), findsOneWidget);
          await tester.tap(find.text('取消'));
          await tester.pumpAndSettle();
          expect(calls, 0);
          await tester.tap(button);
          await tester.pumpAndSettle();
          await tester.tap(find.text('重下'));
          await tester.pumpAndSettle();
        }
        expect(calls, 1);
        expect(find.text(question), findsNothing);
      },
    );
  }
}
