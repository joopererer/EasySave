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
import 'package:easysave/services/history_db.dart';
import 'package:easysave/services/image_format_preference.dart';
import 'package:easysave/services/local_thumbnail_queue.dart';
import 'package:easysave/services/preview_hd_cache.dart';
import 'package:easysave/services/thumbnail_diagnostics.dart';
import 'package:easysave/services/transfer_client.dart';
import 'package:easysave/widgets/gallery_browser.dart';
import 'package:easysave/widgets/history_cards.dart';
import 'package:easysave/widgets/history_fast_scrollbar.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

Future<void> _waitUntil(
  bool Function() condition, {
  Duration timeout = const Duration(seconds: 3),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!condition() && DateTime.now().isBefore(deadline)) {
    await Future<void>.delayed(const Duration(milliseconds: 15));
  }
}

Future<void> _pumpUntilRunAsync(
  WidgetTester tester,
  bool Function() condition, {
  Duration timeout = const Duration(seconds: 3),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!condition() && DateTime.now().isBefore(deadline)) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 15)),
    );
    await tester.pump();
  }
}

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

class _FakeTransferClient extends TransferClient {
  final StreamController<TransferEvent> controller =
      StreamController<TransferEvent>.broadcast();
  final List<Map<String, dynamic>> enqueued = [];
  final List<List<String>> ackedHistory = [];

  @override
  Stream<TransferEvent> get events => controller.stream;

  @override
  Future<String> enqueueWithLocalSource({
    String? jobId,
    String direction = 'download',
    String category = 'image',
    String? batchId,
    String? pairId,
    String? fakePlan,
    String? url,
    Map<String, String>? headers,
    String? cookie,
    List<String>? allowedCookieDomains,
    List<Map<String, dynamic>>? policyHosts,
    String? mime,
    String? policyKey,
    Map<String, dynamic>? provenance,
    int? batchTotalCount,
    String? platform,
    String? postId,
    int? itemIndex,
    String? role,
    String? mediaId,
    required String localSourcePath,
  }) async {
    return enqueue(
      jobId: jobId,
      direction: direction,
      category: category,
      batchId: batchId,
      pairId: pairId,
      fakePlan: fakePlan,
      url: url,
      headers: headers,
      cookie: cookie,
      allowedCookieDomains: allowedCookieDomains,
      policyHosts: policyHosts,
      mime: mime,
      policyKey: policyKey,
      provenance: provenance,
      batchTotalCount: batchTotalCount,
      platform: platform,
      postId: postId,
      itemIndex: itemIndex,
      role: role,
      mediaId: mediaId,
      localSourcePath: localSourcePath,
    );
  }

  @override
  Future<String> enqueue({
    String? jobId,
    String direction = 'download',
    String category = 'image',
    String? batchId,
    String? pairId,
    String? fakePlan,
    String? url,
    Map<String, String>? headers,
    String? cookie,
    List<String>? allowedCookieDomains,
    List<Map<String, dynamic>>? policyHosts,
    String? mime,
    String? policyKey,
    Map<String, dynamic>? provenance,
    int? batchTotalCount,
    String? platform,
    String? postId,
    int? itemIndex,
    String? role,
    String? mediaId,
    String? localSourcePath,
  }) async {
    final id = jobId ?? 'job_${enqueued.length}';
    enqueued.add({
      'jobId': id,
      'url': url,
      'localSourcePath': localSourcePath,
      'itemIndex': itemIndex,
    });
    return id;
  }

  @override
  Future<bool> claimHistoryWrite(String batchId) async => true;

  @override
  Future<bool> ackHistoryWritten(
    List<String> jobIds, {
    List<Map<String, Object?>>? files,
    List<Map<String, Object?>>? posts,
  }) async {
    ackedHistory.add(jobIds);
    return true;
  }

  @override
  Future<List<TransferJobSnapshot>> queryHistoryPending() async => const [];

  final List<TransferJobSnapshot> snapshots = [];

  Future<List<TransferJobSnapshot>> querySnapshots() async => snapshots;

