import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:video_player/video_player.dart';

import '../core/dev_log.dart';
import '../core/media_request.dart';
import '../core/models.dart';
import 'authorized_media_http.dart';
import 'media_request_policy.dart';
import 'network_status.dart';
import 'preview_files.dart';
import 'site_registry.dart';

class PreviewTransferProgress {
  const PreviewTransferProgress(this.receivedBytes, this.totalBytes);
  final int receivedBytes;
  final int? totalBytes;
  int? get percent => totalBytes == null || totalBytes! <= 0
      ? null
      : (receivedBytes * 100 ~/ totalBytes!).clamp(0, 100).toInt();
}

/// All preview files together, enforced by the native `PreviewFiles`.
const previewStorageLimit = 300 * 1000 * 1000;

const largePreviewFailureMessage = '视频较大，加载失败，可直接保存后观看';

/// Plays a preview file and gives it back when the player is disposed.
class _FilePreview extends VideoPlayerController {
  _FilePreview(super.file, this._lease) : super.file();
  final PreviewLease _lease;
  bool _broken = false;

  @override
  Future<void> initialize() async {
    try {
      await super.initialize();
    } catch (_) {
      // Retrying must fetch the video again, not replay a bad file.
      _broken = true;
      rethrow;
    }
  }

  @override
  Future<void> dispose() async {
    try {
      await super.dispose();
    } finally {
      _lease.release(discard: _broken);
    }
  }
}

/// Why a preview download is waiting for the user.
class PreviewHold {
  const PreviewHold({
    required this.metered,
    required this.receivedBytes,
    this.totalBytes,
  });

  /// True: going on would use mobile data. False: the connection was lost.
  final bool metered;
  final int receivedBytes;
  final int? totalBytes;
}

/// Completes when the user wants to go on, and throws when the page was left.
/// It is asked again for every download and every metered network.
typedef PreviewAsk = Future<void> Function(PreviewHold hold);

/// Nobody could be asked about using mobile data.
class PreviewDeclined implements Exception {
  const PreviewDeclined();
}

/// The transfer stopped because the device moved to a metered network.
class PreviewInterrupted implements Exception {
  const PreviewInterrupted();
}

/// What is on disk already, so that a paused download can go on from there.
class PreviewPart {
  int received = 0;
  int? total;
  String? validator;
}

/// Lets a page that is left stop the download it started.
class PreviewTransfer {
  PreviewLease? _lease;
  bool _cancelled = false;
  bool get cancelled => _cancelled;

  void cancel() {
    _cancelled = true;
    _lease?.release();
  }
}

/// A player cannot expose its redirect hops. Fetch through the policy first,
/// then play a local cache file so no player request can bypass authorization.
Future<VideoPlayerController> networkPreviewController(
  String url,
  String platform, {
  MediaItem? item,
  PreviewTransfer? transfer,
  PreviewAsk? ask,
  void Function(PreviewTransferProgress)? onProgress,
}) async {
  final site = SiteRegistry.current.byId(platform);
  if (site == null) {
    throw const MediaPolicyException('REQUEST_SITE_REJECTED', '');
  }
  final policy = MediaRequestPolicy(site);
  final media = item ?? MediaItem(type: 'video', url: url);
  final resources = policy.resourcesFor(media);
  final resource = resources.where((r) => r.url == url).firstOrNull;
  if (resource == null) {
    policy.rejectResource(url);
  }
  final files = PreviewFiles.instance;
  final lease = files.lease<PreviewTransferProgress>(
    PreviewFiles.keyOf(platform, url),
    (file, client, report) => downloadPreviewFile(
      client,
      policy,
      resource,
      file,
      onProgress: report,
      reserve: (bytes) => files.storage.reserve(file, bytes),
      ask: ask,
      cancelled: () => transfer?.cancelled ?? false,
    ),
    onProgress: onProgress,
  );
  transfer?._lease = lease;
  if (transfer?._cancelled ?? false) lease.release();
  try {
    final file = await lease.file;
    if (lease.released) throw const PreviewCancelled();
    return _FilePreview(file, lease);
  } catch (_) {
    lease.release();
    rethrow;
  }
}

bool _isConnectionFailure(Object error) =>
    error is PreviewInterrupted ||
    error is http.ClientException ||
    error is SocketException ||
    error is HttpException ||
    error is TimeoutException;

/// Size of the video from a one-byte request, null when the server hides it.
Future<int?> _probeSize(
  http.Client client,
  MediaRequestPolicy policy,
  MediaRequestResource resource,
) async {
  try {
    final response = await sendAuthorizedMediaGet(
      client,
      policy,
      resource,
      timeout: const Duration(seconds: 5),
      extraHeaders: const {'Range': 'bytes=0-0'},
    );
    unawaited(response.stream.listen(null, onError: (_) {}).cancel());
    if (response.statusCode == 200) return response.contentLength;
    return _contentRange(response)?.total;
  } on MediaPolicyException {
    rethrow;
  } catch (_) {
    return null;
  }
}

