// v1.20 (build 209): Drive deletes stay out of the badges and the upload count,
// the raster comparison cannot be turned on by accident, and a slow raster
// window leaves one record of what was on screen.

import 'dart:async';

import 'package:easysave/core/dev_log.dart';
import 'package:easysave/pages/history_page.dart';
import 'package:easysave/pages/raster_probe_page.dart';
import 'package:easysave/services/download_manager.dart';
import 'package:easysave/services/drive_backup_state.dart';
import 'package:easysave/services/drive_upload_service.dart';
import 'package:easysave/services/frame_timing_log.dart';
import 'package:easysave/services/history_db.dart';
import 'package:easysave/widgets/drive_backup_badge.dart';
import 'package:easysave/widgets/history_cards.dart';
import 'package:easysave/widgets/raster_scene.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _media = 'xhs:p1#1:main';

DriveUploadJobStatus _job(
  String id,
  DriveBackupState state, {
  String kind = 'media',
}) => DriveUploadJobStatus(
  assetId: id,
  mediaId: 'm1',
  platform: 'xhs',
  postId: 'p1',
  itemIndex: 1,
  role: kind == 'media' ? 'main' : kind,
  fileName: 'a.jpg',
  mimeType: 'image/jpeg',
  downloadedAt: 1700000000000,
  expectedSize: 100,
  uploadedBytes: 0,
  state: state,
  kind: kind,
);

DriveUploadEvent _event(String id, DriveBackupState state, {String? kind}) =>
    DriveUploadEvent.fromMap({
      'type': 'job_state',
      'assetId': id,
      'state': state.name,
      'kind': ?kind,
    });

