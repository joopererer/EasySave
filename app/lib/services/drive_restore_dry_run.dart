import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../core/dev_log.dart';
import '../metadata/metadata_service.dart';
import 'drive_backup_state.dart';
import 'drive_upload_service.dart';
import 'history_db.dart';
import 'media_header_service.dart';
import 'settings.dart';
import 'site_registry.dart';

/// Read-only representation of one file entry parsed from Drive `posts/*.json`.
class DryRunCloudPostFile {
  const DryRunCloudPostFile({
    required this.itemIndex,
    required this.role,
    required this.assetId,
    required this.driveFileId,
    required this.fileName,
    required this.mime,
    required this.size,
    this.md5,
    this.localDeleted = false,
  });

  final int itemIndex;
  final String role;
  final String assetId;
  final String driveFileId;
  final String fileName;
  final String mime;
  final int size;
  final String? md5;
  final bool localDeleted;

  factory DryRunCloudPostFile.fromMap(Map<String, dynamic> map) {
    return DryRunCloudPostFile(
      itemIndex: (map['itemIndex'] as num?)?.toInt() ?? 1,
      role: (map['role'] as String?)?.trim().isNotEmpty == true
          ? (map['role'] as String).trim()
          : 'main',
      assetId: (map['assetId'] as String?)?.trim() ?? '',
      driveFileId: (map['driveFileId'] as String?)?.trim() ?? '',
      fileName: (map['fileName'] as String?)?.trim() ?? '',
      mime: (map['mime'] as String?)?.trim() ?? 'application/octet-stream',
      size: (map['size'] as num?)?.toInt() ?? 0,
      md5: (map['md5'] as String?)?.trim().isNotEmpty == true
          ? (map['md5'] as String).trim()
          : null,
      localDeleted: map['localDeleted'] == true,
    );
  }
}

/// Read-only representation of one post parsed from Drive `posts/*.json`.
class DryRunCloudPost {
  const DryRunCloudPost({
    required this.driveFileId,
    required this.platform,
    required this.postId,
    required this.files,
    this.localDeleted = false,
    this.downloadedAt = 0,
  });

  final String driveFileId;
  final String platform;
  final String postId;
  final List<DryRunCloudPostFile> files;
  final bool localDeleted;
  final int downloadedAt;

  String get postKey => '${normalizePlatform(platform)}:$postId';

  static String normalizePlatform(String raw) {
    final lower = raw.trim().toLowerCase();
    return SiteRegistry.current.byId(lower)?.id ?? lower;
  }

  static DryRunCloudPost? tryParse({
    required String driveFileId,
    required String rawJson,
  }) {
    try {
      final decoded = jsonDecode(rawJson);
      if (decoded is! Map) return null;
      final map = Map<String, dynamic>.from(decoded);
      final platform = normalizePlatform(map['platform']?.toString() ?? '');
      final postId = (map['postId']?.toString() ?? '').trim();
      if (platform.isEmpty || postId.isEmpty) return null;
      final rawFiles = map['files'];
      final files = <DryRunCloudPostFile>[];
      if (rawFiles is List) {
        for (final item in rawFiles) {
          if (item is Map) {
            files.add(DryRunCloudPostFile.fromMap(Map<String, dynamic>.from(item)));
          }
        }
      }
      return DryRunCloudPost(
        driveFileId: driveFileId,
        platform: platform,
        postId: postId,
        files: files,
        localDeleted: map['localDeleted'] == true,
        downloadedAt: (map['downloadedAt'] as num?)?.toInt() ?? 0,
      );
    } catch (_) {
      return null;
    }
  }
}

/// Read-only representation of a `kind=media` file listed from Drive.
class DryRunCloudMedia {
  const DryRunCloudMedia({
    required this.assetId,
    required this.fileId,
    required this.size,
    this.md5Checksum,
    required this.platform,
    required this.postId,
    required this.itemIndex,
    required this.role,
  });

  final String assetId;
  final String fileId;
  final int size;
  final String? md5Checksum;
  final String platform;
  final String postId;
  final int itemIndex;
  final String role;

