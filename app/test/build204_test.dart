import 'dart:async';

import 'package:easysave/services/drive_backup_state.dart';
import 'package:easysave/services/drive_upload_service.dart';
import 'package:flutter_test/flutter_test.dart';

DriveUploadJobStatus _job(
  String assetId,
  DriveBackupState state, {
  String kind = 'media',
}) => DriveUploadJobStatus(
  assetId: assetId,
  mediaId: kind == 'media' ? '101' : '',
  platform: 'xhs',
  postId: 'p1',
  itemIndex: 1,
  role: kind == 'media' ? 'main' : 'post',
  fileName: 'a',
  mimeType: 'image/jpeg',
  downloadedAt: 1700000000000,
  expectedSize: 100,
  uploadedBytes: 0,
  state: state,
  kind: kind,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const media = 'xhs:p1#1:main';
  const post = 'post:xhs:p1';

  Future<(DriveBackupCoordinator, StreamController<DriveUploadEvent>)> open(
    List<DriveUploadJobStatus> jobs,
  ) async {
    final events = StreamController<DriveUploadEvent>(sync: true);
    final coordinator = DriveBackupCoordinator.forTest(
      eventStream: events.stream,
      snapshotLoader: () async => jobs,
      queueStatusLoader: () async =>
          DriveQueueStatus(pausedReason: null, wifiOnly: true),
    );
    addTearDown(() async {
      coordinator.dispose();
      await events.close();
    });
    await coordinator.ensureInitialized();
    return (coordinator, events);
  }

  test('only files count on the upload button', () async {
    final (coordinator, _) = await open([
      _job(media, DriveBackupState.uploading),
      _job(post, DriveBackupState.queued, kind: 'post'),
      _job('delete:$media', DriveBackupState.queued, kind: 'delete'),
    ]);
    final summary = coordinator.queueSummaryNotifier.value;
    expect(summary.activeCount, 1);
    expect(summary.totalCount, 1);
    // The queue page still lists them all.
    expect(coordinator.allJobs, hasLength(3));
  });

  test('a post file that is written again never shows a count', () async {
    final (coordinator, events) = await open([
      _job(media, DriveBackupState.done),
      _job(post, DriveBackupState.done, kind: 'post'),
    ]);
    final counts = <int>[];
    coordinator.queueSummaryNotifier.addListener(
      () => counts.add(coordinator.queueSummaryNotifier.value.activeCount),
    );
    for (final state in [
      DriveBackupState.queued,
      DriveBackupState.uploading,
      DriveBackupState.done,
    ]) {
      // The native side sends no kind for these.
      events.add(
        DriveUploadEvent(
          type: 'job_state',
          assetId: post,
          state: state,
          uploadedBytes: 0,
          totalBytes: 0,
        ),
      );
      expect(
        coordinator.allJobs.firstWhere((job) => job.isPostJson).state,
        state,
      );
    }
    expect(counts.where((count) => count != 0), isEmpty);
  });

  test('a post file that failed is still marked', () async {
    final (coordinator, _) = await open([
      _job(post, DriveBackupState.failed, kind: 'post'),
    ]);
    final summary = coordinator.queueSummaryNotifier.value;
    expect(summary.failedCount, 1);
    expect(summary.activeCount, 0);
  });
}
