import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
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

class _EntryMeta {
  _EntryMeta({
    required this.key,
    required this.bytes,
    required this.createdAtMs,
    required this.lastAccessMs,
    this.width,
    this.height,
    this.platform,
    this.postId,
    this.itemIndex,
    this.candidateHash,
  });

  final String key;
  final int bytes;
  final int createdAtMs;
  int lastAccessMs;
  final int? width;
  final int? height;
  final String? platform;
  final String? postId;
  final int? itemIndex;
  final String? candidateHash;

  Map<String, Object?> toJson() => {
        'key': key,
        'bytes': bytes,
        'createdAtMs': createdAtMs,
        'lastAccessMs': lastAccessMs,
        if (width != null) 'width': width,
        if (height != null) 'height': height,
        if (platform != null) 'platform': platform,
        if (postId != null) 'postId': postId,
        if (itemIndex != null) 'itemIndex': itemIndex,
        if (candidateHash != null) 'candidateHash': candidateHash,
      };

  static _EntryMeta? fromJson(Map<String, Object?> json) {
    final key = json['key'] as String?;
    final bytes = (json['bytes'] as num?)?.toInt();
    final createdAtMs = (json['createdAtMs'] as num?)?.toInt();
    final lastAccessMs = (json['lastAccessMs'] as num?)?.toInt();
    if (key == null || bytes == null || createdAtMs == null || lastAccessMs == null) {
      return null;
    }
    return _EntryMeta(
      key: key,
      bytes: bytes,
      createdAtMs: createdAtMs,
      lastAccessMs: lastAccessMs,
      width: (json['width'] as num?)?.toInt(),
      height: (json['height'] as num?)?.toInt(),
      platform: json['platform'] as String?,
      postId: json['postId'] as String?,
      itemIndex: (json['itemIndex'] as num?)?.toInt(),
      candidateHash: json['candidateHash'] as String?,
    );
  }
}