  factory DryRunCloudMedia.fromMap(Map<Object?, Object?> map) {
    final assetId = (map['assetId']?.toString() ?? '').trim();
    var platform = DryRunCloudPost.normalizePlatform(map['platform']?.toString() ?? '');
    var postId = (map['postId']?.toString() ?? '').trim();
    var itemIndex = (map['itemIndex'] as num?)?.toInt() ?? 1;
    var role = (map['role']?.toString() ?? '').trim();

    if (platform.isEmpty || postId.isEmpty) {
      final parsed = DriveBackupCoordinator.parseAssetId(assetId);
      if (parsed != null) {
        if (platform.isEmpty) platform = DryRunCloudPost.normalizePlatform(parsed.platform);
        if (postId.isEmpty) postId = parsed.postId;
        itemIndex = parsed.itemIndex;
        if (role.isEmpty) role = parsed.role;
      }
    }
    if (role.isEmpty) role = 'main';

    return DryRunCloudMedia(
      assetId: assetId,
      fileId: (map['fileId']?.toString() ?? '').trim(),
      size: (map['size'] as num?)?.toInt() ?? 0,
      md5Checksum: (map['md5Checksum']?.toString() ?? '').trim().isNotEmpty
          ? (map['md5Checksum']?.toString() ?? '').trim()
          : null,
      platform: platform,
      postId: postId,
      itemIndex: itemIndex,
      role: role,
    );
  }
}

/// Read-only gallery item indexed from MediaStore (`savedMediaIndex`).
class DryRunGalleryAsset {
  const DryRunGalleryAsset({
    required this.id,
    required this.title,
    required this.size,
    required this.isVideo,
  });

  final String id;
  final String title;
  final int size;
  final bool isVideo;

  factory DryRunGalleryAsset.fromMap(Map<Object?, Object?> map) {
    return DryRunGalleryAsset(
      id: (map['id']?.toString() ?? '').trim(),
      title: (map['title']?.toString() ?? '').trim(),
      size: (map['size'] as num?)?.toInt() ?? 0,
      isVideo: map['type']?.toString() == 'video',
    );
  }
}

/// Statistics produced by the read-only restore dry-run.
class RestoreDryRunResult {
  const RestoreDryRunResult({
    required this.postsCloud,
    required this.postsLocal,
    required this.postsNew,
    required this.postsLocalDeleted,
    required this.filesCloud,
    required this.filesInGallery,
    required this.filesCloudOnly,
    required this.filesOrphan,
    required this.bytesToDownload,
    this.elapsedMs = 0,
    this.galleryPermission = 'unknown',
    this.parseErrors = 0,
    this.syncMode = '',
    this.fetchedCount = 0,
    this.cachedCount = 0,
  });

  final int postsCloud;
  final int postsLocal;
  final int postsNew;
  final int postsLocalDeleted;
  final int filesCloud;
  final int filesInGallery;
  final int filesCloudOnly;
  final int filesOrphan;
  final int bytesToDownload;
  final int elapsedMs;
  final String galleryPermission;
  final int parseErrors;
  final String syncMode;
  final int fetchedCount;
  final int cachedCount;

  String toLogLine() =>
      '[DRIVE] restore_dryrun '
      'posts_cloud=$postsCloud '
      'posts_local=$postsLocal '
      'posts_new=$postsNew '
      'posts_local_deleted=$postsLocalDeleted '
      'files_cloud=$filesCloud '
      'files_in_gallery=$filesInGallery '
      'files_cloud_only=$filesCloudOnly '
      'files_orphan=$filesOrphan '
      'bytes_to_download=$bytesToDownload';
}

