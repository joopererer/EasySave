// v1.20 (build 219): every operation in a queue leaves one line that says how
// it ended and names no post.

import 'dart:async';
import 'dart:io';

import 'package:easysave/core/dev_log.dart';
import 'package:easysave/pages/download_queue_page.dart';
import 'package:easysave/pages/history_page.dart';
import 'package:easysave/pages/main_shell.dart';
import 'package:easysave/pages/upload_queue_page.dart';
import 'package:easysave/services/download_manager.dart';
import 'package:easysave/services/drive_upload_service.dart';
import 'package:easysave/services/gallery_locator_service.dart';
import 'package:easysave/services/history_db.dart';
import 'package:easysave/services/post_jump.dart';
import 'package:easysave/services/queue_log.dart';
import 'package:easysave/widgets/drive_backup_badge.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'support/pump_until_ui.dart';

const _id = '66aabbccddeeff0011223344';
const _deletedId = '66aabbccddeeff0011223355';
const _title = '海边日落';
const _transfer = MethodChannel('easysave/transfer');

String _url(String id) => 'https://www.xiaohongshu.com/explore/$id';

TestDefaultBinaryMessenger get _messenger =>
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

class _Gateway implements UploadQueueGateway {
  _Gateway(this.jobs);

  final List<DriveUploadJobStatus> jobs;
  Object? error;
  Map<String, dynamic> rebackup = {'enqueued': 1, 'targets': 1};

  Future<void> _answer() async {
    if (error case final error?) throw error;
  }

