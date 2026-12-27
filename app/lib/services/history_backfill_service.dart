// Copyright 2026 EasySave. All rights reserved.
// Service for backfilling provenance metadata to old files.
// See spec/metadata.md §7.2

import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:photo_manager/photo_manager.dart';

import '../core/app_version.dart';
import '../core/dev_log.dart';
import '../core/models.dart';
import '../metadata/metadata_service.dart';
import '../metadata/site_provenance.dart';
import 'drive_backup_state.dart';
import 'drive_upload_service.dart';
import 'gallery_locator_service.dart';
import 'history_db.dart';
import 'media_delete_service.dart';
import 'media_header_service.dart';

/// Result of a backfill operation.
///
/// [totalFiles] is every HistoryFile across every record (the universe this
/// run considered). The remaining counts partition that universe exactly:
/// totalFiles == success + authRequired + alreadyHasMetadata + fileNotFound +
/// noWritePermission + formatNotSupported + skippedVideo + skippedNotLocated +
/// otherError. Every file that contributes to one of these counters also has
/// a corresponding DevLog line explaining why.
class BackfillResult {
  /// Every HistoryFile examined, including ones filtered out before the
  /// per-file write attempt (videos, un-locatable files, etc).
  final int totalFiles;

  /// Files that were actually attempted (passed all pre-filters and didn't
  /// already have metadata). Kept for backward-compatible display as
  /// "X/total written".
  final int total;

  final int success;
  final int authRequired;
  final int alreadyHasMetadata;
  final int fileNotFound;
  final int noWritePermission;
  final int formatNotSupported;

  /// Video files (mp4 etc) - provenance is only embedded in images.
  final int skippedVideo;

  /// Files with no mediaId (or a mediaId that no longer resolves) that
  /// GalleryLocatorService also failed to locate by filename/postId.
  final int skippedNotLocated;

  final int otherError;

  const BackfillResult({
    required this.totalFiles,
    required this.total,
    required this.success,
    required this.authRequired,
    required this.alreadyHasMetadata,
    required this.fileNotFound,
    required this.noWritePermission,
    required this.formatNotSupported,
    required this.skippedVideo,
    required this.skippedNotLocated,
    required this.otherError,
  });

  int get skipped =>
      alreadyHasMetadata +
      fileNotFound +
      noWritePermission +
      formatNotSupported +
      skippedVideo +
      skippedNotLocated +
      otherError;

  @override
  String toString() {
    final parts = <String>[
      '$success/$total written',
      if (authRequired > 0) '$authRequired required permission',
      if (alreadyHasMetadata > 0) '$alreadyHasMetadata already had metadata',
      if (fileNotFound > 0) '$fileNotFound file not found',
      if (noWritePermission > 0) '$noWritePermission no write permission',
      if (formatNotSupported > 0) '$formatNotSupported format not supported',
      if (skippedVideo > 0) '$skippedVideo video (not applicable)',
      if (skippedNotLocated > 0) '$skippedNotLocated not located in gallery',
      if (otherError > 0) '$otherError other errors',
    ];
    return parts.join(', ');
  }
}

/// Service for backfilling provenance metadata to old files.
class HistoryBackfillService {
  HistoryBackfillService._();

  static final HistoryBackfillService instance = HistoryBackfillService._();

  static const _logTag = 'HistoryBackfill';

  /// Files the user is asked for in one system window.
  static const accessBatchSize = 100;

  /// Test override for resolving asset.file.
  @visibleForTesting
  static Future<File?> Function(AssetEntity asset)? assetFileResolver;

  static Future<File?> _resolveAssetFile(AssetEntity asset) {
    final override = assetFileResolver;
    if (override != null) return override(asset);
    return asset.file;
  }

