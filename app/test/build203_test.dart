import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:easysave/core/models.dart';
import 'package:easysave/services/drive_backup_state.dart';
import 'package:easysave/services/drive_upload_service.dart';
import 'package:easysave/services/media_request_policy.dart';
import 'package:easysave/services/shared_preview_cache.dart';
import 'package:easysave/services/site_registry.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

DriveUploadJobStatus _job(
  DriveBackupState state, {
  String assetId = 'xhs:p1#1:main',
  String kind = 'media',
}) => DriveUploadJobStatus(
  assetId: assetId,
  mediaId: '101',
  platform: 'xhs',
  postId: 'p1',
  itemIndex: 1,
  role: 'main',
  fileName: 'a.jpg',
  mimeType: 'image/jpeg',
  downloadedAt: 1700000000000,
  expectedSize: 100,
  uploadedBytes: 0,
  state: state,
  kind: kind,
);

DriveUploadEvent _event(
  DriveBackupState state, {
  String assetId = 'xhs:p1#1:main',
  String kind = 'media',
}) => DriveUploadEvent(
  type: 'job_state',
  assetId: assetId,
  state: state,
  uploadedBytes: 100,
  totalBytes: 100,
  kind: kind,
);

/// A coordinator whose native answers are given by hand, one per refresh.
class _Queue {
  _Queue() {
    coordinator = DriveBackupCoordinator.forTest(
      eventStream: events.stream,
      snapshotLoader: () async => jobs,
      queueStatusLoader: () {
        if (!hold) return Future.value(_idle);
        final answer = Completer<DriveQueueStatus>();
        waiting.add(answer);
        return answer.future;
      },
    );
  }

  static final _idle = DriveQueueStatus(pausedReason: null, wifiOnly: true);
  final events = StreamController<DriveUploadEvent>(sync: true);
  final waiting = <Completer<DriveQueueStatus>>[];
  late final DriveBackupCoordinator coordinator;
  List<DriveUploadJobStatus> jobs = const [];
  bool hold = false;

