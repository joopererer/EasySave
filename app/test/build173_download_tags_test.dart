import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;
import 'package:easysave/background/background_entry.dart'
    show nativeDownloadTags;
import 'package:easysave/services/download_manager.dart';
import 'package:easysave/services/history_db.dart';
import 'package:easysave/theme/app_theme.dart';
import 'package:easysave/widgets/download_tags.dart';
import 'package:easysave/widgets/tag_capsule.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

DownloadJob job(
  JobState state, {
  bool live = false,
  bool photo = true,
  int index = 1,
}) =>
    DownloadJob(
        key: '$index-$photo',
        label: '',
        filename: photo ? 'photo.jpg' : 'movie.mp4',
        urls: [],
        isImage: photo,
        itemIndex: index,
        isLivePhoto: live,
      )
      ..state = state
      ..saved = state == JobState.done
      ..mediaId = '1';

DownloadBatch batch(List<DownloadJob> jobs, List<Object> choices) =>
    DownloadBatch(
        batchId: 'batch',
        album: '',
        postUrl: '',
        platform: 'xhs',
        postId: 'a',
        jobs: jobs,
      )
      ..pendingTags = DownloadTagDraft.fromChoices(choices)
      ..historyWritten = true;

DownloadBatch reload(DownloadBatch b) => DownloadBatch.fromJson(
  jsonDecode(jsonEncode(b.toJson())) as Map<String, dynamic>,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('native accepts only eight offered IDs in tap order', () {
    expect(
      nativeDownloadTags([
        8,
        2,
        8,
        9,
        13,
      ], List.generate(9, (i) => i + 1)).tagIds,
      [8, 2],
    );
  });
  group('download tag transaction', () {
    late Directory dir;
    late HistoryDb db;
    late String path;
    Future<List<String>> names() async => [
      for (final tag
          in (await db.readTagCatalog()).byPost['xhs:a'] ?? <HistoryTag>[])
        tag.name,
    ];
    setUpAll(() {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
    });
    setUp(() async {
      HistoryDb.resetInstanceForTesting();
      dir = await Directory.systemTemp.createTemp('download_tag_test_');
      path = '${dir.path}/history.db';
      db = await HistoryDb.instance(dbPath: path);
      await db.upsert(
        HistoryRecord(
          platform: 'xhs',
          postId: 'a',
          postUrl: '',
          fileCount: 0,
          createdAt: DateTime.now(),
        ),
      );
    });
    tearDown(() async {
      await (await openDatabase(path)).close();
      HistoryDb.resetInstanceForTesting();
      await dir.delete(recursive: true);
    });
    test(
      'paused and failed drafts survive restart, complete live retry commits once',
      () async {
        var b = reload(
          batch(
            [
              job(JobState.paused, live: true),
              job(JobState.failed, live: true, photo: false),
            ],
            ['旅行'],
          ),
        );
        expect(b.pendingTags.newTagNames, ['旅行']);
        b.jobs.first.state = JobState.failed;
        await b.settleTags(database: db);
        expect((await db.readTagCatalog()).tags, isEmpty);
        final stillOnly = DownloadBatch(
          batchId: 'missing-motion',
          album: '',
          postUrl: '',
          platform: 'xhs',
          postId: 'a',
          jobs: [job(JobState.done)],
          itemsJson: '[{"type":"live"}]',
        );
        expect(stillOnly.hasCompleteSavedItem, isFalse);
        b = reload(b);
        b.jobs.first
          ..state = JobState.done
          ..saved = true;
        await b.settleTags(database: db);
        expect((await db.readTagCatalog()).tags, isEmpty);
        expect(
          batch([job(JobState.done, live: true)], ['x']).hasCompleteSavedItem,
          isFalse,
        );
        b.jobs.last
          ..state = JobState.done
          ..saved = true;
        final stale = reload(b);
        await b.settleTags(database: db);
        expect(await names(), ['旅行']);
        expect(reload(b).pendingTags.order, isEmpty);
        await db.setHistoryTags({'xhs:a': <int>{}});
        await stale.settleTags(database: db);
        expect(await names(), isEmpty);
      },
    );
    test(
      'cancel discards, complete local association plus canceled remainder applies',
      () async {
        final canceled = batch([job(JobState.canceled)], ['草稿']);
        await canceled.settleTags(database: db);
        expect(reload(canceled).pendingTags.order, isEmpty);
        expect((await db.readTagCatalog()).tags, isEmpty);
        final b = batch(
          [job(JobState.done), job(JobState.canceled, index: 2)],
          ['旅行'],
        )..historyWritten = false;
        await b.settleTags(database: db);
        expect(await names(), isEmpty);
        b.historyWritten = true;
        await b.settleTags(database: db);
        expect(await names(), ['旅行']);
      },
    );
    test(
      'deleted IDs skipped, renames respected, normalized names merge, current links survive',
      () async {
        final a = await db.createHistoryTag('A');
        final b = await db.createHistoryTag('B');
        final c = await db.createHistoryTag('C');
        final selection = batch(
          [job(JobState.done), job(JobState.failed, index: 2)],
          [b.id, a.id, 'ＡＢＣ', 'abc'],
        );
        await db.renameHistoryTag(a.id, 'ABC');
        await db.deleteHistoryTag(b.id);
        await db.setHistoryTags({
          'xhs:a': {c.id},
        });
        await reload(selection).settleTags(database: db);
        expect(await names(), unorderedEquals(['ABC', 'C']));
        expect((await db.readTagCatalog()).tags, hasLength(2));
      },
    );
    test(
      'limit follows mixed tap order without creating unused tags',
      () async {
        final tags = [
          for (int i = 0; i < 20; i++) await db.createHistoryTag('tag$i'),
        ];
        await db.setHistoryTags({
          'xhs:a': tags.take(18).map((t) => t.id).toSet(),
        });
        final b = reload(
          batch([job(JobState.done)], ['第一', tags.last.id, tags[18].id, '最后']),
        );
        await b.settleTags(database: db);
        expect(await names(), hasLength(20));
        expect(await names(), containsAll(['第一', 'tag19']));
        expect(reload(b).tagNotice, '2 个标签未添加（每个帖子最多 20 个）');
        expect((await db.readTagCatalog()).tags, hasLength(21));
        expect(
          (await db.downloadTagCatalog('xhs:a', recentOnly: true)).tags,
          hasLength(8),
        );
      },
    );
    test(
      'recent choices require real usage and reflect existing links',
      () async {
        final tag = await db.createHistoryTag('unused');
        expect(
          (await db.downloadTagCatalog('xhs:a', recentOnly: true)).tags,
          isEmpty,
        );
        await db.setHistoryTags({
          'xhs:a': {tag.id},
        });
        final recent = await db.downloadTagCatalog('xhs:a', recentOnly: true);
        expect(recent.tags.single.id, tag.id);
        expect(recent.byPost['xhs:a']!.single.id, tag.id);
      },
    );

    test(
      'transfer history rejects missing media IDs before adding a draft',
      () async {
        final b = batch([job(JobState.done)], ['旅行'])
          ..pipeline = DownloadBatch.pipelineTransfer;
        b.jobs.first.mediaId = null;
        await b.settleTags(database: db);
        expect(await names(), isEmpty);
        b.jobs.first.mediaId = '123';
        await writeBatchHistory(db, b, recovered: false);
        await b.settleTags(database: db);
        expect(await names(), ['旅行']);
        expect((await db.getByPostId('a'))!.fileCount, 1);
      },
    );

    test(
      'write failure rolls back draft creation and leaves successful media retryable',
      () async {
        final raw = await openDatabase(path);
        await raw.execute(
          "CREATE TRIGGER reject_tag BEFORE INSERT ON post_tags BEGIN SELECT RAISE(ABORT,'test'); END",
        );
        final b = batch([job(JobState.done)], ['摄影']);
        await b.settleTags(database: db);
        expect(b.tagNotice, '标签未添加');
        expect(b.itemDone, 1);
        expect((await db.readTagCatalog()).tags, isEmpty);
        await raw.execute('DROP TRIGGER reject_tag');
        final retry = reload(b);
        await retry.settleTags(database: db);
        expect(retry.tagNotice, isNull);
        expect(await names(), ['摄影']);
      },
    );
  });
  for (final empty in [true, false]) {
    testWidgets(
      'download confirmation recent selection and draft, empty=$empty',
      (tester) async {
        final tags = [
          if (!empty)
            for (final (i, name) in [
              '旅行',
              '摄影',
              '建筑',
              '日常',
              '灵感',
              '其他',
            ].indexed)
              HistoryTag(
                id: i + 1,
                name: name,
                normalizedName: name,
                lastUsedAt: 100 - i,
              ),
        ];
        var choices = <Object>[];
        final output = Platform.environment['EASYSAVE_TAG_SCREENSHOTS'];
        final theme = buildLightTheme();
        if (output != null) {
          await tester.runAsync(() async {
            for (final (name, path) in [
              ('Screenshot', 'build/v117-screenshot-font.ttf'),
              (
                'MaterialIcons',
                'build/unit_test_assets/fonts/MaterialIcons-Regular.otf',
              ),
            ]) {
              await (FontLoader(name)..addFont(
                    File(path).readAsBytes().then(ByteData.sublistView),
                  ))
                  .load();
            }
          });
        }
        const frame = Key('summary-frame');
        tester.view.physicalSize = const Size(780, 360);
        tester.view.devicePixelRatio = 2;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        await tester.pumpWidget(
          MaterialApp(
            debugShowCheckedModeBanner: false,
            theme: output == null
                ? theme
                : theme.copyWith(
                    textTheme: theme.textTheme.apply(fontFamily: 'Screenshot'),
                  ),
            builder: (context, child) =>
                RepaintBoundary(key: frame, child: child),
            home: Scaffold(
              body: Align(
                alignment: Alignment.bottomCenter,
                child: StatefulBuilder(
                  builder: (context, refresh) => DownloadConfirmation(
                    catalog: HistoryTagCatalog(tags: tags),
                    postKey: 'xhs:a',
                    choices: choices,
                    onChanged: (v) => refresh(() => choices = v),
                    count: 3,
                    saving: false,
                    onSave: () {},
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        if (!empty) {
          expect(find.text('其他'), findsNothing);
          for (final name in ['旅行', '建筑']) {
            await tester.tap(find.text(name));
            await tester.pumpAndSettle();
          }
          expect(choices, [1, 3]);
          expect(
            tester.getTopLeft(find.byType(TagCapsule).first).dx,
            tester.getTopLeft(find.text('最近使用的标签')).dx,
          );
        } else {
          expect(find.text('新建标签'), findsOneWidget);
        }
        if (output != null) {
          final boundary = tester.renderObject<RenderRepaintBoundary>(
            find.byKey(frame),
          );
          await tester.runAsync(() async {
            final image = await boundary.toImage(pixelRatio: 2);
            try {
              final data = await image.toByteData(
                format: ui.ImageByteFormat.png,
              );
              final png = File('$output/173-${empty ? 'empty' : 'app'}.png');
              await png.writeAsBytes(data!.buffer.asUint8List());
            } finally {
              image.dispose();
            }
          });
        }
        tester.view.physicalSize = const Size(780, 1688);
        await tester.pumpAndSettle();
        await tester.tap(find.textContaining(empty ? '新建标签' : '全部标签'));
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(TextFormField), '放弃草稿');
        await tester.pumpAndSettle();
        await tester.tap(find.text('新建'));
        await tester.pumpAndSettle();
        await tester.tapAt(const Offset(10, 10));
        await tester.pumpAndSettle();
        expect(choices, empty ? [] : [1, 3]);
        await tester.tap(find.textContaining(empty ? '新建标签' : '全部标签'));
        await tester.pumpAndSettle();
        expect(find.text('放弃草稿'), findsNothing);
        await tester.enterText(find.byType(TextFormField), '周末');
        await tester.pumpAndSettle();
        await tester.tap(find.text('新建'));
        await tester.pumpAndSettle();
        expect(choices, empty ? [] : [1, 3]);
        await tester.tap(find.text('完成'));
        await tester.pumpAndSettle();
        expect(choices.last, '周末');
      },
    );
  }
}
