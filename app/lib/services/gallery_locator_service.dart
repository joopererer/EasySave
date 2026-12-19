import 'verified_media.dart';
// Gallery locator service: scans EasySave album using photo_manager,
// builds in-memory filename/postId index once per session, and locates
// saved files for history records without repeated disk queries.

import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:photo_manager/photo_manager.dart';

import '../core/dev_log.dart';
import '../core/models.dart';
import '../metadata/metadata_service.dart';
import '../metadata/url_normalizer.dart';
import 'history_db.dart';
import 'media_header_service.dart';
import 'provenance_pair.dart';
import 'settings.dart';

enum ReleasePresence { present, absent, unknown }

class GalleryLocatorService extends ChangeNotifier {
  final Map<String, DateTime> _unreadableIds = {};
  final Map<String, DateTime> _recentlyPublishedIds = {};
  final Set<String> _diagnosedPrefixes = {};
  final Map<String, String> _lastIsPresentFalseReason = {};
  bool _injectedForTesting = false;
  bool _albumsLoadedFromSettings = false;
  List<String> _effectiveAlbumsCache = const ['EasySave'];

  @visibleForTesting
  Duration unreadableTtl = const Duration(seconds: 120);

  @visibleForTesting
  Duration publishGraceWindow = const Duration(seconds: 15);

  @visibleForTesting
  DateTime Function() clockForTesting = DateTime.now;

  DateTime _now() => clockForTesting();

  void _pruneExpiredPublishGrace(DateTime now) {
    _recentlyPublishedIds.removeWhere(
      (_, ts) => now.difference(ts) >= publishGraceWindow,
    );
  }

  bool _isWithinPublishGrace(String id) {
    final ts = _recentlyPublishedIds[id];
    if (ts == null) return false;
    final now = _now();
    if (now.difference(ts) >= publishGraceWindow) {
      _recentlyPublishedIds.remove(id);
      return false;
    }
    return true;
  }

  bool _isCurrentlyUnreadable(String id) {
    final ts = _unreadableIds[id];
    if (ts == null) return false;
    final now = _now();
    if (now.difference(ts) >= unreadableTtl) {
      _unreadableIds.remove(id);
      _lastIsPresentFalseReason.remove(id);
      return false;
    }
    return true;
  }

  @visibleForTesting
  bool isMarkedUnreadable(String id) => _isCurrentlyUnreadable(id);

  String? lastIsPresentFalseReason(String? id) =>
      id == null ? null : _lastIsPresentFalseReason[id];

  /// Marks [ids] as freshly published to the album: removes any prior
  /// unreadable mark and opens a short grace window so transient thumbnail
  /// decode lag does not immediately re-blacklist them.
  void markPublished(Iterable<String> ids) {
    final now = _now();
    _pruneExpiredPublishGrace(now);
    var changed = false;
    for (final raw in ids) {
      final id = raw.trim();
      if (id.isEmpty) continue;
      if (_unreadableIds.remove(id) != null) changed = true;
      _lastIsPresentFalseReason.remove(id);
      _recentlyPublishedIds[id] = now;
    }
    if (changed) notifyListeners();
  }

  /// Clears unreadable blacklist marks for [ids] without evicting cached assets.
  void clearUnreadableIds(Iterable<String> ids) {
    var changed = false;
    for (final raw in ids) {
      final id = raw.trim();
      if (id.isEmpty) continue;
      if (_unreadableIds.remove(id) != null) changed = true;
      _lastIsPresentFalseReason.remove(id);
    }
    if (changed) notifyListeners();
  }

  void markUnreadable(String id) {
    final clean = id.trim();
    if (clean.isEmpty) return;
    if (_isWithinPublishGrace(clean)) {
      unawaited(
        DevLog.write('HIST', 'mark_unreadable_skipped reason=publish_grace'),
      );
      return;
    }
    _unreadableIds[clean] = _now();
    _evictCachesOnly([clean]);
    notifyListeners();
  }

  static const _allowedPublishRoots = ['pictures', 'movies', 'download', 'dcim'];

  static bool isHiddenPath(String? path) {
    if (path == null || path.trim().isEmpty) return false;
    return path
        .replaceAll('\\', '/')
        .split('/')
        .any((seg) => seg.isNotEmpty && seg.startsWith('.'));
  }

  static String diagnosticDirectory(
    String? path, {
    bool trashed = false,
    bool hidden = false,
  }) {
    if (trashed) return 'system_trash';
    if (hidden || isHiddenPath(path)) return 'hidden';
    if (path == null || path.trim().isEmpty) return 'unknown';
    final parts = path.replaceAll('\\', '/').toLowerCase().split('/')
        .where((part) => part.trim().isNotEmpty).toList();
    for (var i = 1; i < parts.length; i++) {
      if (parts[i] == 'easysave' && _allowedPublishRoots.contains(parts[i - 1])) {
        return 'app_folder';
      }
    }
    return parts.contains('download') ? 'download' : 'other';
  }

  static String topRelDir(String? relativePath) {
    if (relativePath == null || relativePath.trim().isEmpty) return 'unknown';
    final parts = relativePath
        .replaceAll('\\', '/')
        .split('/')
        .where((s) => s.isNotEmpty)
        .toList();
    if (parts.isEmpty) return 'unknown';
    return parts.take(2).join('/');
  }

  static bool isAllowedPublishPath(
    String? relativePath,
    Iterable<String> albumNames,
  ) {
    if (relativePath == null || relativePath.trim().isEmpty) return false;
    if (isHiddenPath(relativePath)) return false;
    final norm = normalizePath(relativePath);
    if (norm.isEmpty) return false;
    final albums = {
      for (final a in albumNames)
        if (a.trim().isNotEmpty) a.trim().toLowerCase(),
      'easysave',
    };
    for (final album in albums) {
      for (final root in _allowedPublishRoots) {
        final prefix = '$root/$album';
        if (norm == prefix || norm.startsWith('$prefix/')) return true;
      }
    }
    return false;
  }

  void _logIsPresentFalse(String id, String reason) {
    _lastIsPresentFalseReason[id] = reason;
    unawaited(DevLog.write('HIST', 'is_present_false reason=$reason'));
  }

  Future<void> _ensureEffectiveAlbumsLoaded() async {
    if (_albumsLoadedFromSettings) return;
    try {
      final settings = await AppSettings.load();
      _effectiveAlbumsCache = settings.effectiveAlbumNames;
      _albumsLoadedFromSettings = true;
    } catch (_) {
      // Unit tests without SharedPreferences mock keep the default ['EasySave'].
    }
  }

  Future<({bool present, String? reason})?> _checkNativeMediaPresent(
    String id,
  ) async {
    await _ensureEffectiveAlbumsLoaded();
    try {
      final raw = await _mediaChannel.invokeMapMethod<String, dynamic>(
        'checkMediaPresent',
        {'id': id, 'albums': _effectiveAlbumsCache},
      );
      if (raw == null) return null;
      return (
        present: raw['present'] == true,
        reason: raw['reason']?.toString(),
      );
    } on MissingPluginException {
      return null;
    } catch (e) {
      return (present: false, reason: 'open_failed:${e.runtimeType}');
    }
  }

