import 'dart:io';
import 'package:easysave/background/background_entry.dart'
    show nativeDownloadTags;
import 'package:easysave/core/dev_log.dart';
import 'package:easysave/services/download_manager.dart';
import 'package:easysave/services/history_db.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'native selection reaches history and logs only counts even on no-op',
    () async {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
      final dir = await Directory.systemTemp.createTemp('tag_log_');
      final path = '${dir.path}/test.db';
      final db = await HistoryDb.instance(dbPath: path);
      addTearDown(() async {
        await (await openDatabase(path)).close();
        HistoryDb.resetInstanceForTesting();
        await dir.delete(recursive: true);
      });
      final tag = await db.createHistoryTag('privateTag');
      final start = DevLog.totalLines;
      for (final n in [1, 2, 3]) {
        final b = DownloadBatch(
          batchId: 'b$n',
          album: '',
          postUrl: '',
          platform: 'xhs',
          postId: 'a',
          jobs: [
            DownloadJob(
                key: 'key',
                label: '',
                filename: 'a.jpg',
                urls: [],
                isImage: true,
                itemIndex: 1,
              )
              ..saved = true
              ..state = JobState.done
              ..mediaId = '1',
          ],
        )..pendingTags = nativeDownloadTags(n == 3 ? [] : [tag.id], [tag.id]);
        final restored = DownloadBatch.fromJson(b.toJson());
        await writeBatchHistory(db, restored, recovered: false);
        restored.historyWritten = true;
        await restored.settleTags(database: db);
        expect((await db.readTagCatalog()).byPost['xhs:a']!.single.id, tag.id);
      }
      final logs = DevLog.linesInRange(
        start,
        DevLog.totalLines,
      ).where((l) => l.contains('download_tags applied=')).toList();
      expect(logs, hasLength(3));
      expect(
        logs[0],
        endsWith('applied=1 unchanged=0 skipped=0 reason=applied'),
      );
      expect(
        logs[1],
        endsWith('applied=0 unchanged=1 skipped=0 reason=unchanged'),
      );
      expect(logs[2], endsWith('applied=0 unchanged=0 skipped=0 reason=none'));
      expect(logs.join(), isNot(contains('privateTag')));
    },
  );
}