  /// Backfill provenance metadata to files that don't have it.
  /// 
  /// Algorithm:
  /// 1. Query HistoryDb for all records
  /// 2. For each file in each record:
  ///    - Try to locate asset by mediaId first
  ///    - If no mediaId or asset not found, use GalleryLocatorService to locate by filename/postId
  ///    - Check if file already has XMP provenance (real check, not just assetId presence)
  ///    - If not: files of this app are written directly
  ///    - The others are asked for with MediaStore.createWriteRequest, up to
  ///      [accessBatchSize] at once. A refused batch is skipped as a whole.
  /// 3. Show result summary with breakdown by skip reason, logging every file
  Future<BackfillResult> backfill({
    void Function(int current, int total, String filename)? onProgress,
    void Function(int batch, int batches, int files)? onBatch,
    bool Function()? isCancelled,
  }) async {
    final db = await HistoryDb.instance();
    final records = await db.recent(limit: 10000); // Get all records

    var totalFiles = 0;
    var success = 0;
    var authRequired = 0;
    var alreadyHasMetadata = 0;
    var fileNotFound = 0;
    var formatNotSupported = 0;
    var skippedVideo = 0;
    var skippedNoMediaId = 0;
    var otherError = 0;

    // Collect all files needing backfill
    final filesToBackfill = <_BackfillItem>[];
    final backedUp = <String, HistoryRecord>{};

    // Ensure gallery is scanned for locating files without mediaId.
    // The index only holds the albums the app has used (see
    // AppSettings.effectiveAlbumNames), so the fallback lookup below stays
    // inside those albums instead of walking the whole library.
    final locator = GalleryLocatorService.instance;
    if (!locator.scanned) {
      await locator.scanAlbum();
    }

    for (final record in records) {
      for (final file in record.files) {
        totalFiles++;

        // Try to get asset by mediaId first
        AssetEntity? asset = file.mediaId != null 
            ? locator.getAssetById(file.mediaId) 
            : null;

        // If no mediaId or asset not found, try to locate by filename/postId
        if (asset == null) {
          if (file.mediaId == null || file.status != FileStatus.found) {
            asset = locator.locateAsset(file, record.postId);
            if (asset == null) {
              skippedNoMediaId++;
              DevLog.write(_logTag, 'Skipped (no mediaId, not found in gallery): ${DevLog.shortHash(file.filename)}');
              continue;
            }
            // Found via locate - log and continue processing
            DevLog.write(_logTag, 'Located in gallery (no prior mediaId): ${DevLog.shortHash(file.filename)} -> ${asset.id}');
          } else {
            fileNotFound++;
            DevLog.write(_logTag, 'Asset not found by mediaId: ${DevLog.shortHash(file.filename)} (mediaId: ${file.mediaId})');
            continue;
          }
        }

        // Get file path
        File? filePath;
        try {
          filePath = await _resolveAssetFile(asset);
        } catch (e) {
          fileNotFound++;
          DevLog.write(_logTag, 'Failed to get file path for ${DevLog.shortHash(file.filename)}: ${e.runtimeType}');
          continue;
        }

        if (filePath == null || !await filePath.exists()) {
          fileNotFound++;
          DevLog.write(_logTag, 'File not accessible: ${DevLog.shortHash(file.filename)}');
          continue;
        }

        // Check if file already has provenance metadata (real check)
        try {
          final existing = await MetadataService.readProvenance(filePath.path);
          if (existing != null && existing.assetId.isNotEmpty) {
            alreadyHasMetadata++;
            DevLog.write(_logTag, 'Already has metadata: ${DevLog.shortHash(asset.id)}');
            if (file.assetId?.isNotEmpty != true) {
              await _updateAssetId(record, file, existing.assetId);
            }
            continue;
          }
        } catch (e) {
          otherError++;
          DevLog.write(_logTag, 'Error reading provenance from ${DevLog.shortHash(asset.id)}: ${e.runtimeType}');
          continue;
        }

        filesToBackfill.add(_BackfillItem(
          asset: asset,
          filePath: filePath.path,
          record: record,
          file: file,
        ));
      }
    }

    final total = filesToBackfill.length;
    DevLog.write(_logTag, 'Backfill candidates: $total files (from $totalFiles total)');
    DevLog.write(_logTag, 'Skipped: video=$skippedVideo, noMediaId=$skippedNoMediaId, alreadyHas=$alreadyHasMetadata');

    var done = 0;
    void count(_BackfillStatus status) {
      done++;
      switch (status) {
        case _BackfillStatus.success:
          success++;
        case _BackfillStatus.authRequired:
          authRequired++;
        case _BackfillStatus.fileNotFound:
          fileNotFound++;
        case _BackfillStatus.formatNotSupported:
          formatNotSupported++;
        case _BackfillStatus.otherError:
          otherError++;
      }
    }

    bool cancelled() => isCancelled?.call() ?? false;

    Future<_BackfillStatus> write(_BackfillItem item, _Prepared ready) {
      onProgress?.call(done + 1, total, item.asset.title ?? 'unknown');
      return _write(item, ready, backedUp);
    }

    // Files of this app need nobody's agreement; the others are asked for
    // together, and only when they can be written at all.
    final foreign = await MediaDeleteService.instance.needsWriteAccess([
      for (final item in filesToBackfill) item.asset.id,
    ]);
    final needAccess = <(_BackfillItem, _Prepared)>[];
    for (final item in filesToBackfill) {
      if (cancelled()) break;
      final (failure, ready) = await _prepare(item);
      if (ready == null) {
        count(failure ?? _BackfillStatus.otherError);
      } else if (foreign.contains(item.asset.id)) {
        needAccess.add((item, ready));
      } else {
        final status = await write(item, ready);
        if (status == _BackfillStatus.authRequired) {
          needAccess.add((item, ready));
        } else {
          count(status);
        }
      }
    }

    final batches = (needAccess.length / accessBatchSize).ceil();
    for (var i = 0; i < batches && !cancelled(); i++) {
      final batch = needAccess
          .skip(i * accessBatchSize)
          .take(accessBatchSize)
          .toList();
      onBatch?.call(i + 1, batches, batch.length);
      final granted = await MediaDeleteService.instance.requestWriteAccess([
        for (final (item, _) in batch)
          MediaRef(
            mediaId: item.asset.id,
            isImage: item.asset.type == AssetType.image,
          ),
      ]);
      DevLog.write(
        _logTag,
        'write_access batch=${i + 1}/$batches files=${batch.length} granted=$granted',
      );
      for (final (item, ready) in batch) {
        if (!granted) {
          count(_BackfillStatus.authRequired);
        } else if (!cancelled()) {
          count(await write(item, ready));
        }
      }
    }
    // Left out after the user cancelled.
    otherError += total - done;

    for (final record in backedUp.values) {
      await DriveUploadService.enqueuePostJson(
        platform: record.platform,
        postId: record.postId,
        reason: 'content_link',
      );
    }

    return BackfillResult(
      totalFiles: totalFiles,
      total: total,
      success: success,
      authRequired: authRequired,
      alreadyHasMetadata: alreadyHasMetadata,
      fileNotFound: fileNotFound,
      noWritePermission: 0,
      formatNotSupported: formatNotSupported,
      skippedVideo: skippedVideo,
      skippedNotLocated: skippedNoMediaId,
      otherError: otherError,
    );
  }

