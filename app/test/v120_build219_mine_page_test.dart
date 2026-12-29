// v1.20 (build 219): the settings page in its new groups, and the search.

import 'package:easysave/core/dev_log.dart';
import 'package:easysave/pages/auto_free_settings_page.dart';
import 'package:easysave/pages/backup_restore_page.dart';
import 'package:easysave/pages/cloud_backup_page.dart';
import 'package:easysave/pages/mine_page.dart';
import 'package:easysave/pages/settings_search.dart';
import 'package:easysave/pages/storage_usage_page.dart';
import 'package:easysave/services/auth.dart';
import 'package:easysave/services/dev_download_failure.dart';
import 'package:easysave/services/history_db.dart';
import 'package:easysave/services/settings.dart';
import 'package:easysave/widgets/cloud_photo_backup_icon.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'support/pump_until_ui.dart';

const _channels = [
  'easysave/bubble',
  'easysave/dev_log',
  'easysave/drive',
  'easysave/drive/events',
  'easysave/media',
  'easysave/playback',
];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    // Its queue would wait for the stopped clock of the test before.
    DevDownloadFailure.resetForTesting();
    await DevDownloadFailure.settleForTesting();
    DevLog.resetRecentForTesting();
    PackageInfo.setMockInitialValues(
      appName: 'EasySave',
      packageName: 'com.james.easysave',
      version: '1.20.0-dev',
      buildNumber: '219',
      buildSignature: '',
    );
  });

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  Future<void> open(
    WidgetTester tester, {
    Map<String, Object> settings = const {},
    Size size = const Size(393, 851),
    bool active = true,
  }) async {
    await tester.binding.setSurfaceSize(size);
    addTearDown(() => tester.binding.setSurfaceSize(null));
    SharedPreferences.setMockInitialValues(settings);
    final messenger = tester.binding.defaultBinaryMessenger;
    for (final name in _channels) {
      final channel = MethodChannel(name);
      messenger.setMockMethodCallHandler(
        channel,
        (call) async => name == 'easysave/bubble' ? false : null,
      );
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    }
    await tester.runAsync(() async {
      HistoryDb.resetInstanceForTesting();
      HistoryDb.setInstanceForTesting(
        await HistoryDb.instance(dbPath: ':memory:'),
      );
    });
    addTearDown(HistoryDb.resetInstanceForTesting);
    await tester.pumpWidget(
      MaterialApp(
        home: MinePage(
          isActive: active,
          xhsSessionProbe: ({String entry = 'test'}) async =>
              SessionStatus.invalid,
        ),
      ),
    );
    await settle(tester);
    if (active) await waitForHistoryCatalogTransactions(tester);
    await settle(tester);
    expect(find.textContaining('1.20.0-dev+219'), findsOneWidget);
  }

  Finder title(MineItem item) => item == MineItem.accounts
      ? find.text('小红书')
      : find.text(item.title);

  /// The top of [item] on the page, in the coordinates of the screen.
  double top(WidgetTester tester, MineItem item) =>
      tester.getTopLeft(title(item)).dy;

  Future<void> unfold(WidgetTester tester) async {
    await tester.ensureVisible(find.byKey(const Key('mine_advanced')));
    await settle(tester);
    await tester.tap(find.byKey(const Key('mine_advanced')));
    await settle(tester);
  }

  Future<void> search(WidgetTester tester, String text) async {
    if (find.byKey(const Key('mine_search')).evaluate().isNotEmpty) {
      await tester.tap(find.byKey(const Key('mine_search')));
      await settle(tester);
    }
    await tester.enterText(find.byType(TextField), text);
    await settle(tester);
  }

  bool marked(WidgetTester tester, MineItem item) => tester
      .widgetList<AnimatedContainer>(
        find.ancestor(
          of: title(item),
          matching: find.byType(AnimatedContainer),
        ),
      )
      .any((container) {
        final decoration = container.foregroundDecoration;
        return decoration is BoxDecoration &&
            decoration.border is Border &&
            (decoration.border! as Border).top.color.a > 0;
      });

  testWidgets('every setting is shown once, in the order of the list', (
    tester,
  ) async {
    await open(tester);
    final everyday = [
      for (final item in MineItem.values)
        if (item.section != MineSection.developer) item,
    ];
    for (final item in everyday) {
      expect(
        title(item),
        item.section == MineSection.advanced ? findsNothing : findsOneWidget,
        reason: item.name,
      );
    }
    await unfold(tester);
    for (final item in everyday) {
      expect(title(item), findsOneWidget, reason: item.name);
    }
    final tops = [for (final item in everyday) top(tester, item)];
    expect(tops, orderedEquals([...tops]..sort()));
    expect(find.text('标签与本地备份'), findsOneWidget);
    expect(find.text('开发者选项'), findsNothing);
    // The export of the log is the last one of 关于.
    expect(everyday.last, MineItem.exportLog);

    await tester.ensureVisible(find.byKey(const Key('mine_advanced')));
    await settle(tester);
    await tester.tap(find.byKey(const Key('mine_advanced')));
    await settle(tester);
    expect(title(MineItem.clearLog), findsNothing);
    expect(title(MineItem.exportLog), findsOneWidget);
  });

  testWidgets('the developer options stay last once they are on', (
    tester,
  ) async {
    await open(
      tester,
      settings: {'developerOptionsVisible': true, 'recordFrameTiming': true},
    );
    for (final item in MineItem.values) {
      if (item.section != MineSection.developer) continue;
      expect(title(item), findsOneWidget, reason: item.name);
      expect(
        top(tester, item),
        greaterThan(top(tester, MineItem.exportLog)),
        reason: item.name,
      );
    }
  });

  test('the search finds every setting by its title', () {
    for (final item in MineItem.values) {
      final hits = searchSettings(item.title, shown: (_) => true);
      expect(hits.any((hit) => hit.item == item), isTrue, reason: item.name);
    }
    for (final title in storageCategoryTitles) {
      expect(
        searchSettings(title, shown: (_) => true).map((hit) => hit.title),
        contains(title),
      );
    }
  });

  test('the search knows other words, any case and several words', () {
    List<String> find(String query) => [
      for (final hit in searchSettings(
        query,
        shown: (item) => item.section != MineSection.developer,
      ))
        hit.title,
    ];
    expect(find('谷歌'), contains('云备份与释放'));
    expect(find('浮窗'), contains('悬浮球'));
    expect(find('磁贴'), ['添加到控制中心']);
    expect(find('换机'), containsAll(['本地备份与恢复', '从文件恢复']));
    expect(find('WI-FI'), contains('仅在 Wi-Fi 下备份'));
    expect(find('  日志  清空 '), ['清空日志']);
    // A match in the title comes first.
    expect(find('缓存').take(2), ['清除缓存', '清除视频播放缓存']);
    expect(find('光栅化'), isEmpty);
    expect(find(' '), isEmpty);
    expect(find('没有这个设置'), isEmpty);
  });

  testWidgets('a result shows its place and leads there without a tap on it', (
    tester,
  ) async {
    await open(tester);
    await search(tester, '来源信息');
    expect(find.text('高级'), findsWidgets);
    await tester.tap(
      find.descendant(
        of: find.byType(SettingsResults),
        matching: find.text('保存来源信息（图片和视频）'),
      ),
    );
    await settle(tester);
    expect(find.byType(SettingsResults), findsNothing);
    expect(find.text('我的'), findsOneWidget);
    expect(top(tester, MineItem.provenance), inInclusiveRange(56, 800));
    expect(marked(tester, MineItem.provenance), isTrue);
    expect(marked(tester, MineItem.fileName), isFalse);
    // Only shown: the switch keeps its value.
    expect((await AppSettings.load()).saveProvenanceInImages, isTrue);
    await tester.pump(const Duration(milliseconds: 1500));
    await settle(tester);
    expect(marked(tester, MineItem.provenance), isFalse);
  });

  testWidgets('an action found by the search is not carried out', (
    tester,
  ) async {
    await open(tester);
    await search(tester, '清空日志');
    await tester.tap(
      find.descendant(
        of: find.byType(SettingsResults),
        matching: find.text('清空日志'),
      ),
    );
    await settle(tester);
    expect(find.byType(AlertDialog), findsNothing);
    expect(marked(tester, MineItem.clearLog), isTrue);
    await tester.pump(const Duration(seconds: 2));
  });

  for (final (query, page) in [
    ('仅在 Wi-Fi 下备份', CloudBackupPage),
    ('保存满 N 天', AutoFreeSettingsPage),
    ('备份文件夹', BackupRestorePage),
    ('高清预览', StorageUsagePage),
  ]) {
    testWidgets('$query opens $page, and back returns to the results', (
      tester,
    ) async {
      await open(tester);
      await search(tester, query);
      await tester.tap(
        find.descendant(
          of: find.byType(SettingsResults),
          matching: find.text(query),
        ),
      );
      await settle(tester);
      expect(find.byType(page), findsOneWidget);
      tester.state<NavigatorState>(find.byType(Navigator)).pop();
      await settle(tester);
      expect(find.byType(SettingsResults), findsOneWidget);
      expect(find.text(query), findsWidgets);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 2));
    });
  }

  testWidgets('back leaves the search and keeps the place on the page', (
    tester,
  ) async {
    await open(tester);
    await tester.ensureVisible(title(MineItem.tags));
    await settle(tester);
    final before = top(tester, MineItem.tags);
    await search(tester, '没有这个设置');
    expect(find.text('没有找到相关设置'), findsOneWidget);
    await tester.binding.handlePopRoute();
    await settle(tester);
    expect(find.byType(SettingsResults), findsNothing);
    expect(top(tester, MineItem.tags), before);
    // The next search starts empty.
    await tester.tap(find.byKey(const Key('mine_search')));
    await settle(tester);
    expect(find.textContaining('输入设置名称'), findsOneWidget);
    expect(
      DevLog.recentLines(1000).where((line) => line.contains('没有这个设置')),
      isEmpty,
    );
  });

  testWidgets('developer options are found only while they are on', (
    tester,
  ) async {
    await open(tester);
    await search(tester, '影子库');
    expect(find.text('没有找到相关设置'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await open(tester, settings: {'developerOptionsVisible': true});
    await search(tester, '光栅化对照');
    expect(find.text('没有找到相关设置'), findsOneWidget);
    await search(tester, '恢复到影子库');
    await tester.tap(
      find.descendant(
        of: find.byType(SettingsResults),
        matching: find.text('恢复到影子库'),
      ),
    );
    await settle(tester);
    expect(top(tester, MineItem.restoreShadow), inInclusiveRange(56, 851));
    await tester.pump(const Duration(seconds: 2));
  });

  testWidgets('narrow screens and large text do not overflow', (tester) async {
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await open(tester, size: const Size(360, 640));
    expect(find.byType(CloudPhotoBackupIcon), findsOneWidget);
    await unfold(tester);
    expect(tester.takeException(), isNull);
    await search(tester, '备份');
    expect(tester.takeException(), isNull);
  });
}
