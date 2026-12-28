// v1.20 (build 208): a refresh of the saved page costs only what changed.

import 'dart:async';
import 'dart:convert';

import 'package:easysave/pages/history_page.dart';
import 'package:easysave/services/download_manager.dart';
import 'package:easysave/services/frame_timing_log.dart';
import 'package:easysave/services/gallery_locator_service.dart';
import 'package:easysave/services/history_db.dart';
import 'package:easysave/services/history_deletion.dart';
import 'package:easysave/services/history_io.dart';
import 'package:easysave/services/thumbnail_diagnostics.dart';
import 'package:easysave/widgets/history_cards.dart';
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

/// A record whose delete fails.
class _BrokenRecord extends HistoryRecord {
  _BrokenRecord()
    : super(
        platform: 'xhs',
        postId: 'broken',
        postUrl: '',
        fileCount: 0,
        createdAt: DateTime(2026),
      );

  @override
  int? get id => throw StateError('broken');
}

HistoryRecord _post(int i, {String? title, int files = 1}) => HistoryRecord(
  platform: 'xhs',
  postId: 'post_$i',
  title: title ?? 'Post Title $i',
  authorName: 'Author $i',
  postUrl: 'https://example.com/post_$i',
  fileCount: files,
  createdAt: DateTime(2026, 12, 25).subtract(Duration(minutes: i)),
  itemsJson: jsonEncode([
    for (var f = 1; f <= files; f++)
      {
        'type': 'image',
        'url': 'file_${i}_$f.jpg',
        'width': 300,
        'height': 400,
      },
  ]),
  files: [
    for (var f = 1; f <= files; f++)
      HistoryFile(
        filename: 'file_${i}_$f.jpg',
        savedAt: 1000 + i,
        itemIndex: f,
        isImage: true,
        status: FileStatus.found,
        mediaId: 'asset-$i-$f',
      ),
  ],
);

Future<void> _settle(WidgetTester tester, {int rounds = 15}) async {
  for (var i = 0; i < rounds; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 15)),
    );
    await tester.pump(const Duration(milliseconds: 100));
  }
}