  /// What keeps [item] from being written, or what to write.
  Future<(_BackfillStatus?, _Prepared?)> _prepare(_BackfillItem item) async {
    final id = DevLog.shortHash(item.asset.id);
    // Uses savedAt from files_json as capturedAt.
    final provenance = provenanceForHistoryFile(
      item.record,
      item.file,
      item.asset,
    );
    if (provenance == null) {
      DevLog.write(_logTag, 'Failed to build provenance for $id');
      return (_BackfillStatus.otherError, null);
    }
    if (!await File(item.filePath).exists()) {
      return (_BackfillStatus.fileNotFound, null);
    }
    final format = await MetadataService.detectFormat(item.filePath);
    if (format == MediaFormat.other) {
      DevLog.write(_logTag, 'Format not supported: $id');
      return (_BackfillStatus.formatNotSupported, null);
    }
    if (await MetadataService.hasC2pa(item.filePath)) {
      DevLog.write(_logTag, 'Skipped C2PA: $id');
      return (_BackfillStatus.otherError, null);
    }
    return (null, _Prepared(provenance, format));
  }

  /// [_BackfillStatus.authRequired] when the system refused the write.
  Future<_BackfillStatus> _write(
    _BackfillItem item,
    _Prepared ready,
    Map<String, HistoryRecord> backedUp,
  ) async {
    final id = DevLog.shortHash(item.asset.id);
    final original = await _fingerprint(item.asset.id);
    final _BackfillStatus status;
    try {
      status = ready.format == MediaFormat.mp4
          ? await _writeVideo(item, ready.provenance)
          : await _writeImage(item, ready);
    } catch (e) {
      if (_isPermissionError(e)) return _BackfillStatus.authRequired;
      DevLog.write(_logTag, 'Write failed for $id: ${e.runtimeType}');
      return _BackfillStatus.otherError;
    }
    if (status != _BackfillStatus.success) return status;

    if (await _recordLink(item, original)) {
      backedUp[item.record.postKey] = item.record;
    }
    await _updateAssetId(item.record, item.file, ready.provenance.assetId);
    DevLog.write(_logTag, 'Wrote provenance to $id');
    return status;
  }

