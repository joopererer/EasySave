import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:easysave/core/dev_log.dart';
import 'package:easysave/services/download_manager.dart';
import 'package:easysave/services/gallery_locator_service.dart';
import 'package:easysave/services/history_db.dart';
import 'package:easysave/services/settings.dart';
import 'package:easysave/services/transfer_client.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// Native side of the pipeline. The claim always succeeds, like the real one
/// does a minute after the first engine took it.
class _Service extends TransferClient {
  final controller = StreamController<TransferEvent>.broadcast(sync: true);
  final enqueued = <String>[];
  final acked = <String>[];
  int claims = 0;

  /// Answers of `snapshot`, in order; the last one repeats.
  List<List<TransferJobSnapshot>> snapshots = [const []];
  List<TransferJobSnapshot> pending = const [];
  void Function(String jobId)? onEnqueue;
  bool snapshotFails = false;

  @override
  Stream<TransferEvent> get events => controller.stream;

  @override
  Future<List<TransferJobSnapshot>> snapshot() async {
    final next = snapshots.first;
    if (snapshots.length > 1) {
      snapshots = snapshots.sublist(1);
    } else if (snapshotFails) {
      throw TimeoutException('snapshot');
    }
    return next;
  }

  @override
  Future<List<TransferJobSnapshot>> queryHistoryPending() async => pending;

  @override
  Future<bool> claimHistoryWrite(String batchId) async {
    claims++;
    return true;
  }

  @override
  Future<bool> ackHistoryWritten(
    List<String> jobIds, {
    List<Map<String, Object?>>? files,
    List<Map<String, Object?>>? posts,
  }) async {
    acked.addAll(jobIds);
    return true;
  }

  @override
  Future<bool> claimMigration(String batchId) async => true;

  @override
  Future<bool> retry(String jobId) async => true;

  @override
  Future<String> enqueue({
    String? jobId,
    String direction = 'download',
    String category = 'image',
    String? batchId,
    String? pairId,
    String? fakePlan,
    String? url,
    Map<String, String>? headers,
    String? cookie,
    List<String>? allowedCookieDomains,
    List<Map<String, dynamic>>? policyHosts,
    String? mime,
    String? policyKey,
    Map<String, dynamic>? provenance,
    int? batchTotalCount,
    String? platform,
    String? postId,
    int? itemIndex,
    String? role,
    String? mediaId,
  }) async {
    enqueued.add(jobId!);
    onEnqueue?.call(jobId);
    return jobId;
  }
}

