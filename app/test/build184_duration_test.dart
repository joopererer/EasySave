import 'dart:async';
import 'dart:io';
import 'dart:convert';
import 'package:easysave/services/history_db.dart';
import 'package:easysave/widgets/history_cards.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'duration survives release and stale replies cannot replace existing metadata',
    () async {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
      SharedPreferences.setMockInitialValues({});
      final dir = Directory.systemTemp.createTempSync('duration184_');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/path_provider'),
            (_) async => dir.path,
          );
      HistoryDb.resetInstanceForTesting();
      final db = await HistoryDb.instance();
      for (final before in [true, false]) {
        final id = 'video$before';
        await db.upsert(
          HistoryRecord(
            platform: 'xhs',
            postId: id,
            postUrl: 'https://example.invalid/$id',
            authorName: 'a',
            title: 't',
            fileCount: 1,
            createdAt: DateTime.utc(2026, 12, 1),
            itemsJson: '[{"type":"video","url":"test.mp4","width":320}]',
            files: [
              HistoryFile(
                itemIndex: 1,
                isImage: false,
                filename: 'test.mp4',
                savedAt: 1700000000000,
                mediaId: '401',
                status: FileStatus.found,
              ),
            ],
          ),
        );
        Future<HistoryRecord> read() async =>
            (await db.getByPostId(id, platform: 'xhs'))!;
        final local = await read();
        if (before) {
          await db.saveVideoDuration(local, local.files.single, 18000);
        }
        await db.markFilesFreed(
          local.id!,
          driveFileIdsByFileKey: {'1_false': 'movie'},
        );
        await db.saveVideoDuration(local, local.files.single, 90000);
        final cloud = await read();
        await db.saveVideoDuration(cloud, cloud.files.single, 27000);
        final result = await read();
        expect(
          videoDurationLabel(coverItemFor(result)),
          before ? '0:18' : '0:27',
        );
        expect(jsonDecode(result.itemsJson!)[0]['width'], 320);
        expect(result.files.single.status, FileStatus.cloudOnly);
      }
      await Future<void>.delayed(const Duration(milliseconds: 350));
      HistoryDb.resetInstanceForTesting();
    },
  );

  test(
    'delayed duration merges concurrent item updates and preserves a new post',
    () async {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
      SharedPreferences.setMockInitialValues({});
      final dir = Directory.systemTemp.createTempSync(
        'duration184_concurrent_',
      );
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/path_provider'),
            (_) async => dir.path,
          );
      await HistoryDb.resetInstanceForTesting();
      final db = await HistoryDb.instance();
      HistoryRecord post(String id, String title, int width) => HistoryRecord(
        platform: 'xhs',
        postId: id,
        title: title,
        postUrl: 'https://example.invalid/$id',
        createdAt: DateTime.utc(2026, 12, 1),
        fileCount: 2,
        itemsJson: jsonEncode([
          for (final n in [1, 2])
            {
              'type': 'video',
              'url': '${id}_$n.mp4',
              'width': width,
              'extra': title,
            },
        ]),
        files: [
          for (final n in [1, 2])
            HistoryFile(
              itemIndex: n,
              filename: '${id}_$n.mp4',
              isImage: false,
              savedAt: 1700000000000,
              status: FileStatus.found,
              mediaId: '$id-$n',
            ),
        ],
      );
      Future<HistoryRecord> read(String id) async =>
          (await db.getByPostId(id, platform: 'xhs'))!;
      await db.upsert(post('existing', 'old', 320));
      final snapshot = await read('existing');
      final reply = Completer<int>();
      final pending = reply.future.then(
        (ms) => db.saveVideoDuration(snapshot, snapshot.files.first, ms),
      );
      // Another writer commits metadata while the duration request is in flight.
      await db.upsert(post('existing', 'updated', 640));
      reply.complete(18000);
      // Two independent patches of the same JSON column must both survive.
      await Future.wait<void>([
        pending,
        db.saveVideoDuration(snapshot, snapshot.files.last, 27500),
        db.upsert(post('newpost', 'inserted', 800)).then<void>((_) {}),
      ]);
      final updated = await read('existing');
      expect(updated.title, 'updated');
      final items = jsonDecode(updated.itemsJson!) as List;
      expect(items.map((item) => item['duration']), [18, 27.5]);
      expect(items.map((item) => item['width']), [640, 640]);
      expect(items.map((item) => item['extra']), ['updated', 'updated']);
      final inserted = await read('newpost');
      expect(inserted.title, 'inserted');
      expect(jsonDecode(inserted.itemsJson!)[0]['width'], 800);
      await Future<void>.delayed(const Duration(milliseconds: 350));
      await HistoryDb.resetInstanceForTesting();
    },
  );
}
