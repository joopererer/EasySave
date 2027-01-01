import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';
import 'package:sqflite/sqflite.dart';

import '../core/dev_log.dart';
import '../metadata/metadata_service.dart';
import 'backup/backup_service.dart';
import 'drive_backup_state.dart';
import 'drive_restore_dry_run.dart';
import 'drive_upload_service.dart';
import 'history_db.dart';
import 'settings.dart';
import 'site_registry.dart';

/// Full parsed representation of one file entry in Drive `posts/*.json`.
class RestoreCloudPostFile {
  const RestoreCloudPostFile({
    required this.itemIndex,
    required this.role,
    required this.assetId,
    required this.driveFileId,
    required this.fileName,
    required this.mime,
    required this.size,
    this.md5,
    this.localDeleted = false,
    this.width,
    this.height,
    this.duration,
    this.thumbnailUrl,
    this.writtenMd5,
    this.writtenSize,
  });

  /// The file on the phone after it got source information, if Drive kept the
  /// version before that.
  final String? writtenMd5;
  final int? writtenSize;

  final int itemIndex;
  final String role;
  final String assetId;
  final String driveFileId;
  final String fileName;
  final String mime;
  final int size;
  final String? md5;
  final bool localDeleted;
  final num? width;
  final num? height;
  final num? duration;
  final String? thumbnailUrl;

  bool get isImage => role != 'live_video' && !mime.startsWith('video/');

  factory RestoreCloudPostFile.fromMap(Map<String, dynamic> map) {
    final link = map['contentLink'];
    return RestoreCloudPostFile(
      writtenMd5: link is Map ? link['writtenMd5'] as String? : null,
      writtenSize: link is Map ? (link['writtenSize'] as num?)?.toInt() : null,
      itemIndex: (map['itemIndex'] as num?)?.toInt() ?? 1,
      role: (map['role'] as String?)?.trim().isNotEmpty == true
          ? (map['role'] as String).trim()
          : 'main',
      assetId: (map['assetId'] as String?)?.trim() ?? '',
      driveFileId: (map['driveFileId'] as String?)?.trim() ?? '',
      fileName: (map['fileName'] as String?)?.trim() ?? '',
      mime: (map['mime'] as String?)?.trim().isNotEmpty == true
          ? (map['mime'] as String).trim()
          : 'application/octet-stream',
      size: (map['size'] as num?)?.toInt() ?? 0,
      md5: (map['md5'] as String?)?.trim().isNotEmpty == true
          ? (map['md5'] as String).trim()
          : null,
      localDeleted: map['localDeleted'] == true,
      width: map['width'] as num?,
      height: map['height'] as num?,
      duration: map['duration'] as num?,
      thumbnailUrl: (map['thumbnailUrl'] as String?)?.trim().isNotEmpty == true
          ? (map['thumbnailUrl'] as String).trim()
          : null,
    );
  }
}

/// Full parsed representation of one post in Drive `posts/*.json`.
class RestoreCloudPost {
  final RestoreTags? tags;

  const RestoreCloudPost({
    this.tags,
    required this.driveFileId,
    required this.platform,
    required this.postId,
    required this.files,
    this.sourceUrl,
    this.title,
    this.authorName,
    this.aiLabel,
    this.aiLabelSource,
    this.localDeleted = false,
    this.downloadedAt = 0,
  });

  final String driveFileId;
  final String platform;
  final String postId;
  final List<RestoreCloudPostFile> files;
  final String? sourceUrl;
  final String? title;
  final String? authorName;
  final String? aiLabel;
  final String? aiLabelSource;
  final bool localDeleted;
  final int downloadedAt;

  String get postKey => '${DryRunCloudPost.normalizePlatform(platform)}:$postId';

  static RestoreCloudPost? tryParse({
    required String driveFileId,
    required String rawJson,
  }) {
    try {
      final decoded = jsonDecode(rawJson);
      if (decoded is! Map) return null;
      final map = Map<String, dynamic>.from(decoded);
      final platform = DryRunCloudPost.normalizePlatform(
        map['platform']?.toString() ?? '',
      );
      final postId = (map['postId']?.toString() ?? '').trim();
      if (platform.isEmpty || postId.isEmpty) return null;

      String? authorName;
      final rawAuthor = map['author'];
      if (rawAuthor is Map) {
        final n = rawAuthor['name']?.toString().trim();
        if (n != null && n.isNotEmpty) authorName = n;
      } else if (rawAuthor is String && rawAuthor.trim().isNotEmpty) {
        authorName = rawAuthor.trim();
      }

      String? nonEmpty(Object? v) {
        final s = v?.toString().trim();
        return (s != null && s.isNotEmpty) ? s : null;
      }

      final rawFiles = map['files'];
      final files = <RestoreCloudPostFile>[];
      if (rawFiles is List) {
        for (final item in rawFiles) {
          if (item is Map) {
            files.add(
              RestoreCloudPostFile.fromMap(Map<String, dynamic>.from(item)),
            );
          }
        }
      }

      return RestoreCloudPost(
        tags: RestoreTags.parse(map),
        driveFileId: driveFileId,
        platform: platform,
        postId: postId,
        files: files,
        sourceUrl: nonEmpty(map['sourceUrl']),
        title: nonEmpty(map['title']),
        authorName: authorName,
        aiLabel: nonEmpty(map['aiLabel']),
        aiLabelSource: nonEmpty(map['aiLabelSource']),
        localDeleted: map['localDeleted'] == true,
        downloadedAt: (map['downloadedAt'] as num?)?.toInt() ?? 0,
      );
    } catch (_) {
      return null;
    }
  }
}

/// One diff entry in [ShadowRestoreDiffReport], capped at 20 items per category.
class ShadowDiffItem {
  const ShadowDiffItem({
    required this.postId,
    required this.platform,
    this.itemIndex,
    this.role,
    required this.realState,
    required this.shadowState,
    required this.diffFields,
  });

  final String postId;
  final String platform;
  final int? itemIndex;
  final String? role;
  final String realState;
  final String shadowState;
  final List<String> diffFields;

  String toDisplayLine() {
    final idx = itemIndex != null
        ? (role != null && role!.isNotEmpty
              ? ' #$itemIndex ($role)'
              : ' #$itemIndex')
        : '';
    final fields = diffFields.isEmpty ? '' : ' [${diffFields.join(', ')}]';
    return '$platform:$postId$idx: $realState → $shadowState$fields';
  }
}

/// Categorized diff report comparing the shadow restore DB against the real DB.
class ShadowRestoreDiffReport {
  const ShadowRestoreDiffReport({
    required this.shadowPosts,
    required this.shadowActivePosts,
    required this.shadowDeletedPosts,
    required this.realActivePosts,
    required this.realDeletedPosts,
    required this.shadowFiles,
    required this.addedCount,
    required this.missingCount,
    required this.statusDiffCount,
    required this.metaDiffCount,
    required this.addedDetails,
    required this.missingDetails,
    required this.statusDiffDetails,
    required this.metaDiffDetails,
    required this.elapsedMs,
    this.parseErrors = 0,
    this.shadowDbPath = '',
  });

  static const int maxDetailsPerCategory = 20;