/// Lock-free, per-entry disk LRU + TTL cache for high-definition preview
/// images (`cache/preview_hd/`).
///
/// Each entry has its own `<key>.bin` data file and `<key>.json` metadata file,
/// written via unique per-isolate temporary files and atomic rename. No shared
/// `index.json` is used, so the main UI isolate and background `HostService`
/// isolate (which run in the same OS process) can read and write concurrently
/// without index corruption or lost updates.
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

  final Map<String, Future<PreviewHdLoadResult>> _inFlight = {};
  final Random _rand = Random();
  int _tmpSeq = 0;
  bool _startupCleanupDone = false;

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

  static String shortUrlHash(String url) =>
      shortHash(sha256.convert(utf8.encode(url)).toString());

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
    if (!_startupCleanupDone) {
      _startupCleanupDone = true;
      await _cleanupLegacyAndStaleTemp(dir);
    }
    return dir;
  }

  File _binFile(Directory dir, String key) =>
      File('${dir.path}${Platform.pathSeparator}$key.bin');

  File _metaFile(Directory dir, String key) =>
      File('${dir.path}${Platform.pathSeparator}$key.json');

  File _uniqueTempFile(Directory dir, String prefix) {
    final isoId = identityHashCode(Isolate.current);
    final seq = _tmpSeq++;
    final r = _rand.nextInt(1 << 24);
    return File(
      '${dir.path}${Platform.pathSeparator}$prefix.tmp.$pid.$isoId.$seq.$r',
    );
  }

  Future<void> _atomicRename(File tmp, File target) async {
    try {
      await tmp.rename(target.path);
    } on FileSystemException {
      // On Windows, renaming over an existing file concurrently can throw
      // ERROR_ACCESS_DENIED (errno 5). Retry after delete, or keep existing
      // target if another writer already landed it.
      try {
        if (await target.exists()) await target.delete();
        await tmp.rename(target.path);
      } catch (_) {
        if (!await target.exists()) rethrow;
      }
    }
  }

  Future<void> _atomicWriteBytes(File target, Uint8List bytes) async {
    final tmp = _uniqueTempFile(target.parent, target.uri.pathSegments.last);
    try {
      await tmp.writeAsBytes(bytes, flush: true);
      await _atomicRename(tmp, target);
    } finally {
      try {
        if (await tmp.exists()) await tmp.delete();
      } catch (_) {}
    }
  }

  Future<void> _atomicWriteMeta(File target, _EntryMeta meta) async {
    final tmp = _uniqueTempFile(target.parent, target.uri.pathSegments.last);
    try {
      await tmp.writeAsString(jsonEncode(meta.toJson()), flush: true);
      await _atomicRename(tmp, target);
    } finally {
      try {
        if (await tmp.exists()) await tmp.delete();
      } catch (_) {}
    }
  }

  Future<_EntryMeta?> _readMeta(File file) async {
    try {
      if (!await file.exists()) return null;
      final raw = await file.readAsString();
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return null;
      return _EntryMeta.fromJson(decoded.cast<String, Object?>());
    } catch (_) {
      return null;
    }
  }

  Future<void> _deleteEntryFiles(Directory dir, String key) async {
    for (final f in [_metaFile(dir, key), _binFile(dir, key)]) {
      try {
        if (await f.exists()) await f.delete();
      } catch (_) {}
    }
  }

  Future<void> _cleanupLegacyAndStaleTemp(Directory dir) async {
    try {
      final nowMs = clockForTesting().millisecondsSinceEpoch;
      final cutoffMs = nowMs - tempMaxAgeForTesting.inMilliseconds;
      await for (final entity in dir.list(followLinks: false)) {
        if (entity is! File) continue;
        final name = entity.uri.pathSegments.last;
        // Remove legacy shared index.json / index.json.tmp / .img files.
        if (name == 'index.json' ||
            name.startsWith('index.json.') ||
            name.endsWith('.img')) {
          try {
            await entity.delete();
          } catch (_) {}
          continue;
        }
        // Remove stale temp files left by crashed writers.
        if (name.contains('.tmp.')) {
          try {
            final stat = await entity.stat();
            if (stat.modified.millisecondsSinceEpoch <= cutoffMs) {
              await entity.delete();
            }
          } catch (_) {}
        }
      }
    } catch (_) {}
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
  }) async {
    final candHash = shortUrlHash(candidateUrl);
    final saveFields =
        'platform=$platform postId=$postId itemIndex=$itemIndex cand=$candHash';
    final key = buildKey(
      platform: platform,
      postId: postId,
      itemIndex: itemIndex,
      candidateUrl: candidateUrl,
    );
    try {
      final dir = await _dir();
      final metaFile = _metaFile(dir, key);
      final binFile = _binFile(dir, key);

      final rec = await _readMeta(metaFile);
      if (rec == null) {
        // If a partial/orphan .bin or corrupt .json exists, clean it up.
        await _deleteEntryFiles(dir, key);
        return await _diagnoseMissingEntry(
          dir: dir,
          platform: platform,
          postId: postId,
          itemIndex: itemIndex,
          saveFields: saveFields,
        );
      }

      final previewFields =
          'platform=${rec.platform ?? '-'} postId=${rec.postId ?? '-'} itemIndex=${rec.itemIndex ?? -1} cand=${rec.candidateHash ?? '-'}';

      final nowMs = clockForTesting().millisecondsSinceEpoch;
      if (nowMs - rec.createdAtMs >= maxAgeForTesting.inMilliseconds) {
        await _deleteEntryFiles(dir, key);
        return PreviewHdLookupResult(
          missReason: 'expired',
          previewFields: previewFields,
          saveFields: saveFields,
        );
      }

      if (!await binFile.exists()) {
        await _deleteEntryFiles(dir, key);
        return PreviewHdLookupResult(
          missReason: 'size_mismatch',
          previewFields: previewFields,
          saveFields: saveFields,
        );
      }

      final len = await binFile.length();
      if (len <= 0 || len != rec.bytes) {
        await _deleteEntryFiles(dir, key);
        return PreviewHdLookupResult(
          missReason: 'size_mismatch',
          previewFields: previewFields,
          saveFields: saveFields,
        );
      }

      // Verify magic header bytes so truncated/HTML responses are never reused.
      final raf = await binFile.open();
      try {
        final head = await raf.read(32);
        if (detectMediaContentType(head)?.isImage != true) {
          await _deleteEntryFiles(dir, key);
          return PreviewHdLookupResult(
            missReason: 'validate_failed',
            previewFields: previewFields,
            saveFields: saveFields,
          );
        }
      } finally {
        await raf.close();
      }

      // Re-check existence in case concurrent eviction removed it mid-read.
      if (!await metaFile.exists() || !await binFile.exists()) {
        return PreviewHdLookupResult(
          missReason: 'no_entry',
          previewFields: previewFields,
          saveFields: saveFields,
        );
      }

      rec.lastAccessMs = nowMs;
      try {
        await _atomicWriteMeta(metaFile, rec);
      } catch (_) {}

      return PreviewHdLookupResult(
        entry: PreviewHdEntry(
          key: key,
          file: binFile,
          bytes: rec.bytes,
          width: rec.width,
          height: rec.height,
        ),
        previewFields: previewFields,
        saveFields: saveFields,
      );
    } catch (_) {
      return PreviewHdLookupResult(
        missReason: 'lookup_error',
        previewFields: '-',
        saveFields: saveFields,
      );
    }
  }

  Future<PreviewHdLookupResult> _diagnoseMissingEntry({
    required Directory dir,
    required String platform,
    required String postId,
    required int itemIndex,
    required String saveFields,
  }) async {
    _EntryMeta? sameIdentity;
    try {
      await for (final entity in dir.list(followLinks: false)) {
        if (entity is! File) continue;
        final name = entity.uri.pathSegments.last;
        if (!name.endsWith('.json')) continue;
        final rec = await _readMeta(entity);
        if (rec == null) continue;
        if (rec.platform == platform &&
            rec.postId == postId &&
            rec.itemIndex == itemIndex) {
          sameIdentity = rec;
          break;
        }
      }
    } catch (_) {}

    if (sameIdentity != null) {
      return PreviewHdLookupResult(
        missReason: 'candidate_mismatch',
        previewFields:
            'platform=${sameIdentity.platform ?? '-'} postId=${sameIdentity.postId ?? '-'} itemIndex=${sameIdentity.itemIndex ?? -1} cand=${sameIdentity.candidateHash ?? '-'}',
        saveFields: saveFields,
      );
    }
    return PreviewHdLookupResult(
      missReason: 'no_entry',
      previewFields: '-',
      saveFields: saveFields,
    );
  }

  /// Stores validated image [bytes] in `cache/preview_hd/` as `<key>.bin` and
  /// `<key>.json`, then enforces the 24h TTL and 300MB LRU budget.
  Future<PreviewHdEntry?> store({
    required String key,
    required Uint8List bytes,
    String? platform,
    String? postId,
    int? itemIndex,
    String? candidateUrl,
  }) async {
    if (bytes.isEmpty || detectMediaContentType(bytes)?.isImage != true) {
      return null;
    }
    final dir = await _dir();
    final binFile = _binFile(dir, key);
    final metaFile = _metaFile(dir, key);

    // Write data file first, then metadata file, both via unique temp + rename.
    await _atomicWriteBytes(binFile, bytes);
    final size = await readImageSize(binFile.path);
    final nowMs = clockForTesting().millisecondsSinceEpoch;
    final meta = _EntryMeta(
      key: key,
      bytes: bytes.length,
      createdAtMs: nowMs,
      lastAccessMs: nowMs,
      width: size?.width,
      height: size?.height,
      platform: platform,
      postId: postId,
      itemIndex: itemIndex,
      candidateHash: candidateUrl == null ? null : shortUrlHash(candidateUrl),
    );
    await _atomicWriteMeta(metaFile, meta);

    await _evictExpiredAndLru(dir, keepKey: key, nowMs: nowMs);
    return PreviewHdEntry(
      key: key,
      file: binFile,
      bytes: bytes.length,
      width: size?.width,
      height: size?.height,
    );
  }

  Future<void> _evictExpiredAndLru(
    Directory dir, {
    required String keepKey,
    required int nowMs,
  }) async {
    final active = <_EntryMeta>[];
    final staleTempCutoffMs = nowMs - tempMaxAgeForTesting.inMilliseconds;
    try {
      await for (final entity in dir.list(followLinks: false)) {
        if (entity is! File) continue;
        final name = entity.uri.pathSegments.last;
        if (name.contains('.tmp.')) {
          try {
            final stat = await entity.stat();
            if (stat.modified.millisecondsSinceEpoch <= staleTempCutoffMs) {
              await entity.delete();
            }
          } catch (_) {}
          continue;
        }
        if (!name.endsWith('.json')) continue;
        final rec = await _readMeta(entity);
        if (rec == null) {
          try {
            await entity.delete();
          } catch (_) {}
          continue;
        }
        if (nowMs - rec.createdAtMs >= maxAgeForTesting.inMilliseconds) {
          await _deleteEntryFiles(dir, rec.key);
          continue;
        }
        final bin = _binFile(dir, rec.key);
        if (!await bin.exists()) {
          await _deleteEntryFiles(dir, rec.key);
          continue;
        }
        active.add(rec);
      }
    } catch (_) {
      return;
    }

    var totalBytes = active.fold<int>(0, (sum, r) => sum + r.bytes);
    if (totalBytes > maxBytesForTesting) {
      final evictOrder = active.where((r) => r.key != keepKey).toList()
        ..sort((a, b) => a.lastAccessMs.compareTo(b.lastAccessMs));
      for (final victim in evictOrder) {
        if (totalBytes <= maxBytesForTesting) break;
        totalBytes -= victim.bytes;
        await _deleteEntryFiles(dir, victim.key);
      }
    }
  }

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
    final key = buildKey(
      platform: platform,
      postId: postId,
      itemIndex: itemIndex,
      candidateUrl: resolved.candidateUrl,
    );
    final shortKey = shortHash(key);

    if (cancelToken?.isCancelled == true) {
      _logLoad(shortKey, entry, 'network', 0, sw.elapsedMilliseconds, 'cancelled');
      return const PreviewHdLoadResult(cancelled: true);
    }

    final cached = await lookupValidated(
      platform: platform,
      postId: postId,
      itemIndex: itemIndex,
      candidateUrl: resolved.candidateUrl,
    );
    if (cached != null) {
      _logLoad(shortKey, entry, 'cache', cached.bytes, sw.elapsedMilliseconds, 'ok');
      return PreviewHdLoadResult(entry: cached);
    }

    final existing = _inFlight[key];
    if (existing != null) {
      return existing;
    }

    final future = _fetchAndCache(
      key: key,
      shortKey: shortKey,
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
    required String shortKey,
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
        _logLoad(shortKey, entry, 'network', 0, sw.elapsedMilliseconds, 'cancelled');
        return const PreviewHdLoadResult(cancelled: true);
      }

      final headers = unifiedTransferHeaders(authorized.headers);
      if (authorized.cookie != null && authorized.cookie!.isNotEmpty) {
        headers['Cookie'] = authorized.cookie!;
      }

      final req = http.Request('GET', authorized.uri)..headers.addAll(headers);
      final resp = await client.send(req);
      if (cancelToken?.isCancelled == true) {
        _logLoad(shortKey, entry, 'network', 0, sw.elapsedMilliseconds, 'cancelled');
        return const PreviewHdLoadResult(cancelled: true);
      }
      if (resp.statusCode < 200 || resp.statusCode >= 300) {
        _logLoad(shortKey, entry, 'network', 0, sw.elapsedMilliseconds, 'failed');
        return const PreviewHdLoadResult(failed: true);
      }

      final builder = BytesBuilder(copy: false);
      await for (final chunk in resp.stream) {
        if (cancelToken?.isCancelled == true) {
          _logLoad(
            shortKey,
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
        _logLoad(shortKey, entry, 'network', bytes.length, sw.elapsedMilliseconds, 'failed');
        return const PreviewHdLoadResult(failed: true);
      }
      _logLoad(shortKey, entry, 'network', stored.bytes, sw.elapsedMilliseconds, 'ok');
      return PreviewHdLoadResult(entry: stored);
    } catch (_) {
      final result =
          cancelToken?.isCancelled == true ? 'cancelled' : 'failed';
      _logLoad(shortKey, entry, 'network', 0, sw.elapsedMilliseconds, result);
      return PreviewHdLoadResult(
        cancelled: cancelToken?.isCancelled == true,
        failed: cancelToken?.isCancelled != true,
      );
    } finally {
      closeClient();
    }
  }

  void _logLoad(
    String shortKey,
    String entry,
    String source,
    int bytes,
    int ms,
    String result,
  ) {
    unawaited(
      DevLog.write(
        'PREVIEW',
        'hd_load key=$shortKey entry=$entry source=$source bytes=$bytes ms=$ms result=$result',
      ),
    );
  }

  @visibleForTesting
  void resetForTesting() {
    _inFlight.clear();
    _startupCleanupDone = false;
    maxBytesForTesting = defaultMaxBytes;
    maxAgeForTesting = defaultMaxAge;
    tempMaxAgeForTesting = defaultTempMaxAge;
    clockForTesting = DateTime.now;
    cacheDirForTesting = null;
    httpClientForTesting = null;
    formatPrefForTesting = null;
  }
}
