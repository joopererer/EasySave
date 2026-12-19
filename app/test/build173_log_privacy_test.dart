import 'dart:io';
import 'package:easysave/core/dev_log.dart';
import 'package:easysave/services/download_failure_snapshots.dart';
import 'package:easysave/services/shared_preview_cache.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('Dart matches the Android UTF-8 SHA-256 vectors', () {
    for (final entry in const {
      '': 'e3b0c442',
      'abc': 'ba7816bf',
      '69215707': '4c1f6cbd',
      'ＡＢＣ旅行': 'e76847f6',
      'AbC': '482e1ae7',
      ' abc ': '3eaf1941',
    }.entries) {
      expect(DevLog.shortHash(entry.key), entry.value);
    }
    expect(DevLog.scrub('post=69215707'), 'post=4c1f6cbd');
    expect(safeCacheLabel('69215707'), '4c1f6cbd');
  });

  test(
    'URL host survives while user info, paths, author names and query disappear',
    () {
      expect(
        DevLog.scrub('https://sns-webpic-qc.xhscdn.com/a/b?x=1'),
        'sns-webpic-qc.xhscdn.com',
      );
      final clean = DevLog.scrub(
        'authorName=Jane Doe url=HTTPS://user@site.test:8443/@Jane/abc?token=value#fragment',
      );
      expect(clean, 'author=<redacted> url=site.test');
    },
  );

  test(
    'view and export scrub legacy snapshots without changing their bytes',
    () async {
      final dir = await Directory.systemTemp.createTemp('log_privacy_');
      addTearDown(() async {
        DownloadFailureSnapshots.externalDirectoryForTesting = null;
        await dir.delete(recursive: true);
      });
      final source = File('${dir.path}/legacy.log');
      await source.writeAsString(
        '# batch=b platform=xhs post=69215707\n'
        '[CLIP] key=site.test/@Jane/69215707\n'
        '[ThumbLoad] key=xhs:69215707:1:thumb\n'
        'error=site.test/@Jane/69215707?token=value\n'
        'pairId=69215707#1-uuid author=Jane Doe\n',
      );
      final original = await source.readAsBytes();
      DownloadFailureSnapshots.externalDirectoryForTesting = Directory(
        '${dir.path}/out',
      );
      final viewed = await DownloadFailureSnapshots.load(source.path);
      final exported = await DownloadFailureSnapshots.exportToExternal(
        source.path,
      );
      expect(await File(exported!).readAsString(), viewed);
      expect(await source.readAsBytes(), original);
      expect(viewed, contains('post=4c1f6cbd'));
      expect(viewed, contains('error=site.test'));
      for (final raw in [
        '69215707',
        'Jane',
        'Doe',
        'uuid',
        'token=value',
        'site.test/',
      ]) {
        expect(viewed, isNot(contains(raw)));
      }
    },
  );
}