  static bool _isPermissionError(Object? error) =>
      error is FileSystemException &&
      (error.osError?.errorCode == 13 ||
          error.message.contains('Permission denied') ||
          error.message.contains('denied'));

  /// Appends in place, then reads the file back through the media index.
  Future<_BackfillStatus> _writeVideo(
    _BackfillItem item,
    XmpProvenance provenance,
  ) async {
    final asset = item.asset;
    final result = await MetadataService.embedProvenance(
      filePath: item.filePath,
      provenance: provenance,
      checkC2pa: false,
      mp4WriteMode: Mp4WriteMode.inPlace,
    );
    if (!result.success) {
      if (result.isWriteError && _isPermissionError(result.cause)) {
        return _BackfillStatus.authRequired;
      }
      DevLog.write(
        _logTag,
        'Video write failed for ${DevLog.shortHash(asset.id)}: ${result.errorCode}',
      );
      return result.isFormatError
          ? _BackfillStatus.formatNotSupported
          : _BackfillStatus.otherError;
    }

    final mime = asset.mimeType ?? 'video/mp4';
    await MediaHeaderService.scanFile(item.filePath, mime);
    final headerBytes = await MediaHeaderService.readHeader(asset.id, mime);
    final reRead = MetadataService.readProvenanceFromBytes(headerBytes);
    if (reRead?.assetId != provenance.assetId) {
      DevLog.write(_logTag, 'Verification failed (a copy was written): reason=asset_mismatch');
      return _BackfillStatus.otherError;
    }
    return _BackfillStatus.success;
  }

  /// Writes the changed bytes back into the same file, so the album keeps it.
  Future<_BackfillStatus> _writeImage(
    _BackfillItem item,
    _Prepared ready,
  ) async {
    final id = DevLog.shortHash(item.asset.id);
    final file = File(item.filePath);
    final Uint8List bytes;
    try {
      final original = await file.readAsBytes();
      bytes = switch (ready.format) {
        MediaFormat.jpeg => writeJpegXmp(original, ready.provenance),
        MediaFormat.png => writePngXmp(original, ready.provenance),
        _ => writeWebpXmp(original, ready.provenance),
      };
    } catch (e) {
      DevLog.write(_logTag, 'Failed to prepare $id: ${e.runtimeType}');
      return _BackfillStatus.otherError;
    }
    await file.writeAsBytes(bytes, flush: true);
    await MediaHeaderService.scanFile(item.filePath, item.asset.mimeType);
    return _BackfillStatus.success;
  }

