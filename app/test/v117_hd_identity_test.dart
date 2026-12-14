import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:easysave/core/dev_log.dart';
import 'package:easysave/core/models.dart';
import 'package:easysave/services/image_format_preference.dart';
import 'package:easysave/services/preview_hd_cache.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

const a =
    'https://a.cdninstagram.com/v1/123_456_n.jpg?oh=secret&oe=123&stp=s1080&ccb=gate';
const b =
    'https://b.fbcdn.net/v2/123_456_n.jpg?stp=s1080&oh=rotated&oe=456&_nc_ht=host';
final png = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGNQYPj3HwADgAIeo/qJMgAAAABJRU5ErkJggg==',
);
String key(
  String url, {
  String site = 'instagram',
  String post = 'post',
  int index = 1,
}) => PreviewHdCache.buildKey(
  platform: site,
  postId: post,
  itemIndex: index,
  candidateUrl: url,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'IG ignores routing and signatures but isolates variants, photos, slots and posts',
    () {
      expect(key(a), key(b));
      for (final other in [
        key(b.replaceFirst('s1080', 's320')),
        key(b.replaceFirst('123_456', '123_457')),
        key(b, index: 2),
        key(b, post: 'other'),
        key(b, site: 'x'),
      ]) {
        expect(other, isNot(key(a)));
      }
      expect(
        key(a),
        isNot(sha256.convert(utf8.encode('instagram|post|1|$a')).toString()),
      );
    },
  );
  test('XHS signed prefixes rotate, four processing variants stay separate', () {
    const token = 'notes/abc';
    const bare = 'https://sns-img-bd.xhscdn.com/$token';
    const signed =
        'https://sns-img-qc.xhscdn.com/20261214/0123456789abcdef0123456789abcdef/$token';
    for (final site in ['xhs', 'xiaohongshu']) {
      final keys = <String>{};
      for (final suffix in [
        '',
        '!nd_prv_wlteh_webp_3',
        '?imageView2/format/jpg',
        '?imageView2/format/jpg/q/100',
      ]) {
        final expected = key('$bare$suffix', site: site);
        keys.add(expected);
        expect(key('$signed$suffix', site: site), expected);
      }
      expect(keys, hasLength(4));
      expect(key('$bare?sign=volatile', site: site), key(bare, site: site));
      expect(key('${bare}2', site: site), isNot(key(bare, site: site)));
    }
  });
  test('X and TikTok preserve every query parameter', () {
    for (final site in ['x', 'tiktok']) {
      expect(
        key(a, site: site),
        isNot(key(a.replaceFirst('secret', 'changed'), site: site)),
      );
    }
  });
  late Directory root;
  late PreviewHdCache cache;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('hd_v3_');
    cache = PreviewHdCache();
    cache.cacheDirForTesting = () async => root;
    cache.formatPrefForTesting = ImageFormatPreference.compat;
    DevLog.resetRecentForTesting();
  });
  tearDown(() async {
    await root.delete(recursive: true);
  });
  test(
    'refreshed parse reuses HD bytes, logs only changed names; save sees same hit',
    () async {
      var count = 0;
      cache.httpClientForTesting = () => MockClient((request) async {
        count++;
        return http.Response.bytes(png, 200);
      });
      Future<PreviewHdLoadResult> load(String url) => cache.loadHdImage(
        platform: 'instagram',
        postId: 'post',
        itemIndex: 1,
        item: MediaItem(type: 'image', url: url),
      );
      final first = await load(a);
      expect(first.entry, isNotNull);
      final next = await load(b);
      expect(next.entry?.file.path, first.entry!.file.path);
      expect(count, 1);
      expect(
        (await cache.lookupValidated(
          platform: 'instagram',
          postId: 'post',
          itemIndex: 1,
          candidateUrl: b,
        ))?.key,
        key(a),
      );
      final logs = DevLog.recentLines(
        30,
      ).where((l) => l.contains('hd_')).join('\n');
      expect(logs, contains('changed_params=_nc_ht,ccb,oe,oh'));
      expect(
        logs,
        contains(
          RegExp(r'rule=ig_file source_id=[a-f0-9]{8} variant=[a-f0-9]{8}'),
        ),
      );
      for (final val in [
        'secret',
        'rotated',
        's1080',
        '123_456_n.jpg',
        'https://',
      ]) {
        expect(logs, isNot(contains(val)));
      }
      expect((await load(b.replaceFirst('s1080', 's320'))).entry, isNotNull);
      expect(count, 2);
    },
  );
  for (final site in ['x', 'tiktok']) {
    test('$site manifest explicitly binds exact URL', () async {
      final entry = await cache.store(
        key: key(a, site: site),
        bytes: png,
        platform: site,
        postId: 'post',
        itemIndex: 1,
        candidateUrl: a,
      );
      final file =
          await entry!.file.parent.parent
                  .list()
                  .where((e) => e.path.endsWith('.json'))
                  .single
              as File;
      final data =
          jsonDecode(await file.readAsString()) as Map<String, dynamic>;
      expect(data['identityRule'], 'exact');
      expect(data['sourceDigest'], sha256.convert(utf8.encode(a)).toString());
    });
  }
  for (final field in ['sourceDigest', 'identityRule']) {
    test('rejects altered $field and stores no raw URL', () async {
      final entry = await cache.store(
        key: key(a),
        bytes: png,
        platform: 'instagram',
        postId: 'post',
        itemIndex: 1,
        candidateUrl: a,
      );
      final dir = entry!.file.parent.parent;
      final file =
          await dir.list().where((e) => e.path.endsWith('.json')).single
              as File;
      final raw = await file.readAsString();
      expect(raw, isNot(contains('secret')));
      expect(raw, isNot(contains('123_456_n.jpg')));
      final data = jsonDecode(raw) as Map<String, dynamic>;
      expect(data['identityRule'], 'ig_file');
      expect(
        data['sourceDigest'],
        sha256.convert(utf8.encode('123_456_n.jpg')).toString(),
      );
      data[field] = field == 'sourceDigest' ? '0' * 64 : 'exact';
      await file.writeAsString(jsonEncode(data));
      final result = await cache.lookupWithDiagnostics(
        platform: 'instagram',
        postId: 'post',
        itemIndex: 1,
        candidateUrl: b,
      );
      expect(result.entry, isNull);
      expect(result.missReason, 'identity_mismatch');
    });
  }
}
