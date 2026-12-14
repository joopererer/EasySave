import 'dart:convert';
import 'dart:io';
import 'package:easysave/services/preview_hd_cache.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('native decode failure retires only the observed generation', () async {
    final root = await Directory.systemTemp.createTemp('native_decode_');
    addTearDown(() => root.delete(recursive: true));
    final cache = PreviewHdCache()..cacheDirForTesting = () async => root;
    const url = 'https://a.cdninstagram.com/123_456.jpg';
    final key = PreviewHdCache.buildKey(
      platform: 'instagram',
      postId: 'test',
      itemIndex: 1,
      candidateUrl: url,
    );
    Future<PreviewHdEntry> publish() async => (await cache.store(
      key: key,
      platform: 'instagram',
      postId: 'test',
      itemIndex: 1,
      candidateUrl: url,
      bytes: base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGNQYPj3HwADgAIeo/qJMgAAAABJRU5ErkJggg==',
      ),
    ))!;
    Future<PreviewHdEntry?> lookup() => cache.lookupValidated(
      platform: 'instagram',
      postId: 'test',
      itemIndex: 1,
      candidateUrl: url,
    );
    final old = await publish();
    final current = await publish();
    expect(old.file.path, isNot(current.file.path));
    await cache.discardUndecodable(old);
    expect(await old.file.exists(), isFalse);
    expect((await lookup())!.file.path, current.file.path);
    await cache.discardUndecodable(old);
    expect((await lookup())!.file.path, current.file.path);
    await cache.discardUndecodable(current);
    expect(await lookup(), isNull);
    expect(await current.file.exists(), isFalse);
    expect((await publish()).file.path, isNot(current.file.path));
  });
}
