import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:easysave/core/models.dart';
import 'package:easysave/pages/preview_page.dart';
import 'package:easysave/services/history_db.dart';
import 'package:easysave/services/image_format_preference.dart';
import 'package:easysave/services/preview_hd_cache.dart';
import 'package:easysave/widgets/gallery_browser.dart';
import 'package:easysave/widgets/shared.dart';
import 'package:easysave/widgets/staged_photo.dart';
import 'package:easysave/widgets/verified_asset_image.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/pump_until_ui.dart';

ui.Image _picture(int width, int height) {
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  canvas.drawColor(Colors.blue, BlendMode.src);
  canvas.drawCircle(
    Offset(width / 2, height / 2),
    3,
    Paint()..color = Colors.white,
  );
  final picture = recorder.endRecording();
  final image = picture.toImageSync(width, height);
  picture.dispose();
  return image;
}

class _Frame extends ImageProvider<_Frame> {
  const _Frame(this.frame);
  final Future<ImageInfo> frame;
  @override
  Future<_Frame> obtainKey(ImageConfiguration configuration) =>
      SynchronousFuture(this);
  @override
  ImageStreamCompleter loadImage(_Frame key, ImageDecoderCallback decode) =>
      OneFrameImageStreamCompleter(frame);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final cache = PreviewHdCache.instance;
  late Directory root;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    root = await Directory.systemTemp.createTemp('viewer_169_');
    cache.resetForTesting();
    cache.cacheDirForTesting = () async => root;
    cache.formatPrefForTesting = ImageFormatPreference.compat;
  });
  tearDown(() async {
    cache.onLoadCompleteForTesting = null;
    cache.resetForTesting();
    VerifiedAssetImage.providerForTesting = null;
    VerifiedAssetImage.existenceForTesting = null;
    PaintingBinding.instance.imageCache.clear();
    await root.delete(recursive: true);
  });

  for (final size in [(75, 100), (100, 75)]) {
    testWidgets(
      'contained thumbnail and full frame share center and edges $size',
      (tester) async {
        final (w, h) = size;
        final full = Completer<ImageInfo>();
        final thumb = _Frame(Future.value(ImageInfo(image: _picture(w, h))));
        final original = _Frame(full.future);
        VerifiedAssetImage.existenceForTesting = (_) async => true;
        VerifiedAssetImage.providerForTesting = (_, isOriginal, _) =>
            isOriginal ? original : thumb;
        await tester.pumpWidget(
          MaterialApp(
            home: GalleryBrowserPage(
              platform: 'instagram',
              postUrl: '',
              authorName: 'test',
              title: 'test',
              items: [
                GalleryBrowserItem(
                  index: 0,
                  type: 'image',
                  url: '',
                  asset: AssetEntity(
                    id: 'still',
                    typeInt: AssetType.image.index,
                    width: w * 4,
                    height: h * 4,
                  ),
                  status: FileStatus.found,
                ),
              ],
            ),
          ),
        );
        await tester.pump();
        final layers = find.descendant(
          of: find.byType(StagedPhoto),
          matching: find.byType(RawImage),
        );
        final placeholder = find.descendant(
          of: find.byType(ViewerThumbnail),
          matching: find.byType(RawImage),
        );
        final before = tester.getRect(placeholder);
        expect(tester.widget<RawImage>(placeholder).image!.width, w);
        expect(tester.widget<RawImage>(placeholder).fit, BoxFit.contain);
        expect(before.width / before.height, closeTo(w / h, 0.001));
        full.complete(ImageInfo(image: _picture(w * 4, h * 4)));
        await tester.pump();
        await tester.pumpAndSettle();
        final sharp = layers
            .evaluate()
            .where((e) => (e.widget as RawImage).image?.width == w * 4)
            .single;
        expect((sharp.widget as RawImage).fit, BoxFit.contain);
        expect(tester.getRect(find.byWidget(sharp.widget)), before);
        expect(find.byType(ViewerLoadingIndicator), findsNothing);
        await tester.pumpWidget(const SizedBox());
      },
    );
  }

  for (final width in [100, 101, 102, 150]) {
    testWidgets('one percent aspect limit at width $width', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: ViewerThumbnail(
            provider: _Frame(
              Future.value(ImageInfo(image: _picture(width, 100))),
            ),
            aspect: 1,
          ),
        ),
      );
      await tester.pump();
      expect(
        tester.widget<RawImage>(find.byType(RawImage)).image != null,
        width <= 101,
      );
    });
  }

  testWidgets('a square local crop never paints over the portrait frame', (
    tester,
  ) async {
    final original = Completer<ImageInfo>();
    VerifiedAssetImage.existenceForTesting = (_) async => true;
    final sharp = _Frame(original.future);
    final crop = _Frame(Future.value(ImageInfo(image: _picture(90, 90))));
    VerifiedAssetImage.providerForTesting = (_, full, _) => full ? sharp : crop;
    await tester.pumpWidget(
      MaterialApp(
        home: GalleryBrowserPage(
          platform: 'instagram',
          postUrl: '',
          authorName: 'test',
          title: 'test',
          items: [
            GalleryBrowserItem(
              index: 0,
              type: 'image',
              url: '',
              asset: AssetEntity(
                id: 'crop',
                typeInt: AssetType.image.index,
                width: 300,
                height: 400,
              ),
            ),
          ],
        ),
      ),
    );
    await tester.pump();
    expect(
      tester
          .widget<RawImage>(
            find.descendant(
              of: find.byType(ViewerThumbnail),
              matching: find.byType(RawImage),
            ),
          )
          .image,
      isNull,
    );
    expect(find.byType(ViewerLoadingIndicator), findsOneWidget);
    original.complete(ImageInfo(image: _picture(300, 400)));
    await tester.pumpAndSettle();
    expect(find.byType(ViewerLoadingIndicator), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('preview grid still covers the cell', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: PreviewItemCover(
          item: MediaItem(type: 'image', url: ''),
          platform: 'instagram',
        ),
      ),
    );
    expect(
      tester.widget<CoverImage>(find.byType(CoverImage)).fit,
      BoxFit.cover,
    );
  });

  Widget remote(int count) => MaterialApp(
    home: GalleryBrowserPage(
      platform: 'instagram',
      postUrl: '',
      authorName: 'test',
      title: 'test',
      items: [
        for (var i = 0; i < count; i++)
          GalleryBrowserItem(
            index: i,
            itemIndex: i + 1,
            type: 'image',
            cachePostId: 'post169',
            url: 'https://a.cdninstagram.com/169_$i.jpg',
            width: 300,
            height: 400,
          ),
      ],
    ),
  );

  Future<Uint8List> png(WidgetTester tester) async {
    final image = _picture(30, 40);
    final data = await tester.runAsync(
      () => image.toByteData(format: ui.ImageByteFormat.png),
    );
    image.dispose();
    return data!.buffer.asUint8List();
  }

  testWidgets(
    'managed still waits, fails, retries once, and never creates a second cover layer',
    (tester) async {
      final bytes = await png(tester);
      final response = Completer<http.Response>();
      var requests = 0;
      cache.httpClientForTesting = () => MockClient((_) async {
        requests++;
        return requests == 1
            ? await response.future
            : http.Response.bytes(bytes, 200);
      });
      await tester.pumpWidget(remote(1));
      await pumpUntilUi(
        tester,
        description: 'first HD request',
        ready: () => requests == 1,
      );
      expect(find.byType(ViewerLoadingIndicator), findsOneWidget);
      expect(
        find.descendant(
          of: find.byType(StagedPhoto),
          matching: find.byType(CoverImage),
        ),
        findsNothing,
      );
      expect(
        find.descendant(
          of: find.byType(StagedPhoto),
          matching: find.byType(ViewerThumbnail),
        ),
        findsNothing,
      );
      response.complete(http.Response('', 503));
      final retry = find.byKey(const ValueKey('preview_hd_retry'));
      await pumpUntilUi(
        tester,
        description: 'failed HD can be retried',
        ready: () => retry.evaluate().isNotEmpty,
      );
      await tester.pumpAndSettle();
      expect(requests, 1);
      expect(find.byType(ViewerLoadingIndicator), findsNothing);
      final loaded = Completer<PreviewHdLoadResult>();
      cache.onLoadCompleteForTesting = (result) => loaded.complete(result);
      await tester.tap(retry);
      await tester.pump();
      await pumpUntilUi(
        tester,
        description: 'HD retry completes',
        ready: () => loaded.isCompleted,
        frameDuration: const Duration(milliseconds: 16),
      );
      expect((await loaded.future).entry, isNotNull);

      await tester.pump();
      await pumpUntilUi(
        tester,
        description: 'decoded HD after retry',
        frameDuration: const Duration(milliseconds: 16),
        ready: () =>
            requests == 2 &&
            find.byType(ViewerLoadingIndicator).evaluate().isEmpty,
      );
      expect(retry, findsNothing);
      expect(requests, 2);
      expect(
        tester
            .widget<RawImage>(
              find.descendant(
                of: find.byType(StagedPhoto),
                matching: find.byType(RawImage),
              ),
            )
            .fit,
        BoxFit.contain,
      );
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'safe remote placeholder persists through failure, cropped one stays hidden',
    (tester) async {
      cache.httpClientForTesting = () =>
          MockClient((_) async => http.Response('', 503));
      for (final width in [30, 40]) {
        final item = GalleryBrowserItem(
          index: 0,
          type: 'image',
          url: 'https://a.cdninstagram.com/169_$width.jpg',
          thumbnailUrl: 'https://a.cdninstagram.com/small_$width.jpg',
          cachePostId: 'post_$width',
          width: 300,
          height: 400,
        );
        final thumb = CdnImage(
          item.toMediaItem(),
          platform: 'instagram',
          cacheWidth: 400,
          thumbnailOnly: true,
        );
        PaintingBinding.instance.imageCache.putIfAbsent(
          thumb,
          () => OneFrameImageStreamCompleter(
            Future.value(ImageInfo(image: _picture(width, 40))),
          ),
        );
        await tester.pumpWidget(
          MaterialApp(
            home: GalleryBrowserPage(
              platform: 'instagram',
              postUrl: '',
              authorName: 'test',
              title: 'test',
              items: [item],
            ),
          ),
        );
        await pumpUntilUi(
          tester,
          description: 'HD failed with a thumbnail',
          ready: () => find
              .byKey(const ValueKey('preview_hd_retry'))
              .evaluate()
              .isNotEmpty,
        );
        await tester.pumpAndSettle();
        final painted = tester.widget<RawImage>(
          find.descendant(
            of: find.byType(ViewerThumbnail),
            matching: find.byType(RawImage),
          ),
        );
        expect(painted.image != null, width == 30);
        expect(find.byType(ViewerLoadingIndicator), findsNothing);
        await tester.pumpWidget(const SizedBox());
      }
    },
  );

  testWidgets('rapid paging ignores late results and strip retains cover', (
    tester,
  ) async {
    // Loading the image took more than 10 s in two gates on a busy machine.
    const longWait = Duration(seconds: 30);
    final bytes = await png(tester);
    final old = Completer<http.Response>();
    final paths = <String>[];
    final completed = <PreviewHdLoadResult>[];
    cache.onLoadCompleteForTesting = completed.add;
    cache.httpClientForTesting = () => MockClient((req) async {
      paths.add(req.url.path);
      if (req.url.path == '/169_0.jpg') return old.future;
      return http.Response.bytes(bytes, 200);
    });
    await tester.pumpWidget(remote(3));
    await pumpUntilUi(
      tester,
      timeout: longWait,
      description: 'outgoing HD in flight',
      ready: () => paths.contains('/169_0.jpg'),
    );
    final strip = find.descendant(
      of: find.byKey(const Key('thumb_0')),
      matching: find.byType(CoverImage),
    );
    expect(tester.widget<CoverImage>(strip).fit, BoxFit.cover);
    tester.widget<PageView>(find.byType(PageView)).controller!.jumpToPage(2);
    await tester.pump();
    // Storing an image takes dozens of file steps in sequence, and a round of
    // pumpUntilUi advances about one of them. Advance several per frame here.
    final waited = Stopwatch()..start();
    for (
      var round = 0;
      !paths.contains('/169_2.jpg') ||
          find.byType(ViewerLoadingIndicator).evaluate().isNotEmpty;
      round++
    ) {
      if (waited.elapsed >= longWait) {
        fail(
          'timed out after ${longWait.inSeconds}s ($round rounds) '
          'waiting for: last HD ready',
        );
      }
      for (var step = 0; step < 20; step++) {
        await tester.runAsync(() => Future<void>.delayed(Duration.zero));
        await tester.idle();
      }
      await tester.pump(const Duration(milliseconds: 16));
    }
    old.complete(http.Response('', 500));
    await pumpUntilUi(
      tester,
      timeout: longWait,
      description: 'late result cancelled',
      ready: () => completed.any((r) => r.cancelled),
      frameDuration: const Duration(milliseconds: 16),
    );
    await tester.pump();
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('preview_hd_retry')), findsNothing);
    expect(paths.where((p) => p == '/169_2.jpg'), hasLength(1));
    expect(find.byType(StagedPhoto), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });
}
