import 'dart:convert';
import 'package:easysave/core/models.dart';
import 'package:easysave/pages/storage_usage_page.dart';
import 'package:easysave/pages/download_queue_page.dart';
import 'package:easysave/services/download_manager.dart';
import 'package:easysave/services/transfer_client.dart';
import 'package:easysave/services/unfinished_downloads.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

const id = '654321abcdef012345678901';
const url = 'https://www.xiaohongshu.com/explore/$id';
Map<String, Object?> task(String state) => {
  'jobId': 'xfer_a',
  'batchId': 'a',
  'direction': 'download',
  'platform': 'xhs',
  'postId': id,
  'itemIndex': 1,
  'postUrl': url,
  'state': state,
  'createdAt': 100,
  'updatedAt': 200,
  'bytesRead': 1024,
  'totalBytes': 2048,
  'breakpointBytes': 1030,
};
DownloadBatch batch(String key, JobState state) => DownloadBatch(
  batchId: key,
  album: 'EasySave',
  platform: 'xhs',
  postId: id,
  postUrl: url,
  usesNewTransferPipeline: true,
  jobs: [
    DownloadJob(
        key: key,
        label: '测试',
        filename: 'a.jpg',
        urls: const [url],
        isImage: true,
        itemIndex: 1,
      )
      ..transferJobId = 'xfer_$key'
      ..state = state
      ..usesNewTransferPipeline = true,
  ],
);
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final manager = DownloadManager.instance;
  const channel = MethodChannel(TransferClient.channelName);
  const storage = MethodChannel('easysave/storage_usage');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late List<Map<String, Object?>> jobs;
  late List<String> operations;
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    manager.clearBatchesForTesting();
    jobs = [task('paused')];
    operations = [];
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'snapshot') return jobs;
      operations.add(call.method);
      if (call.method == 'discardDownload') {
        expect(call.arguments['createdAt'], 100);
        expect(call.arguments['updatedAt'], 200);
        jobs.clear();
        return true;
      }
      return null;
    });
  });
  tearDown(() {
    messenger.setMockMethodCallHandler(channel, null);
    messenger.setMockMethodCallHandler(storage, null);
    manager.clearBatchesForTesting();
  });
  test(
    'missing batches, mixed terminal states, reminders and no duplicates',
    () {
      final all = [
        for (final state in [
          'paused',
          'interrupted',
          'storage_full',
          'waiting_network',
          'failed',
          'done',
          'canceled',
        ])
          TransferJobSnapshot.fromMap({...task(state), 'jobId': 'xfer_$state'}),
      ];
      final result = UnfinishedDownloads.match([], all);
      expect(result.detached.length, 5);
      expect(result.paused.length, 3);
      expect(result.bytes, 3090);
      expect(result.reminder(200 + 3 * 86400000), isNull);
      expect(result.reminder(201 + 3 * 86400000), contains('3 个下载'));
      expect(
        UnfinishedDownloads.match(
          [batch('a', JobState.paused)],
          [TransferJobSnapshot.fromMap(task('paused'))],
        ).detached,
        isEmpty,
      );
    },
  );
  testWidgets('attached paused task stays in the queue until confirmed', (
    tester,
  ) async {
    final old = batch('a', JobState.paused);
    manager.setBatchForTesting(old);
    await tester.pumpWidget(const MaterialApp(home: DownloadQueuePage()));
    await tester.pumpAndSettle();
    expect(find.text('继续'), findsOneWidget);
    expect(find.textContaining('已暂停'), findsWidgets);
    expect(find.text('未完成的下载'), findsNothing);
    await tester.tap(find.byTooltip('取消并删除已下载部分'));
    await tester.pumpAndSettle();
    expect(find.text('取消并删除已下载部分'), findsOneWidget);
    await tester.tap(find.widgetWithText(TextButton, '取消'));
    await tester.pumpAndSettle();
    expect(old.isPaused, isTrue);
    expect(operations, isEmpty);
    await tester.pumpWidget(const SizedBox());
  });
  test(
    'recent history cap keeps a native pause even if Flutter settled',
    () async {
      final old = batch('a', JobState.done)..settledAt = 1;
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('easysave_batch_a', jsonEncode(old.toJson()));
      await prefs.setStringList('easysave_batches', [
        'a',
        for (int i = 1; i < 10; i++) 'b$i',
      ]);
      manager.throttlePersistProgressForTesting(
        batch('new', JobState.active),
        0.3,
      );
      await pumpEventQueue();
      expect(
        prefs.getStringList('easysave_batches'),
        containsAll(['a', 'new']),
      );
      expect(prefs.containsKey('easysave_batch_a'), isTrue);
    },
  );
  test('failed batch discard rejects a race with resume', () async {
    final old = batch('a', JobState.failed);
    jobs = [task('running')];
    await expectLater(manager.discardFailedDownloads(old), throwsStateError);
    expect(operations, isEmpty);
    jobs = [task('failed')];
    await manager.discardFailedDownloads(old);
    expect(operations, ['discardDownload']);
  });
  test('reparse, verify identity, start new batch before discarding', () async {
    final job = TransferJobSnapshot.fromMap(task('paused'));
    Future<bool> attempt(String post, bool queued) => freshDownload(
      job,
      parse: (link) async {
        expect(link, url);
        operations.add('parse');
        return ParsedPost(
          id: post,
          platform: 'xhs',
          url: url,
          author: PostAuthor(),
          items: [MediaItem(type: 'image', url: 'https://example.com')],
        );
      },
      start: (p, i) async {
        expect(i, 0);
        operations.add('start');
        return queued;
      },
      discard: TransferClient().discardDownload,
    );
    expect(await attempt('other', true), isFalse);
    expect(await attempt(id, false), isFalse);
    expect(jobs, isNotEmpty);
    expect(await attempt(id, true), isTrue);
    expect(operations, [
      'parse',
      'parse',
      'start',
      'parse',
      'start',
      'discardDownload',
    ]);
    expect(
      TransferJobSnapshot.fromMap({
        ...task('paused'),
        'postUrl': 'https://example.com/$id',
      }).reliableLink,
      isNull,
    );
  });
  testWidgets(
    'storage routes to detached task, cancellation needs confirmation',
    (tester) async {
      messenger.setMockMethodCallHandler(
        storage,
        (call) async => {
          'bytes': {'transfers': 1030},
          'counts': {'transfers': 2},
          'available': 100,
          'skipped': 0,
        },
      );
      await tester.pumpWidget(const MaterialApp(home: StorageUsagePage()));
      await tester.pumpAndSettle();
      expect(find.textContaining('1 个暂停的下载'), findsOneWidget);
      await tester.tap(find.text('去处理'));
      await tester.pumpAndSettle();
      expect(find.text('未完成的下载'), findsOneWidget);
      expect(find.textContaining('主动暂停'), findsOneWidget);
      expect(find.textContaining('1.0 KiB / 2.0 KiB'), findsOneWidget);
      expect(find.text('继续'), findsNothing);
      expect(find.text('重新下载'), findsOneWidget);
      await tester.tap(find.text('取消并释放空间'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('返回'));
      await tester.pumpAndSettle();
      expect(operations, isEmpty);
      await tester.tap(find.text('取消并释放空间'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('取消并释放空间').last);
      await tester.pumpAndSettle();
      expect(operations, ['discardDownload']);
      expect(find.text('未完成的下载'), findsNothing);
      await tester.pumpWidget(const SizedBox());
    },
  );
  test(
    'stale cleanup, supersession, deletion and explicit removal protect native work',
    () async {
      final old = batch('a', JobState.failed)..settledAt = 1;
      manager.setBatchForTesting(old);
      final prefs = await SharedPreferences.getInstance();
      await prefs.setStringList('easysave_batches', ['a']);
      await prefs.setString('easysave_batch_a', jsonEncode(old.toJson()));
      await manager.forgetSupersededFailuresForTesting(
        batch('b', JobState.done),
      );
      expect(prefs.containsKey('easysave_batch_a'), isTrue);
      await manager.clearTerminalBatchesForPost(id);
      expect(prefs.containsKey('easysave_batch_a'), isTrue);
      old.jobs.first.state = JobState.done;
      await prefs.setString('easysave_batch_a', jsonEncode(old.toJson()));
      expect((await manager.cleanupStaleBatches()).removed, 0);
      await expectLater(manager.removeBatch(old), throwsStateError);
      expect(prefs.containsKey('easysave_batch_a'), isTrue);
      jobs.clear();
      expect((await manager.cleanupStaleBatches()).removed, 1);
    },
  );
}