/// Pure, strictly read-only comparison engine for v1.15 restore dry-run.
Future<RestoreDryRunResult> computeRestoreDryRun({
  required List<DryRunCloudPost> cloudPosts,
  required List<DryRunCloudMedia> cloudMedia,
  required List<HistoryRecord> localRecords,
  required List<DryRunGalleryAsset> galleryAssets,
  Set<String> sidecarNamesLower = const {},
  Future<XmpProvenance?> Function(DryRunGalleryAsset asset)? readProvenance,
  Future<String?> Function(DryRunGalleryAsset asset)? readMd5,
  int elapsedMs = 0,
  String galleryPermission = 'unknown',
  int parseErrors = 0,
  List<String>? orphanLogs,
}) async {
  // 1. Index local history_db (active vs soft-deleted) without mutating anything.
  final activeLocalByKey = <String, HistoryRecord>{};
  final deletedLocalByKey = <String, HistoryRecord>{};
  for (final r in localRecords) {
    final key = '${DryRunCloudPost.normalizePlatform(r.platform)}:${r.postId.trim()}';
    if (r.isDeleted) {
      deletedLocalByKey.putIfAbsent(key, () => r);
    } else {
      activeLocalByKey.putIfAbsent(key, () => r);
    }
  }
  final postsLocal = activeLocalByKey.length;

  // 2. Deduplicate cloud posts by normalized postKey.
  final cloudPostByKey = <String, DryRunCloudPost>{};
  for (final cp in cloudPosts) {
    cloudPostByKey.putIfAbsent(cp.postKey, () => cp);
  }
  final dedupedCloudPosts = cloudPostByKey.values.toList();
  final postsCloud = dedupedCloudPosts.length;

  var postsNew = 0;
  var postsLocalDeleted = 0;
  final postFileByDriveId = <String, (DryRunCloudPost, DryRunCloudPostFile)>{};
  final postFileByAssetId = <String, (DryRunCloudPost, DryRunCloudPostFile)>{};

  for (final cp in dedupedCloudPosts) {
    final activeLocal = activeLocalByKey[cp.postKey];
    final deletedLocal = deletedLocalByKey[cp.postKey];
    final allFilesDeletedInJson =
        cp.files.isNotEmpty && cp.files.every((f) => f.localDeleted);
    final isLocalDeleted = cp.localDeleted ||
        allFilesDeletedInJson ||
        (activeLocal == null && deletedLocal != null);

    if (isLocalDeleted) {
      postsLocalDeleted++;
    } else if (activeLocal == null) {
      postsNew++;
    }

    for (final pf in cp.files) {
      if (pf.driveFileId.isNotEmpty) {
        postFileByDriveId.putIfAbsent(pf.driveFileId, () => (cp, pf));
      }
      if (pf.assetId.isNotEmpty) {
        postFileByAssetId.putIfAbsent(pf.assetId, () => (cp, pf));
      }
    }
  }

  // 3. Build read-only gallery indices.
  final galleryById = <String, DryRunGalleryAsset>{};
  final galleryBySize = <int, List<DryRunGalleryAsset>>{};
  final galleryByTitleLower = <String, List<DryRunGalleryAsset>>{};
  for (final ga in galleryAssets) {
    if (ga.id.isNotEmpty) galleryById[ga.id] = ga;
    if (ga.size > 0) galleryBySize.putIfAbsent(ga.size, () => []).add(ga);
    final t = ga.title.toLowerCase();
    if (t.isNotEmpty) galleryByTitleLower.putIfAbsent(t, () => []).add(ga);
  }

  final provCache = <String, XmpProvenance?>{};
  final md5Cache = <String, String?>{};

  Future<XmpProvenance?> getProv(DryRunGalleryAsset ga) async {
    if (readProvenance == null) return null;
    if (provCache.containsKey(ga.id)) return provCache[ga.id];
    final res = await readProvenance(ga);
    provCache[ga.id] = res;
    return res;
  }

  Future<String?> getMd5(DryRunGalleryAsset ga) async {
    if (readMd5 == null) return null;
    if (md5Cache.containsKey(ga.id)) return md5Cache[ga.id];
    final res = await readMd5(ga);
    md5Cache[ga.id] = res;
    return res;
  }

  bool roleMatchesAsset(String role, DryRunGalleryAsset ga, String mime) {
    if (role == 'live_video') return ga.isVideo;
    if (mime.startsWith('video/')) return ga.isVideo;
    if (mime.startsWith('image/')) return !ga.isVideo;
    return true;
  }

  bool md5Matches(String? a, String? b) {
    if (a == null || b == null) return false;
    final cleanA = a.trim().toLowerCase();
    final cleanB = b.trim().toLowerCase();
    return cleanA.isNotEmpty && cleanA == cleanB;
  }

  Future<bool> isCloudMediaInGallery(
    DryRunCloudMedia cm,
    DryRunCloudPost cp,
    DryRunCloudPostFile pf,
  ) async {
    final expectedMd5 = cm.md5Checksum ?? pf.md5;
    final expectedSize = cm.size > 0 ? cm.size : pf.size;

    if (cm.role == 'xmp') {
      if (pf.fileName.isNotEmpty &&
          sidecarNamesLower.contains(pf.fileName.toLowerCase())) {
        return true;
      }
      // Also check <mainDisplayName>.xmp if the main file of the same itemIndex
      // is already located via active history_db.
      final activeLocal = activeLocalByKey[cp.postKey];
      if (activeLocal != null) {
        for (final hf in activeLocal.files) {
          if (hf.itemIndex == cm.itemIndex &&
              hf.status == FileStatus.found &&
              hf.mediaId != null) {
            final ga = galleryById[hf.mediaId!];
            final baseName = ga?.title.isNotEmpty == true ? ga!.title : hf.filename;
            if (baseName.isNotEmpty &&
                sidecarNamesLower.contains('${baseName.toLowerCase()}.xmp')) {
              return true;
            }
          }
        }
      }
      return false;
    }

    // L1: Match against active local history_db + verified gallery presence.
    final activeLocal = activeLocalByKey[cp.postKey];
    if (activeLocal != null) {
      HistoryFile? matchedRow;
      for (final hf in activeLocal.files) {
        if (hf.status != FileStatus.found) continue;
        if (hf.itemIndex != cm.itemIndex) continue;
        final id = hf.mediaId?.trim() ?? '';
        if (id.isEmpty) continue;
        if (cm.role == 'live_video') {
          if (!hf.isImage) {
            matchedRow = hf;
            break;
          }
        } else {
          if (hf.isImage || matchedRow == null) {
            matchedRow = hf;
            if (hf.isImage) break;
          }
        }
      }
      if (matchedRow != null) {
        final ga = galleryById[matchedRow.mediaId!.trim()];
        if (ga != null) {
          if (matchedRow.md5 != null && expectedMd5 != null) {
            if (md5Matches(matchedRow.md5, expectedMd5)) return true;
          } else if (expectedSize > 0 && ga.size == expectedSize) {
            return true;
          } else if (expectedMd5 != null) {
            final computed = await getMd5(ga);
            if (md5Matches(computed, expectedMd5)) return true;
          } else {
            return true;
          }
        }
      }
    }

    // L2 & L3: Direct gallery match by provenance XMP or exact size + MD5.
    final candidates = <DryRunGalleryAsset>[];
    if (expectedSize > 0 && galleryBySize.containsKey(expectedSize)) {
      candidates.addAll(galleryBySize[expectedSize]!);
    } else if (pf.fileName.isNotEmpty &&
        galleryByTitleLower.containsKey(pf.fileName.toLowerCase())) {
      candidates.addAll(galleryByTitleLower[pf.fileName.toLowerCase()]!);
    }

    for (final ga in candidates) {
      if (!roleMatchesAsset(cm.role, ga, pf.mime)) continue;
      // L2: Provenance header check
      final prov = await getProv(ga);
      if (prov != null) {
        final provPlatform = DryRunCloudPost.normalizePlatform(prov.platform ?? '');
        final provSourceId = (prov.sourceId ?? '').trim();
        if (provPlatform == cp.platform &&
            provSourceId == cp.postId &&
            prov.itemIndex == cm.itemIndex) {
          if (expectedSize <= 0 || ga.size == expectedSize) {
            return true;
          }
        }
      }
      // L3: Exact size + MD5 check (covers videos/GIF/HEIC without XMP)
      if (expectedMd5 != null && (expectedSize <= 0 || ga.size == expectedSize)) {
        final computed = await getMd5(ga);
        if (md5Matches(computed, expectedMd5)) return true;
      }
    }

    return false;
  }

  var filesInGallery = 0;
  var filesCloudOnly = 0;
  var filesOrphan = 0;
  var bytesToDownload = 0;

  for (final cm in cloudMedia) {
    final ref = postFileByDriveId[cm.fileId] ?? postFileByAssetId[cm.assetId];
    if (ref == null) {
      filesOrphan++;
      if (orphanLogs != null) {
        final parsed = DriveBackupCoordinator.parseAssetId(cm.assetId);
        final String reason;
        if (parsed == null) {
          reason = 'bad_asset_id';
        } else {
          final key =
              '${DryRunCloudPost.normalizePlatform(parsed.platform)}:${parsed.postId.trim()}';
          reason = cloudPostByKey.containsKey(key) ? 'no_item' : 'no_post';
        }
        final platform = cm.platform.isNotEmpty
            ? DryRunCloudPost.normalizePlatform(cm.platform)
            : (parsed != null
                  ? DryRunCloudPost.normalizePlatform(parsed.platform)
                  : '');
        final postId = cm.postId.isNotEmpty
            ? cm.postId.trim()
            : (parsed?.postId.trim() ?? '');
        final assetHash = sha256
            .convert(utf8.encode(cm.assetId))
            .bytes
            .take(4)
            .map((b) => b.toRadixString(16).padLeft(2, '0'))
            .join();
        orphanLogs.add(
          '[DRIVE] restore_dryrun_orphan asset=$assetHash '
          'platform=$platform postId=${DevLog.shortHash(postId)} reason=$reason',
        );
      }
      continue;
    }
    final (cp, pf) = ref;
    final inGallery = await isCloudMediaInGallery(cm, cp, pf);
    if (inGallery) {
      filesInGallery++;
    } else {
      filesCloudOnly++;
      final bytes = cm.size > 0 ? cm.size : pf.size;
      if (bytes > 0) bytesToDownload += bytes;
    }
  }

  return RestoreDryRunResult(
    postsCloud: postsCloud,
    postsLocal: postsLocal,
    postsNew: postsNew,
    postsLocalDeleted: postsLocalDeleted,
    filesCloud: cloudMedia.length,
    filesInGallery: filesInGallery,
    filesCloudOnly: filesCloudOnly,
    filesOrphan: filesOrphan,
    bytesToDownload: bytesToDownload,
    elapsedMs: elapsedMs,
    galleryPermission: galleryPermission,
    parseErrors: parseErrors,
  );
}

