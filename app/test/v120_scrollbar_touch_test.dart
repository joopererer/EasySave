// v1.20 (build 207): the fast scrollbar of the saved page takes touches only right
// around its visible thumb, never on the bars above the list.

import 'dart:async';
import 'dart:convert';

import 'package:easysave/pages/download_queue_page.dart';
import 'package:easysave/pages/history_page.dart';
import 'package:easysave/pages/upload_queue_page.dart';
import 'package:easysave/services/download_manager.dart';
import 'package:easysave/services/gallery_locator_service.dart';
import 'package:easysave/services/history_db.dart';
import 'package:easysave/services/local_thumbnail_queue.dart';
import 'package:easysave/services/thumbnail_diagnostics.dart';
import 'package:easysave/widgets/history_cards.dart';
import 'package:easysave/widgets/history_fast_scrollbar.dart';
import 'package:easysave/widgets/verified_asset_image.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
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

final _thumb = find.byKey(const ValueKey('fast_scrollbar_thumb'));
final _target = find.byKey(const ValueKey('fast_scrollbar_hit_target'));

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

HistoryRecord _post(int i) => HistoryRecord(
  platform: 'xhs',
  postId: 'post_$i',
  title: 'Post Title $i',
  authorName: 'Author $i',
  postUrl: 'https://example.com/post_$i',
  fileCount: 1,
  createdAt: DateTime.now().subtract(Duration(minutes: i)),
  itemsJson: jsonEncode([
    {'type': 'image', 'url': 'file_$i.jpg', 'width': 300, 'height': 400},
  ]),
  files: [
    HistoryFile(
      filename: 'file_$i.jpg',
      savedAt: 1000 + i,
      itemIndex: 1,
      isImage: true,
      status: FileStatus.cloudOnly,
      mediaId: 'asset-$i',
    ),
  ],
);

Future<void> _settle(WidgetTester tester, {int rounds = 10}) async {
  for (var i = 0; i < rounds; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 15)),
    );
    await tester.pump(const Duration(milliseconds: 30));
  }
}

Future<void> _openPage(WidgetTester tester) async {
  SharedPreferences.setMockInitialValues({
    'historyView': 'posts',
    'historyLayout': 'waterfall',
  });
  HistoryDb.resetInstanceForTesting();
  GalleryLocatorService.instance.resetForTesting();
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
    await tester.pump(const Duration(seconds: 2));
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
  tester.view.physicalSize = const Size(400, 860);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(const MaterialApp(home: HistoryPage()));
  await pumpUntilUi(
    tester,
    description: 'all posts are read and shown',
    ready: () => _page(tester).recordCountForTesting == 40 &&
        find.byType(WaterfallPostCard).evaluate().isNotEmpty,
    frameDuration: const Duration(milliseconds: 20),
  );
  await _settle(tester);
}

dynamic _page(WidgetTester tester) => tester.state(find.byType(HistoryPage));

/// Shows the thumb while the list rests at its very top.
Future<void> _showThumbAtTop(WidgetTester tester) async {
  final page = _page(tester);
  page.scrollToForTesting(1.0);
  await tester.pump();
  page.scrollToForTesting(0.0);
  await tester.pump(const Duration(milliseconds: 200));
  expect(page.scrollOffsetForTesting, 0);
}

