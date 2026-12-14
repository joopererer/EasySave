import 'dart:async';
import 'dart:ui' as ui;
import 'package:easysave/services/perf_trace.dart';
import 'package:easysave/widgets/gallery_browser.dart';
import 'package:easysave/widgets/shared.dart';
import 'package:easysave/widgets/staged_photo.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

const original = 'https://sns-img-bd.xhscdn.com/notes/abc';
const preview =
    'https://sns-webpic-qc.xhscdn.com/notes/abc!nd_prv_wlteh_webp_3';
GalleryBrowserItem item({
  String? thumb = preview,
  double? width = 300,
  double? height = 400,
  bool fallback = true,
  bool order = false,
}) => GalleryBrowserItem(
  index: 0,
  type: 'image',
  url: original,
  width: width,
  height: height,
  thumbnailUrl: thumb,
  cachePostId: 'test170',
  fallbacks: [if (fallback && thumb != null) thumb],
  downloadOrder: [original, if (order && thumb != null) thumb],
);

ImageInfo frame(int w, int h) {
  final recorder = ui.PictureRecorder();
  Canvas(recorder).drawColor(Colors.blue, BlendMode.src);
  final picture = recorder.endRecording();
  final image = picture.toImageSync(w, h);
  picture.dispose();
  return ImageInfo(image: image);
}

