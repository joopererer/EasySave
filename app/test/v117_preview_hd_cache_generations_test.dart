import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:easysave/services/preview_hd_cache.dart';
import 'package:flutter/services.dart' show MissingPluginException;
import 'package:flutter_test/flutter_test.dart';

final _onePixel = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGNQYPj3HwADgAIeo/qJMgAAAABJRU5ErkJggg==',
);
final _twoPixels = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAIAAAABCAYAAAD0In+KAAAADklEQVR4nGNgZPj3H4QBDf8D/VpZxpQAAAAASUVORK5CYII=',
);
const _candidate = 'https://example.test/a.png';
const _other = 'https://example.test/b.png';

String _key(String candidate) => PreviewHdCache.buildKey(
  platform: 'xhs',
  postId: 'post',
  itemIndex: 1,
  candidateUrl: candidate,
);

Future<PreviewHdEntry?> _store(
  PreviewHdCache cache,
  Uint8List payload, {
  String candidate = _candidate,
}) => cache.store(
  key: _key(candidate),
  bytes: payload,
  platform: 'xhs',
  postId: 'post',
  itemIndex: 1,
  candidateUrl: candidate,
);

Future<PreviewHdLookupResult> _lookup(
  PreviewHdCache cache, {
  String candidate = _candidate,
}) => cache.lookupWithDiagnostics(
  platform: 'xhs',
  postId: 'post',
  itemIndex: 1,
  candidateUrl: candidate,
);

Future<int> _bytesUsed(Directory root) async {
  var bytes = 0;
  await for (final entity in root.list(recursive: true, followLinks: false)) {
    if (entity is File) bytes += await entity.length();
  }
  return bytes;
}

Future<bool> _writeFromIsolate(String root, String candidate) async {
  final cache = PreviewHdCache()
    ..maxBytesForTesting = 570
    ..cacheDirForTesting = () async => Directory(root);
  return await _store(cache, _onePixel, candidate: candidate) != null;
}

