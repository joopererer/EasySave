// v1.20 (build 207): the frame timing developer option also tells what the
// saved page did in a window, and can leave one paint effect of a card out.

import 'dart:async';
import 'dart:convert';

import 'package:easysave/pages/history_page.dart';
import 'package:easysave/services/download_manager.dart';
import 'package:easysave/services/drive_upload_service.dart';
import 'package:easysave/services/frame_timing_log.dart';
import 'package:easysave/services/gallery_locator_service.dart';
import 'package:easysave/services/history_db.dart';
import 'package:easysave/services/thumbnail_diagnostics.dart';
import 'package:easysave/widgets/drive_backup_badge.dart';
import 'package:easysave/widgets/history_cards.dart';
import 'package:easysave/widgets/verified_asset_image.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'support/pump_until_ui.dart';

const _channels = [
  MethodChannel('easysave/media'),
  MethodChannel('easysave/drive'),
  MethodChannel('easysave/drive/events'),
  MethodChannel('easysave/dev_log'),
  MethodChannel('easysave/gesture_exclusion'),
  MethodChannel('com.fluttercandies/photo_manager'),
];

class _NeverLoadingProvider extends ImageProvider<_NeverLoadingProvider> {
  @override
  Future<_NeverLoadingProvider> obtainKey(ImageConfiguration configuration) =>
      SynchronousFuture<_NeverLoadingProvider>(this);

  @override
  ImageStreamCompleter loadImage(
    _NeverLoadingProvider key,
    ImageDecoderCallback decode,
  ) => OneFrameImageStreamCompleter(Completer<ImageInfo>().future);
}

HistoryRecord _post(int i, {String? title}) => HistoryRecord(
  platform: 'xhs',
  postId: 'post_$i',
  title: title ?? 'Post Title $i',
  authorName: 'Author $i',
  postUrl: 'https://example.com/post_$i',
  fileCount: 1,
  createdAt: DateTime(2026, 12, 25).subtract(Duration(minutes: i)),
  itemsJson: jsonEncode([
    {'type': 'image', 'url': 'file_$i.jpg', 'width': 300, 'height': 400},
  ]),
  files: [
    HistoryFile(
      filename: 'file_$i.jpg',
      savedAt: 1000 + i,
      itemIndex: 1,
      isImage: true,
      status: FileStatus.found,
      mediaId: 'asset-$i',
    ),
  ],
);

Future<void> _settle(WidgetTester tester, {int rounds = 12}) async {
  for (var i = 0; i < rounds; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 15)),
    );
    await tester.pump(const Duration(milliseconds: 50));
  }
}

Future<void> _openPage(WidgetTester tester, {String view = 'posts'}) async {
  SharedPreferences.setMockInitialValues({
    'historyView': view,
    'historyLayout': 'waterfall',
  });
  HistoryDb.resetInstanceForTesting();
  GalleryLocatorService.instance.resetForTesting();
  GalleryLocatorService.instance.hasAccessForTesting = true;
  ThumbnailDiagnostics.instance.resetForTesting();
  VerifiedAssetImage.resetKnownPresentForTesting();
  DownloadManager.instance.clearBatchesForTesting();
  final messenger = tester.binding.defaultBinaryMessenger;
  for (final channel in _channels) {
    messenger.setMockMethodCallHandler(channel, (_) async => null);
  }
  VerifiedAssetImage.existenceForTesting = (_) async => true;
  VerifiedAssetImage.providerForTesting = (_, _, _) => _NeverLoadingProvider();
  addTearDown(() async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 6));
    FrameTimingLog.instance.setCountingForTesting(false);
    FrameTimingLog.instance.probe.value = RasterProbe.normal;
    for (final channel in _channels) {
      messenger.setMockMethodCallHandler(channel, null);
    }
    VerifiedAssetImage.providerForTesting = null;
    VerifiedAssetImage.existenceForTesting = null;
    GalleryLocatorService.instance.resetForTesting();
    HistoryDb.resetInstanceForTesting();
    DownloadManager.instance.clearBatchesForTesting();
  });
  await tester.runAsync(() async {
    final db = await HistoryDb.instance(dbPath: ':memory:');
    HistoryDb.setInstanceForTesting(db);
    await db.clear();
    for (var i = 0; i < 40; i++) {
      await db.upsert(
        _post(i),
        restoreDeleted: true,
        userSave: true,
        source: 'test',
      );
    }
  });
  // The size of James's phone: 1080x2400 at 440 dpi.
  tester.view.physicalSize = const Size(1080, 2400);
  tester.view.devicePixelRatio = 2.75;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(const MaterialApp(home: HistoryPage()));
  await pumpUntilUi(
    tester,
    description: 'all posts are read and shown',
    ready: () => (tester.state(find.byType(HistoryPage)) as dynamic).recordCountForTesting == 40 &&
        find.byType(HistoryThumb).evaluate().isNotEmpty,
    frameDuration: const Duration(milliseconds: 20),
  );
  await _settle(tester);
}

/// Render objects painted while [action] runs.
Future<Map<String, int>> _painted(Future<void> Function() action) async {
  final painted = <String, int>{};
  debugOnProfilePaint = (object) {
    final name = object.runtimeType.toString();
    painted[name] = (painted[name] ?? 0) + 1;
  };
  try {
    await action();
  } finally {
    debugOnProfilePaint = null;
  }
  return painted;
}

int _sum(Map<String, int> painted) => painted.values.fold(0, (a, b) => a + b);

