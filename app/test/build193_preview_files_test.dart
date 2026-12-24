import 'dart:async';
import 'dart:io';

import 'package:easysave/services/preview_files.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

class _Storage extends PreviewStorage {
  final files = <File>{};
  final parked = <File>{};
  var _next = 0;

  @override
  Future<File> acquire() async {
    final file = File('preview-${_next++}');
    files.add(file);
    return file;
  }

  @override
  Future<void> park(File file) async => parked.add(file);

  @override
  Future<bool> reuse(File file) async {
    parked.remove(file);
    return files.contains(file);
  }

  @override
  Future<void> delete(File file) async => files.remove(file);
}

void main() {
  late _Storage storage;
  late PreviewFiles previews;
  var downloads = 0;

  Future<void> download(
    File file,
    http.Client client,
    void Function(int) report,
  ) async {
    downloads++;
    report(100);
  }

  setUp(() {
    downloads = 0;
    storage = _Storage();
    previews = PreviewFiles(storage: storage)..openSession();
  });

  test('opening the same video again reuses its file', () async {
    final first = previews.lease('a', download);
    final file = await first.file;
    first.release();
    await pumpEventQueue();
    expect(storage.parked, {file});

    final again = previews.lease('a', download);
    expect(await again.file, file);
    expect(downloads, 1);
    expect(storage.parked, isEmpty);
  });

  test('two players of one video share a single download', () async {
    final gate = Completer<void>();
    final seen = <int>[];
    Future<void> slow(
      File file,
      http.Client client,
      void Function(int) report,
    ) async {
      downloads++;
      report(40);
      await gate.future;
    }

    final first = previews.lease('a', slow);
    await pumpEventQueue();
    final second = previews.lease('a', slow, onProgress: seen.add);
    expect(seen, [40]);
    first.release();
    gate.complete();
    await second.file;
    expect(downloads, 1);
    expect(storage.files, hasLength(1));
  });

  test('switching to another item deletes the previous file', () async {
    final first = previews.lease('a', download);
    await first.file;
    // Still playing: the file goes away as soon as the player lets go.
    previews.keepOnly('b');
    expect(storage.files, hasLength(1));
    first.release();
    await pumpEventQueue();
    expect(storage.files, isEmpty);
  });

  test('closing the preview deletes what it kept', () async {
    final lease = previews.lease('a', download);
    await lease.file;
    lease.release();
    await pumpEventQueue();
    expect(storage.files, hasLength(1));
    previews.closeSession();
    await pumpEventQueue();
    expect(storage.files, isEmpty);
  });

  test('leaving while loading stops the download and leaves no file', () async {
    final gate = Completer<void>();
    final lease = previews.lease<int>('a', (file, client, report) async {
      await gate.future;
      throw http.ClientException('closed');
    });
    final result = expectLater(
      lease.file,
      throwsA(isA<http.ClientException>()),
    );
    await pumpEventQueue();
    lease.release();
    gate.complete();
    await result;
    await pumpEventQueue();
    expect(storage.files, isEmpty);
  });

  test('a reclaimed or broken file is downloaded again', () async {
    var lease = previews.lease('a', download);
    await lease.file;
    lease.release();
    await pumpEventQueue();
    storage.files.clear();
    lease = previews.lease('a', download);
    await lease.file;
    expect(downloads, 2);

    lease.release(discard: true);
    await pumpEventQueue();
    expect(storage.files, isEmpty);
    await previews.lease('a', download).file;
    expect(downloads, 3);
  });
}
