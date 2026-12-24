// Frame times and rebuild counts of the saved page with a library the size of
// a real one: 550 posts, 1400 files, 935 upload records. Not part of the test
// suite, and it asserts no times: they only mean something next to another run
// on the same machine.
//
//   flutter test --no-pub test_bench/history_scroll_bench_test.dart
//
// The file uses nothing newer than v1.18.0, so it can be copied into a checkout
// of that tag to compare. Each `BENCH` line is one scenario.

// ignore_for_file: invalid_use_of_visible_for_testing_member

import 'dart:convert';

import 'package:easysave/pages/history_page.dart';
import 'package:easysave/services/drive_backup_state.dart';
import 'package:easysave/services/drive_upload_service.dart';
import 'package:easysave/services/gallery_locator_service.dart';
import 'package:easysave/services/history_db.dart';
import 'package:easysave/widgets/history_cards.dart';
import 'package:easysave/widgets/verified_asset_image.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _posts = 550;
const _files = 1400;
const _uploads = 935;
const _png =
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGP4z8DwHwAFAAH/iZk9HQAAAABJRU5ErkJggg==';

/// 300 posts of three files and 250 of two.
int _count(int post) => post < _files - 2 * _posts ? 3 : 2;

HistoryRecord _record(int i, DateTime newest) {
  // Several posts a day, over about half a year.
  final at = newest.subtract(Duration(hours: 8 * i));
  final sizes = [(1200, 1600), (1080, 1920), (1600, 1200), (1080, 1080)];
  return HistoryRecord(
    platform: i % 3 == 0 ? 'instagram' : 'xhs',
    postId: 'post-$i',
    postUrl: 'https://example.test/$i',
    title: 'Post $i with a title of an ordinary length',
    authorName: 'author-${i % 60}',
    fileCount: _count(i),
    createdAt: at,
    itemsJson: jsonEncode([
      for (var f = 0; f < _count(i); f++)
        {
          'type': (i + f) % 7 == 0 ? 'video' : 'image',
          'url': 'https://example.test/$i-$f.jpg',
          'width': sizes[(i + f) % 4].$1,
          'height': sizes[(i + f) % 4].$2,
        },
    ]),
    files: [
      for (var f = 0; f < _count(i); f++)
        HistoryFile(
          filename: 'f_${i}_$f.jpg',
          savedAt: at.millisecondsSinceEpoch,
          itemIndex: f + 1,
          mediaId: 'media-$i-$f',
          status: FileStatus.found,
          relativePath: 'Pictures/EasySave/',
        ),
    ],
  );
}

List<Map<String, Object?>> _jobs() {
  final jobs = <Map<String, Object?>>[];
  for (var i = 0; i < _posts && jobs.length < _uploads; i++) {
    final platform = i % 3 == 0 ? 'instagram' : 'xhs';
    for (var f = 0; f < _count(i) && jobs.length < _uploads; f++) {
      jobs.add({
        'assetId': '$platform:post-$i#${f + 1}:main',
        'mediaId': 'media-$i-$f',
        'platform': platform,
        'postId': 'post-$i',
        'itemIndex': f + 1,
        'role': 'main',
        'fileName': 'f.jpg',
        'mimeType': 'image/jpeg',
        'state': 'done',
        'driveFileId': 'drive-$i-$f',
        'kind': 'media',
      });
    }
  }
  return jobs;
}

class _Frames {
  final ms = <double>[];
  final rebuilt = <String, int>{};

  Future<void> pump(WidgetTester tester, [int milliseconds = 16]) async {
    final watch = Stopwatch()..start();
    await tester.pump(Duration(milliseconds: milliseconds));
    ms.add(watch.elapsedMicroseconds / 1000);
  }