({int start, int total})? _contentRange(http.StreamedResponse response) {
  if (response.statusCode != 206) return null;
  final match = RegExp(
    r'^bytes (\d+)-\d+/(\d+)$',
  ).firstMatch(response.headers['content-range'] ?? '');
  return match == null
      ? null
      : (start: int.parse(match[1]!), total: int.parse(match[2]!));
}

/// Downloads a preview, and never over a metered network without consent.
///
/// Consent holds for this download on that one network. When the device moves
/// to a metered network midway, or loses its connection, the bytes on disk stay
/// and the download waits for [ask].
Future<void> downloadPreviewFile(
  http.Client client,
  MediaRequestPolicy policy,
  MediaRequestResource resource,
  File file, {
  Future<void> Function(int)? reserve,
  PreviewAsk? ask,
  bool Function()? cancelled,
  NetworkStatus? network,
  Duration settle = const Duration(seconds: 1),
  void Function(PreviewTransferProgress)? onProgress,
}) async {
  final status = network ?? NetworkStatus.instance;
  final part = PreviewPart();
  void log(String event) => unawaited(
    DevLog.write(
      'PreviewPlayer',
      '$event bytes=${part.received} total=${part.total ?? -1}',
    ),
  );
  void stopIfLeft() {
    if (cancelled?.call() ?? false) throw const PreviewCancelled();
  }

  while (true) {
    String? approved;
    final before = (await status.query()).metered;
    stopIfLeft();
    if (before != null) {
      part.total ??= await _probeSize(client, policy, resource);
      stopIfLeft();
      if ((part.total ?? 0) > previewStorageLimit) {
        throw const FileSystemException('PREVIEW_TOO_LARGE');
      }
      if (ask == null) throw const PreviewDeclined();
      log('event=hold reason=metered');
      await ask(
        PreviewHold(
          metered: true,
          receivedBytes: part.received,
          totalBytes: part.total,
        ),
      );
      final now = (await status.query()).metered;
      stopIfLeft();
      if (now != null && now != before) continue;
      approved = now;
      log('event=resume metered=${approved != null}');
    }

    final switched = Completer<void>();
    void watch() {
      final now = status.metered.value;
      if (now != null && now != approved && !switched.isCompleted) {
        switched.complete();
      }
    }

    status.metered.addListener(watch);
    try {
      await fetchPreviewFile(
        client,
        policy,
        resource,
        file,
        reserve: reserve,
        onProgress: onProgress,
        part: part,
        interrupted: switched.future,
        admit: () async {
          final now = (await status.query()).metered;
          if (now != null && now != approved) throw const PreviewInterrupted();
        },
      );
      return;
    } catch (error) {
      stopIfLeft();
      if (!_isConnectionFailure(error)) rethrow;
      var now = await status.query();
      if (part.received > 0 && now.online && now.metered == approved) {
        // A socket often breaks before the system reports the lost network.
        await Future<void>.delayed(settle);
        now = await status.query();
      }
      stopIfLeft();
      if (now.metered != null && now.metered != approved) continue;
      // Back on a free network: nothing to ask, go on from the same byte.
      if (approved != null && now.online && now.metered == null) continue;
      if (now.online || part.received == 0 || ask == null) rethrow;
    } finally {
      status.metered.removeListener(watch);
    }

    log('event=hold reason=offline');
    final cellular = Completer<void>();
    void appeared() {
      if (status.metered.value != null && !cellular.isCompleted) {
        cellular.complete();
      }
    }

    status.metered.addListener(appeared);
    try {
      appeared();
      // Mobile data turns this wait into the question at the top of the loop.
      await Future.any([
        ask(
          PreviewHold(
            metered: false,
            receivedBytes: part.received,
            totalBytes: part.total,
          ),
        ),
        cellular.future,
      ]);
    } finally {
      status.metered.removeListener(appeared);
    }
  }
}

/// Ends [source] with [PreviewInterrupted] as soon as [stop] completes.
Stream<List<int>> _until(Stream<List<int>> source, Future<void>? stop) {
  if (stop == null) return source;
  late final StreamController<List<int>> out;
  StreamSubscription<List<int>>? input;
  out = StreamController(
    onListen: () {
      input = source.listen(out.add, onError: out.addError, onDone: out.close);
      stop.then((_) {
        if (out.isClosed) return;
        out.addError(const PreviewInterrupted());
      });
    },
    onPause: () => input?.pause(),
    onResume: () => input?.resume(),
    onCancel: () => input?.cancel(),
  );
  return out.stream;
}

