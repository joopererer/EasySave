import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:easysave/core/dev_log.dart';
import 'package:easysave/core/models.dart';
import 'package:easysave/services/download_manager.dart';
import 'package:easysave/services/image_format_preference.dart';
import 'package:easysave/services/preview_hd_cache.dart';
import 'package:easysave/services/thumbnail_diagnostics.dart';
import 'package:easysave/widgets/gallery_browser.dart';

final Uint8List _validPng1x1 = Uint8List.fromList([
  0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
  0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
  0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
  0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4, 0x89,
  0x00, 0x00, 0x00, 0x0A, 0x49, 0x44, 0x41, 0x54,
  0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00, 0x05, 0x00, 0x01,
  0x0D, 0x0A, 0x2D, 0xB4,
  0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44,
  0xAE, 0x42, 0x60, 0x82,
]);

class _FakeHttpClient extends http.BaseClient {
  _FakeHttpClient(this.handler);

  final Future<http.StreamedResponse> Function(http.BaseRequest request) handler;
  bool closed = false;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) => handler(request);

  @override
  void close() {
    closed = true;
    super.close();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    tempDir = await Directory.systemTemp.createTemp('preview_hd_test_');
    PreviewHdCache.instance.resetForTesting();
    PreviewHdCache.instance.cacheDirForTesting = () async => tempDir;
    PreviewHdCache.instance.formatPrefForTesting = ImageFormatPreference.compat;
  });

  tearDown(() async {
    PreviewHdCache.instance.resetForTesting();
    ThumbnailDiagnostics.instance.resetForTesting();
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  test('HD loader selects the exact primary candidate URL as planFiles', () async {
    final item = MediaItem(
      type: 'image',
      url: 'https://sns-img-bd.xhscdn.com/candidate_hd.png',
      fallbacks: const [
        'https://sns-img-bd.xhscdn.com/candidate_fallback.jpg',
      ],
    );
    final stubPost = ParsedPost(
      platform: 'xiaohongshu',
      id: 'post_1',
      url: '',
      author: PostAuthor(),
      items: [item],
    );
    final planned = planFiles(
      stubPost,
      const [0],
      (_, _, ext) => 'img.$ext',
      formatPref: ImageFormatPreference.compat,
    );

    Uri? requestedUri;
    PreviewHdCache.instance.httpClientForTesting = () => _FakeHttpClient((req) async {
      requestedUri = req.url;
      return http.StreamedResponse(Stream.value(_validPng1x1), 200);
    });

    final res = await PreviewHdCache.instance.loadHdImage(
      platform: 'xiaohongshu',
      postId: 'post_1',
      itemIndex: 0,
      item: item,
    );

    expect(res.entry, isNotNull);
    expect(requestedUri?.toString(), planned.first.urls.first);
    expect(res.entry!.width, 1);
    expect(res.entry!.height, 1);
  });

  test('cancelling token aborts in-flight HD request', () async {
    final item = MediaItem(
      type: 'image',
      url: 'https://sns-img-bd.xhscdn.com/slow_hd.png',
    );
    final completer = Completer<http.StreamedResponse>();
    late _FakeHttpClient client;
    PreviewHdCache.instance.httpClientForTesting = () {
      client = _FakeHttpClient((_) => completer.future);
      return client;
    };

    final token = PreviewHdCancelToken();
    final future = PreviewHdCache.instance.loadHdImage(
      platform: 'xiaohongshu',
      postId: 'post_cancel',
      itemIndex: 0,
      item: item,
      cancelToken: token,
    );

    await Future<void>.delayed(const Duration(milliseconds: 20));
    token.cancel();
    expect(client.closed, isTrue);

    if (!completer.isCompleted) {
      completer.completeError(const HttpException('closed'));
    }
    final res = await future;
    expect(res.cancelled, isTrue);
    expect(res.entry, isNull);
  });

  test('cache hit skips network and candidate mismatch misses cache', () async {
    const candidateA = 'https://sns-img-bd.xhscdn.com/hd_a.png';
    const candidateB = 'https://sns-img-bd.xhscdn.com/hd_b.png';
    final item = MediaItem(type: 'image', url: candidateA);

    int networkCalls = 0;
    PreviewHdCache.instance.httpClientForTesting = () => _FakeHttpClient((_) async {
      networkCalls++;
      return http.StreamedResponse(Stream.value(_validPng1x1), 200);
    });

    final first = await PreviewHdCache.instance.loadHdImage(
      platform: 'xiaohongshu',
      postId: 'post_hit',
      itemIndex: 0,
      item: item,
    );
    expect(first.entry, isNotNull);
    expect(networkCalls, 1);

    final second = await PreviewHdCache.instance.loadHdImage(
      platform: 'xiaohongshu',
      postId: 'post_hit',
      itemIndex: 0,
      item: item,
    );
    expect(second.entry, isNotNull);
    expect(networkCalls, 1);

    final hit = await PreviewHdCache.instance.lookupValidated(
      platform: 'xiaohongshu',
      postId: 'post_hit',
      itemIndex: 0,
      candidateUrl: candidateA,
    );
    expect(hit, isNotNull);

    final mismatch = await PreviewHdCache.instance.lookupValidated(
      platform: 'xiaohongshu',
      postId: 'post_hit',
      itemIndex: 0,
      candidateUrl: candidateB,
    );
    expect(mismatch, isNull);
  });

  test('LRU eviction enforces byte budget and TTL expires old entries', () async {
    var now = DateTime(2026, 12, 8, 12, 0, 0);
    PreviewHdCache.instance.clockForTesting = () => now;
    PreviewHdCache.instance.maxBytesForTesting = _validPng1x1.length * 2;
    PreviewHdCache.instance.maxAgeForTesting = const Duration(hours: 24);

    final k1 = PreviewHdCache.buildKey(
      platform: 'xiaohongshu',
      postId: 'p1',
      itemIndex: 0,
      candidateUrl: 'https://example.com/1.png',
    );
    final k2 = PreviewHdCache.buildKey(
      platform: 'xiaohongshu',
      postId: 'p1',
      itemIndex: 1,
      candidateUrl: 'https://example.com/2.png',
    );
    final k3 = PreviewHdCache.buildKey(
      platform: 'xiaohongshu',
      postId: 'p1',
      itemIndex: 2,
      candidateUrl: 'https://example.com/3.png',
    );

    await PreviewHdCache.instance.store(key: k1, bytes: _validPng1x1);
    now = now.add(const Duration(seconds: 1));
    await PreviewHdCache.instance.store(key: k2, bytes: _validPng1x1);
    now = now.add(const Duration(seconds: 1));
    // Touch k1 so k2 becomes least-recently-used.
    await PreviewHdCache.instance.lookupValidated(
      platform: 'xiaohongshu',
      postId: 'p1',
      itemIndex: 0,
      candidateUrl: 'https://example.com/1.png',
    );
    now = now.add(const Duration(seconds: 1));
    await PreviewHdCache.instance.store(key: k3, bytes: _validPng1x1);

    expect(
      await PreviewHdCache.instance.lookupValidated(
        platform: 'xiaohongshu',
        postId: 'p1',
        itemIndex: 0,
        candidateUrl: 'https://example.com/1.png',
      ),
      isNotNull,
    );
    expect(
      await PreviewHdCache.instance.lookupValidated(
        platform: 'xiaohongshu',
        postId: 'p1',
        itemIndex: 1,
        candidateUrl: 'https://example.com/2.png',
      ),
      isNull,
    );

    // Advance past 24h TTL.
    now = now.add(const Duration(hours: 25));
    expect(
      await PreviewHdCache.instance.lookupValidated(
        platform: 'xiaohongshu',
        postId: 'p1',
        itemIndex: 0,
        candidateUrl: 'https://example.com/1.png',
      ),
      isNull,
    );
  });

  test('ThumbnailDiagnostics emits drag_settle metrics', () async {
    DevLog.resetRecentForTesting();

    ThumbnailDiagnostics.instance.dragSettleStarted();
    ThumbnailDiagnostics.instance.noteCacheHit(key: 'k_hit');
    ThumbnailDiagnostics.instance.noteCacheMiss(key: 'k_miss');
    final req = ThumbnailDiagnostics.instance.begin('thumb_1');
    ThumbnailDiagnostics.instance.succeeded(req);
    ThumbnailDiagnostics.instance.dragSettleWindowReleased();

    await Future<void>.delayed(const Duration(milliseconds: 20));
    final lines = DevLog.recentLines(50);
    expect(
      lines.any(
        (l) =>
            l.contains('drag_settle') &&
            l.contains('visible=2') &&
            l.contains('mem_hit=1'),
      ),
      isTrue,
    );
  });

  testWidgets('GalleryBrowserPage shows corner loading badge while HD loads', (
    tester,
  ) async {
    final completer = Completer<http.StreamedResponse>();
    PreviewHdCache.instance.httpClientForTesting = () => _FakeHttpClient((_) => completer.future);

    await tester.pumpWidget(
      MaterialApp(
        home: GalleryBrowserPage(
          platform: 'xiaohongshu',
          title: 'test post',
          authorName: 'tester',
          postUrl: 'https://www.xiaohongshu.com/explore/post_ui',
          items: [
            GalleryBrowserItem(
              index: 0,
              type: 'image',
              url: 'https://sns-img-bd.xhscdn.com/hd.png',
              thumbnailUrl: 'https://sns-img-bd.xhscdn.com/low.jpg',
              cachePostId: 'post_ui',
              itemIndex: 0,
            ),
          ],
        ),
      ),
    );
    for (int i = 0; i < 5; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump();
    }

    expect(
      find.byKey(const ValueKey('preview_hd_loading')),
      findsOneWidget,
    );

    completer.complete(
      http.StreamedResponse(Stream.value(_validPng1x1), 200),
    );
    for (int i = 0; i < 30; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump();
      if (find.byKey(const ValueKey('preview_hd_loading')).evaluate().isEmpty) {
        break;
      }
    }
    await tester.pump(const Duration(milliseconds: 250));

    expect(
      find.byKey(const ValueKey('preview_hd_loading')),
      findsNothing,
    );
  });
}
