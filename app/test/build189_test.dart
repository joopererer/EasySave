import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;
import 'package:easysave/pages/storage_usage_page.dart';
import 'package:easysave/services/auto_free_service.dart';
import 'package:easysave/services/drive_prototype_service.dart';
import 'package:easysave/services/drive_upload_service.dart';
import 'package:easysave/services/free_space_service.dart';
import 'package:easysave/services/gallery_locator_service.dart';
import 'package:easysave/services/history_db.dart';
import 'package:easysave/theme/app_theme.dart';
import 'package:easysave/widgets/auto_free_settings.dart';
import 'package:easysave/widgets/verified_asset_image.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'v119_auto_free_candidates_test.dart' show day, job;

final output = Platform.environment['EASYSAVE_189_SCREENSHOTS'];
const frame = Key('frame');
final record = HistoryRecord(
  platform: 'xhs',
  postId: 'p',
  postUrl: 'https://example.com/p',
  title: 'EasySave 图标设计手稿',
  fileCount: 1,
  createdAt: DateTime.utc(2026, 1, 1),
  files: [
    HistoryFile(
      filename: 'private.jpg',
      savedAt: DateTime.utc(2026, 1, 1).millisecondsSinceEpoch,
      mediaId: 'local',
      itemIndex: 1,
      status: FileStatus.found,
      size: 10,
    ),
  ],
);

class _Service extends Fake implements AutoFreeService {
  AutoFreeRule rule = const AutoFreeRule(enabled: true);
  final waiting = Completer<void>();
  @override
  Future<AutoFreeRule> loadRule(String account) async => rule;
  @override
  Future<int?> lastScanAt(String account) async => null;
  @override
  Future<void> saveRule(String account, AutoFreeRule value) async {
    rule = value;
  }

  @override
  Future<AutoFreeScanResult> scan({
    int? nowMs,
    HistoryDb? historyDb,
    void Function(int, int)? onProgress,
  }) async {
    onProgress?.call(1, 2);
    await waiting.future;
    return AutoFreeScanResult(
      2,
      2,
      23000000,
      0,
      confirmed: 3,
      items: [
        for (final i in [1, 2])
          (
            record: record,
            item: FreeSpaceCandidateItem(
              itemIndex: i,
              isLive: false,
              isVideo: false,
              files: record.files,
              totalBytes: 11500000,
              coverFile: record.files.first,
            ),
          ),
      ],
    );
  }
}

