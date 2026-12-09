import 'package:easysave/pages/cloud_backup_page.dart';
import 'package:easysave/services/drive_prototype_service.dart';
import 'package:easysave/services/drive_upload_service.dart';
import 'package:easysave/services/history_db.dart';
import 'package:easysave/services/settings.dart';
import 'package:easysave/widgets/cloud_photo_backup_icon.dart';
import 'package:easysave/widgets/delete_records_sheet.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeCloudBackupGateway implements CloudBackupGateway {
  _FakeCloudBackupGateway({
    required this.authState,
    AppSettings? settings,
    this.records = const [],
    this.jobs = const [],
  }) : settings = settings ?? AppSettings();

  DriveAuthState authState;
  DriveStorageQuota? quota;
  AppSettings settings;
  List<HistoryRecord> records;
  List<DriveUploadJobStatus> jobs;
  String? pausedReason;

  int connectCalls = 0;
  int disconnectOnlyCalls = 0;
  int disconnectRevokeCalls = 0;
  int clearAllJobsCalls = 0;
  int cancelAllQueuedCalls = 0;
  int resumeQueueCalls = 0;
  final List<bool> uploadPolicies = [];
  final List<List<HistoryRecord>> enqueuedBatches = [];

  @override
  Future<DriveAuthState> getAuthState() async => authState;

  @override
  Future<DriveAuthState> connectDrive() async {
    connectCalls++;
    return authState;
  }

  @override
  Future<bool> authorizeDrive() async => true;

  @override
  Future<DriveStorageQuota> getStorageQuota() async {
    return quota ??
        DriveStorageQuota(
          limitBytes: 15 * 1024 * 1024 * 1024,
          usageBytes: 2 * 1024 * 1024 * 1024,
          usageInDriveBytes: 1 * 1024 * 1024 * 1024,
          usageInDriveTrashBytes: 0,
        );
  }

  @override
  Future<void> disconnectOnly() async {
    disconnectOnlyCalls++;
    authState = DriveAuthState(signedIn: false, hasDriveScope: false);
  }

  @override
  Future<void> disconnectAndRevoke() async {
    disconnectRevokeCalls++;
    authState = DriveAuthState(signedIn: false, hasDriveScope: false);
  }

  @override
  Future<AppSettings> loadSettings() async => settings;

  @override
  Future<void> saveSettings(AppSettings s) async {
    settings = s;
  }

  @override
  Future<List<HistoryRecord>> loadAllRecords() async => records;

  @override
  Future<List<DriveUploadJobStatus>> getQueueSnapshot() async => jobs;

  @override
  Future<DriveQueueStatus> getQueueStatus() async =>
      DriveQueueStatus(pausedReason: pausedReason, wifiOnly: settings.driveWifiOnly);

  @override
  Future<int> enqueuePosts(List<HistoryRecord> recs) async {
    enqueuedBatches.add(recs);
    return recs.length;
  }

  @override
  Future<void> retryJob(String assetId) async {}

  @override
  Future<void> cancelJob(String assetId) async {}

  @override
  Future<int> retryAllFailed() async => 0;

  @override
  Future<int> clearCompleted() async => 0;

  @override
  Future<int> clearAllJobs() async {
    clearAllJobsCalls++;
    jobs = const [];
    return 1;
  }

  @override
  Future<void> cancelAllQueued() async {
    cancelAllQueuedCalls++;
    jobs = jobs.where((j) => j.state.isTerminal).toList();
  }

  @override
  Future<void> setUploadPolicy({required bool wifiOnly}) async {
    uploadPolicies.add(wifiOnly);
  }

  @override
  Future<void> pauseQueue(String reason) async {
    pausedReason = reason;
  }

  @override
  Future<void> resumeQueue() async {
    resumeQueueCalls++;
    pausedReason = null;
  }
}

HistoryRecord _sampleRecord(String postId) => HistoryRecord(
      id: 1,
      platform: 'xhs',
      postId: postId,
      postUrl: 'https://example.com/$postId',
      fileCount: 1,
      createdAt: DateTime.fromMillisecondsSinceEpoch(1700000000000),
      files: [
        HistoryFile(
          filename: '$postId.jpg',
          savedAt: 1700000000000,
          mediaId: '101',
          status: FileStatus.found,
          itemIndex: 1,
          isImage: true,
          size: 2048,
        ),
      ],
    );