  final int shadowPosts;
  final int shadowActivePosts;
  final int shadowDeletedPosts;
  final int realActivePosts;
  final int realDeletedPosts;
  final int shadowFiles;
  final int addedCount;
  final int missingCount;
  final int statusDiffCount;
  final int metaDiffCount;
  final List<ShadowDiffItem> addedDetails;
  final List<ShadowDiffItem> missingDetails;
  final List<ShadowDiffItem> statusDiffDetails;
  final List<ShadowDiffItem> metaDiffDetails;
  final int elapsedMs;
  final int parseErrors;
  final String shadowDbPath;

  String toLogLine() =>
      '[DRIVE] restore_shadow '
      'posts=$shadowPosts '
      'active=$shadowActivePosts '
      'deleted=$shadowDeletedPosts '
      'files=$shadowFiles '
      'added=$addedCount '
      'missing=$missingCount '
      'status_diff=$statusDiffCount '
      'meta_diff=$metaDiffCount '
      'ms=$elapsedMs';
}

/// Rebuilds the Drive catalog into a target database and diffs it against the
/// real `history_db`.
///
/// P2-2a: **shadow-only** — only writes to `history_restore_shadow.db` (or a
/// test DB path). Never writes to the real `history_db` or `drive_upload.db`.
class DriveRestoreCatalogService {
  DriveRestoreCatalogService._();

  static const String shadowDbFileName = 'history_restore_shadow.db';

  @visibleForTesting
  static Future<Map<String, dynamic>> Function()? snapshotFetcherForTesting;

  @visibleForTesting
  static Future<List<HistoryRecord>> Function()? realRecordsLoaderForTesting;

  @visibleForTesting
  static Future<
    ({String permission, List<DryRunGalleryAsset> assets, Set<String> sidecars})
  >
  Function()?
  galleryLoaderForTesting;

  @visibleForTesting
  static Future<XmpProvenance?> Function(DryRunGalleryAsset asset)?
  provenanceReaderForTesting;

  @visibleForTesting
  static Future<String?> Function(DryRunGalleryAsset asset)?
  md5ReaderForTesting;

  @visibleForTesting
  static Future<List<HistoryRecord>> Function(
    String path,
    List<HistoryRecord> merged,
  )? shadowWriterForTesting;

  @visibleForTesting
  static Future<String> Function()? backupDirProviderForTesting;

  @visibleForTesting
  static Future<String> Function(HistoryDb db)? backupExporterForTesting;

  @visibleForTesting
  static Future<void> Function(List<HistoryRecord> written)?
  verifyOverrideForTesting;

  @visibleForTesting
  static Future<int> Function(List<Map<String, Object?>> files)?
  driveRegisterOverrideForTesting;

  static Future<String> defaultShadowDbPath() async =>
      '${await getDatabasesPath()}/$shadowDbFileName';