var _seq = 0;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final dm = DownloadManager.instance;
  late _Service service;
  late HistoryDb db;
  late Directory temp;
  late String batchId;
  late String postId;

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    HistoryDb.resetInstanceForTesting();
    GalleryLocatorService.instance.resetForTesting();
    db = await HistoryDb.instance(dbPath: ':memory:');
    HistoryDb.setInstanceForTesting(db);
    temp = await Directory.systemTemp.createTemp('v1191_');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (_) async => temp.path,
        );
    dm.resetReadyForTesting();
    dm.clearBatchesForTesting();
    dm.transfersDirForTesting = () async => Directory('${temp.path}/transfers');
    dm.settingsLoaderForTesting = () async => AppSettings();
    dm.transferClientForTesting = service = _Service();
    dm.subscribeTransferEventsForTesting();
    _seq++;
    batchId = 'background-v1191-$_seq';
    postId = 'post-v1191-$_seq';
  });

  tearDown(() async {
    dm.clearBatchesForTesting();
    dm.transferClientForTesting = null;
    dm.transfersDirForTesting = null;
    dm.settingsLoaderForTesting = null;
    dm.resetReadyForTesting();
    await service.controller.close();
    HistoryDb.resetInstanceForTesting();
    GalleryLocatorService.instance.resetForTesting();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          null,
        );
    try {
      await temp.delete(recursive: true);
    } catch (_) {}
  });

  String jobId(int i) => 'xfer_$batchId-$i';

  /// A copy of the bubble's batch: the first [done] files are saved.
  DownloadBatch batch(int count, {int? done, bool knowsIds = true}) =>
      DownloadBatch(
        batchId: batchId,
        startedAt: 1700000000000,
        album: 'EasySave',
        postUrl: 'https://www.xiaohongshu.com/explore/$postId',
        platform: 'xhs',
        postId: postId,
        source: DownloadBatch.sourceBackground,
        pipeline: DownloadBatch.pipelineTransfer,
        jobs: [
          for (var i = 1; i <= count; i++)
            DownloadJob(
                key: '$batchId-$i',
                label: '$i',
                filename: '${postId}_$i.jpg',
                urls: ['https://sns-img.xhscdn.com/$postId/$i.jpg'],
                isImage: true,
                itemIndex: i,
              )
              ..usesNewTransferPipeline = true
              ..transferJobId = knowsIds || i <= (done ?? count)
                  ? jobId(i)
                  : null
              ..state = i <= (done ?? count) ? JobState.done : JobState.queued
              ..saved = i <= (done ?? count)
              ..mediaId = i <= (done ?? count) ? '${1000 + i}' : null
              ..savedTitle = i <= (done ?? count) ? '${postId}_$i.jpg' : null
              ..relativePath = 'Pictures/EasySave/'
              ..md5 = 'm$i'
              ..fileBytes = 10,
        ],
      );

  DownloadBatch settled(int count) => batch(count)
    ..historyWritten = true
    ..settledAt = 1700000005000;

  Future<void> store(DownloadBatch b) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList('easysave_batches', [b.batchId]);
    await prefs.setString(
      'easysave_batch_${b.batchId}',
      jsonEncode(b.toJson()),
    );
  }

  Future<DownloadBatch> stored() async {
    final prefs = await SharedPreferences.getInstance();
    return DownloadBatch.fromJson(
      (jsonDecode(prefs.getString('easysave_batch_$batchId')!) as Map)
          .cast<String, Object?>(),
    );
  }

  TransferJobSnapshot snap(int i, String state) => TransferJobSnapshot(
    jobId: jobId(i),
    direction: 'download',
    state: state,
    retryCount: 0,
    batchId: batchId,
    category: 'image',
    createdAt: 1,
    updatedAt: 1,
    mediaId: state == 'done' ? '${1000 + i}' : null,
    title: state == 'done' ? '${postId}_$i.jpg' : null,
    relativePath: 'Pictures/EasySave/',
    md5: 'm$i',
    fileSize: 10,
  );

  TransferCompletedEvent completed(int i) => TransferCompletedEvent(
    jobId: jobId(i),
    mediaId: '${1000 + i}',
    title: '${postId}_$i.jpg',
    relativePath: 'Pictures/EasySave/',
    md5: 'm$i',
    fileSize: 10,
  );

  Future<List<String?>> rows() async => [
    for (final f
        in (await db.getByPostId(postId, platform: 'xhs'))?.files ??
            const <HistoryFile>[])
      f.mediaId,
  ];

  Future<void> partFile(int i) async {
    final file = File('${temp.path}/transfers/${jobId(i)}.part');
    await file.create(recursive: true);
    await file.writeAsBytes([1, 2, 3]);
  }

  Future<void> until(bool Function() ready, String what) async {
    for (var i = 0; i < 300 && !ready(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(ready(), isTrue, reason: what);
  }

  bool logged(String text) => DevLog.recentLines(
    200,
  ).any((l) => l.contains(text) && l.contains(batchId));

  group('a batch the bubble engine settled', () {
    test('is not settled again after its snapshot was overwritten', () async {
      await writeBatchHistory(db, batch(2), recovered: false);
      await store(batch(2)); // The main engine's copy, settlement lost.

      await dm.repairUnsettledSavedBatchesForTesting();

      expect(service.claims, 0);
      expect(service.acked, isEmpty);
      expect(await rows(), ['1001', '1002']);
      expect((await stored()).settledAt, isNotNull);
      expect((await stored()).historyWritten, isTrue);
      expect(logged('settle_repair batch='), isFalse);
      expect(logged('batch_settle_skipped'), isTrue);
      // The next start has nothing left to do.
      expect(await dm.repairUnsettledSavedBatchesForTesting(), isFalse);
    });

    test('keeps its settlement when the other engine persists', () async {
      await writeBatchHistory(db, batch(5), recovered: false);
      final mine = batch(5, done: 4);
      dm.setBatchForTesting(mine);
      await store(settled(5));

      service.controller.add(completed(5));
      await until(() => mine.settledAt != null, 'settlement adopted');
      await until(() => logged('batch_settle_skipped') || mine.isTerminal, 'done');

      expect(service.claims, 0);
      expect((await stored()).settledAt, 1700000005000);
      expect(await rows(), ['1001', '1002', '1003', '1004', '1005']);
    });

    test('finishes a stale copy in the queue on the next reconcile', () async {
      final mine = batch(5, done: 4);
      dm.setBatchForTesting(mine);
      await store(settled(5));

      final shown = (await dm.liveBatches()).single;
      expect(shown.isTerminal, isTrue);
      expect(shown.itemDone, 5);
      await dm.reconcileForTesting();

      expect(mine.isTerminal, isTrue);
      expect(service.claims, 0);
      expect(service.enqueued, isEmpty);
    });

    test('is acknowledged once when its files are still pending', () async {
      await writeBatchHistory(db, batch(2), recovered: false);
      await store(batch(2));
      service.pending = [snap(1, 'done'), snap(2, 'done')];

      await dm.reconcileTransferHistoryPending(db: db);

      expect(service.claims, 0);
      expect(service.acked, [jobId(1), jobId(2)]);
      expect(await rows(), ['1001', '1002']);
    });
  });

  test('a batch nobody settled still gets its history', () async {
    await store(batch(2));
    await dm.repairUnsettledSavedBatchesForTesting();
    expect(service.claims, 1);
    expect(await rows(), ['1001', '1002']);
  });

  test('a file missing from the record is still added', () async {
    await writeBatchHistory(db, batch(1), recovered: false);
    await store(batch(2));
    await dm.repairUnsettledSavedBatchesForTesting();
    expect(service.claims, 1);
    expect(await rows(), ['1001', '1002']);
  });

  test('a retry in this engine is not undone by the old settlement', () async {
    final mine = settled(2);
    mine.jobs.last
      ..state = JobState.failed
      ..saved = false
      ..mediaId = null;
    await store(mine);
    dm.setBatchForTesting(mine);
    service.snapshots = [
      [snap(1, 'done'), snap(2, 'failed')],
    ];

    await dm.retryJob(mine, mine.jobs.last);

    expect(mine.jobs.last.state, JobState.queued);
    expect(mine.settledAt, isNull);
    expect((await stored()).settledAt, isNull);
  });

  test('recovery after the checkpoint is gone keeps the record', () async {
    await writeBatchHistory(db, batch(5), recovered: false);
    // Checkpoints are removed and the album answers "not found" for each file.
    GalleryLocatorService.instance.presenceProbeForTesting = (_) async => false;

    await writeBatchHistory(db, batch(5), recovered: true);
    final lost = batch(5);
    for (final job in lost.jobs) {
      job.mediaId = null;
    }
    await writeBatchHistory(db, lost, recovered: true);

    expect(await rows(), ['1001', '1002', '1003', '1004', '1005']);
  });

  group('a job missing from an outdated snapshot', () {
    late DownloadBatch mine;

    setUp(() async {
      mine = batch(5, done: 4);
      dm.setBatchForTesting(mine);
      await partFile(5);
    });

    test('is not enqueued again while it is finishing', () async {
      service.snapshots = [
        [for (var i = 1; i <= 4; i++) snap(i, 'done')],
        [for (var i = 1; i <= 4; i++) snap(i, 'done'), snap(5, 'finishing')],
      ];
      await dm.syncTransferBatchesFromSnapshotForTesting();

      expect(service.enqueued, isEmpty);
      expect(mine.jobs.last.state, JobState.active);
      expect(mine.jobs.last.isFinishing, isTrue);
      expect(logged('action=reenqueue'), isFalse);
    });

    test('completes the batch when it is already done', () async {
      service.snapshots = [
        [for (var i = 1; i <= 4; i++) snap(i, 'done')],
        [for (var i = 1; i <= 5; i++) snap(i, 'done')],
      ];
      await dm.syncTransferBatchesFromSnapshotForTesting();

      expect(service.enqueued, isEmpty);
      expect(mine.isTerminal, isTrue);
      expect(mine.itemDone, 5);
      expect(await rows(), hasLength(5));
    });

    test('is left alone when the service does not answer', () async {
      service.snapshots = [
        [for (var i = 1; i <= 4; i++) snap(i, 'done')],
        const [],
      ];
      service.snapshotFails = true;
      await dm.syncTransferBatchesFromSnapshotForTesting();
      expect(service.enqueued, isEmpty);
      expect(mine.jobs.last.transferState, isNot('interrupted'));
    });

    test('shows the real state when the enqueue came too late', () async {
      service.onEnqueue = (_) => service.snapshots = [
        [for (var i = 1; i <= 5; i++) snap(i, 'done')],
      ];
      await dm.syncTransferBatchesFromSnapshotForTesting();

      expect(service.enqueued, [jobId(5)]);
      expect(mine.jobs.last.state, JobState.done);
      expect(mine.isTerminal, isTrue);
    });
  });

  test('a file enqueued after the copy was loaded still completes', () async {
    final mine = batch(5, done: 4, knowsIds: false);
    dm.setBatchForTesting(mine);
    expect(mine.jobs.last.transferJobId, isNull);

    service.controller.add(completed(5));
    await until(() => mine.isTerminal, 'fifth file completed');

    expect(mine.jobs.last.transferJobId, jobId(5));
    await until(() => mine.settledAt != null, 'settled');
    expect(await rows(), hasLength(5));
  });

  test('a missed completion is picked up without touching other jobs', () async {
    final mine = batch(5, done: 3, knowsIds: false);
    dm.setBatchForTesting(mine);
    service.snapshots = [
      [for (var i = 1; i <= 4; i++) snap(i, 'done')],
    ];
    await dm.adoptFinishedTransfers();

    expect(mine.jobs[3].state, JobState.done);
    expect(mine.jobs[4].state, JobState.queued);
    expect(mine.jobs[4].transferState, isNot('interrupted'));
    expect(service.enqueued, isEmpty);
  });
}