  /// Read-only diagnostic: queries MediaStore (including trashed and pending)
  /// for records whose DISPLAY_NAME starts with [prefix] and writes `[HIST] media_dup`
  /// entries to DevLog.
  Future<List<Map<String, dynamic>>> diagnoseMediaDup(
    String prefix, {
    String? rowMediaId,
  }) async {
    final clean = prefix.trim();
    if (clean.isEmpty) return const [];
    try {
      final raw = await _mediaChannel.invokeListMethod<Map<Object?, Object?>>(
        'diagnoseMediaDup',
        {'prefix': clean, 'rowMediaId': rowMediaId},
      );
      if (raw == null) return const [];
      final out = <Map<String, dynamic>>[];
      for (final item in raw) {
        final m = item.map((k, v) => MapEntry(k.toString(), v));
        // A previous native build may still return raw directory segments.
        final dir = m['rel_dir']?.toString();
        if (!const {'system_trash', 'hidden', 'app_folder', 'download', 'other', 'unknown'}.contains(dir)) {
          m['rel_dir'] = diagnosticDirectory(
            dir,
            trashed: m['is_trashed'] == 1,
            hidden: m['is_hidden'] == 1,
          );
        }
        out.add(m);
        unawaited(
          DevLog.write(
            'HIST',
            'media_dup id_hash=${m['id_hash']} '
                'is_row_media_id=${m['is_row_media_id']} '
                'is_trashed=${m['is_trashed']} '
                'is_pending=${m['is_pending']} '
                'owner=${m['owner']} '
                'rel_dir=${m['rel_dir']} '
                'is_hidden=${m['is_hidden']} '
                'size=${m['size']} '
                'date_added_age_s=${m['date_added_age_s']}',
          ),
        );
      }
      return out;
    } catch (_) {
      return const [];
    }
  }

  /// Runs [diagnoseMediaDup] at most once per [prefix] per app session.
  Future<void> diagnoseMediaDupOnce(
    String prefix, {
    String? rowMediaId,
  }) async {
    final clean = prefix.trim();
    if (clean.isEmpty || !_diagnosedPrefixes.add(clean)) return;
    await diagnoseMediaDup(clean, rowMediaId: rowMediaId);
  }

  Future<ReleasePresence> probeReleasePresence(String id) async {
    if (id.trim().isEmpty) return ReleasePresence.unknown;
    await _ensureEffectiveAlbumsLoaded();
    try {
      final state = await _mediaChannel.invokeMethod<String>(
        'probeReleasePresence',
        {'id': id, 'albums': _effectiveAlbumsCache},
      ).timeout(lookupTimeout);
      return switch (state) {
        'present' => ReleasePresence.present,
        'absent' => ReleasePresence.absent,
        _ => ReleasePresence.unknown,
      };
    } catch (_) {
      return ReleasePresence.unknown;
    }
  }

  Future<bool> isPresent(String id) async {
    if (_isCurrentlyUnreadable(id)) {
      final probe = presenceProbeForTesting;
      if (probe != null) {
        try {
          final ok = await probe(id);
          if (ok) {
            _unreadableIds.remove(id);
            _lastIsPresentFalseReason.remove(id);
            return true;
          }
        } catch (e) {
          _logIsPresentFalse(id, 'open_failed:${e.runtimeType}');
          return false;
        }
        _logIsPresentFalse(id, 'unreadable_ids');
        return false;
      }
      final nativeCheck = await _checkNativeMediaPresent(id);
      if (nativeCheck != null) {
        if (nativeCheck.present) {
          _unreadableIds.remove(id);
          _lastIsPresentFalseReason.remove(id);
          unawaited(
            DevLog.write('HIST', 'unreadable_cleared reason=checkMediaPresent'),
          );
          return true;
        }
        _logIsPresentFalse(id, nativeCheck.reason ?? 'unreadable_ids');
        return false;
      }
      _logIsPresentFalse(id, 'unreadable_ids');
      return false;
    }
    // The native index lists what MediaStore returns to this app right now;
    // photo_manager's per-id query is not usable without its permission.
    final native = _nativeIds;
    if (native != null && !hasAccess) {
      final ok = native.contains(id);
      if (!ok) {
        _logIsPresentFalse(id, 'native_index_missing');
      } else {
        _lastIsPresentFalseReason.remove(id);
      }
      return ok;
    }
    final probe = presenceProbeForTesting;
    if (probe != null) {
      try {
        final ok = await probe(id);
        if (!ok) {
          _logIsPresentFalse(id, 'media_exists_false');
        } else {
          _lastIsPresentFalseReason.remove(id);
        }
        return ok;
      } catch (e) {
        _logIsPresentFalse(id, 'open_failed:${e.runtimeType}');
        return false;
      }
    }
    final nativeCheck = await _checkNativeMediaPresent(id);
    if (nativeCheck != null) {
      if (!nativeCheck.present) {
        _logIsPresentFalse(id, nativeCheck.reason ?? 'media_exists_false');
      } else {
        _lastIsPresentFalseReason.remove(id);
      }
      return nativeCheck.present;
    }
    final ok = await mediaExists(id);
    if (!ok) {
      _logIsPresentFalse(id, 'media_exists_false');
    } else {
      _lastIsPresentFalseReason.remove(id);
    }
    return ok;
  }

  static const MethodChannel _mediaChannel = MethodChannel('easysave/media');

  /// How the current album index was built: `plugin` (photo_manager with its
  /// permission) or `native` (MediaStore through [_mediaChannel], used when
  /// photo_manager reports no access, e.g. in the overlay engine).
  String _lookupMethod = 'plugin';
  String get lookupMethod => _lookupMethod;

  /// Permission reported by the native side for the native index.
  String? _nativePermission;
  Set<String>? _nativeIds;
  int _nativeOwned = 0;

  /// Test seams for the platform calls; production leaves them null.
  @visibleForTesting
  Future<PermissionState> Function()? permissionReaderForTesting;
  @visibleForTesting
  Future<List<AssetEntity>> Function()? albumReaderForTesting;
  @visibleForTesting
  Future<bool> Function(String id)? presenceProbeForTesting;
  @visibleForTesting
  Future<Map<Object?, Object?>?> Function(List<String> albums)?
      nativeIndexReaderForTesting;

  GalleryLocatorService._() {
    HistoryDb.onFilesRewritten = evictMediaIds;
    HistoryDb.onFileMediaIdsWritten = clearUnreadableIds;
  }

  static final GalleryLocatorService instance = GalleryLocatorService._();

  PermissionState _permission = PermissionState.notDetermined;
  PermissionState get permission => _permission;

  bool get isFullyAuthorized => _permission == PermissionState.authorized;
  bool get isLimited => _permission == PermissionState.limited;
  @visibleForTesting
  bool? hasAccessForTesting;
  bool get hasAccess => hasAccessForTesting ?? _permission.hasAccess;
  bool get canVerifyPresence =>
      hasAccess || _nativeIds != null || presenceProbeForTesting != null;
  bool get isDenied =>
      _permission == PermissionState.denied ||
      _permission == PermissionState.restricted;

  bool _scanned = false;
  bool get scanned => _scanned;

  /// Whether the current album index was built to the end.
  ///
  /// A scan whose queries timed out leaves this false, and [syncRecord] then
  /// never downgrades a row: an album read that did not finish is not evidence
  /// that a file disappeared. That distinction is what kept a slow HEIC post
  /// from shrinking from 3 files to 1 to "未找到可查看的媒体文件".
  bool _indexComplete = false;
  bool get indexComplete => _indexComplete;

  /// How long one row's album lookup may take before it counts as unanswered.
  static Duration lookupTimeout = const Duration(seconds: 3);

  bool _isScanning = false;
  bool get isScanning => _isScanning;

  final Map<String, AssetEntity> _exactMap = {};

  /// Lower-case display name without extension -> asset. MediaStore titles
  /// carry their extension, so a lookup by base name needs this map.
  final Map<String, AssetEntity> _stemMap = {};

  void _indexStem(String baseName, AssetEntity asset) {
    final dot = baseName.lastIndexOf('.');
    if (dot > 0) _stemMap.putIfAbsent(baseName.substring(0, dot), () => asset);
  }
  final Map<String, AssetEntity> _idMap = {};
  final List<AssetEntity> _allAssets = [];
  final Map<String, String?> _relPathMap = {};
  final Map<String, XmpProvenance?> _xmpCache = {};

