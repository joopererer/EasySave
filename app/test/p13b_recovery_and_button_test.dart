import 'package:easysave/services/download_manager.dart';
import 'package:easysave/services/download_status_display.dart';
import 'package:flutter_test/flutter_test.dart';

DownloadJob _makeJob(int index, JobState state) => DownloadJob(
      key: 'b1-$index',
      label: 'img_$index',
      filename: 'img_$index.jpg',
      urls: ['https://example.com/$index.jpg'],
      isImage: true,
      itemIndex: index,
    )..state = state;

void main() {
  test('partial 9-item batch with 4 done and 5 paused does not resolve as done', () {
    final batch = DownloadBatch(
      batchId: 'background-1795847694504600-1',
      album: 'EasySave',
      postUrl: 'https://www.xiaohongshu.com/explore/6b09389c000000001c0304d8',
      platform: 'xhs',
      postId: '6b09389c000000001c0304d8',
      source: DownloadBatch.sourceBackground,
      jobs: [
        for (int i = 0; i < 4; i++) _makeJob(i, JobState.done),
        for (int i = 4; i < 9; i++) _makeJob(i, JobState.paused),
      ],
    );

    final status = resolveDownloadStatus(batch: batch);
    expect(status.kind, isNot(DownloadStatusKind.done));
    expect(status.kind, DownloadStatusKind.interrupted);
    expect(status.label, isNot(contains('全部完成')));
  });

  test('partial 9-item batch with 4 done and 5 canceled does not resolve as done', () {
    final batch = DownloadBatch(
      batchId: 'background-1795847694504600-1',
      album: 'EasySave',
      postUrl: 'https://www.xiaohongshu.com/explore/6b09389c000000001c0304d8',
      platform: 'xhs',
      postId: '6b09389c000000001c0304d8',
      source: DownloadBatch.sourceBackground,
      jobs: [
        for (int i = 0; i < 4; i++) _makeJob(i, JobState.done),
        for (int i = 4; i < 9; i++) _makeJob(i, JobState.canceled),
      ],
    );

    final status = resolveDownloadStatus(batch: batch);
    expect(status.kind, isNot(DownloadStatusKind.done));
    expect(status.label, isNot(contains('全部完成')));
  });

  test('9-item batch with all 9 done resolves as done', () {
    final batch = DownloadBatch(
      batchId: 'background-1795847694504600-1',
      album: 'EasySave',
      postUrl: 'https://www.xiaohongshu.com/explore/6b09389c000000001c0304d8',
      platform: 'xhs',
      postId: '6b09389c000000001c0304d8',
      source: DownloadBatch.sourceBackground,
      jobs: [
        for (int i = 0; i < 9; i++) _makeJob(i, JobState.done),
      ],
    );

    final status = resolveDownloadStatus(batch: batch);
    expect(status.kind, DownloadStatusKind.done);
  });
}

