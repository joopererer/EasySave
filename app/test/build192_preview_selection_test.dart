import 'dart:io';

import 'package:easysave/core/models.dart';
import 'package:easysave/pages/preview_page.dart';
import 'package:easysave/services/preview_video.dart';
import 'package:easysave/widgets/gallery_browser.dart';
import 'package:easysave/widgets/gallery_video_controls.dart';
import 'package:easysave/widgets/shared.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:video_player/video_player.dart';

class _Movie extends VideoPlayerController {
  _Movie()
    : super.file(
        File('../spec/fixtures/provenance_golden/live_1_video/input.mp4'),
      );

  @override
  Future<void> initialize() async => value = const VideoPlayerValue(
    isInitialized: true,
    duration: Duration(seconds: 10),
    size: Size(320, 240),
  );

  @override
  Future<void> pause() async => value = value.copyWith(isPlaying: false);

  @override
  Future<void> play() async => value = value.copyWith(isPlaying: true);
}

ParsedPost _post(int count) => ParsedPost(
  platform: 'x',
  id: 'preview-192',
  url: 'https://x.com/i/status/1234',
  author: PostAuthor(),
  items: List.generate(count, (_) => MediaItem(type: 'image', url: '')),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final original = galleryNetworkPreview;
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    GalleryBrowserPage.remoteSizeFetcherForTesting = (_) async =>
        291 * 1024 * 1024;
  });
  tearDown(() {
    galleryNetworkPreview = original;
    GalleryBrowserPage.remoteSizeFetcherForTesting = null;
  });

  testWidgets(
    'a large video shows real progress and replaces loading on failure',
    (tester) async {
      var retried = false;
      await tester.pumpWidget(
        const MaterialApp(
          home: PreviewVideoLoadStatus(
            progress: PreviewTransferProgress(
              145 * 1024 * 1024,
              291 * 1024 * 1024,
            ),
          ),
        ),
      );
      expect(find.text('加载中 49%'), findsOneWidget);
      expect(
        tester
            .widget<CircularProgressIndicator>(
              find.byType(CircularProgressIndicator),
            )
            .value,
        0.49,
      );
      await tester.pumpWidget(
        MaterialApp(
          home: PreviewVideoLoadStatus(
            error: largePreviewFailureMessage,
            onRetry: () => retried = true,
          ),
        ),
      );
      expect(find.byType(CircularProgressIndicator), findsNothing);
      await tester.tap(find.text('重试'));
      expect(retried, isTrue);
    },
  );

  testWidgets('a single grid item stays selected with no checkbox', (
    tester,
  ) async {
    await tester.pumpWidget(MaterialApp(home: PreviewPage(post: _post(1))));
    await tester.pump();
    expect(find.byKey(const ValueKey('preview_select_0')), findsNothing);
    expect(find.text('全不选'), findsNothing);
    expect(
      tester.widget<GradientButton>(find.byType(GradientButton)).label,
      '保存到相册（1）',
    );
    expect(
      tester.widget<GradientButton>(find.byType(GradientButton)).onPressed,
      isNotNull,
    );
    await tester.tap(find.byKey(const ValueKey('preview_item_0')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(tester.widget<GalleryBrowserPage>(find.byType(GalleryBrowserPage)).selectedIndices, {0});
    expect(find.byKey(const Key('browser_select_toggle')), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('multi grid changes selection only when its checkbox is tapped', (
    tester,
  ) async {
    await tester.pumpWidget(MaterialApp(home: PreviewPage(post: _post(2))));
    await tester.pump();
    expect(find.text('保存到相册（2）'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('preview_select_0')));
    await tester.pump();
    expect(find.text('保存到相册（1）'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('preview_item_0')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    final gallery = find.byType(GalleryBrowserPage);
    expect(tester.widget<GalleryBrowserPage>(gallery).selectedIndices, {1});
    await tester.pumpWidget(const SizedBox.shrink());
  });

  Future<void> openVideo(
    WidgetTester tester,
    int count,
    List<Set<int>> selections,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: GalleryBrowserPage(
          authorName: 'a',
          title: 't',
          platform: 'x',
          postUrl: '',
          showSave: true,
          selectedIndices: {for (var i = 0; i < count; i++) i},
          onSelectionChanged: (value) => selections.add(Set.of(value)),
          items: List.generate(
            count,
            (i) => GalleryBrowserItem(
              index: i,
              type: 'video',
              url: 'https://video.twimg.com/test$i.mp4',
              isImage: false,
              width: 320,
              height: 240,
              sizeBytes: 291 * 1024 * 1024,
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
  }

  testWidgets('single fullscreen video plays without selection controls', (
    tester,
  ) async {
    final movie = _Movie();
    galleryNetworkPreview = (url, platform, {item}) async => movie;
    final selections = <Set<int>>[];
    await openVideo(tester, 1, selections);
    expect(find.byKey(const Key('browser_select_toggle')), findsNothing);
    expect(find.byKey(const Key('clear_selection')), findsNothing);
    expect(
      tester
          .widget<FilledButton>(find.byKey(const Key('browser_primary_action')))
          .onPressed,
      isNotNull,
    );
    await tester.tap(find.byTooltip('继续播放').first);
    await tester.pump();
    expect(movie.value.isPlaying, isTrue);
    expect(selections, isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('multi fullscreen video play does not toggle selection', (
    tester,
  ) async {
    final movies = <_Movie>[];
    galleryNetworkPreview = (url, platform, {item}) async {
      final movie = _Movie();
      movies.add(movie);
      return movie;
    };
    final selections = <Set<int>>[];
    await openVideo(tester, 2, selections);
    await tester.tap(find.byTooltip('继续播放').first);
    await tester.pump();
    expect(movies.any((movie) => movie.value.isPlaying), isTrue);
    expect(selections, isEmpty);
    await tester.tap(find.byKey(const Key('browser_select_toggle')));
    await tester.pump();
    expect(selections.single, {1});
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('network preview failure stops loading and offers retry', (
    tester,
  ) async {
    var attempts = 0;
    galleryNetworkPreview = (url, platform, {item}) async {
      if (++attempts == 1) throw StateError('synthetic');
      return _Movie();
    };
    await openVideo(tester, 1, []);
    expect(find.text(largePreviewFailureMessage), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    await tester.tap(find.text('重试'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(attempts, 2);
    expect(find.text(largePreviewFailureMessage), findsNothing);
    expect(find.byTooltip('继续播放'), findsWidgets);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
