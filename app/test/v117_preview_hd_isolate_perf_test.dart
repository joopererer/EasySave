@Tags(['perf'])
library;

import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:easysave/services/preview_hd_cache.dart';
import 'package:flutter_test/flutter_test.dart';

const _url = 'https://example.test/isolated.png';

Future<(int, int)> _measure(String path) async {
  final cache = PreviewHdCache()
    ..cacheDirForTesting = () async => Directory(path);
  Future<int> hit() async {
    final timer = Stopwatch()..start();
    final entry = await cache.lookupValidated(
      platform: 'xhs',
      postId: 'isolated',
      itemIndex: 1,
      candidateUrl: _url,
    );
    timer.stop();
    if (entry == null || entry.bytes != 2097152) {
      throw StateError('unexpected cache miss');
    }
    return timer.elapsedMicroseconds;
  }

  return (await hit(), await hit());
}

void main() {
  test(
    'cross-isolate preview hits with and without legacy files',
    () async {
      final root = await Directory.systemTemp.createTemp('preview_isolate_');
      addTearDown(() => root.delete(recursive: true));
      final writer = PreviewHdCache()..cacheDirForTesting = () async => root;
      final bytes = Uint8List(2097152);
      final png = base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGNQYPj3HwADgAIeo/qJMgAAAABJRU5ErkJggg==',
      );
      bytes.setAll(0, png);
      final key = PreviewHdCache.buildKey(
        platform: 'xhs',
        postId: 'isolated',
        itemIndex: 1,
        candidateUrl: _url,
      );
      final entry = await writer.store(key: key, bytes: bytes);
      expect(entry, isNotNull);
      final path = root.path;
      final legacy = await Directory('$path/preview_hd').create();
      for (final pairs in [0, 300]) {
        for (var i = 0; i < pairs; i++) {
          final id = i.toRadixString(16).padLeft(64, '0');
          for (final ext in ['bin', 'json']) {
            await File('${legacy.path}/$id.$ext').create();
          }
        }
        final first = <int>[];
        final warm = <int>[];
        for (var i = 0; i < 21; i++) {
          final result = await Isolate.run(() => _measure(path));
          first.add(result.$1);
          warm.add(result.$2);
        }
        first.sort();
        warm.sort();
        // ignore: avoid_print
        print(
          'HD_BENCH pairs=$pairs n=21 first_us=${first[10]} p95_us=${first[19]} warm_us=${warm[10]}',
        );
      }
    },
    skip: Platform.environment['EASYSAVE_RUN_PERF'] != '1',
  );
}
