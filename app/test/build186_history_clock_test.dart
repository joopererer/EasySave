import 'package:easysave/core/monotonic_clock.dart';
import 'package:easysave/services/download_manager.dart';
import 'package:easysave/services/history_db.dart';
import 'package:easysave/services/transfer_client.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const tick = 1700000000000000;
  late HistoryDb db;

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() async {
    MonotonicClock.setClockForTesting(() => tick);
    await HistoryDb.resetInstanceForTesting();
    db = await HistoryDb.instance(dbPath: ':memory:');
    await db.clear();
  });

  tearDown(() async {
    MonotonicClock.setClockForTesting(null);
    await HistoryDb.resetInstanceForTesting();
  });

  DownloadBatch batch(int item) => DownloadBatch(
    batchId: 'batch-$item',
    album: 'EasySave',
    platform: 'xhs',
    postId: 'post',
    postUrl: 'https://example.invalid/post',
    jobs: [
      DownloadJob(
          key: 'job-$item',
          label: 'image',
          filename: 'image_$item.jpg',
          urls: ['https://example.invalid/image'],
          isImage: true,
          itemIndex: item,
        )
        ..state = JobState.done
        ..saved = true
        ..mediaId = 'media-$item',
    ],
  );

  Future<HistoryRecord> stored() async => (await db.getByPostId('post'))!;

  test(
    'a fixed tick orders deletion, new save and stale batch delivery',
    () async {
      await writeBatchHistory(db, batch(1), recovered: false);
      final old = batch(2);
      final snapshot = old.toJson();
      await db.delete((await stored()).id!);
      final fresh = batch(3);
      expect(fresh.startedAt, old.startedAt + 2);
      await writeBatchHistory(db, fresh, recovered: false);
      expect((await stored()).isDeleted, isFalse);
      expect((await stored()).savedFiles.single.itemIndex, 3);

      final late = DownloadBatch.fromJson(snapshot);
      expect(late.startedAt, old.startedAt);
      await writeBatchHistory(db, late, recovered: false);
      expect((await stored()).files.map((f) => f.itemIndex), [3]);
    },
  );

  test(
    'Drive restores keep enqueue order within a millisecond and across retries',
    () async {
      const channel = MethodChannel('test/clock186');
      final client = TransferClient(methodChannel: channel);
      final starts = <int>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            final rows = (call.arguments as List).cast<Map>();
            final times = rows
                .map((row) => row['restoreStartedAtMicros'] as int)
                .toSet();
            starts.add(times.single);
            return ['job'];
          });
      Future<void> enqueue() async {
        await client.enqueueDriveRestore([
          {'role': 'main'},
          {'role': 'live_video'},
        ]);
      }

      Future<bool> restore(int? micros, {int ms = tick ~/ 1000}) {
        final snap = TransferJobSnapshot.fromMap({
          'createdAt': ms,
          if (micros != null) 'restoreStartedAtMicros': micros,
        });
        return db.recordDriveRestore(
          platform: 'xhs',
          postId: 'post',
          assetId: 'xhs:post#1:main',
          driveFileId: 'drive-file',
          mediaId: 'restored',
          filename: 'image_1.jpg',
          startedAt: snap.createdAt,
          startedAtMicros: snap.restoreStartedAtMicros,
        );
      }

      await writeBatchHistory(db, batch(1), recovered: false);
      await enqueue();
      await db.delete((await stored()).id!, preserveFilesAsDeleted: true);
      await enqueue();
      expect(starts.last, starts.first + 2);
      expect(await restore(starts.first, ms: tick ~/ 1000 + 1), isFalse);
      expect(await restore(starts.first + 1), isFalse);
      expect(await restore(null), isFalse);
      expect(await restore(starts.last), isTrue);
      expect((await stored()).savedFiles.single.mediaId, 'restored');
      expect(await restore(null, ms: tick ~/ 1000 + 1), isTrue);
    },
  );

  test('a backwards wall clock cannot reverse batch order', () {
    var now = tick;
    MonotonicClock.setClockForTesting(() => now);
    expect(MonotonicClock.nowMicros(), tick);
    now -= 1000;
    expect(MonotonicClock.nowMicros(), tick + 1);
    now += 2000;
    expect(MonotonicClock.nowMicros(), tick + 1000);
  });
}