  static const _defaultOption = PermissionRequestOption(
    androidPermission: AndroidPermission(
      type: RequestType.common,
      mediaLocation: false,
    ),
  );

  AssetEntity? getAssetById(String? mediaId) {
    if (mediaId == null || mediaId.isEmpty) return null;
    if (_isCurrentlyUnreadable(mediaId)) return null;
    return _idMap[mediaId];
  }

  @visibleForTesting
  Future<AssetEntity?> Function(String mediaId)? assetByIdForTesting;

  /// Asynchronously retrieve AssetEntity by mediaId, querying MediaStore if not cached.
  Future<AssetEntity?> getAssetByIdAsync(String? mediaId) async {
    if (mediaId == null || mediaId.isEmpty) return null;
    if (_isCurrentlyUnreadable(mediaId)) {
      final ok = await isPresent(mediaId);
      if (!ok) return null;
    }
    if (_idMap.containsKey(mediaId)) return _idMap[mediaId];
    final hook = assetByIdForTesting;
    if (hook != null) {
      final asset = await hook(mediaId);
      if (asset != null) {
        _idMap[mediaId] = asset;
        if (asset.title != null && asset.title!.isNotEmpty) {
          _exactMap[asset.title!.toLowerCase()] = asset;
        }
      }
      return asset;
    }
    if (!hasAccess) {
      await checkPermission();
      if (!hasAccess) return null;
    }
    try {
      final asset = await AssetEntity.fromId(mediaId);
      if (asset != null) {
        _idMap[mediaId] = asset;
        if (asset.title != null && asset.title!.isNotEmpty) {
          _exactMap[asset.title!.toLowerCase()] = asset;
        }
        return asset;
      }
    } catch (_) {}
    return null;
  }

  /// Preload AssetEntities for known mediaIds without scanning entire album.
  Future<void> preloadMediaIds(List<HistoryRecord> records) async {
    if (!_permission.hasAccess) {
      await checkPermission();
      if (!_permission.hasAccess) return;
    }
    final idsToFetch = <String>{};
    for (final r in records) {
      for (final f in r.files) {
        final id = f.mediaId;
        if (id != null && id.isNotEmpty && !_idMap.containsKey(id)) {
          idsToFetch.add(id);
        }
      }
    }
    if (idsToFetch.isEmpty) return;
    var changed = false;
    final futures = idsToFetch.map((id) async {
      try {
        final asset = await AssetEntity.fromId(id);
        if (asset != null) {
          _idMap[id] = asset;
          changed = true;
          if (asset.title != null && asset.title!.isNotEmpty) {
            _exactMap[asset.title!.toLowerCase()] = asset;
          }
        }
      } catch (_) {}
    });
    await Future.wait(futures);
    if (changed) notifyListeners();
  }

  bool _evictCachesOnly(Iterable<String> ids) {
    var removedAny = false;
    for (final id in ids) {
      final asset = _idMap.remove(id);
      if (asset != null) removedAny = true;
      final title = (asset?.title ?? '').trim().toLowerCase();
      if (title.isNotEmpty) {
        if (_exactMap.remove(title) != null) removedAny = true;
        final baseName = title.split('/').last.split('\\').last;
        if (_exactMap.remove(baseName) != null) removedAny = true;
      }
      final beforeLen = _allAssets.length;
      _allAssets.removeWhere((a) => a.id == id);
      if (_allAssets.length != beforeLen) removedAny = true;
      final stemBefore = _stemMap.length;
      _stemMap.removeWhere((_, a) => a.id == id);
      if (_stemMap.length != stemBefore) removedAny = true;
      if (_relPathMap.remove(id) != null) removedAny = true;
      if (_xmpCache.remove(id) != null) removedAny = true;
    }
    return removedAny;
  }

  /// Evict deleted or rewritten media IDs from in-memory caches and clear any
  /// stale unreadable blacklist marks for those IDs.
  void evictMediaIds(Iterable<String> ids) {
    final idList = ids.toList();
    var removedAny = _evictCachesOnly(idList);
    for (final id in idList) {
      if (_unreadableIds.remove(id) != null) removedAny = true;
      _lastIsPresentFalseReason.remove(id);
    }
    if (removedAny) {
      notifyListeners();
    }
  }

  /// Which of [ids] the current album index still holds. Used right after a
  /// delete request to tell "removed" from "approved but still there".
  Set<String> remainingIds(Iterable<String> ids) {
    final present = <String>{};
    for (final id in ids) {
      if (_idMap.containsKey(id) || (_nativeIds?.contains(id) ?? false)) {
        present.add(id);
      }
    }
    return present;
  }

  /// Check current permission state without prompting the user.
  Future<PermissionState> checkPermission() async {
    try {
      final permission = await (permissionReaderForTesting?.call() ??
          PhotoManager.getPermissionState(requestOption: _defaultOption));
      final changed = permission != _permission;
      _permission = permission;
      if (changed) notifyListeners();
    } catch (e) {
      debugPrint('GalleryLocatorService.checkPermission error: $e');
    }
    return _permission;
  }

  /// Request album access up-front if the user hasn't granted it yet. Used at
  /// cold start so the first history/open is instant instead of prompting
  /// mid-flow. Android reports the never-asked state inconsistently (sometimes
  /// `denied`), so we request whenever access is missing; if the user has
  /// permanently denied, the OS simply returns without showing a dialog.
  Future<void> ensurePermission() async {
    await checkPermission();
    if (!_permission.hasAccess) {
      await requestPermission();
    }
  }

  /// Request photo permission. If granted, automatically triggers album scan.
  Future<PermissionState> requestPermission({bool scan = true}) async {
    try {
      _permission = await PhotoManager.requestPermissionExtend(requestOption: _defaultOption);
      notifyListeners();
      if (_permission.hasAccess && scan) {
        await scanAlbum();
      }
    } catch (e) {
      debugPrint('GalleryLocatorService.requestPermission error: $e');
    }
    return _permission;
  }

  /// Present picker to add more items in Android 14 / iOS limited permission mode.
  Future<void> reRequestLimited() async {
    try {
      await PhotoManager.presentLimited();
      _permission = await PhotoManager.getPermissionState(requestOption: _defaultOption);
      notifyListeners();
      if (_permission.hasAccess) {
        await scanAlbum(force: true);
      }
    } catch (e) {
      debugPrint('GalleryLocatorService.reRequestLimited error: $e');
    }
  }

  /// Open application settings.
  Future<void> openSettings() async {
    try {
      await PhotoManager.openSetting();
    } catch (e) {
      debugPrint('GalleryLocatorService.openSettings error: $e');
    }
  }