  void dispose() {
    controller.close();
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
    PaintingBinding.instance.imageCache.clear();
    if (await tempDir.exists()) {
      try {
        await tempDir.delete(recursive: true);
      } on FileSystemException {
        // Windows may briefly hold an image file handle after widget unmount.
      }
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
    final requestStarted = Completer<void>();
    late _FakeHttpClient client;
    PreviewHdCache.instance.httpClientForTesting = () {
      client = _FakeHttpClient((_) {
        if (!requestStarted.isCompleted) requestStarted.complete();
        return completer.future;
      });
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

    await requestStarted.future;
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
    // Two images and their v2 manifests fit; a third pair does not.
    PreviewHdCache.instance.maxBytesForTesting = 1040;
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

    await _waitUntil(
      () => DevLog.recentLines(50).any(
        (l) =>
            l.contains('drag_settle') &&
            l.contains('visible=2') &&
            l.contains('mem_hit=1'),
      ),
    );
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
    final requestStarted = Completer<void>();
    final loadFinished = Completer<void>();
    final completer = Completer<http.StreamedResponse>();
    PreviewHdCache.instance.httpClientForTesting = () => _FakeHttpClient((_) {
      if (!requestStarted.isCompleted) requestStarted.complete();
      return completer.future;
    });
    PreviewHdCache.instance.onLoadCompleteForTesting = (_) {
      if (!loadFinished.isCompleted) loadFinished.complete();
    };
    addTearDown(() {
      PreviewHdCache.instance.onLoadCompleteForTesting = null;
    });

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
    while (!requestStarted.isCompleted) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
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
    while (!loadFinished.isCompleted) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump();
    }
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));

