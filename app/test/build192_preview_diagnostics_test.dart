import 'dart:async';
import 'dart:io';

import 'package:easysave/core/dev_log.dart';
import 'package:easysave/core/media_request.dart';
import 'package:easysave/services/media_request_policy.dart';
import 'package:easysave/services/preview_video.dart';
import 'package:easysave/services/site_registry.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

class _Client extends http.BaseClient {
  _Client(this.reply);
  final Future<http.StreamedResponse> Function() reply;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    expect(request.headers.containsKey('cookie'), isFalse);
    return reply();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory directory;
  late File file;
  final resource = MediaRequestResource(
    role: MediaResourceRole.video,
    url: 'https://video.twimg.com/example.mp4?token=synthetic',
    request: MediaRequestRequirements(
      transport: MediaTransport.background,
      resumable: true,
    ),
  );
  final policy = MediaRequestPolicy(
    SiteRegistry.builtinById('x')!,
    readCookie: (_) async => throw StateError('unexpected cookie read'),
  );

  setUp(() {
    directory = Directory.systemTemp.createTempSync('preview192_');
    file = File('${directory.path}/preview.mp4');
    DevLog.resetRecentForTesting();
  });
  tearDown(() => directory.deleteSync(recursive: true));

  String logs() {
    final text = DevLog.recentLines(30).join('\n');
    expect(text, isNot(contains('example.mp4')));
    expect(text, isNot(contains('synthetic')));
    return text;
  }

  test('connection failure is attributed before response headers', () async {
    final client = _Client(() async => throw http.ClientException('synthetic'));
    await expectLater(
      fetchPreviewFile(client, policy, resource, file),
      throwsA(isA<http.ClientException>()),
    );
    expect(logs(), contains('type=ClientException stage=connect bytes=0'));
  });

  test('HTTP refusal is attributed to response headers', () async {
    final client = _Client(
      () async => http.StreamedResponse(const Stream.empty(), 403),
    );
    await expectLater(
      fetchPreviewFile(client, policy, resource, file),
      throwsA(isA<FileSystemException>()),
    );
    expect(logs(), contains('stage=response_headers status=403'));
    expect(logs(), contains('stage=response_headers bytes=0'));
  });

  test(
    'transfer interruption records received bytes and removes partial file',
    () async {
      Stream<List<int>> body() async* {
        yield [1, 2, 3];
        throw http.ClientException('synthetic');
      }

      final client = _Client(() async => http.StreamedResponse(body(), 200));
      await expectLater(
        fetchPreviewFile(client, policy, resource, file),
        throwsA(isA<http.ClientException>()),
      );
      expect(logs(), contains('stage=transfer bytes=3'));
      expect(file.existsSync(), isFalse);
    },
  );

  test(
    'idle transfer timeout is distinguishable from a connection failure',
    () async {
      final body = StreamController<List<int>>();
      addTearDown(() => body.close());
      final client = _Client(
        () async => http.StreamedResponse(body.stream, 200),
      );
      await expectLater(
        fetchPreviewFile(
          client,
          policy,
          resource,
          file,
          idleTimeout: const Duration(milliseconds: 10),
        ),
        throwsA(isA<TimeoutException>()),
      );
      expect(logs(), contains('type=timeout stage=transfer bytes=0'));
      expect(file.existsSync(), isFalse);
    },
  );

  test('known content length reports actual download percentages', () async {
    final client = _Client(
      () async => http.StreamedResponse(
        Stream.fromIterable([
          [1, 2],
          [3, 4],
        ]),
        200,
        contentLength: 4,
      ),
    );
    final progress = <int?>[];
    await fetchPreviewFile(
      client,
      policy,
      resource,
      file,
      onProgress: (value) => progress.add(value.percent),
    );
    expect(progress, [0, 50, 100]);
    expect(file.readAsBytesSync(), [1, 2, 3, 4]);
  });
}
