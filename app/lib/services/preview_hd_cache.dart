import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ffi';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

import '../core/dev_log.dart';
import '../core/media_request.dart';
import '../core/models.dart';
import 'download_manager.dart';
import 'image_dimensions.dart';
import 'image_format_preference.dart';
import 'media_content_type.dart';
import 'media_request_policy.dart';
import 'settings.dart';
import 'site_registry.dart';
import 'transfer_headers.dart';

part 'preview_hd_cache_disk.dart';
part 'preview_hd_cache_identity.dart';

enum PreviewHdCacheStage {
  payloadStaged,
  beforePublish,
  beforeValidate,
  fullValidation,
  maintenanceSnapshot,
}

class PreviewHdEntry {
  const PreviewHdEntry({
    required this.key,
    required this.file,
    required this.bytes,
    required this.width,
    required this.height,
  });

  final String key;
  final File file;
  final int bytes;
  final int? width;
  final int? height;
}

class PreviewHdLoadResult {
  const PreviewHdLoadResult({
    this.entry,
    this.cancelled = false,
    this.failed = false,
  });

  final PreviewHdEntry? entry;
  final bool cancelled;
  final bool failed;
}

class PreviewHdLookupResult {
  const PreviewHdLookupResult({
    this.entry,
    this.missReason,
    this.previewFields = '-',
    this.saveFields = '-',
  });

  final PreviewHdEntry? entry;
  final String? missReason;
  final String previewFields;
  final String saveFields;
}

class PreviewHdCancelToken {
  bool _cancelled = false;
  final List<VoidCallback> _listeners = [];

  bool get isCancelled => _cancelled;

  void addListener(VoidCallback cb) {
    if (_cancelled) {
      cb();
      return;
    }
    _listeners.add(cb);
  }

  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    for (final cb in List<VoidCallback>.of(_listeners)) {
      try {
        cb();
      } catch (_) {}
    }
    _listeners.clear();
  }
}

/// Disk LRU + TTL cache backed by independently published image generations.
class PreviewHdCache {
  PreviewHdCache();

  static final PreviewHdCache instance = PreviewHdCache();

  static const int defaultMaxBytes = 300 * 1024 * 1024;
  static const Duration defaultMaxAge = Duration(hours: 24);
  static const Duration defaultTempMaxAge = Duration(minutes: 5);

  @visibleForTesting
  int maxBytesForTesting = defaultMaxBytes;

  @visibleForTesting
  Duration maxAgeForTesting = defaultMaxAge;

  @visibleForTesting
  Duration tempMaxAgeForTesting = defaultTempMaxAge;

  @visibleForTesting
  DateTime Function() clockForTesting = DateTime.now;

  @visibleForTesting
  Future<Directory> Function()? cacheDirForTesting;

  @visibleForTesting
  http.Client Function()? httpClientForTesting;

  @visibleForTesting
  ImageFormatPreference? formatPrefForTesting;

  @visibleForTesting
  Future<void> Function(PreviewHdCacheStage stage, String key)?
  onDiskStageForTesting;

  @visibleForTesting
  Future<void> maintainDiskForTesting() => _disk.maintain();

  final Map<String, Future<PreviewHdLoadResult>> _inFlight = {};
  late final _PreviewHdDisk _disk = _PreviewHdDisk(this);

  static String buildKey({
    required String platform,
    required String postId,
    required int itemIndex,
    required String candidateUrl,
  }) {
    return _HdIdentity.of(platform, candidateUrl).key(platform, postId, itemIndex);
  }

  final _urlHistory = _HdUrlHistory();

  static String shortHash(String key) =>
      key.length <= 8 ? key : key.substring(0, 8);

  static String shortUrlHash(String url) =>
      shortHash(sha256.convert(utf8.encode(url)).toString());

  /// Selects the exact primary candidate URL that [DownloadManager.planFiles]
  /// would pick for [item] under the current [ImageFormatPreference].
  Future<
    ({
      String candidateUrl,
      MediaRequestResource resource,
      MediaRequestPolicy policy,
    })?
  >
  resolvePrimaryCandidate({
    required String platform,
    required String postId,
    required MediaItem item,
  }) async {
    if (item.type == 'video') return null;
    final formatPref =
        formatPrefForTesting ?? (await AppSettings.load()).imageFormat;
    final stubPost = ParsedPost(
      platform: platform,
      id: postId,
      url: '',
      author: PostAuthor(),
      items: [item],
    );
    final planned = planFiles(
      stubPost,
      const [0],
      (_, _, ext) => 'preview.$ext',
      formatPref: formatPref,
    );
    if (planned.isEmpty || planned.first.urls.isEmpty) return null;
    final candidateUrl = planned.first.urls.first;
    final site = SiteRegistry.current.byId(platform);
    if (site == null) return null;
    final policy = MediaRequestPolicy(site);
    final declarations = policy.resourcesFor(item);
    final resource = resourceForCandidate(policy, declarations, candidateUrl);
    return (candidateUrl: candidateUrl, resource: resource, policy: policy);
  }

