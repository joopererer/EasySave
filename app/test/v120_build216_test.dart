// v1.20 (build 216): grouping and ordering of the tag view, and which post a
// link or an ID in the search names.

import 'dart:math';

import 'package:easysave/core/dev_log.dart';
import 'package:easysave/services/history_db.dart';
import 'package:easysave/services/history_post_lookup.dart';
import 'package:easysave/services/history_tag_groups.dart';
import 'package:easysave/services/history_text_normalization.dart';
import 'package:easysave/services/settings.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _noteId = '66aabbccddeeff0011223344';
const _tweetId = '1801234567890123456';

HistoryRecord _post(
  String id, {
  String platform = 'xhs',
  String? url,
  int minute = 0,
}) => HistoryRecord(
  platform: platform,
  postId: id,
  postUrl: url ?? 'https://www.xiaohongshu.com/explore/$id',
  title: '标题 $id',
  authorName: '作者',
  fileCount: 1,
  createdAt: DateTime(2026, 12, 1, 0, minute),
  files: [HistoryFile(filename: '$id.jpg', savedAt: 1, itemIndex: 1)],
);

HistoryTag _tag(int id, String name, [int? usedAt]) => HistoryTag(
  id: id,
  name: name,
  normalizedName: historyTagKey(name),
  lastUsedAt: usedAt,
);

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  group('tag groups', () {
    test('count posts and take the four newest as covers', () {
      final groups = groupPostsByTag(
        const TagGroupInput(
          [10, 60, 30, 50, 20, 40],
          [
            [1],
            [1],
            [1, 2],
            [1],
            [1],
            [1],
          ],
        ),
      );
      final first = groups.firstWhere((group) => group.tagId == 1);
      expect(first.postCount, 6);
      expect(first.covers, [1, 3, 5, 2]);
      expect(groups.firstWhere((group) => group.tagId == 2).covers, [2]);
    });

    test('a post that is only a favourite counts as untagged', () {
      final favorite = _tag(1, historyFavoriteTag);
      final travel = _tag(2, '旅行');
      final catalog = HistoryTagCatalog(
        tags: [favorite, travel],
        byPost: {
          'xhs:a': [favorite],
          'xhs:b': [favorite, travel],
        },
      );
      expect(historyTagIdsForGrouping(catalog, 'xhs:a'), [
        1,
        untaggedHistoryTagId,
      ]);
      expect(historyTagIdsForGrouping(catalog, 'xhs:b'), [1, 2]);
      expect(historyTagIdsForGrouping(catalog, 'xhs:c'), [
        untaggedHistoryTagId,
      ]);
      for (final key in ['xhs:a', 'xhs:b', 'xhs:c']) {
        final ids = historyTagIdsForGrouping(catalog, key);
        for (final id in [untaggedHistoryTagId, 1, 2]) {
          expect(historyPostHasTag(catalog, key, id), ids.contains(id));
        }
      }
    });

    test('every order keeps 收藏 first and 未加标签 last', () {
      final catalog = HistoryTagCatalog(
        tags: [
          _tag(1, historyFavoriteTag, 1),
          _tag(2, 'b', 300),
          _tag(3, 'a', 100),
          _tag(4, 'c'),
          _tag(5, 'd', 200),
        ],
      );
      const groups = [
        TagGroup(untaggedHistoryTagId, 99, []),
        TagGroup(2, 1, []),
        TagGroup(3, 3, []),
        TagGroup(4, 2, []),
        TagGroup(5, 2, []),
        TagGroup(1, 1, []),
        TagGroup(77, 5, []), // Deleted since the grouping started.
      ];
      List<int> order(TagSort mode, bool descending) => [
        for (final group in sortTagGroups(
          groups,
          catalog,
          mode: mode,
          descending: descending,
        ))
          group.tagId,
      ];
      const first = 1, last = untaggedHistoryTagId;
      // The tag that was never used stays behind the used ones.
      expect(order(TagSort.recentlyUsed, true), [first, 2, 5, 3, 4, last]);
      expect(order(TagSort.recentlyUsed, false), [first, 3, 5, 2, 4, last]);
      expect(order(TagSort.postCount, true), [first, 3, 4, 5, 2, last]);
      expect(order(TagSort.postCount, false), [first, 2, 4, 5, 3, last]);
      expect(order(TagSort.name, true), [first, 5, 4, 2, 3, last]);
      expect(order(TagSort.name, false), [first, 3, 2, 4, 5, last]);
    });

    test('a large history gives the same groups in the background', () async {
      final random = Random(1);
      final input = TagGroupInput(
        [for (var i = 0; i < 5000; i++) random.nextInt(1 << 30)],
        [
          for (var i = 0; i < 5000; i++) [random.nextInt(40)],
        ],
      );
      expect(groupsTagsInBackground(5000), isTrue);
      final background = await groupPostsByTagInBackground(input);
      final direct = groupPostsByTag(input);
      expect(
        [for (final g in background) (g.tagId, g.postCount, '${g.covers}')],
        [for (final g in direct) (g.tagId, g.postCount, '${g.covers}')],
      );
    });

    test('the view and its order are remembered', () async {
      SharedPreferences.setMockInitialValues({});
      final fresh = await AppSettings.load();
      expect(fresh.tagSort, TagSort.recentlyUsed);
      expect(fresh.tagSortDescending, isTrue);
      fresh
        ..historyView = HistoryView.tags
        ..tagSort = TagSort.name
        ..tagSortDescending = false;
      await fresh.save();
      final loaded = await AppSettings.load();
      expect(loaded.historyView, HistoryView.tags);
      expect(loaded.tagSort, TagSort.name);
      expect(loaded.tagSortDescending, isFalse);
    });
  });

  group('lookup', () {
    late HistoryDb db;

    setUp(() async {
      HistoryDb.resetInstanceForTesting();
      db = await HistoryDb.instance(dbPath: ':memory:');
      await db.clear();
    });
    tearDown(HistoryDb.resetInstanceForTesting);

    Future<HistoryPostLookup> lookup(
      String input, {
      bool online = false,
      Future<String> Function(String)? resolve,
    }) => lookupHistoryPost(
      input,
      db,
      online: online,
      resolve: resolve ?? (_) => throw StateError('opened the network'),
    );

    List<String> ids(HistoryPostLookup result) => [
      for (final record in result.records) record.postId,
    ];

    test('a link of every site names its post', () async {
      final posts = {
        'https://www.xiaohongshu.com/explore/$_noteId?xsec_token=x': _post(
          _noteId,
        ),
        'https://www.xiaohongshu.com/discovery/item/$_noteId': null,
        'https://www.instagram.com/p/DAbc_1-x/?igsh=1': _post(
          'DAbc_1-x',
          platform: 'instagram',
          url: 'https://www.instagram.com/p/DAbc_1-x/',
        ),
        'https://www.instagram.com/reel/DAbc_1-x': null,
        'https://x.com/someone/status/$_tweetId?s=20': _post(
          _tweetId,
          platform: 'x',
          url: 'https://x.com/someone/status/$_tweetId',
        ),
        'https://www.tiktok.com/@someone/video/7301234567890123456': _post(
          '7301234567890123456',
          platform: 'tiktok',
          url: 'https://www.tiktok.com/@someone/video/7301234567890123456',
        ),
      };
      for (final post in posts.values.nonNulls) {
        await db.upsert(post);
      }
      const expected = [
        ('xhs', _noteId),
        ('xhs', _noteId),
        ('instagram', 'DAbc_1-x'),
        ('instagram', 'DAbc_1-x'),
        ('x', _tweetId),
        ('tiktok', '7301234567890123456'),
      ];
      for (final (i, link) in posts.keys.indexed) {
        final result = await lookup(link);
        expect(result.kind, HistoryLookupKind.link, reason: link);
        expect((result.platform, ids(result).single), expected[i]);
        expect(result.replacesTextSearch, isTrue);
      }
    });

    test('a share text with one link is that link', () async {
      await db.upsert(_post(_noteId));
      final result = await lookup(
        '看看这篇笔记 https://www.xiaohongshu.com/explore/$_noteId ，很好看',
      );
      expect(result.kind, HistoryLookupKind.link);
      expect(ids(result), [_noteId]);
    });

    test('an ID names the post, and only a hex ID ignores case', () async {
      await db.upsert(_post(_noteId));
      await db.upsert(
        _post('CxYz123', platform: 'instagram', url: 'https://a.test/1'),
      );
      final note = await lookup(_noteId.toUpperCase());
      expect((note.kind, note.platform), (HistoryLookupKind.id, 'xhs'));
      expect(ids(note), [_noteId]);
      expect(note.replacesTextSearch, isTrue);

      final reel = await lookup(' CxYz123 ');
      expect(reel.kind, HistoryLookupKind.id);
      expect(ids(reel), ['CxYz123']);
      // It may also be a word, so the text results stay.
      expect(reel.replacesTextSearch, isFalse);
      expect((await lookup('cxyz123')).kind, HistoryLookupKind.text);
    });

    test('one number can be a post on two sites', () async {
      await db.upsert(_post(_tweetId, platform: 'x', url: 'https://a.test/x'));
      await db.upsert(
        _post(_tweetId, platform: 'tiktok', url: 'https://a.test/t'),
      );
      final result = await lookup(_tweetId);
      expect({for (final r in result.records) r.platform}, {'x', 'tiktok'});
      expect(result.platform, isNull);
    });

    test('words are left to the text search', () async {
      for (final text in ['旅行', 'hello', 'summer trip', '#话题', '2026']) {
        final result = await lookup(text);
        expect(result.kind, HistoryLookupKind.text, reason: text);
        expect(result.records, isEmpty);
      }
      expect(classifyHistoryInput('hello world').mayNamePost, isFalse);
      expect(classifyHistoryInput('hello').exact, isFalse);
    });

    test('a short link is opened once and then known', () async {
      await db.upsert(_post(_noteId));
      for (final short in [
        'http://xhslink.com/a/AbCd',
        'https://r.rednote.com/AbCd',
      ]) {
        expect((await lookup(short)).issue, HistoryLookupIssue.offline);
        var opened = 0;
        final resolved = await lookup(
          short,
          online: true,
          resolve: (link) async {
            expect(link, short);
            opened++;
            return 'https://www.xiaohongshu.com/explore/$_noteId?a=1';
          },
        );
        expect(resolved.kind, HistoryLookupKind.shortLink);
        expect(ids(resolved), [_noteId]);
        expect(opened, 1);
        // From here on neither the network nor a resolver is needed.
        expect(ids(await lookup(short)), [_noteId]);
      }
    });

    test(
      'a short link of a post that is not saved is remembered too',
      () async {
        const short = 'https://xhslink.com/a/other';
        await lookup(
          short,
          online: true,
          resolve: (_) async => 'https://www.xiaohongshu.com/explore/$_noteId',
        );
        final again = await lookup(short);
        expect(again.issue, isNull);
        expect(again.records, isEmpty);
      },
    );

    test('a short link that leads nowhere says so', () async {
      const short = 'https://xhslink.com/a/dead';
      for (final resolve in <Future<String> Function(String)>[
        (link) async => link,
        (_) async => 'https://www.xiaohongshu.com/explore',
        (_) async => throw const FormatException('短链跳转目标不受支持'),
      ]) {
        final result = await lookup(short, online: true, resolve: resolve);
        expect(result.issue, HistoryLookupIssue.unresolved);
        expect(result.link, short);
      }
    });

    test(
      'deleted posts are found, and posts deleted for good are known',
      () async {
        await db.upsert(_post(_noteId));
        final id = (await db.getByPostId(_noteId))!.id!;
        const link = 'https://www.xiaohongshu.com/explore/$_noteId';
        await db.delete(id, preserveFilesAsDeleted: true);
        for (final input in [link, _noteId]) {
          final result = await lookup(input);
          expect(result.records.single.isDeleted, isTrue);
          expect(result.removed, isFalse);
        }
        await db.delete(id);
        for (final input in [link, _noteId]) {
          final result = await lookup(input);
          expect(result.records, isEmpty);
          expect(result.removed, isTrue);
        }
      },
    );

    test('the log names the kind of search and nothing else', () async {
      DevLog.resetRecentForTesting();
      await db.upsert(_post(_noteId));
      const link = 'https://www.xiaohongshu.com/explore/$_noteId';
      const short = 'https://xhslink.com/a/secret';
      logHistorySearch(await lookup(link), 1);
      logHistorySearch(await lookup(_noteId), 1);
      logHistorySearch(await lookup(short), 0);
      logHistorySearch(
        await lookup(
          short,
          online: true,
          resolve: (link) async => throw FormatException('bad $link'),
        ),
        0,
      );
      logHistorySearch(await lookup('私密的词'), 3);
      final log = DevLog.recentLines(100).join('\n');
      expect(log, contains('search platform=xhs match=link results=1'));
      expect(log, contains('search platform=xhs match=id results=1'));
      expect(
        log,
        contains(
          'search platform=xhs match=short_link results=0 issue=offline',
        ),
      );
      expect(log, contains('issue=unresolved'));
      expect(log, contains('search platform=- match=text results=3'));
      for (final secret in [_noteId, 'http', 'secret', '私密的词']) {
        expect(log, isNot(contains(secret)));
      }
    });
  });
}