  void report(String name) {
    final sorted = [...ms]..sort();
    double at(double q) => sorted[((sorted.length - 1) * q).round()];
    // One line per scenario, on purpose.
    // ignore: avoid_print
    print(
      'BENCH ${jsonEncode({
        'scenario': name,
        'frames': ms.length,
        'total': ms.fold(0.0, (a, b) => a + b).round(),
        'p50': double.parse(at(.5).toStringAsFixed(1)),
        'p90': double.parse(at(.9).toStringAsFixed(1)),
        'max': double.parse(sorted.last.toStringAsFixed(1)),
        'elements': rebuilt.values.fold(0, (a, b) => a + b),
        'postCards': rebuilt['$WaterfallPostCard'] ?? 0,
        'mediaCards': rebuilt['$AllMediaCard'] ?? 0,
      })}',
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  Future<HistoryPageState> open(WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({
      'historyView': 'posts',
      'historyLayout': 'waterfall',
    });
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      const MethodChannel('easysave/drive'),
      (call) async => switch (call.method) {
        'ping' => true,
        'snapshot' => _jobs(),
        'getQueueStatus' => {'wifiOnly': true},
        _ => null,
      },
    );
    messenger.setMockStreamHandler(
      const EventChannel('easysave/drive/events'),
      MockStreamHandler.inline(onListen: (_, _) {}),
    );
    tester.view.physicalSize = const Size(400, 860);
    tester.view.devicePixelRatio = 1;
    HistoryDb.resetInstanceForTesting();
    final assets = [
      for (var i = 0; i < _posts; i++)
        for (var f = 0; f < _count(i); f++)
          AssetEntity(
            id: 'media-$i-$f',
            typeInt: AssetType.image.index,
            width: 1200,
            height: 1600,
          ),
    ];
    final locator = GalleryLocatorService.instance;
    locator.resetForTesting();
    locator.permissionReaderForTesting = () async => PermissionState.authorized;
    locator.albumReaderForTesting = () async => assets;
    locator.presenceProbeForTesting = (_) async => true;
    locator.setScannedForTesting(
      scanned: true,
      permission: PermissionState.authorized,
      assets: assets,
    );
    VerifiedAssetImage.existenceForTesting = (_) async => true;
    final image = MemoryImage(base64Decode(_png));
    VerifiedAssetImage.providerForTesting = (_, _, _) => image;

    final newest = DateTime.now();
    await tester.runAsync(() async {
      final db = await HistoryDb.instance(dbPath: ':memory:');
      HistoryDb.setInstanceForTesting(db);
      await db.clear();
      for (var i = 0; i < _posts; i++) {
        await db.upsert(_record(i, newest));
      }
      await DriveBackupCoordinator.instance.ensureInitialized();
    });
    final key = GlobalKey<HistoryPageState>();
    await tester.pumpWidget(MaterialApp(home: HistoryPage(key: key)));
    final page = key.currentState!;
    for (var i = 0; i < 100 && page.recordCountForTesting < _posts; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(page.recordCountForTesting, _posts);
    expect(
      DriveBackupCoordinator.instance.statusForPost('xhs', 'post-1'),
      DriveBackupState.done,
    );
    return page;
  }

  Future<void> close(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 11));
    tester.view.reset();
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('easysave/drive'),
      null,
    );
    VerifiedAssetImage.providerForTesting = null;
    VerifiedAssetImage.existenceForTesting = null;
    GalleryLocatorService.instance.resetForTesting();
    HistoryDb.resetInstanceForTesting();
  }

  testWidgets('saved page frames', (tester) async {
    final page = await open(tester);

    Future<void> frames(int count) async {
      for (var i = 0; i < count; i++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
    }

    Future<void> show(String view) async {
      await tester.tap(find.byKey(ValueKey('view_switcher_$view')));
      await frames(12);
    }

    /// Three passes: one to warm the code up, one for the times and one for
    /// the rebuilds, because counting them slows the frames down.
    Future<void> bench(
      String name, {
      required Future<void> Function() prepare,
      required Future<void> Function(_Frames) body,
    }) async {
      final result = _Frames();
      for (var pass = 0; pass < 3; pass++) {
        await prepare();
        if (pass == 2) {
          debugOnRebuildDirtyWidget = (element, _) {
            final type = '${element.widget.runtimeType}';
            result.rebuilt[type] = (result.rebuilt[type] ?? 0) + 1;
          };
        }
        try {
          await body(pass == 1 ? result : _Frames());
        } finally {
          debugOnRebuildDirtyWidget = null;
        }
      }
      result.report(name);
    }

    Future<void> top() async {
      page.scrollToForTesting(0);
      await frames(2);
    }

    for (final view in ['posts', 'all', 'creators']) {
      if (view != 'posts') await show(view);
      await bench(
        'scroll $view',
        prepare: top,
        body: (result) async {
          for (var i = 0; i < 80; i++) {
            page.scrollToForTesting(page.scrollOffsetForTesting + 60);
            await result.pump(tester);
          }
        },
      );
      if (view == 'creators') break;
      await bench(
        'drag scrollbar $view',
        prepare: () async {
          await top();
          page.scrollToForTesting(1);
          await frames(2);
        },
        body: (result) async {
          final gesture = await tester.startGesture(
            tester.getCenter(find.byKey(const ValueKey('fast_scrollbar_thumb'))),
          );
          for (var i = 0; i < 30; i++) {
            await gesture.moveBy(const Offset(0, 20));
            await result.pump(tester);
          }
          expect(page.scrollOffsetForTesting, greaterThan(5000));
          await gesture.up();
          await tester.pump(const Duration(milliseconds: 300));
        },
      );
      await top();
    }

    Future<void> switches(_Frames result) async {
      for (final view in ['all', 'posts', 'creators', 'posts']) {
        await tester.tap(find.byKey(ValueKey('view_switcher_$view')));
        for (var i = 0; i < 4; i++) {
          await result.pump(tester);
        }
      }
    }

    await show('posts');
    await bench('switch modes at the top', prepare: () async {}, body: switches);
    for (final view in ['all', 'posts']) {
      await show(view);
      // The end is only an estimate until the cards before it are laid out.
      for (var i = 0; i < 4; i++) {
        page.scrollToForTesting(double.maxFinite);
        await frames(1);
      }
    }
    await bench('switch modes far down', prepare: () async {}, body: switches);
    await close(tester);
  }, timeout: const Timeout(Duration(minutes: 8)));
}