Iterable<String> _lines(String text) =>
    DevLog.recentLines(200).where((line) => line.contains(text));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(DevLog.resetRecentForTesting);

  group('Drive deletes', () {
    // An older native side does not name the kind: the id is enough.
    for (final kind in ['delete', null]) {
      for (final known in [true, false]) {
        test('kind=$kind known=$known never reach a badge', () async {
          var jobs = [
            _job(_media, DriveBackupState.done),
            if (known)
              _job('delete:$_media', DriveBackupState.queued, kind: 'delete'),
          ];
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
          final badge = coordinator.postStateListenable('xhs', 'p1');
          final seen = <DriveBackupState>[];
          badge.addListener(() => seen.add(badge.value));
          final listed = <String>[];
          final sub = coordinator.progressEvents.listen(
            (event) => listed.add(event.state.name),
          );
          addTearDown(sub.cancel);

          for (final state in [
            DriveBackupState.queued,
            DriveBackupState.uploading,
          ]) {
            events.add(_event('delete:$_media', state, kind: kind));
            await pumpEventQueue();
            expect(coordinator.queueSummaryNotifier.value.activeCount, 0);
          }
          expect(seen, isEmpty);
          expect(coordinator.allJobs.where((j) => j.kind == 'media').length, 1);

          // The finished delete removed the record of the file.
          jobs = [];
          events.add(
            _event('delete:$_media', DriveBackupState.done, kind: kind),
          );
          await Future<void>.delayed(const Duration(milliseconds: 1100));
          // A busy machine takes longer than that.
          final waited = Stopwatch()..start();
          while (seen.isEmpty && waited.elapsed.inSeconds < 10) {
            await Future<void>.delayed(const Duration(milliseconds: 20));
          }
          expect(seen, [DriveBackupState.none]);
          expect(listed, ['queued', 'uploading', 'done']);
          expect(_lines('badge_trace'), isEmpty);
        });
      }
    }
  });

  test('saving a post again asks for its waiting deletes to be dropped', () async {
    const channel = MethodChannel('easysave/drive');
    final calls = <MethodCall>[];
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    HistoryDb.resetInstanceForTesting();
    addTearDown(HistoryDb.resetInstanceForTesting);
    final db = await HistoryDb.instance(dbPath: ':memory:');
    await writePlaceholderHistory(
      db,
      DownloadBatch(
        batchId: 'main-p1',
        album: 'EasySave',
        postUrl: 'https://example.com/p1',
        platform: 'xhs',
        postId: 'p1',
        jobs: const [],
      ),
    );
    expect(calls.single.method, 'cancelPendingDeletes');
    expect(calls.single.arguments, {'platform': 'xhs', 'postId': 'p1'});
  });

  test('a copy that waits for Drive is not shown as backed up', () {
    for (final reason in ['confirm_copy', 'confirm_copy_check']) {
      expect(
        DriveBackupState.fromJob('skipped', reason),
        DriveBackupState.unchecked,
      );
    }
    expect(
      DriveBackupState.fromJob('skipped', 'source_missing'),
      DriveBackupState.skipped,
    );
  });

  group('raster comparison', () {
    final log = FrameTimingLog.instance;
    tearDown(() => log.probe.value = RasterProbe.normal);

    testWidgets('an option asks first, normal does not', (tester) async {
      await tester.pumpWidget(const MaterialApp(home: RasterProbePage()));
      await tester.tap(find.byKey(const Key('raster_probe_noImage')));
      await tester.pumpAndSettle();
      expect(log.probe.value, RasterProbe.normal);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(log.probe.value, RasterProbe.normal);

      await tester.tap(find.byKey(const Key('raster_probe_noImage')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('raster_probe_confirm')));
      await tester.pumpAndSettle();
      expect(log.probe.value, RasterProbe.noImage);

      await tester.tap(find.byKey(const Key('raster_probe_normal')));
      await tester.pumpAndSettle();
      expect(log.probe.value, RasterProbe.normal);
      expect(_lines('probe_change from=normal to=noImage'), hasLength(1));
      expect(_lines('probe_change from=noImage to=normal'), hasLength(1));
    });
  });

  testWidgets('the saved page says that a comparison runs and ends it', (
    tester,
  ) async {
    final log = FrameTimingLog.instance;
    SharedPreferences.setMockInitialValues({});
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    HistoryDb.resetInstanceForTesting();
    const channels = [
      MethodChannel('easysave/media'),
      MethodChannel('easysave/drive'),
      MethodChannel('easysave/drive/events'),
      MethodChannel('easysave/dev_log'),
      MethodChannel('easysave/gesture_exclusion'),
      MethodChannel('com.fluttercandies/photo_manager'),
    ];
    final messenger = tester.binding.defaultBinaryMessenger;
    for (final channel in channels) {
      messenger.setMockMethodCallHandler(channel, (_) async => null);
    }
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 6));
      log.probe.value = RasterProbe.normal;
      for (final channel in channels) {
        messenger.setMockMethodCallHandler(channel, null);
      }
      HistoryDb.resetInstanceForTesting();
    });
    await tester.runAsync(() async {
      HistoryDb.setInstanceForTesting(
        await HistoryDb.instance(dbPath: ':memory:'),
      );
    });
    await tester.pumpWidget(const MaterialApp(home: HistoryPage()));
    await tester.pump(const Duration(milliseconds: 50));
    final notice = find.byKey(const Key('raster_probe_notice'));
    expect(notice, findsNothing);

    log.probe.value = RasterProbe.plain;
    await tester.pump();
    expect(notice, findsOneWidget);
    expect(find.textContaining('对照中'), findsOneWidget);

    await tester.tap(find.text('恢复正常'));
    await tester.pump();
    expect(log.probe.value, RasterProbe.normal);
    expect(notice, findsNothing);
  });

  group('slow raster', () {
    final log = FrameTimingLog.instance;
    void window(double p50, {int frames = 100}) =>
        log.noteRaster(frames: frames, p50: p50, p90: p50 + 3);
    tearDown(() {
      window(5);
      log
        ..slowScene = null
        ..platformScene = null;
    });

    test('is recorded once each time it starts', () async {
      log
        ..slowScene = (() => 'cards=1[abc]')
        ..platformScene = () async => {
          'refreshRate': 60.0,
          'bubble': true,
          'panel': false,
        };
      window(5);
      window(12);
      window(16, frames: 3);
      await pumpEventQueue();
      expect(_lines('slow_raster'), isEmpty);

      window(16.1);
      window(16);
      await pumpEventQueue();
      final line = _lines('slow_raster').single;
      for (final part in [
        'raster_p50=16.1',
        'display_hz=60.0',
        'since_resume_ms=none',
        'bubble=y',
        'panel=n',
        'cards=1[abc]',
        'probe=normal',
      ]) {
        expect(line, contains(part));
      }

      window(5);
      window(20);
      await pumpEventQueue();
      expect(_lines('slow_raster'), hasLength(2));
    });

    test('is recorded without the platform', () async {
      log.platformScene = () async => throw MissingPluginException();
      window(20);
      await pumpEventQueue();
      expect(_lines('slow_raster').single, contains('display_hz=unknown'));
    });
  });

  testWidgets('the screen is described without any post data', (tester) async {
    HistoryRecord post(int i) => HistoryRecord(
      platform: 'xhs',
      postId: 'secret_$i',
      title: 'Secret title',
      authorName: 'Author',
      postUrl: 'https://example.com/$i',
      fileCount: 0,
      createdAt: DateTime(2026, 12, 26),
      files: const [],
    );
    late BuildContext page;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) {
              page = context;
              return ListView(
                children: [
                  for (var i = 0; i < 12; i++)
                    SizedBox(
                      height: 400,
                      child: WaterfallPostCard(
                        record: post(i),
                        onTap: () {},
                        driveBackupState: i == 0
                            ? DriveBackupState.uploading
                            : null,
                      ),
                    ),
                ],
              );
            },
          ),
        ),
      ),
    );
    await tester.pump();
    var scene = describeRasterScene();
    // 600 logical pixels show two cards; the cached ones do not count.
    expect(scene, contains('cards=2['));
    expect(scene, contains(DevLog.shortHash('secret_0')));
    expect(scene, isNot(contains('secret')));
    expect(scene, isNot(contains('Secret')));
    expect(scene, contains('badges=uploading:1'));
    expect(scene, contains('badges_offscreen=0'));
    expect(scene, contains('dialog=0 snackbar=0 backdrop_filter=0'));

    unawaited(
      showDialog<void>(
        context: page,
        builder: (_) => const BackdropFilter(
          filter: ColorFilter.mode(Colors.black12, BlendMode.srcOver),
          child: Text('dialog'),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    scene = describeRasterScene();
    expect(scene, contains('dialog=1'));
    expect(scene, contains('backdrop_filter=1'));
    expect(find.byType(DriveBackupBadge), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
