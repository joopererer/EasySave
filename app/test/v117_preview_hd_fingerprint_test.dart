import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:easysave/services/preview_hd_cache.dart';
import 'package:flutter_test/flutter_test.dart';

const _candidate = 'https://example.test/hd.png';

Future<(bool, int)> _freshLookup(String path) async {
  var fullChecks = 0;
  final cache = PreviewHdCache()
    ..cacheDirForTesting = (() async => Directory(path))
    ..onDiskStageForTesting = (stage, _) async {
      if (stage == PreviewHdCacheStage.fullValidation) fullChecks++;
    };
  final hit = await cache.lookupValidated(
    platform: 'xhs',
    postId: 'cross',
    itemIndex: 1,
    candidateUrl: _candidate,
  );
  return (hit != null, fullChecks);
}

void main() {
  test(
    'fresh readers reuse publication fingerprint, recheck changed files and defer legacy cleanup',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'preview_fingerprint_',
      );
      addTearDown(() => root.delete(recursive: true));
      final writer = PreviewHdCache()..cacheDirForTesting = () async => root;
      final key = PreviewHdCache.buildKey(
        platform: 'xhs',
        postId: 'cross',
        itemIndex: 1,
        candidateUrl: _candidate,
      );
      final bytes = base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGNQYPj3HwADgAIeo/qJMgAAAABJRU5ErkJggg==',
      );
      final entry = (await writer.store(key: key, bytes: bytes))!;
      final path = root.path;
      final old = await File(
        '$path/preview_hd/old.img',
      ).create(recursive: true);
      expect(await Isolate.run(() => _freshLookup(path)), (true, 0));
      expect(await old.exists(), isTrue);
      await writer.maintainDiskForTesting();
      expect(await old.exists(), isFalse);
      final past = DateTime.now().subtract(const Duration(minutes: 5));
      await entry.file.setLastModified(past);
      expect(await Isolate.run(() => _freshLookup(path)), (true, 1));
      bytes[bytes.length - 1] ^= 1;
      await entry.file.writeAsBytes(bytes, flush: true);
      await entry.file.setLastModified(past);
      expect(await Isolate.run(() => _freshLookup(path)), (false, 1));
    },
  );
}