void main() {
  late Directory root;
  late Directory v2;
  late DateTime now;
  PreviewHdCache writer({int limit = PreviewHdCache.defaultMaxBytes}) =>
      PreviewHdCache()
        ..maxBytesForTesting = limit
        ..clockForTesting = (() => now)
        ..cacheDirForTesting = () async => root;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('preview_generations_');
    v2 = Directory('${root.path}/preview_hd_v2');
    now = DateTime.now();
  });

  tearDown(() async => root.delete(recursive: true));

  for (final firstIsWide in [false, true]) {
    test(
      'staged ${firstIsWide ? 'wide' : 'small'} image publishes after the other writer',
      () async {
        final first = writer();
        final second = writer();
        final staged = Completer<void>();
        final publish = Completer<void>();
        first.onDiskStageForTesting = (stage, _) async {
          if (stage != PreviewHdCacheStage.payloadStaged) return;
          staged.complete();
          await publish.future;
        };
        final earlier = firstIsWide ? _twoPixels : _onePixel;
        final later = firstIsWide ? _onePixel : _twoPixels;
        final pending = _store(first, earlier);
        try {
          await staged.future;
          final secondEntry = await _store(second, later);
          expect(secondEntry, isNotNull);
          final observed = (await _lookup(writer())).entry!;
          expect(observed.file.path, secondEntry!.file.path);
          expect(await observed.file.readAsBytes(), orderedEquals(later));
          expect(observed.width, firstIsWide ? 1 : 2);
        } finally {
          publish.complete();
          final committed = await pending;
          expect(committed, isNotNull);
        }

        final head = (await _lookup(writer())).entry!;
        expect(head.width, firstIsWide ? 2 : 1);
        expect(head.height, 1);
        expect(head.bytes, earlier.length);
        expect(await head.file.readAsBytes(), orderedEquals(earlier));
      },
    );
  }

  test(
    'failed publication leaves the preceding committed generation readable',
    () async {
      final prior = (await _store(writer(), _onePixel))!;
      final failing = writer()
        ..onDiskStageForTesting = (stage, _) async {
          if (stage == PreviewHdCacheStage.beforePublish) {
            throw const FileSystemException('test publication failure');
          }
        };
      expect(await _store(failing, _twoPixels), isNull);
      final hit = (await _lookup(writer())).entry!;
      expect(hit.file.path, prior.file.path);
      expect(await hit.file.readAsBytes(), orderedEquals(_onePixel));
    },
  );

  test(
    'checksum failure after a competing publish only retires the observed generation',
    () async {
      final prior = (await _store(writer(), _onePixel))!;
      final atValidation = Completer<void>();
      final proceed = Completer<void>();
      final delayed = writer()
        ..onDiskStageForTesting = (stage, _) async {
          if (stage != PreviewHdCacheStage.beforeValidate) return;
          atValidation.complete();
          await proceed.future;
        };
      final oldLookup = _lookup(delayed);
      try {
        await atValidation.future;
        final latest = (await _store(writer(), _twoPixels))!;
        final before = await prior.file.stat();
        final damaged = Uint8List.fromList(_onePixel)..[44] ^= 0x10;
        await prior.file.writeAsBytes(damaged, flush: true);
        await prior.file.setLastModified(
          before.modified.add(const Duration(seconds: 2)),
        );
        final after = await prior.file.stat();
        expect(after.size, before.size);
        expect(after.modified, isNot(before.modified));
        expect(await latest.file.readAsBytes(), orderedEquals(_twoPixels));
      } finally {
        proceed.complete();
        expect((await oldLookup).missReason, 'validate_failed');
      }

      expect(await prior.file.exists(), isFalse);
      final hit = (await _lookup(writer())).entry!;
      expect(await hit.file.readAsBytes(), orderedEquals(_twoPixels));
    },
  );

  test('same-size corruption invalidates a previously verified hit', () async {
    final reader = writer();
    final entry = (await _store(reader, _onePixel))!;
    expect((await _lookup(reader)).entry, isNotNull);
    final before = await entry.file.stat();
    final damaged = Uint8List.fromList(_onePixel)..[44] ^= 0x10;
    await entry.file.writeAsBytes(damaged, flush: true);
    await entry.file.setLastModified(
      before.modified.add(const Duration(seconds: 2)),
    );
    final after = await entry.file.stat();
    expect(after.size, before.size);
    expect(after.modified, isNot(before.modified));
    expect((await _lookup(reader)).missReason, 'validate_failed');
  });

  test(
    'an expiry sweep cannot retire a generation published after its snapshot',
    () async {
      final original = (await _store(writer(), _onePixel))!;
      now = now.add(const Duration(hours: 25));
      final snapshot = Completer<void>();
      final sweep = Completer<void>();
      final janitor = writer()
        ..onDiskStageForTesting = (stage, _) async {
          if (stage != PreviewHdCacheStage.maintenanceSnapshot) return;
          snapshot.complete();
          await sweep.future;
        };
      final pending = janitor.maintainDiskForTesting();
      try {
        await snapshot.future;
        expect(await _store(writer(), _twoPixels), isNotNull);
      } finally {
        sweep.complete();
        await pending;
      }
      expect(await original.file.exists(), isFalse);
      expect(
        await (await _lookup(writer())).entry!.file.readAsBytes(),
        orderedEquals(_twoPixels),
      );
    },
  );

  test(
    'old generations count toward capacity and are reaped after the grace period',
    () async {
      const budget = 1060;
      final cache = writer(limit: budget);
      final one = (await _store(cache, _onePixel))!;
      final two = (await _store(cache, _twoPixels))!;
      expect(await one.file.exists(), isTrue);
      expect(await two.file.exists(), isTrue);
      expect(await _store(cache, _onePixel), isNull);
      expect(await _bytesUsed(v2), lessThanOrEqualTo(budget));
      expect((await _lookup(cache)).entry!.file.path, two.file.path);
      now = now.add(const Duration(minutes: 2, seconds: 1));
      await cache.maintainDiskForTesting();
      expect(await one.file.exists(), isFalse);
      expect(await two.file.exists(), isTrue);
      expect(await _store(cache, _onePixel), isNotNull);
      expect(await _bytesUsed(v2), lessThanOrEqualTo(budget));
    },
  );

  test(
    'caps each key at two old generations even with spare global capacity',
    () async {
      final cache = writer();
      final first = (await _store(cache, _onePixel))!;
      final second = (await _store(cache, _twoPixels))!;
      final third = (await _store(cache, _onePixel))!;
      expect(await _store(cache, _twoPixels), isNull);
      for (final entry in [first, second, third]) {
        expect(await entry.file.exists(), isTrue);
      }
      now = now.add(const Duration(minutes: 2, seconds: 1));
      await cache.maintainDiskForTesting();
      expect(await first.file.exists(), isFalse);
      expect(await second.file.exists(), isFalse);
      expect(await third.file.exists(), isTrue);
      expect(await _store(cache, _twoPixels), isNotNull);
    },
  );

  test(
    'separate isolates cannot admit two staged images beyond capacity',
    () async {
      final path = root.path;
      final stored = await Future.wait([
        Isolate.run(() => _writeFromIsolate(path, _candidate)),
        Isolate.run(() => _writeFromIsolate(path, _other)),
      ]);
      // The second writer may evict an already published first writer. At the
      // admission boundary only one of the payloads and its manifest can exist.
      expect(stored, contains(true));
      expect(await _bytesUsed(v2), lessThanOrEqualTo(570));
      final hits = await Future.wait([
        _lookup(writer()),
        _lookup(writer(), candidate: _other),
      ]);
      expect(hits.where((hit) => hit.entry != null), hasLength(1));
    },
  );

  test(
    'legacy pairs miss and legacy reclamation leaves v2 data intact',
    () async {
      final legacy = await Directory('${root.path}/preview_hd').create();
      final legacyPayload = await File(
        '${legacy.path}/${_key(_candidate)}.bin',
      ).writeAsBytes(_onePixel);
      final legacyManifest = await File(
        '${legacy.path}/${_key(_candidate)}.json',
      ).writeAsString('{"bytes":70}');
      final cache = writer();
      expect((await _lookup(cache)).missReason, 'no_entry');
      expect(await legacyPayload.exists(), isTrue);

      final latest = (await _store(cache, _twoPixels))!;
      final old = now.subtract(const Duration(days: 2));
      await legacyPayload.setLastModified(old);
      await legacyManifest.setLastModified(old);
      await cache.maintainDiskForTesting();

      expect(await legacyPayload.exists(), isFalse);
      expect(await legacyManifest.exists(), isFalse);
      expect(await latest.file.readAsBytes(), orderedEquals(_twoPixels));
      expect((await _lookup(cache)).entry!.width, 2);
    },
  );

  test('an open cache recovers after the OS clears its directory', () async {
    final cache = writer();
    expect(await _store(cache, _onePixel), isNotNull);
    await v2.delete(recursive: true);

    expect((await _lookup(cache)).missReason, 'no_entry');
    final entry = await _store(cache, _twoPixels);
    expect(entry, isNotNull);
    expect((await _lookup(cache)).entry!.file.path, entry!.file.path);
  });

  test(
    'an unavailable cache directory behaves as a miss and can recover',
    () async {
      var available = false;
      final cache = writer()
        ..cacheDirForTesting = () async {
          if (!available) {
            throw MissingPluginException('test directory provider');
          }
          return root;
        };

      expect((await _lookup(cache)).missReason, 'lookup_error');
      available = true;
      expect(await _store(cache, _onePixel), isNotNull);
      expect((await _lookup(cache)).entry, isNotNull);
    },
  );
}