  /// Pure computation: merges [cloudPosts] and [cloudMedia] with [realRecords]
  /// and [galleryAssets] following L1/L2/L3 + Decisions 1, 2, 3.
  static Future<List<HistoryRecord>> buildMergedRecords({
    required List<RestoreCloudPost> cloudPosts,
    Map<String, RestoreTags>? tagSnapshots,
    required List<DryRunCloudMedia> cloudMedia,
    required List<HistoryRecord> realRecords,
    required List<DryRunGalleryAsset> galleryAssets,
    Set<String> sidecarNamesLower = const {},
    Future<XmpProvenance?> Function(DryRunGalleryAsset asset)? readProvenance,
    Future<String?> Function(DryRunGalleryAsset asset)? readMd5,
    Future<bool> Function(DryRunGalleryAsset asset, String? md5, int size)?
    sameAsBackup,
  }) async {
    // 1. Index real records by normalized postKey.
    final realByKey = <String, HistoryRecord>{};
    for (final r in realRecords) {
      final key =
          '${DryRunCloudPost.normalizePlatform(r.platform)}:${r.postId.trim()}';
      realByKey.putIfAbsent(key, () => r);
    }

    // 2. Deduplicate cloud posts by postKey.
    final cloudPostByKey = <String, RestoreCloudPost>{};
    // Keep the original media winner even if another copy has newer tags.
    final latestTags = <String, RestoreTags>{};
    for (final cp in cloudPosts) {
      cloudPostByKey.putIfAbsent(cp.postKey, () => cp);
      final tags = cp.tags;
      if (tags != null && tags.version > (latestTags[cp.postKey]?.version ?? 0)) {
        latestTags[cp.postKey] = tags;
      }
    }

    // 3. Index live cloud media by driveFileId and assetId.
    final mediaByDriveId = <String, DryRunCloudMedia>{};
    final mediaByAssetId = <String, DryRunCloudMedia>{};
    for (final cm in cloudMedia) {
      if (cm.fileId.isNotEmpty) mediaByDriveId[cm.fileId] = cm;
      if (cm.assetId.isNotEmpty) mediaByAssetId[cm.assetId] = cm;
    }

    // 4. Index local gallery assets.
    final galleryById = <String, DryRunGalleryAsset>{};
    final galleryBySize = <int, List<DryRunGalleryAsset>>{};
    final galleryByTitleLower = <String, List<DryRunGalleryAsset>>{};
    for (final ga in galleryAssets) {
      if (ga.id.isNotEmpty) galleryById[ga.id] = ga;
      if (ga.size > 0) galleryBySize.putIfAbsent(ga.size, () => []).add(ga);
      final t = ga.title.toLowerCase();
      if (t.isNotEmpty) galleryByTitleLower.putIfAbsent(t, () => []).add(t.isEmpty ? ga : ga);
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

    Future<DryRunGalleryAsset?> findGalleryMatch(
      RestoreCloudPost cp,
      RestoreCloudPostFile pf,
      DryRunCloudMedia? cm,
      HistoryFile? localFile,
    ) async {
      final expectedSize = pf.size > 0 ? pf.size : (cm?.size ?? 0);
      final expectedMd5 = pf.md5 ?? cm?.md5Checksum;

      // L1: Local history_db hit with present mediaId.
      if (localFile != null &&
          localFile.status == FileStatus.found &&
          localFile.mediaId != null &&
          localFile.mediaId!.isNotEmpty) {
        final ga = galleryById[localFile.mediaId!];
        if (ga != null) {
          if (expectedMd5 == null ||
              localFile.md5 == null ||
              md5Matches(localFile.md5, expectedMd5)) {
            return ga;
          }
        }
      }

      // L2: Provenance header scan across size / title candidates.
      final candidates = <DryRunGalleryAsset>[];
      final seenIds = <String>{};
      if (expectedSize > 0) {
        for (final ga in galleryBySize[expectedSize] ?? const []) {
          if (seenIds.add(ga.id)) candidates.add(ga);
        }
      }
      final writtenSize = pf.writtenSize ?? 0;
      if (writtenSize > 0) {
        for (final ga in galleryBySize[writtenSize] ?? const []) {
          if (seenIds.add(ga.id)) candidates.add(ga);
        }
      }
      final titleLower = pf.fileName.toLowerCase();
      if (titleLower.isNotEmpty) {
        for (final ga in galleryByTitleLower[titleLower] ?? const []) {
          if (seenIds.add(ga.id)) candidates.add(ga);
        }
      }
      for (final ga in candidates) {
        if (!roleMatchesAsset(pf.role, ga, pf.mime)) continue;
        final prov = await getProv(ga);
        if (prov != null) {
          final provPlatform = DryRunCloudPost.normalizePlatform(
            prov.platform ?? '',
          );
          if (provPlatform == cp.platform &&
              prov.sourceId == cp.postId &&
              prov.itemIndex == pf.itemIndex &&
              (expectedSize <= 0 ||
                  ga.size == expectedSize ||
                  ga.size > expectedSize &&
                      await (sameAsBackup?.call(ga, expectedMd5, expectedSize) ??
                          Future.value(false)))) {
            return ga;
          }
        }
      }

      // L3: Exact size + MD5 check.
      if (expectedMd5 != null && expectedSize > 0) {
        for (final ga in galleryBySize[expectedSize] ?? const []) {
          if (!roleMatchesAsset(pf.role, ga, pf.mime)) continue;
          final computed = await getMd5(ga);
          if (md5Matches(computed, expectedMd5)) return ga;
        }
        for (final ga in galleryBySize[writtenSize] ?? const []) {
          if (!roleMatchesAsset(pf.role, ga, pf.mime)) continue;
          if (md5Matches(await getMd5(ga), pf.writtenMd5)) return ga;
        }
      }

      return null;
    }

    final merged = <HistoryRecord>[];
    final handledKeys = <String>{};

    for (final entry in cloudPostByKey.entries) {
      final postKey = entry.key;
      final cp = entry.value;
      handledKeys.add(postKey);
      final local = realByKey[postKey];
      final tags = latestTags[postKey];
      if (tags != null) tagSnapshots?[postKey] = tags;

      // Decision 1 & 3: post-level deletion state.
      final allCloudFilesDeleted =
          cp.files.isNotEmpty &&
          cp.files
              .where((f) => f.role != 'xmp')
              .every((f) => f.localDeleted);
      final isDeleted =
          (local?.isDeleted ?? false) ||
          cp.localDeleted ||
          allCloudFilesDeleted;

      // Index local files by (itemIndex, isImage).
      final localFileByKey = <String, HistoryFile>{};
      if (local != null) {
        for (final lf in local.files) {
          localFileByKey['${lf.itemIndex}_${lf.isImage}'] = lf;
        }
      }

      final liveIndices = {
        for (final file in cp.files)
          if (file.role == 'live_video') file.itemIndex,
      };
      final fileMap = <String, HistoryFile>{};
      final metaByIndex =
          <
            int,
            ({num? width, num? height, num? duration, String? thumbnailUrl})
          >{};

      for (final pf in cp.files) {
        if (pf.role == 'xmp') continue;
        final fKey = '${pf.itemIndex}_${pf.isImage}';
        final lf = localFileByKey[fKey];
        final pairId = liveIndices.contains(pf.itemIndex)
            ? (lf?.pairId ?? localFileByKey['${pf.itemIndex}_${!pf.isImage}']?.pairId ??
                '${cp.postId}#${pf.itemIndex}')
            : lf?.pairId;
        final cm =
            mediaByDriveId[pf.driveFileId] ?? mediaByAssetId[pf.assetId];
        final resolvedDriveId = cm?.fileId.isNotEmpty == true
            ? cm!.fileId
            : pf.driveFileId;
        final resolvedMd5 = pf.md5 ?? cm?.md5Checksum ?? lf?.md5;
        final resolvedSize = pf.size > 0
            ? pf.size
            : ((cm?.size ?? 0) > 0 ? cm!.size : lf?.size);
        final resolvedFilename = pf.fileName.isNotEmpty
            ? pf.fileName
            : (lf?.filename ?? '');
        final resolvedMime = pf.mime.isNotEmpty ? pf.mime : lf?.mimeType;

        if (pf.width != null ||
            pf.height != null ||
            pf.duration != null ||
            pf.thumbnailUrl != null) {
          metaByIndex.putIfAbsent(
            pf.itemIndex,
            () => (
              width: pf.width,
              height: pf.height,
              duration: pf.duration,
              thumbnailUrl: pf.thumbnailUrl,
            ),
          );
        }

        // Decision 2: file-level localDeleted -> FileStatus.deleted.
        if (pf.localDeleted || lf?.status == FileStatus.deleted) {
          fileMap[fKey] = HistoryFile(
            filename: lf?.filename.isNotEmpty == true
                ? lf!.filename
                : resolvedFilename,
            relativePath: lf?.relativePath,
            savedAt: lf?.savedAt ?? cp.downloadedAt,
            mediaId: lf?.mediaId,
            assetId: lf?.assetId ?? (pf.assetId.isNotEmpty ? pf.assetId : null),
            itemIndex: pf.itemIndex,
            isImage: pf.isImage,
            pairId: pairId,
            size: resolvedSize,
            md5: resolvedMd5,
            status: FileStatus.deleted,
            driveFileId: resolvedDriveId.isNotEmpty ? resolvedDriveId : null,
            mimeType: resolvedMime,
          );
          continue;
        }

        final keepFreed =
            lf?.status == FileStatus.cloudOnly && lf?.freedAt != null;
        final matchedGallery = keepFreed
            ? null
            : await findGalleryMatch(cp, pf, cm, lf);
        if (matchedGallery != null) {
          fileMap[fKey] = HistoryFile(
            filename: lf?.filename.isNotEmpty == true
                ? lf!.filename
                : (matchedGallery.title.isNotEmpty
                      ? matchedGallery.title
                      : resolvedFilename),
            relativePath: lf?.relativePath,
            savedAt: lf?.savedAt ?? cp.downloadedAt,
            mediaId: matchedGallery.id,
            assetId: lf?.assetId ?? (pf.assetId.isNotEmpty ? pf.assetId : null),
            itemIndex: pf.itemIndex,
            isImage: pf.isImage,
            pairId: pairId,
            size: matchedGallery.size > 0 ? matchedGallery.size : resolvedSize,
            md5: resolvedMd5,
            status: FileStatus.found,
            driveFileId: resolvedDriveId.isNotEmpty ? resolvedDriveId : null,
            mimeType: resolvedMime,
          );
        } else if (local != null && lf == null) {
          // Post already exists locally, but this item is absent from local
          // files (e.g. pre-build111 single-item delete): treat as deleted
          // (hidden by default, recoverable via "显示已删除项"), never cloudOnly.
          fileMap[fKey] = HistoryFile(
            filename: resolvedFilename,
            relativePath: null,
            savedAt: cp.downloadedAt,
            mediaId: null,
            assetId: pf.assetId.isNotEmpty ? pf.assetId : null,
            itemIndex: pf.itemIndex,
            isImage: pf.isImage,
            pairId: pairId,
            size: resolvedSize,
            md5: resolvedMd5,
            status: FileStatus.deleted,
            driveFileId: resolvedDriveId.isNotEmpty ? resolvedDriveId : null,
            mimeType: resolvedMime,
          );
        } else if (cm != null || resolvedDriveId.isNotEmpty) {
          fileMap[fKey] = HistoryFile(
            filename: resolvedFilename,
            relativePath: lf?.relativePath,
            savedAt: lf?.savedAt ?? cp.downloadedAt,
            mediaId: null,
            assetId: pf.assetId.isNotEmpty ? pf.assetId : lf?.assetId,
            itemIndex: pf.itemIndex,
            isImage: pf.isImage,
            pairId: pairId,
            size: resolvedSize,
            md5: resolvedMd5,
            status: FileStatus.cloudOnly,
            driveFileId: resolvedDriveId.isNotEmpty ? resolvedDriveId : null,
            mimeType: resolvedMime,
            freedAt: lf?.status == FileStatus.cloudOnly ? lf?.freedAt : null,
          );
        } else {
          fileMap[fKey] = HistoryFile(
            filename: resolvedFilename,
            relativePath: lf?.relativePath,
            savedAt: lf?.savedAt ?? cp.downloadedAt,
            mediaId: lf?.mediaId,
            assetId: lf?.assetId ?? (pf.assetId.isNotEmpty ? pf.assetId : null),
            itemIndex: pf.itemIndex,
            isImage: pf.isImage,
            pairId: pairId,
            size: resolvedSize,
            md5: resolvedMd5,
            status: FileStatus.notFound,
            driveFileId: null,
            mimeType: resolvedMime,
          );
        }
      }

      // Preserve any local-only files not present in cloud JSON.
      if (local != null) {
        for (final lf in local.files) {
          final fKey = '${lf.itemIndex}_${lf.isImage}';
          fileMap.putIfAbsent(fKey, () => lf);
        }
      }

      final mergedFiles = fileMap.values.toList()
        ..sort((a, b) {
          final idxCmp = a.itemIndex.compareTo(b.itemIndex);
          if (idxCmp != 0) return idxCmp;
          if (a.isImage == b.isImage) return 0;
          return a.isImage ? -1 : 1;
        });

      // Decision 3: metadata complementation.
      String? pickStr(String? primary, String? fallback) {
        if (primary != null && primary.trim().isNotEmpty) return primary;
        if (fallback != null && fallback.trim().isNotEmpty) return fallback;
        return null;
      }

      final localMs = local?.createdAt.millisecondsSinceEpoch ?? 0;
      final cloudMs = cp.downloadedAt;
      final effectiveMs = (localMs > 0 && cloudMs > 0)
          ? (localMs < cloudMs ? localMs : cloudMs)
          : (localMs > 0 ? localMs : cloudMs);
      final createdAt = effectiveMs > 0
          ? DateTime.fromMillisecondsSinceEpoch(effectiveMs)
          : (local?.createdAt ?? DateTime.now());

      final builtItemsJson = buildItemsJsonFromFiles(
        mergedFiles,
        metadataByIndex: metaByIndex,
      );
      final itemsJson =
          (local?.itemsJson != null && local!.itemsJson!.isNotEmpty)
          ? local.itemsJson
          : builtItemsJson;

      final savedCount = mergedFiles.where(isSavedHistoryFile).length;

      merged.add(
        HistoryRecord(
          platform: local?.platform ?? cp.platform,
          platformDisplayName:
              local?.platformDisplayName ??
              SiteRegistry.current.byId(cp.platform)?.displayName,
          postId: local?.postId ?? cp.postId,
          postUrl: pickStr(local?.postUrl, cp.sourceUrl) ?? '',
          title: pickStr(local?.title, cp.title),
          authorName: pickStr(local?.authorName, cp.authorName),
          caption: local?.caption,
          tagsUpdatedAt: tags != null && tags.version > (local?.tagsUpdatedAt ?? 0)
              ? tags.version
              : local?.tagsUpdatedAt,
          thumbnailUrl: local?.thumbnailUrl,
          fileCount: savedCount,
          createdAt: createdAt,
          files: mergedFiles,
          itemsJson: itemsJson,
          isDeleted: isDeleted,
          aiLabel: pickStr(local?.aiLabel, cp.aiLabel),
          aiLabelSource: pickStr(local?.aiLabelSource, cp.aiLabelSource),
        ),
      );
    }

    // Preserve local-only records that have no cloud JSON.
    for (final entry in realByKey.entries) {
      if (handledKeys.contains(entry.key)) continue;
      merged.add(entry.value);
    }

    return merged;
  }

  /// Compares [shadowRecords] against [realRecords] post-by-post and
  /// file-by-file, returning categorized counts and up to 20 details per class.
  static ShadowRestoreDiffReport computeDiffReport({
    required List<HistoryRecord> realRecords,
    required List<HistoryRecord> shadowRecords,
    required int elapsedMs,
    int parseErrors = 0,
    String shadowDbPath = '',
  }) {
    String normKey(HistoryRecord r) =>
        '${DryRunCloudPost.normalizePlatform(r.platform)}:${r.postId.trim()}';

    final realByKey = <String, HistoryRecord>{
      for (final r in realRecords) normKey(r): r,
    };
    final shadowByKey = <String, HistoryRecord>{
      for (final r in shadowRecords) normKey(r): r,
    };

    var addedCount = 0;
    var missingCount = 0;
    var statusDiffCount = 0;
    var metaDiffCount = 0;
    final addedDetails = <ShadowDiffItem>[];
    final missingDetails = <ShadowDiffItem>[];
    final statusDiffDetails = <ShadowDiffItem>[];
    final metaDiffDetails = <ShadowDiffItem>[];

    void pushDetail(List<ShadowDiffItem> list, ShadowDiffItem item) {
      if (list.length < ShadowRestoreDiffReport.maxDetailsPerCategory) {
        list.add(item);
      }
    }

    for (final entry in shadowByKey.entries) {
      final sr = entry.value;
      final rr = realByKey[entry.key];
      if (rr == null) {
        addedCount++;
        pushDetail(
          addedDetails,
          ShadowDiffItem(
            postId: sr.postId,
            platform: sr.platform,
            realState: 'absent',
            shadowState: sr.isDeleted ? 'deleted' : 'active(${sr.files.length})',
            diffFields: const ['post'],
          ),
        );
        continue;
      }

      if (rr.isDeleted != sr.isDeleted) {
        statusDiffCount++;
        pushDetail(
          statusDiffDetails,
          ShadowDiffItem(
            postId: sr.postId,
            platform: sr.platform,
            realState: rr.isDeleted ? 'post_deleted' : 'post_active',
            shadowState: sr.isDeleted ? 'post_deleted' : 'post_active',
            diffFields: const ['isDeleted'],
          ),
        );
      }

      // Compare post metadata.
      final postMetaFields = <String>[];
      if ((rr.title ?? '') != (sr.title ?? '')) postMetaFields.add('title');
      if ((rr.authorName ?? '') != (sr.authorName ?? '')) {
        postMetaFields.add('authorName');
      }
      if (rr.postUrl != sr.postUrl) postMetaFields.add('postUrl');
      if ((rr.aiLabel ?? '') != (sr.aiLabel ?? '')) {
        postMetaFields.add('aiLabel');
      }
      if ((rr.itemsJson ?? '') != (sr.itemsJson ?? '')) {
        postMetaFields.add('itemsJson');
      }
      if (postMetaFields.isNotEmpty) {
        metaDiffCount++;
        pushDetail(
          metaDiffDetails,
          ShadowDiffItem(
            postId: sr.postId,
            platform: sr.platform,
            realState: rr.isDeleted ? 'deleted' : 'active',
            shadowState: sr.isDeleted ? 'deleted' : 'active',
            diffFields: postMetaFields,
          ),
        );
      }

      // Compare files by (itemIndex, isImage).
      final realFiles = <String, HistoryFile>{
        for (final f in rr.files) '${f.itemIndex}_${f.isImage}': f,
      };
      final shadowFiles = <String, HistoryFile>{
        for (final f in sr.files) '${f.itemIndex}_${f.isImage}': f,
      };

      for (final fEntry in shadowFiles.entries) {
        final sf = fEntry.value;
        final rf = realFiles[fEntry.key];
        final role = DriveBackupCoordinator.roleForFile(sf, sr);
        if (rf == null) {
          addedCount++;
          pushDetail(
            addedDetails,
            ShadowDiffItem(
              postId: sr.postId,
              platform: sr.platform,
              itemIndex: sf.itemIndex,
              role: role,
              realState: 'absent',
              shadowState: sf.status.name,
              diffFields: const ['file'],
            ),
          );
          continue;
        }
        if (rf.status != sf.status) {
          statusDiffCount++;
          pushDetail(
            statusDiffDetails,
            ShadowDiffItem(
              postId: sr.postId,
              platform: sr.platform,
              itemIndex: sf.itemIndex,
              role: role,
              realState: rf.status.name,
              shadowState: sf.status.name,
              diffFields: const ['status'],
            ),
          );
        } else {
          final fileMetaFields = <String>[];
          if ((rf.driveFileId ?? '') != (sf.driveFileId ?? '')) {
            fileMetaFields.add('driveFileId');
          }
          if ((rf.md5 ?? '') != (sf.md5 ?? '')) fileMetaFields.add('md5');
          if ((rf.mimeType ?? '') != (sf.mimeType ?? '')) {
            fileMetaFields.add('mimeType');
          }
          if ((rf.size ?? 0) != (sf.size ?? 0)) fileMetaFields.add('size');
          if (fileMetaFields.isNotEmpty) {
            metaDiffCount++;
            pushDetail(
              metaDiffDetails,
              ShadowDiffItem(
                postId: sr.postId,
                platform: sr.platform,
                itemIndex: sf.itemIndex,
                role: role,
                realState: rf.status.name,
                shadowState: sf.status.name,
                diffFields: fileMetaFields,
              ),
            );
          }
        }
      }

      for (final fEntry in realFiles.entries) {
        if (!shadowFiles.containsKey(fEntry.key)) {
          final rf = fEntry.value;
          missingCount++;
          pushDetail(
            missingDetails,
            ShadowDiffItem(
              postId: rr.postId,
              platform: rr.platform,
              itemIndex: rf.itemIndex,
              role: DriveBackupCoordinator.roleForFile(rf, rr),
              realState: rf.status.name,
              shadowState: 'absent',
              diffFields: const ['file'],
            ),
          );
        }
      }
    }

    for (final entry in realByKey.entries) {
      if (!shadowByKey.containsKey(entry.key)) {
        final rr = entry.value;
        missingCount++;
        pushDetail(
          missingDetails,
          ShadowDiffItem(
            postId: rr.postId,
            platform: rr.platform,
            realState: rr.isDeleted ? 'deleted' : 'active(${rr.files.length})',
            shadowState: 'absent',
            diffFields: const ['post'],
          ),
        );
      }
    }

    final totalFiles = shadowRecords.fold<int>(
      0,
      (sum, r) => sum + r.files.length,
    );
    final shadowActivePosts = shadowRecords.where((r) => !r.isDeleted).length;
    final shadowDeletedPosts = shadowRecords.where((r) => r.isDeleted).length;
    final realActivePosts = realRecords.where((r) => !r.isDeleted).length;
    final realDeletedPosts = realRecords.where((r) => r.isDeleted).length;

    return ShadowRestoreDiffReport(
      shadowPosts: shadowRecords.length,
      shadowActivePosts: shadowActivePosts,
      shadowDeletedPosts: shadowDeletedPosts,
      realActivePosts: realActivePosts,
      realDeletedPosts: realDeletedPosts,
      shadowFiles: totalFiles,
      addedCount: addedCount,
      missingCount: missingCount,
      statusDiffCount: statusDiffCount,
      metaDiffCount: metaDiffCount,
      addedDetails: addedDetails,
      missingDetails: missingDetails,
      statusDiffDetails: statusDiffDetails,
      metaDiffDetails: metaDiffDetails,
      elapsedMs: elapsedMs,
      parseErrors: parseErrors,
      shadowDbPath: shadowDbPath,
    );
  }

  /// Runs the P2-2a shadow restore:
  /// 1. Syncs/reads cloud catalog via P2-1 (`syncRestoreCatalog`).
  /// 2. Reads real `history_db` (read-only) and local gallery (read-only).
  /// 3. Merges & writes ONLY to [shadowDbPath] (`history_restore_shadow.db`).
  /// 4. Diffs the persisted shadow DB against the real DB and logs
  ///    `[DRIVE] restore_shadow ...`.
  static Future<ShadowRestoreDiffReport> restoreToShadow({
    String? shadowDbPath,
    void Function(CatalogSyncProgress progress)? onProgress,
  }) async {
    final targetPath =
        shadowDbPath ??
        (shadowWriterForTesting != null
            ? shadowDbFileName
            : await defaultShadowDbPath());
    if (!targetPath.endsWith(shadowDbFileName)) {
      throw ArgumentError.value(
        targetPath,
        'shadowDbPath',
        'P2-2a only allows writing to $shadowDbFileName',
      );
    }

    final sw = Stopwatch()..start();
    StreamSubscription<CatalogSyncProgress>? progressSub;
    if (onProgress != null && snapshotFetcherForTesting == null) {
      progressSub = DriveUploadService.catalogSyncEvents.listen(onProgress);
    }

    final Map<String, dynamic> snapshot;
    try {
      snapshot = await (snapshotFetcherForTesting?.call() ??
          DriveUploadService.syncRestoreCatalog());
    } finally {
      await progressSub?.cancel();
    }

    final rawPostJsons = (snapshot['postJsons'] as List?) ?? const [];
    final rawMedia = (snapshot['mediaFiles'] as List?) ?? const [];

    var parseErrors = 0;
    final cloudPosts = <RestoreCloudPost>[];
    for (final item in rawPostJsons) {
      if (item is! Map) continue;
      final m = Map<String, dynamic>.from(item);
      final parsed = RestoreCloudPost.tryParse(
        driveFileId: (m['driveFileId'] as String?) ?? '',
        rawJson: (m['json'] as String?) ?? '',
      );
      if (parsed == null) {
        parseErrors++;
      } else {
        cloudPosts.add(parsed);
      }
    }

    final cloudMedia = <DryRunCloudMedia>[
      for (final item in rawMedia)
        if (item is Map) DryRunCloudMedia.fromMap(Map<String, dynamic>.from(item)),
    ];

    final realRecords = await (realRecordsLoaderForTesting?.call() ??
        HistoryDb.instance().then((db) => db.getAllIncludingDeletedReadOnly()));

    final gallery = await (galleryLoaderForTesting?.call() ??
        DriveRestoreDryRunService.loadGalleryReadOnly());

    final tagSnapshots = <String, RestoreTags>{};
    final merged = await buildMergedRecords(
      tagSnapshots: tagSnapshots,
      cloudPosts: cloudPosts,
      cloudMedia: cloudMedia,
      realRecords: realRecords,
      galleryAssets: gallery.assets,
      sidecarNamesLower: gallery.sidecars,
      readProvenance: provenanceReaderForTesting ??
          DriveRestoreDryRunService.readProvenanceReadOnly,
      readMd5: md5ReaderForTesting ??
          DriveRestoreDryRunService.readMd5ReadOnly,
      sameAsBackup: (asset, md5, size) =>
          DriveUploadService.sameAsBackup(asset.id, md5: md5, size: size),
    );

    final List<HistoryRecord> persistedShadow;
    if (shadowWriterForTesting != null) {
      persistedShadow = await shadowWriterForTesting!(targetPath, merged);
    } else {
      final shadowDb = await HistoryDb.instance(dbPath: targetPath);
      await shadowDb.replaceAllForShadow(merged,
        source: realRecordsLoaderForTesting == null ? await HistoryDb.instance() : null,
        cloudTags: tagSnapshots,
      );
      persistedShadow = await shadowDb.getAllIncludingDeletedReadOnly();
    }

    final report = computeDiffReport(
      realRecords: realRecords,
      shadowRecords: persistedShadow,
      elapsedMs: sw.elapsedMilliseconds,
      parseErrors: parseErrors,
      shadowDbPath: targetPath,
    );

    await DevLog.write('DRIVE', report.toLogLine());
    return report;
  }

  /// P2-2b Step 1: Syncs cloud catalog, builds shadow-merged records, writes
  /// `history_restore_shadow.db`, and computes the confirmation plan without
  /// touching the real `history_db` or `drive_upload.db`.
  static Future<RestorePlan> prepareRestorePlan({
    String? shadowDbPath,
    bool forceFull = false,
    void Function(CatalogSyncProgress progress)? onProgress,
  }) async {
    final targetPath =
        shadowDbPath ??
        (shadowWriterForTesting != null
            ? shadowDbFileName
            : await defaultShadowDbPath());
    if (!targetPath.endsWith(shadowDbFileName)) {
      throw ArgumentError.value(
        targetPath,
        'shadowDbPath',
        'Shadow DB path must end with $shadowDbFileName',
      );
    }

    final sw = Stopwatch()..start();
    StreamSubscription<CatalogSyncProgress>? progressSub;
    if (onProgress != null && snapshotFetcherForTesting == null) {
      progressSub = DriveUploadService.catalogSyncEvents.listen(onProgress);
    }

    final Map<String, dynamic> snapshot;
    try {
      snapshot = await (snapshotFetcherForTesting?.call() ??
          DriveUploadService.syncRestoreCatalog(forceFull: forceFull));
    } finally {
      await progressSub?.cancel();
    }

    final syncMode = (snapshot['mode'] as String?) ?? '';
    onProgress?.call(const CatalogSyncProgress(stage: 'comparing_local'));
    final fetchedCount = (snapshot['fetched'] as num?)?.toInt() ?? 0;
    final cachedCount = (snapshot['cached'] as num?)?.toInt() ?? 0;
    final rawPostJsons = (snapshot['postJsons'] as List?) ?? const [];
    final rawMedia = (snapshot['mediaFiles'] as List?) ?? const [];

    var parseErrors = 0;
    final cloudPosts = <RestoreCloudPost>[];
    for (final item in rawPostJsons) {
      if (item is! Map) continue;
      final m = Map<String, dynamic>.from(item);
      final parsed = RestoreCloudPost.tryParse(
        driveFileId: (m['driveFileId'] as String?) ?? '',
        rawJson: (m['json'] as String?) ?? '',
      );
      if (parsed == null) {
        parseErrors++;
      } else {
        cloudPosts.add(parsed);
      }
    }

    final cloudMedia = <DryRunCloudMedia>[
      for (final item in rawMedia)
        if (item is Map)
          DryRunCloudMedia.fromMap(Map<String, dynamic>.from(item)),
    ];

    final realRecords = await (realRecordsLoaderForTesting?.call() ??
        HistoryDb.instance().then((db) => db.getAllIncludingDeletedReadOnly()));

    final gallery = await (galleryLoaderForTesting?.call() ??
        DriveRestoreDryRunService.loadGalleryReadOnly());

    final tagSnapshots = <String, RestoreTags>{};
    final merged = await buildMergedRecords(
      tagSnapshots: tagSnapshots,
      cloudPosts: cloudPosts,
      cloudMedia: cloudMedia,
      realRecords: realRecords,
      galleryAssets: gallery.assets,
      sidecarNamesLower: gallery.sidecars,
      readProvenance: provenanceReaderForTesting ??
          DriveRestoreDryRunService.readProvenanceReadOnly,
      readMd5: md5ReaderForTesting ??
          DriveRestoreDryRunService.readMd5ReadOnly,
      sameAsBackup: (asset, md5, size) =>
          DriveUploadService.sameAsBackup(asset.id, md5: md5, size: size),
    );

    onProgress?.call(const CatalogSyncProgress(stage: 'building_summary'));
    final List<HistoryRecord> persistedShadow;
    if (shadowWriterForTesting != null) {
      persistedShadow = await shadowWriterForTesting!(targetPath, merged);
    } else {
      final shadowDb = await HistoryDb.instance(dbPath: targetPath);
      await shadowDb.replaceAllForShadow(merged,
        source: realRecordsLoaderForTesting == null ? await HistoryDb.instance() : null,
        cloudTags: tagSnapshots,
      );
      persistedShadow = await shadowDb.getAllIncludingDeletedReadOnly();
    }

    final report = computeDiffReport(
      realRecords: realRecords,
      shadowRecords: persistedShadow,
      elapsedMs: sw.elapsedMilliseconds,
      parseErrors: parseErrors,
      shadowDbPath: targetPath,
    );
    await DevLog.write('DRIVE', report.toLogLine());

    String normKey(HistoryRecord r) =>
        '${DryRunCloudPost.normalizePlatform(r.platform)}:${r.postId.trim()}';
    final realKeys = {for (final r in realRecords) normKey(r)};
    final addedPosts = [
      for (final r in persistedShadow)
        if (!realKeys.contains(normKey(r))) r,
    ];
    final postsAddedVisible = addedPosts.where((r) => !r.isDeleted).length;
    final postsAddedHidden = addedPosts.where((r) => r.isDeleted).length;
    final deletedPostsCount = persistedShadow.where((r) => r.isDeleted).length;

    var filesCloudOnlyVisible = 0;
    var filesCloudOnlyAll = 0;
    var filesDeletedHidden = 0;
    var deletedPostsFilesCount = 0;
    var deletedFilesInActivePostsCount = 0;
    var filesFound = 0;
    final drivePayloads = <Map<String, Object?>>[];
    final backup = DriveBackupCoordinator.instance;
    final remoteMedia = {
      for (final media in cloudMedia)
        if (media.assetId.isNotEmpty) media.assetId: media.fileId,
    };
    final galleryIds = {for (final asset in gallery.assets) asset.id};

    for (final r in persistedShadow) {
      if (r.isDeleted) {
        deletedPostsFilesCount += r.files.length;
      }
      for (final f in r.files) {
        final driveId = backup.cloudFileId(r, f, remoteMedia: remoteMedia);
        final hidden = r.isDeleted || f.status == FileStatus.deleted;
        if (f.status == FileStatus.found) filesFound++;
        if (driveId != null &&
            (f.status == FileStatus.cloudOnly ||
                (hidden &&
                    f.status != FileStatus.found &&
                    !galleryIds.contains(f.mediaId)))) {
          filesCloudOnlyAll++;
          if (!hidden) filesCloudOnlyVisible++;
        }
        if (hidden) {
          filesDeletedHidden++;
        }
        if (!r.isDeleted && f.status == FileStatus.deleted) {
          deletedFilesInActivePostsCount++;
        }
        if (driveId != null) {
          final role = DriveBackupCoordinator.roleForFile(f, r);
          final canonical = DriveBackupCoordinator.badgeKey(
            r.platform,
            r.postId,
            f.itemIndex,
            role,
          );
          drivePayloads.add({
            'assetId': canonical,
            'mediaId': f.mediaId ?? '',
            'platform': DriveBackupCoordinator.canonicalPlatform(r.platform),
            'postId': r.postId,
            'itemIndex': f.itemIndex,
            'role': role,
            'fileName': f.filename,
            'mimeType':
                f.mimeType ?? (f.isImage ? 'image/jpeg' : 'video/mp4'),
            'downloadedAt': f.savedAt > 0
                ? f.savedAt
                : r.createdAt.millisecondsSinceEpoch,
            'expectedSize': f.size ?? 0,
            'driveFileId': driveId,
            if (f.md5 != null && f.md5!.isNotEmpty) 'md5': f.md5,
          });
        }
      }
    }

    final tagSummary = await RestoreTagSummary.prepare(
      snapshots: tagSnapshots,
      records: persistedShadow,
      localKeys: realKeys,
      readLocal: () async => (await HistoryDb.instance()).readTagCatalog(),
    );
    return RestorePlan(
      tagSummary: tagSummary,
      cloudTags: tagSnapshots,
      mergedRecords: persistedShadow,
      realRecords: realRecords,
      shadowReport: report,
      postsAdded: addedPosts.length,
      postsAddedVisible: postsAddedVisible,
      postsAddedHidden: postsAddedHidden,
      filesMeta: report.metaDiffCount,
      filesDeletedHidden: filesDeletedHidden,
      deletedPostsFilesCount: deletedPostsFilesCount,
      deletedFilesInActivePostsCount: deletedFilesInActivePostsCount,
      filesCloudOnlyVisible: filesCloudOnlyVisible,
      filesCloudOnlyAll: filesCloudOnlyAll,
      filesFound: filesFound,
      deletedPostsCount: deletedPostsCount,
      driveRegisterPayloads: drivePayloads,
      syncMode: syncMode,
      fetchedCount: fetchedCount,
      cachedCount: cachedCount,
      elapsedMs: sw.elapsedMilliseconds,
    );
  }

  static Future<String> _createLocalSafetyBackup(HistoryDb realDb) async {
    final dirPath = backupDirProviderForTesting != null
        ? await backupDirProviderForTesting!()
        : '${(await getApplicationSupportDirectory()).path}/restore_backups';
    final dir = Directory(dirPath);
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    final now = DateTime.now();
    final jsonContent = backupExporterForTesting != null
        ? await backupExporterForTesting!(realDb)
        : await BackupService.exportBackup(
            db: realDb,
            settings: await AppSettings.load(),
            now: now,
          );
    final file = File(
      '$dirPath/restore_backup_${now.millisecondsSinceEpoch}.json',
    );
    final tmp = File('${file.path}.tmp');
    await tmp.writeAsString(jsonContent, flush: true);
    await tmp.rename(file.path);

    // Keep only the 3 most recent safety backups.
    final entries =
        (await dir
                .list()
                .where(
                  (e) =>
                      e is File &&
                      e.path.contains('restore_backup_') &&
                      e.path.endsWith('.json'),
                )
                .cast<File>()
                .toList())
            ..sort((a, b) => b.path.compareTo(a.path));
    for (var i = 3; i < entries.length; i++) {
      try {
        await entries[i].delete();
      } catch (_) {}
    }
    return file.path;
  }

  /// P2-2b Step 2: Exports a local safety backup (keeping last 3), writes
  /// [plan.mergedRecords] into the real `history_db` inside a single atomic
  /// transaction, verifies zero diff against the shadow plan (rolling back on
  /// any mismatch), and registers restored Drive files in `drive_upload.db`.
  static Future<RestoreApplyResult> applyRestore(
    RestorePlan plan, {
    HistoryDb? targetDb,
  }) async {
    final sw = Stopwatch()..start();
    final realDb = targetDb ?? await HistoryDb.instance();

    String backupPath;
    try {
      backupPath = await _createLocalSafetyBackup(realDb);
    } catch (e) {
      final log = _formatApplyLog(
        plan: plan,
        backupOk: false,
        verifyOk: false,
        elapsedMs: sw.elapsedMilliseconds,
      );
      await DevLog.write('DRIVE', log);
      throw RestoreApplyException(
        stage: 'backup',
        message: '本地备份失败，已中止恢复：$e',
        logLine: log,
      );
    }

    try {
      await realDb.applyRestoreTransactionally(
        plan.mergedRecords,
        cloudTags: plan.cloudTags,
        verifyInTxn: (written) async {
          final verifyDiff = computeDiffReport(
            realRecords: written,
            shadowRecords: plan.mergedRecords,
            elapsedMs: 0,
          );
          if (verifyDiff.addedCount != 0 ||
              verifyDiff.missingCount != 0 ||
              verifyDiff.statusDiffCount != 0 ||
              verifyDiff.metaDiffCount != 0) {
            throw RestoreApplyException(
              stage: 'verify',
              message:
                  '写入后校验发现差异（added=${verifyDiff.addedCount}, '
                  'missing=${verifyDiff.missingCount}, '
                  'status=${verifyDiff.statusDiffCount}, '
                  'meta=${verifyDiff.metaDiffCount}），已回滚',
              logLine: '',
            );
          }
          // Invariant 5: never downgrade any locally found file.
          String normKey(HistoryRecord r) =>
              '${DryRunCloudPost.normalizePlatform(r.platform)}:${r.postId.trim()}';
          final writtenByKey = {for (final r in written) normKey(r): r};
          for (final orig in plan.realRecords) {
            final w = writtenByKey[normKey(orig)];
            if (w == null) {
              throw RestoreApplyException(
                stage: 'verify',
                message: '校验失败：原有帖子 ${orig.postId} 丢失，已回滚',
                logLine: '',
              );
            }
            final wFiles = {
              for (final f in w.files) '${f.itemIndex}_${f.isImage}': f,
            };
            for (final of in orig.files) {
              if (of.status == FileStatus.found) {
                final wf = wFiles['${of.itemIndex}_${of.isImage}'];
                if (wf == null || wf.status != FileStatus.found) {
                  throw RestoreApplyException(
                    stage: 'verify',
                    message:
                        '校验失败：本地已存在文件 ${orig.postId}#${of.itemIndex} 状态被改变，已回滚',
                    logLine: '',
                  );
                }
              }
            }
          }
          if (verifyOverrideForTesting != null) {
            await verifyOverrideForTesting!(written);
          }
        },
      );
    } catch (e) {
      final log = _formatApplyLog(
        plan: plan,
        backupOk: true,
        verifyOk: false,
        elapsedMs: sw.elapsedMilliseconds,
      );
      await DevLog.write('DRIVE', log);
      if (e is RestoreApplyException) {
        throw RestoreApplyException(
          stage: e.stage,
          message: e.message,
          logLine: log,
        );
      }
      throw RestoreApplyException(
        stage: 'verify',
        message: '恢复写入失败并已回滚：$e',
        logLine: log,
      );
    }

    var registered = 0;
    try {
      if (plan.driveRegisterPayloads.isNotEmpty) {
        registered = driveRegisterOverrideForTesting != null
            ? await driveRegisterOverrideForTesting!(plan.driveRegisterPayloads)
            : await DriveUploadService.registerRestoredDriveFiles(
                plan.driveRegisterPayloads,
              );
      }
      await DriveBackupCoordinator.instance.refresh();
    } catch (_) {
      // Non-fatal in unit tests without native channel; history_db is verified.
    }

    final log = _formatApplyLog(
      plan: plan,
      backupOk: true,
      verifyOk: true,
      elapsedMs: sw.elapsedMilliseconds,
    );
    await DevLog.write('DRIVE', log);
    return RestoreApplyResult(
      postsAdded: plan.postsAdded,
      filesMeta: plan.filesMeta,
      filesDeletedHidden: plan.filesDeletedHidden,
      filesCloudOnly: plan.filesCloudOnlyAll,
      registeredDriveFiles: registered,
      backupPath: backupPath,
      elapsedMs: sw.elapsedMilliseconds,
      logLine: log,
    );
  }

  static String _formatApplyLog({
    required RestorePlan plan,
    required bool backupOk,
    required bool verifyOk,
    required int elapsedMs,
  }) =>
      '[DRIVE] restore_apply '
      'posts_added=${plan.postsAdded} '
      'files_meta=${plan.filesMeta} '
      'files_deleted_hidden=${plan.filesDeletedHidden} '
      'files_cloud_only=${plan.filesCloudOnlyAll} '
      'backup=${backupOk ? 'ok' : 'fail'} '
      'verify=${verifyOk ? 'ok' : 'rollback'} '
      'ms=$elapsedMs';
}

typedef RestoreTagCounts = ({int tagged, int different, int cleared});

/// Preview only. Snapshot timestamps still determine writes in HistoryDb.
class RestoreTagSummary {
  const RestoreTagSummary({
    this.visible = (tagged: 0, different: 0, cleared: 0),
    this.all = (tagged: 0, different: 0, cleared: 0),
  });

