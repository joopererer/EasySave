// Copyright 2026 EasySave. All rights reserved.
// v1.15: the new "EasySave：选择下载" share entry starts the background engine
// with mode="select" and source="share_choose". The select panel is hosted by
// a transparent Activity (no SYSTEM_ALERT_WINDOW needed).
//
// These tests verify the Dart side:
//  - cancel (selectResult = null) → no batch started, engine goes idle
//  - partial selection → only picked items are downloaded

import 'dart:async';

import 'package:easysave/background/background_entry.dart' as bg;
import 'package:easysave/core/models.dart';
import 'package:easysave/services/download_manager.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'test_helpers.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

const MethodChannel _task = MethodChannel('easysave/bgtask');
const StandardMethodCodec _codec = StandardMethodCodec();
const String _link = 'https://xhslink.cn/o/pSk2BZw53J';

class _Host {
  final List<String> methods = <String>[];
  final List<dynamic> methodArgs = <dynamic>[];
  final List<String> logs = <String>[];

  void install() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_task, (call) {
      methods.add(call.method);
      methodArgs.add(call.arguments);
      if (call.method == 'log') logs.add('${call.arguments}');
      return Future<Object?>.value();
    });
  }

  Future<void> submit({String mode = 'select', String source = 'share_choose'}) async {
    await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .handlePlatformMessage(
          _task.name,
          _codec.encodeMethodCall(
            MethodCall('submit', <String, Object?>{
              'mode': mode,
              'urls': <String>[_link],
              'source': source,
            }),
          ),
          (_) {},
        );
  }

  Future<void> selectResult(List<int>? indices) async {
    await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .handlePlatformMessage(
          _task.name,
          _codec.encodeMethodCall(
            MethodCall('selectResult', <String, Object?>{
              if (indices != null) 'indices': indices,
            }),
          ),
          (_) {},
        );
  }

  bool logged(String needle) => logs.any((line) => line.contains(needle));
  bool called(String method) => methods.contains(method);
}

ParsedPost _post() => ParsedPost(
  platform: 'xhs',
  id: 'p1',
  url: _link,
  author: PostAuthor(name: 'tester'),
  items: <MediaItem>[
    MediaItem(type: 'image', url: 'https://sns-img.xhscdn.com/a.jpg'),
    MediaItem(type: 'image', url: 'https://sns-img.xhscdn.com/b.jpg'),
    MediaItem(type: 'video', url: 'https://sns-img.xhscdn.com/c.mp4', videoUrl: 'https://sns-img.xhscdn.com/c.mp4'),
  ],
);

DownloadBatch _finishedBatch(ParsedPost post, List<int> indices) {
  final jobs = <DownloadJob>[
    for (final index in indices)
      DownloadJob(
        key: 'k$index',
        label: 'item $index',
        filename: 'p1_$index.jpg',
        urls: <String>['https://sns-img.xhscdn.com/a.jpg'],
        isImage: true,
        itemIndex: index,
      ),
  ];
  for (final job in jobs) {
    job.state = JobState.done;
    job.saved = true;
    job.savedTitle = job.filename;
  }
  return DownloadBatch(
    batchId: 'batch-share',
    album: 'EasySave',
    postUrl: post.url,
    platform: post.platform,
    postId: post.id,
    jobs: jobs,
    source: DownloadBatch.sourceBackground,
  );
}

/// Minimal panel items: one entry per post item, no real native calls.
List<Map<String, Object?>> _fakePanelItems(ParsedPost post) {
  return <Map<String, Object?>>[
    for (var i = 0; i < post.items.length; i++)
      <String, Object?>{'video': post.items[i].type == 'video', 'saved': false},
  ];
}

Future<void> settle([
  Duration total = const Duration(milliseconds: 1400),
]) async {
  final until = DateTime.now().add(total);
  while (DateTime.now().isBefore(until)) {
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _Host host;
  List<int>? batchIndices;

  setUp(() {
    host = _Host()..install();
    SharedPreferencesStorePlatform.instance =
        InMemorySharedPreferencesStore.empty();
    bg.backgroundParserInitForTesting = () async {};
    bg.backgroundDownloadsInitForTesting = () async {};
    bg.backgroundParseForTesting =
        (url, {required source, onCacheMiss}) async => _post();
    bg.backgroundStartBatchForTesting = (post, indices, settings,
        {onBatchReady}) async {
      batchIndices = indices;
      final batch = _finishedBatch(post, indices);
      onBatchReady?.call(batch);
      return batch;
    };
    bg.backgroundSelectPanelItemsForTesting = _fakePanelItems;
    bg.backgroundNativeTimeout = const Duration(seconds: 3);
    bg.backgroundStepTimeout = const Duration(seconds: 10);
    batchIndices = null;
  });

  tearDown(() {
    bg.backgroundParserInitForTesting = null;
    bg.backgroundDownloadsInitForTesting = null;
    bg.backgroundParseForTesting = null;
    bg.backgroundStartBatchForTesting = null;
    bg.backgroundSelectPanelItemsForTesting = null;
    bg.backgroundNativeTimeout = const Duration(seconds: 3);
    bg.backgroundStepTimeout = const Duration(seconds: 10);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_task, null);
    SharedPreferencesStorePlatform.instance =
        InMemorySharedPreferencesStore.empty();
  });

  test('share_choose cancel sends no batch and goes idle', () async {
    bg.backgroundEntry();
    await settle(const Duration(milliseconds: 50));
    // Fire submit without awaiting: the handler blocks on the select completer,
    // and selectResult can only arrive after this call returns.
    unawaited(host.submit(mode: 'select', source: 'share_choose'));

    // Wait for the panel to be shown.
    await waitFor(() => host.called('showSelectPanel'),
        description: 'select panel is shown');

    // User cancels (back press or panel close).
    await host.selectResult(null);

    await waitFor(() => host.called('idle'),
        description: 'engine goes idle after cancel');
    expect(host.logged('SELECT cancelled'), isTrue);
    expect(batchIndices, isNull,
        reason: 'no batch should be started on cancel');
    expect(host.called('unmountSelectPanel'), isTrue);
  });

  test('share_choose partial selection downloads only picked items', () async {
    bg.backgroundEntry();
    await settle(const Duration(milliseconds: 50));
    unawaited(host.submit(mode: 'select', source: 'share_choose'));

    await waitFor(() => host.called('showSelectPanel'),
        description: 'select panel is shown');

    // User picks only the second item (index 1).
    await host.selectResult(<int>[1]);

    await waitFor(() => batchIndices != null,
        description: 'batch starts with picked items');
    expect(batchIndices, equals(<int>[1]));
    expect(host.logged('step=batch-start ok'), isTrue);
  });
}
