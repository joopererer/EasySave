@Tags(['screenshots'])
library;

import 'dart:io';
import 'dart:ui' as ui;

import 'package:easysave/pages/history_page.dart';
import 'package:easysave/pages/tag_management_page.dart';
import 'package:easysave/services/gallery_locator_service.dart';
import 'package:easysave/services/history_db.dart';
import 'package:easysave/theme/app_theme.dart';
import 'package:easysave/widgets/history_cards.dart';
import 'package:easysave/widgets/tag_batch_sheet.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'support/pump_until_ui.dart';

const _frame = ValueKey('v117_screenshot_frame');

HistoryRecord _post(String id, String title, String caption, int files) =>
    HistoryRecord(
      platform: 'xhs',
      postId: id,
      postUrl: 'https://www.xiaohongshu.com/explore/$id',
      title: title,
      caption: caption,
      authorName: '小鹿在巴黎',
      fileCount: files,
      createdAt: DateTime(2026, 12, 12),
      files: [
        for (var i = 1; i <= files; i++)
          HistoryFile(
            filename: 'coffee_${id}_$i.${i == 4 ? 'mp4' : 'jpg'}',
            savedAt: i,
            itemIndex: i,
            isImage: i != 4,
            mediaId: '$id-$i',
            status: FileStatus.found,
          ),
      ],
    );

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 10; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 20)),
    );
    await tester.pump(const Duration(milliseconds: 40));
  }
}

Future<void> _capture(
  WidgetTester tester,
  String filename,
  String output,
) async {
  final boundary = tester.renderObject<RenderRepaintBoundary>(
    find.byKey(_frame),
  );
  expect(boundary.size, const Size(390, 844));
  await tester.runAsync(() async {
    final image = await boundary.toImage();
    try {
      final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
      final file = File.fromUri(Directory(output).uri.resolve(filename));
      await file.create(recursive: true);
      await file.writeAsBytes(bytes!.buffer.asUint8List());
    } finally {
      image.dispose();
    }
  });
  expect(tester.takeException(), isNull);
}