({int shadows, int clips, int gradients, int layers}) _effects(
  WidgetTester tester,
) {
  var shadows = 0, clips = 0, gradients = 0, layers = 0;
  final screen = Offset.zero & tester.view.physicalSize / 2.75;
  void visit(RenderObject object) {
    if (object is RenderBox && object.hasSize) {
      final rect = object.localToGlobal(Offset.zero) & object.size;
      if (rect.overlaps(screen)) {
        if (object is RenderDecoratedBox && object.decoration is BoxDecoration) {
          final box = object.decoration as BoxDecoration;
          shadows += box.boxShadow?.length ?? 0;
          if (box.gradient != null) gradients++;
        }
        if (object is RenderClipRRect && object.clipBehavior != Clip.none) {
          clips++;
          if (object.clipBehavior == Clip.antiAliasWithSaveLayer) layers++;
        }
        if (object is RenderOpacity &&
            object.opacity > 0 &&
            object.opacity < 1) {
          layers++;
        }
        if (object is RenderBackdropFilter || object is RenderShaderMask) {
          layers++;
        }
      }
    }
    object.visitChildrenForSemantics(visit);
  }

  visit(tester.renderObject(find.byType(HistoryPage)));
  return (shadows: shadows, clips: clips, gradients: gradients, layers: layers);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  for (final view in ['posts', 'all']) {
    testWidgets('$view: effects on one screen and what a scroll repaints', (
      tester,
    ) async {
      await _openPage(tester, view: view);
      final page = tester.state(find.byType(HistoryPage)) as dynamic;
      page.scrollToForTesting(300.0);
      await tester.pump();
      final effects = _effects(tester);
      debugPrint('MEASURE $view effects=$effects');
      expect(effects.layers, 0, reason: 'no saveLayer on a plain screen');

      page.scrollToForTesting(301.0);
      await tester.pump(const Duration(milliseconds: 400));
      final scroll = await _painted(() async {
        page.scrollToForTesting(303.0);
        await tester.pump();
      });
      debugPrint('MEASURE $view scroll_2px total=${_sum(scroll)} cards=${scroll['RenderAspectRatio'] ?? 0}');
      // The cards keep their own layer: moving them does not paint them again.
      // What is painted is the bar row around the list.
      expect(scroll['RenderClipRRect'] ?? 0, 0);
      expect(scroll['RenderAspectRatio'] ?? 0, 0);
      await tester.pump(const Duration(seconds: 2));
      await tester.pump(const Duration(milliseconds: 300));
    });
  }

  testWidgets('a spinning badge repaints only itself', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Center(
          child: DriveBackupBadge(state: DriveBackupState.uploading),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 100));
    final painted = await _painted(
      () => tester.pump(const Duration(milliseconds: 16)),
    );
    debugPrint('MEASURE badge_frame total=${_sum(painted)} $painted');
    expect(_sum(painted), lessThanOrEqualTo(3));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('counts what one changed post costs', (tester) async {
    await _openPage(tester);
    final log = FrameTimingLog.instance..setCountingForTesting(true);
    await tester.runAsync(() async {
      final db = await HistoryDb.instance();
      await db.upsert(
        _post(0, title: 'changed'),
        restoreDeleted: true,
        userSave: true,
        source: 'test',
      );
    });
    await pumpUntilUi(
      tester,
      description: 'the page has read the changed post',
      ready: () => log.countForTesting('refresh_db') > 0 &&
          log.countForTesting('trigger_notify-upsert') > 0,
      frameDuration: const Duration(milliseconds: 20),
    );
    await _settle(tester, rounds: 25);
    debugPrint(
      'MEASURE one_upsert refresh_db=${log.countForTesting('refresh_db')} '
      'rebuild_media=${log.countForTesting('page_rebuild_media')} '
      'rebuild_locator=${log.countForTesting('page_rebuild_locator')} '
      'grids=${log.gridsForTesting} cards=${log.cardsForTesting} '
      'badge_state=${log.countForTesting('badge_state')} '
      'visible=${find.byType(WaterfallPostCard).evaluate().length}',
    );
    expect(log.countForTesting('refresh_db'), greaterThan(0));
    expect(log.countForTesting('trigger_notify-upsert'), 1);
  });

  testWidgets('the raster comparison leaves out one effect at a time', (
    tester,
  ) async {
    await _openPage(tester);
    final normal = _effects(tester);
    expect(normal.shadows, greaterThan(0));
    expect(normal.gradients, greaterThan(0));
    final probe = FrameTimingLog.instance.probe;

    probe.value = RasterProbe.noShadow;
    await tester.pump();
    var now = _effects(tester);
    expect(now.shadows, lessThan(normal.shadows));
    expect(now.clips, normal.clips);
    expect(now.gradients, normal.gradients);

    probe.value = RasterProbe.noClip;
    await tester.pump();
    now = _effects(tester);
    expect(now.shadows, normal.shadows);
    expect(now.clips, lessThan(normal.clips));

    probe.value = RasterProbe.noGradient;
    await tester.pump();
    expect(_effects(tester).gradients, lessThan(normal.gradients));

    probe.value = RasterProbe.noImage;
    await tester.pump();
    expect(find.byType(HistoryThumb), findsNothing);

    probe.value = RasterProbe.normal;
    await tester.pump();
    expect(_effects(tester), normal);
    expect(find.byType(HistoryThumb), findsWidgets);
  });

  test('work is timed only while the option is on', () {
    final log = FrameTimingLog.instance;
    expect(log.work('x', () => 3), 3);
    log.count('x');
    expect(log.countForTesting('x'), 0);
    log.setCountingForTesting(true);
    log.count('x', 2);
    expect(log.countForTesting('x'), 2);
    expect(() => log.work('x', () => throw StateError('kept')), throwsStateError);
    log.setCountingForTesting(false);
    expect(log.countForTesting('x'), 0);
  });
}
