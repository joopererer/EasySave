import 'dart:async';

import 'package:easysave/pages/upload_queue_page.dart';
import 'package:easysave/services/drive_upload_service.dart';
import 'package:easysave/widgets/drive_backup_badge.dart';
import 'package:easysave/widgets/shared.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

class _FakeUploadQueueGateway implements UploadQueueGateway {
  _FakeUploadQueueGateway({
    required this.jobs,
  });

  List<DriveUploadJobStatus> jobs;
  String? pausedReason;
  final StreamController<DriveUploadEvent> _controller =
      StreamController<DriveUploadEvent>.broadcast();

  int pauseCalls = 0;
  int cancelAllCalls = 0;
  int retryAllCalls = 0;
  int clearCompletedCalls = 0;
  int removeAllFailedCalls = 0;
  final List<String> cancelCalls = [];

  @override
  Future<List<DriveUploadJobStatus>> snapshot() async => jobs;

  @override
  Future<DriveQueueStatus> getQueueStatus() async =>
      DriveQueueStatus(pausedReason: pausedReason, wifiOnly: true);

  @override
  Stream<DriveUploadEvent> get progressEvents => _controller.stream;

  @override
  Future<void> pauseQueue(String reason) async {
    pauseCalls++;
    pausedReason = reason;
  }

  @override
  Future<void> resumeQueue() async {
    pausedReason = null;
  }

  @override
  Future<void> cancel(String assetId) async {
    cancelCalls.add(assetId);
    jobs = jobs.where((j) => j.assetId != assetId).toList();
  }

  @override
  Future<void> cancelAllQueued() async {
    cancelAllCalls++;
    jobs = jobs.where((j) => j.state.isTerminal).toList();
  }

  @override
  Future<void> retry(String assetId) async {}

  @override
  Future<int> retryAllFailed() async {
    retryAllCalls++;
    return 1;
  }

  @override
  Future<int> clearCompleted() async {
    clearCompletedCalls++;
    // New semantics: "清除已完成" only hides terminal jobs (queue_hidden=1),
    // it never removes the done record nor clears driveFileId/assetId.
    var hidden = 0;
    jobs = jobs.map((j) {
      if (j.state == DriveBackupState.done || j.state == DriveBackupState.skipped) {
        if (!j.queueHidden) hidden++;
        return DriveUploadJobStatus(
          assetId: j.assetId,
          mediaId: j.mediaId,
          platform: j.platform,
          postId: j.postId,
          itemIndex: j.itemIndex,
          role: j.role,
          fileName: j.fileName,
          mimeType: j.mimeType,
          downloadedAt: j.downloadedAt,
          expectedSize: j.expectedSize,
          uploadedBytes: j.uploadedBytes,
          state: j.state,
          reason: j.reason,
          driveFileId: j.driveFileId,
          queueHidden: true,
        );
      }
      return j;
    }).toList();
    return hidden;
  }

  @override
  Future<int> removeAllFailed() async {
    removeAllFailedCalls++;
    final count = jobs.where((j) => j.state == DriveBackupState.failed).length;
    jobs = jobs.where((j) => j.state != DriveBackupState.failed).toList();
    return count;
  }

  final List<String> rebackupCalls = [];

  @override
  Future<Map<String, dynamic>> rebackupMissing({required String platform, String? postId}) async {
    rebackupCalls.add('$platform:${postId ?? ''}');
    final missing = jobs.where((j) => j.state == DriveBackupState.cloudMissing).length;
    return {'enqueued': missing, 'targets': missing};
  }

  void dispose() => _controller.close();
}

DriveUploadJobStatus _job(
  String postId,
  int index,
  DriveBackupState state, {
  int downloadedAt = 1700000000000,
  bool queueHidden = false,
}) =>
    DriveUploadJobStatus(
      assetId: 'xhs:$postId#$index:main',
      mediaId: '${postId}_$index',
      platform: 'xhs',
      postId: postId,
      itemIndex: index,
      role: 'main',
      fileName: '${postId}_$index.jpg',
      mimeType: 'image/jpeg',
      downloadedAt: downloadedAt,
      expectedSize: 1000,
      uploadedBytes: state == DriveBackupState.done ? 1000 : 200,
      state: state,
      queueHidden: queueHidden,
    );

