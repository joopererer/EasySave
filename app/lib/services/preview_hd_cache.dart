import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

import '../core/dev_log.dart';
import '../core/media_request.dart';
import '../core/models.dart';
import 'download_manager.dart';
import 'image_format_preference.dart';
import 'image_dimensions.dart';
import 'media_content_type.dart';
import 'media_request_policy.dart';
import 'settings.dart';
import 'site_registry.dart';
import 'transfer_headers.dart';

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

class _IndexRecord {
  _IndexRecord({
    required this.key,
    required this.filename,
    required this.bytes,
    required this.createdAtMs,
    required this.lastAccessMs,
    this.width,
    this.height,
  });

  final String key;
  final String filename;
  final int bytes;
  final int createdAtMs;
  int lastAccessMs;
  final int? width;
  final int? height;

  Map<String, Object?> toJson() => {
        'key': key,
        'filename': filename,
        'bytes': bytes,
        'createdAtMs': createdAtMs,
        'lastAccessMs': lastAccessMs,
        if (width != null) 'width': width,
        if (height != null) 'height': height,
      };

  static _IndexRecord? fromJson(Map<String, Object?> json) {
    final key = json['key'] as String?;
    final filename = json['filename'] as String?;
    final bytes = (json['bytes'] as num?)?.toInt();
    final createdAtMs = (json['createdAtMs'] as num?)?.toInt();
    final lastAccessMs = (json['lastAccessMs'] as num?)?.toInt();
    if (key == null || filename == null || bytes == null || createdAtMs == null || lastAccessMs == null) {
      return null;
    }
    return _IndexRecord(
      key: key,
      filename: filename,
      bytes: bytes,
      createdAtMs: createdAtMs,
      lastAccessMs: lastAccessMs,
      width: (json['width'] as num?)?.toInt(),
      height: (json['height'] as num?)?.toInt(),
    );
  }
}

/// Disk-backed LRU + TTL cache for high-definition preview images (`cache/preview_hd/`).
///
/// Keyed by `(platform, postId, itemIndex, candidateUrl)` so the preview viewer
/// fetches the exact same candidate URL (with the same headers and cookie-domain
/// rules) that [DownloadManager] would select, and [DownloadManager] can import
/// directly from cache when the candidate matches.
class PreviewHdCache {
  PreviewHdCache();

  static final PreviewHdCache instance = PreviewHdCache();

  static const int defaultMaxBytes = 300 * 1024 * 1024;
  static const Duration defaultMaxAge = Duration(hours: 24);

  @visibleForTesting
  int maxBytesForTesting = defaultMaxBytes;

  @visibleForTesting
  Duration maxAgeForTesting = defaultMaxAge;

  @visibleForTesting
  DateTime Function() clockForTesting = DateTime.now;

  @visibleForTesting
  Future<Directory> Function()? cacheDirForTesting;

  @visibleForTesting
  http.Client Function()? httpClientForTesting;

  @visibleForTesting
  ImageFormatPreference? formatPrefForTesting;

  final Map<String, Future<PreviewHdLoadResult>> _inFlight = {};

  static String buildKey({
    required String platform,
    required String postId,
    required int itemIndex,
    required String candidateUrl,
  }) {
    return sha256
        .convert(utf8.encode('$platform|$postId|$itemIndex|$candidateUrl'))
        .toString();
  }

  static String shortHash(String key) =>
      key.length <= 8 ? key : key.substring(0, 8);

