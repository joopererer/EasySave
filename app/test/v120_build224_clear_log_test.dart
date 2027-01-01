import 'package:easysave/pages/mine_page.dart';
import 'package:easysave/services/auth.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('clearing the log says that the key events stay (build 224)', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    PackageInfo.setMockInitialValues(
      appName: 'EasySave',
      packageName: 'com.james.easysave',
      version: '1.20.0',
      buildNumber: '224',
      buildSignature: '',
    );
    final messenger = tester.binding.defaultBinaryMessenger;
    for (final name in ['easysave/bubble', 'easysave/dev_log']) {
      final channel = MethodChannel(name);
      messenger.setMockMethodCallHandler(
        channel,
        (call) async => name == 'easysave/bubble' ? false : null,
      );
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    }
    await tester.pumpWidget(
      MaterialApp(
        home: MinePage(
          xhsSessionProbe: ({String entry = 'test'}) async =>
              SessionStatus.invalid,
        ),
      ),
    );
    await tester.pumpAndSettle();
    final list = find.byType(Scrollable).first;
    final advanced = find.byKey(const Key('mine_advanced'));
    await tester.scrollUntilVisible(advanced, 400, scrollable: list);
    await tester.pumpAndSettle();
    await tester.tap(advanced);
    await tester.pumpAndSettle();
    final clear = find.text('清空日志');
    await tester.scrollUntilVisible(clear, 400, scrollable: list);
    await tester.ensureVisible(clear);
    await tester.pumpAndSettle();
    await tester.tap(clear);
    await tester.pumpAndSettle();

    expect(find.textContaining('关键事件会保留，用于排查问题'), findsOneWidget);
    expect(find.textContaining('不会退出账号或删除下载记录'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });
}