/// Stage diagnostics contain only timing, status and byte counts, never URLs.
Future<void> fetchPreviewFile(
  http.Client client,
  MediaRequestPolicy policy,
  MediaRequestResource resource,
  File file, {
  Future<void> Function(int)? reserve,
  Duration idleTimeout = const Duration(seconds: 30),
  void Function(PreviewTransferProgress)? onProgress,
  PreviewPart? part,
  Future<void>? interrupted,
  Future<void> Function()? admit,
}) async {
  var stage = 'connect';
  var bytes = part?.received ?? 0;
  final resuming = bytes > 0;
  final watch = Stopwatch()..start();
  unawaited(
    DevLog.write('PreviewPlayer', 'event=start source=network stage=connect'),
  );
  try {
    final response = await sendAuthorizedMediaGet(
      client,
      policy,
      resource,
      extraHeaders: {
        if (resuming) ...{
          'Range': 'bytes=$bytes-',
          'If-Range': ?part!.validator,
        },
      },
    );
    stage = 'response_headers';
    unawaited(
      DevLog.write(
        'PreviewPlayer',
        'event=response source=network stage=$stage status=${response.statusCode} '
            'contentBytes=${response.contentLength ?? -1} elapsedMs=${watch.elapsedMilliseconds}',
      ),
    );
    try {
      // The device may have changed networks since the request was allowed.
      await admit?.call();
      final range = _contentRange(response);
      if (response.statusCode == 200) {
        // A server that ignores the range sends the video from the start.
        bytes = 0;
        part?.received = 0;
      } else if (!resuming ||
          range == null ||
          range.start != bytes ||
          range.total != part!.total) {
        throw const FileSystemException('PREVIEW_HTTP_FAILED');
      }
    } catch (_) {
      unawaited(response.stream.listen(null, onError: (_) {}).cancel());
      rethrow;
    }
    stage = 'transfer';
    final total = bytes > 0 ? part!.total : response.contentLength;
    if (bytes == 0) {
      final etag = response.headers['etag'];
      part
        ?..total = total
        ..validator = etag != null && !etag.startsWith('W/') ? etag : null;
    }
    final canResume =
        total != null &&
        (bytes > 0 || response.headers['accept-ranges'] == 'bytes');
    var reserved = total ?? 0;
    if (reserved > 0) await reserve?.call(reserved);
    var lastReported = -1;
    void reportProgress() {
      final progress = PreviewTransferProgress(bytes, total);
      // Avoid rebuilding a viewer for every packet of a large video.
      final amount = progress.percent ?? bytes ~/ (1024 * 1024);
      if (amount == lastReported) return;
      lastReported = amount;
      onProgress?.call(progress);
    }

    reportProgress();
    final sink = file.openWrite(
      mode: bytes > 0 ? FileMode.append : FileMode.write,
    );
    try {
      // This bounds inactivity, not the total duration of a large transfer.
      await for (final chunk in _until(
        response.stream.timeout(idleTimeout),
        interrupted,
      )) {
        bytes += chunk.length;
        if (bytes > previewStorageLimit) {
          throw const FileSystemException('PREVIEW_TOO_LARGE');
        }
        if (bytes > reserved) {
          reserved = (bytes + 1024 * 1024).clamp(bytes, previewStorageLimit);
          await reserve?.call(reserved);
        }
        sink.add(chunk);
        reportProgress();
      }
    } finally {
      await sink.close();
      if (part != null) part.received = canResume ? bytes : 0;
    }
    if (bytes == 0) throw const FileSystemException('PREVIEW_EMPTY');
    unawaited(
      DevLog.write(
        'PreviewPlayer',
        'event=complete source=network stage=transfer bytes=$bytes elapsedMs=${watch.elapsedMilliseconds}',
      ),
    );
  } catch (error) {
    // With a [part] the caller decides whether the bytes are still useful.
    if (part == null && await file.exists()) await file.delete();
    unawaited(
      DevLog.write(
        'PreviewPlayer',
        'event=failed source=network type=${playbackFailureType(error)} '
            'stage=$stage bytes=$bytes elapsedMs=${watch.elapsedMilliseconds}',
      ),
    );
    rethrow;
  }
}

String previewPlaybackError(String platform) =>
    SiteRegistry.current.byId(platform)?.data['previewErrorMessage']
        as String? ??
    '暂时无法播放，请重试或下载后观看';

String previewFailureMessage(Object error, String platform) =>
    error is MediaPolicyException
    ? '该资源地址不在允许范围内'
    : previewPlaybackError(platform);

/// Log-safe type of a playback failure.
///
/// Never the source and never the native message: `video_player` puts the URL
/// into both `VideoPlayerValue.errorDescription` and the exception it throws, so
/// only a stable token leaves this function.
String playbackFailureType(Object? error) {
  if (error == null) return 'unknown';
  if (error is MediaPolicyException) return 'policy:${_tokenOf(error.code)}';
  if (error is PlatformException) return 'platform:${_tokenOf(error.code)}';
  if (error is FileSystemException) {
    final message = error.message.trim();
    final local = RegExp(r'^[A-Z][A-Z_]{2,40}$').hasMatch(message);
    return 'file:${local ? message : 'io'}';
  }
  if (error is TimeoutException) return 'timeout';
  if (error is MissingPluginException) return 'no_plugin';
  if (error is FormatException) return 'format';
  return _tokenOf(error.runtimeType.toString());
}

String _tokenOf(String value) =>
    RegExp(r'^[A-Za-z0-9_.-]{1,48}$').hasMatch(value) ? value : 'error';