/// Orchestrates the strictly read-only restore dry-run for Developer Options.
class DriveRestoreDryRunService {
  DriveRestoreDryRunService._();

  static const MethodChannel _mediaChannel = MethodChannel('easysave/media');

  @visibleForTesting
  static Future<Map<String, dynamic>> Function()? snapshotFetcherForTesting;

  @visibleForTesting
  static Future<List<HistoryRecord>> Function()? localRecordsLoaderForTesting;

  @visibleForTesting
  static Future<({String permission, List<DryRunGalleryAsset> assets, Set<String> sidecars})>
      Function()? galleryLoaderForTesting;

  @visibleForTesting
  static Future<XmpProvenance?> Function(DryRunGalleryAsset asset)?
      provenanceReaderForTesting;

  @visibleForTesting
  static Future<String?> Function(DryRunGalleryAsset asset)? md5ReaderForTesting;

  static Future<RestoreDryRunResult> run({
    void Function(CatalogSyncProgress progress)? onProgress,
  }) async {
    final sw = Stopwatch()..start();
    onProgress?.call(const CatalogSyncProgress(stage: 'listing'));

    StreamSubscription<CatalogSyncProgress>? progressSub;
    if (onProgress != null && snapshotFetcherForTesting == null) {
      try {
        if (await DriveUploadService.nativeAvailable()) {
          progressSub = DriveUploadService.catalogSyncEvents.listen(
            onProgress,
            onError: (_) {},
          );
        }
      } catch (_) {
        // Ignore in headless/test environments without the Drive EventChannel.
      }
    }

    // 1. Sync Drive posts/*.json and media file list via native cache channel.
    final Map<String, dynamic> snapshot;
    try {
      snapshot = await (snapshotFetcherForTesting?.call() ??
          DriveUploadService.syncRestoreCatalog());
    } finally {
      await progressSub?.cancel();
    }

    onProgress?.call(const CatalogSyncProgress(stage: 'comparing_local'));

    final syncMode = snapshot['mode']?.toString() ?? '';
    final fetchedCount = (snapshot['fetched'] as num?)?.toInt() ?? 0;
    final cachedCount = (snapshot['cached'] as num?)?.toInt() ?? 0;
    final rawPosts = snapshot['postJsons'] as List? ?? const [];
    final rawMedia = snapshot['mediaFiles'] as List? ?? const [];

    final cloudPosts = <DryRunCloudPost>[];
    var parseErrors = 0;
    for (final item in rawPosts) {
      if (item is! Map) continue;
      final driveFileId = item['driveFileId']?.toString() ?? '';
      final rawJson = item['json']?.toString() ?? '';
      final parsed = DryRunCloudPost.tryParse(
        driveFileId: driveFileId,
        rawJson: rawJson,
      );
      if (parsed != null) {
        cloudPosts.add(parsed);
      } else {
        parseErrors++;
      }
    }

    final cloudMedia = <DryRunCloudMedia>[
      for (final item in rawMedia)
        if (item is Map) DryRunCloudMedia.fromMap(item),
    ];

    // 2. Read local history_db (read-only, including is_deleted rows).
    final localRecords = await (localRecordsLoaderForTesting?.call() ??
        HistoryDb.instance().then((db) => db.getAllIncludingDeletedReadOnly()));

    // 3. Read local gallery index & sidecars (read-only).
    final gallery = await (galleryLoaderForTesting?.call() ?? _loadGalleryReadOnly());

    final orphanLogs = <String>[];
    final computed = await computeRestoreDryRun(
      cloudPosts: cloudPosts,
      cloudMedia: cloudMedia,
      localRecords: localRecords,
      galleryAssets: gallery.assets,
      sidecarNamesLower: gallery.sidecars,
      readProvenance: provenanceReaderForTesting ?? _readProvenanceReadOnly,
      readMd5: md5ReaderForTesting ?? _readMd5ReadOnly,
      elapsedMs: sw.elapsedMilliseconds,
      galleryPermission: gallery.permission,
      parseErrors: parseErrors,
      orphanLogs: orphanLogs,
    );
    for (final line in orphanLogs) {
      await DevLog.write('DRIVE', line);
    }
    final result = RestoreDryRunResult(
      postsCloud: computed.postsCloud,
      postsLocal: computed.postsLocal,
      postsNew: computed.postsNew,
      postsLocalDeleted: computed.postsLocalDeleted,
      filesCloud: computed.filesCloud,
      filesInGallery: computed.filesInGallery,
      filesCloudOnly: computed.filesCloudOnly,
      filesOrphan: computed.filesOrphan,
      bytesToDownload: computed.bytesToDownload,
      elapsedMs: computed.elapsedMs,
      galleryPermission: computed.galleryPermission,
      parseErrors: computed.parseErrors,
      syncMode: syncMode,
      fetchedCount: fetchedCount,
      cachedCount: cachedCount,
    );

    await DevLog.write('DRIVE', result.toLogLine());
    return result;
  }

