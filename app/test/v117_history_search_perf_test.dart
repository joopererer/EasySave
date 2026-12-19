@Tags(['perf'])
library;

import 'dart:io';

import 'package:easysave/services/history_db.dart';
import 'package:easysave/services/history_search.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final enabled = Platform.environment['EASYSAVE_RUN_PERF'] == '1';
  test(
    'single indexed search of 5000 posts takes under 50ms',
    () {
      final records = List.generate(
        5000,
        (i) => HistoryRecord(
          platform: 'xhs',
          postId: 'post$i',
          postUrl: 'https://www.xiaohongshu.com/explore/post$i',
          title: '城市散步 第 $i 天 ${i % 100 == 0 ? 'Weekend' : '日常'}',
          caption: '介绍路线与拍摄地点 #徒步[话题]#',
          authorName: '作者 $i',
          fileCount: 1,
          createdAt: DateTime(2026, 12, 1),
          files: [
            HistoryFile(
              filename: '照片_${i}_original.jpg',
              savedAt: 1,
              itemIndex: 2,
              isImage: true,
            ),
          ],
        ),
      );
      final index = HistorySearchIndex(records, const HistoryTagCatalog());
      index.search('warmup');
      final watch = Stopwatch()..start();
      final results = index.search('ＷＥＥＫＥＮＤ');
      watch.stop();
      debugPrint('5000-post search: ${watch.elapsedMicroseconds} µs');
      expect(results, hasLength(50));
      expect(
        watch.elapsedMicroseconds,
        lessThan(50000),
        reason: 'single query: ${watch.elapsed}',
      );
    },
    skip: enabled ? false : 'Set EASYSAVE_RUN_PERF=1 to run the benchmark.',
  );
}