Widget _wrap(Widget child, {ThemeMode themeMode = ThemeMode.light}) {
  return MaterialApp(
    themeMode: themeMode,
    theme: ThemeData.light(useMaterial3: true),
    darkTheme: ThemeData.dark(useMaterial3: true),
    home: child,
  );
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  testWidgets('Backup all title and icon align with the Drive restore entry', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(412, 1000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final gateway = _FakeCloudBackupGateway(
      authState: DriveAuthState(signedIn: true, hasDriveScope: true),
      records: [_sampleRecord('unbacked')],
    );
    await tester.pumpWidget(_wrap(CloudBackupPage(gateway: gateway)));
    await tester.pumpAndSettle();

    final button = find.byKey(const Key('cloud_backup_all_button'));
    final title = find.text('备份全部未备份的帖子');
    final subtitle = find.textContaining('1 个帖子 · 约 ');
    final icon = find.descendant(
      of: button,
      matching: find.byType(CloudPhotoBackupIcon),
    );
    expect(tester.widget<Text>(title).maxLines, 1);
    expect(
      tester.getTopLeft(subtitle).dy,
      greaterThan(tester.getTopLeft(title).dy),
    );
    expect(
      tester.getTopLeft(title).dx,
      tester.getTopLeft(find.text('从 Google Drive 恢复')).dx,
    );
    expect(
      tester.getTopLeft(icon).dx,
      tester.getTopLeft(find.byIcon(Icons.cloud_download_outlined)).dx,
    );
  });

  testWidgets('CloudBackupPage disconnected state renders connect CTA and disabled switches',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(412, 820));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final gw = _FakeCloudBackupGateway(
      authState: DriveAuthState(signedIn: false, hasDriveScope: false),
    );

    await tester.pumpWidget(_wrap(CloudBackupPage(gateway: gw)));
    await tester.pumpAndSettle();

    expect(find.text('连接 Google Drive'), findsOneWidget);
    expect(find.textContaining('EasySave 只能访问它自己创建的文件'), findsOneWidget);
    expect(find.text('自动备份'), findsOneWidget);
    expect(find.text('仅在 Wi-Fi 下备份'), findsOneWidget);

    final autoSwitch = tester.widget<SwitchListTile>(
      find.byKey(const Key('cloud_auto_backup_switch')),
    );
    expect(autoSwitch.onChanged, isNull);
    expect(autoSwitch.value, isFalse);

    await expectLater(
      find.byType(MaterialApp),
      matchesGoldenFile('goldens/cloud_backup_disconnected.png'),
    );
  });

  testWidgets('CloudBackupPage connected state shows masked email, quota, and two-step disconnect',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(412, 820));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final gw = _FakeCloudBackupGateway(
      authState: DriveAuthState(
        signedIn: true,
        maskedEmail: 'j***@gmail.com',
        hasDriveScope: true,
        needsReauth: false,
      ),
    );

    await tester.pumpWidget(_wrap(CloudBackupPage(gateway: gw)));
    await tester.pumpAndSettle();

    expect(find.text('j***@gmail.com'), findsOneWidget);
    expect(find.text('授权状态：已连接（仅应用文件权限）'), findsOneWidget);
    expect(find.textContaining('剩余 13.0 GB'), findsOneWidget);

    await expectLater(
      find.byType(MaterialApp),
      matchesGoldenFile('goldens/cloud_backup_connected.png'),
    );

    await tester.tap(find.byKey(const Key('cloud_disconnect_button')));
    await tester.pumpAndSettle();

    expect(find.text('仅退出'), findsOneWidget);
    expect(find.text('断开并撤销授权'), findsOneWidget);
    expect(find.textContaining('Drive 上已备份的文件不会被删除'), findsOneWidget);

    await tester.tap(find.text('断开并撤销授权'));
    await tester.pumpAndSettle();
    expect(gw.disconnectRevokeCalls, 1);
  });

  testWidgets('CloudBackupPage needs_reauth state shows warning and reauthorize button',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(412, 820));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final gw = _FakeCloudBackupGateway(
      authState: DriveAuthState(
        signedIn: true,
        maskedEmail: 'j***@gmail.com',
        hasDriveScope: false,
        needsReauth: true,
      ),
    );

    await tester.pumpWidget(_wrap(CloudBackupPage(gateway: gw)));
    await tester.pumpAndSettle();

    expect(find.text('需要重新授权'), findsOneWidget);
    expect(find.byKey(const Key('cloud_reauth_button')), findsOneWidget);

    await expectLater(
      find.byType(MaterialApp),
      matchesGoldenFile('goldens/cloud_backup_needs_reauth.png'),
    );
  });

  testWidgets('CloudBackupPage auto-backup first enable prompts for existing unbacked posts and wifi switch syncs policy',
      (tester) async {
    final gw = _FakeCloudBackupGateway(
      authState: DriveAuthState(
        signedIn: true,
        maskedEmail: 'j***@gmail.com',
        hasDriveScope: true,
        needsReauth: false,
      ),
      records: [_sampleRecord('p1')],
    );

    await tester.pumpWidget(_wrap(CloudBackupPage(gateway: gw)));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('cloud_auto_backup_switch')));
    await tester.pumpAndSettle();

    expect(find.textContaining('是否同时备份现有的 1 个帖子'), findsOneWidget);
    await tester.tap(find.text('立即备份全部'));
    await tester.pumpAndSettle();

    expect(gw.settings.driveAutoBackup, isTrue);
    expect(gw.enqueuedBatches.length, 1);

    await tester.tap(find.byKey(const Key('cloud_wifi_only_switch')));
    await tester.pumpAndSettle();
    expect(gw.uploadPolicies.last, isFalse);
  });

  testWidgets('CloudBackupPage account switch prompts to clear old queue',
      (tester) async {
    final gw = _FakeCloudBackupGateway(
      authState: DriveAuthState(signedIn: false, hasDriveScope: false),
      settings: AppSettings()..driveAccountHash = 'b2xkX2hhc2g=',
      jobs: [
        DriveUploadJobStatus(
          assetId: 'xhs:p1#1:main',
          mediaId: '101',
          platform: 'xhs',
          postId: 'p1',
          itemIndex: 1,
          role: 'main',
          fileName: 'p1.jpg',
          mimeType: 'image/jpeg',
          downloadedAt: 1700000000000,
          expectedSize: 1024,
          uploadedBytes: 0,
          state: DriveBackupState.queued,
        ),
      ],
    );

    await tester.pumpWidget(_wrap(CloudBackupPage(gateway: gw)));
    await tester.pumpAndSettle();

    gw.authState = DriveAuthState(
      signedIn: true,
      maskedEmail: 'n***@gmail.com',
      hasDriveScope: true,
      needsReauth: false,
    );
    await tester.tap(find.byKey(const Key('cloud_connect_button')));
    await tester.pumpAndSettle();

    expect(find.text('检测到账号切换'), findsOneWidget);
    await tester.tap(find.text('清空旧队列'));
    await tester.pumpAndSettle();
    expect(gw.clearAllJobsCalls, 1);
  });

  testWidgets('DeleteSheet shows Drive backup checkbox unchecked by default when hasDriveBackup is true',
      (tester) async {
    DeleteSheetResult? result;
    await tester.pumpWidget(
      _wrap(
        Builder(
          builder: (ctx) => Scaffold(
            body: TextButton(
              onPressed: () async {
                result = await showDeleteRecordsSheet(
                  ctx,
                  recordCount: 1,
                  itemCount: 1,
                  hasDriveBackup: true,
                );
              },
              child: const Text('open'),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    expect(find.text('同时删除 Google Drive 上的备份'), findsOneWidget);
    final checkbox = tester.widget<Checkbox>(
      find.byKey(const Key('delete_drive_backup_checkbox')),
    );
    expect(checkbox.value, isFalse);

    await tester.tap(find.byKey(const Key('delete_drive_backup_checkbox')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();

    expect(result?.deleteDriveBackup, isTrue);
  });

  testWidgets('CloudBackupPage shows active backup progress (a/b) and cancel all button',
      (tester) async {
    final gw = _FakeCloudBackupGateway(
      authState: DriveAuthState(
        signedIn: true,
        maskedEmail: 'j***@gmail.com',
        hasDriveScope: true,
        needsReauth: false,
      ),
      jobs: [
        DriveUploadJobStatus(
          assetId: 'xhs:p1#1:main',
          mediaId: '101',
          platform: 'xhs',
          postId: 'p1',
          itemIndex: 1,
          role: 'main',
          fileName: 'p1.jpg',
          mimeType: 'image/jpeg',
          downloadedAt: 1700000000000,
          expectedSize: 1024,
          uploadedBytes: 1024,
          state: DriveBackupState.done,
        ),
        DriveUploadJobStatus(
          assetId: 'xhs:p1#2:main',
          mediaId: '102',
          platform: 'xhs',
          postId: 'p1',
          itemIndex: 2,
          role: 'main',
          fileName: 'p2.jpg',
          mimeType: 'image/jpeg',
          downloadedAt: 1700000000000,
          expectedSize: 1024,
          uploadedBytes: 256,
          state: DriveBackupState.uploading,
        ),
      ],
    );

    await tester.pumpWidget(_wrap(CloudBackupPage(gateway: gw)));
    await tester.pumpAndSettle();

    expect(find.text('正在备份 (1/2)'), findsOneWidget);
    expect(find.byKey(const Key('cloud_cancel_all_button')), findsOneWidget);

    await tester.tap(find.byKey(const Key('cloud_cancel_all_button')));
    await tester.pumpAndSettle();
    expect(gw.cancelAllQueuedCalls, 1);
  });
}
