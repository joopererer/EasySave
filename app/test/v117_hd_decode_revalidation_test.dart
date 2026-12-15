import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:easysave/core/dev_log.dart';
import 'package:easysave/services/preview_hd_cache.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const url = 'https://example.test/secret.jpg?secret=value';
  const platform = 'instagram';
  const postId = 'private-post';
  final key = PreviewHdCache.buildKey(
    platform: platform,
    postId: postId,
    itemIndex: 1,
    candidateUrl: url,
  );
  final bytes = base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGNQYPj3HwADgAIeo/qJMgAAAABJRU5ErkJggg==',
  );
  late Directory root;
  late PreviewHdCache cache;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('decode_recheck_');
    cache = PreviewHdCache()..cacheDirForTesting = () async => root;
  });
  tearDown(() async {
    cache.resetForTesting();
    await root.delete(recursive: true);
  });

  Future<PreviewHdEntry> publish() async => (await cache.store(
    key: key,
    bytes: bytes,
    platform: platform,
    postId: postId,
    itemIndex: 1,
    candidateUrl: url,
  ))!;
  Future<PreviewHdEntry?> lookup() => cache.lookupValidated(
    platform: platform,
    postId: postId,
    itemIndex: 1,
    candidateUrl: url,
  );

  test(
    'decoder overrides identical stamp and same length exactly once',
    () async {
      final entry = await publish();
      final corrupt = bytes.sublist(0)..[44] ^= 0x10;
      await entry.file.writeAsBytes(corrupt, flush: true);
      final stat = await entry.file.stat();
      expect(stat.size, bytes.length);
      // Simulate coarse filesystem timestamps deterministically, including
      // platforms where ctime cannot be restored by setLastModified.
      final manifest = await entry.file.parent.parent
          .list()
          .where((e) => e.path.endsWith('.json'))
          .cast<File>()
          .single;
      final meta =
          jsonDecode(await manifest.readAsString()) as Map<String, dynamic>;
      meta['stamp'] = [
        stat.modified.microsecondsSinceEpoch,
        stat.changed.microsecondsSinceEpoch,
      ];
      await manifest.writeAsString(jsonEncode(meta), flush: true);
      var validations = 0;
      cache.onDiskStageForTesting = (stage, _) async {
        if (stage == PreviewHdCacheStage.fullValidation) validations++;
      };
      final hit = (await lookup())!;
      expect(hit.file.path, entry.file.path);
      expect(validations, 0);
      await Future.wait([
        cache.discardUndecodable(hit),
        cache.discardUndecodable(hit),
      ]);
      expect(validations, 1);
      expect(
        DevLog.recentLines(1).single,
        endsWith(
          '[PREVIEW] hd_decode_failed key=${key.substring(0, 8)} check=invalid retired=true',
        ),
      );
      expect(await lookup(), isNull);
      expect(await entry.file.exists(), isFalse);
      expect((await publish()).file.path, isNot(entry.file.path));
    },
  );

  test('decoder bypasses memo while a newer generation publishes', () async {
    final entry = await publish();
    final stamp = (await entry.file.stat()).modified;
    await entry.file.setLastModified(
      stamp.subtract(const Duration(minutes: 1)),
    );
    final checking = Completer<void>();
    final resume = Completer<void>();
    var checks = 0;
    cache.onDiskStageForTesting = (stage, _) async {
      if (stage != PreviewHdCacheStage.fullValidation) return;
      if (++checks == 2) {
        checking.complete();
        await resume.future;
      }
    };
    final hit = (await lookup())!;
    expect(checks, 1);
    final failure = cache.discardUndecodable(hit);
    await Future.any([checking.future, failure]);
    expect(checking.isCompleted, isTrue);
    late PreviewHdEntry replacement;
    try {
      replacement = await publish();
    } finally {
      resume.complete();
    }
    await failure;
    expect(checks, 2);
    expect(await entry.file.exists(), isFalse);
    expect((await lookup())!.file.path, replacement.file.path);
  });
}
