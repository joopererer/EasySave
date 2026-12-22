import 'dart:async';

import 'package:easysave/core/dev_log.dart';
import 'package:easysave/core/models.dart';
import 'package:easysave/services/drive_backup_state.dart';
import 'package:easysave/services/drive_upload_service.dart';
import 'package:easysave/services/history_db.dart';
import 'package:easysave/services/preview_stream.dart';
import 'package:easysave/widgets/cloud_video.dart';
import 'package:easysave/widgets/gallery_browser.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Clip implements LiveMotion {
  final picture = Completer<void>();
  bool disposed = false;
  @override
  bool get ready => true;
  @override
  double get aspectRatio => 1;
  @override
  Widget buildView() => const SizedBox.expand(key: Key('clip'));
  @override
  Future<void> play() => picture.future;
  @override
  Future<void> dispose() async => disposed = true;
}

DriveUploadJobStatus _missing({required bool removed}) => DriveUploadJobStatus(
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
  uploadedBytes: 0,
  state: DriveBackupState.cloudMissing,
  queueHidden: removed,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));

  List<String> lines(String source) => [
    for (final line in DevLog.recentLines(200))
      if (line.contains('source=$source'))
        RegExp(r'event=(live_\w+)').firstMatch(line)!.group(1)!,
  ];

  test('a removed missing backup leaves the queue but keeps its state', () async {
    final record = HistoryRecord(
      id: 1,
      platform: 'xhs',
      postId: 'p1',
      postUrl: 'https://example.com/p1',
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
    for (final removed in [false, true]) {
      final coordinator = DriveBackupCoordinator.forTest(
        eventStream: const Stream.empty(),
        snapshotLoader: () async => [_missing(removed: removed)],
        queueStatusLoader: () async =>
            DriveQueueStatus(pausedReason: null, wifiOnly: true),
      );
      await coordinator.ensureInitialized();
      final summary = coordinator.queueSummaryNotifier.value;
      expect(summary.activeCount, 0);
      expect(summary.failedCount, 0);
      expect(summary.totalCount, removed ? 0 : 1);
      // What the "云端缺失" filter of the saved page matches.
      expect(
        coordinator.statusForRecord(record),
        DriveBackupState.cloudMissing,
      );
      coordinator.dispose();
    }
  });

  test('the overlay and the viewer name a video the same', () {
    final item = MediaItem(type: 'video', url: 'https://example.com/v.mp4')
      ..cachePostId = 'p1'
      ..cacheItemIndex = 2;
    expect(previewStreamKeyOf('xhs', 'p1', 2), previewStreamKey('xhs', item));
    expect(previewStreamKeyOf('xhs', '', 2), isEmpty);
  });

  testWidgets('the still stays under a live clip until it has a picture', (
    tester,
  ) async {
    final clip = _Clip();
    liveMotionLoaderForTesting = (_, _) async => clip;
    GalleryBrowserPage.remoteSizeFetcherForTesting = (_) async => 1;
    addTearDown(() {
      liveMotionLoaderForTesting = null;
      GalleryBrowserPage.remoteSizeFetcherForTesting = null;
    });
    await tester.pumpWidget(
      MaterialApp(
        home: GalleryBrowserPage(
          platform: 'instagram',
          authorName: 'author',
          title: 'title',
          postUrl: 'https://example.com/p',
          items: [
            GalleryBrowserItem(
              index: 0,
              type: 'live',
              url: 'https://example.com/a.jpg',
              videoUrl: 'https://example.com/a.mp4',
              width: 100,
              height: 100,
            ),
          ],
        ),
      ),
    );
    await tester.pump(const Duration(seconds: 1));
    DevLog.resetRecentForTesting();
    final still = find.byWidgetPredicate(
      (widget) => widget.runtimeType.toString() == 'StagedPhoto',
    );
    final gesture = await tester.startGesture(const Offset(400, 300));
    await tester.pump(const Duration(milliseconds: 700));
    expect(find.byKey(const Key('clip')), findsOneWidget);
    expect(still, findsOneWidget);
    clip.picture.complete();
    await tester.pump();
    await tester.pump();
    expect(still, findsNothing);
    await gesture.up();
    await tester.pump();
    expect(still, findsOneWidget);
    expect(clip.disposed, isTrue);
    expect(lines('preview'), [
      'live_press',
      'live_ready',
      'live_first_frame',
      'live_end',
    ]);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('a cached cloud clip plays on the first press on mobile data', (
    tester,
  ) async {
    const methods = MethodChannel('easysave/playback');
    const events = MethodChannel('easysave/playback/events');
    final messenger = tester.binding.defaultBinaryMessenger;
    int? session;
    Object? answer = true;
    messenger.setMockMethodCallHandler(events, (_) async => null);
    messenger.setMockMethodCallHandler(methods, (call) async {
      if (call.method == 'wifi') return answer;
      if (call.method == 'create') {
        session = call.arguments['session'] as int;
        expect(call.arguments['accepted'], isFalse);
        return 12;
      }
      return null;
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(events, null);
      messenger.setMockMethodCallHandler(methods, null);
    });
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: CloudVideo(
            asset: 'xhs:p1#4:live_video',
            file: 'mock',
            liveCover: Text('still'),
          ),
        ),
      ),
    );
    Future<void> press() async {
      final gesture = await tester.startGesture(const Offset(400, 300));
      await tester.pump(const Duration(milliseconds: 700));
      await tester.pump();
      // Never a bare surface before the first frame.
      expect(find.byType(Texture), findsNothing);
      expect(find.text('still'), findsOneWidget);
      await messenger.handlePlatformMessage(
        events.name,
        const StandardMethodCodec().encodeSuccessEnvelope({
          'session': session,
          'first': true,
          'ratio': 1.5,
        }),
        null,
      );
      await tester.pump();
      expect(find.byType(Texture), findsOneWidget);
      await gesture.up();
      await tester.pump();
      expect(find.byType(Texture), findsNothing);
    }

    await press();
    answer = 'cached';
    DevLog.resetRecentForTesting();
    await press();
    expect(lines('cloud'), [
      'live_press',
      'live_network',
      'live_prepare',
      'live_first_frame',
      'live_end',
    ]);
    expect(
      DevLog.recentLines(200).any(
        (line) => line.contains('answer=cached consent=false'),
      ),
      isTrue,
    );
    expect(
      DevLog.recentLines(200).any((line) => line.contains('p1#4')),
      isFalse,
    );
  });
}