Future<void> _select(WidgetTester tester) async {
  await tester.longPress(find.byType(WaterfallPostCard).first);
  await pumpUntilUi(
    tester,
    description: 'the first post is selected',
    ready: () => find.text('已选 1 项').evaluate().isNotEmpty,
    frameDuration: const Duration(milliseconds: 20),
  );
  await _settle(tester, rounds: 4);
  expect(find.text('已选 1 项'), findsOneWidget);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  /// Lets the thumb fade out so no timer outlives the test.
  Future<void> finish(WidgetTester tester) async {
    await tester.pump(const Duration(milliseconds: 1600));
    await tester.pump(const Duration(milliseconds: 300));
    LocalThumbnailQueue.instance.setScrollDragActive(
      false,
      settleDelay: Duration.zero,
    );
  }

  for (final selecting in [false, true]) {
    final mode = selecting ? 'selection' : 'normal';

    testWidgets('$mode mode: the touch area stays with the thumb', (
      tester,
    ) async {
      await _openPage(tester);
      if (selecting) await _select(tester);
      await _showThumbAtTop(tester);

      final list = tester.getRect(find.byType(HistoryFastScrollbar));
      final button = tester.getRect(
        find.byKey(const Key('download_queue_button')),
      );
      final thumb = tester.getRect(_thumb);
      final touch = tester.getRect(_target);
      expect(button.bottom, lessThanOrEqualTo(list.top));
      expect(thumb.top - list.top, greaterThanOrEqualTo(8));
      expect(touch.top, greaterThanOrEqualTo(list.top));
      expect(thumb.top - touch.top, inInclusiveRange(0, 8));
      expect(touch.bottom - thumb.bottom, inInclusiveRange(0, 8));

      final page = _page(tester);
      page.scrollToForTesting(1e9);
      await tester.pump(const Duration(milliseconds: 200));
      expect(
        tester.getRect(_target).bottom,
        lessThanOrEqualTo(list.bottom),
      );
      await finish(tester);
    });

    testWidgets('$mode mode: a hidden thumb lets touches through', (
      tester,
    ) async {
      await _openPage(tester);
      if (selecting) await _select(tester);
      await _showThumbAtTop(tester);
      expect(_target.hitTestable(), findsOneWidget);
      final spot = tester.getCenter(_thumb);

      // Out of the way as soon as the fade starts, not when it ends.
      await tester.pump(const Duration(milliseconds: 1400));
      await tester.pump(const Duration(milliseconds: 20));
      expect(_target.hitTestable(), findsNothing);

      // A finger on the right edge brings it back; the card gets the touch.
      final page = _page(tester);
      await tester.dragFrom(spot + const Offset(0, 200), const Offset(0, -60));
      await tester.pump();
      expect(page.scrollOffsetForTesting, inInclusiveRange(1, 100));
      expect(_target.hitTestable(), findsOneWidget);
      await finish(tester);

      final finger = await tester.startGesture(spot + const Offset(0, 300));
      await tester.pump();
      expect(_target.hitTestable(), findsOneWidget);
      await finger.cancel();
      await finish(tester);
    });
  }

  testWidgets('selection at the top: select all and the queue buttons work', (
    tester,
  ) async {
    await _openPage(tester);
    await _select(tester);
    await _showThumbAtTop(tester);
    final page = _page(tester);

    await tester.tap(find.text('全选'));
    await tester.pump();
    expect(find.text('已选 40 项'), findsOneWidget);
    expect(find.text('取消全选'), findsOneWidget);

    // The filters stay out of reach while selecting.
    await tester.tap(
      find.byKey(const ValueKey('view_switcher_all')),
      warnIfMissed: false,
    );
    await tester.pump();
    expect(find.text('已选 40 项'), findsOneWidget);

    for (final (key, type) in [
      ('download_queue_button', DownloadQueuePage),
      ('upload_queue_button', UploadQueuePage),
    ]) {
      await _showThumbAtTop(tester);
      final button = tester.getRect(find.byKey(Key(key)));
      // The lower edge of the button is the part closest to the thumb.
      await tester.tapAt(Offset(button.center.dx, button.bottom - 2));
      await pumpUntilUi(
        tester,
        description: 'the queue page is open',
        ready: () => find.byType(type).evaluate().isNotEmpty,
        frameDuration: const Duration(milliseconds: 20),
      );
      await _settle(tester, rounds: 25);
      expect(find.byType(type), findsOneWidget, reason: key);
      expect(find.text('删除').hitTestable(), findsNothing, reason: key);
      tester.state<NavigatorState>(find.byType(Navigator).first).pop();
      await pumpUntilUi(
        tester,
        description: 'the queue page is closed',
        ready: () => find.byType(type).evaluate().isEmpty,
        frameDuration: const Duration(milliseconds: 20),
      );
      await _settle(tester, rounds: 25);
      expect(find.byType(type), findsNothing);
      expect(find.text('已选 40 项'), findsOneWidget);
    }
    expect(page.scrollOffsetForTesting, 0);
    expect(find.byType(Chip), findsNothing);
    await finish(tester);
  });

  testWidgets('selection at the top: 下载到本机 starts the restore', (
    tester,
  ) async {
    await _openPage(tester);
    await _select(tester);
    await _showThumbAtTop(tester);
    final page = _page(tester);

    await tester.tap(find.text('下载到本机'));
    await pumpUntilUi(
      tester,
      description: 'the restore is announced and the selection ends',
      ready: () => find.byType(SnackBar).evaluate().isNotEmpty &&
          find.text('已选 1 项').evaluate().isEmpty,
      frameDuration: const Duration(milliseconds: 20),
    );
    await _settle(tester);

    expect(find.text('已选 1 项'), findsNothing);
    expect(find.byType(SnackBar), findsOneWidget);
    expect(page.scrollOffsetForTesting, 0);
    await finish(tester);
    await tester.pump(const Duration(seconds: 5));
  });
}
