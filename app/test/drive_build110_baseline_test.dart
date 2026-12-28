import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:easysave/core/dev_log.dart';
import 'package:easysave/services/drive_backup_state.dart';
import 'package:easysave/services/drive_upload_service.dart';
import 'package:easysave/services/history_db.dart';

import 'support/pump_until_ui.dart';

HistoryRecord _makeRecord({String platform = 'xhs', String postId = 'p1'}) {
  return HistoryRecord(
    id: 1,
    platform: platform,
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

DriveUploadJobStatus _job({
  required String assetId,
  String postId = 'p1',
  int itemIndex = 1,
  String role = 'main',
  DriveBackupState state = DriveBackupState.done,
  String? driveFileId,
  bool queueHidden = false,
  String kind = 'media',
  String? reason,
}) {
  return DriveUploadJobStatus(
    assetId: assetId,
    mediaId: '101',
    platform: 'xhs',
    postId: postId,
    itemIndex: itemIndex,
    role: role,
    fileName: 'a.jpg',
    mimeType: 'image/jpeg',
    downloadedAt: 1700000000000,
    expectedSize: 1024,
    uploadedBytes: 1024,
    state: state,
    reason: reason,
    driveFileId: driveFileId,
    queueHidden: queueHidden,
    kind: kind,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('build 110: an adopted Drive-only record restores the badge', () async {
    // build 106 "清除已完成" deleted the done rows locally; the baseline adopted
    // them back from Drive (queue_hidden=1, reason=adopted) and nothing was
    // re-uploaded.
    final coord = DriveBackupCoordinator.forTest(
      eventStream: const Stream.empty(),
      snapshotLoader: () async => [
        _job(
          assetId: 'xhs:p1#1:main',
          state: DriveBackupState.done,
          driveFileId: 'drv_1',
          queueHidden: true,
          reason: 'adopted',
        ),
      ],
      queueStatusLoader: () async => DriveQueueStatus(pausedReason: null, wifiOnly: true),
    );
    await coord.ensureInitialized();

    final record = _makeRecord();
    expect(coord.statusForRecord(record), DriveBackupState.done);
    expect(coord.hasAnyDriveBackup(record), isTrue);
    // A hidden record is not a queue page task any more.
    expect(coord.queueSummaryNotifier.value.activeCount, 0);
    coord.dispose();
  });

  test('build 110: the posts JSON task never decides a post badge', () async {
    final coord = DriveBackupCoordinator.forTest(
      eventStream: const Stream.empty(),
      snapshotLoader: () async => [
        _job(
          assetId: 'xhs:p1#1:main',
          state: DriveBackupState.failed,
          driveFileId: null,
        ),
        _job(
          assetId: 'post:xhs:p1',
          itemIndex: 0,
          role: 'post',
          kind: 'post',
          state: DriveBackupState.done,
          driveFileId: 'drv_post',
        ),
      ],
      queueStatusLoader: () async => DriveQueueStatus(pausedReason: null, wifiOnly: true),
    );
    await coord.ensureInitialized();

    expect(coord.statusForRecord(_makeRecord()), DriveBackupState.failed);
    coord.dispose();
  });

  test('build 110: badge_event log carries both native and Dart timestamps', () async {
    DevLog.resetRecentForTesting();
    final controller = StreamController<DriveUploadEvent>.broadcast();
    final coord = DriveBackupCoordinator.forTest(
      eventStream: controller.stream,
      snapshotLoader: () async => [
        _job(assetId: 'xhs:p1#1:main', state: DriveBackupState.queued, driveFileId: null),
      ],
      queueStatusLoader: () async => DriveQueueStatus(pausedReason: null, wifiOnly: true),
    );
    await coord.ensureInitialized();
    // main() subscribes before the first snapshot: a failing snapshot must not
    // leave the coordinator without a subscription.
    expect(coord.isInitialized, isTrue);
    // A mounted history card listens to its post's aggregated state.
    final cardListenable = coord.postStateListenable('xhs', 'p1');
    expect(cardListenable.value, DriveBackupState.queued);

    controller.add(
      DriveUploadEvent(
        type: 'job_state',
        assetId: 'xhs:p1#1:main',
        state: DriveBackupState.done,
        uploadedBytes: 1024,
        totalBytes: 1024,
        driveFileId: 'drv_1',
        nativeMs: 1700000000123,
      ),
    );
    await waitFor(
      () => DevLog.recentLines(80).any(
        (l) => l.contains('[DRIVE] badge_card post='),
      ),
      description: 'the card has followed the event',
    );

    expect(coord.statusForRecord(_makeRecord()), DriveBackupState.done);
    final line = DevLog.recentLines(80).firstWhere(
      (l) => l.contains('[DRIVE] badge_event '),
      orElse: () => '',
    );
    expect(line, contains('asset='));
    expect(line, contains('state=done'));
    expect(line, contains('native_ms=1700000000123'));
    expect(line, contains('dart_recv_ms='));
    // The card-side probe follows the same state change.
    expect(
      DevLog.recentLines(80).any((l) => l.contains('[DRIVE] badge_card post=')),
      isTrue,
    );
    await controller.close();
    coord.dispose();
  });

  test('build 110: upsertPostJsonFor asks the native queue instead of writing JSON',
      () async {
    const channel = MethodChannel('easysave/drive');
    final calls = <MethodCall>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return <Object?, Object?>{'queued': true};
    });
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });

    final coord = DriveBackupCoordinator.forTest(
      eventStream: const Stream.empty(),
      snapshotLoader: () async => <DriveUploadJobStatus>[],
      queueStatusLoader: () async => DriveQueueStatus(pausedReason: null, wifiOnly: true),
    );
    await coord.ensureInitialized();

    await coord.upsertPostJsonFor('XHS', 'p1');

    expect(calls, hasLength(1));
    expect(calls.single.method, 'enqueuePostJson');
    final args = calls.single.arguments as Map<Object?, Object?>;
    expect(args['platform'], 'xhs'); // canonical
    expect(args['postId'], 'p1');
    expect(args['reason'], 'content_changed');
    coord.dispose();
  });

  test('build 111 fix 4: markLocalDeleted sends assetIds and parses marked', () async {
    const channel = MethodChannel('easysave/drive');
    final calls = <MethodCall>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return <Object?, Object?>{'marked': 2};
    });
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });

    final marked = await DriveUploadService.markLocalDeleted([
      'xhs:p1#1:main',
      'xhs:p1#2:main',
    ]);

    expect(marked, 2);
    expect(calls, hasLength(1));
    expect(calls.single.method, 'markLocalDeleted');
    final args = calls.single.arguments as Map<Object?, Object?>;
    expect(args['assetIds'], ['xhs:p1#1:main', 'xhs:p1#2:main']);
  });

  test('build 111 fix 4: markLocalDeleted with no ids never calls the channel',
      () async {
    const channel = MethodChannel('easysave/drive');
    final calls = <MethodCall>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return <Object?, Object?>{'marked': 0};
    });
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });

    expect(await DriveUploadService.markLocalDeleted(const []), 0);
    expect(calls, isEmpty);
  });
}
