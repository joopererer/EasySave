import 'dart:async';

import 'package:easysave/pages/cloud_backup_page.dart';
import 'package:easysave/services/drive_prototype_service.dart';
import 'package:easysave/services/drive_upload_service.dart';
import 'package:easysave/services/history_db.dart';
import 'package:easysave/services/settings.dart';
import 'package:easysave/widgets/drive_backup_badge.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _SlowRemoteCloudBackupGateway implements CloudBackupGateway {
  _SlowRemoteCloudBackupGateway({required this.jobs});

  final List<DriveUploadJobStatus> jobs;
  final Completer<DriveStorageQuota> quotaCompleter = Completer<DriveStorageQuota>();

  @override
  Future<DriveAuthState> getAuthState() async => DriveAuthState(
        signedIn: true,
        maskedEmail: 't***@gmail.com',
        hasDriveScope: true,
        needsReauth: false,
      );

  @override
  Future<DriveAuthState> connectDrive() => getAuthState();

  @override
  Future<bool> authorizeDrive() async => true;

  @override
  Future<DriveStorageQuota> getStorageQuota() => quotaCompleter.future;

  @override
  Future<void> disconnectOnly() async {}

  @override
  Future<void> disconnectAndRevoke() async {}

  @override
  Future<AppSettings> loadSettings() async => AppSettings()
    ..driveAutoBackup = true
    ..driveWifiOnly = true;

  @override
  Future<void> saveSettings(AppSettings settings) async {}

  @override
  Future<void> setUploadPolicy({required bool wifiOnly}) async {}

  @override
  Future<List<DriveUploadJobStatus>> getQueueSnapshot() async => jobs;

  @override
  Future<DriveQueueStatus> getQueueStatus() async =>
      DriveQueueStatus(pausedReason: null, wifiOnly: true);

  @override
  Future<int> enqueuePosts(List<HistoryRecord> records) async => 0;

  @override
  Future<void> retryJob(String assetId) async {}

  @override
  Future<void> cancelJob(String assetId) async {}

  @override
  Future<int> retryAllFailed() async => 0;

  @override
  Future<int> clearCompleted() async => 0;

  @override
  Future<void> cancelAllQueued() async {}

  @override
  Future<void> pauseQueue(String reason) async {}

  @override
  Future<void> resumeQueue() async {}

  @override
  Future<int> clearAllJobs() async => 0;

  @override
  Future<List<HistoryRecord>> loadAllRecords() async => const [];
}

DriveUploadJobStatus _job(String id, DriveBackupState state) => DriveUploadJobStatus(
      assetId: 'xhs:$id#1:main',
      mediaId: id,
      platform: 'xhs',
      postId: id,
      itemIndex: 1,
      role: 'main',
      fileName: '$id.jpg',
      mimeType: 'image/jpeg',
      downloadedAt: 1700000000000,
      expectedSize: 1000,
      uploadedBytes: state == DriveBackupState.done ? 1000 : 0,
      state: state,
    );

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({
      'driveCachedSignedIn': true,
      'driveCachedEmail': 'cached@gmail.com',
      'driveCachedNeedsReauth': false,
      'driveCachedQuotaUsed': 1024 * 1024 * 100,
      'driveCachedQuotaLimit': 1024 * 1024 * 1024 * 15,
    });
  });

  testWidgets('CloudBackupPage renders cached state & queue count immediately while remote quota loads',
      (tester) async {
    final gw = _SlowRemoteCloudBackupGateway(
      jobs: [
        _job('p1', DriveBackupState.done),
        _job('p2', DriveBackupState.done),
        _job('p3', DriveBackupState.cancelled),
      ],
    );

    await tester.pumpWidget(MaterialApp(home: CloudBackupPage(gateway: gw)));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    // Renders immediately without blocking on quotaCompleter
    expect(find.byType(ListView), findsOneWidget);
    await tester.scrollUntilVisible(find.text('上传队列'), 200);
    expect(find.text('上传队列'), findsOneWidget);
    // Excludes cancelled; counts done separately rather than "共 3 条记录"
    expect(find.text('已完成 2 项'), findsOneWidget);
    expect(find.textContaining('共 '), findsNothing);

    gw.quotaCompleter.complete(
      DriveStorageQuota(
        usageBytes: 1024 * 1024 * 200,
        limitBytes: 1024 * 1024 * 1024 * 15,
        usageInDriveBytes: 0,
        usageInDriveTrashBytes: 0,
      ),
    );
    await tester.pumpAndSettle();
  });

  testWidgets('DriveBackupBadge is a 22dp vector badge with no Material icon', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(body: DriveBackupBadge(state: DriveBackupState.done)),
      ),
    );
    expect(
      find.descendant(
        of: find.byType(DriveBackupBadge),
        matching: find.byType(CustomPaint),
      ),
      findsOneWidget,
    );
    expect(find.byIcon(Icons.check_rounded), findsNothing);
    expect(find.byIcon(Icons.cloud_outlined), findsNothing);
    expect(tester.getSize(find.byType(DriveBackupBadge)), const Size(22, 22));
  });
}
