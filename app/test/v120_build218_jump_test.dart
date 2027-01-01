// v1.20 (build 218): a queue opens its post in the saved page, and the search
// log says what a short link and the network looked like.

import 'dart:async';
import 'dart:io';

import 'package:easysave/core/dev_log.dart';
import 'package:easysave/pages/download_queue_page.dart';
import 'package:easysave/pages/history_page.dart';
import 'package:easysave/pages/main_shell.dart';
import 'package:easysave/services/download_manager.dart';
import 'package:easysave/services/gallery_locator_service.dart';
import 'package:easysave/services/history_db.dart';
import 'package:easysave/services/network_status.dart';
import 'package:easysave/services/post_jump.dart';
import 'package:easysave/widgets/history_cards.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'support/pump_until_ui.dart';

const _shortLink = 'https://xhslink.com/a/AbCd';
const _filtersCleared = '已清除筛选以显示该帖子';
const _connectivity = MethodChannel('easysave/connectivity');

TestDefaultBinaryMessenger get _messenger =>
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

/// A Xiaohongshu ID ending in [n].
String _noteId(int n) => '66aabbccddeeff00${n.toString().padLeft(8, '0')}';

HistoryRecord _post(int n) => HistoryRecord(
  platform: 'xhs',
  postId: _noteId(n),
  postUrl: 'https://www.xiaohongshu.com/explore/${_noteId(n)}',
  title: '帖子 $n',
  authorName: '作者',
  fileCount: 1,
  createdAt: DateTime(2026, 11, 1).add(Duration(hours: n)),
  files: [
    HistoryFile(
      filename: '$n.jpg',
      savedAt: 1,
      itemIndex: 1,
      mediaId: 'm$n',
      status: FileStatus.found,
    ),
  ],
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late HistoryDb db;

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    PackageInfo.setMockInitialValues(
      appName: 'EasySave',
      packageName: 'com.james.easysave',
      version: '1.20.0',
      buildNumber: '218',
      buildSignature: '',
    );
  });

  tearDown(() {
    PostJump.request.value = null;
    _messenger.setMockMethodCallHandler(_connectivity, null);
    NetworkStatus.instance.resetForTesting();
    GalleryLocatorService.instance.resetForTesting();
    DownloadManager.instance.clearBatchesForTesting();
    HistoryDb.resetInstanceForTesting();
  });

  Future<void> prepare(
    WidgetTester tester,
    int count, {
    String layout = 'list',
    String view = 'posts',
    Set<int> deleted = const {},
  }) async {
    await tester.binding.setSurfaceSize(const Size(393, 851));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    addTearDown(() => tester.pumpWidget(const SizedBox.shrink()));
    HistoryDb.resetInstanceForTesting();
    SharedPreferences.setMockInitialValues({
      'historyView': view,
      'historyLayout': layout,
    });
    GalleryLocatorService.instance
      ..resetForTesting()
      ..permissionReaderForTesting = (() async => PermissionState.denied)
      ..setScannedForTesting(
        scanned: true,
        permission: PermissionState.denied,
        assets: const [],
      );
    await tester.runAsync(() async {
      db = await HistoryDb.instance(dbPath: ':memory:');
      HistoryDb.setInstanceForTesting(db);
      for (var n = 0; n < count; n++) {
        await db.upsert(_post(n), userSave: true, source: 'test');
      }
      for (final n in deleted) {
        await db.delete((await db.getByPostId(_noteId(n)))!.id!);
      }
    });
  }

  Future<HistoryPageState> open(
    WidgetTester tester,
    int count, {
    String layout = 'list',
    String view = 'posts',
    Set<int> deleted = const {},
    Future<String> Function(String)? resolver,
  }) async {
    await prepare(tester, count, layout: layout, view: view, deleted: deleted);
    await tester.pumpWidget(
      MaterialApp(home: Scaffold(body: HistoryPage(shortLinkResolver: resolver))),
    );
    final page = tester.state<HistoryPageState>(find.byType(HistoryPage));
    await pumpUntilUi(
      tester,
      description: 'the saved posts are read',
      ready: () => page.recordCountForTesting > 0,
      frameDuration: const Duration(milliseconds: 40),
    );
    await tester.pump(const Duration(milliseconds: 500));
    return page;
  }

  /// The post [n] is on the screen inside the highlight border.
  bool highlighted(WidgetTester tester, int n) {
    final title = find.text('帖子 $n');
    if (title.evaluate().isEmpty) return false;
    final frame = find.ancestor(
      of: title,
      matching: find.byType(AnimatedContainer),
    );
    return tester.widgetList<AnimatedContainer>(frame).any((container) {
      final decoration = container.decoration;
      final border = decoration is BoxDecoration ? decoration.border : null;
      return border is Border && border.top.color.a > 0 && border.top.width == 2;
    });
  }

  Future<void> show(WidgetTester tester, HistoryPageState page, int n) async {
    var done = false;
    unawaited(page.showPost('xhs', _noteId(n)).whenComplete(() => done = true));
    await pumpUntilUi(
      tester,
      description: 'post $n is shown',
      ready: () => done,
      frameDuration: const Duration(milliseconds: 40),
    );
    await tester.pump(const Duration(milliseconds: 40));
  }

  void expectOnScreen(WidgetTester tester, int n) {
    final top = tester.getTopLeft(find.text('帖子 $n')).dy;
    expect(top, inInclusiveRange(0, 851));
    expect(highlighted(tester, n), isTrue);
  }

  for (final layout in ['list', 'waterfall']) {
    testWidgets('any post of a long $layout is found and highlighted', (
      tester,
    ) async {
      final page = await open(tester, 300, layout: layout);
      for (final n in [150, 0, 299, 7, 290, 151]) {
        await show(tester, page, n);
        expectOnScreen(tester, n);
        expect(find.text(_filtersCleared), findsNothing);
      }
      await tester.pump(const Duration(milliseconds: 1600));
      await tester.pump(const Duration(milliseconds: 400));
      expect(highlighted(tester, 151), isFalse);
    });
  }

  testWidgets('a jump does not build the rows it passes', (tester) async {
    final page = await open(tester, 300);
    final built = <Element>{};
    debugOnRebuildDirtyWidget = (element, _) {
      if (element.widget is ListPostRow) built.add(element);
    };
    try {
      for (final n in [0, 299, 150]) {
        built.clear();
        await show(tester, page, n);
        expect(built.length, inInclusiveRange(1, 60));
        expectOnScreen(tester, n);
        // Every row in view is a real one again.
        await tester.pump(const Duration(milliseconds: 40));
        final titles = find.textContaining('帖子 ').evaluate().length;
        expect(titles, greaterThanOrEqualTo(5));
      }
    } finally {
      debugOnRebuildDirtyWidget = null;
    }
  });

  testWidgets('another view gives way to the posts', (tester) async {
    final page = await open(tester, 40, view: 'all');
    await show(tester, page, 3);
    expectOnScreen(tester, 3);
    expect(find.text(_filtersCleared), findsNothing);
  });

  testWidgets('a search that hides the post is closed with a hint', (
    tester,
  ) async {
    final page = await open(tester, 40);
    await tester.tap(find.byIcon(Icons.search).first);
    await tester.pump(const Duration(milliseconds: 300));
    await tester.enterText(find.byType(TextField), '帖子 39');
    await tester.pump(const Duration(milliseconds: 300));
    await pumpUntilUi(
      tester,
      description: 'the search is applied',
      ready: () => page.postGroupsForTesting.length == 1,
      frameDuration: const Duration(milliseconds: 40),
    );

    // The post in the results is shown there.
    await show(tester, page, 39);
    expect(find.byType(TextField), findsOneWidget);
    expect(find.text(_filtersCleared), findsNothing);

    await show(tester, page, 2);
    expect(find.byType(TextField), findsNothing);
    expect(find.text(_filtersCleared), findsOneWidget);
    expectOnScreen(tester, 2);
  });

  testWidgets('a deleted post opens the search for its ID', (tester) async {
    final page = await open(tester, 5, deleted: {2});
    await show(tester, page, 2);
    await pumpUntilUi(
      tester,
      description: 'the deleted post is found',
      ready: () => find.text('帖子 2').evaluate().isNotEmpty,
      frameDuration: const Duration(milliseconds: 40),
    );
    final field = tester.widget<TextField>(find.byType(TextField));
    expect(field.controller!.text, _noteId(2));
    expect(page.postGroupsForTesting.single.postId, _noteId(2));
    expect(find.textContaining('已删除'), findsWidgets);
    expect(tester.testTextInput.isVisible, isFalse);
  });

  testWidgets('a jump to a post that is not there says so (build 219)', (
    tester,
  ) async {
    const hint = '帖子已删除或不在当前列表中';
    final page = await open(tester, 5, deleted: {2});
    await show(tester, page, 4);
    expect(find.text(hint), findsNothing);
    // Deleted, and never saved.
    for (final index in [2, 90]) {
      await show(tester, page, index);
      expect(find.text(hint), findsOneWidget);
      final field = tester.widget<TextField>(find.byType(TextField));
      expect(field.controller!.text, _noteId(index));
    }
  });

  testWidgets('a selection is kept', (tester) async {
    final page = await open(tester, 40, deleted: {2});
    await tester.longPress(find.text('帖子 39'));
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.textContaining('已选 1 项'), findsWidgets);
    await show(tester, page, 5);
    expectOnScreen(tester, 5);
    expect(find.textContaining('已选 1 项'), findsWidgets);
    await show(tester, page, 2);
    expect(find.text('请先退出多选，再查看该帖子'), findsOneWidget);
    expect(find.textContaining('已选 1 项'), findsWidgets);
  });

  testWidgets('the shell leaves the queue and shows the post', (tester) async {
    final temp = Directory.systemTemp.createTempSync('v120_218_');
    addTearDown(() {
      try {
        temp.deleteSync(recursive: true);
      } catch (_) {}
    });
    final answers = <String, Object? Function(MethodCall)>{
      'easysave/dev_log': (_) => null,
      'easysave/host': (_) => null,
      'easysave/media': (_) => null,
      'easysave/transfer/events': (_) => null,
      'easysave/drive/events': (_) => null,
      'plugins.flutter.io/path_provider': (_) => temp.path,
      'easysave/transfer': (call) =>
          call.method.startsWith('query') || call.method == 'snapshot'
          ? <Object?>[]
          : null,
      'easysave/drive': (call) => call.method.startsWith('get') ||
              call.method == 'listPostStates'
          ? <String, Object?>{}
          : null,
    };
    for (final MapEntry(key: name, value: answer) in answers.entries) {
      final channel = MethodChannel(name);
      _messenger.setMockMethodCallHandler(
        channel,
        (call) async => answer(call),
      );
      addTearDown(() => _messenger.setMockMethodCallHandler(channel, null));
    }
    DownloadManager.instance
      ..resetInitForTesting()
      ..downloaderStartForTesting = (() async {})
      ..allRecordsForTesting = ((_) async => const []);
    MainShell.resetSessionHintForTesting();
    await prepare(tester, 30);
    await tester.pumpWidget(const MaterialApp(home: MainShell()));
    await pumpUntilUi(
      tester,
      description: 'the shell has read the saved posts',
      ready: () =>
          find.text('帖子 29', skipOffstage: false).evaluate().isNotEmpty,
      frameDuration: const Duration(milliseconds: 40),
    );
    DownloadManager.instance.setBatchForTesting(
      DownloadBatch(
        batchId: 'one',
        album: 'EasySave',
        platform: 'xhs',
        postId: _noteId(1),
        postUrl: '',
        title: '队列里的帖子',
        updatedAt: DateTime.now().millisecondsSinceEpoch,
        jobs: [
          DownloadJob(
            key: 'k',
            label: '测试',
            filename: 'k.jpg',
            urls: const ['https://example.invalid/k.jpg'],
            isImage: true,
            itemIndex: 1,
          ),
        ],
      ),
    );
    unawaited(
      tester
          .state<NavigatorState>(find.byType(Navigator).first)
          .push(
            MaterialPageRoute<void>(builder: (_) => const DownloadQueuePage()),
          ),
    );
    await pumpUntilUi(
      tester,
      description: 'the queue lists the post',
      ready: () => find.text('队列里的帖子').evaluate().isNotEmpty,
      frameDuration: const Duration(milliseconds: 40),
    );
    await tester.pump(const Duration(milliseconds: 500));
    await tester.tap(
      find.descendant(
        of: find.byType(DownloadQueuePage),
        matching: find.text('队列里的帖子'),
      ),
    );
    await pumpUntilUi(
      tester,
      description: 'the post is highlighted in the saved page',
      ready: () => highlighted(tester, 1),
      frameDuration: const Duration(milliseconds: 40),
    );
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.byType(DownloadQueuePage), findsNothing);
    expect(PostJump.request.value, isNull);
    expect(
      tester
          .widget<BottomNavigationBar>(find.byType(BottomNavigationBar))
          .currentIndex,
      1,
    );
    // The login check of the 我的 page still waits for its second try.
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 2));
  });

  group('the search log', () {
    List<String> searches() => [
      for (final line in DevLog.recentLines(4000))
        if (line.contains('search platform=')) line,
    ];

    Future<void> search(WidgetTester tester, String input) async {
      final before = searches().length;
      await tester.enterText(find.byType(TextField), input);
      await pumpUntilUi(
        tester,
        description: 'the search is logged',
        ready: () => searches().length > before,
        frameDuration: const Duration(milliseconds: 40),
      );
    }

    testWidgets('says cache for short links and sys for every search', (
      tester,
    ) async {
      final target = 'https://www.xiaohongshu.com/explore/${_noteId(1)}';
      var reachable = false;
      await open(
        tester,
        3,
        resolver: (_) async =>
            reachable ? target : throw const SocketException('down'),
      );
      await tester.tap(find.byIcon(Icons.search).first);
      await tester.pump(const Duration(milliseconds: 300));
      DevLog.resetRecentForTesting();

      NetworkStatus.instance.setOnlineForTesting(false);
      await search(tester, _shortLink);
      await search(tester, target);
      NetworkStatus.instance.setOnlineForTesting(true);
      await search(tester, '帖子');
      await search(tester, _shortLink);
      reachable = true;
      await search(tester, '帖子 1');
      await search(tester, _shortLink);
      await search(tester, _noteId(1));
      NetworkStatus.instance.setOnlineForTesting(false);
      await search(tester, _shortLink);

      for (final (i, end) in [
        'match=short_link results=0 issue=offline cache=miss sys=offline',
        'match=link results=1 sys=offline',
        'match=text results=3 sys=online',
        'match=short_link results=0 issue=offline cache=miss sys=online',
        'match=text results=1 sys=online',
        'match=short_link results=1 cache=miss sys=online',
        'match=id results=1 sys=online',
        'match=short_link results=1 cache=hit sys=offline',
      ].indexed) {
        expect(searches()[i], endsWith(end));
      }
      for (final secret in [_noteId(1), 'http', 'AbCd', '帖子']) {
        expect(searches().join('\n'), isNot(contains(secret)));
      }
    });

    testWidgets('waits for the system, the results do not', (tester) async {
      final page = await open(tester, 3);
      final answer = Completer<void>();
      _messenger.setMockMethodCallHandler(_connectivity, (call) async {
        if (call.method != 'active') return null;
        await answer.future;
        return <String, Object?>{'connected': false};
      });
      await tester.tap(find.byIcon(Icons.search).first);
      await tester.pump(const Duration(milliseconds: 300));
      DevLog.resetRecentForTesting();
      await tester.enterText(find.byType(TextField), _noteId(1));
      await pumpUntilUi(
        tester,
        description: 'the result is shown',
        ready: () => page.postGroupsForTesting.length == 1,
        frameDuration: const Duration(milliseconds: 40),
      );
      expect(searches(), isEmpty);
      answer.complete();
      await pumpUntilUi(
        tester,
        description: 'the search is logged',
        ready: () => searches().isNotEmpty,
        frameDuration: const Duration(milliseconds: 40),
      );
      expect(searches().single, endsWith('match=id results=1 sys=offline'));
    });
  });
}