  @override
  Future<List<DriveUploadJobStatus>> snapshot() async => jobs;
  @override
  Future<DriveQueueStatus> getQueueStatus() async =>
      DriveQueueStatus(pausedReason: null, wifiOnly: true);
  @override
  Stream<DriveUploadEvent> get progressEvents => const Stream.empty();
  @override
  Future<void> cancel(String assetId) => _answer();
  @override
  Future<void> retry(String assetId) => _answer();
  @override
  Future<void> pauseQueue(String reason) => _answer();
  @override
  Future<void> removeAllFailed() => _answer();
  @override
  Future<Map<String, dynamic>> rebackupMissing({
    required String platform,
    String? postId,
  }) async {
    await _answer();
    return rebackup;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

DriveUploadJobStatus _upload(
  String asset,
  DriveBackupState state, {
  int index = 1,
}) => DriveUploadJobStatus(
  assetId: asset,
  mediaId: asset,
  platform: 'xhs',
  postId: _id,
  itemIndex: index,
  role: 'main',
  fileName: '$asset.jpg',
  mimeType: 'image/jpeg',
  downloadedAt: 1700000000000,
  expectedSize: 1000,
  uploadedBytes: 0,
  state: state,
);

DownloadBatch _batch(JobState state) => DownloadBatch(
  batchId: 'one',
  album: 'EasySave',
  platform: 'xhs',
  postId: _id,
  postUrl: _url(_id),
  title: _title,
  updatedAt: DateTime.now().millisecondsSinceEpoch,
  jobs: [
    DownloadJob(
      key: 'k',
      label: '测试',
      filename: 'k.jpg',
      urls: [_url(_id)],
      isImage: true,
      itemIndex: 1,
    )..state = state,
  ],
);

HistoryRecord _post(String id, int day) => HistoryRecord(
  platform: 'xhs',
  postId: id,
  postUrl: _url(id),
  title: '$_title $day',
  fileCount: 1,
  createdAt: DateTime(2026, 11, day),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final manager = DownloadManager.instance;
  late List<Map<String, Object?>> tasks;
  var accepts = true;

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    PackageInfo.setMockInitialValues(
      appName: 'EasySave',
      packageName: 'com.james.easysave',
      version: '1.20.0',
      buildNumber: '219',
      buildSignature: '',
    );
  });

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    HistoryDb.resetInstanceForTesting();
    manager.clearBatchesForTesting();
    PostJump.request.value = null;
    DevLog.resetRecentForTesting();
    tasks = [];
    accepts = true;
    _messenger.setMockMethodCallHandler(_transfer, (call) async {
      if (call.method == 'snapshot') return tasks;
      if (call.method.startsWith('query')) return <Object?>[];
      return accepts;
    });
    _messenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (_) async => null,
    );
  });

  tearDown(() {
    _messenger.setMockMethodCallHandler(_transfer, null);
    _messenger.setMockMethodCallHandler(SystemChannels.platform, null);
    GalleryLocatorService.instance.resetForTesting();
    manager.clearBatchesForTesting();
    HistoryDb.resetInstanceForTesting();
  });

  /// The queue lines since the last call, without what stands before them.
  List<String> log() {
    final lines = [
      for (final line in DevLog.recentLines(4000))
        if (line.contains('queue=')) line,
    ];
    for (final line in lines) {
      expect(line, isNot(contains(_id)));
      expect(line, isNot(contains(_id.substring(0, 8))));
      expect(line, isNot(contains(_title)));
      expect(line, isNot(contains('http')));
      expect(line, isNot(contains('.jpg')));
    }
    DevLog.resetRecentForTesting();
    return [for (final line in lines) line.substring(line.indexOf('queue='))];
  }

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 8; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> tap(WidgetTester tester, Finder finder) async {
    await tester.tap(finder);
    await settle(tester);
  }

  Future<void> show(WidgetTester tester, Widget page) async {
    addTearDown(() => tester.pumpWidget(const SizedBox.shrink()));
    await tester.pumpWidget(MaterialApp(home: page));
    await settle(tester);
    log();
  }

  testWidgets('the upload queue logs its operations', (tester) async {
    final gateway = _Gateway([
      _upload('a', DriveBackupState.failed),
      _upload('b', DriveBackupState.cloudMissing, index: 2),
    ]);
    await show(tester, UploadQueuePage(gateway: gateway));

    await tap(tester, find.byTooltip('重试整组'));
    expect(log(), ['queue=upload action=retry result=ok']);
    await tap(tester, find.byTooltip('移除整组'));
    expect(log(), ['queue=upload action=remove result=ok']);

    await tap(tester, find.byTooltip('重新备份'));
    expect(log(), ['queue=upload action=rebackup result=ok']);
    gateway.rebackup = {'enqueued': 0, 'targets': 1};
    await tap(tester, find.byTooltip('重新备份'));
    expect(log(), ['queue=upload action=rebackup result=not_found']);
    gateway.rebackup = {'enqueued': 0, 'targets': 0};
    await tap(tester, find.byTooltip('重新备份'));
    expect(log(), ['queue=upload action=rebackup result=nothing']);
    gateway.error = StateError(_url(_id));
    await tap(tester, find.byTooltip('重新备份'));
    expect(log(), ['queue=upload action=rebackup result=failed']);
    gateway.error = null;

    await tap(tester, find.byTooltip('上传队列操作'));
    await tap(tester, find.text('移除全部失败'));
    expect(log(), ['queue=upload action=remove_failed result=ok']);
  });

  testWidgets('the upload queue logs pausing and cancelling', (tester) async {
    await show(
      tester,
      UploadQueuePage(gateway: _Gateway([_upload('a', DriveBackupState.queued)])),
    );
    await tap(tester, find.text('全部暂停'));
    await tap(tester, find.byTooltip('取消整组'));
    expect(log(), [
      'queue=upload action=pause_all result=ok',
      'queue=upload action=cancel result=ok',
    ]);
  });

  testWidgets('the download queue logs its operations', (tester) async {
    manager.setBatchForTesting(_batch(JobState.done));
    await show(tester, const DownloadQueuePage());
    await tap(tester, find.text('已完成 (1)'));
    await tap(tester, find.byTooltip('删除'));
    await tap(tester, find.text('取消'));
    expect(log(), ['queue=download action=remove result=cancelled']);
    await tap(tester, find.byTooltip('删除'));
    await tap(tester, find.text('删除'));
    expect(log(), ['queue=download action=remove result=ok']);
  });

  testWidgets('a refused retry is not logged as done', (tester) async {
    tasks = [
      {
        'jobId': 'restore1',
        'direction': 'download',
        'category': 'image',
        'platform': 'xhs',
        'postId': _id,
        'itemIndex': 1,
        'postUrl': _url(_id),
        'state': 'failed',
        'createdAt': 100,
        'updatedAt': 200,
        'driveAssetId': 'asset',
      },
    ];
    await show(tester, const DownloadQueuePage());
    accepts = false;
    await tap(tester, find.byTooltip('重试'));
    expect(log(), ['queue=download action=retry result=refused']);
    accepts = true;
    await tap(tester, find.byTooltip('下载队列操作'));
    await tap(tester, find.text('重试全部失败'));
    expect(log(), ['queue=download action=retry_failed result=ok']);
  });

  testWidgets('copying logs what was copied, not the text', (tester) async {
    manager.setBatchForTesting(_batch(JobState.queued));
    await show(tester, const DownloadQueuePage());
    for (final (label, action) in [
      ('复制帖子 ID', 'copy_id'),
      ('复制原帖链接', 'copy_link'),
    ]) {
      await tester.longPress(find.text(_title));
      await settle(tester);
      await tap(tester, find.text(label));
      expect(log(), ['queue=download action=$action result=ok']);
    }
    await tester.longPress(find.text(_title));
    await settle(tester);
    await tester.tapAt(const Offset(10, 10));
    await settle(tester);
    expect(log(), ['queue=download action=copy result=cancelled']);
  });

  testWidgets('a jump logs whether the post was found', (tester) async {
    final temp = Directory.systemTemp.createTempSync('v120_219_');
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
      'easysave/drive': (call) =>
          call.method.startsWith('get') || call.method == 'listPostStates'
          ? <String, Object?>{}
          : null,
    };
    for (final MapEntry(key: name, value: answer) in answers.entries) {
      final channel = MethodChannel(name);
      _messenger.setMockMethodCallHandler(channel, (call) async => answer(call));
      addTearDown(() => _messenger.setMockMethodCallHandler(channel, null));
    }
    manager
      ..resetInitForTesting()
      ..downloaderStartForTesting = (() async {})
      ..allRecordsForTesting = ((_) async => const []);
    MainShell.resetSessionHintForTesting();
    GalleryLocatorService.instance
      ..resetForTesting()
      ..permissionReaderForTesting = (() async => PermissionState.denied)
      ..setScannedForTesting(
        scanned: true,
        permission: PermissionState.denied,
        assets: const [],
      );
    await tester.runAsync(() async {
      final db = await HistoryDb.instance(dbPath: ':memory:');
      HistoryDb.setInstanceForTesting(db);
      await db.upsert(_post(_id, 2), userSave: true, source: 'test');
      await db.upsert(_post(_deletedId, 1), userSave: true, source: 'test');
      await db.delete((await db.getByPostId(_deletedId))!.id!);
    });
    await tester.pumpWidget(const MaterialApp(home: MainShell()));
    await pumpUntilUi(
      tester,
      description: 'the shell has read the saved posts',
      ready: () =>
          find.text('$_title 2', skipOffstage: false).evaluate().isNotEmpty,
      frameDuration: const Duration(milliseconds: 40),
    );
    log();

    Future<void> jump(String id, QueueLog queue, String expected) async {
      PostJump.to('xhs', id, queue: queue);
      final lines = <String>[];
      await pumpUntilUi(
        tester,
        description: 'the jump is logged',
        ready: () => (lines..addAll(log())).isNotEmpty,
        frameDuration: const Duration(milliseconds: 40),
      );
      expect(lines, [expected]);
    }

    await jump(_id, QueueLog.upload, 'queue=upload action=jump result=ok');
    await jump(
      _deletedId,
      QueueLog.download,
      'queue=download action=jump result=not_found',
    );
    expect(find.byType(HistoryPage), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    // The login check of the settings page.
    await tester.pump(const Duration(seconds: 2));
  });
}
