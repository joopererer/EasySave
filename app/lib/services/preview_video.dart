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

/// Lets a page that is left stop the download it started.
class PreviewTransfer {
  PreviewLease? _lease;
  bool _cancelled = false;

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
    (file, client, report) => fetchPreviewFile(
      client,
      policy,
      resource,
      file,
      onProgress: report,
      reserve: (bytes) => files.storage.reserve(file, bytes),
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

/// Stage diagnostics contain only timing, status and byte counts, never URLs.
Future<void> fetchPreviewFile(
  http.Client client,
  MediaRequestPolicy policy,
  MediaRequestResource resource,
  File file, {
  Future<void> Function(int)? reserve,
  Duration idleTimeout = const Duration(seconds: 30),
  void Function(PreviewTransferProgress)? onProgress,
}) async {
  var stage = 'connect';
  var bytes = 0;
  final watch = Stopwatch()..start();
  unawaited(
    DevLog.write('PreviewPlayer', 'event=start source=network stage=connect'),
  );
  try {
    final response = await sendAuthorizedMediaGet(client, policy, resource);
    stage = 'response_headers';
    unawaited(
      DevLog.write(
        'PreviewPlayer',
        'event=response source=network stage=$stage status=${response.statusCode} '
            'contentBytes=${response.contentLength ?? -1} elapsedMs=${watch.elapsedMilliseconds}',
      ),
    );
    if (response.statusCode != 200) {
      throw const FileSystemException('PREVIEW_HTTP_FAILED');
    }
    stage = 'transfer';
    final total = response.contentLength;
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
    final sink = file.openWrite();
    try {
      // This bounds inactivity, not the total duration of a large transfer.
      await for (final chunk in response.stream.timeout(idleTimeout)) {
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
    }
    if (bytes == 0) throw const FileSystemException('PREVIEW_EMPTY');
    unawaited(
      DevLog.write(
        'PreviewPlayer',
        'event=complete source=network stage=transfer bytes=$bytes elapsedMs=${watch.elapsedMilliseconds}',
      ),
    );
  } catch (error) {
    if (await file.exists()) await file.delete();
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
