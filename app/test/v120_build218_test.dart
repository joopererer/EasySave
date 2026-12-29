// v1.20 (build 218): the upload and the download queue show the same list,
// grouped by post.

import 'dart:async';

import 'package:easysave/pages/download_queue_page.dart';
import 'package:easysave/pages/upload_queue_page.dart';
import 'package:easysave/services/download_manager.dart';
import 'package:easysave/services/drive_upload_service.dart';
import 'package:easysave/services/history_db.dart';
import 'package:easysave/services/network_status.dart';
import 'package:easysave/services/post_jump.dart';
import 'package:easysave/services/transfer_client.dart';
import 'package:easysave/widgets/drive_backup_badge.dart';
import 'package:easysave/widgets/shared.dart';
import 'package:easysave/widgets/transfer_queue.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'support/pump_until_ui.dart';

const _id = '66aabbccddeeff0011223344';
const _url = 'https://www.xiaohongshu.com/explore/$_id';
const _transfer = MethodChannel(TransferClient.channelName);

TestDefaultBinaryMessenger get _messenger =>
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

class _Gateway implements UploadQueueGateway {
  _Gateway(this.jobs, {this.pausedReason});

  List<DriveUploadJobStatus> jobs;
  String? pausedReason;
  final events = StreamController<DriveUploadEvent>.broadcast();
  final calls = <String>[];