  int get active => coordinator.queueSummaryNotifier.value.activeCount;
  void answer(int index) => waiting[index].complete(_idle);
  Future<void> dispose() async {
    coordinator.dispose();
    await events.close();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('upload count', () {
    test('a job that finishes during a refresh does not come back', () async {
      final queue = _Queue();
      addTearDown(queue.dispose);
      queue.jobs = [_job(DriveBackupState.uploading)];
      await queue.coordinator.ensureInitialized();
      expect(queue.active, 1);

      queue.hold = true;
      final refresh = queue.coordinator.refresh();
      await pumpEventQueue();
      queue.events.add(_event(DriveBackupState.done));
      expect(queue.active, 0);

      queue.answer(0);
      expect(await refresh, isTrue);
      expect(queue.active, 0);
      expect(
        queue.coordinator.allJobs.single.state,
        DriveBackupState.done,
      );
    });

    test('the post file task that ends last does not come back', () async {
      const id = 'post:xhs:p1';
      final queue = _Queue();
      addTearDown(queue.dispose);
      await queue.coordinator.ensureInitialized();
      // Post files never count on the button (build 204), so the task's own
      // state shows whether an old list brought it back.
      DriveBackupState state() => queue.coordinator.allJobs
          .firstWhere((job) => job.assetId == id)
          .state;

      // The first event of an unknown post task asks for the queue, twice.
      queue
        ..hold = true
        ..jobs = [_job(DriveBackupState.uploading, assetId: id, kind: 'post')];
      queue.events.add(
        _event(DriveBackupState.queued, assetId: id, kind: 'post'),
      );
      queue.events.add(
        _event(DriveBackupState.uploading, assetId: id, kind: 'post'),
      );
      await pumpEventQueue();
      queue.answer(0);
      await pumpEventQueue();
      expect(state(), DriveBackupState.uploading);
      expect(queue.active, 0);

      queue.events.add(
        _event(DriveBackupState.done, assetId: id, kind: 'post'),
      );
      expect(state(), DriveBackupState.done);
      expect(queue.active, 0);
      queue.answer(1);
      await pumpEventQueue();
      expect(state(), DriveBackupState.done);
      expect(queue.active, 0);
    });

    test('an older refresh that ends later is ignored', () async {
      final queue = _Queue();
      addTearDown(queue.dispose);
      queue.jobs = [_job(DriveBackupState.uploading)];
      await queue.coordinator.ensureInitialized();

      queue.hold = true;
      final older = queue.coordinator.refresh();
      await pumpEventQueue();
      // Removed without an event of its own, as a cloud delete does.
      queue.jobs = const [];
      final newer = queue.coordinator.refresh();
      await pumpEventQueue();
      queue.answer(1);
      expect(await newer, isTrue);
      expect(queue.active, 0);
      queue.answer(0);
      expect(await older, isTrue);
      expect(queue.active, 0);
    });

    test('a job added by an event during a refresh is kept', () async {
      final queue = _Queue();
      addTearDown(queue.dispose);
      await queue.coordinator.ensureInitialized();

      queue.hold = true;
      final refresh = queue.coordinator.refresh();
      await pumpEventQueue();
      queue.events.add(_event(DriveBackupState.queued));
      expect(queue.active, 1);
      queue.answer(0);
      await refresh;
      expect(queue.active, 1);
    });

    test('a later refresh still corrects a state no event told', () async {
      final queue = _Queue();
      addTearDown(queue.dispose);
      queue.jobs = [_job(DriveBackupState.uploading)];
      await queue.coordinator.ensureInitialized();
      queue.events.add(_event(DriveBackupState.verifying));
      queue.jobs = [_job(DriveBackupState.done)];
      await queue.coordinator.refresh();
      expect(queue.active, 0);
    });
  });

  group('cover downloads', () {
    final png = base64Decode(
      'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGP4z8DwHwAFAAH/iZk9HQAAAABJRU5ErkJggg==',
    );
    final policy = MediaRequestPolicy(SiteRegistry.current.byId('instagram')!);
    final resource = policy
        .resourcesFor(
          MediaItem(
            type: 'image',
            url: 'https://scontent.cdninstagram.com/synthetic.jpg',
          ),
        )
        .first;
    const channel = MethodChannel('test/build203-thumbnails');
    late Directory root;

    setUp(() async {
      root = await Directory.systemTemp.createTemp('build203_thumbs_');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        final key = (call.arguments as Map?)?['key'];
        switch (call.method) {
          case 'thumbnailDirectory':
            return root.path;
          case 'thumbnailRead':
            final file = File('${root.path}/$key');
            return file.existsSync() ? file.path : null;
          case 'thumbnailAcquire':
            return true;
        }
        return null;
      });
      addTearDown(() async {
        messenger.setMockMethodCallHandler(channel, null);
        await root.delete(recursive: true);
      });
    });

    test('a refused address is asked once, until it may have changed', () async {
      var requests = 0;
      var now = DateTime(2026, 12, 24);
      final cache = SharedThumbnailCache(
        channel: channel,
        now: () => now,
        client: MockClient((_) async {
          requests++;
          return http.Response('', 403);
        }),
      );
      Future<void> load() => expectLater(
        cache.load(policy, resource, identity: 'cover'),
        throwsA(isA<ThumbnailRefusedException>()),
      );
      await load();
      expect(requests, 1, reason: 'a 403 is not worth a second try');
      await load();
      expect(requests, 1, reason: 'showing the cover again asks nobody');

      cache.forgetRefusals([resource.url]);
      await load();
      expect(requests, 2, reason: 'the user asked to try again');

      now = now.add(SharedThumbnailCache.refusalLifetime);
      await load();
      expect(requests, 3);
    });

    test('the next address of the same cover is still tried and stored', () async {
      final other = resource.atUrl(
        'https://scontent.cdninstagram.com/original.jpg',
      );
      final requests = <String>[];
      final cache = SharedThumbnailCache(
        channel: channel,
        client: MockClient((request) async {
          requests.add(request.url.path);
          return request.url.path == '/original.jpg'
              ? http.Response.bytes(png, 200)
              : http.Response('', 403);
        }),
      );
      await expectLater(
        cache.load(policy, resource, identity: 'cover'),
        throwsA(isA<ThumbnailRefusedException>()),
      );
      await cache.load(policy, other, identity: 'cover');
      // The stored file answers for the cover, whatever address is asked.
      final again = await cache.load(policy, resource, identity: 'cover');
      expect(again.bytes, png);
      expect(requests, ['/synthetic.jpg', '/original.jpg']);
    });

    test('an oversized picture is given up before it is read', () async {
      var requests = 0;
      var read = 0;
      final cache = SharedThumbnailCache(
        channel: channel,
        client: MockClient.streaming((_, _) async {
          requests++;
          return http.StreamedResponse(
            Stream.fromIterable(
              Iterable.generate(11, (_) {
                read++;
                return Uint8List(1024 * 1024);
              }),
            ),
            200,
            contentLength: 11 * 1024 * 1024,
          );
        }),
      );
      await expectLater(
        cache.load(policy, resource, identity: 'cover'),
        throwsA(isA<ThumbnailRefusedException>()),
      );
      expect(requests, 1);
      expect(read, lessThan(2));
    });

    test('an oversized picture of unknown length is downloaded once', () async {
      var requests = 0;
      final cache = SharedThumbnailCache(
        channel: channel,
        client: MockClient.streaming((_, _) async {
          requests++;
          return http.StreamedResponse(
            Stream.fromIterable(
              List.generate(11, (_) => Uint8List(1024 * 1024)),
            ),
            200,
          );
        }),
      );
      await expectLater(
        cache.load(policy, resource, identity: 'cover'),
        throwsA(isA<ThumbnailRefusedException>()),
      );
      expect(requests, 1);
    });

    test('a failure that can pass is retried and then stored', () async {
      final answers = [503, 429, 200];
      var requests = 0;
      final cache = SharedThumbnailCache(
        channel: channel,
        client: MockClient((_) async {
          final status = answers[requests++];
          return http.Response.bytes(status == 200 ? png : const [], status);
        }),
      );
      expect(
        (await cache.load(policy, resource, identity: 'cover')).bytes,
        png,
      );
      expect(requests, 3);
      await cache.load(policy, resource, identity: 'cover');
      expect(requests, 3);
    });
  });
}
