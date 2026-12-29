// v1.20 (build 220): files that are neither on the phone nor on Drive, and
// files that are back on Drive but cannot be compared.

import 'package:easysave/core/dev_log.dart';
import 'package:easysave/pages/main_shell.dart';
import 'package:easysave/pages/upload_queue_page.dart';
import 'package:easysave/services/download_manager.dart';
import 'package:easysave/services/drive_backup_state.dart';
import 'package:easysave/services/drive_upload_service.dart';
import 'package:easysave/services/free_space_service.dart';
import 'package:easysave/services/gallery_locator_service.dart';
import 'package:easysave/services/history_db.dart';
import 'package:easysave/services/post_jump.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'support/pump_until_ui.dart';

const _id = '66aabbccddeeff0011223344';
const _link = 'https://example.com/post';
const _hint = '如果文件在 Drive 回收站，恢复后点“立即检查”';
const _lost = '本机和云端都没有这个文件';
const _again = '从原帖重新下载';
const _transfer = MethodChannel('easysave/transfer');

TestDefaultBinaryMessenger get _messenger =>
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

class _Gateway implements UploadQueueGateway {
  _Gateway(this.jobs);

  final List<DriveUploadJobStatus> jobs;
  final calls = <String>[];

  @override
  Future<List<DriveUploadJobStatus>> snapshot() async => jobs;
  @override
  Future<DriveQueueStatus> getQueueStatus() async =>
      DriveQueueStatus(pausedReason: null, wifiOnly: true);
  @override
  Stream<DriveUploadEvent> get progressEvents => const Stream.empty();
  @override
  Future<void> cancel(String assetId) async => calls.add('cancel $assetId');
  @override
  Future<Map<String, dynamic>> rebackupMissing({
    required String platform,
    String? postId,
  }) async {
    calls.add('rebackup');
    return {'enqueued': 1, 'targets': 1};
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

DriveUploadJobStatus _job(
  int index, {
  String state = 'cloud_missing',
  String? reason = 'cloud_missing',
  bool localMissing = false,
}) => DriveUploadJobStatus.fromMap({
  'assetId': 'xhs:$_id#$index:main',
  'mediaId': '$index',
  'platform': 'xhs',
  'postId': _id,
  'itemIndex': index,
  'role': 'main',
  'fileName': '$index.jpg',
  'mimeType': 'image/jpeg',
  'expectedSize': 1000,
  'state': state,
  'reason': reason,
  'driveFileId': state == 'skipped' ? 'drv$index' : null,
  'localMissing': localMissing,
});

HistoryRecord _post({
  String link = _link,
  FileStatus status = FileStatus.found,
}) => HistoryRecord(
  id: 1,
  platform: 'xhs',
  postId: _id,
  postUrl: link,
  title: '海边日落',
  fileCount: 1,
  createdAt: DateTime(2026, 11, 2),
  files: [
    HistoryFile(
      itemIndex: 1,
      filename: '1.jpg',
      isImage: true,
      status: status,
      mediaId: '1',
      driveFileId: 'drv1',
      savedAt: 1700000000000,
    ),
  ],
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    PackageInfo.setMockInitialValues(
      appName: 'EasySave',
      packageName: 'com.james.easysave',
      version: '1.20.0',
      buildNumber: '220',
      buildSignature: '',
    );
  });

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    HistoryDb.resetInstanceForTesting();
    PostJump.redownload.value = null;
    DevLog.resetRecentForTesting();
    _messenger.setMockMethodCallHandler(
      _transfer,
      (call) async =>
          call.method == 'snapshot' || call.method.startsWith('query')
          ? <Object?>[]
          : true,
    );
  });

  tearDown(() {
    _messenger.setMockMethodCallHandler(_transfer, null);
    GalleryLocatorService.instance.resetForTesting();
    HistoryDb.resetInstanceForTesting();
  });

  Future<void> savePost(WidgetTester tester, HistoryRecord post) =>
      tester.runAsync(() async {
        final db = await HistoryDb.instance(dbPath: ':memory:');
        HistoryDb.setInstanceForTesting(db);
        await db.upsert(post, userSave: true, source: 'test');
      });

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 8; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  Future<_Gateway> open(
    WidgetTester tester,
    List<DriveUploadJobStatus> jobs,
  ) async {
    final gateway = _Gateway(jobs);
    addTearDown(() => tester.pumpWidget(const SizedBox.shrink()));
    await tester.pumpWidget(
      MaterialApp(home: UploadQueuePage(gateway: gateway)),
    );
    await settle(tester);
    await tester.tap(find.byTooltip('展开'));
    await settle(tester);
    return gateway;
  }

  List<String> log() => [
    for (final line in DevLog.recentLines(4000))
      if (line.contains('queue=')) line.substring(line.indexOf('queue=')),
  ];

  testWidgets('a file that is nowhere offers the trash hint and the post', (
    tester,
  ) async {
    await savePost(tester, _post());
    final gateway = await open(tester, [_job(1, localMissing: true)]);
    expect(find.text(_lost), findsOneWidget);
    expect(find.text(_hint), findsOneWidget);
    expect(find.text('云端缺失 · 点击重新备份'), findsNothing);
    expect(find.byTooltip('重新备份'), findsNothing);
    expect(
      tester.getTopLeft(find.text(_hint)).dy,
      lessThan(tester.getTopLeft(find.text(_again)).dy),
    );

    await tester.tap(find.text(_again));
    expect(PostJump.redownload.value, _link);
    expect(log(), ['queue=upload action=redownload result=ok']);
    expect(gateway.calls, isEmpty);
  });

  testWidgets('without a link only the hint and the removal are left', (
    tester,
  ) async {
    await savePost(tester, _post(link: ''));
    final gateway = await open(tester, [_job(1, localMissing: true)]);
    expect(find.text(_lost), findsOneWidget);
    expect(find.text(_hint), findsOneWidget);
    expect(find.text(_again), findsNothing);
    await tester.tap(find.byTooltip('移除'));
    await settle(tester);
    expect(gateway.calls, ['cancel xhs:$_id#1:main']);
  });

  testWidgets('a file on the phone is still backed up again', (tester) async {
    await savePost(tester, _post());
    final gateway = await open(tester, [_job(1), _job(2, localMissing: true)]);
    expect(find.text(_lost), findsOneWidget);
    expect(find.byTooltip('重新备份'), findsOneWidget);
    expect(find.text(_again), findsOneWidget);
    await tester.tap(find.text('云端缺失 · 点击重新备份'));
    await settle(tester);
    expect(gateway.calls, ['rebackup']);
  });

  testWidgets('nothing changes for a file that is only missing on Drive', (
    tester,
  ) async {
    await savePost(tester, _post());
    await open(tester, [_job(1)]);
    expect(find.text(_hint), findsNothing);
    expect(find.text(_again), findsNothing);
  });

  testWidgets('narrow screens and large text do not overflow', (tester) async {
    await tester.binding.setSurfaceSize(const Size(360, 640));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await savePost(tester, _post());
    await open(tester, [
      _job(1, localMissing: true),
      _job(2, state: 'skipped', reason: 'unverified'),
    ]);
    expect(tester.takeException(), isNull);
    expect(find.text(_again), findsOneWidget);
  });

  testWidgets('the shell closes the queue and opens the post', (tester) async {
    DownloadManager.instance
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
    await savePost(tester, _post());
    await tester.pumpWidget(const MaterialApp(home: MainShell()));
    await pumpUntilUi(
      tester,
      description: 'the shell has read the saved posts',
      ready: () =>
          find.text('海边日落', skipOffstage: false).evaluate().isNotEmpty,
      frameDuration: const Duration(milliseconds: 40),
    );
    tester
        .state<NavigatorState>(find.byType(Navigator).first)
        .push(
          MaterialPageRoute<void>(
            builder: (_) => UploadQueuePage(
              gateway: _Gateway([_job(1, localMissing: true)]),
            ),
          ),
        );
    await settle(tester);
    await tester.tap(find.text(_again));
    await settle(tester);
    expect(find.byType(UploadQueuePage), findsNothing);
    expect(PostJump.redownload.value, isNull);
    // The site is unknown, so the page stops at the link it was given.
    expect(
      tester
          .widgetList<EditableText>(find.byType(EditableText))
          .map((field) => field.controller.text),
      contains(_link),
    );
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 2));
  });

  test('a file that cannot be compared is protected', () async {
    final job = _job(1, state: 'skipped', reason: 'unverified');
    expect(job.differsFromCloud, isTrue);
    expect(
      driveDiffersText(job.reason),
      '与云端不一致：没有校验信息，无法确认内容，云端原文件已保留',
    );
    var jobs = [job];
    final backup = DriveBackupCoordinator.forTest(
      eventStream: const Stream.empty(),
      snapshotLoader: () async => jobs,
      queueStatusLoader: () async =>
          DriveQueueStatus(pausedReason: null, wifiOnly: true),
    );
    addTearDown(backup.dispose);
    await backup.refresh();
    // Fetching it stays possible, and it never counts as backed up.
    final released = _post(status: FileStatus.cloudOnly);
    expect(
      backup.statusForFile(released, released.files.single),
      DriveBackupState.cloudOnly,
    );
    expect(backup.cloudFileId(released, released.files.single), 'drv1');
    final present = _post();
    expect(
      backup.statusForFile(present, present.files.single),
      DriveBackupState.skipped,
    );
    int releasable() => FreeSpaceService.localFreeableForRecord(
      present,
      coordinator: backup,
    ).fileCount;
    expect(releasable(), 0);
    // The same file could be released if it were backed up.
    jobs = [job.copyWith(state: DriveBackupState.done, reason: 'restored')];
    await backup.refresh();
    expect(releasable(), 1);
  });
}