  @override
  Future<List<DriveUploadJobStatus>> snapshot() async => jobs;
  @override
  Future<DriveQueueStatus> getQueueStatus() async =>
      DriveQueueStatus(pausedReason: pausedReason, wifiOnly: true);
  @override
  Stream<DriveUploadEvent> get progressEvents => events.stream;
  @override
  Future<void> cancel(String assetId) async => calls.add('cancel $assetId');
  @override
  Future<void> retry(String assetId) async => calls.add('retry $assetId');
  @override
  Future<Map<String, dynamic>> rebackupMissing({
    required String platform,
    String? postId,
  }) async {
    calls.add('rebackup $platform:$postId');
    return {'enqueued': 1, 'targets': 1};
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

DriveUploadJobStatus _upload(
  String asset,
  DriveBackupState state, {
  String post = _id,
  String platform = 'xhs',
  int index = 1,
  String mime = 'image/jpeg',
  String kind = 'media',
  String? reason,
  int downloadedAt = 1700000000000,
}) => DriveUploadJobStatus(
  assetId: asset,
  mediaId: asset,
  platform: platform,
  postId: post,
  itemIndex: index,
  role: kind == 'post' ? 'post' : 'main',
  fileName: '$asset.jpg',
  mimeType: mime,
  downloadedAt: downloadedAt,
  expectedSize: 1000,
  uploadedBytes: 0,
  state: state,
  reason: reason,
  kind: kind,
);

DownloadJob _job(
  int index,
  JobState state, {
  String? transferState,
  bool image = true,
  String prefix = 'a',
}) =>
    DownloadJob(
        key: '$prefix$index',
        label: '测试',
        filename: '$prefix$index.jpg',
        urls: const [_url],
        isImage: image,
        itemIndex: index,
      )
      ..state = state
      ..saved = state == JobState.done
      ..transferState = transferState
      ..userPaused = transferState == 'paused'
      ..usesNewTransferPipeline = transferState != null
      ..transferJobId = 'xfer_$prefix$index';

DownloadBatch _batch(
  String batchId,
  List<DownloadJob> jobs, {
  String post = _id,
  String platform = 'xhs',
  String? title = '海边日落',
  String? author,
  int? startedAt,
}) => DownloadBatch(
  batchId: batchId,
  album: 'EasySave',
  platform: platform,
  postId: post,
  postUrl: 'https://www.xiaohongshu.com/explore/$post',
  title: title,
  authorName: author,
  usesNewTransferPipeline: jobs.any((job) => job.usesNewTransferPipeline),
  jobs: jobs,
  updatedAt: DateTime.now().millisecondsSinceEpoch,
  startedAt: startedAt,
);

Map<String, Object?> _task(
  String jobId,
  String state, {
  int index = 9,
  bool restore = false,
  int? updatedAt,
}) => {
  'jobId': jobId,
  'direction': 'download',
  'category': 'image',
  'platform': 'xhs',
  'postId': _id,
  'itemIndex': index,
  'postUrl': _url,
  'state': state,
  'createdAt': 100,
  'updatedAt': updatedAt ?? 200,
  'bytesRead': 1024,
  'totalBytes': 2048,
  if (restore) 'driveAssetId': 'asset_$jobId',
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final manager = DownloadManager.instance;
  late List<Map<String, Object?>> tasks;
  late List<String> operations;
  late List<String> copied;

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    HistoryDb.resetInstanceForTesting();
    manager.clearBatchesForTesting();
    PostJump.request.value = null;
    tasks = [];
    operations = [];
    copied = [];
    _messenger.setMockMethodCallHandler(_transfer, (call) async {
      if (call.method == 'snapshot') return tasks;
      if (call.method.startsWith('query')) return <Object?>[];
      if (call.method == 'claimHistoryWrite') return false;
      final id = (call.arguments as Map?)?['jobId'];
      operations.add('${call.method} $id');
      return true;
    });
    _messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        copied.add((call.arguments as Map)['text'] as String);
      }
      return null;
    });
  });
  tearDown(() async {
    TransferQueueView.onRowBuilt = null;
    _messenger.setMockMethodCallHandler(_transfer, null);
    _messenger.setMockMethodCallHandler(SystemChannels.platform, null);
    manager.clearBatchesForTesting();
    NetworkStatus.instance.resetForTesting();
    // The next test must not be given a database that is still closing.
    await HistoryDb.resetInstanceForTesting();
  });

  Future<void> save(WidgetTester tester, List<HistoryRecord> records) async {
    await tester.runAsync(() async {
      final db = await HistoryDb.instance(dbPath: ':memory:');
      HistoryDb.setInstanceForTesting(db);
      for (final record in records) {
        await db.upsert(record, userSave: true, source: 'test');
      }
    });
  }

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 8; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  Future<_Gateway> openUploads(
    WidgetTester tester,
    List<DriveUploadJobStatus> jobs, {
    String? pausedReason,
  }) async {
    final gateway = _Gateway(jobs, pausedReason: pausedReason);
    addTearDown(gateway.events.close);
    addTearDown(() => tester.pumpWidget(const SizedBox.shrink()));
    await tester.pumpWidget(
      MaterialApp(
        home: UploadQueuePage(key: UniqueKey(), gateway: gateway),
      ),
    );
    await settle(tester);
    return gateway;
  }

  Future<void> openDownloads(
    WidgetTester tester, [
    List<DownloadBatch> batches = const [],
  ]) async {
    batches.forEach(manager.setBatchForTesting);
    addTearDown(() => tester.pumpWidget(const SizedBox.shrink()));
    await tester.pumpWidget(
      MaterialApp(home: DownloadQueuePage(key: UniqueKey())),
    );
    await settle(tester);
  }

  /// The section titles in view.
  List<String> sections(WidgetTester tester) => [
    for (final text in tester.widgetList<Text>(find.byType(Text)))
      if (RegExp(r'^(进行中|等待中|需要处理|已完成) \(\d+\)$').hasMatch(text.data ?? ''))
        text.data!,
  ];

  Future<void> expand(WidgetTester tester) async {
    await tester.tap(find.byTooltip('展开').first);
    await settle(tester);
  }

  group('sections', () {
    test('every upload state has its section', () {
      const expected = {
        DriveBackupState.uploading: QueueSection.active,
        DriveBackupState.verifying: QueueSection.active,
        DriveBackupState.restoring: QueueSection.active,
        DriveBackupState.queued: QueueSection.waiting,
        DriveBackupState.waitingNetwork: QueueSection.waiting,
        DriveBackupState.waitingWifi: QueueSection.waiting,
        DriveBackupState.failed: QueueSection.attention,
        DriveBackupState.cloudMissing: QueueSection.attention,
        DriveBackupState.done: QueueSection.done,
        DriveBackupState.unchecked: QueueSection.done,
        DriveBackupState.cloudOnly: QueueSection.done,
        DriveBackupState.skipped: QueueSection.done,
      };
      for (final MapEntry(key: state, value: section) in expected.entries) {
        expect(uploadSectionOf(state), section, reason: state.name);
      }
      for (final state in [
        DriveBackupState.queued,
        DriveBackupState.waitingNetwork,
        DriveBackupState.waitingWifi,
      ]) {
        expect(
          uploadSectionOf(state, pausedReason: 'user'),
          QueueSection.waiting,
        );
        for (final reason in ['needs_reauth', 'storage_quota_exceeded']) {
          expect(
            uploadSectionOf(state, pausedReason: reason),
            QueueSection.attention,
          );
        }
      }
      // What already runs is not stopped by the reason of the pause.
      expect(
        uploadSectionOf(
          DriveBackupState.uploading,
          pausedReason: 'needs_reauth',
        ),
        QueueSection.active,
      );
    });

    test('every download state has its section', () {
      QueueSection of(JobState state, [String? transfer]) =>
          downloadFileStatus(_job(1, state, transferState: transfer)).section;
      expect(of(JobState.active, 'running'), QueueSection.active);
      expect(of(JobState.active, 'finishing'), QueueSection.active);
      expect(of(JobState.active, 'waiting_pair'), QueueSection.active);
      expect(of(JobState.queued, 'queued'), QueueSection.waiting);
      expect(
        of(JobState.waitingNetwork, 'waiting_network'),
        QueueSection.waiting,
      );
      expect(of(JobState.paused, 'paused'), QueueSection.waiting);
      expect(of(JobState.paused, 'interrupted'), QueueSection.attention);
      expect(of(JobState.paused, 'storage_full'), QueueSection.attention);
      expect(of(JobState.failed, 'failed'), QueueSection.attention);
      expect(of(JobState.done, 'done'), QueueSection.done);
      expect(of(JobState.canceled, 'canceled'), QueueSection.done);

      // Jobs of the older download path.
      expect(of(JobState.active), QueueSection.active);
      expect(of(JobState.queued), QueueSection.waiting);
      expect(of(JobState.paused), QueueSection.attention);
      expect(
        downloadFileStatus(_job(1, JobState.active), stalled: true).section,
        QueueSection.attention,
      );
      final retrying = _job(1, JobState.paused)..error = '自动重试 1/3';
      expect(downloadFileStatus(retrying).section, QueueSection.waiting);
      NetworkStatus.instance.setOnlineForTesting(false);
      expect(of(JobState.active), QueueSection.waiting);
      expect(of(JobState.paused), QueueSection.waiting);
    });

    test('restores and checkpoints follow the same table', () {
      for (final (state, section) in [
        ('running', QueueSection.active),
        ('finishing', QueueSection.active),
        ('waiting_pair', QueueSection.active),
        ('queued', QueueSection.waiting),
        ('waiting_network', QueueSection.waiting),
        ('paused', QueueSection.waiting),
        ('interrupted', QueueSection.attention),
        ('storage_full', QueueSection.attention),
        ('failed', QueueSection.attention),
        ('done', QueueSection.done),
      ]) {
        expect(
          downloadTaskSection(TransferJobSnapshot.fromMap(_task('x', state))),
          section,
          reason: state,
        );
      }
    });

    test('a post is where its files need it most', () {
      const active = QueueSection.active, waiting = QueueSection.waiting;
      const attention = QueueSection.attention, done = QueueSection.done;
      expect(QueueSection.of([done, attention, active]), active);
      expect(QueueSection.of([done, waiting, attention]), attention);
      expect(QueueSection.of([done, waiting]), waiting);
      expect(QueueSection.of([done, done]), done);
      expect(QueueSection.of([]), done);
    });
  });

  group('the upload queue', () {
    testWidgets('names each post by title, author or 无标题', (tester) async {
      await save(tester, [
        HistoryRecord(
          platform: 'xhs',
          postId: _id,
          postUrl: _url,
          title: '海边日落',
          authorName: '小林',
          fileCount: 1,
          createdAt: DateTime(2026, 12),
        ),
        HistoryRecord(
          platform: 'instagram',
          postId: 'DAbCdEfGhIj',
          postUrl: 'https://www.instagram.com/p/DAbCdEfGhIj/',
          authorName: '只有作者',
          fileCount: 1,
          createdAt: DateTime(2026, 12),
        ),
      ]);
      await openUploads(tester, [
        _upload('a', DriveBackupState.queued),
        _upload(
          'b',
          DriveBackupState.queued,
          post: 'DAbCdEfGhIj',
          platform: 'instagram',
        ),
        _upload('c', DriveBackupState.queued, post: 'ffff000011112222'),
      ]);
      for (final text in [
        '海边日落',
        '只有作者',
        '无标题',
        '66aabbcc',
        'DAbCdEfG',
        'ffff0000',
      ]) {
        expect(find.text(text), findsOneWidget, reason: text);
      }
      expect(find.byType(PlatformTag), findsNWidgets(3));
    });

    testWidgets('a group counts items, and its rows have no file name', (
      tester,
    ) async {
      await openUploads(tester, [
        _upload('live', DriveBackupState.done),
        _upload('clip', DriveBackupState.queued, mime: 'video/mp4'),
        _upload('two', DriveBackupState.done, index: 2),
        _upload('three', DriveBackupState.failed, index: 3, reason: 'boom'),
        _upload('info', DriveBackupState.done, index: 0, kind: 'post'),
      ]);
      expect(sections(tester), ['需要处理 (1)']);
      expect(find.text('${DriveBackupBadge.labelFor(DriveBackupState.failed)} · 1/3 项 · 1 项失败'), findsOneWidget);
      expect(find.text('第 1 项 · 实况图片'), findsNothing);
      await expand(tester);
      for (final text in [
        '第 1 项 · 实况图片',
        '第 1 项 · 实况视频',
        '第 2 项',
        '第 3 项',
        '失败：boom',
        '帖子信息',
      ]) {
        expect(find.text(text), findsOneWidget, reason: text);
      }
      expect(find.textContaining('.jpg'), findsNothing);
      await tester.tap(find.byTooltip('收起'));
      await settle(tester);
      expect(find.text('第 2 项'), findsNothing);
    });

    testWidgets('a pause for authorisation or space needs the user', (
      tester,
    ) async {
      for (final (reason, section, label) in [
        ('user', '等待中 (1)', '已暂停 · 0/1 项'),
        ('needs_reauth', '需要处理 (1)', '需要重新授权'),
        ('storage_quota_exceeded', '需要处理 (1)', '空间不足'),
      ]) {
        await openUploads(tester, [
          _upload('a', DriveBackupState.queued),
        ], pausedReason: reason);
        expect(sections(tester), [section], reason: reason);
        expect(find.textContaining(label), findsWidgets, reason: reason);
        expect(find.text('恢复'), findsOneWidget);
      }
    });

    testWidgets('group operations reach the files they are for', (
      tester,
    ) async {
      final gateway = await openUploads(tester, [
        _upload('done', DriveBackupState.done),
        _upload('failed', DriveBackupState.failed, index: 2),
        _upload('queued', DriveBackupState.queued, index: 3),
        _upload('missing', DriveBackupState.cloudMissing, index: 4),
      ]);
      expect(find.byTooltip('移除整组'), findsNothing);
      for (final tooltip in ['重试整组', '取消整组', '重新备份']) {
        await tester.tap(find.byTooltip(tooltip));
        await settle(tester);
      }
      expect(gateway.calls, [
        'retry failed',
        'cancel queued',
        'rebackup xhs:$_id',
      ]);
      gateway
        ..calls.clear()
        ..jobs = [
          for (final job in gateway.jobs)
            if (job.state != DriveBackupState.queued) job,
        ];
      gateway.events.add(_progress('none', type: 'job_state'));
      await settle(tester);
      expect(find.byTooltip('取消整组'), findsNothing);
      await tester.tap(find.byTooltip('移除整组'));
      await settle(tester);
      expect(gateway.calls, ['cancel failed', 'cancel missing']);
    });

    testWidgets('a long press copies the file name, the ID and the link', (
      tester,
    ) async {
      await save(tester, [
        HistoryRecord(
          platform: 'xhs',
          postId: _id,
          postUrl: _url,
          title: '海边日落',
          fileCount: 1,
          createdAt: DateTime(2026, 12),
        ),
      ]);
      await openUploads(tester, [
        _upload('photo', DriveBackupState.queued),
        _upload('other', DriveBackupState.queued, post: 'ffff000011112222'),
      ]);
      Future<void> copy(Finder card, String entry) async {
        await tester.longPress(card);
        await settle(tester);
        await tester.tap(find.text(entry));
        await settle(tester);
      }

      await copy(find.text('海边日落'), '复制帖子 ID');
      await copy(find.text('海边日落'), '复制原帖链接');
      // The post without a record has no link to offer.
      await tester.longPress(find.text('ffff0000'));
      await settle(tester);
      expect(find.text('复制原帖链接'), findsNothing);
      expect(find.text('复制文件名'), findsNothing);
      await tester.tap(find.text('复制帖子 ID'));
      await settle(tester);
      expect(copied, [_id, _url, 'ffff000011112222']);

      await tester.tap(find.byTooltip('展开').first);
      await settle(tester);
      await tester.longPress(find.text('第 1 项'));
      await settle(tester);
      expect(find.text('photo.jpg'), findsOneWidget);
      await tester.tap(find.text('复制文件名'));
      await settle(tester);
      expect(copied.last, 'photo.jpg');
      expect(PostJump.request.value, isNull);
    });

    testWidgets('a tap asks for the post, a missing file is backed up', (
      tester,
    ) async {
      final gateway = await openUploads(tester, [
        _upload('gone', DriveBackupState.cloudMissing),
        _upload('ok', DriveBackupState.done, index: 2),
      ]);
      await tester.tap(find.text('66aabbcc'));
      expect(PostJump.request.value, (platform: 'xhs', postId: _id));
      PostJump.request.value = null;
      await expand(tester);
      await tester.tap(find.text('第 2 项'));
      expect(PostJump.request.value, (platform: 'xhs', postId: _id));
      PostJump.request.value = null;
      await tester.tap(find.text('云端缺失 · 点击重新备份'));
      await settle(tester);
      expect(PostJump.request.value, isNull);
      expect(gateway.calls, ['rebackup xhs:$_id']);
    });

    testWidgets('progress rebuilds only the post and the file it is about', (
      tester,
    ) async {
      final gateway = await openUploads(tester, [
        for (var i = 0; i < 400; i++)
          for (var file = 1; file <= 3; file++)
            _upload(
              'p$i-$file',
              DriveBackupState.uploading,
              post: 'post$i',
              index: file,
              downloadedAt: 1700000000000 - i * 60000,
            ),
      ]);
      expect(sections(tester), ['进行中 (400)']);
      await expand(tester);
      final built = <String>[];
      TransferQueueView.onRowBuilt = built.add;
      gateway.events.add(_progress('p0-2', uploaded: 500));
      await settle(tester);
      expect(built, unorderedEquals(['xhs:post0', 'xhs:post0|p0-2']));
      expect(find.textContaining('上传中 50%'), findsOneWidget);

      // A post that is not in view builds nothing.
      built.clear();
      gateway.events.add(_progress('p399-1', uploaded: 500));
      await settle(tester);
      expect(built, isEmpty);

      // Reading an unchanged queue again builds nothing either.
      gateway.jobs = [
        for (final job in gateway.jobs)
          job.assetId == 'p0-2' || job.assetId == 'p399-1'
              ? job.copyWith(uploadedBytes: 500)
              : job,
      ];
      gateway.events.add(_progress('none', type: 'job_state'));
      await settle(tester);
      expect(built, isEmpty);

      // Only what comes into view is built while scrolling.
      await tester.drag(find.byType(ListView), const Offset(0, -600));
      await settle(tester);
      expect(built, isNotEmpty);
      expect(built.length, lessThan(40));
    });
  });

  testWidgets('narrow screens and large text do not overflow', (tester) async {
    await tester.binding.setSurfaceSize(const Size(360, 640));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await openUploads(tester, [
      _upload('done', DriveBackupState.done),
      _upload('failed', DriveBackupState.failed, index: 2, reason: '很长' * 30),
      _upload('queued', DriveBackupState.queued, index: 3),
      _upload('missing', DriveBackupState.cloudMissing, index: 4),
    ]);
    await expand(tester);
    expect(tester.takeException(), isNull);
    tasks = [
      _task('xfer_old', 'paused', index: 4),
      _task('restore5', 'failed', index: 5, restore: true),
    ];
    await openDownloads(tester, [
      _batch('one', [
        _job(1, JobState.paused, transferState: 'storage_full'),
        _job(2, JobState.failed, transferState: 'failed'),
      ], title: '很长的标题' * 10),
    ]);
    await expand(tester);
    expect(tester.takeException(), isNull);
  });

  group('the download queue', () {
    testWidgets('records of one post are one group with one row per file', (
      tester,
    ) async {
      tasks = [
        _task('xfer_old', 'paused', index: 4),
        _task('restore5', 'running', index: 5, restore: true),
      ];
      await openDownloads(tester, [
        _batch('one', [
          _job(1, JobState.done, transferState: 'done'),
          _job(2, JobState.failed, transferState: 'failed'),
        ]),
        // The second try of file 2 is what counts.
        _batch('two', [
          _job(2, JobState.active, transferState: 'running', prefix: 'b'),
          _job(3, JobState.queued, transferState: 'queued', prefix: 'b'),
        ]),
      ]);
      expect(sections(tester), ['进行中 (1)']);
      expect(find.text('海边日落'), findsOneWidget);
      expect(find.text('66aabbcc'), findsOneWidget);
      expect(find.byType(PlatformTag), findsOneWidget);
      expect(find.textContaining(' · 1/5 项'), findsOneWidget);
      expect(find.textContaining('项失败'), findsNothing);
      await expand(tester);
      for (var i = 1; i <= 5; i++) {
        expect(find.text('第 $i 项'), findsOneWidget);
      }
      expect(find.text('从云端恢复 · 下载中'), findsOneWidget);
      expect(find.textContaining('主动暂停'), findsWidgets);
    });

    testWidgets('a partly failed post needs the user and is retried', (
      tester,
    ) async {
      final done = _batch('done', [_job(1, JobState.done)]);
      final failed = _batch('failed', [
        _job(2, JobState.done, prefix: 'b'),
        _job(3, JobState.failed, prefix: 'b')..error = '服务器拒绝',
      ]);
      await openDownloads(tester, [done, failed]);
      expect(sections(tester), ['需要处理 (1)']);
      expect(find.text('部分成功 · 2/3 项 · 1 项失败'), findsOneWidget);
      expect(find.byTooltip('重试'), findsOneWidget);
      expect(find.byTooltip('暂停下载'), findsNothing);
      expect(find.byTooltip('删除'), findsOneWidget);
      await expand(tester);
      expect(find.text('下载失败（服务器拒绝）'), findsOneWidget);
      expect(find.byTooltip('重试此文件'), findsOneWidget);
    });

    testWidgets('pausing leaves finished records alone', (tester) async {
      final running = _batch('running', [
        _job(1, JobState.active, transferState: 'running'),
      ]);
      final done = _batch('done', [
        _job(2, JobState.done, transferState: 'done', prefix: 'b'),
      ]);
      await openDownloads(tester, [running, done]);
      await tester.tap(find.byTooltip('暂停下载'));
      await settle(tester);
      expect(operations, ['pause xfer_a1']);
      expect(running.isPaused, isTrue);
      expect(done.jobs.single.state, JobState.done);
      expect(sections(tester), ['等待中 (1)']);
      expect(find.textContaining('已暂停 · 1/2 项'), findsOneWidget);
      operations.clear();
      await tester.tap(find.text('继续'));
      await settle(tester);
      expect(operations.where((o) => o.endsWith('b2')), isEmpty);
      expect(running.isPaused, isFalse);
    });

    testWidgets('cancelling a post keeps its finished record', (tester) async {
      await save(tester, const []);
      tasks = [
        _task('xfer_old', 'paused', index: 4),
        _task('restore5', 'running', index: 5, restore: true),
      ];
      await openDownloads(tester, [
        _batch('running', [
          _job(1, JobState.active, transferState: 'running'),
        ]),
        _batch('done', [
          _job(2, JobState.done, transferState: 'done', prefix: 'b'),
        ]),
      ]);
      await tester.tap(find.byTooltip('取消'));
      await settle(tester);
      expect(find.textContaining('已保存到相册的文件不受影响'), findsOneWidget);
      expect(operations, isEmpty);
      await tester.tap(find.text('取消并删除'));
      await pumpUntilUi(
        tester,
        description: 'every unfinished record is cancelled',
        ready: () => operations.length >= 3,
        frameDuration: const Duration(milliseconds: 40),
      );
      await settle(tester);
      expect(operations, [
        'cancel xfer_a1',
        'cancel restore5',
        'discardDownload xfer_old',
      ]);
      expect(manager.getBatchForTesting('running'), isNull);
      expect(manager.getBatchForTesting('done'), isNotNull);
    });

    testWidgets('deleting removes the records and says the files stay', (
      tester,
    ) async {
      await openDownloads(tester, [
        _batch('one', [_job(1, JobState.done)]),
        _batch('two', [_job(2, JobState.done, prefix: 'b')]),
      ]);
      expect(sections(tester), ['已完成 (1)']);
      expect(find.text('海边日落'), findsNothing);
      await tester.tap(find.text('已完成 (1)'));
      await settle(tester);
      expect(find.text('已完成 · 2/2 项'), findsOneWidget);
      await tester.tap(find.byTooltip('删除'));
      await settle(tester);
      expect(find.text('只删除队列记录，不会删除已保存到相册的文件。'), findsOneWidget);
      await tester.tap(find.text('删除'));
      await settle(tester);
      expect(find.text('没有正在下载的任务'), findsOneWidget);
      expect(operations, isEmpty);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getStringList('downloadQueueHidden136'), hasLength(2));
    });

    testWidgets('a restore that failed after the download is not hidden', (
      tester,
    ) async {
      final later = DateTime.now().millisecondsSinceEpoch + 60000;
      tasks = [
        _task('restore1', 'failed', index: 1, restore: true, updatedAt: later),
      ];
      await openDownloads(tester, [
        _batch('one', [_job(1, JobState.done)]),
      ]);
      expect(sections(tester), ['需要处理 (1)']);
      expect(find.text('恢复失败 · 0/1 项 · 1 项失败'), findsOneWidget);
      await tester.tap(find.byTooltip('重试'));
      await settle(tester);
      expect(operations, ['retry restore1']);
    });

    testWidgets('the menu retries every failed post', (tester) async {
      tasks = [_task('restore1', 'failed', index: 1, restore: true)];
      await openDownloads(tester);
      await tester.tap(find.byTooltip('下载队列操作'));
      await settle(tester);
      expect(find.text('清空失败'), findsOneWidget);
      expect(find.text('清空已完成'), findsOneWidget);
      expect(find.text('全部取消'), findsNothing);
      await tester.tap(find.text('重试全部失败'));
      await settle(tester);
      expect(operations, ['retry restore1']);
    });

    testWidgets('a tap asks for the post and a long press copies', (
      tester,
    ) async {
      await openDownloads(tester, [
        _batch('one', [_job(1, JobState.queued)]),
        _batch(
          'two',
          [_job(1, JobState.queued, prefix: 'b')],
          post: 'ffff000011112222',
          title: '',
          author: '只有作者',
        ),
      ]);
      await tester.tap(find.text('只有作者'));
      expect(PostJump.request.value, (
        platform: 'xhs',
        postId: 'ffff000011112222',
      ));
      for (final entry in ['复制帖子 ID', '复制原帖链接']) {
        await tester.longPress(find.text('海边日落'));
        await settle(tester);
        await tester.tap(find.text(entry));
        await settle(tester);
      }
      expect(copied, [_id, _url]);
    });

    testWidgets('progress rebuilds only the post and the file it is about', (
      tester,
    ) async {
      final batches = [
        for (var i = 0; i < 300; i++)
          _batch(
            'b$i',
            [
              for (var file = 1; file <= 2; file++)
                _job(
                    file,
                    JobState.active,
                    transferState: 'running',
                    prefix: 'b$i-',
                  )
                  ..expectedBytes = 1000
                  ..progress = 0.1,
            ],
            post: 'post$i',
            title: '帖子 $i',
            startedAt: (1000 - i) * 1000000,
          ),
      ];
      await openDownloads(tester, batches);
      expect(sections(tester), ['进行中 (300)']);
      await expand(tester);
      final built = <String>[];
      TransferQueueView.onRowBuilt = built.add;
      batches.first.jobs.last.progress = 0.5;
      batches.last.jobs.last.progress = 0.5;
      await tester.pump(const Duration(seconds: 2));
      await settle(tester);
      expect(built, unorderedEquals(['xhs:post0', 'xhs:post0|2i']));
      built.clear();
      await tester.pump(const Duration(seconds: 2));
      await settle(tester);
      expect(built, isEmpty);
    });
  });
}

DriveUploadEvent _progress(
  String assetId, {
  int uploaded = 0,
  String type = 'job_progress',
}) => DriveUploadEvent(
  type: type,
  assetId: assetId,
  state: DriveBackupState.uploading,
  uploadedBytes: uploaded,
  totalBytes: 1000,
);