  static Future<({String permission, List<DryRunGalleryAsset> assets, Set<String> sidecars})>
      loadGalleryReadOnly() => _loadGalleryReadOnly();

  static Future<XmpProvenance?> readProvenanceReadOnly(DryRunGalleryAsset asset) =>
      _readProvenanceReadOnly(asset);

  static Future<String?> readMd5ReadOnly(DryRunGalleryAsset asset) =>
      _readMd5ReadOnly(asset);

  static Future<({String permission, List<DryRunGalleryAsset> assets, Set<String> sidecars})>
      _loadGalleryReadOnly() async {
    final settings = await AppSettings.load();
    final albums = [
      for (final name in settings.effectiveAlbumNames)
        if (name.trim().isNotEmpty) name.trim(),
    ];
    final raw = await _mediaChannel.invokeMapMethod<Object?, Object?>(
      'savedMediaIndex',
      {'albums': albums},
    );
    final permission = raw?['permission']?.toString() ?? 'unknown';
    final assets = <DryRunGalleryAsset>[
      for (final item in (raw?['items'] as List? ?? const []))
        if (item is Map) DryRunGalleryAsset.fromMap(item),
    ];

    final sidecars = <String>{};
    try {
      final rawSidecars = await _mediaChannel.invokeListMethod<Object?>('listSidecars');
      for (final item in rawSidecars ?? const []) {
        if (item is Map) {
          final name = item['displayName']?.toString().trim().toLowerCase() ?? '';
          if (name.isNotEmpty) sidecars.add(name);
        }
      }
    } catch (_) {
      // Sidecar listing unavailable on older API or unit tests.
    }

    return (permission: permission, assets: assets, sidecars: sidecars);
  }

  static Future<XmpProvenance?> _readProvenanceReadOnly(DryRunGalleryAsset asset) async {
    if (asset.id.isEmpty) return null;
    try {
      final mime = asset.isVideo ? 'video/mp4' : 'image/jpeg';
      final bytes = await MediaHeaderService.readHeader(asset.id, mime);
      if (bytes.isEmpty) return null;
      return MetadataService.readProvenanceFromBytes(bytes);
    } catch (_) {
      return null;
    }
  }

  static Future<String?> _readMd5ReadOnly(DryRunGalleryAsset asset) async {
    if (asset.id.isEmpty) return null;
    try {
      return await _mediaChannel.invokeMethod<String>(
        'mediaMd5',
        {'id': asset.id},
      );
    } catch (_) {
      return null;
    }
  }
}