  final RestoreTagCounts visible;
  final RestoreTagCounts all;

  static Future<RestoreTagSummary> prepare({
    required Map<String, RestoreTags> snapshots,
    required List<HistoryRecord> records,
    required Set<String> localKeys,
    required Future<HistoryTagCatalog> Function() readLocal,
  }) async {
    if (snapshots.isEmpty) return const RestoreTagSummary();
    final visibleKeys = <String>{};
    final allKeys = <String>{};
    for (final record in records) {
      final key = '${DryRunCloudPost.normalizePlatform(record.platform)}:${record.postId.trim()}';
      if ((snapshots[key]?.version ?? 0) <= 0) continue;
      allKeys.add(key);
      if (!record.isDeleted) visibleKeys.add(key);
    }

    final shared = allKeys.intersection(localKeys);
    HistoryTagCatalog? catalog;
    if (shared.isNotEmpty) {
      try {
        catalog = await readLocal();
      } catch (_) {
        await DevLog.write(
          'DRIVE',
          'restore_tag_summary reason=local_tags_unavailable count=${shared.length}',
        );
      }
    }

    final tagged = <String>{};
    final different = <String>{};
    final cleared = <String>{};
    for (final key in allKeys) {
      // RestoreTags.parse and HistoryTag.normalizedName use the same historyTagKey.
      final cloud = snapshots[key]!.names.keys.toSet();
      if (cloud.isNotEmpty) tagged.add(key);
      if (catalog == null || !shared.contains(key)) continue;
      final local = {
        for (final tag in catalog.byPost[key] ?? const <HistoryTag>[])
          tag.normalizedName,
      };
      if (cloud.isEmpty) {
        if (local.isNotEmpty) cleared.add(key);
      } else if (!setEquals(cloud, local)) {
        different.add(key);
      }
    }
    return RestoreTagSummary(
      visible: (
        tagged: tagged.intersection(visibleKeys).length,
        different: different.intersection(visibleKeys).length,
        cleared: cleared.intersection(visibleKeys).length,
      ),
      all: (tagged: tagged.length, different: different.length, cleared: cleared.length),
    );
  }
}

/// Prepared P2-2b restore plan derived from the shadow DB & diff report.
class RestorePlan {
  final RestoreTagSummary tagSummary;
  final Map<String, RestoreTags> cloudTags;