  /// Selects the exact primary candidate URL that [DownloadManager.planFiles]
  /// would pick for [item] under the current [ImageFormatPreference].
  Future<({String candidateUrl, MediaRequestResource resource, MediaRequestPolicy policy})?>
      resolvePrimaryCandidate({
    required String platform,
    required String postId,
    required MediaItem item,
  }) async {
    if (item.type == 'video') return null;
    final formatPref = formatPrefForTesting ?? (await AppSettings.load()).imageFormat;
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

  Future<Directory> _dir() async {
    final base = await (cacheDirForTesting?.call() ?? getTemporaryDirectory());
    final dir = Directory('${base.path}${Platform.pathSeparator}preview_hd');
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    return dir;
  }

  Future<Map<String, _IndexRecord>> _loadIndex(Directory dir) async {
    final indexFile = File('${dir.path}${Platform.pathSeparator}index.json');
    if (!await indexFile.exists()) return {};
    try {
      final raw = await indexFile.readAsString();
      final decoded = jsonDecode(raw);
      if (decoded is! List) return {};
      final map = <String, _IndexRecord>{};
      for (final item in decoded) {
        if (item is Map) {
          final rec = _IndexRecord.fromJson(item.cast<String, Object?>());
          if (rec != null) map[rec.key] = rec;
        }
      }
      return map;
    } catch (_) {
      return {};
    }
  }

  Future<void> _saveIndex(Directory dir, Map<String, _IndexRecord> index) async {
    final indexFile = File('${dir.path}${Platform.pathSeparator}index.json');
    final tmp = File('${dir.path}${Platform.pathSeparator}index.json.tmp');
    final encoded = jsonEncode([for (final r in index.values) r.toJson()]);
    await tmp.writeAsString(encoded, flush: true);
    if (await indexFile.exists()) {
      await indexFile.delete();
    }
    await tmp.rename(indexFile.path);
  }

  /// Checks if [candidateUrl] for `(platform, postId, itemIndex)` is in cache,
  /// unexpired, intact, and decodable as an image.
  Future<PreviewHdEntry?> lookupValidated({
    required String platform,
    required String postId,
    required int itemIndex,
    required String candidateUrl,
  }) async {
    final key = buildKey(
      platform: platform,
      postId: postId,
      itemIndex: itemIndex,
      candidateUrl: candidateUrl,
    );
    try {
      final dir = await _dir();
      final index = await _loadIndex(dir);
      final rec = index[key];
      if (rec == null) return null;

      final nowMs = clockForTesting().millisecondsSinceEpoch;
      if (nowMs - rec.createdAtMs >= maxAgeForTesting.inMilliseconds) {
        await _deleteEntry(dir, index, key);
        await _saveIndex(dir, index);
        return null;
      }

      final file = File('${dir.path}${Platform.pathSeparator}${rec.filename}');
      if (!await file.exists()) {
        index.remove(key);
        await _saveIndex(dir, index);
        return null;
      }

      final len = await file.length();
      if (len <= 0 || len != rec.bytes) {
        await _deleteEntry(dir, index, key);
        await _saveIndex(dir, index);
        return null;
      }

      // Verify magic header bytes so truncated/HTML responses are never reused.
      final raf = await file.open();
      try {
        final head = await raf.read(32);
        if (detectMediaContentType(head)?.isImage != true) {
          await _deleteEntry(dir, index, key);
          await _saveIndex(dir, index);
          return null;
        }
      } finally {
        await raf.close();
      }

      rec.lastAccessMs = nowMs;
      await _saveIndex(dir, index);
      return PreviewHdEntry(
        key: key,
        file: file,
        bytes: rec.bytes,
        width: rec.width,
        height: rec.height,
      );
    } catch (_) {
      return null;
    }
  }

  Future<void> _deleteEntry(
    Directory dir,
    Map<String, _IndexRecord> index,
    String key,
  ) async {
    final rec = index.remove(key);
    if (rec == null) return;
    final file = File('${dir.path}${Platform.pathSeparator}${rec.filename}');
    try {
      if (await file.exists()) await file.delete();
    } catch (_) {}
  }

  /// Stores validated image [bytes] in `cache/preview_hd/` and enforces the
  /// 24h TTL and 300MB LRU budget.
  Future<PreviewHdEntry?> store({
    required String key,
    required Uint8List bytes,
  }) async {
    if (bytes.isEmpty || detectMediaContentType(bytes)?.isImage != true) {
      return null;
    }
    final dir = await _dir();
    final filename = '$key.img';
    final target = File('${dir.path}${Platform.pathSeparator}$filename');
    final tmp = File('${dir.path}${Platform.pathSeparator}$filename.tmp');
    await tmp.writeAsBytes(bytes, flush: true);
    if (await target.exists()) {
      await target.delete();
    }
    await tmp.rename(target.path);

    final size = await readImageSize(target.path);
    final nowMs = clockForTesting().millisecondsSinceEpoch;
    final index = await _loadIndex(dir);
    index[key] = _IndexRecord(
      key: key,
      filename: filename,
      bytes: bytes.length,
      createdAtMs: nowMs,
      lastAccessMs: nowMs,
      width: size?.width,
      height: size?.height,
    );

    // 1. Evict expired entries.
    final expiredKeys = [
      for (final entry in index.entries)
        if (nowMs - entry.value.createdAtMs >= maxAgeForTesting.inMilliseconds)
          entry.key,
    ];
    for (final k in expiredKeys) {
      await _deleteEntry(dir, index, k);
    }

    // 2. Evict least-recently-used entries until total <= maxBytes.
    var totalBytes = index.values.fold<int>(0, (sum, r) => sum + r.bytes);
    if (totalBytes > maxBytesForTesting) {
      final evictOrder = index.values
          .where((r) => r.key != key)
          .toList()
        ..sort((a, b) => a.lastAccessMs.compareTo(b.lastAccessMs));
      for (final victim in evictOrder) {
        if (totalBytes <= maxBytesForTesting) break;
        totalBytes -= victim.bytes;
        await _deleteEntry(dir, index, victim.key);
      }
    }

    await _saveIndex(dir, index);
    return PreviewHdEntry(
      key: key,
      file: target,
      bytes: bytes.length,
      width: size?.width,
      height: size?.height,
    );
  }

  /// Loads the HD image for [item] (from cache or network) using the exact
  /// same candidate selection, headers, and cookie-domain rules as
  /// [DownloadManager].
  Future<PreviewHdLoadResult> loadHdImage({
    required String platform,
    required String postId,
    required int itemIndex,
    required MediaItem item,
    PreviewHdCancelToken? cancelToken,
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
    final key = buildKey(
      platform: platform,
      postId: postId,
      itemIndex: itemIndex,
      candidateUrl: resolved.candidateUrl,
    );
    final shortKey = shortHash(key);

    if (cancelToken?.isCancelled == true) {
      _logLoad(shortKey, 'network', 0, sw.elapsedMilliseconds, 'cancelled');
      return const PreviewHdLoadResult(cancelled: true);
    }

    final cached = await lookupValidated(
      platform: platform,
      postId: postId,
      itemIndex: itemIndex,
      candidateUrl: resolved.candidateUrl,
    );
    if (cached != null) {
      _logLoad(shortKey, 'cache', cached.bytes, sw.elapsedMilliseconds, 'ok');
      return PreviewHdLoadResult(entry: cached);
    }

    final existing = _inFlight[key];
    if (existing != null) {
      return existing;
    }

    final future = _fetchAndCache(
      key: key,
      shortKey: shortKey,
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
    required String shortKey,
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
        _logLoad(shortKey, 'network', 0, sw.elapsedMilliseconds, 'cancelled');
        return const PreviewHdLoadResult(cancelled: true);
      }

      final headers = unifiedTransferHeaders(authorized.headers);
      if (authorized.cookie != null && authorized.cookie!.isNotEmpty) {
        headers['Cookie'] = authorized.cookie!;
      }

      final req = http.Request('GET', authorized.uri)..headers.addAll(headers);
      final resp = await client.send(req);
      if (cancelToken?.isCancelled == true) {
        _logLoad(shortKey, 'network', 0, sw.elapsedMilliseconds, 'cancelled');
        return const PreviewHdLoadResult(cancelled: true);
      }
      if (resp.statusCode < 200 || resp.statusCode >= 300) {
        _logLoad(shortKey, 'network', 0, sw.elapsedMilliseconds, 'failed');
        return const PreviewHdLoadResult(failed: true);
      }

      final builder = BytesBuilder(copy: false);
      await for (final chunk in resp.stream) {
        if (cancelToken?.isCancelled == true) {
          _logLoad(
            shortKey,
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
      final stored = await store(key: key, bytes: bytes);
      if (stored == null) {
        _logLoad(shortKey, 'network', bytes.length, sw.elapsedMilliseconds, 'failed');
        return const PreviewHdLoadResult(failed: true);
      }
      _logLoad(shortKey, 'network', stored.bytes, sw.elapsedMilliseconds, 'ok');
      return PreviewHdLoadResult(entry: stored);
    } catch (_) {
      final result =
          cancelToken?.isCancelled == true ? 'cancelled' : 'failed';
      _logLoad(shortKey, 'network', 0, sw.elapsedMilliseconds, result);
      return PreviewHdLoadResult(
        cancelled: cancelToken?.isCancelled == true,
        failed: cancelToken?.isCancelled != true,
      );
    } finally {
      closeClient();
    }
  }

  void _logLoad(String shortKey, String source, int bytes, int ms, String result) {
    unawaited(
      DevLog.write(
        'PREVIEW',
        'hd_load key=$shortKey source=$source bytes=$bytes ms=$ms result=$result',
      ),
    );
  }

  @visibleForTesting
  void resetForTesting() {
    _inFlight.clear();
    maxBytesForTesting = defaultMaxBytes;
    maxAgeForTesting = defaultMaxAge;
    clockForTesting = DateTime.now;
    cacheDirForTesting = null;
    httpClientForTesting = null;
    formatPrefForTesting = null;
  }
}