void main() {
  late ViewerImageProbe probe;
  late List<String> logs;
  setUp(() {
    logs = [];
    probe = ViewerImageProbe(
      index: 0,
      source: 'remote',
      sink: (tag, message) => logs.add(message),
    );
  });
  tearDown(() {
    PaintingBinding.instance.imageCache.clear();
  });

  Widget placeholder(GalleryBrowserItem i, {String site = 'xhs'}) =>
      viewerStillPlaceholder(item: i, platform: site, trace: probe);

  test(
    'WB_PRV in XHS fallbacks still resolves only the declared thumbnail',
    () {
      for (final suffix in [
        '!nd_prv_wlteh_webp_3',
        '!h5_prv_webp',
        '?imageView2/2/w/400',
        '?imageScene=WB_PRV',
      ]) {
        final url = 'https://sns-webpic-qc.xhscdn.com/notes/abc$suffix';
        final widget = placeholder(item(thumb: url)) as ViewerThumbnail;
        final provider = widget.provider as CdnImage;
        expect(provider.item.thumbnailUrl, url);
        expect(provider.thumbnailOnly, isTrue);
        expect(provider.cacheWidth, 400);
      }
    },
  );
  test('no thumb is distinct from duplicate HD', () {
    expect(placeholder(item(thumb: null)), isA<SizedBox>());
    probe.fullShown();
    expect(logs.single, contains('placeholder_state=no_thumb'));
  });
  test('hostname alone, primary and download candidates are insufficient', () {
    for (final i in [
      item(thumb: original),
      item(order: true),
      item(thumb: 'https://sns-webpic-qc.xhscdn.com/img!nd_dft_webp'),
      item(thumb: '$original?imageView2/format/jpg/q/100'),
    ]) {
      expect(placeholder(i), isA<SizedBox>());
    }
    probe.fullShown();
    expect(logs.single, contains('placeholder_state=duplicate_hd'));
    expect(logs.single, isNot(contains('https')));
  });
  test('one percent is inclusive', () {
    expect(viewerAspectMatches(1.01, 1), isTrue);
    expect(viewerAspectMatches(.99, 1), isTrue);
    expect(viewerAspectMatches(1.0101, 1), isFalse);
  });

  Future<(Completer<ImageInfo>, StagedPhotoSignals)> stage(
    WidgetTester tester,
    GalleryBrowserItem i, {
    String site = 'xhs',
  }) async {
    final thumb = placeholder(i, site: site) as ViewerThumbnail;
    final pending = Completer<ImageInfo>();
    PaintingBinding.instance.imageCache.putIfAbsent(
      thumb.provider,
      () => OneFrameImageStreamCompleter(pending.future),
    );
    late StagedPhotoSignals signals;
    await tester.pumpWidget(
      MaterialApp(
        home: Center(
          child: StagedPhoto(
            aspectRatio: stillAspectOf(i),
            placeholder: thumb,
            buildFull: (s) {
              signals = s;
              return const SizedBox.expand();
            },
          ),
        ),
      ),
    );
    return (pending, signals);
  }

  final image = find.descendant(
    of: find.byType(ViewerThumbnail),
    matching: find.byType(RawImage),
  );
  final box = find.descendant(
    of: find.byType(StagedPhoto),
    matching: find.byType(AspectRatio),
  );

  for (final known in [true, false]) {
    testWidgets(
      'XHS 3:4 placeholder holds exact frame through HD, known=$known',
      (tester) async {
        final (pending, signals) = await stage(
          tester,
          item(width: known ? 300 : null),
        );
        pending.complete(frame(30, 40));
        await tester.pumpAndSettle();
        final rect = tester.getRect(box);
        expect(rect.width / rect.height, closeTo(.75, .00001));
        expect(tester.widget<RawImage>(image).image!.width, 30);
        expect(tester.widget<RawImage>(image).fit, BoxFit.contain);
        signals.decoded(.75);
        await tester.pumpAndSettle();
        expect(tester.getRect(box), rect);
        probe.fullShown();
        expect(logs.single, contains('placeholder_state=shown'));
      },
    );
  }
  testWidgets('unknown ratio cuts to the decoded HD frame without cropping', (
    tester,
  ) async {
    final (pending, signals) = await stage(tester, item(width: null));
    pending.complete(frame(30, 30));
    await tester.pumpAndSettle();
    expect(tester.getSize(box).aspectRatio, 1);
    signals.decoded(.75);
    await tester.pump();
    expect(tester.getSize(box).aspectRatio, .75);
    expect(image, findsNothing);
    expect(
      tester.widget<AnimatedOpacity>(find.byType(AnimatedOpacity)).duration,
      Duration.zero,
    );
  });
  testWidgets('known Instagram portrait rejects a square crop', (tester) async {
    final (pending, signals) = await stage(
      tester,
      GalleryBrowserItem(
        index: 0,
        type: 'image',
        url: 'https://a.cdninstagram.com/123.jpg',
        thumbnailUrl: 'https://a.cdninstagram.com/small.jpg',
        cachePostId: 'ig170',
        width: 1440,
        height: 1920,
      ),
      site: 'instagram',
    );
    pending.complete(frame(150, 150));
    await tester.pump();
    expect(tester.widget<RawImage>(image).image, isNull);
    signals.decoded(.75);
    await tester.pumpAndSettle();
    probe.fullShown();
    expect(logs.single, contains('placeholder_state=aspect_mismatch'));
  });
  testWidgets('late thumbnail cannot replace HD or change its ratio', (
    tester,
  ) async {
    final (pending, signals) = await stage(tester, item(width: null));
    signals.decoded(.75);
    probe.fullShown();
    await tester.pump();
    pending.complete(frame(100, 100));
    await tester.pumpAndSettle();
    expect(tester.getSize(box).aspectRatio, .75);
    expect(image, findsNothing);
    expect(logs.single, contains('placeholder_state=hd_first'));
  });
  testWidgets('HD failure preserves a safe unknown-aspect thumbnail', (
    tester,
  ) async {
    final (pending, signals) = await stage(tester, item(width: null));
    pending.complete(frame(30, 40));
    await tester.pumpAndSettle();
    signals.onFailure();
    await tester.pumpAndSettle();
    expect(tester.widget<RawImage>(image).image!.width, 30);
    expect(tester.getSize(box).aspectRatio, .75);
  });
  testWidgets('decode failure logs only the reason', (tester) async {
    final (pending, signals) = await stage(tester, item());
    pending.completeError(StateError('sensitive'));
    await tester.pump();
    signals.decoded(.75);
    await tester.pumpAndSettle();
    probe.fullShown();
    expect(logs.single, contains('placeholder_state=decode_failed'));
    expect(logs.single, isNot(contains('sensitive')));
  });
}