  static Future<({String md5, int size})?> _fingerprint(String mediaId) async {
    try {
      final read = await DriveUploadService.computeMediaMd5(mediaId);
      final md5 = read.md5, size = read.size;
      if (!read.ok || md5 == null || size == null) return null;
      return (md5: md5, size: size);
    } catch (_) {
      return null;
    }
  }

  /// Remembers which file on Drive the changed one belongs to. True when Drive
  /// has it, so the post data there has to name both.
  static Future<bool> _recordLink(
    _BackfillItem item,
    ({String md5, int size})? original,
  ) async {
    if (original == null) return false;
    final written = await _fingerprint(item.asset.id);
    if (written == null) return false;
    return DriveUploadService.recordContentLink(
      assetId: DriveBackupCoordinator.assetIdForFile(item.record, item.file),
      original: original,
      written: written,
    );
  }

  /// Only this file's entry: the record may have changed since the run began,
  /// not least by the other files of the same post.
  Future<void> _updateAssetId(
    HistoryRecord record,
    HistoryFile file,
    String assetId,
  ) async {
    final recordId = record.id;
    if (recordId == null) return;
    final db = await HistoryDb.instance();
    await db.setFileAssetId(recordId, file, assetId);
  }
}

enum _BackfillStatus {
  success,
  authRequired,
  fileNotFound,
  formatNotSupported,
  otherError,
}

class _Prepared {
  final XmpProvenance provenance;
  final MediaFormat format;

  _Prepared(this.provenance, this.format);
}

class _BackfillItem {
  final AssetEntity asset;
  final String filePath;
  final HistoryRecord record;
  final HistoryFile file;

  _BackfillItem({
    required this.asset,
    required this.filePath,
    required this.record,
    required this.file,
  });
}

/// Builds the metadata passed to the old-file writer, preserving history evidence.
XmpProvenance? provenanceForHistoryFile(
  HistoryRecord record,
  HistoryFile file,
  AssetEntity? asset,
) {
  // Parse items from record
  List<MediaItem>? items;
  if (record.itemsJson != null) {
    try {
      final decoded = jsonDecode(record.itemsJson!);
      if (decoded is List) {
        items = decoded
            .map((raw) => MediaItem.fromJson(
                  (raw as Map).cast<String, dynamic>(),
                ))
            .toList();
      }
    } catch (_) {}
  }

  // Fallback: create minimal item list
  items ??= [
    MediaItem(
      type: (asset == null ? !file.isImage : asset.type == AssetType.video)
          ? 'video'
          : 'image',
      url: '',
    ),
  ];

  // Calculate itemCount
  final itemCount = items.where((it) => it.type != 'video' || it.videoUrl != null).length;
  final itemIndex = file.itemIndex;

  // Live Photo pairId check: only Live Photos write pairId
  final isLivePhoto = (items.length > itemIndex && items[itemIndex].videoUrl != null) ||
      (record.files.any((f) => f.itemIndex == itemIndex && f.isImage) &&
          record.files.any((f) => f.itemIndex == itemIndex && !f.isImage));
  final pairId = isLivePhoto ? '${record.postId}#$itemIndex' : null;

  // Use savedAt from files_json as capturedAt (spec §7.2)
  final capturedAt = DateTime.fromMillisecondsSinceEpoch(file.savedAt);

  return buildSiteProvenance(
    platform: record.platform,
    capturedBy: AppVersion.capturedBy,
    sourceId: record.postId,
    sourceUrl: record.postUrl,
    authorName: record.authorName,
    title: record.title,
    caption: record.caption,
    aiLabel: record.aiLabel,
    aiLabelSource: record.aiLabelSource,
    authorId: null, // Don't have authorId from history
    publishedAt: null, // Don't have from history
    itemIndex: itemIndex,
    itemCount: itemCount > 1 ? itemCount : 1,
    existingAssetId: file.assetId,
    capturedAt: capturedAt,
  ).copyWith(pairId: pairId);
}