void main() {
  test('groupAndSortUploadJobs groups by post and sorts in-progress -> queued -> waiting -> failed -> completed', () {
    final jobs = [
      _job('p_done', 1, DriveBackupState.done),
      _job('p_fail', 1, DriveBackupState.failed),
      _job('p_wait', 1, DriveBackupState.waitingWifi),
      _job('p_queue', 1, DriveBackupState.queued),
      _job('p_up', 1, DriveBackupState.uploading),
      _job('p_up', 2, DriveBackupState.done),
      _job('p_cancel', 1, DriveBackupState.cancelled),
    ];

    final res = groupAndSortUploadJobs(jobs);
    expect(
      res.activeGroups.map((g) => g.postId).toList(),
      ['p_up', 'p_queue', 'p_wait', 'p_fail'],
    );
    expect(res.activeGroups.first.worstState, DriveBackupState.uploading);
    expect(res.completedGroups.map((g) => g.postId).toList(), ['p_done']);
  });

  testWidgets('UploadQueuePage displays grouped jobs, collapsed completed section, and top pause button',
      (tester) async {
    final gw = _FakeUploadQueueGateway(
      jobs: [
        _job('p_up', 1, DriveBackupState.uploading),
        _job('p_done', 1, DriveBackupState.done),
      ],
    );
    addTearDown(gw.dispose);

    await tester.pumpWidget(MaterialApp(home: UploadQueuePage(gateway: gw)));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));

    expect(find.text('上传队列'), findsOneWidget);
    expect(find.text('无标题'), findsOneWidget);
    expect(find.byType(PlatformTag), findsOneWidget);
    expect(find.text('p_up'), findsOneWidget);
    expect(find.text('已完成 (1)'), findsOneWidget);
    expect(find.text('全部暂停'), findsOneWidget);

    await tester.tap(find.text('全部暂停'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(gw.pauseCalls, 1);
  });

  testWidgets('DriveBackupBadge renders every state and hides none/cancelled', (tester) async {
    for (final state in [
      DriveBackupState.done,
      DriveBackupState.uploading,
      DriveBackupState.waitingWifi,
      DriveBackupState.failed,
    ]) {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: DriveBackupBadge(state: state)),
        ),
      );
      expect(
        find.descendant(
          of: find.byType(DriveBackupBadge),
          matching: find.byType(CustomPaint),
        ),
        findsOneWidget,
      );
    }

    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: DriveBackupBadge(state: DriveBackupState.cancelled),
        ),
      ),
    );
    expect(tester.getSize(find.byType(DriveBackupBadge)), Size.zero);
  });

  testWidgets('UploadQueuePage supports removing failed item, failed group, and all failed',
      (tester) async {
    final gw = _FakeUploadQueueGateway(
      jobs: [
        _job('p_fail_1', 1, DriveBackupState.failed),
        _job('p_fail_2', 1, DriveBackupState.failed),
        _job('p_fail_2', 2, DriveBackupState.failed),
      ],
    );
    addTearDown(gw.dispose);

    await tester.pumpWidget(MaterialApp(home: UploadQueuePage(gateway: gw)));
    await tester.pumpAndSettle();

    // Single failed item removal
    await tester.tap(find.byTooltip('展开').first);
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('移除').first);
    await tester.pumpAndSettle();
    expect(gw.cancelCalls, ['xhs:p_fail_1#1:main']);
    expect(gw.jobs.length, 2);

    // Group failed removal
    await tester.tap(find.byTooltip('移除整组').first);
    await tester.pumpAndSettle();
    expect(gw.cancelCalls, [
      'xhs:p_fail_1#1:main',
      'xhs:p_fail_2#1:main',
      'xhs:p_fail_2#2:main',
    ]);
    expect(gw.jobs, isEmpty);

    // Top menu removeAllFailed
    gw.jobs = [
      _job('p_fail_3', 1, DriveBackupState.failed),
      _job('p_wait', 1, DriveBackupState.waitingNetwork),
    ];
    await tester.pumpWidget(MaterialApp(home: UploadQueuePage(key: UniqueKey(), gateway: gw)));
    await tester.pumpAndSettle();

    await tester.tap(find.byType(PopupMenuButton<String>));
    await tester.pumpAndSettle();
    await tester.tap(find.text('移除全部失败'));
    await tester.pumpAndSettle();
    expect(gw.removeAllFailedCalls, 1);
    expect(gw.jobs.map((j) => j.postId).toList(), ['p_wait']);
  });

  test('groupAndSortUploadJobs hides queue_hidden jobs but keeps them for badges', () {
    final jobs = [
      _job('p_done', 1, DriveBackupState.done, queueHidden: true),
      _job('p_visible', 1, DriveBackupState.done),
    ];

    final res = groupAndSortUploadJobs(jobs);
    expect(res.activeGroups.map((g) => g.postId).toList(), isEmpty);
    expect(res.completedGroups.map((g) => g.postId).toList(), ['p_visible']);
    // The hidden done job is still there (queue page only filters it);
    // badge state must be computable from the full snapshot.
    expect(jobs.where((j) => j.queueHidden).map((j) => j.state).toList(),
        [DriveBackupState.done]);
  });

  testWidgets('UploadQueuePage shows the native posts JSON task as 帖子信息',
      (tester) async {
    final gw = _FakeUploadQueueGateway(
      jobs: [
        _job('p_done', 1, DriveBackupState.done),
        DriveUploadJobStatus(
          assetId: 'post:xhs:p_done',
          mediaId: '',
          platform: 'xhs',
          postId: 'p_done',
          itemIndex: 0,
          role: 'post',
          fileName: 'posts/xhs_p_done.json',
          mimeType: 'application/json',
          downloadedAt: 1700000000000,
          expectedSize: 0,
          uploadedBytes: 0,
          state: DriveBackupState.done,
          driveFileId: 'drv_post',
          kind: 'post',
        ),
      ],
    );
    addTearDown(gw.dispose);

    await tester.pumpWidget(MaterialApp(home: UploadQueuePage(gateway: gw)));
    await tester.pumpAndSettle();

    // The post JSON task is inside the collapsed "已完成" section.
    await tester.tap(find.text('已完成 (1)'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('展开'));
    await tester.pumpAndSettle();

    expect(find.text('帖子信息'), findsOneWidget);
    expect(find.textContaining('帖子信息 · 已备份'), findsOneWidget);
    expect(find.text('posts/xhs_p_done.json'), findsNothing);
  });

  testWidgets('UploadQueuePage clears completed: list empty immediately, records kept',
      (tester) async {
    final gw = _FakeUploadQueueGateway(
      jobs: [
        _job('p_done', 1, DriveBackupState.done),
        _job('p_done2', 1, DriveBackupState.done),
      ],
    );
    addTearDown(gw.dispose);

    await tester.pumpWidget(MaterialApp(home: UploadQueuePage(gateway: gw)));
    await tester.pumpAndSettle();
    expect(find.text('已完成 (2)'), findsOneWidget);

    await tester.tap(find.byType(PopupMenuButton<String>));
    await tester.pumpAndSettle();
    await tester.tap(find.text('清除已完成'));
    await tester.pumpAndSettle();

    expect(gw.clearCompletedCalls, 1);
    // Hidden done records are NOT removed from the snapshot source.
    expect(
        gw.jobs.where((j) => j.state == DriveBackupState.done && j.queueHidden == true).length, 2);
    // The queue page is empty immediately (no exit/re-enter).
    expect(find.text('已完成'), findsNothing);
    expect(find.text('暂无上传任务'), findsOneWidget);
  });

  testWidgets('a file missing in the cloud can be removed or backed up again', (tester) async {
    final gateway = _FakeUploadQueueGateway(
      jobs: [_job('gone', 1, DriveBackupState.cloudMissing)],
    );
    addTearDown(gateway.dispose);
    await tester.pumpWidget(MaterialApp(home: UploadQueuePage(gateway: gateway)));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('展开'));
    await tester.pumpAndSettle();
    // Nothing is running, so there is nothing to pause or to cancel.
    expect(find.text('全部暂停'), findsNothing);
    expect(find.byTooltip('取消'), findsNothing);
    expect(find.byTooltip('取消整组'), findsNothing);

    await tester.tap(find.byTooltip('重新备份'));
    await tester.pumpAndSettle();
    expect(gateway.rebackupCalls, ['xhs:gone']);
    expect(find.text('已重新加入备份队列（1 个文件）'), findsOneWidget);
    await tester.tap(find.text('云端缺失 · 点击重新备份'));
    await tester.pumpAndSettle();
    expect(gateway.rebackupCalls, hasLength(2));

    await tester.tap(find.byTooltip('移除'));
    await tester.pumpAndSettle();
    expect(gateway.cancelCalls, ['xhs:gone#1:main']);
    expect(find.text('暂无上传任务'), findsOneWidget);
  });
}

