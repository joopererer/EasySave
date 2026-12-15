import 'dart:io';
import 'dart:ui' as ui;

import 'package:easysave/pages/cloud_restore_page.dart';
import 'package:easysave/services/drive_restore_catalog_service.dart';
import 'package:easysave/services/drive_upload_service.dart';
import 'package:easysave/services/history_db.dart';
import 'package:easysave/services/history_text_normalization.dart';
import 'package:easysave/theme/app_theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

class _Gateway implements CloudRestoreGateway {
  _Gateway(this.summary);
  final RestoreTagSummary summary;

  @override
  Future<RestorePlan> preparePlan({
    void Function(CatalogSyncProgress progress)? onProgress,
  }) async => RestorePlan(
    tagSummary: summary,
    mergedRecords: const [],
    realRecords: const [],
    shadowReport: DriveRestoreCatalogService.computeDiffReport(
      realRecords: const [],
      shadowRecords: const [],
      elapsedMs: 120,
    ),
    postsAdded: 6,
    postsAddedVisible: 5,
    postsAddedHidden: 1,
    filesMeta: 7,
    filesDeletedHidden: 4,
    deletedPostsFilesCount: 3,
    deletedFilesInActivePostsCount: 1,
    filesCloudOnlyVisible: 12,
    filesCloudOnlyAll: 16,
    filesFound: 8,
    deletedPostsCount: 3,
    driveRegisterPayloads: const [],
    syncMode: '增量',
    fetchedCount: 5,
    cachedCount: 10,
    elapsedMs: 120,
  );

  @override
  Future<RestoreApplyResult> applyRestore(RestorePlan plan) =>
      throw StateError('preview must not apply');
}

RestoreTags _cloud(List<String> names, {int version = 10}) =>
    RestoreTags.parse({'schema': 2, 'tags': names, 'tagsUpdatedAt': version})!;

HistoryRecord _post(String id) => HistoryRecord(
  platform: 'xhs',
  postId: id,
  postUrl: '',
  fileCount: 1,
  createdAt: DateTime(2026),
  isDeleted: id.startsWith('deleted'),
  tagsUpdatedAt: 20,
);

HistoryTag _local(String name) =>
    HistoryTag(id: 1, name: name, normalizedName: historyTagKey(name));

Future<RestoreTagSummary> _summary({bool fail = false}) {
  final snapshots = {
    'xhs:equal': _cloud(['ＡＢＣ', '旅行', 'abc']),
    'xhs:changed': _cloud(['美食']),
    'xhs:untagged': _cloud(['街拍']),
    'xhs:new': _cloud(['旅行']),
    'xhs:clear': _cloud([]),
    'xhs:alreadyEmpty': _cloud([]),
    'xhs:noVersion': _cloud([], version: 0),
    'xhs:deletedChanged': _cloud(['摄影']),
    'xhs:deletedClear': _cloud([]),
    'xhs:outside': _cloud(['摄影']),
  };
  return RestoreTagSummary.prepare(
    snapshots: snapshots,
    records: [
      for (final key in snapshots.keys)
        if (key != 'xhs:outside') _post(key.split(':').last),
      _post('changed'),
      _post('legacy'),
    ],
    localKeys: {...snapshots.keys, 'xhs:legacy'}..remove('xhs:new'),
    readLocal: () async {
      if (fail) throw StateError('unavailable');
      return HistoryTagCatalog(
        byPost: {
          'xhs:equal': [_local('旅行'), _local('abc')],
          for (final id in [
            'changed',
            'clear',
            'noVersion',
            'deletedChanged',
            'deletedClear',
            'legacy',
          ])
            'xhs:$id': [_local('风景')],
        },
      );
    },
  );
}

