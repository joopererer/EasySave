import 'dart:convert';
import 'dart:io';
import 'package:easysave/services/drive_restore_catalog_service.dart';
import 'package:easysave/services/drive_restore_dry_run.dart';
import 'package:easysave/services/history_db.dart';
import 'package:easysave/pages/tag_management_page.dart';
import 'package:easysave/theme/app_theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'support/pump_until_ui.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('easysave/drive');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;
  late Directory dir;
  late HistoryDb db;
  final calls = <MethodCall>[];
  HistoryRecord record(String id) => HistoryRecord(
    platform: 'xhs',
    postId: id,
    postUrl: 'https://example.test/$id',
    fileCount: 0,
    createdAt: DateTime(2026, 1, 1),
    files: const [],
  );
  Future<List<String>> names(HistoryDb source, String id) async =>
      (await source.readTagCatalog()).byPost['xhs:$id']
          ?.map((t) => t.name)
          .toList() ??
      [];
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('tags171_');
    db = await HistoryDb.instance(dbPath: '${dir.path}/real.db');
    HistoryDb.setInstanceForTesting(db);
    calls.clear();
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return null;
    });
    DriveRestoreCatalogService.galleryLoaderForTesting = () async => (
      permission: 'granted',
      assets: const <DryRunGalleryAsset>[],
      sidecars: const <String>{},
    );
    DriveRestoreCatalogService.backupDirProviderForTesting = () async =>
        '${dir.path}/backups';
    DriveRestoreCatalogService.backupExporterForTesting = (_) async =>
        '{"schema":2,"posts":[]}';
    DriveRestoreCatalogService.driveRegisterOverrideForTesting =
        (files) async => files.length;
  });
  tearDown(() async {
    messenger.setMockMethodCallHandler(channel, null);
    DriveRestoreCatalogService.snapshotFetcherForTesting = null;
    DriveRestoreCatalogService.galleryLoaderForTesting = null;
    DriveRestoreCatalogService.backupDirProviderForTesting = null;
    DriveRestoreCatalogService.backupExporterForTesting = null;
    DriveRestoreCatalogService.driveRegisterOverrideForTesting = null;
    HistoryDb.resetInstanceForTesting();
    for (final name in [
      'real.db',
      DriveRestoreCatalogService.shadowDbFileName,
    ]) {
      final path = '${dir.path}/$name';
      if (await File(path).exists()) await (await openDatabase(path)).close();
    }
    await dir.delete(recursive: true);
  });

  for (final mode in ['full', 'incremental']) {
    test(
      '$mode schema 1 and 2, shadow isolation, edit during preview and clear',
      () async {
        for (final id in ['old', 'new', 'edit', 'clear', 'tie', 'untouched']) {
          await db.upsert(record(id));
        }
        final tag = await db.createHistoryTag('本地');
        await db.setHistoryTags({
          for (final id in ['old', 'edit', 'clear', 'tie']) 'xhs:$id': {tag.id},
        });
        final before = (await db.getByPostId('edit'))!.tagsUpdatedAt!;
        final tie = (await db.getByPostId('tie'))!.tagsUpdatedAt!;
        calls.clear();
        DriveRestoreCatalogService.snapshotFetcherForTesting = () async => {
          'mode': mode,
          'postJsons': [
            for (final id in [
              'old',
              'new',
              'edit',
              'clear',
              'tie',
              'untouched',
            ])
              {
                'driveFileId': 'file$id',
                'postKey': 'xhs:$id',
                'json': jsonEncode({
                  'platform': 'xhs',
                  'postId': id,
                  'schema': id == 'old' || id == 'untouched' ? 1 : 2,
                  'tags': id == 'clear' ? [] : ['Travel', 'travel'],
                  'tagsUpdatedAt': id == 'tie' ? tie : before + 1,
                  'files': [
                    {
                      'itemIndex': 1,
                      'role': 'main',
                      'assetId': 'xhs:$id#1:main',
                      'driveFileId': 'media$id',
                      'fileName': '$id.jpg',
                      'mime': 'image/jpeg',
                      'size': 12,
                    },
                  ],
                }),
              },
          ],
          'mediaFiles': [
            for (final id in [
              'old',
              'new',
              'edit',
              'clear',
              'tie',
              'untouched',
            ])
              {
                'assetId': 'xhs:$id#1:main',
                'fileId': 'media$id',
                'size': 12,
                'platform': 'xhs',
                'postId': id,
                'itemIndex': 1,
                'role': 'main',
              },
          ],
        };
        final path =
            '${dir.path}/${DriveRestoreCatalogService.shadowDbFileName}';
        final plan = await DriveRestoreCatalogService.prepareRestorePlan(
          shadowDbPath: path,
        );
        expect(plan.syncMode, mode);
        final shadow = await HistoryDb.instance(dbPath: path);
        expect(await names(shadow, 'edit'), ['Travel']);
        expect(await names(shadow, 'clear'), isEmpty);
        expect(await names(shadow, 'old'), ['本地']);
        expect(await names(db, 'edit'), ['本地']);
        expect(await names(db, 'clear'), ['本地']);
        expect(
          calls.where((c) => c.method == 'notifyPostTagsChanged'),
          isEmpty,
        );
        final later = await db.createHistoryTag('修改后');
        await db.setHistoryTags({
          'xhs:edit': {later.id},
        });
        final edited = (await db.getByPostId('edit'))!.tagsUpdatedAt;
        await DriveRestoreCatalogService.applyRestore(plan, targetDb: db);
        expect(await names(db, 'edit'), ['修改后']);
        expect((await db.getByPostId('edit'))!.tagsUpdatedAt, edited);
        expect(await names(db, 'clear'), isEmpty);
        expect((await db.getByPostId('clear'))!.tagsUpdatedAt, before + 1);
        expect(await names(db, 'old'), ['本地']);
        expect(await names(db, 'tie'), ['本地']);
        expect((await db.getByPostId('tie'))!.tagsUpdatedAt, tie);
        expect((await db.getByPostId('untouched'))!.tagsUpdatedAt, isNull);
        expect(await names(db, 'new'), ['Travel']);
        expect((await db.getByPostId('new'))!.tagsUpdatedAt, before + 1);
        expect(
          calls
              .where((c) => c.method == 'notifyPostTagsChanged')
              .last
              .arguments,
          unorderedEquals(['xhs:new', 'xhs:clear']),
        );
      },
    );
  }

  test('malformed snapshots never discard post metadata', () {
    for (final tags in [
      null,
      ['#bad'],
      [null],
      List.generate(21, (i) => 't$i'),
    ]) {
      final post = RestoreCloudPost.tryParse(
        driveFileId: 'f',
        rawJson: jsonEncode({
          'platform': 'xhs',
          'postId': 'p',
          'title': 'keep',
          'files': [],
          'schema': 2,
          'tags': tags,
          'tagsUpdatedAt': 11,
        }),
      );
      expect(post!.title, 'keep');
      expect(post.tags, isNull);
    }
  });

  test(
    'only committed post keys cross the channel; casing, merge, rollback and removal',
    () async {
      await db.upsert(record('a'));
      await db.upsert(record('b'));
      final tag = await db.createHistoryTag('travel');
      await db.setHistoryTags({
        'xhs:a': {tag.id},
        'xhs:b': {tag.id},
      });
      final first = (await db.getByPostId('b'))!.tagsUpdatedAt!;
      final cloud = {
        'xhs:a': RestoreTags.parse({
          'schema': 2,
          'tags': ['Travel'],
          'tagsUpdatedAt': first + 100,
        })!,
      };
      final posts = await db.getAllIncludingDeletedReadOnly();
      await expectLater(
        db.applyRestoreTransactionally(
          posts,
          cloudTags: cloud,
          verifyInTxn: (_) async => throw StateError('rollback'),
        ),
        throwsStateError,
      );
      expect(await names(db, 'a'), ['travel']);
      expect((await db.getByPostId('b'))!.tagsUpdatedAt, first);
      await db.applyRestoreTransactionally(
        posts,
        cloudTags: cloud,
        verifyInTxn: (_) async {},
      );
      expect(await names(db, 'b'), ['Travel']);
      expect((await db.getByPostId('b'))!.tagsUpdatedAt, greaterThan(first));
      final other = await db.createHistoryTag('other');
      await db.renameHistoryTag(tag.id, 'other', merge: true);
      await db.deleteHistoryTag(other.id);
      final notices = calls.where((c) => c.method == 'notifyPostTagsChanged');
      expect(notices, hasLength(4));
      for (final call in notices) {
        expect(call.arguments, unorderedEquals(['xhs:a', 'xhs:b']));
      }
      await db.setHistoryTags({
        'xhs:b': {(await db.createHistoryTag('discard')).id},
      });
      await db.applyRestoreTransactionally([
        record('a'),
      ], verifyInTxn: (_) async {});
      expect(await names(db, 'b'), isEmpty);
    },
  );

  testWidgets('failure retry requests reconciliation and switches to synced', (
    tester,
  ) async {
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return <String, int>{
        'failed': call.method == 'reconcilePostTags' ? 0 : 2,
        'waiting': call.method == 'reconcilePostTags' ? 0 : 1,
      };
    });
    await tester.pumpWidget(
      MaterialApp(
        theme: buildDarkTheme(),
        home: TagManagementPage(database: db),
      ),
    );
    await pumpUntilUi(
      tester,
      description: 'tag retry',
      ready: () => find.text('重试').evaluate().isNotEmpty,
    );
    expect(find.text('2 个帖子的标签同步失败'), findsOneWidget);
    expect(find.text('可能是网络或 Google Drive 暂时不可用，点重试再试一次'), findsOneWidget);
    expect(find.text('另有 1 个帖子还没备份，备份时一起上传'), findsOneWidget);
    final failureLines = [
      tester.widget<Text>(find.textContaining('标签同步失败')).data!,
      tester.widget<Text>(find.textContaining('点重试再试一次')).data!,
    ];
    expect(failureLines, everyElement(isNot(contains('备份'))));
    final waiting = tester.element(find.textContaining('还没备份'));
    expect(
      DefaultTextStyle.of(
        waiting,
      ).style.merge((waiting.widget as Text).style).color,
      isNot(const Color(0xFFEA3B48)),
    );
    await tester.tap(find.text('重试'));
    await tester.pumpAndSettle();
    expect(calls.last.method, 'reconcilePostTags');
    expect(find.text('标签已全部同步到 Google Drive'), findsOneWidget);
  });
}
