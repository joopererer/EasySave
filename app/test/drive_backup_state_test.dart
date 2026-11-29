import 'dart:async';

import 'package:flutter_test/flutter_test.dart';

import 'package:easysave/services/download_manager.dart';
import 'package:easysave/services/drive_backup_state.dart';
import 'package:easysave/services/drive_prototype_service.dart';
import 'package:easysave/services/drive_upload_service.dart';
import 'package:easysave/services/history_db.dart';
import 'package:easysave/services/settings.dart';

HistoryRecord _makeRecord({
  String platform = 'xhs',
  String postId = 'p1',
  List<HistoryFile>? files,
}) {
  return HistoryRecord(
    id: 1,
    platform: platform,
    postId: postId,
    postUrl: 'https://example.com/$postId',
    fileCount: files?.length ?? 1,
    createdAt: DateTime.fromMillisecondsSinceEpoch(1700000000000),
    files: files ??
        [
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

void main() {
  test('aggregateStates follows worst-case priority order', () {
    expect(DriveBackupCoordinator.aggregateStates([]), DriveBackupState.none);
    expect(
      DriveBackupCoordinator.aggregateStates([
        DriveBackupState.done,
        DriveBackupState.failed,
        DriveBackupState.uploading,
      ]),
      DriveBackupState.failed,
    );
    expect(
      DriveBackupCoordinator.aggregateStates([
        DriveBackupState.done,
        DriveBackupState.uploading,
        DriveBackupState.queued,
      ]),
      DriveBackupState.uploading,
    );
    expect(
      DriveBackupCoordinator.aggregateStates([
        DriveBackupState.done,
        DriveBackupState.waitingWifi,
      ]),
      DriveBackupState.waitingWifi,
    );
    expect(
      DriveBackupCoordinator.aggregateStates([
        DriveBackupState.done,
        DriveBackupState.skipped,
      ]),
      DriveBackupState.done,
    );
    expect(
      DriveBackupCoordinator.aggregateStates([
        DriveBackupState.done,
        DriveBackupState.none,
      ]),
      DriveBackupState.none,
    );
  });

  test('statusForRecord checks all uploadable files and xmp sidecars', () async {
    final controller = StreamController<DriveUploadEvent>.broadcast();
    var snapshot = [
      DriveUploadJobStatus(
        assetId: 'xhs:p1#1:main',
        mediaId: '101',
        platform: 'xhs',
        postId: 'p1',
        itemIndex: 1,
        role: 'main',
        fileName: 'a.jpg',
        mimeType: 'image/jpeg',
        downloadedAt: 1700000000000,
        expectedSize: 1024,
        uploadedBytes: 1024,
        state: DriveBackupState.done,
      ),
      DriveUploadJobStatus(
        assetId: 'xhs:p1#1:xmp',
        mediaId: '102',
        platform: 'xhs',
        postId: 'p1',
        itemIndex: 1,
        role: 'xmp',
        fileName: 'a.jpg.xmp',
        mimeType: 'application/rdf+xml',
        downloadedAt: 1700000000000,
        expectedSize: 256,
        uploadedBytes: 0,
        state: DriveBackupState.queued,
      ),
    ];

    final coord = DriveBackupCoordinator.forTest(
      eventStream: controller.stream,
      snapshotLoader: () async => snapshot,
      queueStatusLoader: () async => DriveQueueStatus(pausedReason: null, wifiOnly: true),
    );
    await coord.ensureInitialized();

    final rec = _makeRecord();
    expect(coord.statusForRecord(rec), DriveBackupState.queued);

    controller.add(
      DriveUploadEvent(
        type: 'done',
        assetId: 'xhs:p1#1:xmp',
        state: DriveBackupState.done,
        uploadedBytes: 256,
        totalBytes: 256,
      ),
    );
    await Future<void>.delayed(Duration.zero);
    expect(coord.statusForRecord(rec), DriveBackupState.done);

    await controller.close();
    coord.dispose();
  });

  test('computeUnbackedSummary excludes backed-up records', () async {
    final coord = DriveBackupCoordinator.forTest(
      eventStream: const Stream.empty(),
      snapshotLoader: () async => [
        DriveUploadJobStatus(
          assetId: 'xhs:p1#1:main',
          mediaId: '101',
          platform: 'xhs',
          postId: 'p1',
          itemIndex: 1,
          role: 'main',
          fileName: 'a.jpg',
          mimeType: 'image/jpeg',
          downloadedAt: 1700000000000,
          expectedSize: 1024,
          uploadedBytes: 1024,
          state: DriveBackupState.done,
        ),
      ],
      queueStatusLoader: () async => DriveQueueStatus(pausedReason: null, wifiOnly: true),
    );
    await coord.ensureInitialized();

    final r1 = _makeRecord(postId: 'p1');
    final r2 = _makeRecord(
      postId: 'p2',
      files: [
        HistoryFile(
          filename: 'b.mp4',
          savedAt: 1700000001000,
          mediaId: '201',
          status: FileStatus.found,
          itemIndex: 1,
          isImage: false,
          size: 4096,
        ),
      ],
    );
    final summary = coord.computeUnbackedSummary([r1, r2]);
    expect(summary.postCount, 1);
    expect(summary.totalBytes, 4096);
    expect(summary.records.single.postId, 'p2');
    coord.dispose();
  });

  test('badge ignores queue_hidden: hidden done job still counts as backed up', () async {
    final coord = DriveBackupCoordinator.forTest(
      eventStream: const Stream.empty(),
      snapshotLoader: () async => [
        DriveUploadJobStatus(
          assetId: 'xhs:p1#1:main',
          mediaId: '101',
          platform: 'xhs',
          postId: 'p1',
          itemIndex: 1,
          role: 'main',
          fileName: 'a.jpg',
          mimeType: 'image/jpeg',
          downloadedAt: 1700000000000,
          expectedSize: 1024,
          uploadedBytes: 1024,
          state: DriveBackupState.done,
          queueHidden: true,
        ),
      ],
      queueStatusLoader: () async => DriveQueueStatus(pausedReason: null, wifiOnly: true),
    );
    await coord.ensureInitialized();

    final rec = _makeRecord(postId: 'p1');
    // Hidden done jobs must still be treated as backed up.
    expect(coord.statusForRecord(rec), DriveBackupState.done);
    expect(coord.hasAnyDriveBackup(rec), isTrue);
    final summary = coord.computeUnbackedSummary([rec]);
    expect(summary.postCount, 0);
    expect(summary.totalBytes, 0);

    coord.dispose();
  });

  test('canonical badge key is unified (platform/spec parity)', () {
    expect(DriveBackupCoordinator.canonicalPlatform(' XHS '), 'xhs');
    expect(DriveBackupCoordinator.badgeKey('XHS', 'p1', 1, 'main'), 'xhs:p1#1:main');
    expect(DriveBackupCoordinator.badgeKey('instagram', 'ig1', 3, 'main'), 'instagram:ig1#3:main');
    expect(DriveBackupCoordinator.postKey('Instagram', 'ig1'), 'instagram:ig1');
    expect(DriveBackupCoordinator.allowedPlatforms, {'xhs', 'instagram', 'x', 'tiktok'});
  });

  test('statusForRecord re-matches a job stored under a legacy alias key (no re-upload)', () async {
    final coord = DriveBackupCoordinator.forTest(
      eventStream: const Stream.empty(),
      snapshotLoader: () async => [
        // Legacy key: uppercase platform (before unification).
        DriveUploadJobStatus(
          assetId: 'XHS:p1#1:main',
          mediaId: '101',
          platform: 'XHS',
          postId: 'p1',
          itemIndex: 1,
          role: 'main',
          fileName: 'a.jpg',
          mimeType: 'image/jpeg',
          downloadedAt: 1700000000000,
          expectedSize: 1024,
          uploadedBytes: 1024,
          state: DriveBackupState.done,
        ),
      ],
      queueStatusLoader: () async => DriveQueueStatus(pausedReason: null, wifiOnly: true),
    );
    await coord.ensureInitialized();

    final rec = _makeRecord(postId: 'p1');
    expect(rec.platform, 'xhs');
    // History key is xhs:p1#1:main, db key is XHS:p1#1:main -> re-matched.
    expect(coord.statusForRecord(rec), DriveBackupState.done);
    coord.dispose();
  });

  test('maybeAutoBackupRecord enqueues only when autoBackup is enabled and connected', () async {
    final rec = _makeRecord(postId: 'p_auto');
    final enqueued = <DriveUploadRequestItem>[];

    // Disabled -> 0
    final offCount = await maybeAutoBackupRecord(
      rec,
      loadSettings: () async => AppSettings()..driveAutoBackup = false,
      getAuthState: () async => DriveAuthState(
        signedIn: true,
        hasDriveScope: true,
        needsReauth: false,
      ),
      enqueueUpload: (items) async {
        enqueued.addAll(items);
        return items.length;
      },
    );
    expect(offCount, 0);
    expect(enqueued, isEmpty);

    // Enabled + connected -> enqueued
    final onCount = await maybeAutoBackupRecord(
      rec,
      loadSettings: () async => AppSettings()..driveAutoBackup = true,
      getAuthState: () async => DriveAuthState(
        signedIn: true,
        hasDriveScope: true,
        needsReauth: false,
      ),
      enqueueUpload: (items) async {
        enqueued.addAll(items);
        return items.length;
      },
    );
    expect(onCount, 1);
    expect(enqueued.single.assetId, 'xhs:p_auto#1:main');
  });

  test('job_progress does not trigger badge state notifications and cancelled maps to none', () async {
    final controller = StreamController<DriveUploadEvent>.broadcast();
    final coord = DriveBackupCoordinator.forTest(
      eventStream: controller.stream,
      snapshotLoader: () async => [
        DriveUploadJobStatus(
          assetId: 'xhs:p1#1:main',
          mediaId: '101',
          platform: 'xhs',
          postId: 'p1',
          itemIndex: 1,
          role: 'main',
          fileName: 'a.jpg',
          mimeType: 'image/jpeg',
          downloadedAt: 1700000000000,
          expectedSize: 1000,
          uploadedBytes: 0,
          state: DriveBackupState.uploading,
        ),
      ],
      queueStatusLoader: () async => DriveQueueStatus(pausedReason: null, wifiOnly: true),
    );
    await coord.ensureInitialized();

    var coordinatorNotifications = 0;
    var postBadgeNotifications = 0;
    coord.addListener(() => coordinatorNotifications++);
    final postListenable = coord.postStateListenable('xhs', 'p1');
    postListenable.addListener(() => postBadgeNotifications++);

    // Emit 10 progress ticks -> 0 badge/coordinator rebuilds
    for (var i = 1; i <= 10; i++) {
      controller.add(
        DriveUploadEvent(
          type: 'job_progress',
          assetId: 'xhs:p1#1:main',
          state: DriveBackupState.uploading,
          uploadedBytes: i * 100,
          totalBytes: 1000,
        ),
      );
    }
    await Future<void>.delayed(Duration.zero);
    expect(coordinatorNotifications, 0);
    expect(postBadgeNotifications, 0);

    // Emit cancelled -> badge updates once to none
    controller.add(
      DriveUploadEvent(
        type: 'job_state',
        assetId: 'xhs:p1#1:main',
        state: DriveBackupState.cancelled,
        uploadedBytes: 0,
        totalBytes: 1000,
      ),
    );
    await Future<void>.delayed(Duration.zero);
    expect(postBadgeNotifications, 1);
    expect(postListenable.value, DriveBackupState.none);

    await controller.close();
    coord.dispose();
  });
}

