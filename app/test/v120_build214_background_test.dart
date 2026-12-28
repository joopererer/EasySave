// v1.20 (build 214): a long press on 全部下载 asks for tags first.

import 'dart:async';

import 'package:easysave/background/background_entry.dart' as bg;
import 'package:easysave/core/models.dart';
import 'package:easysave/services/download_manager.dart';
import 'package:easysave/services/history_db.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'test_helpers.dart';

const _task = MethodChannel('easysave/bgtask');
const _link = 'https://xhslink.cn/o/pSk2BZw53J';
const _second = 'https://xhslink.cn/o/aBcD1234567';

void main() {
  final messenger =
      TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;
  late HistoryDb db;
  late List<MethodCall> calls;
  late List<(String, List<int>, DownloadTagDraft)> started;
  late DownloadTagDraft given;
  late bool refuse;

  DownloadBatch batchOf(ParsedPost post, List<int> indices, {bool ok = true}) =>
      DownloadBatch(
        batchId: 'batch-${post.id}',
        album: 'EasySave',
        postUrl: post.url,
        platform: post.platform,
        postId: post.id,
        source: DownloadBatch.sourceBackground,
        jobs: [
          for (final index in indices)
            DownloadJob(
                key: 'k$index',
                label: '$index',
                filename: '$index.jpg',
                urls: const ['https://sns-img.xhscdn.com/a.jpg'],
                isImage: true,
                itemIndex: index + 1,
              )
              ..state = ok ? JobState.done : JobState.failed
              ..saved = ok
              ..mediaId = ok ? '$index' : null,
        ],
      );

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await HistoryDb.resetInstanceForTesting();
    db = await HistoryDb.instance(dbPath: ':memory:');
    HistoryDb.setInstanceForTesting(db);
    calls = [];
    started = [];
    refuse = false;
    messenger.setMockMethodCallHandler(_task, (call) async {
      calls.add(call);
      return call.method == 'retrySelectPanel' ? true : null;
    });
    bg.backgroundParserInitForTesting = () async {};
    bg.backgroundDownloadsInitForTesting = () async {};
    bg.backgroundParseForTesting =
        (url, {required source, onCacheMiss}) async => ParsedPost(
          platform: 'xhs',
          id: url == _link ? 'p1' : 'p2',
          url: url,
          title: '城市漫步',
          author: PostAuthor(name: 'tester'),
          items: [
            for (final name in ['a', 'b', 'c'])
              MediaItem(
                type: 'image',
                url: 'https://sns-img.xhscdn.com/$name.jpg',
              ),
          ],
        );
    bg.backgroundBatchTagsForTesting = (tags) => given = tags;
    bg.backgroundStartBatchForTesting =
        (post, indices, settings, {onBatchReady}) async {
          if (refuse) {
            refuse = false;
            throw StateError('queue');
          }
          started.add((post.id, indices, given));
          final batch = batchOf(post, indices);
          onBatchReady?.call(batch);
          return batch;
        };
    bg.backgroundEntry();
  });

  tearDown(() async {
    bg.backgroundParserInitForTesting = null;
    bg.backgroundDownloadsInitForTesting = null;
    bg.backgroundParseForTesting = null;
    bg.backgroundStartBatchForTesting = null;
    bg.backgroundBatchTagsForTesting = null;
    messenger.setMockMethodCallHandler(_task, null);
    await HistoryDb.resetInstanceForTesting();
  });

  Future<void> send(String method, Object? args) =>
      messenger.handlePlatformMessage(
        _task.name,
        const StandardMethodCodec().encodeMethodCall(MethodCall(method, args)),
        (_) {},
      );
  Iterable<MethodCall> named(String method) =>
      calls.where((call) => call.method == method);

  /// Ends when the engine is through with the whole request.
  late Future<void> submitted;

  Future<Map<Object?, Object?>> longPress([List<String> urls = const [_link]]) async {
    submitted = send('submit', {
      'mode': 'all_tags',
      'urls': urls,
      'source': 'bubble',
    });
    await waitFor(
      () => named('showSelectPanel').isNotEmpty,
      description: 'tag panel is shown',
    );
    return named('showSelectPanel').single.arguments as Map;
  }

  List<Object?> names(Map<Object?, Object?> panel) => [
    for (final tag in panel['recentTags']! as List) (tag as Map)['name'],
  ];

  test('shows only tags, 收藏 first even before it exists', () async {
    await db.createHistoryTag('旅行');
    final panel = await longPress();
    expect(panel['tagsOnly'], isTrue);
    expect(panel['items'], isEmpty);
    expect(panel['postTitle'], '城市漫步');
    expect(names(panel), ['收藏', '旅行']);
    expect(started, isEmpty, reason: 'nothing starts before the confirmation');
    await send('selectResult', null);
    await waitFor(() => named('idle').isNotEmpty, description: 'idle');
  });

  test('confirming downloads everything with the chosen tags', () async {
    final travel = await db.createHistoryTag('旅行');
    await longPress();
    await send('selectResult', {
      'indices': <int>[],
      'tagIds': [bg.newFavoriteTagId, travel.id],
    });
    await waitFor(() => started.isNotEmpty, description: 'batch starts');
    final (post, indices, tags) = started.single;
    expect(post, 'p1');
    expect(indices, [0, 1, 2]);
    expect(tags.newTagNames, ['收藏']);
    expect(tags.tagIds, [travel.id]);
    await waitFor(
      () => named('unmountSelectPanel').isNotEmpty,
      description: 'panel closes',
    );
  });

  test('confirming without a tag is a plain download of everything', () async {
    await longPress();
    await send('selectResult', {'indices': <int>[], 'tagIds': <int>[]});
    await waitFor(() => started.isNotEmpty, description: 'batch starts');
    expect(started.single.$2, [0, 1, 2]);
    expect(started.single.$3.order, isEmpty);
  });

  test('cancelling downloads nothing, adds nothing and is no error', () async {
    await longPress([_link, _second]);
    await send('selectResult', null);
    await waitFor(() => named('idle').isNotEmpty, description: 'idle');
    // Every link has had its turn by then.
    await submitted.timeout(const Duration(seconds: 10));
    expect(started, isEmpty);
    expect(named('showSelectPanel'), hasLength(1));
    expect((await db.readTagCatalog()).tags, isEmpty);
    expect(
      named('bubble').where((call) => (call.arguments as Map)['error'] == true),
      isEmpty,
    );
    expect(named('error'), isEmpty);
  });

  test('one answer serves every link of the text', () async {
    await longPress([_link, _second]);
    await send('selectResult', {
      'indices': <int>[],
      'tagIds': [bg.newFavoriteTagId],
    });
    await waitFor(() => started.length == 2, description: 'both start');
    expect(named('showSelectPanel'), hasLength(1));
    expect(started.map((s) => s.$1), ['p1', 'p2']);
    for (final (_, _, tags) in started) {
      expect(tags.newTagNames, ['收藏']);
    }
  });

  test('a start that fails keeps the choice for another try', () async {
    refuse = true;
    await longPress();
    final answer = {
      'indices': <int>[],
      'tagIds': [bg.newFavoriteTagId],
    };
    await send('selectResult', answer);
    await waitFor(
      () => named('retrySelectPanel').isNotEmpty,
      description: 'panel stays',
    );
    expect(started, isEmpty);
    await waitFor(
      () => named('toast').isNotEmpty,
      description: 'the panel says why it stays',
    );
    await send('selectResult', answer);
    await waitFor(() => started.isNotEmpty, description: 'second try starts');
  });

  test('a plain 全部下载 never asks', () async {
    await db.createHistoryTag('旅行');
    unawaited(
      send('submit', {
        'mode': 'all',
        'urls': [_link],
        'source': 'bubble',
      }),
    );
    await waitFor(() => started.isNotEmpty, description: 'batch starts');
    expect(named('showSelectPanel'), isEmpty);
    expect(started.single.$3.order, isEmpty);
  });

  group('the tags of the post', () {
    late ParsedPost post;
    setUp(() async {
      post = await bg.backgroundParseForTesting!(_link, source: 'test');
      await db.upsert(
        HistoryRecord(
          platform: 'xhs',
          postId: 'p1',
          postUrl: _link,
          fileCount: 0,
          createdAt: DateTime(2026, 12, 1),
        ),
      );
    });

    test('are added to the ones it has', () async {
      final old = await db.createHistoryTag('旅行');
      await db.setHistoryTags({
        'xhs:p1': {old.id},
      });
      final panel = await longPress();
      final offered = (panel['recentTags']! as List).cast<Map>();
      expect(offered.firstWhere((t) => t['name'] == '旅行')['linked'], isTrue);
      await send('selectResult', {
        'indices': <int>[],
        'tagIds': [bg.newFavoriteTagId],
      });
      await waitFor(() => started.isNotEmpty, description: 'batch starts');

      final batch = batchOf(post, [0, 1, 2])
        ..historyWritten = true
        ..pendingTags = started.single.$3;
      await batch.settleTags(database: db);
      expect(
        (await db.readTagCatalog()).byPost['xhs:p1']!.map((t) => t.name).toSet(),
        {'旅行', '收藏'},
      );
    });

    test('stay away when no file was saved', () async {
      final batch = batchOf(post, [0, 1, 2], ok: false)
        ..historyWritten = true
        ..pendingTags = DownloadTagDraft.fromChoices(['收藏', '旅行']);
      await batch.settleTags(database: db);
      final catalog = await db.readTagCatalog();
      expect(catalog.tags, isEmpty);
      expect(catalog.byPost['xhs:p1'], isNull);
      expect(batch.pendingTags.order, hasLength(2), reason: 'kept for a retry');
    });
  });
}