Future<HistoryDb> _openPage(WidgetTester tester) async {
  SharedPreferences.setMockInitialValues({
    'historyView': 'posts',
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
    for (final channel in _channels) {
      messenger.setMockMethodCallHandler(channel, null);
    }
    VerifiedAssetImage.providerForTesting = null;
    VerifiedAssetImage.existenceForTesting = null;
    GalleryLocatorService.instance.resetForTesting();
    HistoryDb.resetInstanceForTesting();
    DownloadManager.instance.clearBatchesForTesting();
  });
  late HistoryDb db;
  await tester.runAsync(() async {
    db = await HistoryDb.instance(dbPath: ':memory:');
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
  tester.view.physicalSize = const Size(1080, 2400);
  tester.view.devicePixelRatio = 2.75;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(const MaterialApp(home: HistoryPage()));
  await pumpUntilUi(
    tester,
    description: 'all posts are read and shown',
    ready: () => (tester.state(find.byType(HistoryPage)) as dynamic).recordCountForTesting == 40 &&
        find.byType(WaterfallPostCard).evaluate().isNotEmpty,
    frameDuration: const Duration(milliseconds: 20),
  );
  await _settle(tester);
  return db;
}

DownloadBatch _batch(String id, JobState state) => DownloadBatch(
  batchId: id,
  album: 'EasySave',
  postUrl: 'https://example.com/$id',
  platform: 'xhs',
  postId: id,
  authorName: 'author',
  title: id,
  jobs: [
    DownloadJob(
      key: '$id-1',
      label: '1',
      filename: '$id.jpg',
      urls: ['https://img/$id.jpg'],
      isImage: true,
      itemIndex: 1,
    )..state = state,
  ],
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  group('comparing a record', () {
    final fileMap = <String, Object?>{
      'filename': 'a.jpg',
      'saved_at': 5,
      'media_id': 'm1',
      'status': 'found',
      'item_index': 1,
      'is_image': 1,
      'asset_id': 'as1',
      'relative_path': 'Pictures/EasySave/',
      'item_count': 2,
      'captured_by': 'c',
      'size': 10,
      'not_original': 1,
      'pair_id': 'p#1',
      'undecodable': 0,
      'md5': 'x',
      'row_ver': 'download',
      'drive_file_id': 'd1',
      'mime_type': 'image/jpeg',
      'freed_at': 9,
    };
    final other = <String, Object?>{
      'filename': 'b.jpg',
      'saved_at': 6,
      'media_id': 'm2',
      'status': 'deleted',
      'item_index': 2,
      'is_image': 0,
      'asset_id': 'as2',
      'relative_path': 'DCIM/',
      'item_count': 3,
      'captured_by': 'd',
      'size': 11,
      'not_original': 0,
      'pair_id': 'p#2',
      'undecodable': 1,
      'md5': 'y',
      'row_ver': 'gallery-scan',
      'drive_file_id': 'd2',
      'mime_type': 'image/png',
      'freed_at': 8,
    };

    test('sees every stored field of a file', () {
      final base = HistoryFile.fromMap(fileMap);
      expect(base.toMap().keys.toSet(), fileMap.keys.toSet());
      expect(base.sameContent(HistoryFile.fromMap({...fileMap})), isTrue);
      for (final key in fileMap.keys) {
        final changed = HistoryFile.fromMap({...fileMap, key: other[key]});
        expect(base.sameContent(changed), isFalse, reason: key);
      }
    });

    test('sees every stored field of a record', () {
      Map<String, Object?> row() => {
        'id': 1,
        'platform': 'xhs',
        'platform_display_name': 'A',
        'post_id': 'p',
        'author_name': 'a',
        'title': 't',
        'caption': 'c',
        'ai_label': 'l',
        'ai_label_source': 's',
        'thumbnail_url': 'u',
        'post_url': 'pu',
        'file_count': 1,
        'created_at': 1000,
        'items_json': '[]',
        'files_json': jsonEncode([fileMap]),
        'is_deleted': 0,
        'download_error': 'e',
        'tags_updated_at': 3,
      };
      final base = HistoryRecord.fromMap(row());
      expect(
        {...base.toMap().keys, 'id'},
        row().keys.toSet(),
        reason: 'a new column must be compared as well',
      );
      expect(base.sameContent(HistoryRecord.fromMap(row())), isTrue);
      final changes = <String, Object?>{
        'id': 2,
        'platform': 'x',
        'platform_display_name': 'B',
        'post_id': 'q',
        'author_name': 'b',
        'title': 'u',
        'caption': 'd',
        'ai_label': 'm',
        'ai_label_source': 't',
        'thumbnail_url': 'v',
        'post_url': 'pv',
        'file_count': 2,
        'created_at': 2000,
        'items_json': '[{}]',
        'files_json': jsonEncode([
          {...fileMap, 'size': 11},
        ]),
        'is_deleted': 1,
        'download_error': null,
        'tags_updated_at': 4,
      };
      expect(changes.keys.toSet(), row().keys.toSet());
      for (final MapEntry(:key, :value) in changes.entries) {
        final changed = HistoryRecord.fromMap({...row(), key: value});
        expect(base.sameContent(changed), isFalse, reason: key);
      }
    });

    test('an unchanged post keeps its object', () {
      final shown = [for (var i = 0; i < 3; i++) _post(i)];
      final read = [_post(3), _post(0), _post(1, title: 'new'), _post(2)];
      final kept = keepUnchangedRecords(shown, read);
      expect(kept.map((r) => r.postId), ['post_3', 'post_0', 'post_1', 'post_2']);
      expect(identical(kept[1], shown[0]), isTrue);
      expect(kept[2].title, 'new');
      expect(identical(kept[3], shown[2]), isTrue);
    });

    test('577 unchanged records', () {
      List<HistoryRecord> all() => [
        for (var i = 0; i < 577; i++) _post(i, files: 6),
      ];
      final shown = all();
      final read = all();
      final before = Stopwatch()..start();
      for (var i = 0; i < shown.length; i++) {
        mapEquals(shown[i].toMap(), read[i].toMap());
      }
      before.stop();
      final after = Stopwatch()..start();
      final kept = keepUnchangedRecords(shown, read);
      after.stop();
      debugPrint(
        'MEASURE compare_577 before_us=${before.elapsedMicroseconds} '
        'after_us=${after.elapsedMicroseconds}',
      );
      expect(identical(kept.last, shown.last), isTrue);
    });
  });

  testWidgets('close requests are joined, a single one runs at once', (
    tester,
  ) async {
    var runs = 0;
    final refresh = RefreshCoalescer(
      () => runs++,
      quiet: const Duration(milliseconds: 400),
      maxWait: const Duration(seconds: 1),
      now: tester.binding.clock.now,
    );
    refresh.request();
    expect(runs, 1);
    refresh.request();
    refresh.request();
    expect(runs, 1);
    await tester.pump(const Duration(milliseconds: 399));
    expect(runs, 1);
    await tester.pump(const Duration(milliseconds: 1));
    expect(runs, 2);

    // A steady stream still refreshes within the longest wait.
    for (var i = 0; i < 11; i++) {
      refresh.request();
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(runs, 3);

    // A refresh from another path covers what was waiting.
    refresh.request();
    refresh.covered();
    await tester.pump(const Duration(seconds: 2));
    expect(runs, 3);

    refresh.request();
    expect(runs, 4);
    refresh.request();
    refresh.dispose();
    await tester.pump(const Duration(seconds: 2));
    expect(runs, 4);
  });

  group('deleting', () {
    late HistoryDb db;
    late List<String> reasons;
    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      HistoryDb.resetInstanceForTesting();
      db = await HistoryDb.instance(dbPath: ':memory:');
      HistoryDb.setInstanceForTesting(db);
      await db.clear();
      for (var i = 0; i < 6; i++) {
        await db.upsert(_post(i), source: 'test');
      }
      reasons = [];
      db.addListener(() => reasons.add(db.lastChangeReason));
    });
    tearDown(HistoryDb.resetInstanceForTesting);

    Future<void> delete(List<HistoryRecord> records) => deleteHistoryRecords(
      db,
      records,
      cancelDownloads: (_) async {},
      clearQueue: (_) async {},
    );

    test('several posts is reported once, after the last one', () async {
      final records = await db.recent();
      int? left;
      db.addListener(() => db.recent().then((r) => left = r.length));
      await delete(records.take(5).toList());
      await historyBackgroundSettled();
      await waitFor(
        () => left == 1,
        description: 'the listener has read what is left',
      );
      expect(reasons, ['delete count=5']);
      expect(left, 1);
    });

    test('one post is reported as before', () async {
      final record = (await db.recent()).first;
      await delete([record]);
      expect(reasons, ['delete id=${record.id} rows=1']);
    });

    test('a failure half way still reports what was deleted', () async {
      final records = await db.recent();
      await expectLater(
        delete([...records.take(2), _BrokenRecord(), records.last]),
        throwsStateError,
      );
      expect(reasons, ['delete count=2']);
      expect(await db.recent(), hasLength(4));
    });
  });

  testWidgets('a refresh without changes rebuilds nothing', (tester) async {
    final db = await _openPage(tester);
    final log = FrameTimingLog.instance..setCountingForTesting(true);
    db.notifyChanged('test');
    await pumpUntilUi(
      tester,
      description: 'the page has read the history again',
      ready: () => log.countForTesting('refresh_db') > 0,
      frameDuration: const Duration(milliseconds: 20),
    );
    await waitForHistoryCatalogTransactions(tester);
    await _settle(tester);
    expect(log.countForTesting('refresh_db'), 1);
    expect(log.gridsForTesting, 0);
    expect(log.cardsForTesting, 0);
    expect(log.countForTesting('page_rebuild_media'), 0);
  });

  testWidgets('a changed post rebuilds only its card', (tester) async {
    final db = await _openPage(tester);
    final log = FrameTimingLog.instance..setCountingForTesting(true);
    await tester.runAsync(
      () => db.upsert(
        _post(0, title: 'changed'),
        restoreDeleted: true,
        source: 'test',
      ),
    );
    await pumpUntilUi(
      tester,
      description: 'the changed title is shown',
      ready: () => find.textContaining('changed').evaluate().isNotEmpty,
      frameDuration: const Duration(milliseconds: 20),
    );
    await _settle(tester);
    expect(find.textContaining('changed'), findsWidgets);
    expect(log.gridsForTesting, 0);
    expect(log.cardsForTesting, 1);
  });

  testWidgets('a burst of changes is read at most twice', (tester) async {
    final db = await _openPage(tester);
    final log = FrameTimingLog.instance..setCountingForTesting(true);
    for (var i = 0; i < 10; i++) {
      db.notifyChanged('test');
    }
    await pumpUntilUi(
      tester,
      description: 'the page has read the history again',
      ready: () => log.countForTesting('refresh_db') > 0,
      frameDuration: const Duration(milliseconds: 20),
    );
    await _settle(tester);
    expect(log.countForTesting('refresh_db'), inInclusiveRange(1, 2));
  });

  testWidgets('deleting several selected posts reads the history once', (
    tester,
  ) async {
    final db = await _openPage(tester);
    await tester.longPress(find.byType(WaterfallPostCard).first);
    await pumpUntilUi(
      tester,
      description: 'the first post is selected',
      ready: () => find.text('已选 1 项').evaluate().isNotEmpty,
      frameDuration: const Duration(milliseconds: 20),
    );
    await _settle(tester);
    for (var i = 1; i < 3; i++) {
      final card = tester.getRect(find.byType(WaterfallPostCard).at(i));
      await tester.tapAt(card.topCenter + const Offset(0, 60));
      // Past the time in which a second tap would be a double tap.
      await tester.pump(const Duration(milliseconds: 400));
    }
    expect(find.text('已选 3 项'), findsOneWidget);
    await tester.tap(find.text('删除').hitTestable().last);
    await pumpUntilUi(
      tester,
      description: 'the confirmation is open',
      ready: () =>
          find.widgetWithText(FilledButton, '删除').evaluate().isNotEmpty,
      frameDuration: const Duration(milliseconds: 20),
    );
    await _settle(tester);
    final log = FrameTimingLog.instance..setCountingForTesting(true);
    await tester.tap(find.widgetWithText(FilledButton, '删除').last);
    await pumpUntilUi(
      tester,
      description: 'the deleted posts are gone from the page',
      ready: () =>
          (tester.state(find.byType(HistoryPage)) as dynamic).recordCountForTesting == 37,
      frameDuration: const Duration(milliseconds: 20),
    );
    await _settle(tester, rounds: 30);

    final left = (await tester.runAsync(db.recent))!;
    expect(left, hasLength(37));
    final page = tester.state(find.byType(HistoryPage)) as dynamic;
    expect(page.recordCountForTesting, 37);
    expect(log.countForTesting('refresh_db'), 1);
    await tester.pump(const Duration(seconds: 6));
  });

  test('a finished batch is decoded once for the saved page', () async {
    final done = _batch('done', JobState.done);
    final running = _batch('running', JobState.active);
    final failed = _batch('failed', JobState.failed);
    String text(DownloadBatch b) => jsonEncode(b.toJson());
    SharedPreferences.setMockInitialValues({
      'easysave_batches': ['done', 'running', 'failed'],
      for (final b in [done, running, failed])
        'easysave_batch_${b.batchId}': text(b),
    });
    final manager = DownloadManager.instance..clearBatchesForTesting();
    final log = FrameTimingLog.instance..setCountingForTesting(true);
    addTearDown(() {
      log.setCountingForTesting(false);
      manager.clearBatchesForTesting();
    });
    Future<Map<String, DownloadBatch>> read({bool reuse = true}) async => {
      for (final b in await manager.liveBatches(reuseFinished: reuse))
        b.batchId: b,
    };

    final first = await read();
    expect(first.keys.toSet(), {'done', 'running', 'failed'});
    expect(log.countForTesting('batch_reads'), 3);
    final second = await read();
    expect(log.countForTesting('batch_reads'), 5);
    expect(identical(first['done'], second['done']), isTrue);
    expect(identical(first['running'], second['running']), isFalse);
    expect(identical(first['failed'], second['failed']), isFalse);
    // Callers that may change a batch always get their own copy.
    expect(identical((await read(reuse: false))['done'], first['done']), isFalse);

    // A snapshot written again is decoded again.
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      'easysave_batch_done',
      text(done..updatedAt = 12345),
    );
    expect((await read())['done']!.updatedAt, 12345);
  });
}
