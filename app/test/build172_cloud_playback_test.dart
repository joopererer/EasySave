import 'package:easysave/core/models.dart';
import 'package:easysave/services/drive_upload_service.dart';
import 'package:easysave/services/history_db.dart';
import 'package:easysave/widgets/gallery_browser.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const movie = 'https://sns-video-bd.xhscdn.com/movie.mp4';
  const still = 'https://sns-img.xhscdn.com/still.jpg';
  final original = galleryNetworkPreview;
  final requests = <String>[];

  setUp(() {
    requests.clear();
    galleryNetworkPreview = (url, platform, {item}) async {
      requests.add(url);
      throw StateError('test preview intercepted');
    };
    GalleryBrowserPage.remoteSizeFetcherForTesting = (url) async {
      requests.add('size:$url');
      return 123;
    };
    liveMotionLoaderForTesting = (item, platform) async {
      requests.add('live:${item.videoUrl}');
      throw StateError('test live intercepted');
    };
  });

  tearDown(() {
    galleryNetworkPreview = original;
    GalleryBrowserPage.remoteSizeFetcherForTesting = null;
    liveMotionLoaderForTesting = null;
  });

  GalleryBrowserItem cloud(int index, String type) => GalleryBrowserItem(
    index: index,
    itemIndex: index + 1,
    type: type,
    url: type == 'video' ? movie : still,
    videoUrl: movie,
    status: FileStatus.cloudOnly,
    cloudAssetId: 'xhs:sample#${index + 1}:main',
    cloudDriveFileId: 'drive-$index',
  );

  Future<void> open(WidgetTester tester, List<GalleryBrowserItem> items) async {
    await tester.pumpWidget(MaterialApp(
      home: GalleryBrowserPage(
        items: items,
        authorName: 'a',
        title: 't',
        platform: 'xhs',
        postUrl: 'https://example.com/post',
        loadDriveOriginalOverride: ({
          required String assetId,
          required String driveFileId,
          bool allowMobile = false,
        }) async => const DriveOriginalResult(status: 'failed'),
      ),
    ));
    await tester.pump();
    await tester.pump(kLiveMotionPreloadDelay + const Duration(milliseconds: 100));
  }

  testWidgets('cloud open, page changes, live preload and hold never request platform media', (tester) async {
    await open(tester, [cloud(0, 'video'), cloud(1, 'video'), cloud(2, 'live')]);
    expect(requests, isEmpty, reason: 'open');
    for (final page in [1, 2]) {
      await tester.fling(find.byType(PageView), const Offset(-550, 0), 1200);
      await tester.pumpAndSettle();
      await tester.pump(kLiveMotionPreloadDelay + const Duration(milliseconds: 100));
      final view = tester.widget<PageView>(find.byType(PageView));
      expect(view.controller!.page, closeTo(page, 0.01));
      expect(requests, isEmpty, reason: 'page $page');
    }
    expect(find.text('下载到本机后可播放'), findsWidgets);
    await tester.longPress(find.byType(PageView));
    await tester.pump();
    expect(requests, isEmpty, reason: 'manual live playback');
  });

  testWidgets('saved post without Drive IDs never falls back to platform video', (tester) async {
    await open(tester, [
      GalleryBrowserItem.fromMediaItem(
        MediaItem(type: 'video', url: movie),
        index: 0,
        fromSavedPost: true,
      ),
    ]);
    expect(find.text('下载到本机后可播放'), findsOneWidget);
    expect(requests, isEmpty);
  });

  for (final type in ['video', 'live']) {
    testWidgets('new $type post keeps platform preview', (tester) async {
      await open(tester, [
        GalleryBrowserItem.fromMediaItem(
          MediaItem(type: type, url: type == 'video' ? movie : still, videoUrl: movie),
          index: 0,
        ),
      ]);
      expect(requests, contains(type == 'video' ? movie : 'live:$movie'));
    });
  }
}
