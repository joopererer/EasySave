import 'package:easysave/pages/cloud_backup_page.dart';
import 'package:easysave/services/drive_prototype_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

class _FakeCloudBackupGateway implements CloudBackupGateway {
  _FakeCloudBackupGateway({
    required this.authState,
    this.quota,
  });

  DriveAuthState authState;
  DriveStorageQuota? quota;
  int connectCalls = 0;
  int disconnectOnlyCalls = 0;
  int disconnectRevokeCalls = 0;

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
}

Widget _wrap(Widget child, {ThemeMode themeMode = ThemeMode.light}) {
  return MaterialApp(
    themeMode: themeMode,
    theme: ThemeData.light(useMaterial3: true),
    darkTheme: ThemeData.dark(useMaterial3: true),
    home: child,
  );
}

void main() {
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

    // Open two-step disconnect dialog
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
}

