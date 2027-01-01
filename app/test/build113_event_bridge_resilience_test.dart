// build 113: event-bridge resilience.
//
// build 111 field logs showed 66 native state transitions and 0 Dart
// deliveries: a stream error/close killed the subscription and nothing rebuilt
// it. These tests pin the recovery contract on both bridges (Drive and
// transfer): a dead subscription is logged, re-established with backoff and
// followed by a snapshot pull that backfills whatever was missed.

import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:easysave/core/dev_log.dart';
import 'package:easysave/services/download_manager.dart';
import 'package:easysave/services/drive_backup_state.dart';
import 'package:easysave/services/drive_upload_service.dart';
import 'package:easysave/services/history_db.dart';
import 'package:easysave/services/settings.dart';
import 'package:easysave/services/transfer_client.dart';

import 'support/pump_until_ui.dart';

HistoryRecord _makeRecord({String postId = 'p1'}) {
  return HistoryRecord(
    id: 1,
    platform: 'xhs',
    postId: postId,
    postUrl: 'https://example.com/$postId',
    fileCount: 1,
    createdAt: DateTime.fromMillisecondsSinceEpoch(1700000000000),
    files: [
      HistoryFile(
        filename: 'a.jpg',
        savedAt: 1700000000000,
        mediaId: '101',
        status: FileStatus.found,
        itemIndex: 1,
        isImage: true,
        size: 1024,
      ),
    ],
  );
}

DriveUploadJobStatus _driveStatus(
  String assetId, {
  required DriveBackupState state,
  String platform = 'xhs',
  String postId = 'p1',
  int itemIndex = 1,
  String role = 'main',
}) {
  return DriveUploadJobStatus(
    assetId: assetId,
    mediaId: '101',
    platform: platform,
    postId: postId,
    itemIndex: itemIndex,
    role: role,
    fileName: 'a.jpg',
    mimeType: 'image/jpeg',
    downloadedAt: 1700000000000,
    expectedSize: 1024,
    uploadedBytes: state == DriveBackupState.done ? 1024 : 0,
    state: state,
  );
}

DriveUploadEvent _driveEvent(String assetId, DriveBackupState state) {
  return DriveUploadEvent(
    type: 'job_state',
    assetId: assetId,
    state: state,
    uploadedBytes: state == DriveBackupState.done ? 1024 : 0,
    totalBytes: 1024,
  );
}

/// Minimal shared [TransferClient] fake: a broadcast controller we can push
/// events (and errors) into, plus snapshot counting for the backfill assertion.
class _ConfigurableTransferClient extends TransferClient {
  _ConfigurableTransferClient();

  final StreamController<TransferEvent> controller =
      StreamController<TransferEvent>.broadcast();
  final List<Map<String, dynamic>> enqueued = [];
  List<TransferJobSnapshot> snapshots = const [];
  int snapshotCalls = 0;

  @override
  Stream<TransferEvent> get events => controller.stream;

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
    final id = jobId ?? '';
    enqueued.add({'jobId': id, 'batchId': batchId, 'url': url});
    return id;
  }

  @override
  Future<List<TransferJobSnapshot>> snapshot() async {
    snapshotCalls++;
    return snapshots;
  }

  @override
  Future<bool> claimHistoryWrite(String batchId) async => true;

  @override
  Future<bool> ackHistoryWritten(
    List<String> jobIds, {
    List<Map<String, Object?>>? files,
    List<Map<String, Object?>>? posts,
  }) async => true;

  @override
  Future<bool> claimMigration(String batchId) async => true;

  void dispose() {
    unawaited(controller.close());
  }
}

