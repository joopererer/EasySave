import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:easysave/core/models.dart';
import 'package:easysave/services/auth.dart';
import 'package:easysave/services/download_manager.dart';
import 'package:easysave/services/history_db.dart';
import 'package:easysave/services/media_request_policy.dart';
import 'package:easysave/services/parse_service.dart';
import 'package:easysave/services/transfer_client.dart';

class _RecordingTransferClient extends TransferClient {
  final StreamController<TransferEvent> controller =
      StreamController<TransferEvent>.broadcast();
  final List<Map<String, dynamic>> enqueued = [];
  final List<Map<String, dynamic>> updatedUrls = [];
  final List<Map<String, dynamic>> failedMarks = [];
  final List<String> retried = [];
  List<TransferJobSnapshot> snapshots = const [];

  @override
  Stream<TransferEvent> get events => controller.stream;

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
  }) async {
    enqueued.add({
      'jobId': jobId,
      'category': category,
      'url': url,
      'headers': headers,
      'cookie': cookie,
      'allowedCookieDomains': allowedCookieDomains,
      'policyKey': policyKey,
    });
    return jobId ?? '';
  }

  @override
  Future<bool> updateUrlAndResume({
    required String jobId,
    required String url,
    Map<String, String>? headers,
    String? cookie,
    List<String>? allowedCookieDomains,
    List<Map<String, dynamic>>? policyHosts,
    String? mime,
    String? policyKey,
  }) async {
    updatedUrls.add({
      'jobId': jobId,
      'url': url,
      'headers': headers,
      'cookie': cookie,
      'allowedCookieDomains': allowedCookieDomains,
    });
    return true;
  }

  @override
  Future<bool> markFailed(String jobId, {String reason = 'reresolve_failed'}) async {
    failedMarks.add({'jobId': jobId, 'reason': reason});
    return true;
  }

  @override
  Future<bool> retry(String jobId) async {
    retried.add(jobId);
    return true;
  }

  @override
  Future<List<TransferJobSnapshot>> snapshot() async => snapshots;

  void dispose() {
    unawaited(controller.close());
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;
  late HistoryDb testDb;
  late _RecordingTransferClient fakeClient;

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    tempDir = await Directory.systemTemp.createTemp('tt_cookie_test_');
    await HistoryDb.resetInstanceForTesting();
    testDb = await HistoryDb.instance(dbPath: '${tempDir.path}/history.db');
    HistoryDb.setInstanceForTesting(testDb);
    fakeClient = _RecordingTransferClient();
    LoginExpiredBus.clear('tiktok');
    LoginExpiredBus.clear('xhs');
    LoginExpiredBus.clear('instagram');

    final dm = DownloadManager.instance;
    dm.clearBatchesForTesting();
    dm.resetInitForTesting();
    dm.prepareStartForTesting = () async {};
    dm.transferClientForTesting = fakeClient;
    dm.useNewTransferPipelineForTesting = true;
    dm.reparseForTesting = null;
  });

  tearDown(() async {
    MediaRequestPolicy.defaultCookieReaderForTesting = null;
    final dm = DownloadManager.instance;
    dm.clearBatchesForTesting();
    dm.resetInitForTesting();
    dm.prepareStartForTesting = null;
    dm.transferClientForTesting = null;
    dm.useNewTransferPipelineForTesting = null;
    dm.reparseForTesting = null;
    fakeClient.dispose();
    HistoryDb.setInstanceForTesting(null);
    await HistoryDb.resetInstanceForTesting();
    try {
      await tempDir.delete(recursive: true);
    } catch (_) {}
  });

  group('per-resource cookie policy across platforms', () {
    test('TikTok photo (image) clears allowedCookieDomains and cookie, keeping Referer', () async {
      MediaRequestPolicy.defaultCookieReaderForTesting = (_) async => 'sessionid=should_never_be_read';
      final post = ParsedPost(
        platform: 'tiktok',
        id: '7674898126922140959',
        url: 'https://www.tiktok.com/@/photo/7674898126922140959',
        author: PostAuthor(name: 'Creator', id: '1'),
        items: [
          MediaItem(
            type: 'image',
            url: 'https://p16-common-sign.tiktokcdn-eu.com/tos-maliva/img1.jpeg?x-expires=9999999999',
          ),
          MediaItem(
            type: 'image',
            url: 'https://p19-common-sign.tiktokcdn-eu.com/tos-maliva/img2.jpeg?x-expires=9999999999',
          ),
        ],
      );

      await DownloadManager.instance.startBatch(
        post,
        const [0, 1],
        album: 'EasySave',
        nameFor: (_, s, _) => 'tt_photo_$s',
        requestGalleryAccess: false,
      );

      expect(fakeClient.enqueued, hasLength(2));
      for (final req in fakeClient.enqueued) {
        expect(req['allowedCookieDomains'], isEmpty);
        expect(req['cookie'], isNull);
        expect(req['headers'], {'Referer': 'https://www.tiktok.com/'});
      }
    });

    test('TikTok video keeps allowedCookieDomains=[tiktok.com] and strips cookie off tiktokcdn', () async {
      MediaRequestPolicy.defaultCookieReaderForTesting = (uri) async =>
          uri.host.endsWith('.tiktok.com') ? 'ttwid=guest_123' : 'unexpected';
      final siteVideoPost = ParsedPost(
        platform: 'tiktok',
        id: 'tt_vid_site',
        url: 'https://www.tiktok.com/@/video/111',
        author: PostAuthor(name: 'Creator', id: '1'),
        items: [
          MediaItem(
            type: 'video',
            url: 'https://v16-webapp-prime.tiktok.com/video/tos/a.mp4',
            videoUrl: 'https://v16-webapp-prime.tiktok.com/video/tos/a.mp4',
          ),
        ],
      );
      await DownloadManager.instance.startBatch(
        siteVideoPost,
        const [0],
        album: 'EasySave',
        nameFor: (_, s, _) => 'tt_vid_$s',
        requestGalleryAccess: false,
      );
      expect(fakeClient.enqueued.last['allowedCookieDomains'], ['tiktok.com']);
      expect(fakeClient.enqueued.last['cookie'], 'ttwid=guest_123');

      final cdnVideoPost = ParsedPost(
        platform: 'tiktok',
        id: 'tt_vid_cdn',
        url: 'https://www.tiktok.com/@/video/222',
        author: PostAuthor(name: 'Creator', id: '2'),
        items: [
          MediaItem(
            type: 'video',
            url: 'https://v16-webapp.tiktokcdn.com/video/tos/b.mp4',
            videoUrl: 'https://v16-webapp.tiktokcdn.com/video/tos/b.mp4',
          ),
        ],
      );
      await DownloadManager.instance.startBatch(
        cdnVideoPost,
        const [0],
        album: 'EasySave',
        nameFor: (_, s, _) => 'tt_cdn_$s',
        requestGalleryAccess: false,
      );
      expect(fakeClient.enqueued.last['allowedCookieDomains'], ['tiktok.com']);
      expect(fakeClient.enqueued.last['cookie'], isNull);
    });

    test('XHS image never attaches cookies or cookieDomains', () async {
      MediaRequestPolicy.defaultCookieReaderForTesting = (_) async => 'web_session=secret';
      final post = ParsedPost(
        platform: 'xhs',
        id: 'xhs_post_1',
        url: 'https://www.xiaohongshu.com/explore/xhs_post_1',
        author: PostAuthor(name: 'XhsUser', id: 'u1'),
        items: [
          MediaItem(type: 'image', url: 'https://sns-img-bd.xhscdn.com/photo.jpg'),
        ],
      );

      await DownloadManager.instance.startBatch(
        post,
        const [0],
        album: 'EasySave',
        nameFor: (_, s, _) => 'xhs_$s',
        requestGalleryAccess: false,
      );

      expect(fakeClient.enqueued.single['allowedCookieDomains'], isEmpty);
      expect(fakeClient.enqueued.single['cookie'], isNull);
      expect(fakeClient.enqueued.single['headers'], {'Referer': 'https://www.xiaohongshu.com/'});
    });

    test('Instagram post never attaches cookies or cookieDomains', () async {
      MediaRequestPolicy.defaultCookieReaderForTesting = (_) async => 'sessionid=ig_secret';
      final post = ParsedPost(
        platform: 'instagram',
        id: 'ig_post_1',
        url: 'https://www.instagram.com/p/ig_post_1/',
        author: PostAuthor(name: 'IgUser', id: '99'),
        items: [
          MediaItem(type: 'image', url: 'https://scontent.cdninstagram.com/v/photo.jpg'),
        ],
      );

      await DownloadManager.instance.startBatch(
        post,
        const [0],
        album: 'EasySave',
        nameFor: (_, s, _) => 'ig_$s',
        requestGalleryAccess: false,
      );

      expect(fakeClient.enqueued.single['allowedCookieDomains'], isEmpty);
      expect(fakeClient.enqueued.single['cookie'], isNull);
      expect(fakeClient.enqueued.single['headers'], {'Referer': 'https://www.instagram.com/'});
    });
  });

  group('reresolve loop limit and failure reasons', () {
    Future<void> failAndSettle(
      DownloadBatch batch,
      TransferReresolveRequiredEvent event,
    ) async {
      final dm = DownloadManager.instance;
      final prefs = await SharedPreferences.getInstance();
      final settled = Completer<void>();
      void onChange() {
        // The in-memory flag is set before the write. Wait for the terminal
        // snapshot published after the write before retrying or tearing down.
        final raw = prefs.getString('easysave_batch_${batch.batchId}');
        if (raw != null && jsonDecode(raw)['historyWritten'] == true) {
          if (!settled.isCompleted) settled.complete();
        }
      }

      dm.addListener(onChange);
      try {
        fakeClient.controller.add(event);
        await settled.future.timeout(const Duration(seconds: 10));
      } finally {
        dm.removeListener(onChange);
      }
    }

    test('caps reresolve at 2 attempts, marks failed, and resets on manual retry', () async {
      final dm = DownloadManager.instance;
      var parseCount = 0;
      dm.reparseForTesting = (url) async {
        parseCount++;
        return ParseOutcome(
          rawImages: const [],
          data: ParsedPost(
            platform: 'tiktok',
            id: '7674898126922140959',
            url: url,
            author: PostAuthor(name: 'Creator', id: '1'),
            items: [
              MediaItem(
                type: 'image',
                url: 'https://p16-common-sign.tiktokcdn-eu.com/fresh_$parseCount.jpeg',
              ),
            ],
          ),
        );
      };

      final batch = await dm.startBatch(
        ParsedPost(
          platform: 'tiktok',
          id: '7674898126922140959_cap',
          url: 'https://www.tiktok.com/@/photo/7674898126922140959',
          author: PostAuthor(name: 'Creator', id: '1'),
          items: [
            MediaItem(
              type: 'image',
              url: 'https://p16-common-sign.tiktokcdn-eu.com/initial.jpeg',
            ),
          ],
        ),
        const [0],
        album: 'EasySave',
        nameFor: (_, s, _) => 'tt_$s',
        requestGalleryAccess: false,
      );
      final job = batch.jobs.single;
      final jobId = job.transferJobId!;

      Future<void> waitUntil(bool Function() check) async {
        for (var i = 0; i < 200; i++) {
          if (check()) return;
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        fail('Timed out waiting for condition');
      }

      // Attempt 1 & 2 succeed cleanly via updateUrlAndResume
      fakeClient.controller.add(TransferReresolveRequiredEvent(jobId: jobId, reason: 'url_expired'));
      await waitUntil(() => fakeClient.updatedUrls.length == 1);
      fakeClient.controller.add(TransferReresolveRequiredEvent(jobId: jobId, reason: 'url_expired'));
      await waitUntil(() => fakeClient.updatedUrls.length == 2);
      expect(parseCount, 2);
      expect(fakeClient.updatedUrls, hasLength(2));
      expect(fakeClient.updatedUrls.last['allowedCookieDomains'], isEmpty);

      // 3rd reresolve must stop without reparsing and fail with explicit reason
      await failAndSettle(
        batch,
        TransferReresolveRequiredEvent(jobId: jobId, reason: 'url_expired'),
      );
      expect(parseCount, 2);
      expect(job.state, JobState.failed);
      expect(job.error, '链接已失效，请重新解析后重试');
      expect(fakeClient.failedMarks, hasLength(1));

      // Manual retry resets counter
      await dm.retryJob(batch, job);
      expect(job.reresolveAttempts, 0);
      expect(job.state, JobState.queued);
    });

    test('classifies LOGIN_REQUIRED, POST_NOT_FOUND, and TimeoutException cleanly', () async {
      final dm = DownloadManager.instance;

      Future<void> runFailureCase(
        String id,
        Object errorToThrow, {
        required String expectedMessagePart,
        String? expectedErrorCode,
      }) async {
        dm.reparseForTesting = (_) async => throw errorToThrow;
        final batch = await dm.startBatch(
          ParsedPost(
            platform: 'tiktok',
            id: id,
            url: 'https://www.tiktok.com/@/photo/$id',
            author: PostAuthor(name: 'Creator', id: '1'),
            items: [
              MediaItem(
                type: 'image',
                url: 'https://p16-common-sign.tiktokcdn-eu.com/$id.jpeg',
              ),
            ],
          ),
          const [0],
          album: 'EasySave',
          nameFor: (_, s, _) => '${id}_$s',
          requestGalleryAccess: false,
        );
        final job = batch.jobs.single;
        await failAndSettle(
          batch,
          TransferReresolveRequiredEvent(jobId: job.transferJobId!),
        );
        expect(job.state, JobState.failed);
        expect(job.error, contains(expectedMessagePart));
        if (expectedErrorCode != null) {
          expect(job.errorCode, expectedErrorCode);
        }
      }

      await runFailureCase(
        'case_login',
        ParseFailure(ParseErrorCode.loginRequired, '需要登录'),
        expectedMessagePart: '需要登录 TikTok 才能下载',
        expectedErrorCode: ParseErrorCode.loginRequired,
      );
      expect(LoginExpiredBus.expired.value, contains('tiktok'));

      await runFailureCase(
        'case_deleted',
        ParseFailure(ParseErrorCode.postNotFound, '帖子不存在或已删除'),
        expectedMessagePart: '帖子不存在或已删除',
        expectedErrorCode: ParseErrorCode.postNotFound,
      );

      await runFailureCase(
        'case_timeout',
        TimeoutException('加载页面超时'),
        expectedMessagePart: '网络问题',
        expectedErrorCode: networkFailureCode,
      );
    });
  });
}