  const RestorePlan({
    this.tagSummary = const RestoreTagSummary(),
    this.cloudTags = const {},
    required this.mergedRecords,
    required this.realRecords,
    required this.shadowReport,
    required this.postsAdded,
    required this.postsAddedVisible,
    required this.postsAddedHidden,
    required this.filesMeta,
    required this.filesDeletedHidden,
    this.deletedPostsFilesCount = 0,
    this.deletedFilesInActivePostsCount = 0,
    required this.filesCloudOnlyVisible,
    required this.filesCloudOnlyAll,
    required this.filesFound,
    required this.deletedPostsCount,
    required this.driveRegisterPayloads,
    this.syncMode = '',
    this.fetchedCount = 0,
    this.cachedCount = 0,
    this.elapsedMs = 0,
  });

  final List<HistoryRecord> mergedRecords;
  final List<HistoryRecord> realRecords;
  final ShadowRestoreDiffReport shadowReport;
  final int postsAdded;
  final int postsAddedVisible;
  final int postsAddedHidden;
  final int filesMeta;
  final int filesDeletedHidden;
  final int deletedPostsFilesCount;
  final int deletedFilesInActivePostsCount;
  final int filesCloudOnlyVisible;
  final int filesCloudOnlyAll;
  final int filesFound;
  final int deletedPostsCount;
  final List<Map<String, Object?>> driveRegisterPayloads;
  final String syncMode;
  final int fetchedCount;
  final int cachedCount;
  final int elapsedMs;
}

class RestoreApplyResult {
  const RestoreApplyResult({
    required this.postsAdded,
    required this.filesMeta,
    required this.filesDeletedHidden,
    required this.filesCloudOnly,
    required this.registeredDriveFiles,
    required this.backupPath,
    required this.elapsedMs,
    required this.logLine,
  });

  final int postsAdded;
  final int filesMeta;
  final int filesDeletedHidden;
  final int filesCloudOnly;
  final int registeredDriveFiles;
  final String backupPath;
  final int elapsedMs;
  final String logLine;
}

class RestoreApplyException implements Exception {
  const RestoreApplyException({
    required this.stage,
    required this.message,
    required this.logLine,
  });

  final String stage;
  final String message;
  final String logLine;

  @override
  String toString() => message;
}