  /// Checks if [candidateUrl] for `(platform, postId, itemIndex)` is in cache,
  /// unexpired, intact, and decodable as an image.
  Future<PreviewHdEntry?> lookupValidated({
    required String platform,
    required String postId,
    required int itemIndex,
    required String candidateUrl,
  }) async {
    final result = await lookupWithDiagnostics(
      platform: platform,
      postId: postId,
      itemIndex: itemIndex,
      candidateUrl: candidateUrl,
    );
    return result.entry;
  }

  /// Like [lookupValidated], but also returns the exact miss reason and key
  /// field summaries for `[V16DL] preview_reuse_miss` diagnostics.
  Future<PreviewHdLookupResult> lookupWithDiagnostics({
    required String platform,
    required String postId,
    required int itemIndex,
    required String candidateUrl,
  }) => _disk.lookup(
    platform: platform,
    postId: postId,
    itemIndex: itemIndex,
    candidateUrl: candidateUrl,
  );

  /// Verify a rejected payload even on a fingerprint hit. Repeated error
  /// builds for the same entry must not rehash it or race an immediate retry.
  final _decodeFailures = Expando<Future<void>>();
  Future<void> discardUndecodable(PreviewHdEntry entry) =>
      _decodeFailures[entry] ??= _disk.discardUndecodable(entry);

  /// Stores an immutable image generation and atomically publishes its manifest.
  Future<PreviewHdEntry?> store({
    required String key,
    required Uint8List bytes,
    String? platform,
    String? postId,
    int? itemIndex,
    String? candidateUrl,
  }) => _disk.store(
    key: key,
    bytes: bytes,
    platform: platform,
    postId: postId,
    itemIndex: itemIndex,
    candidateUrl: candidateUrl,
  );

  /// Test hook invoked whenever [loadHdImage] completes.
  @visibleForTesting
  void Function(PreviewHdLoadResult)? onLoadCompleteForTesting;

  /// Loads the HD image for [item] (from cache or network) using the exact
  /// same candidate selection, headers, and cookie-domain rules as
  /// [DownloadManager].
  Future<PreviewHdLoadResult> loadHdImage({
    required String platform,
    required String postId,
    required int itemIndex,
    required MediaItem item,
    PreviewHdCancelToken? cancelToken,
    String entry = 'app',
  }) async {
    final result = await _loadHdImageImpl(
      platform: platform,
      postId: postId,
      itemIndex: itemIndex,
      item: item,
      cancelToken: cancelToken,
      entry: entry,
    );
    onLoadCompleteForTesting?.call(result);
    return result;
  }

  Future<PreviewHdLoadResult> _loadHdImageImpl({
    required String platform,
    required String postId,
    required int itemIndex,
    required MediaItem item,
    PreviewHdCancelToken? cancelToken,
    String entry = 'app',
  }) async {
    final sw = Stopwatch()..start();
    if (cancelToken?.isCancelled == true) {
      return const PreviewHdLoadResult(cancelled: true);
    }
    final resolved = await resolvePrimaryCandidate(
      platform: platform,
      postId: postId,
      item: item,
    );
    if (resolved == null) {
      return const PreviewHdLoadResult(failed: true);
    }
    final identity = _HdIdentity.of(platform, resolved.candidateUrl);
    final key = identity.key(platform, postId, itemIndex);
    _urlHistory.observe(platform, postId, itemIndex, resolved.candidateUrl, shortHash(key));
    final logIdentity = 'key=${shortHash(key)} ${identity.logFields}';

    if (cancelToken?.isCancelled == true) {
      _logLoad(logIdentity, entry, 'network', 0, sw.elapsedMilliseconds, 'cancelled');
      return const PreviewHdLoadResult(cancelled: true);
    }

    final lookupStart = sw.elapsedMilliseconds;
    final cached = await lookupValidated(
      platform: platform,
      postId: postId,
      itemIndex: itemIndex,
      candidateUrl: resolved.candidateUrl,
    );
    if (cached != null) {
      final elapsed = sw.elapsedMilliseconds;
      _logLoad(
        logIdentity, entry, 'cache', cached.bytes, elapsed, 'ok',
        lookupMs: elapsed - lookupStart,
      );
      return PreviewHdLoadResult(entry: cached);
    }

    final existing = _inFlight[key];
    if (existing != null) {
      return existing;
    }

    final future = _fetchAndCache(
      key: key,
      logIdentity: logIdentity,
      entry: entry,
      platform: platform,
      postId: postId,
      itemIndex: itemIndex,
      resolved: resolved,
      sw: sw,
      cancelToken: cancelToken,
    );
    _inFlight[key] = future;
    try {
      return await future;
    } finally {
      if (identical(_inFlight[key], future)) {
        _inFlight.remove(key);
      }
    }
  }