Future<void> show(WidgetTester tester, Widget page) async {
  tester.view.physicalSize = const Size(1080, 2400);
  tester.view.devicePixelRatio = 2.75;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  var theme = buildLightTheme();
  if (output != null) {
    await tester.runAsync(() async {
      for (final (name, path) in [
        ('Screenshot', 'build/v117-screenshot-font.ttf'),
        (
          'MaterialIcons',
          'build/unit_test_assets/fonts/MaterialIcons-Regular.otf',
        ),
      ]) {
        await (FontLoader(
          name,
        )..addFont(File(path).readAsBytes().then(ByteData.sublistView))).load();
      }
    });
    theme = theme.copyWith(
      textTheme: theme.textTheme.apply(fontFamily: 'Screenshot'),
    );
  }
  await tester.pumpWidget(
    RepaintBoundary(
      key: frame,
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: theme,
        home: page,
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> capture(WidgetTester tester, String name) async {
  if (output == null) return;
  final boundary = tester.renderObject<RenderRepaintBoundary>(
    find.byKey(frame),
  );
  await tester.runAsync(() async {
    final image = await boundary.toImage(pixelRatio: 2.75);
    try {
      final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
      await File('$output/$name.png').writeAsBytes(bytes!.buffer.asUint8List());
    } finally {
      image.dispose();
    }
  });
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'verify at day 83, include at day 90, keep evidence across scans',
    () async {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
      await HistoryDb.resetInstanceForTesting();
      final dir = await Directory.systemTemp.createTemp('early');
      addTearDown(() async {
        await HistoryDb.resetInstanceForTesting();
        await dir.delete(recursive: true);
      });
      final db = await HistoryDb.instance(dbPath: '${dir.path}/test.db');
      await db.upsert(record);
      await db.saveAutoFreeRule('a', const AutoFreeRule(enabled: true).toRow());
      final start = record.files.single.savedAt;
      var now = start + 83 * day - 1;
      var reads = 0;
      final service = AutoFreeService(
        authLoader: () async => DriveAuthState(
          signedIn: true,
          hasDriveScope: true,
          accountKey: 'a',
        ),
        backupEnabled: () async => true,
        activePostLoader: () async => {},
        presenceProbe: (_) async => true,
        restoringProbe: (_) => false,
        snapshotLoader: () async => [
          job(),
          job(
            asset: 'post:xhs:p',
            role: 'post',
            media: '',
            drive: 'json',
            kind: 'post',
          ),
        ],
        metadataLoader: (ids) async {
          reads++;
          return [
            for (final id in ids)
              DriveFileMetadata(
                fileId: id,
                ok: true,
                status: 'ok',
                size: 10,
                md5Checksum: 'abc',
              ),
          ];
        },
        md5Loader: (_) async => MediaMd5Result(
          ok: true,
          size: 10,
          md5: 'abc',
          sidecarRequired: false,
        ),
        clock: () => now,
      );
      expect((await service.scan(historyDb: db)).confirmed, 0);
      expect(reads, 0);
      now++;
      final progress = <int>[];
      final early = await service.scan(
        historyDb: db,
        onProgress: (done, total) => progress.add(done),
      );
      expect(progress.first, 0);
      expect(progress.last, 1);
      expect(early.confirmed, 1);
      expect(early.groups, 0);
      now += 7 * day - 1;
      expect((await service.scan(historyDb: db)).groups, 0);
      now++;
      final due = await service.scan(historyDb: db);
      expect(due.groups, 1);
      expect(due.confirmed, 1);
      expect(due.newlyVerified, 0);
      expect(reads, 1);
    },
  );

  testWidgets('rule summary, wait presets, scan progress and grouped posts', (
    tester,
  ) async {
    final service = _Service();
    final locator = GalleryLocatorService.instance;
    locator.setScannedForTesting(
      scanned: true,
      permission: PermissionState.authorized,
      assets: [AssetEntity(id: 'local', typeInt: 1, width: 180, height: 180)],
    );
    VerifiedAssetImage.existenceForTesting = (_) async => true;
    final icon = File(
      'ios/Runner/Assets.xcassets/AppIcon.appiconset/Icon-App-60x60@3x.png',
    ).readAsBytesSync();
    VerifiedAssetImage.providerForTesting = (_, _, _) => MemoryImage(icon);
    addTearDown(() {
      locator.resetForTesting();
      VerifiedAssetImage.existenceForTesting = null;
      VerifiedAssetImage.providerForTesting = null;
    });
    await show(
      tester,
      Scaffold(
        appBar: AppBar(title: const Text('自动释放提醒')),
        body: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            AutoFreeSettings(
              showDebugClock: output == null,
              accountKey: 'a',
              connected: true,
              autoBackup: true,
              service: service,
            ),
          ],
        ),
      ),
    );
    await capture(tester, 'rules');
    expect(find.textContaining('云端备份满 7 天'), findsOneWidget);
    await tester.tap(find.text('7 天').last);
    await tester.pumpAndSettle();
    for (final n in [0, 3, 7, 14, 30]) {
      expect(find.text('$n 天'), findsWidgets);
    }
    await tester.tap(find.text('3 天').last);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump();
    expect(find.textContaining('1 / 2 项'), findsOneWidget);
    await tester.drag(find.byType(ListView), const Offset(0, -700));
    await tester.pump(const Duration(milliseconds: 400));
    await capture(tester, 'progress');
    service.waiting.complete();
    await tester.pumpAndSettle();
    await tester.drag(find.byType(ListView), const Offset(0, -700));
    await tester.pumpAndSettle();
    if (output != null) {
      await tester.runAsync(
        () => precacheImage(
          MemoryImage(icon),
          tester.element(find.byType(AutoFreeSettings)),
        ),
      );
    }
    await tester.pumpAndSettle();
    expect(find.textContaining('1 篇帖子 / 2 个文件'), findsOneWidget);
    await capture(tester, 'result');
    // The posts moved to their own page in 197.
    await tester.ensureVisible(find.text('待释放内容'));
    await tester.tap(find.text('待释放内容'));
    await tester.pumpAndSettle();
    expect(find.text('1 篇帖子 / 2 个文件'), findsOneWidget);
    expect(find.text('EasySave 图标设计手稿'), findsOneWidget);
    expect(find.text('图片 2 · 约 23 MB'), findsOneWidget);
    expect(find.textContaining('private.jpg'), findsNothing);
    await capture(tester, 'preview');
    await tester.pageBack();
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('每周一次'));
    await tester.tap(find.text('每周一次'));
    await tester.pumpAndSettle();
    expect(find.textContaining('在每周'), findsNothing);
    expect(service.rule.weekly, isFalse);
    await tester.tap(find.text('剩余空间低于 10%'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextFormField), '5');
    await tester.tap(find.text('%'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('GB').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('确定'));
    await tester.pumpAndSettle();
    expect(find.text('剩余空间低于 5 GB'), findsOneWidget);
    expect(service.rule.thresholdUnit, 'gb');
  });

  testWidgets('read-only storage totals, sorted buckets, system difference', (
    tester,
  ) async {
    const channel = MethodChannel('easysave/storage_usage');
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'scan');
      return {
        'data': 510 * 1048576,
        'cache': 32 * 1048576,
        'available': 24000000000,
        'skipped': 0,
        'bytes': {
          'unknown': 1024,
          'history': 25165824,
          'transfers': 300 * 1048576,
          'freed': 150 * 1048576,
          'hd': 32 * 1048576,
        },
        'counts': {
          'unknown': 1,
          'history': 3,
          'transfers': 12,
          'freed': 2345,
          'hd': 64,
        },
      };
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    await show(tester, const StorageUsagePage());
    expect(
      tester.getTopLeft(find.text('下载与云恢复断点')).dy,
      lessThan(tester.getTopLeft(find.text('历史与标签数据库')).dy),
    );
    expect(find.text('差值（系统 − 文件） 4.00 MiB'), findsOneWidget);
    expect(find.text('未归类'), findsOneWidget);
    // Only the two caches in this result can be cleared.
    expect(find.byType(TextButton), findsNWidgets(2));
    expect(find.byKey(const Key('clear_hd')), findsOneWidget);
    expect(find.byKey(const Key('clear_freed')), findsOneWidget);
    await capture(tester, 'storage');
  });
}
