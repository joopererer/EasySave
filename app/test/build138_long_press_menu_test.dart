// Copyright 2026 EasySave. All rights reserved.
// build138: every long-press menu of a history card shows an icon next to
// each label, the icon of an action is the one the selection bar uses, the
// delete row is painted in the error color, and the rows follow the order
// of the selection bar.

import 'dart:async';
import 'dart:convert';

import 'package:easysave/core/dev_log.dart';
import 'package:easysave/pages/history_page.dart';
import 'package:easysave/services/download_manager.dart';
import 'package:easysave/services/gallery_locator_service.dart';
import 'package:easysave/services/history_db.dart';
import 'package:easysave/services/thumbnail_diagnostics.dart';
import 'package:easysave/widgets/verified_asset_image.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _mediaChannel = MethodChannel('easysave/media');
const _driveChannel = MethodChannel('easysave/drive');
const _driveEventChannel = MethodChannel('easysave/drive/events');
const _devLogChannel = MethodChannel('easysave/dev_log');
const _photosChannel = MethodChannel('com.fluttercandies/photo_manager');

HistoryRecord _post(String id, String title, {required FileStatus status}) =>
    HistoryRecord(
      platform: 'xhs',
      postId: id,
      postUrl: 'https://www.xiaohongshu.com/explore/$id',
      title: title,
      fileCount: 1,
      createdAt: DateTime.utc(2026, 12, 3),
      itemsJson: jsonEncode([
        {'type': 'image', 'url': 'https://cdn.example/$id.jpg'},
      ]),
      files: [
        HistoryFile(
          itemIndex: 1,
          isImage: true,
          filename: '$id.jpg',
          savedAt: 1700000000000,
          status: status,
          mediaId: status == FileStatus.found ? 'media-$id' : null,
        ),
      ],
    );

/// An image provider that never produces a frame, so a thumbnail request stays
/// in flight exactly as long as its card is mounted.
class _NeverLoadingProvider extends ImageProvider<_NeverLoadingProvider> {
  _NeverLoadingProvider(this.id);

  final String id;

  @override
  Future<_NeverLoadingProvider> obtainKey(ImageConfiguration configuration) =>
      SynchronousFuture<_NeverLoadingProvider>(this);

  @override
  ImageStreamCompleter loadImage(
    _NeverLoadingProvider key,
    ImageDecoderCallback decode,
  ) => OneFrameImageStreamCompleter(Completer<ImageInfo>().future);
}

Future<void> settle(WidgetTester tester, {int steps = 10}) async {
  for (var i = 0; i < steps; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 25)),
    );
    await tester.pump(const Duration(milliseconds: 50));
  }
}

void installHarness(WidgetTester tester) {
  SharedPreferences.setMockInitialValues({});
  HistoryDb.resetInstanceForTesting();
  GalleryLocatorService.instance.resetForTesting();
  ThumbnailDiagnostics.instance.resetForTesting();
  VerifiedAssetImage.resetKnownPresentForTesting();
  DownloadManager.instance.clearBatchesForTesting();
  DevLog.resetRecentForTesting();
  for (final channel in [_mediaChannel, _driveChannel, _driveEventChannel, _devLogChannel]) {
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (_) async => null);
  }
  tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
    _photosChannel,
    (_) async => 0,
  );
  VerifiedAssetImage.existenceForTesting = (_) async => true;
  VerifiedAssetImage.providerForTesting = (asset, original, size) =>
      _NeverLoadingProvider(asset.id);
  addTearDown(() async {
    await tester.pumpWidget(const SizedBox.shrink());
    for (final channel in [_mediaChannel, _driveChannel, _driveEventChannel, _devLogChannel, _photosChannel]) {
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
    }
    VerifiedAssetImage.providerForTesting = null;
    VerifiedAssetImage.existenceForTesting = null;
    GalleryLocatorService.instance.resetForTesting();
    HistoryDb.resetInstanceForTesting();
    ThumbnailDiagnostics.instance.resetForTesting();
    DownloadManager.instance.clearBatchesForTesting();
  });
}

/// The menu rows of the open bottom sheet, top to bottom.
List<HistoryMenuTile> _menuRows(WidgetTester tester) {
  final tiles = tester.widgetList<HistoryMenuTile>(find.byType(HistoryMenuTile)).toList();
  tiles.sort((a, b) => tester.getTopLeft(find.byWidget(a)).dy
      .compareTo(tester.getTopLeft(find.byWidget(b)).dy));
  return tiles;
}

Icon _leadingIcon(WidgetTester tester, String label) =>
    tester.widget<Icon>(find.descendant(
      of: find.widgetWithText(ListTile, label),
      matching: find.byType(Icon),
    ).first);

