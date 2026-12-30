// Build 221: a batch retry of the upload queue takes failed files only. A file
// that differs from Drive is handled one by one.
import 'package:easysave/pages/upload_queue_page.dart';
import 'package:easysave/services/drive_upload_service.dart';
import 'package:easysave/services/history_db.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Gateway implements UploadQueueGateway {
  _Gateway(this.jobs);
  final List<DriveUploadJobStatus> jobs;
  final calls = <String>[];

  @override
  Future<List<DriveUploadJobStatus>> snapshot() async => jobs;
  @override
  Future<DriveQueueStatus> getQueueStatus() async =>
      DriveQueueStatus(pausedReason: null, wifiOnly: true);
  @override
  Stream<DriveUploadEvent> get progressEvents => const Stream.empty();
  @override
  Future<void> retry(String assetId) async => calls.add('retry $assetId');
  @override
  Future<int> retryAllFailed() async {
    calls.add('retryAll');
    return 1;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

DriveUploadJobStatus _job(int index, String state, String? reason) =>
    DriveUploadJobStatus.fromMap({
      'assetId': 'xhs:p1#$index:main',
      'mediaId': '$index',
      'platform': 'xhs',
      'postId': 'p1',
      'itemIndex': index,
      'role': 'main',
      'fileName': '$index.jpg',
      'mimeType': 'image/jpeg',
      'expectedSize': 1000,
      'state': state,
      'reason': reason,
      'driveFileId': 'drv$index',
    });

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));
  tearDown(() => HistoryDb.resetInstanceForTesting());

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 8; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  Future<_Gateway> open(
    WidgetTester tester,
    List<DriveUploadJobStatus> jobs,
  ) async {
    final gateway = _Gateway(jobs);
    addTearDown(() => tester.pumpWidget(const SizedBox.shrink()));
    await tester.pumpWidget(
      MaterialApp(home: UploadQueuePage(gateway: gateway)),
    );
    await settle(tester);
    return gateway;
  }

  Future<void> openMenu(WidgetTester tester) async {
    await tester.tap(find.byTooltip('上传队列操作'));
    await settle(tester);
  }

  testWidgets('files that differ alone offer no batch retry', (tester) async {
    await open(tester, [
      for (final (i, reason) in const [
        'local_smaller',
        'local_larger',
        'local_md5',
        'unverified',
      ].indexed)
        _job(i + 1, 'skipped', reason),
      _job(5, 'done', null),
    ]);
    expect(find.byTooltip('重试整组'), findsNothing);
    await openMenu(tester);
    // The menu is open, so the missing entry means something.
    expect(find.text('清除已完成'), findsOneWidget);
    expect(find.text('重试全部失败'), findsNothing);
    expect(find.text('移除全部失败'), findsNothing);
  });

  testWidgets('a failed file brings the entry back', (tester) async {
    final gateway = await open(tester, [
      _job(1, 'failed', 'HTTP 500'),
      _job(2, 'skipped', 'local_smaller'),
    ]);
    await openMenu(tester);
    await tester.tap(find.text('重试全部失败'));
    await settle(tester);
    expect(gateway.calls, ['retryAll']);
  });

  testWidgets('retrying a group takes its failed files only', (tester) async {
    final gateway = await open(tester, [
      _job(1, 'skipped', 'local_smaller'),
      _job(2, 'failed', 'HTTP 500'),
      _job(3, 'skipped', 'unverified'),
      _job(4, 'skipped', 'source_missing'),
    ]);
    await tester.tap(find.byTooltip('重试整组'));
    await settle(tester);
    expect(gateway.calls, ['retry xhs:p1#2:main']);
  });
}