  Future<PreviewHdLoadResult> _fetchAndCache({
    required String key,
    required String logIdentity,
    required String entry,
    required String platform,
    required String postId,
    required int itemIndex,
    required ({
      String candidateUrl,
      MediaRequestResource resource,
      MediaRequestPolicy policy,
    }) resolved,
    required Stopwatch sw,
    PreviewHdCancelToken? cancelToken,
  }) async {
    final client = httpClientForTesting?.call() ?? http.Client();
    var closed = false;
    void closeClient() {
      if (!closed) {
        closed = true;
        client.close();
      }
    }

    cancelToken?.addListener(closeClient);
    try {
      final authorized = await resolved.policy.authorize(resolved.resource);
      if (cancelToken?.isCancelled == true) {
        _logLoad(logIdentity, entry, 'network', 0, sw.elapsedMilliseconds, 'cancelled');
        return const PreviewHdLoadResult(cancelled: true);
      }

      final headers = unifiedTransferHeaders(authorized.headers);
      if (authorized.cookie != null && authorized.cookie!.isNotEmpty) {
        headers['Cookie'] = authorized.cookie!;
      }

      final req = http.Request('GET', authorized.uri)..headers.addAll(headers);
      final resp = await client.send(req);
      if (cancelToken?.isCancelled == true) {
        _logLoad(logIdentity, entry, 'network', 0, sw.elapsedMilliseconds, 'cancelled');
        return const PreviewHdLoadResult(cancelled: true);
      }
      if (resp.statusCode < 200 || resp.statusCode >= 300) {
        _logLoad(logIdentity, entry, 'network', 0, sw.elapsedMilliseconds, 'failed');
        return const PreviewHdLoadResult(failed: true);
      }

      final builder = BytesBuilder(copy: false);
      await for (final chunk in resp.stream) {
        if (cancelToken?.isCancelled == true) {
          _logLoad(
            logIdentity,
            entry,
            'network',
            builder.length,
            sw.elapsedMilliseconds,
            'cancelled',
          );
          return const PreviewHdLoadResult(cancelled: true);
        }
        builder.add(chunk);
      }
      final bytes = builder.takeBytes();
      final stored = await store(
        key: key,
        bytes: bytes,
        platform: platform,
        postId: postId,
        itemIndex: itemIndex,
        candidateUrl: resolved.candidateUrl,
      );
      if (stored == null) {
        _logLoad(logIdentity, entry, 'network', bytes.length, sw.elapsedMilliseconds, 'failed');
        return const PreviewHdLoadResult(failed: true);
      }
      _logLoad(logIdentity, entry, 'network', stored.bytes, sw.elapsedMilliseconds, 'ok');
      return PreviewHdLoadResult(entry: stored);
    } catch (_) {
      final result =
          cancelToken?.isCancelled == true ? 'cancelled' : 'failed';
      _logLoad(logIdentity, entry, 'network', 0, sw.elapsedMilliseconds, result);
      return PreviewHdLoadResult(
        cancelled: cancelToken?.isCancelled == true,
        failed: cancelToken?.isCancelled != true,
      );
    } finally {
      closeClient();
    }
  }

  void _logLoad(
    String logIdentity,
    String entry,
    String source,
    int bytes,
    int ms,
    String result, {
    int? lookupMs,
  }) {
    final timing = lookupMs == null
        ? ''
        : ' resolve_ms=${ms - lookupMs} lookup_ms=$lookupMs';
    unawaited(
      DevLog.write(
        'PREVIEW',
        'hd_load $logIdentity entry=$entry source=$source bytes=$bytes ms=$ms result=$result$timing',
      ),
    );
  }

  @visibleForTesting
  void resetForTesting() {
    _inFlight.clear();
    _urlHistory._recent.clear();
    _disk.reset();
    maxBytesForTesting = defaultMaxBytes;
    maxAgeForTesting = defaultMaxAge;
    tempMaxAgeForTesting = defaultTempMaxAge;
    clockForTesting = DateTime.now;
    cacheDirForTesting = null;
    httpClientForTesting = null;
    formatPrefForTesting = null;
    onDiskStageForTesting = null;
  }
}
