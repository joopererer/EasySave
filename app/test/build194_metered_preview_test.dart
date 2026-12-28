import 'dart:async';
import 'dart:io';

import 'package:easysave/core/media_request.dart';
import 'package:easysave/services/media_request_policy.dart';
import 'package:easysave/services/network_status.dart';
import 'package:easysave/services/preview_files.dart';
import 'package:easysave/services/preview_video.dart';
import 'package:easysave/services/site_registry.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import 'support/pump_until_ui.dart';

/// Serves ten bytes. [cut] holds the first full transfer after four of them.
class _Server extends http.BaseClient {
  final requests = <http.BaseRequest>[];
  StreamController<List<int>>? cut;
  bool ranges = true;
  int size = 10;

  static const bytes = [0, 1, 2, 3, 4, 5, 6, 7, 8, 9];

  List<String?> get rangeHeaders => [
    for (final request in requests) request.headers['Range'],
  ];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    requests.add(request);
    expect(request.headers.keys.map((k) => k.toLowerCase()), isNot(contains('cookie')));
    final headers = {
      if (ranges) 'accept-ranges': 'bytes',
      'etag': '"v1"',
    };
    final range = request.headers['Range'];
    if (range != null && ranges) {
      final match = RegExp(r'^bytes=(\d+)-(\d*)$').firstMatch(range)!;
      final start = int.parse(match[1]!);
      final end = match[2]!.isEmpty ? 9 : int.parse(match[2]!);
      return http.StreamedResponse(
        Stream.value(bytes.sublist(start, end + 1)),
        206,
        headers: {...headers, 'content-range': 'bytes $start-$end/$size'},
      );
    }
    final held = cut;
    if (held != null) {
      cut = null;
      held.add(bytes.sublist(0, 4));
      return http.StreamedResponse(
        held.stream,
        200,
        contentLength: size,
        headers: headers,
      );
    }
    return http.StreamedResponse(
      Stream.value(bytes),
      200,
      contentLength: size,
      headers: headers,
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('easysave/connectivity');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final status = NetworkStatus.instance;
  late Directory directory;
  late File file;
  late _Server server;
  late bool online;
  String? metered;
  late List<PreviewHold> asked;
  late List<Completer<void>> answers;
  var received = 0;

  final policy = MediaRequestPolicy(
    SiteRegistry.builtinById('x')!,
    readCookie: (_) async => throw StateError('unexpected cookie read'),
  );
  final resource = MediaRequestResource(
    role: MediaResourceRole.video,
    url: 'https://video.twimg.com/example.mp4',
    request: MediaRequestRequirements(
      transport: MediaTransport.background,
      resumable: true,
    ),
  );

  setUp(() {
    directory = Directory.systemTemp.createTempSync('preview194_');
    file = File('${directory.path}/preview.mp4');
    server = _Server();
    online = true;
    metered = null;
    asked = [];
    answers = [];
    received = 0;
    status.resetForTesting();
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'active');
      return {'online': online, 'metered': metered};
    });
  });
  tearDown(() {
    messenger.setMockMethodCallHandler(channel, null);
    status.resetForTesting();
    directory.deleteSync(recursive: true);
  });

  /// What the platform does when the default network changes.
  void switchTo({required bool isOnline, String? network}) {
    online = isOnline;
    metered = network;
    status.metered.value = network;
  }

  Future<void> start({bool Function()? cancelled}) => downloadPreviewFile(
    server,
    policy,
    resource,
    file,
    cancelled: cancelled,
    settle: Duration.zero,
    onProgress: (progress) => received = progress.receivedBytes,
    ask: (hold) {
      asked.add(hold);
      answers.add(Completer());
      return answers.last.future;
    },
  );

  test('an unmetered network never asks', () async {
    await start();
    expect(asked, isEmpty);
    expect(server.rangeHeaders, [null]);
    expect(file.readAsBytesSync(), _Server.bytes);
  });

  test('a metered network asks with the size before any download', () async {
    metered = '101';
    final done = start();
    await waitFor(
      () => asked.isNotEmpty,
      description: 'the first question',
    );
    expect(asked.single.metered, isTrue);
    expect(asked.single.totalBytes, 10);
    expect(server.rangeHeaders, ['bytes=0-0']);
    expect(file.existsSync(), isFalse);
    answers.single.complete();
    await done;
    expect(server.rangeHeaders, ['bytes=0-0', null]);
    expect(file.readAsBytesSync(), _Server.bytes);

    // Consent was for that download only.
    final again = start();
    await waitFor(
      () => asked.length == 2,
      description: 'the second question',
    );
    answers.last.complete();
    await again;
  });

  test('consent does not cover another metered network', () async {
    metered = '101';
    final done = start();
    await waitFor(
      () => asked.isNotEmpty,
      description: 'the first question',
    );
    switchTo(isOnline: true, network: '102');
    answers.single.complete();
    await waitFor(
      () => asked.length == 2,
      description: 'the second question',
    );
    answers.last.complete();
    await done;
  });

  test('nobody to ask means no mobile data', () async {
    metered = '101';
    await expectLater(
      downloadPreviewFile(server, policy, resource, file),
      throwsA(isA<PreviewDeclined>()),
    );
    expect(server.rangeHeaders, ['bytes=0-0']);
  });

  test('a video over the limit fails without a question', () async {
    metered = '101';
    server.size = previewStorageLimit + 1;
    await expectLater(start(), throwsA(isA<FileSystemException>()));
    expect(asked, isEmpty);
  });

  test('moving to a metered network pauses, then goes on where it was', () async {
    server.cut = StreamController();
    final done = start();
    await waitFor(
      () => server.requests.isNotEmpty,
      description: 'the first request',
    );
    await waitFor(() => received == 4, description: 'four bytes have arrived');
    switchTo(isOnline: true, network: '101');
    await waitFor(
      () => asked.isNotEmpty,
      description: 'the first question',
    );
    expect(asked.single.metered, isTrue);
    expect(asked.single.receivedBytes, 4);
    expect(asked.single.totalBytes, 10);
    // Nothing reports a request that is not sent.
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(server.requests, hasLength(1), reason: 'waits for the answer');
    answers.single.complete();
    await done;
    expect(server.rangeHeaders, [null, 'bytes=4-']);
    expect(server.requests.last.headers['If-Range'], '"v1"');
    expect(file.readAsBytesSync(), _Server.bytes);
  });

  test('Wi-Fi lost first, mobile data later: still asks', () async {
    final body = server.cut = StreamController();
    final done = start();
    await waitFor(
      () => server.requests.isNotEmpty,
      description: 'the first request',
    );
    await waitFor(() => received == 4, description: 'four bytes have arrived');
    switchTo(isOnline: false);
    body.addError(http.ClientException('synthetic'));
    await waitFor(
      () => asked.isNotEmpty,
      description: 'the first question',
    );
    expect(asked.single.metered, isFalse);
    switchTo(isOnline: true, network: '101');
    await waitFor(
      () => asked.length == 2,
      description: 'the second question',
    );
    expect(asked.last.metered, isTrue);
    expect(asked.last.receivedBytes, 4);
    expect(server.requests, hasLength(1));
    answers.last.complete();
    await done;
    expect(file.readAsBytesSync(), _Server.bytes);
  });

  test('without byte ranges the question names the whole video', () async {
    server
      ..ranges = false
      ..cut = StreamController();
    final done = start();
    await waitFor(
      () => server.requests.isNotEmpty,
      description: 'the first request',
    );
    await waitFor(() => received == 4, description: 'four bytes have arrived');
    switchTo(isOnline: true, network: '101');
    await waitFor(
      () => asked.isNotEmpty,
      description: 'the first question',
    );
    expect(asked.single.receivedBytes, 0);
    answers.single.complete();
    await done;
    expect(server.rangeHeaders, [null, null]);
    expect(file.readAsBytesSync(), _Server.bytes);
  });

  test('a failure on a working network is still a failure', () async {
    final body = server.cut = StreamController();
    final done = expectLater(start(), throwsA(isA<http.ClientException>()));
    await waitFor(
      () => server.requests.isNotEmpty,
      description: 'the first request',
    );
    await waitFor(() => received == 4, description: 'four bytes have arrived');
    body.addError(http.ClientException('synthetic'));
    await done;
    expect(asked, isEmpty);
  });

  test('leaving the page ends the wait', () async {
    metered = '101';
    final done = expectLater(start(), throwsA(isA<PreviewCancelled>()));
    await waitFor(
      () => asked.isNotEmpty,
      description: 'the first question',
    );
    answers.single.completeError(const PreviewCancelled());
    await done;
    expect(server.rangeHeaders, ['bytes=0-0']);
  });

  test('a cached video plays on mobile data without a question', () async {
    final previews = PreviewFiles(storage: _Files(directory))..openSession();
    Future<void> download(
      File target,
      http.Client _,
      void Function(PreviewTransferProgress) report,
    ) => downloadPreviewFile(
      server,
      policy,
      resource,
      target,
      ask: (hold) async => asked.add(hold),
    );
    final first = previews.lease('a', download);
    await first.file;
    first.release();
    metered = '101';
    final again = previews.lease('a', download);
    expect((await again.file).readAsBytesSync(), _Server.bytes);
    expect(asked, isEmpty);
    expect(server.requests, hasLength(1));
  });
}

class _Files extends PreviewStorage {
  _Files(this.root);
  final Directory root;
  @override
  Future<File> acquire() async => File('${root.path}/kept.mp4');
}