  /// Scan the album once per session and build in-memory index.
  Future<void> scanAlbum({bool force = false}) async {
    if (!hasAccess) return;
    if (_scanned && !force) return;
    if (_isScanning) {
      if (!force) return;
      final deadline = DateTime.now().add(const Duration(seconds: 6));
      while (_isScanning && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      if (_isScanning) return;
    }

    _isScanning = true;
    _indexComplete = false;
    notifyListeners();

    try {
      final testAlbum = albumReaderForTesting;
      if (testAlbum != null) {
        _replaceIndex(await testAlbum());
        _lookupMethod = 'plugin';
        _nativeIds = null;
        _scanned = true;
        _indexComplete = true;
        return;
      }
      final settings = await AppSettings.load();
      final albumName = settings.albumName.trim().toLowerCase();
      // Every album the app has used, not just the current one: renaming the
      // album must not hide the files that were saved before the rename.
      final wanted = {
        for (final name in settings.effectiveAlbumNames) name.trim().toLowerCase(),
      };
      _effectiveAlbumsCache = settings.effectiveAlbumNames;

      final paths = await PhotoManager.getAssetPathList(
        type: RequestType.common,
        hasAll: true,
        // Without `needTitle`, AssetEntity.title is null on Android, so every
        // filename-based match fails and saved files look "deleted".
        filterOption: FilterOptionGroup(
          imageOption: const FilterOption(needTitle: true),
          videoOption: const FilterOption(needTitle: true),
        ),
      );

      AssetPathEntity? allAlbum;

      for (final p in paths) {
        if (p.isAll) allAlbum = p;
      }

      final assetsToIndex = <AssetEntity>[];
      final seenIds = <String>{};
      for (final asset in await fixedC2paAssets()) {
        if (seenIds.add(asset.id)) assetsToIndex.add(asset);
      }

      for (final p in paths) {
        if (p.isAll) continue;
        if (!wanted.contains(p.name.trim().toLowerCase())) continue;
        final count = await p.assetCountAsync;
        if (count <= 0) continue;
        final list = await p.getAssetListRange(start: 0, end: count);
        for (final asset in list) {
          final rel = asset.relativePath;
          if (rel != null && rel.isNotEmpty && !isAllowedPublishPath(rel, wanted)) {
            continue;
          }
          if (seenIds.add(asset.id)) assetsToIndex.add(asset);
        }
      }

      // Only when no used album exists at all (fresh install with the album
      // not created yet) fall back to the whole library, so the app is never
      // left unable to locate its own files.
      if (assetsToIndex.isEmpty && allAlbum != null) {
        DevLog.write(
          'V16DL', // i18n:ignore 日志
          'no used album found ($albumName), falling back to the whole library',
          level: DevLogLevel.warn,
        );
        final count = await allAlbum.assetCountAsync;
        if (count > 0) {
          final list = await allAlbum.getAssetListRange(start: 0, end: count);
          for (final a in list) {
            final rel = a.relativePath;
            if (rel != null && rel.isNotEmpty && !isAllowedPublishPath(rel, wanted)) {
              continue;
            }
            if (seenIds.add(a.id)) assetsToIndex.add(a);
          }
        }
      }

      _injectedForTesting = false;
      _replaceIndex(assetsToIndex);
      _lookupMethod = 'plugin';
      _nativeIds = null;
      _scanned = true;
      _indexComplete = true;
    } catch (e) {
      debugPrint('GalleryLocatorService.scanAlbum error: $e');
    } finally {
      _isScanning = false;
      notifyListeners();
    }
  }

  void _replaceIndex(List<AssetEntity> assets) {
    _exactMap.clear();
    _stemMap.clear();
    _idMap.clear();
    _allAssets.clear();
    _relPathMap.clear();
    _xmpCache.clear();
    for (final asset in assets) {
      if (_isCurrentlyUnreadable(asset.id)) continue;
      final rel = asset.relativePath;
      if (rel != null && rel.isNotEmpty && !isAllowedPublishPath(rel, _effectiveAlbumsCache)) {
        continue;
      }
      _idMap[asset.id] = asset;
      _allAssets.add(asset);
      final title = (asset.title ?? '').trim().toLowerCase();
      if (title.isNotEmpty) {
        _exactMap[title] = asset;
        // Strip directory path if title has any
        final baseName = title.split('/').last.split('\\').last;
        _exactMap[baseName] = asset;
        _indexStem(baseName, asset);
      }
    }
  }

  /// Index EasySave's albums through native MediaStore when photo_manager has
  /// no access (its permission query needs an Activity, so the overlay engine
  /// always sees notDetermined). Without read permission Android 10+ still
  /// returns the files this app wrote, so EasySave's own saves are found.
  Future<bool> _loadNativeIndex() async {
    try {
      final settings = await AppSettings.load();
      final albums = [
        for (final name in settings.effectiveAlbumNames)
          if (name.trim().isNotEmpty) name.trim(),
      ];
      _effectiveAlbumsCache = albums;
      final raw = await (nativeIndexReaderForTesting?.call(albums) ??
          _mediaChannel.invokeMethod<Map<Object?, Object?>>(
            'savedMediaIndex',
            {'albums': albums},
          ));
      if (raw == null) return false;
      final assets = <AssetEntity>[];
      var owned = 0;
      for (final item in (raw['items'] as List? ?? const []).whereType<Map>()) {
        final id = item['id']?.toString();
        if (id == null || id.isEmpty) continue;
        final relPath = item['relativePath']?.toString();
        if (relPath != null && relPath.isNotEmpty && !isAllowedPublishPath(relPath, albums)) {
          continue;
        }
        if (item['owned'] == true) owned++;
        assets.add(AssetEntity(
          id: id,
          typeInt: (item['type'] == 'video' ? AssetType.video : AssetType.image).index,
          width: (item['width'] as num?)?.toInt() ?? 0,
          height: (item['height'] as num?)?.toInt() ?? 0,
          title: item['title']?.toString(),
          relativePath: relPath,
        ));
      }
      _injectedForTesting = false;
      _replaceIndex(assets);
      for (final asset in assets) {
        _relPathMap[asset.id] = asset.relativePath;
      }
      _nativeIds = {for (final asset in assets) asset.id};
      _nativeOwned = owned;
      _nativePermission = raw['permission']?.toString() ?? 'unknown';
      _lookupMethod = 'native';
      _scanned = true;
      _indexComplete = raw['error'] == null;
      if (raw['error'] != null) {
        unawaited(DevLog.write('SavedLookup',
            'event=native_query_error error=${raw['error']} sdk=${raw['sdk']}'));
      }
      return true;
    } catch (e) {
      unawaited(DevLog.write('SavedLookup',
          'event=native_unavailable type=${e.runtimeType}'));
      return false;
    }
  }

  /// Make sure an album index exists: photo_manager when it has access,
  /// otherwise native MediaStore. [force] rebuilds it. Returns false when no
  /// index could be built.
  Future<bool> ensureIndexed({bool force = false}) async {
    if (!hasAccess) await checkPermission();
    if (hasAccess) {
      if (force || !_scanned || _lookupMethod == 'native') {
        await scanAlbum(force: true);
      }
      return true;
    }
    if (force || _lookupMethod != 'native' || _nativeIds == null) {
      return _loadNativeIndex();
    }
    return true;
  }

  /// Provenance of an album file from its header bytes and sidecar (never a
  /// full-file copy, which a large video would not survive on a full disk).
  Future<XmpProvenance?> readAlbumProvenance(AssetEntity asset) async {
    if (_xmpCache.containsKey(asset.id)) return _xmpCache[asset.id];
    final mime = asset.type == AssetType.video ? 'video/mp4' : 'image/jpeg';
    final bytes = await MediaHeaderService.readHeader(asset.id, mime);
    final prov = mergeProvenanceXml(MetadataService.readXmpXmlFromBytes(bytes),
        await readProvenanceSidecarXml(asset.id));
    _xmpCache[asset.id] = prov;
    return prov;
  }

  /// Exact album lookup by a file's base name (no extension). Unlike
  /// [locateAsset] this never fuzzy-matches, so it is safe to use as an
  /// idempotency guard: "is a file with this name already in the album?"
  AssetEntity? assetByBaseName(String baseName) {
    if (!hasAccess && _nativeIds == null) return null;
    final key = baseName.trim().toLowerCase();
    if (key.isEmpty) return null;
    return _exactMap[key] ?? _stemMap[key];
  }

  /// Album lookup by the full file name, extension included. A file of another
  /// extension under the same album sequence never answers this.
  AssetEntity? assetByExactName(String name) {
    if (!hasAccess && _nativeIds == null) return null;
    final key = name.trim().toLowerCase();
    if (key.isEmpty) return null;
    return _exactMap[key];
  }

  /// Album asset with base name [baseName] **and** the requested kind. An old
  /// `…_1.jpg` cover left next to a freshly downloaded `…_1.mp4` shares the
  /// album sequence but must never stand in for the video (or for its id).
  AssetEntity? assetByBaseNameOfType(String baseName, {required bool video}) {
    if (!hasAccess && _nativeIds == null) return null;
    final key = baseName.trim().toLowerCase();
    if (key.isEmpty) return null;
    final wanted = video ? AssetType.video : AssetType.image;
    for (final asset in _allAssets) {
      if (asset.type != wanted) continue;
      final title = (asset.title ?? '')
          .trim()
          .toLowerCase()
          .split('/')
          .last
          .split('\\')
          .last;
      final dot = title.lastIndexOf('.');
      final stem = dot > 0 ? title.substring(0, dot) : title;
      if (stem == key) return asset;
    }
    return null;
  }

  /// Testing hook to inject pre-scanned assets and permission state.
  @visibleForTesting
  void setScannedForTesting({
    required bool scanned,
    required PermissionState permission,
    List<AssetEntity>? assets,
    Map<String, String?>? relativePaths,
  }) {
    _injectedForTesting = true;
    _scanned = scanned;
    _indexComplete = scanned;
    _permission = permission;
    _replaceIndex(assets ?? const []);
    if (relativePaths != null) {
      _relPathMap.addAll(relativePaths);
    }
    notifyListeners();
  }

  /// Testing hook to reset locator state.
  @visibleForTesting
  void resetForTesting() {
    nativeIndexReaderForTesting = null;
    hasAccessForTesting = null;
    assetByIdForTesting = null;
    _lookupMethod = 'plugin';
    _nativeIds = null;
    _nativePermission = null;
    _nativeOwned = 0;
    _injectedForTesting = false;
    _albumsLoadedFromSettings = false;
    _effectiveAlbumsCache = const ['EasySave'];
    _unreadableIds.clear();
    _recentlyPublishedIds.clear();
    unreadableTtl = const Duration(seconds: 120);
    publishGraceWindow = const Duration(seconds: 15);
    clockForTesting = DateTime.now;
    _diagnosedPrefixes.clear();
    _lastIsPresentFalseReason.clear();
    permissionReaderForTesting = null;
    albumReaderForTesting = null;
    presenceProbeForTesting = null;
    _scanned = false;
    _isScanning = false;
    _permission = PermissionState.notDetermined;
    _exactMap.clear();
    _stemMap.clear();
    _idMap.clear();
    _allAssets.clear();
    _relPathMap.clear();
    _xmpCache.clear();
  }

  /// Normalize directory/file paths for consistent comparison (e.g.,
  /// "Pictures/EasySave/" -> "pictures/easysave").
  static String normalizePath(String path) {
    var p = path.replaceAll('\\', '/').trim().toLowerCase();
    while (p.startsWith('/')) {
      p = p.substring(1);
    }
    while (p.endsWith('/')) {
      p = p.substring(0, p.length - 1);
    }
    return p;
  }

  /// Query or return cached MediaStore RELATIVE_PATH for an asset.
  Future<String?> getRelativePath(AssetEntity asset) async {
    if (_relPathMap.containsKey(asset.id)) {
      return _relPathMap[asset.id];
    }
    var rel = asset.relativePath;
    if (rel == null || rel.isEmpty) {
      try {
        final info = await MediaHeaderService.queryAlbum(asset.id);
        rel = info?.relativePath;
      } catch (_) {}
    }
    _relPathMap[asset.id] = rel;
    return rel;
  }

  static bool _matchesDoubleExtension(String candidateName, String targetName) {
    if (targetName.endsWith('.jpg.jpg')) {
      return candidateName == targetName.substring(0, targetName.length - 4);
    }
    if (targetName.endsWith('.mp4.mp4')) {
      return candidateName == targetName.substring(0, targetName.length - 4);
    }
    if (candidateName.endsWith('.jpg.jpg')) {
      return candidateName.substring(0, candidateName.length - 4) == targetName;
    }
    if (candidateName.endsWith('.mp4.mp4')) {
      return candidateName.substring(0, candidateName.length - 4) == targetName;
    }
    return false;
  }

  /// Check XMP provenance consistency for Level 2 and Level 3 matches.
  ///
  /// Rules:
  /// 1. If file has no readable XMP, allow association (filename-only).
  /// 2. If file contains XMP, it MUST match either expectedAssetId or
  ///    (platform + sourceId == expectedPostId). Files with conflicting XMP
  ///    MUST NOT be associated.
  Future<bool> _verifyXmpConsistency(
    AssetEntity asset, {
    String? expectedAssetId,
    String? expectedPlatform,
    required String expectedPostId,
    int? expectedItemIndex,
  }) async {
    try {
      XmpProvenance? prov = _xmpCache[asset.id];
      if (!_xmpCache.containsKey(asset.id)) {
        final mime = asset.type == AssetType.video ? 'video/mp4' : 'image/jpeg';
        final bytes = await MediaHeaderService.readHeader(asset.id, mime);
        prov = mergeProvenanceXml(MetadataService.readXmpXmlFromBytes(bytes),
            await readProvenanceSidecarXml(asset.id));
        _xmpCache[asset.id] = prov;
      }

      // 只有无 XMP 的文件才允许仅凭文件名关联。
      if (prov == null) {
        return true;
      }
      if ((prov.itemIndex != null && expectedItemIndex != null && prov.itemIndex != expectedItemIndex) ||
          (prov.sourceId != null && prov.sourceId != expectedPostId) ||
          (prov.platform != null && expectedPlatform != null &&
              toSpecPlatform(prov.platform!) != toSpecPlatform(expectedPlatform))) return false;

      // 文件含 XMP，必须用 MediaHeaderReader 读出的 assetId 或 platform+sourceId 核对一致，才能关联；
      // XMP 不一致的文件不得关联（常见文件名会重名）。
      if (expectedAssetId != null &&
          expectedAssetId.isNotEmpty &&
          prov.assetId.isNotEmpty &&
          prov.assetId == expectedAssetId) {
        return true;
      }

      if (prov.platform != null &&
          prov.sourceId != null &&
          prov.sourceId == expectedPostId &&
          (expectedItemIndex == null || prov.itemIndex == expectedItemIndex)) {
        if (expectedPlatform != null && expectedPlatform.isNotEmpty) {
          if (toSpecPlatform(prov.platform!) == toSpecPlatform(expectedPlatform)) {
            return true;
          }
        } else {
          return true;
        }
      }

      // XMP is present but does not match assetId or platform+sourceId!
      return false;
    } catch (e) {
      DevLog.write('GalleryLocator', 'Error checking XMP: $e');
      return false;
    }
  }

  Future<bool> _isCandidateUsable(AssetEntity asset) async {
    if (isFixedFileReference(asset.id)) {
      return false;
    }
    final rel = await getRelativePath(asset);
    if (rel != null &&
        rel.isNotEmpty &&
        !isAllowedPublishPath(rel, _effectiveAlbumsCache)) {
      return false;
    }
    if (!_injectedForTesting ||
        presenceProbeForTesting != null ||
        _isCurrentlyUnreadable(asset.id)) {
      final ok = await isPresent(asset.id);
      if (!ok) {
        _evictCachesOnly([asset.id]);
        return false;
      }
    }
    return true;
  }

  /// Locate asset asynchronously with multi-level fallback and XMP validation:
  /// 1. relativePath + filename exact match
  /// 2. usedAlbumNames + filename (validated by XMP)
  /// 3. postId sequence fuzzy match (validated by XMP)
  Future<AssetEntity?> locateAssetAsync(
    HistoryFile file,
    String postId, {
    String? platform,
  }) async {
    // 0. If mediaId is known, check cached or fetch fromId directly
    if (file.mediaId != null && file.mediaId!.isNotEmpty) {
      var cached = _idMap[file.mediaId];
      if (cached == null && hasAccess) {
        try {
          cached = await AssetEntity.fromId(file.mediaId!);
          if (cached != null) {
            _idMap[file.mediaId!] = cached;
            if (cached.title != null && cached.title!.isNotEmpty) {
              _exactMap[cached.title!.toLowerCase()] = cached;
            }
          }
        } catch (_) {}
      }
      if (cached != null) {
        final exists = await isPresent(cached.id);
        if (exists) {
          final title = (cached.title ?? '').trim().toLowerCase();
          final baseName = title.split('/').last.split('\\').last;
          final targetName = file.filename.trim().toLowerCase();
          if (targetName.isEmpty ||
              title == targetName ||
              baseName == targetName ||
              _matchesDoubleExtension(baseName, targetName)) {
            if (await _verifyXmpConsistency(cached, expectedAssetId: file.assetId,
                expectedPlatform: platform, expectedPostId: postId,
                expectedItemIndex: file.itemIndex)) return cached;
          }
        } else {
          evictMediaIds([cached.id]);
        }
      }
    }

    // Priority 1: relativePath + filename
    if (file.relativePath != null && file.relativePath!.trim().isNotEmpty) {
      final targetRel = normalizePath(file.relativePath!);
      final targetName = file.filename.trim().toLowerCase();

      for (final asset in _allAssets) {
        final title = (asset.title ?? '').trim().toLowerCase();
        final baseName = title.split('/').last.split('\\').last;
        if (title == targetName ||
            baseName == targetName ||
            _matchesDoubleExtension(baseName, targetName)) {
          final rel = await getRelativePath(asset);
          if (rel != null && normalizePath(rel) == targetRel) {
            if (!await _isCandidateUsable(asset)) continue;
            if (!await _verifyXmpConsistency(asset, expectedAssetId: file.assetId,
                expectedPlatform: platform, expectedPostId: postId,
                expectedItemIndex: file.itemIndex)) continue;
            _idMap[asset.id] = asset;
            return asset;
          }
        }
      }
    }

    // Priority 2: usedAlbumNames + filename
    final targetName = file.filename.trim().toLowerCase();
    if (targetName.isNotEmpty) {
      final candidates = <AssetEntity>[];
      for (final asset in _allAssets) {
        final title = (asset.title ?? '').trim().toLowerCase();
        final baseName = title.split('/').last.split('\\').last;
        if (title == targetName ||
            baseName == targetName ||
            _matchesDoubleExtension(baseName, targetName)) {
          candidates.add(asset);
        }
      }

      for (final candidate in candidates) {
        if (!await _isCandidateUsable(candidate)) continue;
        final isConsistent = await _verifyXmpConsistency(
          candidate,
          expectedAssetId: file.assetId,
          expectedPlatform: platform,
          expectedPostId: postId,
          expectedItemIndex: file.itemIndex,
        );
        if (isConsistent) {
          _idMap[candidate.id] = candidate;
          return candidate;
        }
      }
    }

    // Priority 3: postId fuzzy match
    final cleanPostId = postId.trim().toLowerCase();
    if (cleanPostId.isNotEmpty) {
      final matches = _allAssets.where((a) {
        final t = (a.title ?? '').toLowerCase();
        return t.contains(cleanPostId);
      }).toList();

      if (matches.isNotEmpty) {
        final fn = file.filename.trim().toLowerCase();
        final isImage = fn.endsWith('.jpg') ||
            fn.endsWith('.png') ||
            fn.endsWith('.jpeg') ||
            fn.endsWith('.webp');
        final isVideo =
            fn.endsWith('.mp4') || fn.endsWith('.mov') || fn.endsWith('.webm');

        final typeMatches = matches.where((a) {
          if (isImage) return a.type == AssetType.image;
          if (isVideo) return a.type == AssetType.video;
          return true;
        }).toList();

        final pool = typeMatches.isNotEmpty ? typeMatches : matches;

        // Sequence ordering
        final seqMatch = RegExp(r'[_ -](\d+)\.').firstMatch(fn);
        List<AssetEntity> orderedCandidates = const [];
        if (seqMatch != null) {
          final seq = seqMatch.group(1)!;
          final withSeq = pool.where((a) {
            final t = (a.title ?? '').toLowerCase();
            return t.contains('_$seq.') ||
                t.contains('-$seq.') ||
                t.contains(' $seq.');
          }).toList();
          if (withSeq.isNotEmpty) {
            orderedCandidates = withSeq;
          }
        }

        for (final candidate in orderedCandidates) {
          if (!await _isCandidateUsable(candidate)) continue;
          final isConsistent = await _verifyXmpConsistency(
            candidate,
            expectedAssetId: file.assetId,
            expectedPlatform: platform,
            expectedPostId: postId,
            expectedItemIndex: file.itemIndex,
          );
          if (isConsistent) {
            _idMap[candidate.id] = candidate;
            return candidate;
          }
        }
      }
    }

    return null;
  }

  /// Locate asset for a HistoryFile synchronously using cached assets.
  AssetEntity? locateAsset(HistoryFile file, String postId) {
    if (file.mediaId != null && _idMap.containsKey(file.mediaId)) {
      final asset = _idMap[file.mediaId]!;
      final name = (asset.title ?? '').trim().toLowerCase().split('/').last.split('\\').last;
      final target = file.filename.trim().toLowerCase();
      final prov = _xmpCache[asset.id];
      if ((target.isEmpty || name == target || _matchesDoubleExtension(name, target)) &&
          (prov?.itemIndex == null || prov?.itemIndex == file.itemIndex)) return asset;
    }

    // Priority 1: cached relativePath + filename
    if (file.relativePath != null && file.relativePath!.trim().isNotEmpty) {
      final targetRel = normalizePath(file.relativePath!);
      final targetName = file.filename.trim().toLowerCase();
      for (final asset in _allAssets) {
        final title = (asset.title ?? '').trim().toLowerCase();
        final baseName = title.split('/').last.split('\\').last;
        if (title == targetName ||
            baseName == targetName ||
            _matchesDoubleExtension(baseName, targetName)) {
          final rel = _relPathMap[asset.id] ?? asset.relativePath;
          if (rel != null && normalizePath(rel) == targetRel) {
            return asset;
          }
        }
      }
    }

    // Priority 2: exact filename match
    final fn = file.filename.trim().toLowerCase();
    if (fn.isNotEmpty) {
      if (_exactMap.containsKey(fn)) {
        final candidate = _exactMap[fn]!;
        final prov = _xmpCache[candidate.id];
        if (prov == null ||
            (file.assetId != null && prov.assetId == file.assetId) ||
            (prov.sourceId == postId && prov.itemIndex == file.itemIndex)) {
          return candidate;
        }
      }
      // Handle possible .jpg.jpg / .mp4.mp4 from older download sheet bug
      if (fn.endsWith('.jpg.jpg')) {
        final fixed = fn.substring(0, fn.length - 4);
        if (_exactMap.containsKey(fixed)) return _exactMap[fixed];
      } else if (fn.endsWith('.mp4.mp4')) {
        final fixed = fn.substring(0, fn.length - 4);
        if (_exactMap.containsKey(fixed)) return _exactMap[fixed];
      } else if (fn.endsWith('.jpg')) {
        final doubleExt = '$fn.jpg';
        if (_exactMap.containsKey(doubleExt)) return _exactMap[doubleExt];
      } else if (fn.endsWith('.mp4')) {
        final doubleExt = '$fn.mp4';
        if (_exactMap.containsKey(doubleExt)) return _exactMap[doubleExt];
      }
    }

    // Priority 3: Fuzzy matching by postId in filename
    final cleanPostId = postId.trim().toLowerCase();
    if (cleanPostId.isNotEmpty) {
      final matches = _allAssets.where((a) {
        final t = (a.title ?? '').toLowerCase();
        return t.contains(cleanPostId);
      }).toList();

      if (matches.isNotEmpty) {
        final isImage = fn.endsWith('.jpg') ||
            fn.endsWith('.png') ||
            fn.endsWith('.jpeg') ||
            fn.endsWith('.webp');
        final isVideo =
            fn.endsWith('.mp4') || fn.endsWith('.mov') || fn.endsWith('.webm');

        final typeMatches = matches.where((a) {
          if (isImage) return a.type == AssetType.image;
          if (isVideo) return a.type == AssetType.video;
          return true;
        }).toList();

        final pool = typeMatches.isNotEmpty ? typeMatches : matches;

        // If filename contains sequence pattern like '_1.' or '_2.', try to match it
        final seqMatch = RegExp(r'[_ -](\d+)\.').firstMatch(fn);
        if (seqMatch != null) {
          final seq = seqMatch.group(1)!;
          final withSeq = pool.where((a) {
            final t = (a.title ?? '').toLowerCase();
            return t.contains('_$seq.') ||
                t.contains('-$seq.') ||
                t.contains(' $seq.');
          }).toList();
          if (withSeq.isNotEmpty) return withSeq.first;
        }

        return null;
      }
    }

    return null;
  }

  /// Synchronize file statuses and mediaIds for a history record.
  /// Updates database if any state changes.
  /// Note: Records where files cannot be found are preserved in DB (never deleted).
  Future<void> syncRecord(HistoryRecord record) async {
    var changed = false;
    final updatedFiles = <HistoryFile>[];

    for (final file in record.files) {
      // Rows deleted by the user or freed to cloudOnly are intentional states:
      // background album scans neither revisit them nor flip them back to found.
      if (isDeletedHistoryFile(file) || isCloudOnlyHistoryFile(file)) {
        updatedFiles.add(file);
        continue;
      }
      AssetEntity? asset;
      var answered = true;
      try {
        asset = await locateAssetAsync(
          file,
          record.postId,
          platform: record.platform,
        ).timeout(lookupTimeout);
      } on TimeoutException {
        // The album did not answer for this row. That is not a verdict: the
        // row keeps its id and status, and the post keeps its file count.
        answered = false;
      } catch (_) {
        answered = false;
      }
      if (asset != null) {
        String? newRelPath = file.relativePath;
        if (newRelPath == null || newRelPath.isEmpty) {
          newRelPath = await getRelativePath(asset);
        }
        if (file.mediaId != asset.id ||
            file.status != FileStatus.found ||
            (newRelPath != null && file.relativePath != newRelPath)) {
          updatedFiles.add(file.copyWith(
            mediaId: asset.id,
            status: FileStatus.found,
            relativePath: newRelPath,
            clearFreedAt: true,
          ));
          changed = true;
        } else {
          updatedFiles.add(file);
        }
      } else {
        if (answered && _indexComplete && isFullyAuthorized && _scanned) {
          final stillPresent =
              file.mediaId != null &&
              file.mediaId!.isNotEmpty &&
              await isPresent(file.mediaId!).timeout(
                lookupTimeout,
                onTimeout: () => true,
              );
          if (!stillPresent &&
              file.status != FileStatus.notFound &&
              file.status != FileStatus.cloudOnly) {
            updatedFiles.add(file.copyWith(status: FileStatus.notFound));
            changed = true;
          } else {
            updatedFiles.add(file);
          }
        } else {
          // Not being able to look at the album is not evidence that a file
          // disappeared. Never downgrade a row that was already confirmed: that
          // made the history hide (and later re-show) files the user had saved.
          updatedFiles.add(file);
        }
      }
    }

    if (changed && record.id != null) {
      final db = await HistoryDb.instance();
      final merged = await db.syncScannedFiles(record.id!, record.files, updatedFiles);
      record.files.clear();
      record.files.addAll(merged);
    } else if (changed) {
      // A record that is not in the database yet (a freshly built one, or a
      // test fixture) still carries the resolved rows: the caller uses them to
      // name the album files it is about to delete.
      record.files.clear();
      record.files.addAll(updatedFiles);
    }
  }

  /// Sync all records in the list against the scanned album.
  Future<void> syncAll(List<HistoryRecord> records) async {
    for (final record in records) {
      await syncRecord(record);
    }
  }

  /// Return the item indices of [post] that are already saved locally.
  ///
  /// [refreshAlbum] re-reads permission and rescans the used albums first. The
  /// overlay's background engine passes it: that engine never ran the
  /// foreground start-up permission check, and its album index can predate
  /// files the foreground saved since. The result is never cached; every
  /// caller decides again from the current history rows and album.
  Future<Set<int>> findDownloadedIndices(
    ParsedPost post, {
    bool refreshAlbum = false,
  }) async => (await findDownloadedAssets(post, refreshAlbum: refreshAlbum)).keys.toSet();

  /// Same lookup as [findDownloadedIndices], but keeps the album asset behind
  /// each saved index. The native selection panel needs the MediaStore id to
  /// open an already-saved image from the album instead of the network.
  Future<Map<int, AssetEntity>> findDownloadedAssets(
    ParsedPost post, {
    bool refreshAlbum = false,
  }) async {
    if (refreshAlbum) {
      await checkPermission();
      if (hasAccess) {
        await scanAlbum(force: true);
      } else {
        await _loadNativeIndex();
      }
    }
    final matched = await matchPostItems(post);
    final native = _lookupMethod == 'native';
    unawaited(DevLog.write(
      'SavedLookup',
      'engine=${HistoryDb.engine} method=$_lookupMethod '
          'permission=${native ? _nativePermission : _permission.name} '
          'pluginPermission=${_permission.name} '
          'scanned=${_scanned ? 1 : 0} refreshed=${refreshAlbum ? 1 : 0} '
          'albumAssets=${_allAssets.length}${native ? ' owned=$_nativeOwned' : ''} '
          'items=${post.items.length} saved=${matched.length}',
    ));
    return matched;
  }

  /// Locate the album asset behind each item of [post] (index -> asset) using
  /// the persisted history record first, then a postId + sequence scan.
  Future<Map<int, AssetEntity>> matchPostItems(
    ParsedPost post, {
    bool liveVideoOnly = false,
    bool includeDeleted = false,
  }) async {
    final result = <int, AssetEntity>{};
    try {
      // A secondary engine starts with an unknown permission state; without
      // this read every lookup below would silently report nothing saved.
      if (!hasAccess) await checkPermission();
      if (hasAccess && (!_scanned || _lookupMethod == 'native')) {
        await scanAlbum(force: _lookupMethod == 'native');
      } else if (!hasAccess && _lookupMethod != 'native') {
        await _loadNativeIndex();
      }
      final db = await HistoryDb.instance();
      final record = await db.getByPostId(post.id, platform: post.platform);
      if (record != null && (includeDeleted || !record.isDeleted) && record.files.isNotEmpty) {
        final is1Based = record.files.every((f) => f.itemIndex > 0);
        for (final file in record.files) {
          if (!includeDeleted && isDeletedHistoryFile(file)) continue;
          final zeroBased = is1Based ? file.itemIndex - 1 : file.itemIndex;
          if (zeroBased < 0 || zeroBased >= post.items.length) continue;
          if (liveVideoOnly && (file.isImage || post.items[zeroBased].type != 'live')) continue;
          final asset = await locateAssetAsync(
            file,
            post.id,
            platform: record.platform,
          );
          if (asset != null) {
            final exists = await isPresent(asset.id);
            if (!exists) {
              evictMediaIds([asset.id]);
              continue;
            }
            final previous = result[zeroBased];
            final preferredType = liveVideoOnly || post.items[zeroBased].type == 'video'
                ? AssetType.video : AssetType.image;
            if (previous == null || (asset.type == preferredType && previous.type != preferredType)) {
              result[zeroBased] = asset;
            }
          }
        }
      }

      // Check album assets for matches by postId and sequence.
      final cleanPostId = post.id.trim().toLowerCase();
      if (cleanPostId.isNotEmpty) {
        final matches = _allAssets.where((a) {
          final t = (a.title ?? '').toLowerCase();
          return t.contains(cleanPostId);
        }).toList();

        if (matches.isNotEmpty) {
          for (var i = 0; i < post.items.length; i++) {
            if (result.containsKey(i)) continue;
            final it = post.items[i];
            if (liveVideoOnly && it.type != 'live') continue;
            final isImage = !liveVideoOnly && it.type != 'video';
            final seq = i + 1;
            final matched = matches.where((a) {
              if (isImage && a.type != AssetType.image) return false;
              if (!isImage && a.type != AssetType.video) return false;
              if (post.items.length == 1) return true;
              final t = (a.title ?? '').toLowerCase();
              return t.contains('_$seq.') ||
                  t.contains('-$seq.') ||
                  t.contains(' $seq.');
            }).toList();
            if (matched.isNotEmpty) {
              for (final candidate in matched) {
                if (result.values.any((a) => a.id == candidate.id)) continue;
                if (!await _verifyXmpConsistency(candidate, expectedPlatform: post.platform,
                    expectedPostId: post.id, expectedItemIndex: i + 1)) continue;
                final exists = await isPresent(candidate.id);
                if (exists) {
                  result[i] = candidate;
                  break;
                } else {
                  evictMediaIds([candidate.id]);
                }
              }
            }
          }
        }
      }
    } catch (e) {
      debugPrint('matchPostItems error: $e');
    }
    return result;
  }

  /// Link already-saved local album files to [post] in the history database
  /// without downloading them again. Returns the number of files associated.
  ///
  /// This is a **user-initiated save** ("保存" on the preview page when every
  /// selected file is already in the album), so the record is written with
  /// `restoreDeleted: true`: a record the user deleted earlier must come back
  /// when they save the same post again. Recovery paths never call this.
  ///
  /// [matches] can be supplied by callers that already resolved the album
  /// assets (the preview page scans once and reuses the result), and by tests.
  /// [db] overrides the history store (tests); production uses the app store.
  ///
  /// [restoreDeleted] has no default on purpose: every caller must state
  /// whether the record it writes may resurrect a record the user deleted.
  /// Only a user-initiated save passes true; recovery paths must not.
  Future<int> associateExisting(
    ParsedPost post,
    List<int> indices, {
    required bool restoreDeleted,
    Map<int, AssetEntity>? matches,
    HistoryDb? db,
  }) async {
    final resolved = matches ?? await matchPostItems(post);
    final now = DateTime.now().millisecondsSinceEpoch;
    final files = <HistoryFile>[];
    for (final i in indices) {
      final asset = resolved[i];
      if (asset == null) continue;
      files.add(
        HistoryFile(
          filename: asset.title ?? '',
          savedAt: now,
          mediaId: asset.id,
          itemIndex: i + 1,
          isImage: asset.type == AssetType.image,
          status: FileStatus.found,
        ),
      );
    }
    if (files.isEmpty) return 0;
    final store = db ?? await HistoryDb.instance();
    DevLog.write(
      'V16DL', // i18n:ignore 日志
      'history write post=${DevLog.shortHash(post.id)} source=associate-existing '
      'restoreDeleted=$restoreDeleted files=${files.length}',
    );
    await store.upsert(
      HistoryRecord(
        platform: post.platform,
        postId: post.id,
        authorName: post.author.name,
        title: post.title,
        caption: post.caption,
        aiLabel: post.aiLabel?.text,
        aiLabelSource: post.aiLabel?.source,
        postUrl: post.url,
        fileCount: files.length,
        createdAt: DateTime.now(),
        itemsJson: jsonEncode([for (final it in post.items) it.toJson()]),
        files: files,
      ),
      restoreDeleted: restoreDeleted,
      userSave: restoreDeleted,
      source: 'associate-existing',
    );
    return files.length;
  }

  /// Returns all scanned assets for rebuild purposes.
  /// Only valid after [scanAlbum] has been called.
  List<AssetEntity> getScannedAssets() => List.unmodifiable(_allAssets);

  /// Albums present on the device with their image counts.
  ///
  /// Used by the rebuild picker: the used albums are pre-selected, and other
  /// albums can be added explicitly (a full-device scan is much slower).
  Future<List<({String name, int count})>> albumOptions() async {
    if (!_permission.hasAccess) {
      await checkPermission();
      if (!_permission.hasAccess) return const [];
    }
    try {
      final paths = await PhotoManager.getAssetPathList(
        type: RequestType.image,
        hasAll: false,
      );
      final counts = <String, int>{};
      for (final path in paths) {
        if (path.isAll) continue;
        final count = await path.assetCountAsync;
        counts.update(path.name, (n) => n + count, ifAbsent: () => count);
      }
      return [for (final entry in counts.entries) (name: entry.key, count: entry.value)];
    } catch (e) {
      debugPrint('albumOptions error: $e');
      return const [];
    }
  }

  /// Total number of images on the device (the "全部相册" option).
  Future<int> allAlbumCount() async {
    if (!_permission.hasAccess) {
      await checkPermission();
      if (!_permission.hasAccess) return 0;
    }
    try {
      final paths = await PhotoManager.getAssetPathList(
        type: RequestType.image,
        hasAll: true,
      );
      for (final path in paths) {
        if (path.isAll) return await path.assetCountAsync;
      }
    } catch (e) {
      debugPrint('allAlbumCount error: $e');
    }
    return 0;
  }

  /// Assets of [albumNames] (case-insensitive).
  ///
  /// Reads straight from MediaStore and does not touch the shared locator
  /// index: the rebuild scan must not leave the app pointing at a different
  /// set of assets than [scanAlbum] would.
  Future<List<AssetEntity>> assetsInAlbums(Iterable<String> albumNames) async {
    final fixed = await fixedC2paAssets();
    if (!_permission.hasAccess) {
      await checkPermission();
      if (!_permission.hasAccess) return fixed;
    }
    final wanted = {
      for (final name in albumNames)
        if (name.trim().isNotEmpty) name.trim().toLowerCase(),
    };
    if (wanted.isEmpty) return fixed;
    try {
      final paths = await PhotoManager.getAssetPathList(
        type: RequestType.common,
        hasAll: false,
        filterOption: FilterOptionGroup(
          imageOption: const FilterOption(needTitle: true),
          videoOption: const FilterOption(needTitle: true),
        ),
      );
      final assets = <AssetEntity>[];
      final seen = <String>{};
      for (final path in paths) {
        if (path.isAll) continue;
        if (!wanted.contains(path.name.trim().toLowerCase())) continue;
        final count = await path.assetCountAsync;
        if (count <= 0) continue;
        final list = await path.getAssetListRange(start: 0, end: count);
        for (final asset in list) {
          if (seen.add(asset.id)) assets.add(asset);
        }
      }
      return unionMedia(assets, fixed);
    } catch (e) {
      debugPrint('assetsInAlbums error: $e');
      return fixed;
    }
  }

  /// Every media item on the device (explicit "全部相册" rebuild only).
  Future<List<AssetEntity>> allImages() async {
    final fixed = await fixedC2paAssets();
    if (!_permission.hasAccess) {
      await checkPermission();
      if (!_permission.hasAccess) return fixed;
    }
    try {
      final paths = await PhotoManager.getAssetPathList(
        type: RequestType.common,
        hasAll: true,
        filterOption: FilterOptionGroup(
          imageOption: const FilterOption(needTitle: true),
          videoOption: const FilterOption(needTitle: true),
        ),
      );
      for (final path in paths) {
        if (path.isAll) {
          final count = await path.assetCountAsync;
          if (count <= 0) return fixed;
          return unionMedia(await path.getAssetListRange(start: 0, end: count), fixed);
        }
      }
    } catch (e) {
      debugPrint('allImages error: $e');
    }
    return fixed;
  }
}