Color? _textColor(WidgetTester tester, String label) =>
    tester.widget<ListTile>(find.widgetWithText(ListTile, label)).textColor;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  test('redownload and delete use the icons the selection bar shows', () {
    expect(historySelectionActionIcon(HistorySelectionActionKind.redownload), Icons.refresh);
    expect(historySelectionActionIcon(HistorySelectionActionKind.delete), Icons.delete_outline);
    expect(historySelectionActionIcon(HistorySelectionActionKind.download), Icons.cloud_download_outlined);
  });

  testWidgets('a destructive menu row is painted in the error color', (tester) async {
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: ListView(children: [
      HistoryMenuTile(icon: Icons.refresh, label: '重下', onTap: () {}),
      HistoryMenuTile(icon: Icons.delete_outline, label: '删除', destructive: true, onTap: () {}),
    ]))));
    final scheme = Theme.of(tester.element(find.text('重下'))).colorScheme;
    expect(_textColor(tester, '重下'), isNull);
    expect(_leadingIcon(tester, '重下').color, isNull);
    expect(_textColor(tester, '删除'), scheme.error);
    expect(_leadingIcon(tester, '删除').color, scheme.error);
  });

  testWidgets('the selection bar draws the redownload and delete icons', (tester) async {
    await tester.pumpWidget(MaterialApp(home: Scaffold(
      bottomNavigationBar: HistorySelectionBar(
        actions: historySelectionActions(
          recoverable: [false],
          cloudOnly: [false],
          cloudOnlyFilter: false,
          postMode: true,
        ),
        onAction: (_) {},
      ),
    )));
    final icons = tester.widgetList<Icon>(find.descendant(
      of: find.byType(HistorySelectionBar),
      matching: find.byType(Icon),
    )).map((icon) => icon.icon).toList();
    expect(icons, [
      Icons.share,
      Icons.cloud_upload_outlined,
      Icons.cleaning_services_outlined,
      Icons.refresh,
      Icons.delete_outline,
    ]);
  });

  testWidgets('the menu of a post that lost both copies shows icon and label '
      'for redownload, delete and multi-select in that order', (tester) async {
    installHarness(tester);
    tester.view.physicalSize = const Size(1170, 2532);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    await tester.runAsync(() async {
      final db = await HistoryDb.instance(dbPath: ':memory:');
      HistoryDb.setInstanceForTesting(db);
      await db.clear();
      await db.upsert(_post('lost_1', '丢失的帖子', status: FileStatus.notFound));
    });

    await tester.pumpWidget(const MaterialApp(home: HistoryPage()));
    await settle(tester, steps: 12);

    await tester.longPress(find.text('丢失的帖子'));
    await settle(tester, steps: 6);

    final rows = _menuRows(tester);
    expect(rows.map((row) => row.label), ['重下', '删除', '多选']);
    expect(rows.map((row) => row.icon), [Icons.refresh, Icons.delete_outline, Icons.checklist]);
    expect(rows.map((row) => row.destructive), [false, true, false]);

    final scheme = Theme.of(tester.element(find.text('丢失的帖子'))).colorScheme;
    expect(_leadingIcon(tester, '重下').icon, Icons.refresh);
    expect(_leadingIcon(tester, '删除').icon, Icons.delete_outline);
    expect(_leadingIcon(tester, '多选').icon, Icons.checklist);
    expect(_textColor(tester, '重下'), isNull);
    expect(_textColor(tester, '删除'), scheme.error);
    expect(_textColor(tester, '多选'), isNull);
    expect(tester.takeException(), isNull);
  });

  testWidgets('the menu of a downloading post shows pause, cancel and '
      'multi-select, each with an icon and none destructive', (tester) async {
    installHarness(tester);
    tester.view.physicalSize = const Size(1170, 2532);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    await tester.runAsync(() async {
      final db = await HistoryDb.instance(dbPath: ':memory:');
      HistoryDb.setInstanceForTesting(db);
      await db.clear();
      await db.upsert(_post('dl_1', '下载中的帖子', status: FileStatus.found));
    });
    final job = DownloadJob(
      key: 'dl_1',
      label: 'file',
      filename: 'dl_1.jpg',
      urls: ['https://cdn.example/dl_1.jpg'],
      isImage: true,
      itemIndex: 1,
    )..state = JobState.active;
    DownloadManager.instance.setBatchForTesting(DownloadBatch(
      batchId: 'batch-dl_1',
      album: 'EasySave',
      postUrl: 'https://www.xiaohongshu.com/explore/dl_1',
      platform: 'xhs',
      postId: 'dl_1',
      jobs: [job],
      updatedAt: DateTime.now().millisecondsSinceEpoch,
    ));

    await tester.pumpWidget(const MaterialApp(home: HistoryPage()));
    await settle(tester, steps: 12);

    await tester.longPress(find.text('下载中的帖子'));
    await settle(tester, steps: 6);

    final rows = _menuRows(tester);
    expect(rows.map((row) => row.label), ['暂停下载', '取消下载', '多选']);
    expect(rows.map((row) => row.icon), [Icons.pause, Icons.close, Icons.checklist]);
    expect(rows.every((row) => !row.destructive), isTrue);
    for (final label in ['暂停下载', '取消下载', '多选']) {
      expect(_leadingIcon(tester, label).icon, rows.firstWhere((row) => row.label == label).icon);
      expect(_textColor(tester, label), isNull);
    }
    expect(tester.takeException(), isNull);
  });
}