/// Two-job batch. `jobA` receives the events; `jobB` stays queued so the batch
/// never becomes terminal (which would trigger the history/settle path).
(DownloadBatch, DownloadJob) _buildTransferBatch() {
  final jobA = DownloadJob(
    key: 'b113-0',
    label: '图片',
    filename: 'a.jpg',
    urls: const ['https://sns-img.xhscdn.com/a.jpg'],
    isImage: true,
    itemIndex: 1,
  )
    ..usesNewTransferPipeline = true
    ..transferJobId = 'xfer_b113-0'
    ..state = JobState.queued
    ..transferState = 'queued';

  final jobB = DownloadJob(
    key: 'b113-1',
    label: '图片',
    filename: 'b.jpg',
    urls: const ['https://sns-img.xhscdn.com/b.jpg'],
    isImage: true,
    itemIndex: 2,
  )
    ..usesNewTransferPipeline = true
    ..transferJobId = 'xfer_b113-1'
    ..state = JobState.queued
    ..transferState = 'queued';

  final batch = DownloadBatch(
    batchId: 'b113',
    album: 'EasySave',
    platform: 'xhs',
    postId: 'p113',
    postUrl: 'https://www.xiaohongshu.com/explore/p113',
    source: DownloadBatch.sourceMain,
    jobs: [jobA, jobB],
    pipeline: DownloadBatch.pipelineTransfer,
  );
  return (batch, jobA);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  group('DriveBackupCoordinator event bridge', () {
    test(
      'events keep flowing after a service stopSelf -> restart cycle '
      '(queued -> uploading -> done)',
      () async {
        final controller = StreamController<DriveUploadEvent>.broadcast();
        final coord = DriveBackupCoordinator.forTest(
          eventStream: controller.stream,
          snapshotLoader: () async => const [],
          queueStatusLoader: () async =>
              DriveQueueStatus(pausedReason: null, wifiOnly: true),
        );
        await coord.ensureInitialized();
        expect(coord.eventBridgeAlive, isTrue);

        final rec = _makeRecord(postId: 'p2');
        expect(coord.statusForRecord(rec), DriveBackupState.none);

        // The native sink registry is process-level, so the Dart subscription
        // installed above survives TransferService.stopSelf() -> restart. A job
        // enqueued after the restart must still reach this listener.
        controller.add(_driveEvent('xhs:p2#1:main', DriveBackupState.queued));
        await pumpEventQueue();
        expect(coord.statusForRecord(rec), DriveBackupState.queued);

        controller.add(_driveEvent('xhs:p2#1:main', DriveBackupState.uploading));
        await pumpEventQueue();
        expect(coord.statusForRecord(rec), DriveBackupState.uploading);

        controller.add(_driveEvent('xhs:p2#1:main', DriveBackupState.done));
        await pumpEventQueue();
        expect(coord.statusForRecord(rec), DriveBackupState.done);
        expect(coord.eventBridgeAlive, isTrue);

        await controller.close();
        coord.dispose();
      },
    );

    test('stream error is logged, resubscribed with backoff and backfilled by snapshot',
        () async {
      final controller = StreamController<DriveUploadEvent>.broadcast();
      var snapshots = <DriveUploadJobStatus>[
        _driveStatus('xhs:p1#1:main', state: DriveBackupState.queued),
      ];
      var loads = 0;
      final coord = DriveBackupCoordinator.forTest(
        eventStream: controller.stream,
        snapshotLoader: () async {
          loads++;
          return snapshots;
        },
        queueStatusLoader: () async =>
            DriveQueueStatus(pausedReason: null, wifiOnly: true),
      )..resubBackoffBase = const Duration(milliseconds: 40);

      await coord.ensureInitialized();
      final rec = _makeRecord();
      expect(coord.statusForRecord(rec), DriveBackupState.queued);
      expect(loads, 1);
      DevLog.resetRecentForTesting();

      // The upload finished while the bridge was down: only the snapshot knows.
      snapshots = [
        _driveStatus('xhs:p1#1:main', state: DriveBackupState.done),
      ];
      controller.addError(StateError('bridge down'));
      await pumpEventQueue();

      expect(coord.eventBridgeAlive, isFalse);
      expect(
        DevLog.recentLines(200)
            .any((l) => l.contains('event_bridge state=lost attempt=1')),
        isTrue,
        reason: 'the lost transition must never be silent',
      );

      await waitFor(
        () => coord.eventBridgeAlive &&
            coord.statusForRecord(rec) == DriveBackupState.done,
        description: 'the snapshot arrives after the new subscription',
      );

      expect(coord.eventBridgeAlive, isTrue);
      expect(
        DevLog.recentLines(200)
            .any((l) => l.contains('event_bridge state=resubscribed attempt=1')),
        isTrue,
      );
      expect(loads, 2, reason: 'resubscribe must pull a snapshot');
      expect(coord.statusForRecord(rec), DriveBackupState.done);

      await controller.close();
      coord.dispose();
    });

    test('foreground resume rebuilds a dead subscription and refreshes', () async {
      final controller = StreamController<DriveUploadEvent>.broadcast();
      var snapshots = <DriveUploadJobStatus>[
        _driveStatus('xhs:p1#1:main', state: DriveBackupState.queued),
      ];
      var loads = 0;
      final coord = DriveBackupCoordinator.forTest(
        eventStream: controller.stream,
        snapshotLoader: () async {
          loads++;
          return snapshots;
        },
        queueStatusLoader: () async =>
            DriveQueueStatus(pausedReason: null, wifiOnly: true),
      )..resubBackoffBase = const Duration(seconds: 30);

      await coord.ensureInitialized();
      final rec = _makeRecord();
      expect(loads, 1);
      DevLog.resetRecentForTesting();

      snapshots = [
        _driveStatus('xhs:p1#1:main', state: DriveBackupState.done),
      ];
      controller.addError(StateError('died while backgrounded'));
      await pumpEventQueue();
      expect(coord.eventBridgeAlive, isFalse);

      // App comes back to the foreground before the 30s backoff fires.
      await coord.ensureEventBridge();

      expect(coord.eventBridgeAlive, isTrue);
      expect(loads, 2);
      expect(coord.statusForRecord(rec), DriveBackupState.done);
      expect(
        DevLog.recentLines(200).any(
          (l) => l.contains('event_bridge state=resubscribed') && l.contains('cause=resume'),
        ),
        isTrue,
      );

      await controller.close();
      coord.dispose();
    });

    test(
      'postStateListenable updates live across events and ignores catalog_sync_progress',
      () async {
        final controller = StreamController<DriveUploadEvent>.broadcast();
        final coord = DriveBackupCoordinator.forTest(
          eventStream: controller.stream,
          snapshotLoader: () async => const [],
          queueStatusLoader: () async =>
              DriveQueueStatus(pausedReason: null, wifiOnly: true),
        );
        await coord.ensureInitialized();

        final listenable = coord.postStateListenable('xhs', 'p_live');
        final seen = <DriveBackupState>[];
        listenable.addListener(() => seen.add(listenable.value));

        controller.add(
          DriveUploadEvent(
            type: 'catalog_sync_progress',
            assetId: '',
            state: DriveBackupState.done,
            uploadedBytes: 1,
            totalBytes: 3,
            reason: 'fetching_json',
            kind: 'catalog',
          ),
        );
        controller.add(_driveEvent('xhs:p_live#1:main', DriveBackupState.queued));
        await pumpEventQueue();
        controller.add(
          _driveEvent('xhs:p_live#1:main', DriveBackupState.uploading),
        );
        await pumpEventQueue();
        controller.add(
          _driveEvent('xhs:p_live#1:main', DriveBackupState.verifying),
        );
        await pumpEventQueue();
        controller.add(_driveEvent('xhs:p_live#1:main', DriveBackupState.done));
        await pumpEventQueue();

        expect(seen, [
          DriveBackupState.queued,
          DriveBackupState.uploading,
          DriveBackupState.verifying,
          DriveBackupState.done,
        ]);

        await controller.close();
        coord.dispose();
      },
    );
  });

  group('DownloadManager transfer event bridge', () {
    late Directory tempDir;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(const MethodChannel('gal'), (_) async => true);
      HistoryDb.resetInstanceForTesting();
      final db = await HistoryDb.instance(dbPath: ':memory:');
      HistoryDb.setInstanceForTesting(db);

      tempDir = await Directory.systemTemp.createTemp('build113_test_');
      final dm = DownloadManager.instance;
      dm.resetReadyForTesting();
      dm.clearBatchesForTesting();
      dm.transfersDirForTesting = () async => Directory('${tempDir.path}/transfers');
      dm.settingsLoaderForTesting = () async => AppSettings();
      dm.downloaderStartForTesting = () async {};
      dm.clockForTesting = null;
      dm.transferEventsResubBase = const Duration(seconds: 1);
    });

    tearDown(() async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(const MethodChannel('gal'), null);
      final dm = DownloadManager.instance;
      dm.transferClientForTesting = null;
      dm.transfersDirForTesting = null;
      dm.settingsLoaderForTesting = null;
      dm.downloaderStartForTesting = null;
      dm.clockForTesting = null;
      dm.transferEventsResubBase = const Duration(seconds: 1);
      dm.resetReadyForTesting();
      dm.clearBatchesForTesting();
      HistoryDb.resetInstanceForTesting();
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    test('queued -> uploading -> done events reach Dart (new job after scheduler restart)',
        () async {
      final dm = DownloadManager.instance;
      final client = _ConfigurableTransferClient();
      dm.transferClientForTesting = client;

      final (batch, jobA) = _buildTransferBatch();
      dm.setBatchForTesting(batch);
      dm.subscribeTransferEventsForTesting();
      expect(dm.transferEventsAlive, isTrue);

      client.controller.add(
        const TransferStateChangeEvent(
          jobId: 'xfer_b113-0',
          from: '',
          to: 'queued',
          retryCount: 0,
        ),
      );
      await pumpEventQueue();
      expect(jobA.state, JobState.queued);

      client.controller.add(
        const TransferStateChangeEvent(
          jobId: 'xfer_b113-0',
          from: 'queued',
          to: 'running',
          retryCount: 0,
        ),
      );
      await pumpEventQueue();
      expect(jobA.state, JobState.active);

      client.controller.add(
        const TransferProgressEvent(
          jobId: 'xfer_b113-0',
          bytesRead: 512,
          totalBytes: 1024,
        ),
      );
      await pumpEventQueue();
      expect(jobA.bytesRead, 512);
      expect(jobA.progress, closeTo(0.5, 1e-9));

      client.controller.add(
        const TransferCompletedEvent(
          jobId: 'xfer_b113-0',
          mediaId: 'media-113',
          title: 'a.jpg',
          fileSize: 1024,
          relativePath: 'EasySave/a.jpg',
          md5: 'md5-113',
        ),
      );
      await pumpEventQueue();
      expect(jobA.state, JobState.done);
      expect(jobA.saved, isTrue);
      expect(jobA.mediaId, 'media-113');
      expect(jobA.progress, 1.0);
      expect(dm.transferEventsAlive, isTrue);

      client.dispose();
    });

    test('stream error re-subscribes and backfills the job from the snapshot', () async {
      final dm = DownloadManager.instance;
      final client = _ConfigurableTransferClient();
      dm.transferClientForTesting = client;
      dm.transferEventsResubBase = const Duration(milliseconds: 300);

      final (batch, jobA) = _buildTransferBatch();
      jobA
        ..state = JobState.active
        ..transferState = 'running';
      dm.setBatchForTesting(batch);
      dm.subscribeTransferEventsForTesting();
      DevLog.resetRecentForTesting();

      // Native finished while the bridge was down.
      client.snapshots = [
        const TransferJobSnapshot(
          jobId: 'xfer_b113-0',
          direction: 'download',
          category: 'image',
          state: 'done',
          retryCount: 0,
          createdAt: 0,
          updatedAt: 0,
          bytesRead: 1024,
          totalBytes: 1024,
          mediaId: 'media-backfill',
          title: 'a.jpg',
          relativePath: 'EasySave/a.jpg',
          md5: 'md5-backfill',
          fileSize: 1024,
        ),
      ];

      client.controller.addError(StateError('bridge down'));
      await pumpEventQueue();

      expect(dm.transferEventsAlive, isFalse);
      expect(
        DevLog.recentLines(200).any(
          (l) => l.contains('[XFER] event_bridge state=lost attempt=1 cause=error'),
        ),
        isTrue,
        reason: 'the lost transition must never be silent',
      );

      await waitFor(
        () => dm.transferEventsAlive && jobA.mediaId == 'media-backfill',
        description: 'the job is filled in from the snapshot',
      );

      expect(dm.transferEventsAlive, isTrue);
      expect(
        DevLog.recentLines(200)
            .any((l) => l.contains('[XFER] event_bridge state=resubscribed attempt=1')),
        isTrue,
      );
      expect(client.snapshotCalls, greaterThanOrEqualTo(1));
      expect(jobA.state, JobState.done);
      expect(jobA.mediaId, 'media-backfill');
      expect(jobA.saved, isTrue);

      client.dispose();
    });

    test('foreground resume rebuilds a dead transfer subscription', () async {
      final dm = DownloadManager.instance;
      final client = _ConfigurableTransferClient();
      dm.transferClientForTesting = client;
      dm.transferEventsResubBase = const Duration(seconds: 30);

      final (batch, jobA) = _buildTransferBatch();
      jobA
        ..state = JobState.active
        ..transferState = 'running';
      dm.setBatchForTesting(batch);
      dm.subscribeTransferEventsForTesting();

      client.snapshots = [
        const TransferJobSnapshot(
          jobId: 'xfer_b113-0',
          direction: 'download',
          category: 'image',
          state: 'done',
          retryCount: 0,
          createdAt: 0,
          updatedAt: 0,
          bytesRead: 1024,
          totalBytes: 1024,
          mediaId: 'media-resume',
          title: 'a.jpg',
          relativePath: 'EasySave/a.jpg',
          md5: 'md5-resume',
          fileSize: 1024,
        ),
      ];

      client.controller.addError(StateError('died while backgrounded'));
      await pumpEventQueue();
      expect(dm.transferEventsAlive, isFalse);

      dm.ensureTransferEventsSubscribed();
      await pumpEventQueue();

      expect(dm.transferEventsAlive, isTrue);
      expect(jobA.state, JobState.done);
      expect(jobA.mediaId, 'media-resume');

      client.dispose();
    });
  });
}