void main() {
  test(
    'width, Latin case and order are equivalent, even with repeated cloud tags',
    () async {
      final summary = await RestoreTagSummary.prepare(
        snapshots: {
          'xhs:equal': _cloud(['ＡＢＣ', '旅行', 'abc']),
        },
        records: [_post('equal')],
        localKeys: {'xhs:equal'},
        readLocal: () async => HistoryTagCatalog(
          byPost: {
            'xhs:equal': [_local('旅行'), _local('abc')],
          },
        ),
      );
      expect(summary.visible, (tagged: 1, different: 0, cleared: 0));
    },
  );

  test(
    'counts unique posts, excludes new posts from differences and requires an explicit versioned clear',
    () async {
      final summary = await _summary();
      expect(summary.visible, (tagged: 4, different: 2, cleared: 1));
      expect(summary.all, (tagged: 5, different: 3, cleared: 2));
    },
  );

  testWidgets('failed local read shows only cloud counts', (tester) async {
    final summary = await tester.runAsync(() => _summary(fail: true));
    expect(summary!.visible, (tagged: 4, different: 0, cleared: 0));
    expect(summary.all, (tagged: 5, different: 0, cleared: 0));
    await tester.pumpWidget(
      MaterialApp(home: CloudRestorePage(gateway: _Gateway(summary))),
    );
    await tester.pumpAndSettle();
    expect(find.text('带标签的帖子'), findsOneWidget);
    expect(find.text('4 个'), findsOneWidget);
    expect(find.textContaining('与本机标签不同'), findsNothing);
    expect(find.textContaining('在云端已清空标签'), findsNothing);
  });

  for (final clearedOnly in [false, true]) {
    testWidgets(
      clearedOnly
          ? 'Drive summary shows cleared count as a standalone row'
          : 'Drive summary screenshot and deleted switch update all three counts',
      (tester) async {
        final summary = clearedOnly
            ? const RestoreTagSummary(
                visible: (tagged: 0, different: 0, cleared: 2),
                all: (tagged: 0, different: 0, cleared: 3),
              )
            : await _summary();
        final output = Platform.environment['EASYSAVE_RESTORE_SCREENSHOT'];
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
        tester.view.physicalSize = const Size(780, 1688);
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
            home: CloudRestorePage(gateway: _Gateway(summary)),
          ),
        );
        await tester.pumpAndSettle();
        if (clearedOnly) {
          expect(find.text('带标签的帖子'), findsNothing);
          expect(find.textContaining('另有'), findsNothing);
          expect(find.textContaining('与本机标签不同'), findsNothing);
          final label = find.text('云端已清空标签的帖子');
          final value = find.text('2 个');
          expect(
            tester.getCenter(value).dy,
            closeTo(tester.getCenter(label).dy, 1),
          );
          expect(
            tester.getTopLeft(value).dx,
            greaterThan(tester.getTopRight(label).dx),
          );
        } else {
          expect(find.text('带标签的帖子'), findsOneWidget);
          expect(find.text('4 个'), findsOneWidget);
          final different = find.text('其中 2 个与本机标签不同');
          final cleared = find.text('另有 1 个帖子在云端已清空标签');
          expect(
            tester.widget<Text>(cleared).style,
            tester.widget<Text>(different).style,
          );
          expect(
            tester.getCenter(cleared).dy,
            greaterThan(tester.getCenter(different).dy),
          );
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
              final png = clearedOnly
                  ? File('${File(output).parent.path}/172-restore-cleared.png')
                  : File(output);
              await png.writeAsBytes(data!.buffer.asUint8List());
            } finally {
              image.dispose();
            }
          });
        }
        await tester.tap(find.byKey(const Key('restore_show_deleted_switch')));
        await tester.pumpAndSettle();
        if (clearedOnly) {
          expect(find.text('3 个'), findsOneWidget);
          return;
        }
        expect(find.text('5 个'), findsOneWidget);
        expect(find.text('其中 3 个与本机标签不同'), findsOneWidget);
        expect(find.text('另有 2 个帖子在云端已清空标签'), findsOneWidget);
      },
    );
  }
}