void main() {
  final output = Platform.environment['EASYSAVE_SCREENSHOT_DIR']?.trim();
  if (output == null || output.isEmpty) {
    test(
      'captures v1.17 screenshots',
      () {},
      skip: 'Set EASYSAVE_SCREENSHOT_DIR to enable screenshot output.',
    );
    return;
  }
  final fontPath = Platform.environment['EASYSAVE_SCREENSHOT_FONT']?.trim();
  final icons = File('build/unit_test_assets/fonts/MaterialIcons-Regular.otf');
  if (fontPath == null || fontPath.isEmpty || !File(fontPath).existsSync()) {
    test(
      'captures v1.17 screenshots',
      () {},
      skip: 'Set EASYSAVE_SCREENSHOT_FONT to an existing CJK font file.',
    );
    return;
  }
  if (!icons.existsSync()) {
    test(
      'captures v1.17 screenshots',
      () {},
      skip:
          'Material Icons are unavailable. Run Flutter tests with test assets enabled.',
    );
    return;
  }
  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    final materialIcons = FontLoader('MaterialIcons')
      ..addFont(icons.readAsBytes().then(ByteData.sublistView));
    await materialIcons.load();
    final font = FontLoader('Screenshot')
      ..addFont(File(fontPath).readAsBytes().then(ByteData.sublistView));
    await font.load();
  });

  final posts = [
    _post('left', '巴黎左岸咖啡馆合集', '整理了 8 家适合工作的店，附营业时间和插座位置', 4),
    _post('toast', '5 分钟早餐：牛油果吐司', '牛油果加溏心蛋，配一杯冰美式咖啡刚好', 2),
    _post(
      'socks',
      '出门前整理行李',
      '提前一天把常用的物件收好，方便出门时直接带走。'
          '先收外套和雨伞，再把洗漱用品装进小袋，最后给这双袜子留个位置。'
          '#旅行袜子[话题]#',
      1,
    ),
    _post(
      'sunset',
      'Sunset at Étretat',
      'Golden hour on the cliffs of Normandy',
      1,
    ),
  ];
  late HistoryDb db;
  late HistoryTagCatalog catalog;

  Future<void> start(WidgetTester tester, Widget home) async {
    await tester.binding.setSurfaceSize(const Size(390, 844));
    HistoryDb.resetInstanceForTesting();
    SharedPreferences.setMockInitialValues({});
    final locator = GalleryLocatorService.instance;
    locator.resetForTesting();
    locator.permissionReaderForTesting = () async =>
        PermissionState.notDetermined;
    locator.setScannedForTesting(
      scanned: true,
      permission: PermissionState.notDetermined,
      assets: const [],
    );
    await tester.runAsync(() async {
      db = await HistoryDb.instance(dbPath: ':memory:');
      HistoryDb.setInstanceForTesting(db);
      await db.clear();
      for (final tag in (await db.readTagCatalog()).tags) {
        await db.deleteHistoryTag(tag.id);
      }
      for (final post in posts) {
        await db.upsert(post);
      }
      final all = await db.createHistoryTag('旅行灵感');
      final some = await db.createHistoryTag('想去的店');
      await db.createHistoryTag('穿搭参考');
      await db.setHistoryTags({
        posts[0].postKey: {all.id, some.id},
        posts[1].postKey: {all.id},
        posts[2].postKey: {all.id},
      });
      catalog = await db.readTagCatalog();
    });
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.binding.setSurfaceSize(null);
      locator.resetForTesting();
      HistoryDb.resetInstanceForTesting();
    });
    await tester.pumpWidget(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: ThemeData(
          colorScheme: buildDarkTheme().colorScheme,
          scaffoldBackgroundColor: buildDarkTheme().scaffoldBackgroundColor,
          cardTheme: buildDarkTheme().cardTheme,
          fontFamily: 'Screenshot',
        ),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(textScaler: TextScaler.noScaling),
          child: RepaintBoundary(key: _frame, child: child),
        ),
        home: home,
      ),
    );
    await _settle(tester);
  }

  testWidgets('captures real search cards and grouped media', (tester) async {
    await start(tester, const HistoryPage());
    await pumpUntilUi(
      tester,
      description: 'all posts are read',
      ready: () => tester
            .state<HistoryPageState>(find.byType(HistoryPage))
            .recordCountForTesting == 4,
      frameDuration: const Duration(milliseconds: 20),
    );
    await tester.tap(find.byTooltip('搜索'));
    await _settle(tester);
    final input = find.byType(TextField);
    await tester.enterText(input, '咖啡');
    FocusManager.instance.primaryFocus?.unfocus();
    await pumpUntilUi(
      tester,
      description: 'two posts match',
      ready: () => find.byType(ListPostRow).evaluate().length == 2,
      frameDuration: const Duration(milliseconds: 20),
    );
    await _settle(tester);
    expect(find.byType(ListPostRow), findsNWidgets(2));
    await _capture(tester, 'search_results.png', output);

    await tester.enterText(input, '袜子');
    FocusManager.instance.primaryFocus?.unfocus();
    await pumpUntilUi(
      tester,
      description: 'one post matches',
      ready: () => find.byType(ListPostRow).evaluate().length == 1,
      frameDuration: const Duration(milliseconds: 20),
    );
    await _settle(tester);
    expect(find.byType(ListPostRow), findsOneWidget);
    expect(find.text('袜子'), findsWidgets);
    await _capture(tester, 'search_late_caption.png', output);

    await tester.enterText(input, 'coffee_left');
    FocusManager.instance.primaryFocus?.unfocus();
    await _settle(tester);
    await tester.tap(find.byKey(const ValueKey('view_switcher_all')));
    await pumpUntilUi(
      tester,
      description: 'the matching media are shown',
      ready: () => find.byType(AllMediaCard).evaluate().length == 4,
      frameDuration: const Duration(milliseconds: 20),
    );
    await _settle(tester);
    expect(find.byType(AllMediaCard), findsNWidgets(4));
    expect(
      tester
          .widgetList<AllMediaCard>(find.byType(AllMediaCard))
          .every((card) => card.filenameMatch),
      isTrue,
    );
    await _capture(tester, 'media_view_group.png', output);
  });

  testWidgets('captures the real modal with all three states at once', (
    tester,
  ) async {
    await start(
      tester,
      Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () => TagBatchSheet.show(
              context,
              posts.where((post) => post.postId != 'sunset'),
            ),
            child: const Text('打开标签面板'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开标签面板'));
    await pumpUntilUi(
      tester,
      description: 'the tag sheet has read the tags',
      ready: () => find.text('1/3').evaluate().isNotEmpty,
      frameDuration: const Duration(milliseconds: 20),
    );
    await _settle(tester);
    for (final tag in catalog.tags) {
      expect(find.byKey(ValueKey('tag_batch_${tag.id}')), findsOneWidget);
    }
    expect(find.text('1/3'), findsOneWidget);
    final selected = tester
        .widget<TagBatchSheet>(find.byType(TagBatchSheet))
        .posts;
    expect(selected, hasLength(3));
    for (final (name, count, label) in [
      ('旅行灵感', 3, '全部有'),
      ('想去的店', 1, '部分有，1/3'),
      ('穿搭参考', 0, '都没有'),
    ]) {
      final tag = catalog.tags.singleWhere((tag) => tag.name == name);
      final actual = selected.where(
        (post) =>
            catalog.byPost[post.postKey]?.any((t) => t.id == tag.id) ?? false,
      );
      expect(actual.length, count, reason: '$name $count/3');
      final chip = find.byKey(ValueKey('tag_batch_${tag.id}'));
      final state = tester.widget<Semantics>(chip).properties;
      expect(state.label, '$name，$label');
      expect(state.checked, count == 3);
      expect(state.mixed, count == 1);
      expect(
        find.descendant(of: chip, matching: find.byIcon(Icons.check)),
        count == 3 ? findsOneWidget : findsNothing,
      );
    }
    await _capture(tester, 'tag_batch_three_states.png', output);
  });

  testWidgets('captures tag management and inline merge preview', (
    tester,
  ) async {
    await start(
      tester,
      Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () => TagManagementPage.open(context),
            child: const Text('打开标签管理'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开标签管理'));
    await pumpUntilUi(
      tester,
      description: 'the tags are listed',
      ready: () => find.text('重命名').evaluate().length == 3,
      frameDuration: const Duration(milliseconds: 20),
    );
    await _settle(tester);
    expect(find.text('重命名'), findsNWidgets(3));
    await _capture(tester, 'tag_management_page.png', output);
    await tester.tap(find.text('重命名').first);
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('rename_history_tag_input')),
      '想去的店',
    );
    await tester.pumpAndSettle();
    expect(find.text('合并'), findsOneWidget);
    await _capture(tester, 'tag_management_merge.png', output);
  });
}