    expect(
      find.byKey(const ValueKey('preview_hd_loading')),
      findsNothing,
    );
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  test('real parse -> GalleryBrowserItem -> hd_load -> startBatch hits cache & acks history', () async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    final dbDir = await Directory.systemTemp.createTemp('hd_reuse_db_');
    HistoryDb.resetInstanceForTesting();
    final db = await HistoryDb.instance(
      dbPath: '${dbDir.path}${Platform.pathSeparator}history.db',
    );
    HistoryDb.setInstanceForTesting(db);
    addTearDown(() async {
      HistoryDb.setInstanceForTesting(null);
      HistoryDb.resetInstanceForTesting();
      try {
        if (await dbDir.exists()) await dbDir.delete(recursive: true);
      } catch (_) {}
    });

    const hdUrl = 'https://sns-img-bd.xhscdn.com/real_flow_hd.png';
    const thumbUrl = 'https://sns-img-bd.xhscdn.com/real_flow_thumb.jpg';
    final post = ParsedPost(
      platform: 'xiaohongshu',
      id: 'post_real_flow',
      url: 'https://www.xiaohongshu.com/explore/post_real_flow',
      author: PostAuthor(name: 'tester'),
      items: [
        MediaItem(type: 'image', url: 'https://sns-img-bd.xhscdn.com/0.jpg'),
        MediaItem(
          type: 'image',
          url: hdUrl,
          thumbnailUrl: thumbUrl,
          fallbacks: const ['https://sns-img-bd.xhscdn.com/1_fallback.jpg'],
          downloadOrder: const [hdUrl],
        ),
      ],
    );

    PreviewHdCache.instance.httpClientForTesting = () => _FakeHttpClient(
      (_) async => http.StreamedResponse(Stream.value(_validPng1x1), 200),
    );

    // Simulate PreviewPage._viewFullscreen -> GalleryBrowserPage._scheduleHdWindow
    final browserItem = GalleryBrowserItem.fromMediaItem(
      post.items[1],
      index: 1,
      itemIndex: 2,
      cachePostId: post.id,
    );
    final hdRes = await PreviewHdCache.instance.loadHdImage(
      platform: post.platform,
      postId: post.id,
      itemIndex: browserItem.itemIndex,
      item: browserItem.toMediaItem(),
    );
    expect(hdRes.entry, isNotNull);

    final fakeClient = _FakeTransferClient();
    final dm = DownloadManager.instance;
    dm.transferClientForTesting = fakeClient;
    dm.useNewTransferPipelineForTesting = true;
    dm.prepareStartForTesting = () async {};
    addTearDown(() {
      dm.transferClientForTesting = null;
      dm.useNewTransferPipelineForTesting = null;
      dm.prepareStartForTesting = null;
      fakeClient.dispose();
    });

    DevLog.resetRecentForTesting();
    await dm.startBatch(
      post,
      const [1],
      album: 'EasySave',
      nameFor: (_, i, ext) => 'real_flow_$i.$ext',
    );
    expect(fakeClient.enqueued.length, 1);
    expect(
      fakeClient.enqueued.first['localSourcePath'],
      hdRes.entry!.file.path,
    );
    expect(fakeClient.enqueued.first['itemIndex'], 2);

    final logLines = DevLog.recentLines(50);
    expect(
      logLines.any((l) => l.contains('preview_reuse hit=1 miss=0')),
      isTrue,
    );

    // Simulate native TransferWorker completion for local_cache_reuse job
    final tJobId = fakeClient.enqueued.first['jobId'] as String;
    fakeClient.controller.add(
      TransferCompletedEvent(
        jobId: tJobId,
        mediaId: '999001',
        md5: '098f6bcd4621d373cade4e832627b4f6',
        title: 'real_flow_2.png',
        fileSize: _validPng1x1.length,
        relativePath: 'Pictures/EasySave/',
      ),
    );
    await _waitUntil(() => fakeClient.ackedHistory.isNotEmpty);
    expect(fakeClient.ackedHistory.isNotEmpty, isTrue);
  });

  testWidgets('CreatorCard 2x2 thumbnails resolve outer Scrollable and drag_settle visible > 0', (
    tester,
  ) async {
    DevLog.resetRecentForTesting();
    final outerController = ScrollController();
    addTearDown(outerController.dispose);

    ScrollableState? cellScrollable;
    final nowMs = DateTime(2026, 12, 8).millisecondsSinceEpoch;
    final record = HistoryRecord(
      id: 42,
      platform: 'xiaohongshu',
      postId: 'creator_post',
      postUrl: 'https://www.xiaohongshu.com/explore/creator_post',
      title: 't',
      authorName: 'creator',
      fileCount: 4,
      createdAt: DateTime(2026, 12, 8),
      files: [
        for (var i = 1; i <= 4; i++)
          HistoryFile(
            filename: 'img_$i.jpg',
            savedAt: nowMs,
            itemIndex: i,
            mediaId: 'media_$i',
            isImage: true,
          ),
      ],
    );

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: HistoryFastScrollbar(
            controller: outerController,
            visibleMonth: () => '2026-12',
            child: GridView.builder(
              controller: outerController,
              gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: 2,
                childAspectRatio: 0.72,
              ),
              itemCount: 4,
              itemBuilder: (context, index) => CreatorCard(
                authorName: 'creator_$index',
                platform: 'xiaohongshu',
                postCount: 1,
                itemCount: 4,
                thumbs: [
                  for (var i = 1; i <= 4; i++) HistThumbRef(record, i),
                ],
                onTap: () {},
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    final thumbFinder = find.byType(HistoryThumb).first;
    final thumbElement = tester.element(thumbFinder);
    cellScrollable = Scrollable.maybeOf(thumbElement);
    expect(cellScrollable, isNotNull);
    expect(cellScrollable!.widget.controller, same(outerController));

    // Verify drag_settle counts visible > 0 when cache notes arrive after drag release
    ThumbnailDiagnostics.instance.dragSettleStarted();
    ThumbnailDiagnostics.instance.noteCacheMiss(key: 'creator_cell_1');
    final req = ThumbnailDiagnostics.instance.begin('creator_thumb_1');
    ThumbnailDiagnostics.instance.succeeded(req);
    ThumbnailDiagnostics.instance.dragSettleWindowReleased();
    await _pumpUntilRunAsync(
      tester,
      () => DevLog.recentLines(50).any(
        (l) => l.contains('drag_settle') && l.contains('visible=1'),
      ),
    );

    expect(
      DevLog.recentLines(50).any(
        (l) => l.contains('drag_settle') && l.contains('visible=1'),
      ),
      isTrue,
    );
  });

  testWidgets('HistoryFastScrollbar grabs within 48dp/+/-40dp zone and scrolls list outside', (
    tester,
  ) async {
    final controller = ScrollController();
    addTearDown(controller.dispose);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 400,
            height: 600,
            child: HistoryFastScrollbar(
              controller: controller,
              visibleMonth: () => '2026-12',
              child: ListView.builder(
                controller: controller,
                itemCount: 100,
                itemExtent: 80,
                itemBuilder: (_, i) => Text('item $i'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    // Drag outside the 48dp right edge (center of list): scrolls the list normally.
    await tester.dragFrom(const Offset(200, 300), const Offset(0, -160));
    await tester.pump();
    final afterNormalScroll = controller.offset;
    expect(afterNormalScroll, greaterThan(0));
    expect(afterNormalScroll, lessThan(400));

    // Drag outside +/-40dp vertical thumb zone on the right edge (bottom-right corner while thumb is near top):
    // still scrolls the list normally instead of jumping to bottom via scrollbar.
    await tester.dragFrom(const Offset(380, 560), const Offset(0, -100));
    await tester.pump();
    expect(controller.offset, lessThan(600));

    // Now drag inside the 48dp x (thumb +/- 40dp) hit target: jumps scrollbar rapidly!
    final hitFinder = find.byKey(const ValueKey('fast_scrollbar_hit_target'));
    expect(hitFinder, findsOneWidget);
    final hitCenter = tester.getCenter(hitFinder);
    await tester.dragFrom(hitCenter, const Offset(0, 400));
    await tester.pump();
    expect(controller.offset, greaterThan(3000));
    await tester.pump(const Duration(milliseconds: 200));
    LocalThumbnailQueue.instance.setScrollDragActive(false, settleDelay: Duration.zero);
  });

  test('two concurrent PreviewHdCache callers writing same and different keys do not lose or corrupt entries', () async {
    final writerA = PreviewHdCache()..cacheDirForTesting = () async => tempDir;
    final writerB = PreviewHdCache()..cacheDirForTesting = () async => tempDir;

    final sharedKey = PreviewHdCache.buildKey(
      platform: 'xiaohongshu',
      postId: 'conc_post',
      itemIndex: 1,
      candidateUrl: 'https://example.com/shared.png',
    );
    final keyA = PreviewHdCache.buildKey(
      platform: 'xiaohongshu',
      postId: 'conc_post',
      itemIndex: 2,
      candidateUrl: 'https://example.com/a.png',
    );
    final keyB = PreviewHdCache.buildKey(
      platform: 'xiaohongshu',
      postId: 'conc_post',
      itemIndex: 3,
      candidateUrl: 'https://example.com/b.png',
    );

    final stores = await Future.wait([
      writerA.store(
        key: sharedKey,
        bytes: _validPng1x1,
        platform: 'xiaohongshu',
        postId: 'conc_post',
        itemIndex: 1,
        candidateUrl: 'https://example.com/shared.png',
      ),
      writerB.store(
        key: sharedKey,
        bytes: _validPng1x1,
        platform: 'xiaohongshu',
        postId: 'conc_post',
        itemIndex: 1,
        candidateUrl: 'https://example.com/shared.png',
      ),
      writerA.store(
        key: keyA,
        bytes: _validPng1x1,
        platform: 'xiaohongshu',
        postId: 'conc_post',
        itemIndex: 2,
        candidateUrl: 'https://example.com/a.png',
      ),
      writerB.store(
        key: keyB,
        bytes: _validPng1x1,
        platform: 'xiaohongshu',
        postId: 'conc_post',
        itemIndex: 3,
        candidateUrl: 'https://example.com/b.png',
      ),
    ]);

    expect(stores, everyElement(isNotNull));
    for (final entry in stores) {
      expect(await entry!.file.readAsBytes(), orderedEquals(_validPng1x1));
    }

    expect(
      await writerB.lookupValidated(
        platform: 'xiaohongshu',
        postId: 'conc_post',
        itemIndex: 1,
        candidateUrl: 'https://example.com/shared.png',
      ),
      isNotNull,
    );
    expect(
      await writerB.lookupValidated(
        platform: 'xiaohongshu',
        postId: 'conc_post',
        itemIndex: 2,
        candidateUrl: 'https://example.com/a.png',
      ),
      isNotNull,
    );
    expect(
      await writerA.lookupValidated(
        platform: 'xiaohongshu',
        postId: 'conc_post',
        itemIndex: 3,
        candidateUrl: 'https://example.com/b.png',
      ),
      isNotNull,
    );
  });

  test('concurrent reads during LRU eviction and partial-entry cleanup never throw', () async {
    var now = DateTime(2026, 12, 8, 12, 0, 0);
    final reader = PreviewHdCache();
    reader.cacheDirForTesting = () async => tempDir;
    reader.clockForTesting = () => now;
    final evictor = PreviewHdCache();
    evictor.cacheDirForTesting = () async => tempDir;
    evictor.clockForTesting = () => now;
    evictor.maxBytesForTesting = 1100;

    for (var i = 1; i <= 5; i++) {
      final k = PreviewHdCache.buildKey(
        platform: 'xiaohongshu',
        postId: 'evict_conc',
        itemIndex: i,
        candidateUrl: 'https://example.com/$i.png',
      );
      await evictor.store(
        key: k,
        bytes: _validPng1x1,
        platform: 'xiaohongshu',
        postId: 'evict_conc',
        itemIndex: i,
        candidateUrl: 'https://example.com/$i.png',
      );
      now = now.add(const Duration(milliseconds: 50));
    }

    await Future.wait([
      for (var i = 1; i <= 5; i++)
        reader.lookupValidated(
          platform: 'xiaohongshu',
          postId: 'evict_conc',
          itemIndex: i,
          candidateUrl: 'https://example.com/$i.png',
        ),
      evictor.store(
        key: PreviewHdCache.buildKey(
          platform: 'xiaohongshu',
          postId: 'evict_conc',
          itemIndex: 6,
          candidateUrl: 'https://example.com/6.png',
        ),
        bytes: _validPng1x1,
        platform: 'xiaohongshu',
        postId: 'evict_conc',
        itemIndex: 6,
        candidateUrl: 'https://example.com/6.png',
      ),
    ]);

    // Missing .bin with present .json -> treated as miss and cleaned up
    final orphanKey = PreviewHdCache.buildKey(
      platform: 'xiaohongshu',
      postId: 'orphan',
      itemIndex: 1,
      candidateUrl: 'https://example.com/orphan.png',
    );
    final orphan = await reader.store(key: orphanKey, bytes: _validPng1x1);
    final keyDir = orphan!.file.parent.parent;
    final orphanManifest = await keyDir.list().where((file) => file.path.endsWith('.json')).single;
    await orphan.file.delete();
    expect(
      await reader.lookupValidated(
        platform: 'xiaohongshu',
        postId: 'orphan',
        itemIndex: 1,
        candidateUrl: 'https://example.com/orphan.png',
      ),
      isNull,
    );
    expect(
      await File(orphanManifest.path).exists(),
      isFalse,
    );
  });

  test('startup cleans legacy index.json, .img, and stale temp files', () async {
    final cacheSubdir = Directory('${tempDir.path}${Platform.pathSeparator}preview_hd');
    await cacheSubdir.create(recursive: true);
    final legacyIndex = File('${cacheSubdir.path}${Platform.pathSeparator}index.json');
    final legacyIndexTmp = File('${cacheSubdir.path}${Platform.pathSeparator}index.json.tmp');
    final legacyImg = File('${cacheSubdir.path}${Platform.pathSeparator}old.img');
    final staleTmp = File('${cacheSubdir.path}${Platform.pathSeparator}abc.bin.tmp.1.2.3.4');
    await legacyIndex.writeAsString('[]');
    await legacyIndexTmp.writeAsString('[]');
    await legacyImg.writeAsBytes(_validPng1x1);
    await staleTmp.writeAsBytes(_validPng1x1);
    await staleTmp.setLastModified(DateTime.now().subtract(const Duration(minutes: 10)));

    final fresh = PreviewHdCache()..cacheDirForTesting = () async => tempDir;
    await fresh.lookupValidated(
      platform: 'xiaohongshu',
      postId: 'trigger_cleanup',
      itemIndex: 1,
      candidateUrl: 'https://example.com/trigger.png',
    );

    expect(await legacyIndex.exists(), isFalse);
    expect(await legacyIndexTmp.exists(), isFalse);
    expect(await legacyImg.exists(), isFalse);
    expect(await staleTmp.exists(), isFalse);
  });

  testWidgets('HistoryFastScrollbar thumb follows finger 1:1 (100px) and hides 1.5s after release', (
    tester,
  ) async {
    final controller = ScrollController();
    addTearDown(controller.dispose);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 400,
            height: 600,
            child: HistoryFastScrollbar(
              controller: controller,
              visibleMonth: () => '2026-12',
              child: ListView.builder(
                controller: controller,
                itemCount: 100,
                itemExtent: 80,
                itemBuilder: (_, i) => Text('item $i'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    // Small scroll to make scrollbar appear at top.
    await tester.dragFrom(const Offset(200, 300), const Offset(0, -40));
    await tester.pump();

    final thumbFinder = find.byKey(const ValueKey('fast_scrollbar_thumb'));
    final hitFinder = find.byKey(const ValueKey('fast_scrollbar_hit_target'));
    expect(thumbFinder, findsOneWidget);
    expect(hitFinder, findsOneWidget);

    final thumbTopBefore = tester.getTopLeft(thumbFinder).dy;
    final gesture = await tester.startGesture(tester.getCenter(thumbFinder));
    await tester.pump();

    // Drag down by 100px: thumb must move by ~100px (1:1).
    await gesture.moveBy(const Offset(0, 100));
    await tester.pump();
    await tester.pump();

    final thumbTopAfter = tester.getTopLeft(thumbFinder).dy;
    expect((thumbTopAfter - thumbTopBefore - 100).abs(), lessThanOrEqualTo(1.5));

    // Month label is shown while dragging, and thumb is expanded (32dp).
    expect(find.byType(Chip), findsOneWidget);
    final expandedThumb = tester.widget<AnimatedContainer>(thumbFinder);
    expect(expandedThumb.constraints?.maxWidth ?? 32.0, 32.0);

    // Release finger: month label disappears immediately.
    await gesture.up();
    await tester.pump();
    expect(find.byType(Chip), findsNothing);

    // Wait 1.5s + settle: thumb shrinks back to thin 8dp and fades out.
    await tester.pump(const Duration(milliseconds: 1600));
    await tester.pump(const Duration(milliseconds: 250));
    final opacity = tester.widget<AnimatedOpacity>(
      find.ancestor(of: thumbFinder, matching: find.byType(AnimatedOpacity)).first,
    );
    expect(opacity.opacity, 0.0);
    final collapsedBox = tester.getSize(thumbFinder);
    expect(collapsedBox.width, closeTo(8.0, 0.1));

    LocalThumbnailQueue.instance.setScrollDragActive(false, settleDelay: Duration.zero);
  });

  test('lookupWithDiagnostics reports no_entry (not identity_mismatch) when only another itemIndex is cached', () async {
    final k1 = PreviewHdCache.buildKey(
      platform: 'xiaohongshu',
      postId: 'post_miss_label',
      itemIndex: 1,
      candidateUrl: 'https://example.com/1.png',
    );
    await PreviewHdCache.instance.store(
      key: k1,
      bytes: _validPng1x1,
      platform: 'xiaohongshu',
      postId: 'post_miss_label',
      itemIndex: 1,
      candidateUrl: 'https://example.com/1.png',
    );

    final lookup2 = await PreviewHdCache.instance.lookupWithDiagnostics(
      platform: 'xiaohongshu',
      postId: 'post_miss_label',
      itemIndex: 2,
      candidateUrl: 'https://example.com/2.png',
    );
    expect(lookup2.entry, isNull);
    expect(lookup2.missReason, 'no_entry');
  });

  test('ThumbnailDiagnostics tracks heavy_ops_inflight in ThumbStat', () async {
    DevLog.resetRecentForTesting();
    ThumbnailDiagnostics.instance.beginHeavyOp();
    expect(ThumbnailDiagnostics.instance.heavyOpsInflight, 1);
    final req = ThumbnailDiagnostics.instance.begin('thumb_heavy');
    ThumbnailDiagnostics.instance.succeeded(req);
    ThumbnailDiagnostics.instance.endHeavyOp();
    expect(ThumbnailDiagnostics.instance.heavyOpsInflight, 0);
    await _waitUntil(
      () => DevLog.recentLines(50).any((l) => l.contains('heavy_ops_inflight=1')),
    );
    expect(
      DevLog.recentLines(50).any((l) => l.contains('heavy_ops_inflight=1')),
      isTrue,
    );
  });
}
