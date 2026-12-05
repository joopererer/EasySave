import 'dart:async';

import 'package:flutter_test/flutter_test.dart';

import 'package:easysave/core/dev_log.dart';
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
    // build 112: `none` means "no task record for this file yet" and never
    // votes — it must not drag an otherwise-done post back to none.
    expect(
      DriveBackupCoordinator.aggregateStates([
        DriveBackupState.done,
        DriveBackupState.none,
      ]),
      DriveBackupState.done,
    );
    // A post with no task at all is still none.
    expect(
      DriveBackupCoordinator.aggregateStates([DriveBackupState.none]),
      DriveBackupState.none,
    );
    // none never vetoes an in-flight state.
    expect(
      DriveBackupCoordinator.aggregateStates([
        DriveBackupState.none,
        DriveBackupState.queued,
        DriveBackupState.none,
      ]),
      DriveBackupState.queued,
    );
    expect(
      DriveBackupCoordinator.aggregateStates([
        DriveBackupState.none,
        DriveBackupState.failed,
      ]),
      DriveBackupState.failed,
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

  test('statusForRecord matches only the canonical badge key (legacy alias does not match)', () async {
    final coord = DriveBackupCoordinator.forTest(
      eventStream: const Stream.empty(),
      snapshotLoader: () async => [
        // Canonical key (lowercase platform) -> matches.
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
        // Legacy alias: uppercase platform is NOT re-matched (canonical exact match only).
        DriveUploadJobStatus(
          assetId: 'XHS:p2#2:main',
          mediaId: '102',
          platform: 'XHS',
          postId: 'p2',
          itemIndex: 2,
          role: 'main',
          fileName: 'b.jpg',
          mimeType: 'image/jpeg',
          downloadedAt: 1700000000000,
          expectedSize: 2048,
          uploadedBytes: 2048,
          state: DriveBackupState.done,
        ),
      ],
      queueStatusLoader: () async => DriveQueueStatus(pausedReason: null, wifiOnly: true),
    );
    await coord.ensureInitialized();

    final rec1 = _makeRecord(postId: 'p1');
    expect(rec1.platform, 'xhs');
    expect(coord.statusForRecord(rec1), DriveBackupState.done);

    final rec2 = _makeRecord(postId: 'p2');
    // History key is xhs:p2#2:main; db key is XHS:p2#2:main -> no canonical match -> unbacked.
    expect(coord.statusForRecord(rec2), DriveBackupState.none);
    coord.dispose();
  });

  test('adjacent unbacked file is not mistaken for backed up (itemIndex +/- match removed)', () async {
    // Files 1 and 3 backed up, file 2 not backed up: file 2's badge must not
    // show backed up. Previously the +/- 1 itemIndex fallback would match file
    // 1's job and wrongly mark file 2 as backed up.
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
        DriveUploadJobStatus(
          assetId: 'xhs:p1#3:main',
          mediaId: '103',
          platform: 'xhs',
          postId: 'p1',
          itemIndex: 3,
          role: 'main',
          fileName: 'c.jpg',
          mimeType: 'image/jpeg',
          downloadedAt: 1700000000000,
          expectedSize: 2048,
          uploadedBytes: 2048,
          state: DriveBackupState.done,
        ),
      ],
      queueStatusLoader: () async => DriveQueueStatus(pausedReason: null, wifiOnly: true),
    );
    await coord.ensureInitialized();

    // File 2 (the only file in this record) is not backed up. Files 1 and 3
    // of the same post are backed up. The old +/-1 itemIndex fallback would
    // have matched file 1's or file 3's job and wrongly shown this as backed
    // up; canonical-only matching must report it as not backed up.
    final onlySecond = _makeRecord(
      postId: 'p1',
      files: [
        HistoryFile(
          filename: 'b.jpg',
          savedAt: 1700000001000,
          mediaId: '102',
          status: FileStatus.found,
          itemIndex: 2,
          isImage: true,
          size: 2048,
        ),
      ],
    );
    expect(coord.statusForRecord(onlySecond), DriveBackupState.none);

    // Sanity: the backed-up neighbours still resolve as done on their own.
    final onlyFirst = _makeRecord(
      postId: 'p1',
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
    expect(coord.statusForRecord(onlyFirst), DriveBackupState.done);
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

  test('Drive restore missing event invalidates the displayed cloud copy', () async {
    final controller = StreamController<DriveUploadEvent>.broadcast();
    final coord = DriveBackupCoordinator.forTest(
      eventStream: controller.stream,
      snapshotLoader: () async => [],
      queueStatusLoader: () async =>
          DriveQueueStatus(pausedReason: null, wifiOnly: true),
    );
    addTearDown(() async {
      coord.dispose();
      await controller.close();
    });
    await coord.ensureInitialized();
    final file = HistoryFile(
      filename: 'original.jpg',
      savedAt: 1,
      itemIndex: 1,
      status: FileStatus.deleted,
      driveFileId: 'stale-drive-id',
    );
    final record = HistoryRecord(
      platform: 'xhs', postId: 'p1', postUrl: '', fileCount: 0,
      createdAt: DateTime(2026), files: [file],
    );
    const assetId = 'xhs:p1#1:main';
    const cached = {assetId: 'stale-drive-id'};
    expect(coord.cloudFileId(record, file, remoteMedia: cached), cached[assetId]);
    var changed = false;
    coord.addListener(() => changed = true);
    controller.add(DriveUploadEvent(
      type: 'job_state',
      assetId: assetId,
      state: DriveBackupState.cloudMissing,
      uploadedBytes: 0,
      totalBytes: 0,
      driveFileId: cached[assetId],
    ));
    await Future<void>.delayed(Duration.zero);
    expect(changed, isTrue);
    expect(coord.isCloudMissingForAsset(assetId), isTrue);
    expect(coord.cloudFileId(record, file, remoteMedia: cached), isNull);
    expect(coord.statusForFile(record, file), DriveBackupState.cloudMissing);
    final cloudOnly = HistoryRecord(
      platform: 'xhs', postId: 'p1', postUrl: '', fileCount: 0,
      createdAt: DateTime(2026),
      files: [file.copyWith(status: FileStatus.cloudOnly)],
    );
    expect(coord.statusForRecord(cloudOnly), DriveBackupState.cloudMissing);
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

  test('badge_rebuild is logged only when the card state actually changes', () {
    DevLog.resetRecentForTesting();
    final coord = DriveBackupCoordinator.forTest(
      eventStream: const Stream.empty(),
      snapshotLoader: () async => const [],
      queueStatusLoader: () async => DriveQueueStatus(pausedReason: null, wifiOnly: true),
    );

    int badgeRebuildLines() => DevLog.recentLines(4096)
        .where((l) => l.contains('badge_rebuild'))
        .length;

    // Rebuild with the same state (scroll, unrelated setState): one line for
    // the first appearance, none afterwards.
    coord.noteCardBuild('xhs', 'p1', DriveBackupState.none);
    coord.noteCardBuild('xhs', 'p1', DriveBackupState.none);
    coord.noteCardBuild('xhs', 'p1', DriveBackupState.none);
    expect(badgeRebuildLines(), 1);

    // State change -> one more line.
    coord.noteCardBuild('xhs', 'p1', DriveBackupState.queued);
    expect(badgeRebuildLines(), 2);

    // Same state again -> nothing new.
    coord.noteCardBuild('xhs', 'p1', DriveBackupState.queued);
    expect(badgeRebuildLines(), 2);

    coord.dispose();
    DevLog.resetRecentForTesting();
  });

  test('card created before the job is enqueued updates its badge on each event (no refresh needed)', () async {
    // The build 110 field failure: the bubble engine enqueues a download
    // while the history page is open. The card's listenable was created while
    // the coordinator had no job for the post (snapshot returned nothing), so
    // the job_state event hits the "unknown asset" path. The badge must still
    // update — synchronously from the event, without waiting for refresh().
    var snapshotCalls = 0;
    final controller = StreamController<DriveUploadEvent>.broadcast();
    final coord = DriveBackupCoordinator.forTest(
      eventStream: controller.stream,
      snapshotLoader: () async {
        snapshotCalls++;
        return const <DriveUploadJobStatus>[];
      },
      queueStatusLoader: () async => DriveQueueStatus(pausedReason: null, wifiOnly: true),
    );
    await coord.ensureInitialized();

    // Card for the post is built first; badge starts at none.
    final p1Listenable = coord.postStateListenable('xhs', 'p1');
    expect(p1Listenable.value, DriveBackupState.none);
    // A second, unrelated post: its listenable must never fire.
    final p2Listenable = coord.postStateListenable('xhs', 'p2');
    var p1Notifications = 0;
    var p2Notifications = 0;
    p1Listenable.addListener(() => p1Notifications++);
    p2Listenable.addListener(() => p2Notifications++);

    void emit(String type, DriveBackupState state) {
      controller.add(
        DriveUploadEvent(
          type: type,
          assetId: 'xhs:p1#1:main',
          state: state,
          uploadedBytes: 0,
          totalBytes: 1024,
        ),
      );
    }

    // Enqueue happens (unknown asset path) -> queued, no snapshot round-trip.
    emit('job_state', DriveBackupState.queued);
    await Future<void>.delayed(Duration.zero);
    expect(p1Listenable.value, DriveBackupState.queued);
    expect(p1Notifications, 1);
    expect(p2Notifications, 0);
    expect(snapshotCalls, 1); // only the initial one

    // Upload progresses -> uploading.
    emit('job_state', DriveBackupState.uploading);
    await Future<void>.delayed(Duration.zero);
    expect(p1Listenable.value, DriveBackupState.uploading);
    expect(p1Notifications, 2);

    // Upload finishes -> done.
    emit('job_state', DriveBackupState.done);
    await Future<void>.delayed(Duration.zero);
    expect(p1Listenable.value, DriveBackupState.done);
    expect(p1Notifications, 3);

    // The unrelated post was never touched.
    expect(p2Listenable.value, DriveBackupState.none);
    expect(p2Notifications, 0);
    expect(snapshotCalls, 1);

    await controller.close();
    coord.dispose();
  });

  test('badge replay (build112 device log): field-order events drive the badge queued -> uploading -> done', () async {
    // Replay of the two posts from the build 112 field report: a bubble
    // download auto-backed up while the history page was open. The
    // `badge_event` lines (queued/uploading) reached Dart within ~40ms, yet
    // the card badge went straight from none to done. Events below are
    // replayed in field order for two posts of two files each; a mid-replay
    // `snapshot_changed` refresh injects task records whose state has not
    // been reported yet (the "部分文件尚无任务记录" case). The badge must walk
    // queued -> uploading -> done and never fall back to none.
    final controller = StreamController<DriveUploadEvent>.broadcast();
    final store = <DriveUploadJobStatus>[];
    final coord = DriveBackupCoordinator.forTest(
      eventStream: controller.stream,
      snapshotLoader: () async => List.of(store),
      queueStatusLoader: () async => DriveQueueStatus(pausedReason: null, wifiOnly: true),
    );
    await coord.ensureInitialized();

    // Cards are bound before any job exists.
    final badgeA = coord.postStateListenable('xhs', 'postA');
    final badgeB = coord.postStateListenable('xhs', 'postB');
    expect(badgeA.value, DriveBackupState.none);
    expect(badgeB.value, DriveBackupState.none);
    final seqA = <DriveBackupState>[];
    final seqB = <DriveBackupState>[];
    badgeA.addListener(() => seqA.add(badgeA.value));
    badgeB.addListener(() => seqB.add(badgeB.value));

    DriveUploadJobStatus job(String postId, int index, DriveBackupState state) =>
        DriveUploadJobStatus(
          assetId: 'xhs:$postId#$index:main',
          mediaId: 'm$index',
          platform: 'xhs',
          postId: postId,
          itemIndex: index,
          role: 'main',
          fileName: 'f$index.jpg',
          mimeType: 'image/jpeg',
          downloadedAt: 1700000000000,
          expectedSize: 1024,
          uploadedBytes: 0,
          state: state,
        );

    void emit(String type, String assetId, DriveBackupState state, {String kind = 'media'}) {
      controller.add(
        DriveUploadEvent(
          type: type,
          assetId: assetId,
          state: state,
          uploadedBytes: 0,
          totalBytes: 1024,
          kind: kind,
        ),
      );
    }

    Future<void> settle() => Future<void>.delayed(Duration.zero);

    // 1. Bubble enqueue: every file reports queued before any upload starts.
    emit('job_state', 'xhs:postA#1:main', DriveBackupState.queued);
    emit('job_state', 'xhs:postA#2:main', DriveBackupState.queued);
    emit('job_state', 'xhs:postB#1:main', DriveBackupState.queued);
    emit('job_state', 'xhs:postB#2:main', DriveBackupState.queued);
    await settle();
    expect(badgeA.value, DriveBackupState.queued);
    expect(badgeB.value, DriveBackupState.queued);

    // 2. Native reconcile broadcasts snapshot_changed. The refreshed store
    //    carries the #1 records as queued, but the #2 records have no state
    //    yet (none). none must not veto the in-flight badge.
    store
      ..clear()
      ..addAll([
        job('postA', 1, DriveBackupState.queued),
        job('postA', 2, DriveBackupState.none),
        job('postB', 1, DriveBackupState.queued),
        job('postB', 2, DriveBackupState.none),
      ]);
    emit('snapshot_changed', '', DriveBackupState.none);
    await settle();
    expect(badgeA.value, DriveBackupState.queued);
    expect(badgeB.value, DriveBackupState.queued);

    // 3. Uploads run concurrently (the ~40ms event burst in the device log);
    //    job_progress ticks in between must not touch the badge.
    emit('job_state', 'xhs:postA#1:main', DriveBackupState.uploading);
    emit('job_state', 'xhs:postA#2:main', DriveBackupState.uploading);
    emit('job_progress', 'xhs:postA#1:main', DriveBackupState.uploading);
    emit('job_state', 'xhs:postB#1:main', DriveBackupState.uploading);
    emit('job_state', 'xhs:postB#2:main', DriveBackupState.uploading);
    emit('job_progress', 'xhs:postB#2:main', DriveBackupState.uploading);
    await settle();
    expect(badgeA.value, DriveBackupState.uploading);
    expect(badgeB.value, DriveBackupState.uploading);

    // 4. All files finish; the posts JSON tasks ride along as kind=post.
    emit('job_state', 'xhs:postA#1:main', DriveBackupState.done);
    emit('job_state', 'xhs:postA#2:main', DriveBackupState.done);
    emit('job_state', 'xhs:postB#1:main', DriveBackupState.done);
    emit('job_state', 'xhs:postB#2:main', DriveBackupState.done);
    await settle();
    expect(badgeA.value, DriveBackupState.done);
    expect(badgeB.value, DriveBackupState.done);

    // 5. Final store refresh (queue_cleared) with everything done must keep
    //    the badge at done — no late flip back to none.
    store
      ..clear()
      ..addAll([
        job('postA', 1, DriveBackupState.done),
        job('postA', 2, DriveBackupState.done),
        job('postB', 1, DriveBackupState.done),
        job('postB', 2, DriveBackupState.done),
      ]);
    emit('job_state', 'post:xhs:postA', DriveBackupState.done, kind: 'post');
    emit('queue_cleared', '', DriveBackupState.none);
    await settle();
    expect(badgeA.value, DriveBackupState.done);
    expect(badgeB.value, DriveBackupState.done);

    // The exact badge walk the device log should have shown.
    expect(seqA, [
      DriveBackupState.queued,
      DriveBackupState.uploading,
      DriveBackupState.done,
    ]);
    expect(seqB, [
      DriveBackupState.queued,
      DriveBackupState.uploading,
      DriveBackupState.done,
    ]);

    await controller.close();
    coord.dispose();
  });

  test(
    'badge replay (build121): 4 files queued -> uploading -> verifying -> done with interleaved catalog_sync_progress',
    () async {
      DevLog.resetRecentForTesting();
      final controller = StreamController<DriveUploadEvent>.broadcast();
      final coord = DriveBackupCoordinator.forTest(
        eventStream: controller.stream,
        snapshotLoader: () async => const <DriveUploadJobStatus>[],
        queueStatusLoader: () async =>
            DriveQueueStatus(pausedReason: null, wifiOnly: true),
      );
      await coord.ensureInitialized();

      final badge = coord.postStateListenable('xhs', 'p27257280');
      expect(badge.value, DriveBackupState.none);
      final transitions = <DriveBackupState>[];
      badge.addListener(() => transitions.add(badge.value));

      void emitMedia(int index, DriveBackupState state) {
        controller.add(
          DriveUploadEvent(
            type: 'job_state',
            assetId: 'xhs:p27257280#$index:main',
            state: state,
            uploadedBytes: state == DriveBackupState.done ? 1024 : 0,
            totalBytes: 1024,
          ),
        );
      }

      void emitCatalogSync(String stage, int completed, int total) {
        controller.add(
          DriveUploadEvent(
            type: 'catalog_sync_progress',
            assetId: '',
            state: DriveBackupState.done,
            uploadedBytes: completed,
            totalBytes: total,
            reason: stage,
            kind: 'catalog',
          ),
        );
      }

      Future<void> settle() => Future<void>.delayed(Duration.zero);

      // 4 files queued + interleaved catalog_sync_progress
      emitCatalogSync('listing', 0, 0);
      for (var i = 1; i <= 4; i++) {
        emitMedia(i, DriveBackupState.queued);
      }
      emitCatalogSync('fetching_json', 1, 2);
      await settle();
      expect(badge.value, DriveBackupState.queued);

      // 4 files uploading -> verifying -> done sequentially
      for (var i = 1; i <= 4; i++) {
        emitMedia(i, DriveBackupState.uploading);
        await settle();
        expect(badge.value, DriveBackupState.uploading);

        emitCatalogSync('fetching_json', 2, 2);
        emitMedia(i, DriveBackupState.verifying);
        await settle();
        expect(badge.value, DriveBackupState.verifying);

        emitMedia(i, DriveBackupState.done);
        await settle();
        expect(
          badge.value,
          i < 4 ? DriveBackupState.queued : DriveBackupState.done,
        );
      }

      emitCatalogSync('comparing_local', 0, 0);
      await settle();
      expect(badge.value, DriveBackupState.done);

      // Verify badge walked queued -> uploading -> verifying -> done and never
      // regressed to none.
      expect(transitions.contains(DriveBackupState.none), isFalse);
      expect(transitions.first, DriveBackupState.queued);
      expect(transitions.contains(DriveBackupState.uploading), isTrue);
      expect(transitions.contains(DriveBackupState.verifying), isTrue);
      expect(transitions.last, DriveBackupState.done);

      final traceLines = DevLog.recentLines(200)
          .where((l) => l.contains('[DRIVE] badge_trace '))
          .toList();
      expect(traceLines.any((l) => l.contains('step=recv')), isTrue);
      expect(traceLines.any((l) => l.contains('step=mapped')), isTrue);
      expect(traceLines.any((l) => l.contains('step=computed')), isTrue);
      expect(traceLines.any((l) => l.contains('step=notified') && l.contains('changed=y')), isTrue);

      await controller.close();
      coord.dispose();
      DevLog.resetRecentForTesting();
    },
  );
}

