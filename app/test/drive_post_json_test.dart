import 'dart:convert';

import 'package:easysave/services/drive_post_json.dart';
import 'package:easysave/services/history_db.dart';
import 'package:flutter_test/flutter_test.dart';

HistoryRecord _record({
  String platform = 'xhs',
  String postId = 'p1',
  required List<HistoryFile> files,
  String? itemsJson,
}) {
  return HistoryRecord(
    id: 1,
    platform: platform,
    postId: postId,
    postUrl: 'https://example.com/$postId',
    fileCount: files.length,
    createdAt: DateTime.fromMillisecondsSinceEpoch(1700000000000),
    files: files,
    authorName: 'alice',
    title: '标题',
    aiLabel: 'ai标签',
    itemsJson: itemsJson,
  );
}

void main() {
  test('PostJson carries schema, identity, metadata and per-file fields', () {
    final rec = _record(
      files: [
        HistoryFile(
          filename: 'a.jpg',
          savedAt: 1700000000000,
          mediaId: '101',
          status: FileStatus.found,
          itemIndex: 1,
          isImage: true,
          size: 1024,
          md5: 'aa',
        ),
        HistoryFile(
          filename: 'b.mp4',
          savedAt: 1700000001000,
          mediaId: '102',
          status: FileStatus.found,
          itemIndex: 2,
          isImage: false,
          size: 2048,
          md5: 'bb',
        ),
      ],
      itemsJson: '[{"type":"image","width":1200,"height":900}]',
    );

    final json = PostJson.build(rec, driveFileIdFor: (assetId) =>
        assetId == 'xhs:p1#1:main' ? 'driveFile_1' : null);

    expect(json['schema'], 1);
    expect(json['platform'], 'xhs');
    expect(json['postId'], 'p1');
    expect(json['sourceUrl'], 'https://example.com/p1');
    expect(json['title'], '标题');
    expect((json['author'] as Map)['name'], 'alice');
    expect(json['downloadedAt'], 1700000000000);
    expect(json['aiLabel'], 'ai标签');

    final files = json['files'] as List;
    expect(files.length, 2);

    final f1 = files.first as Map;
    expect(f1['itemIndex'], 1);
    expect(f1['role'], 'main');
    expect(f1['assetId'], 'xhs:p1#1:main');
    expect(f1['driveFileId'], 'driveFile_1');
    expect(f1['fileName'], 'a.jpg');
    expect(f1['mime'], 'image/jpeg');
    expect(f1['size'], 1024);
    expect(f1['md5'], 'aa');
    expect(f1['width'], 1200);
    expect(f1['height'], 900);

    final f2 = files[1] as Map;
    expect(f2['itemIndex'], 2);
    expect(f2['role'], 'main');
    expect(f2['assetId'], 'xhs:p1#2:main');
    expect(f2['driveFileId'], isNull); // unknown assetId -> no Drive file yet
    expect(f2['fileName'], 'b.mp4');
    expect(f2['mime'], 'video/mp4');
    expect(f2['size'], 2048);
    expect(f2['md5'], 'bb');
    expect(f2.containsKey('width'), isFalse);

    // No cookie / account / token.
    final text = jsonEncode(json);
    expect(text.contains('cookie'), isFalse);
    expect(text.contains('token'), isFalse);
    expect(text.contains('account'), isFalse);
  });
}
