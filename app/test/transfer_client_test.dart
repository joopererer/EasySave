import 'dart:convert';
import 'dart:io';

import 'package:easysave/services/transfer_client.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('easysave/transfer');
  final calls = <MethodCall>[];

  setUp(() {
    calls.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (MethodCall methodCall) async {
      calls.add(methodCall);
      switch (methodCall.method) {
        case 'enqueue':
          return (methodCall.arguments as Map)['jobId'] ?? 'mock_job_1';
        case 'pause':
        case 'resume':
        case 'cancel':
        case 'retry':
        case 'simulateNetwork':
        case 'clearSelfCheckJobs':
        case 'ackHistoryWritten':
          return true;
        case 'snapshot':
          return [
            {
              'jobId': 'job_123',
              'direction': 'download',
              'state': 'running',
              'retryCount': 1,
              'batchId': 'batch_abc',
              'category': 'image',
              'createdAt': 1000,
              'updatedAt': 2000,
              'bytesRead': 512,
              'totalBytes': 1024,
              'fakePlan': 'success',
            }
          ];
        default:
          return null;
      }
    });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  test('TransferClient enqueue invokes method channel with correct arguments', () async {
    final client = TransferClient();
    final jobId = await client.enqueue(
      jobId: 'test_job_1',
      direction: 'download',
      category: 'image',
      batchId: 'batch_1',
      fakePlan: 'success',
    );

    expect(jobId, 'test_job_1');
    expect(calls.length, 1);
    expect(calls.first.method, 'enqueue');
    expect(calls.first.arguments, {
      'jobId': 'test_job_1',
      'direction': 'download',
      'category': 'image',
      'batchId': 'batch_1',
      'fakePlan': 'success',
    });
  });

  test('TransferClient pause, resume, cancel, retry invoke corresponding methods', () async {
    final client = TransferClient();
    expect(await client.pause('job_1'), isTrue);
    expect(await client.resume('job_1'), isTrue);
    expect(await client.cancel('job_1'), isTrue);
    expect(await client.retry('job_1'), isTrue);
    expect(await client.clearSelfCheckJobs(), isTrue);

    expect(calls.map((c) => c.method).toList(), ['pause', 'resume', 'cancel', 'retry', 'clearSelfCheckJobs']);
    for (final call in calls.take(4)) {
      expect((call.arguments as Map)['jobId'], 'job_1');
    }
    expect(calls.last.arguments, isNull);
  });

  test('TransferClient snapshot parses list of TransferJobSnapshot', () async {
    final client = TransferClient();
    final list = await client.snapshot();

    expect(list.length, 1);
    final job = list.first;
    expect(job.jobId, 'job_123');
    expect(job.direction, 'download');
    expect(job.state, 'running');
    expect(job.retryCount, 1);
    expect(job.batchId, 'batch_abc');
    expect(job.category, 'image');
    expect(job.createdAt, 1000);
    expect(job.updatedAt, 2000);
    expect(job.bytesRead, 512);
    expect(job.totalBytes, 1024);
    expect(job.fakePlan, 'success');
  });

  test('TransferStateChangeEvent formats log string with [XFER] prefix and shortId', () {
    const event = TransferStateChangeEvent(
      jobId: '0123456789abcdef',
      from: 'running',
      to: 'waiting_network',
      reason: 'network_error',
      retryCount: 0,
    );
    expect(event.shortId, '89abcdef');
    expect(
      event.toLogString(),
      '[XFER] job=89abcdef state=running->waiting_network reason=network_error retry=0',
    );
  });

  // ---- Channel contract (build 105 / P0 auto-enqueue fix) ----
  //
  // Single source of truth: spec/transfer_channel_contract.json. This test
  // drives the real TransferClient against the mock messenger and asserts the
  // payload it emits matches the spec; the Kotlin TransferChannelContractTest
  // feeds the same `args` into the real native handler. Neither side invents
  // its own data any more (the build-104 gap: a native-only test wrote rows to
  // transfer.db directly and never exercised Dart -> native).
  group('channel contract (shared spec JSON)', () {
    late Map<String, dynamic> spec;
    setUpAll(() async {
      final raw =
          await File('../spec/transfer_channel_contract.json').readAsString();
      spec = jsonDecode(raw) as Map<String, dynamic>;
    });

    test('spec pins the method channel both sides register', () {
      expect(spec['channel'], TransferClient.channelName);
    });

    test('enqueue emits exactly the identity keys the spec requires', () async {
      final enqueue = spec['enqueue'] as Map<String, dynamic>;
      final args = enqueue['args'] as Map<String, dynamic>;
      final required = (enqueue['requiredKeys'] as List).cast<String>();

      final client = TransferClient();
      await client.enqueue(
        jobId: args['jobId'] as String,
        direction: (args['direction'] as String?) ?? 'download',
        category: (args['category'] as String?) ?? 'image',
        batchId: args['batchId'] as String?,
        fakePlan: args['fakePlan'] as String?,
        platform: args['platform'] as String?,
        postId: args['postId'] as String?,
        itemIndex: args['itemIndex'] as int?,
        role: args['role'] as String?,
        mediaId: args['mediaId'] as String?,
        provenance: args['provenance'] as Map<String, dynamic>?,
      );

      expect(calls.single.method, 'enqueue');
      final sent = calls.single.arguments as Map;
      for (final key in required) {
        expect(sent[key], args[key],
            reason: 'enqueue must send `$key` as the spec says');
      }
      // Provenance stays a nested map (embedder contract), never flattened.
      expect(sent['provenance'], args['provenance']);
      final expected = enqueue['expect'] as Map<String, dynamic>;
      expect(sent['platform'], expected['platform']);
      expect(sent['postId'], expected['postId']);
      expect(sent['itemIndex'], expected['itemIndex']);
    });

    test('ackHistoryWritten emits the per-file payload the spec requires',
        () async {
      final ack = spec['ackHistoryWritten'] as Map<String, dynamic>;
      final args = ack['args'] as Map<String, dynamic>;
      final files = (args['files'] as List).cast<Map<String, dynamic>>();
      final requiredFileKeys = (ack['requiredFileKeys'] as List).cast<String>();

      // Built through the production helper (what DownloadManager uses), not
      // hand-written here.
      final payloads = [
        for (final f in files)
          TransferClient.historyFileAckPayload(
            jobId: f['jobId'] as String,
            mediaId: f['mediaId'] as String,
            platform: f['platform'] as String,
            postId: f['postId'] as String,
            itemIndex: f['itemIndex'] as int,
            role: f['role'] as String,
          ),
      ];
      for (final p in payloads) {
        expect(p.keys, containsAll(requiredFileKeys));
      }

      final client = TransferClient();
      final ok = await client.ackHistoryWritten(
        (args['jobIds'] as List).cast<String>(),
        files: payloads,
      );
      expect(ok, isTrue);

      expect(calls.single.method, 'ackHistoryWritten');
      final sent = calls.single.arguments as Map;
      expect(sent['jobIds'], args['jobIds']);
      expect(sent['files'], files,
          reason: 'payload on the wire must equal the spec');
      final expected = ack['expect'] as Map<String, dynamic>;
      final file = (sent['files'] as List).single as Map;
      expect('${file['platform']}:${file['postId']}#${file['itemIndex']}:${file['role']}',
          expected['assetId']);
    });

    test('enqueue trims and drops empty identity values', () async {
      final client = TransferClient();
      await client.enqueue(
        jobId: 'contract_job_2',
        fakePlan: 'success',
        platform: '  xhs  ',
        postId: '',
        itemIndex: 0,
        role: '  ',
        mediaId: '9 ',
      );

      final args = calls.last.arguments as Map;
      expect(args['platform'], 'xhs', reason: 'platform must be trimmed');
      expect(args.containsKey('postId'), isFalse,
          reason: 'empty postId must not be sent');
      expect(args.containsKey('itemIndex'), isFalse,
          reason: 'itemIndex <= 0 must not be sent');
      expect(args.containsKey('role'), isFalse,
          reason: 'whitespace-only role must not be sent');
      expect(args['mediaId'], '9');
    });

    test('ack without files sends only jobIds (old contract kept)', () async {
      final client = TransferClient();
      await client.ackHistoryWritten(['xfer_old_1']);
      final args = calls.last.arguments as Map;
      expect(args['jobIds'], ['xfer_old_1']);
      expect(args.containsKey('files'), isFalse);
    });
  });
}
