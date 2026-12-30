// Download history stored in a local sqflite table.

import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:characters/characters.dart';
import 'package:flutter/foundation.dart';
import 'package:sqflite/sqflite.dart';

import '../core/dev_log.dart';
import 'frame_timing_log.dart';
import '../core/models.dart';
import '../core/monotonic_clock.dart';
import '../metadata/url_normalizer.dart' show sameCanonicalUrl;
import 'busy_retry_database.dart';
import 'clipboard_guard.dart';
import 'drive_backup_state.dart';
import 'drive_upload_service.dart' show DriveUploadJobStatus, DriveUploadService;
import 'gallery_locator_service.dart';
import 'history_text_normalization.dart';
import 'media_header_service.dart';
import 'site_registry.dart';

part 'history_db_tags.dart';
part 'history_db_auto_free.dart';

enum FileStatus {
  /// Never resolved against the album (a legacy guess, or a row written before
  /// the next scan).
  unknown,

  /// The album answered and holds the file.
  found,

  /// The album was asked, answered, and confirmed it does **not** hold the
  /// file any more (the user deleted it, or a cleanup tool did).
  notFound,

  /// The user deleted this item inside the app — either the record only or the
  /// record and the album file. The row stays so the item is never counted as
  /// missing, never offered for a re-download and never resurrected by a scan.
  deleted,

  /// Restored from Google Drive catalog while the media file has not yet been
  /// downloaded back to the local device album.
  cloudOnly,
}

class HistoryFile {
  HistoryFile({
    required this.filename,
    required this.savedAt,
    this.mediaId,
    this.status = FileStatus.unknown,
    required this.itemIndex,
    this.isImage = true,
    this.assetId,
    this.relativePath,
    this.itemCount,
    this.capturedBy,
    this.size,
    this.notOriginal = false,
    this.pairId,
    this.undecodable,
    this.md5,
    this.rowVer,
    this.driveFileId,
    this.mimeType,
    this.freedAt,
  });

  final String filename;
  final int savedAt;
  final String? mediaId;
  final FileStatus status;

  /// 1-based position in the original post. Never 0: an index taken straight
  /// from a list position made the first item indistinguishable from "unset"
  /// and produced a second row for the same album file.
  final int itemIndex;
  final bool isImage;

  /// Provenance asset ID (prov:assetId). Stored in files_json for reuse
  /// when re-downloading the same file across devices.
  final String? assetId;

  /// MediaStore RELATIVE_PATH (e.g. Pictures/EasySave/).
  /// May be null for older records before first gallery location.
  final String? relativePath;

  /// prov:itemCount exactly as written into the file. Null when the file was
  /// stored without provenance, so consumers must omit it instead of deriving
  /// a value from the number of rows in this record.
  final int? itemCount;

  /// prov:capturedBy exactly as written into the file. Null when unknown;
  /// never re-derived from the app version at export time.
  final String? capturedBy;

  /// Bytes of the file handed to the album, when known. Used with the name to
  /// verify a mediaId hint after a backup restore.
  final int? size;

  /// Every download candidate was clearly smaller than the declared size; the
  /// largest one was kept. History marks the file "非原图".
  final bool notOriginal;

  /// `prov:pairId` of the file (`<sourceId>#<itemIndex>`) when it belongs to a
  /// Live photo. Written together with the row, so the still and its motion
  /// clip are known to be one entry at save time and do not depend on a later
  /// album scan. Null for ordinary files and for rows written before v1.10.1.
  final String? pairId;

  /// Whether the platform decoders of this device reject the file (a HEIC the
  /// album cannot preview). Null means "not checked yet": rows written before
  /// v1.10.3 and containers no device has to decode stay null.
  final bool? undecodable;

  /// MD5 hex digest computed during single-pass album copy (v1.13 P0-4a).
  /// Null for legacy rows until backfilled.
  final String? md5;

  /// Last writer that produced this row (`download`, `gallery-scan`,
  /// `settle_repair`, `drive_restore`), or null for legacy rows.
  final String? rowVer;

  /// Google Drive file ID for items restored from or uploaded to Drive backup.
  final String? driveFileId;

  /// MIME type recorded for the backed-up media file (e.g. `image/jpeg`, `video/mp4`).
  final String? mimeType;

  /// Epoch ms when this file's local copy was freed via "释放空间", or null
  /// when present locally or restored from the cloud catalog.
  final int? freedAt;

  Map<String, Object?> toMap() => {
    'filename': filename,
    'saved_at': savedAt,
    'media_id': mediaId,
    'status': status.name,
    'item_index': itemIndex,
    'is_image': isImage ? 1 : 0,
    'asset_id': assetId,
    'relative_path': relativePath,
    if (itemCount != null) 'item_count': itemCount,
    if (capturedBy != null) 'captured_by': capturedBy,
    if (size != null) 'size': size,
    if (notOriginal) 'not_original': 1,
    if (pairId != null) 'pair_id': pairId,
    if (undecodable != null) 'undecodable': undecodable == true ? 1 : 0,
    if (md5 != null) 'md5': md5,
    if (rowVer != null) 'row_ver': rowVer,
    if (driveFileId != null) 'drive_file_id': driveFileId,
    if (mimeType != null) 'mime_type': mimeType,
    if (freedAt != null) 'freed_at': freedAt,
  };

  /// Whether [other] holds the same values as this row. Every field of [toMap]
  /// is compared, without building the map.
  bool sameContent(HistoryFile other) =>
      identical(this, other) ||
      (filename == other.filename &&
          savedAt == other.savedAt &&
          mediaId == other.mediaId &&
          status == other.status &&
          itemIndex == other.itemIndex &&
          isImage == other.isImage &&
          assetId == other.assetId &&
          relativePath == other.relativePath &&
          itemCount == other.itemCount &&
          capturedBy == other.capturedBy &&
          size == other.size &&
          notOriginal == other.notOriginal &&
          pairId == other.pairId &&
          undecodable == other.undecodable &&
          md5 == other.md5 &&
          rowVer == other.rowVer &&
          driveFileId == other.driveFileId &&
          mimeType == other.mimeType &&
          freedAt == other.freedAt);

  factory HistoryFile.fromMap(Map<String, Object?> map) => HistoryFile(
    filename: map['filename'] as String? ?? '',
    savedAt: (map['saved_at'] as num?)?.toInt() ?? 0,
    mediaId: map['media_id'] as String?,
    status: FileStatus.values.firstWhere(
      (s) => s.name == map['status'],
      orElse: () => FileStatus.unknown,
    ),
    itemIndex: (map['item_index'] as num?)?.toInt() ?? 0,
    isImage: (map['is_image'] as num?)?.toInt() != 0,
    assetId: map['asset_id'] as String?,
    relativePath: map['relative_path'] as String?,
    itemCount: (map['item_count'] as num?)?.toInt(),
    capturedBy: map['captured_by'] as String?,
    size: (map['size'] as num?)?.toInt(),
    notOriginal: (map['not_original'] as num?)?.toInt() == 1,
    pairId: map['pair_id'] as String?,
    undecodable: map['undecodable'] == null
        ? null
        : (map['undecodable'] as num?)?.toInt() == 1,
    md5: map['md5'] as String?,
    rowVer: map['row_ver'] as String?,
    driveFileId:
        map['drive_file_id'] as String? ?? map['driveFileId'] as String?,
    mimeType: map['mime_type'] as String? ?? map['mimeType'] as String?,
    freedAt:
        (map['freed_at'] as num?)?.toInt() ?? (map['freedAt'] as num?)?.toInt(),
  );

  HistoryFile copyWith({
    String? filename,
    int? savedAt,
    String? mediaId,
    bool clearMediaId = false,
    FileStatus? status,
    int? itemIndex,
    bool? isImage,
    String? assetId,
    String? relativePath,
    int? itemCount,
    String? capturedBy,
    int? size,
    bool? notOriginal,
    String? pairId,
    bool? undecodable,
    String? md5,
    String? rowVer,
    String? driveFileId,
    String? mimeType,
    int? freedAt,
    bool clearFreedAt = false,
  }) => HistoryFile(
    filename: filename ?? this.filename,
    savedAt: savedAt ?? this.savedAt,
    mediaId: clearMediaId ? null : (mediaId ?? this.mediaId),
    status: status ?? this.status,
    itemIndex: itemIndex ?? this.itemIndex,
    isImage: isImage ?? this.isImage,
    assetId: assetId ?? this.assetId,
    relativePath: relativePath ?? this.relativePath,
    itemCount: itemCount ?? this.itemCount,
    capturedBy: capturedBy ?? this.capturedBy,
    size: size ?? this.size,
    notOriginal: notOriginal ?? this.notOriginal,
    pairId: pairId ?? this.pairId,
    undecodable: undecodable ?? this.undecodable,
    md5: md5 ?? this.md5,
    rowVer: rowVer ?? this.rowVer,
    driveFileId: driveFileId ?? this.driveFileId,
    mimeType: mimeType ?? this.mimeType,
    freedAt: clearFreedAt ? null : (freedAt ?? this.freedAt),
  );
}

/// Whether a stored file row is confirmed to exist in the album.
///
/// Only a row the album scan located (`found`) may be counted, shown or merged
/// into a later write. Rows whose existence was never confirmed (`unknown`, or
/// `notFound` after a deletion) are bookkeeping leftovers: showing them made the
/// history claim files the album does not hold.
bool isSavedHistoryFile(HistoryFile file) => file.status == FileStatus.found;

/// A row the user deleted in the app. Kept in the record so the item is never
/// counted as missing and never offered for a re-download, but never shown.
bool isDeletedHistoryFile(HistoryFile file) =>
    file.status == FileStatus.deleted;

/// Whether a row is confirmed to be **not on this device** right now: the album
/// answered and the file is gone. Only such a row counts as a missing item, so
/// a timeout, an error or a missing permission can never create one.
bool isMissingHistoryFile(HistoryFile file) =>
    file.status == FileStatus.notFound;

/// Whether a row is only backed up in Google Drive and not yet restored locally.
bool isCloudOnlyHistoryFile(HistoryFile file) =>
    file.status == FileStatus.cloudOnly;

/// A row the browser may show: everything except what the user deleted in the
/// app. A missing row is still shown, as a placeholder with its re-download
/// button.
bool isVisibleHistoryFile(HistoryFile file) =>
    file.status != FileStatus.deleted;

/// Whether an item was ever downloaded at all.
///
/// A row with no album identity and no confirmation from the album is a legacy
/// guess built from the post JSON — usually a media item the user never ticked.
/// Those are never shown (v1.11 batch 4): the browser lists the media the post
/// actually has on this device or had before it went missing.
bool isShowableHistoryFile(HistoryFile file) =>
    isVisibleHistoryFile(file) &&
    (isSavedHistoryFile(file) ||
        isMissingHistoryFile(file) ||
        isCloudOnlyHistoryFile(file) ||
        file.mediaId?.isNotEmpty == true ||
        file.assetId?.isNotEmpty == true);

/// Records the home page may list under 「最近保存」 (v1.11 build 57).
///
/// A download writes a file-less placeholder the moment it starts, so the post
/// is already in the history while its files are fetched. That record holds no
/// saved file yet, and the home list rendered it as 「0 个文件」 — the count a
/// failed or abandoned start left on screen (build 56: a batch that timed out in
/// `batch-start` but kept downloading). Only records with at least one saved
/// file are listed here; the history page keeps showing the placeholder, its
/// progress and a failed post with its retry.
List<HistoryRecord> recentSavedRecords(Iterable<HistoryRecord> records) => [
  for (final record in records)
    if (record.catalogFiles.isNotEmpty) record,
];

/// A row kept through the one-time cleanup: anything that is neither a deleted
/// item nor a known leftover the album already reported missing.
bool isRetainedHistoryFile(HistoryFile file) =>
    file.status != FileStatus.notFound && file.status != FileStatus.deleted;

/// Original post item indices (zero-based, the viewer's numbering) of the items
/// the user deleted in the app.
///
/// A Live photo leaves two rows (still and motion clip) for one media item; the
/// set keeps the pair one item, so deleting it shrinks the post by exactly one.
/// [rows] must be the record's whole file list, not the visible one: the
/// 1-based/0-based shape is decided by what the record holds.
Set<int> deletedItemIndices(Iterable<HistoryFile> rows) {
  final all = rows.toList();
  final deleted = all.where(isDeletedHistoryFile);
  if (deleted.isEmpty) return <int>{};
  final is1Based = all.every((file) => file.itemIndex > 0);
  return <int>{
    for (final file in deleted) is1Based ? file.itemIndex - 1 : file.itemIndex,
  };
}

/// Whether a stored file row is a *winner* when two rows describe the same
/// album file: a real 1-based index with written provenance is preferred.
int _keeperRank(HistoryFile file) =>
    (file.itemIndex >= 1 ? 2 : 0) + (file.assetId != null ? 1 : 0);

/// Repair the file list of one history record.
///
/// Two defects are healed, and nothing outside the database is touched:
/// * a legacy set inferred from `items_json` is entirely 0-based, so every
///   index is shifted to the 1-based form the rest of the app uses;
/// * two rows that point at the same MediaStore item (`mediaId`) are collapsed
///   to one, keeping the 1-based row that carries `prov:assetId` (the one
///   written with the real provenance) and dropping the inferred stray.
///
/// Returns null when the input already satisfies those rules, so callers can
/// skip a database write.
List<HistoryFile>? repairHistoryFiles(List<HistoryFile> files) {
  if (files.isEmpty) return null;
  var changed = false;
  var working = files;

  final keep = List<bool>.filled(working.length, true);
  final byMediaId = <String, List<int>>{};
  for (var i = 0; i < working.length; i++) {
    final id = working[i].mediaId;
    if (id == null || id.isEmpty) continue;
    byMediaId.putIfAbsent(id, () => []).add(i);
  }
  for (final group in byMediaId.values) {
    if (group.length < 2) continue;
    var keeper = group.first;
    for (final i in group.skip(1)) {
      if (_keeperRank(working[i]) > _keeperRank(working[keeper]) ||
          (_keeperRank(working[i]) == _keeperRank(working[keeper]) &&
              working[i].savedAt > working[keeper].savedAt))
        keeper = i;
    }
    for (final i in group) {
      if (i != keeper) keep[i] = false;
    }
    changed = true;
  }
  if (changed) {
    working = [
      for (var i = 0; i < working.length; i++)
        if (keep[i]) working[i],
    ];
  }
  if (working.isEmpty) return changed ? const [] : null;

  // A set numbered from 0 predates the 1-based rule. Shift the whole set so
  // relative order survives; a single leftover 0-based row is shifted too.
  final lowest = working
      .map((f) => f.itemIndex)
      .reduce((a, b) => a < b ? a : b);
  if (lowest < 1) {
    final delta = 1 - lowest;
    working = [
      for (final f in working) f.copyWith(itemIndex: f.itemIndex + delta),
    ];
    changed = true;
  }

  if (!changed) return null;
  return working;
}

/// Reject a file list that breaks the 1-based index invariant before it is
/// written. Every producer numbers items from 1; a 0 here means a list
/// position was used by mistake, and it must not reach the database.
void validateHistoryFiles(Iterable<HistoryFile> files) {
  for (final file in files) {
    if (file.itemIndex < 1) {
      throw ArgumentError.value(
        file.itemIndex,
        'itemIndex',
        'history file index must be 1-based (file "${file.filename}")',
      );
    }
  }
}

/// Whether a stored `files_json` value still holds a 0-based or duplicated
/// row, i.e. whether reading it needs a database correction.
bool historyFilesNeedRepair(String? filesJson) {
  if (filesJson == null || filesJson.isEmpty) return false;
  try {
    final decoded = jsonDecode(filesJson);
    if (decoded is! List) return false;
    final files = [
      for (final raw in decoded)
        if (raw is Map) HistoryFile.fromMap(raw.cast<String, Object?>()),
    ];
    return repairHistoryFiles(files) != null;
  } catch (_) {
    return false;
  }
}

/// Number of file rows stored in a `files_json` value (0 for unknown/invalid).
int _countStoredFiles(String? filesJson) {
  if (filesJson == null || filesJson.isEmpty) return 0;
  try {
    final decoded = jsonDecode(filesJson);
    return decoded is List ? decoded.length : 0;
  } catch (_) {
    return 0;
  }
}

/// One-time cleanup of the file rows that an older build kept for deleted posts.
///
/// Database only: no album file is read, moved or deleted. A deleted record
/// loses its rows (they must never be restorable). An active record keeps every
/// row it has, including the ones the album reported missing: since v1.11 a
/// missing row *is* the "不在本机" state the browser shows with its re-download
/// button, so dropping it would hide a file the user still wants back.
Future<void> _cleanResidualFileRows(Database db) async {
  final rows = await db.query(
    'history_records',
    columns: ['id', 'post_id', 'is_deleted', 'files_json'],
  );
  for (final row in rows) {
    final json = row['files_json'] as String?;
    if (json == null || json.isEmpty) continue;
    final List<dynamic> decoded;
    try {
      final value = jsonDecode(json);
      if (value is! List) continue;
      decoded = value;
    } catch (_) {
      continue;
    }
    final files = [
      for (final item in decoded)
        if (item is Map) HistoryFile.fromMap(item.cast<String, Object?>()),
    ];
    if (files.isEmpty) continue;
    final deleted = ((row['is_deleted'] as num?)?.toInt() ?? 0) != 0;
    if (!deleted) continue;
    await db.update(
      'history_records',
      {'files_json': '[]', 'file_count': 0},
      where: 'id = ?',
      whereArgs: [row['id']],
    );
    DevLog.write(
      'HIST',
      'file rows cleaned source=migration post=${DevLog.shortHash(row['post_id'].toString())} '
          'deleted=1 from=${files.length} kept=0',
    );
  }
}

/// Idempotent v8 migration: ensures existing `files_json` entries remain valid
/// when the `md5` field is introduced on [HistoryFile] (older rows keep `md5: null`
/// without altering any existing fields).
Future<void> _ensureFilesJsonMd5SchemaV8(DatabaseExecutor db) async {
  await _validateFilesJsonRoundTrip(db);
}

/// Idempotent v9 migration: ensures existing `files_json` entries remain valid
/// when `drive_file_id`, `mime_type`, and [FileStatus.cloudOnly] are introduced.
Future<void> _ensureFilesJsonCloudOnlySchemaV9(DatabaseExecutor db) async {
  await _validateFilesJsonRoundTrip(db);
}

Future<void> _validateFilesJsonRoundTrip(DatabaseExecutor db) async {
  final rows = await db.query('history_records', columns: ['id', 'files_json']);
  for (final row in rows) {
    final raw = row['files_json'] as String?;
    if (raw == null || raw.isEmpty) continue;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) continue;
      final files = [
        for (final item in decoded)
          if (item is Map) HistoryFile.fromMap(item.cast<String, Object?>()),
      ];
      if (files.isEmpty) continue;
    } catch (_) {
      continue;
    }
  }
}

/// Builds a compact `items_json` representation from [files] so restored posts
/// reconstructed from cloud metadata carry accurate Live/image/video items.
/// Returns null when [files] contains no non-deleted entries.
String? buildItemsJsonFromFiles(
  Iterable<HistoryFile> files, {
  Map<int, ({num? width, num? height, num? duration, String? thumbnailUrl})>?
  metadataByIndex,
}) {
  final byIndex = <int, List<HistoryFile>>{};
  for (final f in files) {
    if (isDeletedHistoryFile(f)) continue;
    byIndex.putIfAbsent(f.itemIndex, () => <HistoryFile>[]).add(f);
  }
  if (byIndex.isEmpty) return null;
  final sortedIndices = byIndex.keys.toList()..sort();
  final items = <Map<String, Object?>>[];
  for (final idx in sortedIndices) {
    final group = byIndex[idx]!;
    final img = group.where((f) => f.isImage).firstOrNull;
    final vid = group.where((f) => !f.isImage).firstOrNull;
    final meta = metadataByIndex?[idx];
    Map<String, Object?>? entry;
    if (img != null && vid != null) {
      entry = <String, Object?>{
        'type': 'live',
        'url': img.filename,
        'videoUrl': vid.filename,
      };
    } else if (img != null) {
      entry = <String, Object?>{'type': 'image', 'url': img.filename};
    } else if (vid != null) {
      entry = <String, Object?>{
        'type': 'video',
        'url': vid.filename,
        'videoUrl': vid.filename,
      };
    }
    if (entry == null) continue;
    if (meta?.width != null) entry['width'] = meta!.width;
    if (meta?.height != null) entry['height'] = meta!.height;
    if (meta?.duration != null) entry['duration'] = meta!.duration;
    if (meta?.thumbnailUrl != null && meta!.thumbnailUrl!.isNotEmpty) {
      entry['thumbnailUrl'] = meta.thumbnailUrl;
    }
    items.add(entry);
  }
  if (items.isEmpty) return null;
  return jsonEncode(items);
}

List<HistoryFile> inferHistoryFiles({
  required String postId,
  required String authorName,
  required DateTime createdAt,
  required String? itemsJson,
  String namePattern = '{id}_{seq}',
}) {
  final files = <HistoryFile>[];
  if (itemsJson == null || itemsJson.isEmpty) return files;
  try {
    final decoded = jsonDecode(itemsJson);
    if (decoded is! List) return files;

    final stamp =
        '${createdAt.year}${createdAt.month.toString().padLeft(2, '0')}${createdAt.day.toString().padLeft(2, '0')}';
    final safeAuthor = authorName.isEmpty ? 'unknown' : authorName;

    String resolveBase(int seq) {
      return namePattern
          .replaceAll('{id}', postId)
          .replaceAll('{seq}', '$seq')
          .replaceAll('{date}', stamp)
          .replaceAll('{author}', safeAuthor);
    }

    var seq = 0;
    for (var i = 0; i < decoded.length; i++) {
      final raw = decoded[i];
      if (raw is! Map) continue;
      final map = raw.cast<String, Object?>();
      final type = map['type'] as String? ?? 'image';
      seq++;
      final base = resolveBase(seq);

      if (type == 'live' && map['videoUrl'] != null) {
        files.add(
          HistoryFile(
            filename: '$base.jpg',
            savedAt: createdAt.millisecondsSinceEpoch,
            status: FileStatus.unknown,
            itemIndex: i + 1,
            isImage: true,
          ),
        );
        files.add(
          HistoryFile(
            filename: '$base.mp4',
            savedAt: createdAt.millisecondsSinceEpoch,
            status: FileStatus.unknown,
            itemIndex: i + 1,
            isImage: false,
          ),
        );
      } else if (type == 'video') {
        files.add(
          HistoryFile(
            filename: '$base.mp4',
            savedAt: createdAt.millisecondsSinceEpoch,
            status: FileStatus.unknown,
            itemIndex: i + 1,
            isImage: false,
          ),
        );
      } else {
        files.add(
          HistoryFile(
            filename: '$base.jpg',
            savedAt: createdAt.millisecondsSinceEpoch,
            status: FileStatus.unknown,
            itemIndex: i + 1,
            isImage: true,
          ),
        );
      }
    }
  } catch (_) {
    // Ignore malformed items.
  }
  return files;
}

class HistoryRecord {
  HistoryRecord({
    this.id,
    required this.platform,
    String? platformDisplayName,
    required this.postId,
    this.authorName,
    this.title,
    this.caption,
    this.aiLabel,
    this.aiLabelSource,
    this.thumbnailUrl,
    required this.postUrl,
    required this.fileCount,
    required this.createdAt,
    this.itemsJson,
    List<HistoryFile>? files,
    this.isDeleted = false,
    this.downloadError,
    this.tagsUpdatedAt,
  }) : platformDisplayName =
           platformDisplayName ??
           SiteRegistry.current.byId(platform)?.displayName,
       files = files ?? const [];

  final int? id;
  final String platform;
  String get postKey => DriveBackupCoordinator.postKey(platform, postId);
  final String? platformDisplayName;
  final String postId;
  final String? authorName;
  final String? title;
  final String? caption;
  final String? aiLabel;
  final String? aiLabelSource;
  final String? thumbnailUrl;
  final String postUrl;
  final int fileCount;
  final DateTime createdAt;

  /// Full parsed items JSON (enables reopening preview offline).
  final String? itemsJson;

  final List<HistoryFile> files;

  /// Saved-content UI requires a located file or recorded physical identity.
  /// Unbound legacy filename guesses remain available only to the album scan.
  List<HistoryFile> get savedFiles => files.where(isSavedHistoryFile).toList();

  /// Rows the browser may show: every item that was downloaded and that the user
  /// has not deleted in the app, including the ones the album no longer holds.
  /// Those keep their identity so the browser can offer "重新下载这张" instead
  /// of silently hiding them; media the post never saved has no row at all.
  List<HistoryFile> get visibleFiles =>
      files.where(isShowableHistoryFile).toList();

  /// [visibleFiles] plus `deleted` items (used when "显示已删除" is enabled).
  List<HistoryFile> get visibleFilesWithDeleted => files
      .where((f) => isShowableHistoryFile(f) || isDeletedHistoryFile(f))
      .toList();

  /// Items the album answered as gone ("不在本机"). Deleted items are not part
  /// of this count, and neither are rows the album never confirmed.
  List<HistoryFile> get missingFiles =>
      files.where(isMissingHistoryFile).toList();

  /// Items present in Google Drive backup that are not yet stored locally.
  List<HistoryFile> get cloudOnlyFiles =>
      files.where(isCloudOnlyHistoryFile).toList();

  /// Local album items plus cloud-only catalog items (used for card counts and "全部").
  List<HistoryFile> get catalogFiles => files
      .where((f) => isSavedHistoryFile(f) || isCloudOnlyHistoryFile(f))
      .toList();

  /// [catalogFiles] plus `deleted` items (used when "显示已删除" is enabled).
  List<HistoryFile> get catalogFilesWithDeleted => files
      .where(
        (f) =>
            isSavedHistoryFile(f) ||
            isCloudOnlyHistoryFile(f) ||
            isDeletedHistoryFile(f),
      )
      .toList();

  /// The post's media total as parsed, so the viewer can say "3 / 8" about an
  /// original position that does not depend on how many files were saved.
  ///
  /// `items_json` holds one entry per media item (a Live photo counts once), so
  /// it is the total at parse time. Records written before it was stored have
  /// no post total: the highest stored item index (or, without usable indices,
  /// the number of visible rows) is the best possible stand-in.
  int get originalItemCount {
    final parsed = _parsedItemCount();
    if (parsed != null && parsed > 0) return parsed;
    var maxIndex = 0;
    for (final file in files) {
      // Every row counts, deleted ones included: the item was there, so the
      // position of the others does not shrink because the user removed one.
      if (file.itemIndex > maxIndex) maxIndex = file.itemIndex;
    }
    if (maxIndex > 0) return maxIndex;
    final visible = visibleFiles.length;
    return visible > 0 ? visible : files.length;
  }

  int? _parsedItemCount() {
    final json = itemsJson;
    if (json == null || json.isEmpty) return null;
    try {
      final decoded = jsonDecode(json);
      return decoded is List ? decoded.length : null;
    } catch (_) {
      return null;
    }
  }

  /// Soft delete flag. When true, record is hidden from UI but files remain in gallery
  /// and can be restored on rebuild. See spec/metadata.md §7.1.
  final bool isDeleted;

  /// Short reason of the last failed download of this post ("存储空间不足",
  /// "HTTP 403", ...), null when the last download saved everything it tried.
  /// It keeps a failed post retryable when no download batch exists (after a
  /// restart or a backup restore).
  final String? downloadError;
  final int? tagsUpdatedAt;

  /// Rebuild the parsed post from the stored `items_json`. Shared by the
  /// history cards and the preview page so both decode identically. Falls back
  /// to the stored thumbnail when no item list was persisted.
  bool get hasCompleteLocalMedia {
    if (isDeleted || files.isEmpty || !files.every(isSavedHistoryFile)) {
      return false;
    }
    final items = toPost().items;
    final byIndex = <int, List<HistoryFile>>{};
    for (final file in files) {
      byIndex.putIfAbsent(file.itemIndex, () => []).add(file);
    }
    for (var index = 0; index < items.length; index++) {
      final local = byIndex[index + 1] ?? const <HistoryFile>[];
      final image = local.any((file) => file.isImage);
      final video = local.any((file) => !file.isImage);
      final type = items[index].type;
      if (type == 'live'
          ? !image || !video
          : type == 'video'
          ? !video
          : !image) {
        return false;
      }
    }
    return items.isNotEmpty;
  }

  ParsedPost toPost() {
    final items = <MediaItem>[];
    String? remote(String? value) {
      if (value == null || value.isEmpty) return null;
      final uri = Uri.tryParse(value);
      return uri != null &&
              {'http', 'https'}.contains(uri.scheme) &&
              uri.host.isNotEmpty
          ? value
          : null;
    }

    if (itemsJson != null) {
      try {
        final decoded = jsonDecode(itemsJson!) as List;
        for (final raw in decoded) {
          final map = (raw as Map).cast<String, Object?>();
          final url = map['url'] as String? ?? '';
          final videoUrl = map['videoUrl'] as String?;
          final type = map['type'] as String? ?? 'image';
          final fallbacks =
              (map['fallbacks'] as List?)
                  ?.whereType<String>()
                  .where((value) => remote(value) != null)
                  .toList() ??
              const <String>[];
          final networkUrl =
              remote(url) ??
              (type != 'video' && fallbacks.isNotEmpty
                  ? fallbacks.first
                  : null);
          items.add(
            MediaItem(
              type: type,
              url: networkUrl ?? '',
              videoUrl: remote(videoUrl),
              localFilename: remote(url) == null && url.isNotEmpty ? url : null,
              localVideoFilename: remote(videoUrl) == null ? videoUrl : null,
              posterUrl: remote(map['posterUrl'] as String?),
              thumbnailUrl: remote(map['thumbnailUrl'] as String?),
              width: map['width'] as num?,
              height: map['height'] as num?,
              duration: map['duration'] as num?,
              isGif: map['isGif'] as bool?,
              fallbacks: fallbacks,
            ),
          );
        }
      } catch (_) {
        // Fall through to the single-thumbnail fallback.
      }
    }
    if (items.isEmpty && thumbnailUrl != null && thumbnailUrl!.isNotEmpty) {
      items.add(
        MediaItem(
          type: 'image',
          url: remote(thumbnailUrl) ?? '',
          localFilename: remote(thumbnailUrl) == null ? thumbnailUrl : null,
        ),
      );
    }
    if (items.isEmpty && files.isNotEmpty) {
      final byIndex = <int, List<HistoryFile>>{};
      for (final f in files) {
        byIndex.putIfAbsent(f.itemIndex, () => []).add(f);
      }
      final sortedIndices = byIndex.keys.toList()..sort();
      for (final idx in sortedIndices) {
        final group = byIndex[idx]!;
        final img = group.where((f) => f.isImage).firstOrNull;
        final vid = group.where((f) => !f.isImage).firstOrNull;
        if (img != null && vid != null) {
          items.add(
            MediaItem(
              type: 'live',
              url: '',
              localFilename: img.filename,
              localVideoFilename: vid.filename,
            ),
          );
        } else if (img != null) {
          items.add(
            MediaItem(type: 'image', url: '', localFilename: img.filename),
          );
        } else if (vid != null) {
          items.add(
            MediaItem(type: 'video', url: '', localVideoFilename: vid.filename),
          );
        }
        if (items.isNotEmpty) items.last.cacheItemIndex = idx - 1;
      }
    }
    return ParsedPost(
      platform: platform,
      platformDisplayName: platformDisplayName,
      id: postId,
      url: postUrl,
      author: PostAuthor(name: authorName),
      items: items,
      title: title,
      caption: caption,
      aiLabel: aiLabel == null
          ? null
          : AiLabel(text: aiLabel!, source: aiLabelSource ?? 'unknown'),
    );
  }

  Map<String, Object?> toMap() => {
    'platform': platform,
    'platform_display_name':
        SiteRegistry.current.byId(platform)?.displayName ?? platformDisplayName,
    'post_id': postId,
    'author_name': authorName,
    'title': title,
    'caption': caption,
    'ai_label': aiLabel,
    'ai_label_source': aiLabelSource,
    'thumbnail_url': thumbnailUrl,
    'post_url': postUrl,
    'file_count': fileCount,
    'created_at': createdAt.millisecondsSinceEpoch,
    'items_json': itemsJson,
    'files_json': jsonEncode([for (final f in files) f.toMap()]),
    'is_deleted': isDeleted ? 1 : 0,
    'download_error': downloadError,
    'tags_updated_at': tagsUpdatedAt,
  };

  /// Whether [other] holds the same values as this record. The saved page asks
  /// this for every record of every read, so nothing is encoded here (v1.20
  /// build 208: encoding the file lists held the UI thread for 58 ms on
  /// average).
  bool sameContent(HistoryRecord other) {
    if (identical(this, other)) return true;
    if (id != other.id ||
        platform != other.platform ||
        platformDisplayName != other.platformDisplayName ||
        postId != other.postId ||
        authorName != other.authorName ||
        title != other.title ||
        caption != other.caption ||
        aiLabel != other.aiLabel ||
        aiLabelSource != other.aiLabelSource ||
        thumbnailUrl != other.thumbnailUrl ||
        postUrl != other.postUrl ||
        fileCount != other.fileCount ||
        createdAt != other.createdAt ||
        isDeleted != other.isDeleted ||
        downloadError != other.downloadError ||
        tagsUpdatedAt != other.tagsUpdatedAt ||
        files.length != other.files.length ||
        itemsJson != other.itemsJson) {
      return false;
    }
    for (var i = 0; i < files.length; i++) {
      if (!files[i].sameContent(other.files[i])) return false;
    }
    return true;
  }

  static HistoryRecord fromMap(Map<String, Object?> map) {
    final postId = map['post_id'] as String;
    final authorName = map['author_name'] as String?;
    final createdAt = DateTime.fromMillisecondsSinceEpoch(
      (map['created_at'] as num).toInt(),
    );
    final itemsJson = map['items_json'] as String?;
    final filesJsonStr = map['files_json'] as String?;
    final isDeleted = ((map['is_deleted'] as num?)?.toInt() ?? 0) != 0;

    List<HistoryFile> resolvedFiles = [];
    if (filesJsonStr != null && filesJsonStr.isNotEmpty) {
      try {
        final decoded = jsonDecode(filesJsonStr) as List;
        resolvedFiles = [
          for (final f in decoded)
            if (f is Map) HistoryFile.fromMap(f.cast<String, Object?>()),
        ];
      } catch (_) {}
    }

    // An explicitly stored empty list means no file was saved. Only legacy
    // records without a file list may infer old local file identifiers.
    if (resolvedFiles.isEmpty &&
        (filesJsonStr == null || filesJsonStr.isEmpty)) {
      resolvedFiles = inferHistoryFiles(
        postId: postId,
        authorName: authorName ?? '',
        createdAt: createdAt,
        itemsJson: itemsJson,
      );
    } else {
      resolvedFiles = repairHistoryFiles(resolvedFiles) ?? resolvedFiles;
    }

    return HistoryRecord(
      id: map['id'] as int?,
      platform: map['platform'] as String,
      platformDisplayName: map['platform_display_name'] as String?,
      postId: postId,
      authorName: authorName,
      title: map['title'] as String?,
      caption: map['caption'] as String?,
      aiLabel: map['ai_label'] as String?,
      aiLabelSource: map['ai_label_source'] as String?,
      thumbnailUrl: map['thumbnail_url'] as String?,
      postUrl: map['post_url'] as String,
      fileCount: (map['file_count'] as num).toInt(),
      createdAt: createdAt,
      itemsJson: itemsJson,
      files: resolvedFiles,
      isDeleted: isDeleted,
      downloadError: map['download_error'] as String?,
      tagsUpdatedAt: map['tags_updated_at'] as int?,
    );
  }
}

({List<HistoryRecord> records, List<int> repairs, int decodeMs})
_decodeHistoryRows(List<Map<String, Object?>> rows) {
  final watch = Stopwatch()..start();
  final records = <HistoryRecord>[];
  final repairs = <int>[];
  for (var index = 0; index < rows.length; index++) {
    records.add(HistoryRecord.fromMap(rows[index]));
    if (historyFilesNeedRepair(rows[index]['files_json'] as String?))
      repairs.add(index);
  }
  return (
    records: records,
    repairs: repairs,
    decodeMs: watch.elapsedMilliseconds,
  );
}

class HistoryDb {
  HistoryDb._(this._db, {this.isShadowInstance = false});

  final Database _db;
  final bool isShadowInstance;
  final _knownRecords = <String, HistoryRecord>{};
  static String _postKey(String platform, String postId) =>
      '${SiteRegistry.current.canonicalId(platform)}:$postId';
  void _remember(HistoryRecord record) =>
      _knownRecords[_postKey(record.platform, record.postId)] = record;
  static HistoryRecord? knownPost(String platform, String postId) {
    final record = _readyInstances[_defaultKey]?._knownRecords[_postKey(platform, postId)];
    return record == null || record.isDeleted ? null : record;
  }

  /// The open history of the app, null before it is opened.
  static HistoryDb? get ready => _readyInstances[_defaultKey];

  /// The key [postsByIds] returns a post under.
  static String queueKey(String platform, String postId) =>
      _postKey(platform, postId);

  static List<HistoryFile> knownSavedFiles(String platform, String postId) {
    final record =
        _readyInstances[_defaultKey]?._knownRecords[_postKey(platform, postId)];
    return record == null || record.isDeleted ? const [] : record.savedFiles;
  }

  static String engine = 'main';

  /// Set by an engine that lives only for one check. Opening the shared
  /// connection again rolls back whatever transaction the app is in.
  static bool ownConnection = false;

  static Future<void> closeOwnConnection() async {
    if (!ownConnection) return;
    final opening = _instances.remove(_defaultKey);
    _readyInstances.remove(_defaultKey);
    if (opening != null) await (await opening)._db.close();
  }

  Future<T> _writeTransaction<T>(Future<T> Function(Transaction) action) async {
    final watch = Stopwatch()..start();
    var waitMs = 0;
    var acquired = false;
    var busy = false;
    try {
      return await _db.transaction((txn) async {
        waitMs = watch.elapsedMilliseconds;
        acquired = true;
        return action(txn);
      });
    } catch (error) {
      busy =
          error is DatabaseException &&
          (error.toString().contains('locked') ||
              error.toString().contains('SQLITE_BUSY'));
      rethrow;
    } finally {
      unawaited(
        DevLog.write(
          'HistoryDb',
          'event=write engine=$engine '
              'waitMs=${acquired ? waitMs : watch.elapsedMilliseconds} '
              'ioMs=${acquired ? watch.elapsedMilliseconds - waitMs : 0} busy=${busy ? 1 : 0}',
        ),
      );
    }
  }

  Future<void>? _activeFileRepair;
  Future<void> _scheduledRepairs = Future.value();
  Future<void> settleRepairs() => _scheduledRepairs;

  static final _postLocks = <int, Future<void>>{};

  /// Serializes operations on a single post record across deletion and scan.
  static Future<T> withPostLock<T>(
    int recordId,
    Future<T> Function() action,
  ) async {
    final key = '#postLock_$recordId';
    if (Zone.current[key] == true) {
      return action();
    }
    while (_postLocks.containsKey(recordId)) {
      await _postLocks[recordId];
    }
    final completer = Completer<void>();
    _postLocks[recordId] = completer.future;
    try {
      return await runZoned(action, zoneValues: {key: true});
    } finally {
      _postLocks.remove(recordId);
      completer.complete();
    }
  }

  /// Listeners are notified by the write methods themselves (never by their
  /// callers), so a new caller — a new delete gesture, a rebuild, the
  /// background isolate — cannot forget to refresh the UI.
  final _listeners = <VoidCallback>[];

  /// Handle identity, so a device log can prove every caller shares one store.
  String get _id => '#${identityHashCode(this)}';

  void addListener(VoidCallback listener) {
    if (_listeners.contains(listener)) {
      DevLog.write(
        'HIST',
        'listener already attached on $_id (${_listeners.length})',
      ); // i18n:ignore 日志
      return;
    }
    _listeners.add(listener);
    DevLog.write(
      'HIST',
      'listener added on $_id, now ${_listeners.length}',
    ); // i18n:ignore 日志
  }

  void removeListener(VoidCallback listener) {
    final removed = _listeners.remove(listener);
    DevLog.write(
      'HIST', // i18n:ignore 日志
      'listener ${removed ? 'removed' : 'not found'} on $_id, now ${_listeners.length}',
    );
  }

  String _lastChangeReason = '';

  /// Reason string passed to the most recent [notifyChanged] call.
  String get lastChangeReason => _lastChangeReason;

  /// Optional hook registered by [GalleryLocatorService] to evict stale
  /// in-memory cache entries when DB file rows are rewritten or cleared.
  static void Function(Iterable<String> mediaIds)? onFilesRewritten;

  /// Optional hook registered by [GalleryLocatorService] to clear unreadable
  /// blacklist entries for media IDs written or rewritten to DB rows.
  static void Function(Iterable<String> mediaIds)? onFileMediaIdsWritten;

  static int _refreshSeq = 0;

  static void logRefreshTrigger(String postId, String cause) {
    FrameTimingLog.instance.count('trigger_$cause');
    DevLog.write(
      'HIST',
      'refresh_trigger post=${DevLog.shortHash(postId)} cause=$cause seq=${++_refreshSeq}',
    );
  }

  static String _rowMediaType(List<HistoryFile> files) {
    if (files.isEmpty) return 'none';
    final hasImg = files.any((f) => f.isImage);
    final hasVid = files.any((f) => !f.isImage);
    if (hasImg && hasVid) return 'live';
    return hasImg ? 'image' : 'video';
  }

  static void _logRowReplacedIfNeeded({
    required String postId,
    required String source,
    required List<HistoryFile> oldFiles,
    required List<HistoryFile> newFiles,
  }) {
    if (oldFiles.isEmpty) return;
    final oldIds = oldFiles
        .map((f) => f.mediaId?.trim())
        .whereType<String>()
        .where((s) => s.isNotEmpty)
        .toSet();
    final newIds = newFiles
        .map((f) => f.mediaId?.trim())
        .whereType<String>()
        .where((s) => s.isNotEmpty)
        .toSet();
    final oldHas = oldIds.isNotEmpty;
    final newHas = newIds.isNotEmpty;
    final mediaIdChanged =
        oldIds.length != newIds.length || !oldIds.containsAll(newIds);
    final oldType = _rowMediaType(oldFiles);
    final newType = _rowMediaType(newFiles);
    final typeChanged = oldType != newType;
    DevLog.write(
      'HIST',
      'row_replaced post=${DevLog.shortHash(postId)} source=$source '
          'old_has_media_id=${oldHas ? 'y' : 'n'} '
          'new_has_media_id=${newHas ? 'y' : 'n'} '
          'media_id_changed=${mediaIdChanged ? 'y' : 'n'} '
          'type_changed=${typeChanged ? 'y' : 'n'} '
          'old_type=$oldType new_type=$newType',
    );
  }

  static Set<String> _writtenMediaIds(Iterable<HistoryFile> files) {
    final ids = <String>{};
    for (final f in files) {
      if (f.status == FileStatus.notFound || f.status == FileStatus.deleted) {
        continue;
      }
      final id = f.mediaId?.trim();
      if (id != null && id.isNotEmpty) {
        ids.add(id);
      }
    }
    return ids;
  }

  static void _notifyFileMediaIdsRewritten({
    required List<HistoryFile> oldFiles,
    required List<HistoryFile> newFiles,
  }) {
    final evictIds = _replacedOrMissingMediaIds(oldFiles, newFiles);
    if (evictIds.isNotEmpty) {
      onFilesRewritten?.call(evictIds);
    }
    final writtenIds = _writtenMediaIds(newFiles);
    if (writtenIds.isNotEmpty) {
      onFileMediaIdsWritten?.call(writtenIds);
    }
  }

  static Set<String> _replacedOrMissingMediaIds(
    List<HistoryFile> oldFiles,
    List<HistoryFile> newFiles,
  ) {
    final evict = <String>{};
    final newByKey = <String, HistoryFile>{
      for (final f in newFiles) '${f.itemIndex}_${f.isImage}': f,
    };
    for (final old in oldFiles) {
      final oldId = old.mediaId?.trim();
      if (oldId == null || oldId.isEmpty) continue;
      final next = newByKey['${old.itemIndex}_${old.isImage}'];
      if (next == null ||
          next.mediaId != old.mediaId ||
          next.status == FileStatus.notFound ||
          next.status == FileStatus.deleted) {
        evict.add(oldId);
      }
    }
    return evict;
  }

  final Map<String, Timer> _coalescedNotifyTimers = {};
  final Map<String, VoidCallback> _coalescedNotifyTimerCancels = {};
  final Map<String, String> _coalescedNotifyReasons = {};

  /// Debounce window used by [notifyChangedCoalesced].
  @visibleForTesting
  Duration coalesceNotifyDelay = const Duration(milliseconds: 300);

  /// Optional test hook replacing [Timer] creation in [notifyChangedCoalesced]
  /// so tests can drive timer firing deterministically without wall-clock waits.
  @visibleForTesting
  VoidCallback? Function(Duration delay, VoidCallback callback)?
      coalescedTimerFactoryForTesting;

  /// Coalesces rapid bursts of mutations for the same [postKey] (e.g.
  /// multi-file `recordDriveRestore`) into a single listener notification.
  void notifyChangedCoalesced(String postKey, {String reason = 'mutation'}) {
    _coalescedNotifyTimers.remove(postKey)?.cancel();
    _coalescedNotifyTimerCancels.remove(postKey)?.call();
    _coalescedNotifyReasons[postKey] = reason;
    void fire() {
      _coalescedNotifyTimers.remove(postKey);
      _coalescedNotifyTimerCancels.remove(postKey);
      final resolvedReason = _coalescedNotifyReasons.remove(postKey) ?? reason;
      notifyChanged(resolvedReason);
    }

    final factory = coalescedTimerFactoryForTesting;
    if (factory != null) {
      final cancel = factory(coalesceNotifyDelay, fire);
      if (cancel != null) {
        _coalescedNotifyTimerCancels[postKey] = cancel;
      }
      return;
    }
    _coalescedNotifyTimers[postKey] = Timer(coalesceNotifyDelay, fire);
  }

  /// Notify every listener that history data changed.
  ///
  /// [reason] ends up in the device log so a bug report shows which mutation
  /// ran and how many rows it touched. One failing listener must not stop the
  /// others, so each call is guarded.
  void notifyChanged([String reason = 'mutation']) {
    _lastChangeReason = reason;
    if (_listeners.isEmpty) {
      DevLog.write(
        'HIST',
        'notify ($reason) but no listeners attached on $_id', // i18n:ignore 日志
        level: DevLogLevel.warn,
      );
      return;
    }
    DevLog.write(
      'HIST',
      'notify ($reason) -> ${_listeners.length} listener(s) on $_id',
    ); // i18n:ignore 日志
    for (final listener in List<VoidCallback>.of(_listeners)) {
      try {
        listener();
      } catch (e) {
        DevLog.write(
          'HIST',
          'listener threw: $e', // i18n:ignore 日志
          level: DevLogLevel.warn,
        );
      }
    }
  }

  static Future<void>? _closingForTesting;

  /// The close that [resetInstanceForTesting] has under way, if any. Unlike a
  /// reset, reading it closes nothing.
  @visibleForTesting
  static Future<void>? get closingForTesting => _closingForTesting;
  static Future<HistoryDb>? _injectedOpening;

  /// Old tearDown callbacks don't all await reset. A subsequent open waits
  /// for the old handles, but never for a simulated hung open.
  @visibleForTesting
  static Future<void> resetInstanceForTesting() {
    final previous = _closingForTesting;
    if (previous != null) return previous;
    if (_instances.isEmpty) return Future<void>.value();
    final cached = Map.of(_instances);
    final injected = _injectedOpening;
    _injectedOpening = null;
    // A widget's fake clock can stop as soon as its callback returns.
    return _closingForTesting = Zone.root.run<Future<void>>(
      () => _closeForTesting(cached, injected)
          .whenComplete(() => _closingForTesting = null),
    );
  }

  static Future<void> _closeForTesting(
    Map<String, Future<HistoryDb>> cached,
    Future<HistoryDb>? injected,
  ) async {
    final stores = _readyInstances.values.toSet();
    var failures = 0;
    for (final entry in cached.entries) {
      if (_readyInstances.containsKey(entry.key) ||
          identical(entry.value, injected)) {
        continue;
      }
      try {
        stores.add(await entry.value.timeout(const Duration(seconds: 2)));
      } on TimeoutException {
        // A widget can leave an open parked on its stopped fake clock.
        unawaited(
          _closeAbandonedForTesting(entry.key, entry.value).catchError((
            Object _,
          ) {
            debugPrint('[TEST_CLEANUP] type=sqlite count=1');
          }),
        );
      } catch (_) {
        // A failed open has no connection to close.
      }
    }
    for (final store in stores) {
      for (final timer in store._coalescedNotifyTimers.values) {
        timer.cancel();
      }
      store._coalescedNotifyTimers.clear();
      store._coalescedNotifyReasons.clear();
    }
    for (final handle in stores.map((store) => store._db).toSet()) {
      if (!handle.isOpen) continue;
      try {
        // Drain queued statements before sqflite marks the handle closed.
        await handle.rawQuery('SELECT 1').timeout(const Duration(seconds: 2));
      } catch (_) {
        // Still attempt close if the queue could not be drained.
      }
      try {
        await handle.close();
      } catch (_) {
        failures++;
      }
    }
    for (final entry in cached.entries) {
      if (identical(_instances[entry.key], entry.value)) {
        _instances.remove(entry.key);
        _readyInstances.remove(entry.key);
      }
    }
    if (failures != 0) {
      debugPrint('[TEST_CLEANUP] type=sqlite count=$failures');
    }
  }

  /// Closes the connection of an open that reset gave up on, unless a newer
  /// open uses it: sqflite shares one connection per file. Reached only from
  /// [resetInstanceForTesting], which the app never calls.
  static Future<void> _closeAbandonedForTesting(
    String key,
    Future<HistoryDb> opening,
  ) async {
    Object connection(HistoryDb store) => switch (store._db) {
      // ignore: invalid_use_of_visible_for_testing_member
      final BusyRetryDatabase db => db.connection,
      final db => db,
    };
    final store = await opening;
    final newer = _instances[key];
    if (newer != null && !identical(newer, opening)) {
      try {
        // It may hold the same connection without being ready yet.
        if (identical(connection(await newer), connection(store))) return;
      } catch (_) {
        // A failed open uses no connection.
      }
    }
    if (store._db.isOpen &&
        !_readyInstances.values.any(
          (db) => identical(connection(db), connection(store)),
        )) {
      await store._db.close();
    }
  }

  static void setInstanceForTesting(HistoryDb? db) {
    if (db == null) {
      _instances.remove(_defaultKey);
      _readyInstances.remove(_defaultKey);
    } else {
      _instances[_defaultKey] = Future.value(db);
      _readyInstances[_defaultKey] = db;
    }
  }

  @visibleForTesting
  static void setOpeningForTesting(Future<HistoryDb> opening) {
    _injectedOpening = opening;
    _instances[_defaultKey] = opening;
    _readyInstances.remove(_defaultKey);
  }

  /// One history store per database file, per isolate.
  ///
  /// The *future* is cached, not just the result: `instance()` is called from
  /// several places while the first `openDatabase` is still in flight (main()
  /// init, ParsePage's listener attach, the gallery locator). Caching only the
  /// finished instance let those concurrent callers each open their own
  /// `HistoryDb`, and the listener list — which lives on the instance — was
  /// then split: the page subscribed to an orphaned handle while the history
  /// page deleted through a different one, so `notify()` reported "no
  /// listeners attached".
  static final Map<String, Future<HistoryDb>> _instances = {};
  static final Map<String, HistoryDb> _readyInstances = {};

  /// Retry a timed-out open without replacing a healthy shared connection.
  static void retryPendingOpen() {
    if (!_readyInstances.containsKey(_defaultKey))
      _instances.remove(_defaultKey);
  }

  /// Cache key for the default database (the only one the app uses).
  static const String _defaultKey = '<default>';

  static Future<HistoryDb> instance({String? dbPath}) {
    final closing = _closingForTesting;
    if (closing != null) {
      return closing.then((_) => instance(dbPath: dbPath));
    }
    final key = dbPath ?? _defaultKey;
    final existing = _instances[key];
    if (existing != null) return existing;
    late final Future<HistoryDb> opening;
    opening = _open(dbPath).then(
      (db) {
        if (identical(_instances[key], opening)) _readyInstances[key] = db;
        return db;
      },
      onError: (Object error, StackTrace stack) {
        if (identical(_instances[key], opening)) _instances.remove(key);
        Error.throwWithStackTrace(error, stack);
      },
    );
    return _instances[key] = opening;
  }

  /// How long an open may take in all, except to create or upgrade the schema.
  @visibleForTesting
  static Duration openLimit = const Duration(seconds: 10);

  /// Files that were opened and did not get through [_prepare] yet.
  static final _unprepared = <String>{};

  /// While a connection opens, SQLite itself waits for the write lock.
  static const _openWaitMs = 5000;

  /// Opens a connection that is ready for use. [own] is one that no other
  /// engine shares; it is closed when a later step fails or comes too late.
  ///
  /// A failed openDatabase closes the connection for every engine that shares
  /// it. So it writes only to create or upgrade the schema. Everything else
  /// comes after it, where a busy statement is simply tried again.
  static Future<Database> _connect(
    String? dbPath, {
    required bool own,
    Database? lost,
  }) {
    final budget = OpenBudget(openLimit);
    var private = own;
    Future<Database> open() async {
      final path = dbPath ?? '${await getDatabasesPath()}/easysave_history.db';
      final opened = await _openSchema(path, own: private, budget: budget);
      try {
        final db = BusyRetryDatabase(opened, expired: () => budget.expired);
        await _setBusyTimeout(db, BusyRetryDatabase.waitMs);
        budget.check();
        // sqflite may return a connection that is open already.
        if (_unprepared.contains(path)) {
          await _prepare(db);
          _unprepared.remove(path);
        }
        budget.check();
        await _savePlatformNames(db);
        budget.check();
      } catch (error) {
        // sqflite would hand out a connection that is already closed again.
        if (private || _closedElsewhere(error)) await opened.close();
        rethrow;
      }
      return opened;
    }

    return budget.run(
      () async {
        // For the same reason.
        if (lost != null) await lost.close();
        try {
          return await open();
        } catch (error) {
          if (private || !_closedElsewhere(error)) rethrow;
        }
        // Another engine closed the shared connection meanwhile.
        private = true;
        _logReopen('stage=open');
        return open();
      },
      late: (db) {
        if (private) unawaited(db.close());
      },
    );
  }

  static bool _closedElsewhere(Object error) =>
      error is DatabaseException && error.isDatabaseClosedError();

  static void _logReopen(String detail) => unawaited(
    DevLog.write(
      'HistoryDb',
      'event=reopen reason=closed engine=$engine $detail',
    ),
  );

  static Future<Database> _openSchema(
    String path, {
    required bool own,
    required OpenBudget budget,
  }) {
    return retryWhileBusy(
      () => openDatabase(
        path,
        version: 12,
        singleInstance: !own,
        // Two engines (main UI isolate + background isolate) can hold a
        // connection to the same file. WAL lets readers work while a writer is
        // active; [BusyRetryDatabase] lets a writer wait for the lock.
        onConfigure: _applyPragmas,
        onOpen: (db) async {
          budget.resume();
          _unprepared.add(path);
          await _applyPragmas(db);
        },
        onCreate: (db, version) async {
          budget.pause();
          await db.execute(
            'CREATE TABLE history_records('
            'id INTEGER PRIMARY KEY AUTOINCREMENT,'
            'platform TEXT NOT NULL,'
            'platform_display_name TEXT,'
            'post_id TEXT NOT NULL,'
            'author_name TEXT,'
            'title TEXT,'
            'caption TEXT,'
            'ai_label TEXT,'
            'ai_label_source TEXT,'
            'thumbnail_url TEXT,'
            'post_url TEXT NOT NULL UNIQUE,'
            'file_count INTEGER NOT NULL,'
            'created_at INTEGER NOT NULL,'
            'items_json TEXT,'
            'files_json TEXT,'
            'is_deleted INTEGER DEFAULT 0,'
            'download_error TEXT,'
            'tags_updated_at INTEGER)',
          );
          await db.execute(_createFreeSpaceJournalSql);
          await _createHistoryTagTables(db);
          await createAutoFreeSchema(db);
        },
        onUpgrade: (db, oldVersion, newVersion) async {
          budget.pause();
          if (oldVersion < 2) {
            await db.execute(
              'ALTER TABLE history_records ADD COLUMN files_json TEXT',
            );
            final rows = await db.query('history_records');
            for (final row in rows) {
              final id = row['id'] as int;
              final postId = row['post_id'] as String;
              final authorName = row['author_name'] as String? ?? '';
              final createdAt = DateTime.fromMillisecondsSinceEpoch(
                (row['created_at'] as num).toInt(),
              );
              final itemsJson = row['items_json'] as String?;
              final inferred = inferHistoryFiles(
                postId: postId,
                authorName: authorName,
                createdAt: createdAt,
                itemsJson: itemsJson,
              );
              await db.update(
                'history_records',
                {
                  'files_json': jsonEncode([
                    for (final f in inferred) f.toMap(),
                  ]),
                },
                where: 'id = ?',
                whereArgs: [id],
              );
              DevLog.write(
                'HIST',
                'file rows written source=migration post=${DevLog.shortHash(postId)} count=${inferred.length}',
              );
            }
          }
          if (oldVersion < 3) {
            await db.execute(
              'ALTER TABLE history_records ADD COLUMN is_deleted INTEGER DEFAULT 0',
            );
          }
          if (oldVersion < 5) {
            await db.execute(
              'ALTER TABLE history_records ADD COLUMN platform_display_name TEXT',
            );
          }
          if (oldVersion < 4) {
            await db.execute(
              'ALTER TABLE history_records ADD COLUMN ai_label TEXT',
            );
            await db.execute(
              'ALTER TABLE history_records ADD COLUMN ai_label_source TEXT',
            );
          }
          if (oldVersion < 6) {
            await db.execute(
              'ALTER TABLE history_records ADD COLUMN download_error TEXT',
            );
          }
          if (oldVersion < 7) {
            await _cleanResidualFileRows(db);
          }
          if (oldVersion < 8) {
            await _ensureFilesJsonMd5SchemaV8(db);
          }
          if (oldVersion < 9) {
            await _ensureFilesJsonCloudOnlySchemaV9(db);
          }
          if (oldVersion < 10) {
            await db.execute(_createFreeSpaceJournalSql);
          }
          if (oldVersion < 11) {
            await db.execute(
              'ALTER TABLE history_records ADD COLUMN tags_updated_at INTEGER',
            );
            await _createHistoryTagTables(db);
          }
          if (oldVersion < 12) {
            await createAutoFreeSchema(db);
          }
        },
      ).whenComplete(budget.resume),
      expired: () => budget.expired,
    );
  }

  /// The writes after a file was opened.
  static Future<void> _prepare(Database db) async {
    // Operational barrier, separate from backed-up history schema/data.
    await db.execute(
      'CREATE TABLE IF NOT EXISTS download_delete_barriers('
      'platform TEXT NOT NULL, post_id TEXT NOT NULL, deleted_at INTEGER NOT NULL,'
      'PRIMARY KEY(platform, post_id))',
    );
    await db.execute(
      'CREATE TABLE IF NOT EXISTS removed_posts('
      'platform TEXT NOT NULL, post_id TEXT NOT NULL, PRIMARY KEY(platform, post_id))',
    );
    await db.execute(
      'CREATE TABLE IF NOT EXISTS resolved_post_links('
      'link_key TEXT PRIMARY KEY, platform TEXT NOT NULL, post_id TEXT NOT NULL)',
    );
    await db.execute(_createFreeSpaceJournalSql);
    await db.execute(
      'CREATE INDEX IF NOT EXISTS history_visible_recent '
      'ON history_records(is_deleted, created_at DESC, id DESC)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS history_post_id_folded '
      'ON history_records(LOWER(post_id))',
    );
    await _deleteOrphanPostTags(db);
  }

  /// Save names while a site is known, so later removal keeps records legible.
  static Future<void> _savePlatformNames(Database db) async {
    for (final site in SiteRegistry.current.sites) {
      await db.update(
        'history_records',
        {'platform_display_name': site.displayName},
        where:
            '(platform = ? OR platform = ?) AND (platform_display_name IS NULL OR platform_display_name = ?)',
        whereArgs: [site.id, site.platform, ''],
      );
    }
  }

  static Future<HistoryDb> _open(String? dbPath) async {
    final opened = await _connect(dbPath, own: ownConnection);
    // Every write from here on, in every engine, waits for the lock.
    final db = BusyRetryDatabase(
      opened,
      // A new database in memory would be empty.
      reopen: dbPath == inMemoryDatabasePath
          ? null
          : (lost) => _reopen(dbPath, lost),
    );
    final historyDb = HistoryDb._(
      db,
      isShadowInstance: dbPath != null && dbPath != _defaultKey,
    );
    if (dbPath == null) {
      try {
        // Tags restored before build 213 have no time of use.
        await _fillTagUseTimes(db);
      } catch (error) {
        // It only affects their order; the next start tries again.
        DevLog.write('HIST', 'tag_use_times failed type=${error.runtimeType}');
      }
      unawaited(DriveUploadService.tagSyncStatus(reconcile: true));
      DevLog.write(
        'HIST',
        'instance opened #${identityHashCode(historyDb)}',
      ); // i18n:ignore 日志
    }
    return historyDb;
  }

  /// Another engine closed the connection it shared with this one. The new one
  /// is not shared: opening the shared one again would roll back whatever
  /// transaction that engine is in.
  static Future<Database> _reopen(String? dbPath, Database lost) async {
    final watch = Stopwatch()..start();
    var ok = false;
    try {
      final db = await _connect(dbPath, own: true, lost: lost);
      ok = true;
      return db;
    } finally {
      _logReopen('ok=${ok ? 1 : 0} ms=${watch.elapsedMilliseconds}');
    }
  }

  /// Insert or merge a history record. The whole read-merge-write runs in one
  /// transaction so two engines writing at the same time cannot lose files
  /// (the second writer waits for the lock, see [BusyRetryDatabase]).
  /// Apply the concurrency pragmas. Every `PRAGMA` that returns a value must
  /// go through [Database.rawQuery] — sqflite's `execute` rejects statements
  /// with a result set ("Queries can be performed using ... rawQuery only").
  /// The result set is consumed so the statement really runs.
  static Future<void> _applyPragmas(Database db) async {
    await _setBusyTimeout(db, _openWaitMs);
    try {
      final rows = await db.rawQuery('PRAGMA journal_mode=WAL');
      final mode = rows.isEmpty ? '' : '${rows.first.values.first}';
      if (mode.toLowerCase() != 'wal') {
        DevLog.write('V16DB', 'journal_mode is "$mode" (expected wal)');
      }
    } catch (e) {
      DevLog.write('V16DB', 'WAL not enabled ($e)');
    }
    try {
      final rows = await db.rawQuery('PRAGMA synchronous=NORMAL');
      // Touch the cursor so the statement is actually executed.
      if (rows.isNotEmpty) rows.first.values.first;
    } catch (e) {
      DevLog.write('V16DB', 'synchronous not set ($e)');
    }
  }

  static Future<void> _setBusyTimeout(Database db, int waitMs) async {
    try {
      final rows = await db.rawQuery(
        'PRAGMA busy_timeout=$waitMs',
      );
      final value = rows.isEmpty ? '' : '${rows.first.values.first}';
      if (value != '$waitMs') {
        DevLog.write('V16DB', 'busy_timeout is "$value"');
      }
    } catch (e) {
      DevLog.write('V16DB', 'busy_timeout not set ($e)');
    }
  }

  /// Insert or merge a history record.
  ///
  /// When [restoreDeleted] is true, merging will clear the isDeleted flag,
  /// restoring soft-deleted records. This should only be true for rebuild
  /// operations **and for user-initiated saves** (the user asked for this post
  /// to be saved again, so a record they had deleted must come back). Recovery
  /// paths (startup, batch adoption) keep the deletion state.
  Future<void> upsert(
    HistoryRecord record, {
    bool restoreDeleted = false,
    bool userSave = false,
    int? downloadStartedAt,
    String source = 'unspecified',
    Future<bool> Function(String mediaId)? isMediaPresent,
  }) async {
    validateHistoryFiles(record.files);
    DevLog.write(
      'HIST', // i18n:ignore 日志
      'history write post=${DevLog.shortHash(record.postId)} files=${record.files.length} '
          'restoreDeleted=$restoreDeleted',
    );
    final isRecovery = source == 'download-recovery';
    final locator = GalleryLocatorService.instance;
    final presenceProbe =
        isMediaPresent ??
        ((locator.hasAccess || locator.presenceProbeForTesting != null)
            ? locator.isPresent
            : null);
    final validMediaIds = <String>{};
    if (isRecovery && presenceProbe != null) {
      final preExisting =
          await _getByPostUrl(_db, record.postUrl, includeDeleted: true) ??
          await _getByPostId(
            _db,
            record.postId,
            includeDeleted: true,
            platform: record.platform,
          );
      final candidateIds = <String>{
        for (final f in record.files)
          if (f.mediaId != null && f.mediaId!.isNotEmpty) f.mediaId!,
        if (preExisting != null)
          for (final f in preExisting.files)
            if (f.mediaId != null && f.mediaId!.isNotEmpty) f.mediaId!,
      };
      for (final id in candidateIds) {
        try {
          if (await presenceProbe(id)) {
            validMediaIds.add(id);
          }
        } catch (_) {}
      }
    }
    HistoryRecord? committedRecord;
    HistoryRecord? existingSnapshot;
    var mergedKept = 0;
    var mergedDropped = 0;
    final writtenCount = await _writeTransaction<int?>((txn) async {
      final removed = await txn.query(
        'removed_posts',
        where: 'platform = ? AND post_id = ?',
        whereArgs: [record.platform, record.postId],
      );
      if (removed.isNotEmpty) {
        if (!userSave) return null;
        await txn.delete(
          'removed_posts',
          where: 'platform = ? AND post_id = ?',
          whereArgs: [record.platform, record.postId],
        );
      }
      if (downloadStartedAt != null) {
        final barriers = await txn.query(
          'download_delete_barriers',
          where: 'platform = ? AND post_id = ?',
          whereArgs: [record.platform, record.postId],
        );
        if (barriers.isNotEmpty &&
            (barriers.first['deleted_at'] as int) >= downloadStartedAt)
          return null;
      }
      final existing =
          await _getByPostUrl(txn, record.postUrl, includeDeleted: true) ??
          await _getByPostId(
            txn,
            record.postId,
            includeDeleted: true,
            platform: record.platform,
          );
      existingSnapshot = existing;
      if (existing != null) {
        final recordByMediaId = <String, HistoryFile>{
          for (final f in record.files)
            if (f.mediaId != null && f.mediaId!.isNotEmpty) f.mediaId!: f,
        };

        // Only rows confirmed to exist in the album may join the new write, and
        // a record the user deleted contributes post-level information only.
        // Its file rows were dropped when it was deleted; resurrecting them with
        // a later download of the same post was what made the history show more
        // files than the album holds.
        //
        // Rows the user deleted *inside* the post join too: a save of another
        // item must not forget which ones they removed. Writing one of those
        // indices again replaces its row with the new (found) one, which is the
        // user asking for it back.
        final carried = existing.isDeleted
            ? const <HistoryFile>[]
            : existing.files.where(
                (f) =>
                    isSavedHistoryFile(f) ||
                    isDeletedHistoryFile(f) ||
                    isCloudOnlyHistoryFile(f) ||
                    (isRecovery &&
                        (f.status == FileStatus.notFound ||
                            f.status == FileStatus.unknown)),
              );
        final carriedKeys = <String>{};
        final fileMap = <String, HistoryFile>{};
        for (final f in carried) {
          final key = '${f.itemIndex}_${f.isImage}';
          carriedKeys.add(key);
          // The same physical album file written again is not a new file. A
          // recovery write decides row by row below and often keeps the stored
          // row, so dropping it here would lose the file altogether.
          if (!isRecovery &&
              f.mediaId != null &&
              recordByMediaId.containsKey(f.mediaId)) {
            continue;
          }
          fileMap[key] = f;
        }
        final existingByKey = <String, HistoryFile>{
          for (final f in existing.files) '${f.itemIndex}_${f.isImage}': f,
        };
        for (final f in record.files) {
          final key = '${f.itemIndex}_${f.isImage}';
          if (isRecovery) {
            final cur = existingByKey[key];
            final incomingId = f.mediaId?.trim() ?? '';
            final incomingValid =
                incomingId.isNotEmpty &&
                (presenceProbe == null || validMediaIds.contains(incomingId));
            // One album file belongs to one row. Only an unconfirmed row gives
            // its file up to the item the recovery proved.
            final holder = incomingId.isEmpty
                ? null
                : fileMap.entries
                      .where(
                        (e) => e.key != key && e.value.mediaId == incomingId,
                      )
                      .firstOrNull;
            if (holder != null) {
              final status = holder.value.status;
              final unconfirmed =
                  status == FileStatus.unknown || status == FileStatus.notFound;
              if (cur != null || !unconfirmed || !incomingValid) continue;
              fileMap.remove(holder.key);
            }
            if (cur != null) {
              if (cur.status == FileStatus.cloudOnly ||
                  cur.status == FileStatus.deleted) {
                continue;
              }
              if (cur.status == FileStatus.found &&
                  cur.mediaId != null &&
                  cur.mediaId!.isNotEmpty &&
                  (presenceProbe == null ||
                      validMediaIds.contains(cur.mediaId!))) {
                continue;
              }
              if ((cur.status == FileStatus.unknown ||
                      cur.status == FileStatus.notFound ||
                      cur.status == FileStatus.found) &&
                  incomingValid) {
                fileMap[key] = f;
              }
              continue;
            }
            if (incomingValid || f.status != FileStatus.found) {
              fileMap[key] = f;
            }
            continue;
          }
          fileMap[key] = f;
        }
        final sortedFiles = fileMap.values.toList()
          ..sort((a, b) {
            final cmp = a.itemIndex.compareTo(b.itemIndex);
            if (cmp != 0) return cmp;
            return (a.isImage ? 0 : 1).compareTo(b.isImage ? 0 : 1);
          });
        // An inferred 0-based row can already be stored next to the 1-based row
        // written with the real provenance; collapse them before persisting.
        var mergedFiles = repairHistoryFiles(sortedFiles) ?? sortedFiles;
        if (isRecovery && !existing.isDeleted) {
          // Recovery may confirm or add files, never forget one. A deleted
          // record is left alone: its rows are not carried on purpose.
          final stored = repairHistoryFiles(existing.files) ?? existing.files;
          if (mergedFiles.length < stored.length ||
              mergedFiles.where(isSavedHistoryFile).length <
                  stored.where(isSavedHistoryFile).length) {
            DevLog.write(
              'HIST',
              'file rows kept source=$source '
                  'post=${DevLog.shortHash(record.postId)} '
                  'reason=recovery_would_shrink stored=${stored.length} '
                  'proposed=${mergedFiles.length}',
              level: DevLogLevel.warn,
            );
            mergedFiles = stored;
          }
        }
        validateHistoryFiles(mergedFiles);
        // Diagnostics: how many rows the existing record contributed to this
        // write and how many unconfirmed rows were left out.
        mergedKept = fileMap.keys.where(carriedKeys.contains).length;
        mergedDropped = existing.files.length - carriedKeys.length;

        final hasNewFiles = record.files.any(
          (file) => !carriedKeys.contains('${file.itemIndex}_${file.isImage}'),
        );
        // A user-initiated save sets the record's time to *this* save when it
        // actually brings files (new files or a fresh download batch): a
        // re-download must sort into 今天 like 「最近保存」 lists it. Repeatedly
        // associating files the album already holds (gallery_locator passes no
        // downloadStartedAt) is not a save, so it preserves the earlier time;
        // recovery, rebuild and backup-restore writes (userSave: false) do the
        // same (v1.11 build 59).
        final userSaveNow =
            userSave && (hasNewFiles || downloadStartedAt != null);
        final resolvedCreatedAt =
            userSaveNow || (restoreDeleted && userSave && existing.isDeleted)
            ? record.createdAt
            : record.createdAt.isBefore(existing.createdAt)
            ? record.createdAt
            : existing.createdAt;

        final resolvedDownloadError =
            isRecovery &&
                record.files.isEmpty &&
                mergedFiles.any(
                  (f) => isSavedHistoryFile(f) || isCloudOnlyHistoryFile(f),
                )
            ? null
            : record.downloadError;
        final mergedRecord = HistoryRecord(
          id: existing.id,
          platform: record.platform,
          platformDisplayName:
              record.platformDisplayName ?? existing.platformDisplayName,
          postId: record.postId,
          authorName: record.authorName?.trim().isNotEmpty == true
              ? record.authorName
              : existing.authorName,
          title: (record.title?.isNotEmpty == true)
              ? record.title
              : existing.title,
          caption: (record.caption?.isNotEmpty == true)
              ? record.caption
              : existing.caption,
          aiLabel: record.aiLabel?.trim().isNotEmpty == true
              ? record.aiLabel
              : existing.aiLabel,
          aiLabelSource: record.aiLabelSource?.trim().isNotEmpty == true
              ? record.aiLabelSource
              : existing.aiLabelSource,
          thumbnailUrl: record.thumbnailUrl ?? existing.thumbnailUrl,
          postUrl: record.postUrl,
          fileCount: mergedFiles.where(isSavedHistoryFile).length,
          createdAt: resolvedCreatedAt,
          itemsJson: record.itemsJson ?? existing.itemsJson,
          files: mergedFiles,
          // Only restore deleted records when explicitly requested (rebuild flow)
          isDeleted: restoreDeleted ? false : existing.isDeleted,
          // The newest write states the download outcome: a placeholder or a
          // successful save clears it, a failed terminal write or restore sets it.
          downloadError: resolvedDownloadError,
          tagsUpdatedAt: existing.postKey == record.postKey
              ? existing.tagsUpdatedAt
              : await _historyTagVersion(txn, record.postKey),
        );
        final nextMap = mergedRecord.toMap();
        final prevMap = existing.toMap();
        final unchanged =
            nextMap.length == prevMap.length &&
            nextMap.entries.every((e) => prevMap[e.key] == e.value);
        if (unchanged) {
          committedRecord = existing;
          return null;
        }
        await txn.update(
          'history_records',
          nextMap,
          where: 'id = ?',
          whereArgs: [existing.id],
        );
        committedRecord = mergedRecord;
        return mergedFiles.length;
      }

      final tagVersion = await _historyTagVersion(txn, record.postKey);
      final insertedId = await txn.insert('history_records', {
        ...record.toMap(),
        'file_count': record.savedFiles.length,
        'tags_updated_at': tagVersion,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
      committedRecord = HistoryRecord.fromMap({
        ...record.toMap(),
        'id': insertedId,
        'tags_updated_at': tagVersion,
      });
      return record.files.length;
    });
    if (writtenCount != null) {
      if (committedRecord != null) _remember(committedRecord!);
      final writtenFiles = committedRecord?.files ?? record.files;
      _notifyFileMediaIdsRewritten(
        oldFiles: existingSnapshot?.files ?? const [],
        newFiles: writtenFiles,
      );
      if (existingSnapshot != null &&
          existingSnapshot!.files.isNotEmpty &&
          mergedKept == 0 &&
          (source == 'gallery-scan' || source == 'settle_repair')) {
        _logRowReplacedIfNeeded(
          postId: record.postId,
          source: source,
          oldFiles: existingSnapshot!.files,
          newFiles: writtenFiles,
        );
      }
      DevLog.write(
        'HIST',
        'file rows written source=$source post=${DevLog.shortHash(record.postId)} '
            'count=$writtenCount kept=$mergedKept dropped=$mergedDropped',
      );
      logRefreshTrigger(record.postId, 'notify-upsert');
      notifyChanged('upsert post=${DevLog.shortHash(record.postId)}');
    }
  }

  /// Refresh only metadata of an existing record; never restore deletion or
  /// change its saved time merely because a preview was opened.
  Future<ParsedPost> mergeParsedPost(ParsedPost fresh) async {
    final old = await getByPostUrl(fresh.url) ?? await getByPostId(fresh.id);
    if (old == null) return fresh;
    String? nonempty(String? value, String? fallback) =>
        value?.trim().isNotEmpty == true ? value : fallback;
    final oldPost = old.toPost();
    final merged = ParsedPost(
      platform: fresh.platform,
      id: fresh.id,
      url: fresh.url,
      author: PostAuthor(
        name: nonempty(fresh.author.name, old.authorName),
        id: fresh.author.id,
      ),
      items: fresh.items.isNotEmpty ? fresh.items : oldPost.items,
      title: nonempty(fresh.title, old.title),
      caption: nonempty(fresh.caption, old.caption),
      publishedAt: fresh.publishedAt,
      aiLabel: fresh.aiLabel?.text.trim().isNotEmpty == true
          ? fresh.aiLabel
          : oldPost.aiLabel,
    );
    final itemsJson = fresh.items.isNotEmpty
        ? jsonEncode([for (final item in fresh.items) item.toJson()])
        : old.itemsJson;
    if (old.authorName == merged.author.name &&
        old.title == merged.title &&
        old.caption == merged.caption &&
        old.aiLabel == merged.aiLabel?.text &&
        old.aiLabelSource == merged.aiLabel?.source &&
        old.itemsJson == itemsJson)
      return merged;
    await _db.update(
      'history_records',
      {
        'author_name': merged.author.name,
        'title': merged.title,
        'caption': merged.caption,
        'ai_label': merged.aiLabel?.text,
        'ai_label_source': merged.aiLabel?.source,
        if (fresh.items.isNotEmpty)
          'items_json': jsonEncode([
            for (final item in fresh.items) item.toJson(),
          ]),
      },
      where: 'id = ?',
      whereArgs: [old.id],
    );
    notifyChanged('metadata refreshed');
    return merged;
  }

  Future<bool> recordDriveRestore({
    required String platform,
    required String postId,
    required String assetId,
    required String driveFileId,
    required String mediaId,
    required String filename,
    required int startedAt,
    int? startedAtMicros,
    String? relativePath,
    String? md5,
    int? size,
  }) async {
    final result = await _writeTransaction((txn) async {
      final record = await _getByPostId(
        txn,
        postId,
        includeDeleted: true,
        platform: platform,
      );
      if (record == null) return null;
      final barriers = await txn.query(
        'download_delete_barriers',
        where: 'platform = ? AND post_id = ? AND deleted_at >= ?',
        // Legacy transfer jobs only have the native creation time in ms.
        whereArgs: [
          record.platform,
          postId,
          startedAtMicros ?? startedAt * Duration.microsecondsPerMillisecond,
        ],
        limit: 1,
      );
      if (barriers.isNotEmpty) return null;
      final files = List<HistoryFile>.of(record.files);
      final index = files.indexWhere(
        (file) =>
            DriveBackupCoordinator.assetIdForFile(record, file) == assetId,
      );
      if (index < 0) return null;
      final original = files[index];
      final kind = DriveBackupCoordinator.restoreKind(record, original.itemIndex);
      if (kind == RestoreKind.ambiguous) return null;
      if (kind == RestoreKind.live) {
        final pair = files.where((f) => f.itemIndex == original.itemIndex);
        final id = pair.map((f) => f.pairId).whereType<String>()
            .where((id) => id.isNotEmpty).firstOrNull ?? '$postId#${original.itemIndex}';
        for (var i = 0; i < files.length; i++) {
          if (files[i].itemIndex == original.itemIndex) {
            files[i] = files[i].copyWith(pairId: id);
          }
        }
      }
      files[index] = files[index].copyWith(
        status: FileStatus.found,
        driveFileId: driveFileId,
        filename: filename,
        mediaId: mediaId,
        relativePath: relativePath,
        size: size,
        md5: md5,
        rowVer: 'download',
        clearFreedAt: true,
      );
      validateHistoryFiles(files);
      await txn.update(
        'history_records',
        {
          'files_json': jsonEncode([for (final file in files) file.toMap()]),
          'file_count': files.where(isSavedHistoryFile).length,
          'is_deleted': 0,
          'download_error': null,
        },
        where: 'id = ?',
        whereArgs: [record.id],
      );
      await _settleAutoFreeRestore(
        txn,
        assetId,
        md5,
        DateTime.now().millisecondsSinceEpoch,
      );
      return (record: record, files: files);
    });
    if (result == null) return false;
    _knownRecords.removeWhere((_, record) => record.id == result.record.id);
    _notifyFileMediaIdsRewritten(
      oldFiles: result.record.files,
      newFiles: result.files,
    );
    notifyChangedCoalesced(
      '${platform.trim().toLowerCase()}:${postId.trim()}',
      reason: 'recordDriveRestore post=${DevLog.shortHash(postId)}',
    );
    return true;
  }

  Future<void> updateFiles(
    int id,
    List<HistoryFile> files, {
    String source = 'unspecified',
    bool restoreDeleted = false,
  }) async {
    return withPostLock(id, () async {
      validateHistoryFiles(files);
      final normalized = repairHistoryFiles(files) ?? files;
      final encoded = jsonEncode([for (final f in normalized) f.toMap()]);
      final records = await _db.query(
        'history_records',
        columns: ['post_id', 'files_json', 'is_deleted'],
        where: 'id = ?',
        whereArgs: [id],
        limit: 1,
      );
      if (records.isEmpty) return;
      final currentJson = records.first['files_json'] as String?;
      final currentDeleted =
          (records.first['is_deleted'] as num?)?.toInt() ?? 0;
      if (currentJson == encoded && (!restoreDeleted || currentDeleted == 0)) {
        return;
      }
      List<HistoryFile> oldFiles = const [];
      if (currentJson != null && currentJson.isNotEmpty) {
        try {
          oldFiles = (jsonDecode(currentJson) as List)
              .whereType<Map>()
              .map((m) => HistoryFile.fromMap(m.cast<String, Object?>()))
              .toList();
        } catch (_) {}
      }
      final rows = await _db.update(
        'history_records',
        {
          'files_json': encoded,
          'file_count': normalized.where(isSavedHistoryFile).length,
          if (restoreDeleted) 'is_deleted': 0,
        },
        where: 'id = ?',
        whereArgs: [id],
      );
      if (rows > 0) {
        _notifyFileMediaIdsRewritten(oldFiles: oldFiles, newFiles: normalized);
        final postId = '${records.first['post_id']}';
        DevLog.write(
          'HIST',
          'file rows written source=$source post=${DevLog.shortHash(postId)} count=${normalized.length}',
        );
        logRefreshTrigger(
          postId,
          source == 'thumb-repair' ? 'thumb-repair' : 'notify-upsert',
        );
        notifyChanged('updateFiles id=$id rows=$rows');
      }
      _knownRecords.removeWhere((_, record) => record.id == id);
    });
  }

  /// Notes the source information id now inside [file], and nothing else.
  Future<void> setFileAssetId(int id, HistoryFile file, String assetId) =>
      withPostLock(id, () async {
        final rows = await _db.query('history_records', where: 'id = ?', whereArgs: [id]);
        if (rows.isEmpty) return;
        final files = HistoryRecord.fromMap(rows.single).files.toList();
        final index = files.indexWhere(
          (f) => f.itemIndex == file.itemIndex && f.isImage == file.isImage,
        );
        if (index < 0 || files[index].assetId == assetId) return;
        files[index] = files[index].copyWith(assetId: assetId);
        await updateFiles(id, files, source: 'backfill');
      });

  /// A download, restore or intentional deletion may have raced the album probe.
  Future<void> markReleaseAbsent(HistoryRecord observed, HistoryFile file) async {
    final id = observed.id;
    if (id == null || file.status != FileStatus.found) return;
    await withPostLock(id, () async {
      final changed = await _writeTransaction((txn) async {
        final rows = await txn.query('history_records', where: 'id = ?', whereArgs: [id]);
        if (rows.isEmpty) return false;
        final current = HistoryRecord.fromMap(rows.single);
        if (current.isDeleted || current.postKey != observed.postKey) return false;
        final files = current.files.toList();
        final index = files.indexWhere((f) =>
            f.itemIndex == file.itemIndex && f.isImage == file.isImage);
        if (index < 0 || jsonEncode(files[index].toMap()) != jsonEncode(file.toMap())) {
          return false;
        }
        files[index] = file.copyWith(status: FileStatus.notFound);
        await txn.update('history_records', {
          'files_json': jsonEncode([for (final f in files) f.toMap()]),
          'file_count': files.where(isSavedHistoryFile).length,
        }, where: 'id = ?', whereArgs: [id]);
        return true;
      });
      if (changed) {
        _knownRecords.remove(observed.postKey);
        notifyChanged('release album absence');
      }
    });
  }

  /// Whether [record] exists but knows no file at all. Rows the user deleted,
  /// freed to the cloud or lost from the album are knowledge, so a post holding
  /// one of those is not affected.
  static bool lacksFileRows(HistoryRecord record) =>
      !record.isDeleted &&
      record.files.every(
        (f) =>
            f.status == FileStatus.unknown &&
            (f.mediaId?.isEmpty ?? true) &&
            (f.assetId?.isEmpty ?? true),
      );

  /// Visible posts whose file rows are missing, see [lacksFileRows].
  Future<List<HistoryRecord>> recordsWithoutFiles() async {
    final rows = await _db.query(
      'history_records',
      where: 'is_deleted = 0 AND file_count = 0',
    );
    return rows.map(HistoryRecord.fromMap).where(lacksFileRows).toList();
  }

  /// Link album [files] to a post that lost its rows (v1.19.1). The row is read
  /// again inside the transaction, so a download, a deletion or a restore that
  /// finished during the album scan wins and nothing is written.
  Future<bool> relinkMissingFiles(int id, List<HistoryFile> files) async {
    if (files.isEmpty) return false;
    return withPostLock(id, () async {
      final result = await _writeTransaction((txn) async {
        final rows = await txn.query(
          'history_records',
          where: 'id = ?',
          whereArgs: [id],
          limit: 1,
        );
        if (rows.isEmpty) return null;
        final current = HistoryRecord.fromMap(rows.single);
        if (!lacksFileRows(current)) return null;
        final linked = [...files]
          ..sort((a, b) {
            final cmp = a.itemIndex.compareTo(b.itemIndex);
            return cmp != 0
                ? cmp
                : (a.isImage ? 0 : 1).compareTo(b.isImage ? 0 : 1);
          });
        validateHistoryFiles(linked);
        await txn.update(
          'history_records',
          {
            'files_json': jsonEncode([for (final f in linked) f.toMap()]),
            'file_count': linked.where(isSavedHistoryFile).length,
          },
          where: 'id = ?',
          whereArgs: [id],
        );
        return (postId: current.postId, old: current.files, files: linked);
      });
      if (result == null) return false;
      _knownRecords.removeWhere((_, record) => record.id == id);
      _notifyFileMediaIdsRewritten(
        oldFiles: result.old,
        newFiles: result.files,
      );
      final post = DevLog.shortHash(result.postId);
      DevLog.write(
        'HIST',
        'file rows written source=startup-relink post=$post '
            'count=${result.files.length}',
      );
      logRefreshTrigger(result.postId, 'notify-upsert');
      notifyChanged('startup relink post=$post');
      return true;
    });
  }

  /// Apply scan results to the current database rows, not the snapshot that
  /// was read before the asynchronous album lookup.
  Future<List<HistoryFile>> syncScannedFiles(
    int id,
    List<HistoryFile> before,
    List<HistoryFile> scanned,
  ) async {
    if (before.length != scanned.length) {
      throw ArgumentError('Scan results must match the input file list');
    }
    return withPostLock(id, () async {
      final result = await _writeTransaction((txn) async {
        final rows = await txn.query(
          'history_records',
          where: 'id = ?',
          whereArgs: [id],
          limit: 1,
        );
        if (rows.isEmpty) throw StateError('History record no longer exists');
        final record = HistoryRecord.fromMap(rows.first);
        final changes = <String, (HistoryFile, HistoryFile)>{};
        for (var i = 0; i < before.length; i++) {
          final old = before[i], updated = scanned[i];
          if (old.itemIndex != updated.itemIndex ||
              old.isImage != updated.isImage) {
            throw ArgumentError('Scan cannot change file identity');
          }
          changes['${old.itemIndex}_${old.isImage}'] = (old, updated);
        }
        final merged = <HistoryFile>[];
        final claimedMediaIds = record.files
            .map((file) => file.mediaId)
            .whereType<String>()
            .where((id) => id.isNotEmpty)
            .toSet();
        var skippedUserDeleted = 0;
        for (final current in record.files) {
          if (isDeletedHistoryFile(current)) {
            skippedUserDeleted++;
            merged.add(current);
            continue;
          }
          final change = changes['${current.itemIndex}_${current.isImage}'];
          final proposedId = change?.$2.mediaId;
          if (change == null ||
              current.filename != change.$1.filename ||
              current.mediaId != change.$1.mediaId ||
              current.assetId != change.$1.assetId ||
              (proposedId != null &&
                  proposedId.isNotEmpty &&
                  proposedId != current.mediaId &&
                  claimedMediaIds.contains(proposedId))) {
            merged.add(current);
          } else {
            if (proposedId != null && proposedId.isNotEmpty)
              claimedMediaIds.add(proposedId);
            if (change.$2.status == FileStatus.notFound &&
                current.status == FileStatus.cloudOnly) {
              merged.add(current);
              continue;
            }
            if (change.$2.status == FileStatus.notFound &&
                current.status == FileStatus.unknown &&
                current.mediaId == null &&
                current.assetId == null)
              continue;
            // Deterministic source priority: a download-written mediaId must
            // not be overwritten by gallery-scan with a different or empty id.
            final hasCurrentId =
                current.mediaId != null && current.mediaId!.isNotEmpty;
            final keepDownloadId = current.rowVer == 'download' && hasCurrentId;
            final nextMediaId = keepDownloadId
                ? current.mediaId
                : (proposedId != null && proposedId.isNotEmpty
                      ? proposedId
                      : current.mediaId);
            final changedByScan =
                nextMediaId != current.mediaId ||
                change.$2.status != current.status ||
                (change.$2.relativePath != null &&
                    change.$2.relativePath != current.relativePath);
            merged.add(
              current.copyWith(
                mediaId: nextMediaId,
                status: change.$2.status,
                relativePath: change.$2.relativePath,
                rowVer: changedByScan ? 'gallery-scan' : current.rowVer,
              ),
            );
          }
        }
        final repaired = repairHistoryFiles(merged) ?? merged;
        validateHistoryFiles(repaired);
        final encoded = jsonEncode([for (final file in repaired) file.toMap()]);
        final changed = encoded != rows.first['files_json'];
        if (changed) {
          await txn.update(
            'history_records',
            {
              'files_json': encoded,
              'file_count': repaired.where(isSavedHistoryFile).length,
            },
            where: 'id = ?',
            whereArgs: [id],
          );
        }
        final kept = repaired.where(isSavedHistoryFile).length;
        final removed = record.files.length - repaired.length;
        return (
          oldFiles: record.files,
          files: repaired,
          postId: record.postId,
          changed: changed,
          kept: kept,
          removed: removed,
          skippedUserDeleted: skippedUserDeleted,
        );
      });
      if (result.changed) {
        _knownRecords.removeWhere((_, record) => record.id == id);
        _notifyFileMediaIdsRewritten(
          oldFiles: result.oldFiles,
          newFiles: result.files,
        );
        if (result.kept == 0 && result.oldFiles.isNotEmpty) {
          _logRowReplacedIfNeeded(
            postId: result.postId,
            source: 'gallery-scan',
            oldFiles: result.oldFiles,
            newFiles: result.files,
          );
        }
        DevLog.write(
          'HIST',
          'file rows written source=gallery-scan post=${DevLog.shortHash(result.postId)} count=${result.files.length} kept=${result.kept} removed=${result.removed} skippedUserDeleted=${result.skippedUserDeleted}',
        );
        logRefreshTrigger(result.postId, 'gallery-scan');
        notifyChanged('gallery scan post=${DevLog.shortHash(result.postId)}');
      }
      return result.files;
    });
  }

  /// Rewrite one stored record whose `files_json` still carries the 0-based or
  /// duplicated rows left by the old inference path. Only the database row
  /// changes: no album file is deleted, renamed or rewritten.
  Future<HistoryRecord> _persistFileRepair(HistoryRecord record) async {
    final id = record.id;
    if (id == null) return record;
    while (_activeFileRepair != null) {
      await _activeFileRepair;
    }
    final finished = Completer<void>();
    _activeFileRepair = finished.future;
    try {
      final result = await _writeTransaction((txn) async {
        final rows = await txn.query(
          'history_records',
          where: 'id = ?',
          whereArgs: [id],
          limit: 1,
        );
        if (rows.isEmpty)
          return (record: record, deleted: 0, updated: 0, verified: false);
        final row = rows.first;
        final raw = row['files_json'] as String?;
        if (!historyFilesNeedRepair(raw)) {
          return (
            record: HistoryRecord.fromMap(row),
            deleted: 0,
            updated: 0,
            verified: false,
          );
        }
        final decoded = jsonDecode(raw!) as List;
        final files = [
          for (final item in decoded)
            if (item is Map) HistoryFile.fromMap(item.cast<String, Object?>()),
        ];
        final repaired = repairHistoryFiles(files)!;
        final details = files
            .map((f) {
              final mediaId = f.mediaId;
              final safeId =
                  mediaId != null &&
                      RegExp(r'^[A-Za-z0-9_-]+$').hasMatch(mediaId)
                  ? mediaId
                  : '-';
              return 'index=${f.itemIndex},mediaId=$safeId,assetId=${f.assetId != null && f.assetId!.isNotEmpty ? 1 : 0}';
            })
            .join(';');
        DevLog.write(
          'HIST',
          'file rows before repair post=${DevLog.shortHash(record.postId)} count=${files.length} rows=[$details]',
        );
        final updated = await txn.update(
          'history_records',
          {
            'files_json': jsonEncode([for (final f in repaired) f.toMap()]),
            'file_count': repaired.where(isSavedHistoryFile).length,
          },
          where: 'id = ?',
          whereArgs: [id],
        );
        final verifiedRows = await txn.query(
          'history_records',
          where: 'id = ?',
          whereArgs: [id],
          limit: 1,
        );
        final verifiedJson = verifiedRows.first['files_json'] as String;
        final verifiedCount = (jsonDecode(verifiedJson) as List).length;
        if (updated != 1 ||
            verifiedCount != repaired.length ||
            historyFilesNeedRepair(verifiedJson)) {
          throw StateError('History file repair verification failed');
        }
        return (
          record: HistoryRecord.fromMap(verifiedRows.first),
          deleted: files.length - repaired.length,
          updated: updated,
          verified: true,
        );
      });
      if (result.verified) {
        final repairedIds = _writtenMediaIds(result.record.files);
        if (repairedIds.isNotEmpty) {
          onFileMediaIdsWritten?.call(repairedIds);
        }
        DevLog.write(
          'HIST',
          'file rows repaired post=${DevLog.shortHash(record.postId)} kept=${result.record.files.length} deleted=${result.deleted} updated=${result.updated} committed=1 verified=1',
        );
        DevLog.write(
          'HIST',
          'file rows written source=repair post=${DevLog.shortHash(record.postId)} count=${result.record.files.length}',
        );
        notifyChanged('file repair post=${DevLog.shortHash(record.postId)}');
      }
      return result.record;
    } catch (error) {
      DevLog.write(
        'HIST',
        'file repair failed post=${DevLog.shortHash(record.postId)} committed=0 exception=${error.runtimeType}',
        level: DevLogLevel.error,
      );
      rethrow;
    } finally {
      _activeFileRepair = null;
      finished.complete();
    }
  }

  Future<HistoryRecord?> getByPostUrl(String postUrl) async {
    final rows = await _db.query(
      'history_records',
      where: 'post_url = ?',
      whereArgs: [postUrl],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    final record = HistoryRecord.fromMap(rows.first);
    return historyFilesNeedRepair(rows.first['files_json'] as String?)
        ? _persistFileRepair(record)
        : record;
  }

  Future<HistoryRecord?> getByPostId(String postId, {String? platform}) async {
    final site = platform == null ? null : SiteRegistry.current.byId(platform);
    final rows = await _db.query(
      'history_records',
      where:
          'LOWER(post_id) = LOWER(?)${platform == null ? '' : ' AND (platform = ? OR platform = ?)'}',
      whereArgs: [
        postId,
        if (platform != null) ...[
          site?.id ?? platform,
          site?.platform ?? platform,
        ],
      ],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    final record = HistoryRecord.fromMap(rows.first);
    _remember(record);
    return historyFilesNeedRepair(rows.first['files_json'] as String?)
        ? _persistFileRepair(record)
        : record;
  }

  static Future<HistoryRecord?> _getByPostUrl(
    DatabaseExecutor db,
    String postUrl, {
    bool includeDeleted = false,
  }) async {
    final rows = await db.query(
      'history_records',
      where: 'post_url = ?',
      whereArgs: [postUrl],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    return HistoryRecord.fromMap(rows.first);
  }

  static Future<HistoryRecord?> _getByPostId(
    DatabaseExecutor db,
    String postId, {
    bool includeDeleted = false,
    String? platform,
  }) async {
    final rows = await db.query(
      'history_records',
      where:
          'LOWER(post_id) = LOWER(?)${platform == null ? '' : ' AND (platform = ? OR platform = ?)'}',
      whereArgs: [
        postId,
        if (platform != null) ...[
          SiteRegistry.current.byId(platform)?.id ?? platform,
          SiteRegistry.current.byId(platform)?.platform ?? platform,
        ],
      ],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    return HistoryRecord.fromMap(rows.first);
  }

  /// Find a history record matching a link (by postId, canonical URL, or resolved URL).
  Future<void> rememberParsedLink(String link, ParsedPost post) async {
    final uri = Uri.tryParse(link);
    final site = SiteRegistry.current.byId(post.platform);
    if (uri == null || site?.shortLink(uri) == null) return;
    await rememberResolvedLink(link, post.platform, post.id);
  }

  /// Keeps which post a short link leads to.
  Future<void> rememberResolvedLink(
    String link,
    String platform,
    String postId,
  ) => _db.insert('resolved_post_links', {
    'link_key': linkKey(link),
    'platform': platform,
    'post_id': postId,
  }, conflictAlgorithm: ConflictAlgorithm.replace);

  /// The post a short link leads to, whether it is saved or not.
  Future<({String platform, String postId})?> resolvedPostOf(
    String link,
  ) async {
    final rows = await _db.query(
      'resolved_post_links',
      where: 'link_key = ?',
      whereArgs: [linkKey(link)],
      limit: 1,
    );
    return rows.isEmpty
        ? null
        : (
            platform: rows.single['platform'] as String,
            postId: rows.single['post_id'] as String,
          );
  }

  /// Saved posts with exactly this ID, deleted ones included. Only hex IDs
  /// ignore case: Instagram has posts whose IDs differ in nothing else.
  Future<List<HistoryRecord>> findPostsById(
    String postId, {
    String? platform,
  }) async => [
    for (final row in await _db.query(
      'history_records',
      where: _postIdWhere(postId),
      whereArgs: [postId],
      orderBy: 'created_at DESC, id DESC',
    ))
      if (platform == null ||
          SiteRegistry.current.sameSite(row['platform'] as String, platform))
        HistoryRecord.fromMap(row),
  ];

  /// Saved posts with these IDs, deleted ones included, by [queueKey].
  Future<Map<String, HistoryRecord>> postsByIds(Iterable<String> postIds) async {
    final ids = {for (final id in postIds) id.toLowerCase()}.toList();
    final found = <String, HistoryRecord>{};
    for (var start = 0; start < ids.length; start += 500) {
      final part = ids.sublist(start, min(start + 500, ids.length));
      final rows = await _db.query(
        'history_records',
        where: 'LOWER(post_id) IN (${List.filled(part.length, '?').join(',')})',
        whereArgs: part,
      );
      for (final row in rows) {
        final record = HistoryRecord.fromMap(row);
        found[_postKey(record.platform, record.postId)] = record;
      }
    }
    return found;
  }

  /// Whether the record of this post was deleted for good.
  Future<bool> isPostRemoved(String postId, {String? platform}) async {
    final rows = await _db.query(
      'removed_posts',
      columns: ['platform'],
      where: _postIdWhere(postId),
      whereArgs: [postId],
    );
    return rows.any(
      (row) =>
          platform == null ||
          SiteRegistry.current.sameSite(row['platform'] as String, platform),
    );
  }

  static final _hexId = RegExp(r'^[0-9a-fA-F]{24}$');

  static String _postIdWhere(String postId) =>
      _hexId.hasMatch(postId) ? 'LOWER(post_id) = LOWER(?)' : 'post_id = ?';

  Future<HistoryRecord?> findRecordByLink(
    String link, {
    String? resolvedUrl,
  }) async {
    final aliases = await _db.query(
      'resolved_post_links',
      where: 'link_key = ?',
      whereArgs: [linkKey(link)],
      limit: 1,
    );
    if (aliases.isNotEmpty) {
      final record = await getByPostId(aliases.first['post_id'] as String);
      if (record != null &&
          !record.isDeleted &&
          SiteRegistry.current.sameSite(
            record.platform,
            aliases.first['platform'] as String,
          ))
        return record;
    }
    final id =
        postIdOfUrl(link) ??
        (resolvedUrl != null ? postIdOfUrl(resolvedUrl) : null);
    if (id != null) {
      final rec = await getByPostId(id);
      if (rec != null && !rec.isDeleted) return rec;
    }
    final byUrl = await getByPostUrl(link.trim());
    if (byUrl != null && !byUrl.isDeleted) return byUrl;

    if (resolvedUrl != null && resolvedUrl.trim().isNotEmpty) {
      final byResUrl = await getByPostUrl(resolvedUrl.trim());
      if (byResUrl != null && !byResUrl.isDeleted) return byResUrl;
    }

    final key = linkKey(link);
    final resKey = resolvedUrl != null ? linkKey(resolvedUrl) : null;
    final all = await recent(limit: 50);
    for (final r in all) {
      final rKey = linkKey(r.postUrl);
      if (rKey == key || (resKey != null && rKey == resKey)) {
        return r;
      }
      // Old rows may hold a canonical of an earlier spec (rednote.com).
      if (sameCanonicalUrl(r.postUrl, link) ||
          (resolvedUrl != null && sameCanonicalUrl(r.postUrl, resolvedUrl))) {
        return r;
      }
    }
    return null;
  }

  /// History search gives the exact saved URL priority over remembered aliases.
  Future<String?> findSavedPostKeyByLink(String link) async {
    final exact = await _getByPostUrl(_db, link);
    if (exact != null) return exact.postKey;
    final alias = await _db.query(
      'resolved_post_links',
      where: 'link_key = ?',
      whereArgs: [linkKey(link)],
      limit: 1,
    );
    if (alias.isNotEmpty) {
      final row = alias.single;
      final key = DriveBackupCoordinator.postKey(
        row['platform'] as String,
        row['post_id'] as String,
      );
      final rows = await _db.rawQuery(
        'SELECT 1 FROM history_records WHERE $_historyPostKeySql = ? LIMIT 1',
        [key],
      );
      if (rows.isNotEmpty) return key;
    }
    final canonical = SiteRegistry.current.canonicalUrl(link);
    if (canonical != null) {
      final saved = await _getByPostUrl(_db, canonical);
      if (saved != null) return saved.postKey;
    }
    final id = postIdOfUrl(link);
    final site = SiteRegistry.current.match(link);
    return id == null || site == null
        ? null
        : DriveBackupCoordinator.postKey(site.platform, id);
  }

  Future<List<HistoryRecord>> recent({int limit = 50}) async {
    final watch = Stopwatch()..start();
    final rows = await _db.query(
      'history_records',
      where: 'is_deleted = 0',
      orderBy: 'created_at DESC, id DESC',
      limit: limit,
    );
    final queryMs = watch.elapsedMilliseconds;
    final snapshot = [for (final row in rows) Map<String, Object?>.from(row)];
    final decoded = rows.length > 100
        ? await compute(_decodeHistoryRows, snapshot)
        : _decodeHistoryRows(snapshot);
    final records = decoded.records;
    for (final record in records) {
      _remember(record);
    }
    final repairWatch = Stopwatch()..start();
    // The decoded snapshot is already repaired. Persist separately so a read
    // never waits for a writer lock just to render history.
    final previousRepairs = _scheduledRepairs;
    _scheduledRepairs = () async {
      await previousRepairs;
      for (final index in decoded.repairs) {
        try {
          await _persistFileRepair(records[index]);
        } catch (_) {
          /* Retry next read. */
        }
      }
    }();
    unawaited(
      DevLog.write(
        'HistoryDb',
        'event=read engine=$engine waitMs=0 '
            'ioMs=$queryMs busy=0',
      ),
    );
    unawaited(
      DevLog.write(
        'HistoryTiming',
        'step=recent rows=${rows.length} '
            'decodeMode=${rows.length > 100 ? 'background' : 'inline'} '
            'queryMs=$queryMs decodeMs=${decoded.decodeMs} repairCount=${decoded.repairs.length} '
            'repairMs=${repairWatch.elapsedMilliseconds} ms=${watch.elapsedMilliseconds}',
      ),
    );
    return records;
  }

  /// With [notify] false the caller reports the change itself, once, after the
  /// last of several deletes.
  Future<void> delete(
    int id, {
    bool preserveFilesAsDeleted = false,
    bool notify = true,
  }) async {
    // Soft delete: mark as deleted instead of removing. The row count is logged
    // because a caller passing an id that does not exist silently changes
    // nothing — that used to look like "the list did not refresh".
    //
    // The file rows are dropped in the same transaction unless
    // [preserveFilesAsDeleted] is true (local-only deletion of a Drive-backed
    // post keeps its files marked `deleted` so "显示已删除" -> "找回" can
    // restore them to `found` or `cloudOnly`).
    var clearedFiles = 0;
    final rows = await _writeTransaction((txn) async {
      final records = await txn.query(
        'history_records',
        where: 'id = ?',
        whereArgs: [id],
      );
      if (records.isNotEmpty && records.first['is_deleted'] == 1) {
        await txn.insert('removed_posts', {
          'platform': records.first['platform'],
          'post_id': records.first['post_id'],
        }, conflictAlgorithm: ConflictAlgorithm.ignore);
        return _hardDeleteHistoryPost(txn, id);
      }
      String nextFilesJson = '[]';
      if (records.isNotEmpty) {
        await txn.insert('download_delete_barriers', {
          'platform': records.first['platform'],
          'post_id': records.first['post_id'],
          'deleted_at': MonotonicClock.nowMicros(),
        }, conflictAlgorithm: ConflictAlgorithm.replace);
        final rawFiles = records.first['files_json'] as String?;
        clearedFiles = _countStoredFiles(rawFiles);
        if (preserveFilesAsDeleted && rawFiles != null && rawFiles.isNotEmpty) {
          final parsed = HistoryRecord.fromMap(records.first).files;
          final marked = [
            for (final f in parsed) f.copyWith(status: FileStatus.deleted),
          ];
          nextFilesJson = jsonEncode([for (final f in marked) f.toMap()]);
        }
      }
      return txn.update(
        'history_records',
        {
          'is_deleted': 1,
          'files_json': nextFilesJson,
          'file_count': 0,
          'download_error': null,
        },
        where: 'id = ?',
        whereArgs: [id],
      );
    });
    DevLog.write(
      'HIST', // i18n:ignore 日志
      'record deleted id=$id rows=$rows clearedFiles=$clearedFiles',
    );
    if (notify) notifyChanged('delete id=$id rows=$rows');
    _knownRecords.removeWhere((_, record) => record.id == id);
  }

  Future<void> permanentlyDelete(int id) async {
    // Hard delete only used for testing or cleanup
    final rows = await _writeTransaction(
      (txn) => _hardDeleteHistoryPost(txn, id),
    );
    notifyChanged('permanentlyDelete id=$id rows=$rows');
    _knownRecords.removeWhere((_, record) => record.id == id);
  }

  Future<void> clear() async {
    final rows = await _writeTransaction((txn) async {
      await txn.delete('post_tags');
      await txn.delete('free_space_journal');
      return txn.delete('history_records');
    });
    _knownRecords.clear();
    notifyChanged('clear rows=$rows');
  }

  /// Read all non-deleted records in a single read transaction for backup export.
  Future<List<HistoryRecord>> getAllActiveForBackup() async {
    return _db.transaction((txn) async {
      final rows = await txn.query(
        'history_records',
        where: 'is_deleted = 0',
        orderBy: 'created_at ASC, id ASC',
      );
      return rows.map(HistoryRecord.fromMap).toList();
    });
  }

  /// Replaces all records in a shadow restore database inside one transaction.
  ///
  /// P2-2a guard: refuses to run on the default production database.
  Future<void> replaceAllForShadow(List<HistoryRecord> records, {
    HistoryDb? source,
    Map<String, RestoreTags> cloudTags = const {},
  }) async {
    if (!isShadowInstance || identical(this, _readyInstances[_defaultKey])) {
      throw StateError('Refusing shadow restore write on default HistoryDb');
    }
    final seed = await source?._db.transaction((txn) async => (
      versions: await _historyTagVersions(txn),
      tags: await txn.query('tags'),
      links: await txn.query('post_tags'),
    ));
    await _writeTransaction<void>((txn) async {
      final tagVersions = seed?.versions ?? await _historyTagVersions(txn);
      if (seed != null) {
        await txn.delete('post_tags');
        await txn.delete('tags');
        for (final row in seed.tags) {
          await txn.insert('tags', row);
        }
        for (final row in seed.links) {
          await txn.insert('post_tags', row);
        }
      }
      await txn.delete('history_records');
      for (final record in records) {
        final map = record.toMap()
          ..remove('id')
          ..['tags_updated_at'] = tagVersions[record.postKey]
          ..['file_count'] = record.savedFiles.length;
        await txn.insert(
          'history_records',
          map,
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
      }
      await _deleteOrphanPostTags(txn);
      await _restoreTags(txn, tagVersions, cloudTags);
    });
  }

  /// P2-2b: Atomically applies [records] to this database inside a single
  /// transaction, reads back the written rows, and runs [verifyInTxn]. If
  /// [verifyInTxn] throws, the entire SQLite transaction is rolled back.
  Future<void> applyRestoreTransactionally(
    List<HistoryRecord> records, {
    required Future<void> Function(List<HistoryRecord> written) verifyInTxn,
    Map<String, RestoreTags> cloudTags = const {},
  }) async {
    late List<HistoryRecord> committed;
    late Set<String> changed;
    await _writeTransaction<void>((txn) async {
      final tagVersions = await _historyTagVersions(txn);
      await txn.delete('history_records');
      for (final record in records) {
        final removed = await txn.query(
          'removed_posts',
          where: 'platform = ? AND post_id = ?',
          whereArgs: [record.platform, record.postId],
        );
        if (removed.isNotEmpty) continue;
        final map = record.toMap()
          ..remove('id')
          ..['tags_updated_at'] = tagVersions[record.postKey]
          ..['file_count'] = record.savedFiles.length;
        await txn.insert(
          'history_records',
          map,
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
      }
      await _deleteOrphanPostTags(txn);
      changed = await _restoreTags(txn, tagVersions, cloudTags);
      final rows = await txn.query(
        'history_records',
        orderBy: 'created_at DESC, id DESC',
      );
      committed = rows.map(HistoryRecord.fromMap).toList();
      await verifyInTxn(committed);
    });
    _knownRecords.clear();
    for (final r in committed) {
      _remember(r);
    }
    _tagsChanged('drive restore', changed);
  }

  /// P2-2b "找回": unhides a soft-deleted post and restores any `deleted`
  /// files that have a `driveFileId` back to `cloudOnly` (without touching the
  /// local album).
  static bool canRecoverFile(
    HistoryRecord record,
    HistoryFile file, {
    bool? localPresent,
  }) {
    final hasCloud =
        DriveBackupCoordinator.instance.cloudFileId(record, file) != null;
    final hasLocal =
        localPresent ?? (file.mediaId != null && file.mediaId!.isNotEmpty);
    return hasLocal || hasCloud;
  }

  /// P2-2b "找回": unhides a deleted post.
  ///
  /// Each `deleted` file is restored to:
  /// - [FileStatus.found] if present locally ([isLocalPresent]),
  /// - [FileStatus.cloudOnly] if absent locally but backed up on Drive,
  /// - left [FileStatus.deleted] if neither local nor cloud copy exists.
  ///
  /// Returns `true` if the post (or at least one file) was recovered.
  Future<bool> unhideRestoredRecord(
    int recordId, {
    bool Function(HistoryFile file)? isLocalPresent,
  }) async {
    HistoryRecord? updated;
    var recoveredAny = false;
    await _writeTransaction<void>((txn) async {
      final rows = await txn.query(
        'history_records',
        where: 'id = ?',
        whereArgs: [recordId],
        limit: 1,
      );
      if (rows.isEmpty) return;
      final existing = HistoryRecord.fromMap(rows.first);
      final nextFiles = <HistoryFile>[];
      for (final f in existing.files) {
        if (f.status == FileStatus.deleted) {
          final hasLocal =
              isLocalPresent?.call(f) ??
              (f.mediaId != null && f.mediaId!.isNotEmpty);
          final driveId = DriveBackupCoordinator.instance.cloudFileId(
            existing,
            f,
          );
          if (hasLocal) {
            nextFiles.add(
              f.copyWith(status: FileStatus.found, clearFreedAt: true),
            );
            recoveredAny = true;
          } else if (driveId != null) {
            nextFiles.add(
              f.copyWith(status: FileStatus.cloudOnly, driveFileId: driveId),
            );
            recoveredAny = true;
          } else {
            nextFiles.add(f);
          }
        } else {
          if (isSavedHistoryFile(f) || isCloudOnlyHistoryFile(f)) {
            recoveredAny = true;
          }
          nextFiles.add(f);
        }
      }
      if (!recoveredAny && existing.files.isNotEmpty) return;
      final nextItemsJson =
          buildItemsJsonFromFiles(nextFiles) ?? existing.itemsJson;
      updated = HistoryRecord(
        id: existing.id,
        platform: existing.platform,
        platformDisplayName: existing.platformDisplayName,
        postId: existing.postId,
        authorName: existing.authorName,
        title: existing.title,
        caption: existing.caption,
        aiLabel: existing.aiLabel,
        aiLabelSource: existing.aiLabelSource,
        thumbnailUrl: existing.thumbnailUrl,
        postUrl: existing.postUrl,
        fileCount: nextFiles.where(isSavedHistoryFile).length,
        createdAt: existing.createdAt,
        itemsJson: nextItemsJson,
        files: nextFiles,
        isDeleted: false,
        downloadError: existing.downloadError,
        tagsUpdatedAt: existing.tagsUpdatedAt,
      );
      await txn.update(
        'history_records',
        updated!.toMap(),
        where: 'id = ?',
        whereArgs: [recordId],
      );
    });
    if (updated != null) {
      _remember(updated!);
      notifyChanged('unhide restored post=${DevLog.shortHash(updated!.postId)}');
      return true;
    }
    return false;
  }

  /// P2-2b "找回": unhides a single `deleted` file inside a post, restoring
  /// it to `found` (when present locally), `cloudOnly` (when `driveFileId` is
  /// present), or refusing when neither exists (returns `false`).
  Future<bool> unhideRestoredFile(
    int recordId,
    int itemIndex,
    bool isImage, {
    bool? localPresent,
  }) async {
    HistoryRecord? updated;
    var changed = false;
    await _writeTransaction<void>((txn) async {
      final rows = await txn.query(
        'history_records',
        where: 'id = ?',
        whereArgs: [recordId],
        limit: 1,
      );
      if (rows.isEmpty) return;
      final existing = HistoryRecord.fromMap(rows.first);
      final nextFiles = <HistoryFile>[];
      for (final f in existing.files) {
        if (f.itemIndex == itemIndex &&
            f.isImage == isImage &&
            (f.status == FileStatus.deleted ||
                (localPresent == true && f.status != FileStatus.found))) {
          final hasLocal =
              localPresent ?? (f.mediaId != null && f.mediaId!.isNotEmpty);
          final driveId = DriveBackupCoordinator.instance.cloudFileId(
            existing,
            f,
          );
          if (hasLocal) {
            nextFiles.add(
              f.copyWith(status: FileStatus.found, clearFreedAt: true),
            );
            changed = true;
          } else if (driveId != null) {
            nextFiles.add(
              f.copyWith(status: FileStatus.cloudOnly, driveFileId: driveId),
            );
            changed = true;
          } else {
            nextFiles.add(f);
          }
        } else {
          nextFiles.add(f);
        }
      }
      if (!changed) return;
      final nextItemsJson =
          buildItemsJsonFromFiles(nextFiles) ?? existing.itemsJson;
      updated = HistoryRecord(
        id: existing.id,
        platform: existing.platform,
        platformDisplayName: existing.platformDisplayName,
        postId: existing.postId,
        authorName: existing.authorName,
        title: existing.title,
        caption: existing.caption,
        aiLabel: existing.aiLabel,
        aiLabelSource: existing.aiLabelSource,
        thumbnailUrl: existing.thumbnailUrl,
        postUrl: existing.postUrl,
        fileCount: nextFiles.where(isSavedHistoryFile).length,
        createdAt: existing.createdAt,
        itemsJson: nextItemsJson,
        files: nextFiles,
        isDeleted: false,
        downloadError: existing.downloadError,
        tagsUpdatedAt: existing.tagsUpdatedAt,
      );
      await txn.update(
        'history_records',
        updated!.toMap(),
        where: 'id = ?',
        whereArgs: [recordId],
      );
    });
    if (updated != null) {
      _remember(updated!);
      notifyChanged('unhide restored file=${updated!.postId}#$itemIndex');
      return true;
    }
    return false;
  }

  /// Patch only the still-matching item. A delayed Drive reply must not
  /// overwrite a restored file, a replacement or newer parser metadata.
  Future<void> saveVideoDuration(
    HistoryRecord record, HistoryFile video, int milliseconds,
  ) async {
    if (record.id == null || video.isImage || milliseconds <= 0) return;
    final changed = await _writeTransaction<bool>((txn) async {
      final rows = await txn.query('history_records', where: 'id = ?', whereArgs: [record.id]);
      if (rows.isEmpty) return false;
      final current = HistoryRecord.fromMap(rows.single);
      if (current.isDeleted || current.postKey != record.postKey) return false;
      final group = current.files.where((f) => f.itemIndex == video.itemIndex);
      if (group.length != 1) return false;
      final file = group.single;
      if (file.isImage || file.status != video.status || file.mediaId != video.mediaId ||
          file.driveFileId != video.driveFileId || file.filename != video.filename ||
          file.savedAt != video.savedAt || file.assetId != video.assetId ||
          file.size != video.size || file.md5 != video.md5) {
        return false;
      }
      final json = current.itemsJson ?? buildItemsJsonFromFiles(current.files);
      if (json == null) return false;
      final items = jsonDecode(json) as List;
      final index = video.itemIndex - (current.files.every((f) => f.itemIndex > 0) ? 1 : 0);
      final localSlot = items.indexWhere(
        (item) => item['url'] == video.filename || item['videoUrl'] == video.filename,
      );
      final slot = localSlot >= 0 ? localSlot : index;
      if (slot < 0 || slot >= items.length || items[slot]['type'] != 'video' ||
          ((items[slot]['duration'] as num?) ?? 0) > 0) {
        return false;
      }
      items[slot]['duration'] = milliseconds / 1000;
      await txn.update('history_records', {'items_json': jsonEncode(items)},
          where: 'id = ?', whereArgs: [record.id]);
      return true;
    });
    if (changed) notifyChangedCoalesced(record.postKey, reason: 'video duration');
  }

  /// v1.16 P3-0: marks freed files of [recordId] as [FileStatus.cloudOnly]
  /// with `mediaId = null` and `freedAt = freedAtMs`, preserving `driveFileId`
  /// and keeping the post visible (`isDeleted = false`).
  Future<HistoryRecord?> markFilesFreed(
    int recordId, {
    required Map<String, String> driveFileIdsByFileKey,
    int? freedAtMs,
  }) async {
    if (driveFileIdsByFileKey.isEmpty) return null;
    HistoryRecord? updated;
    final ts = freedAtMs ?? DateTime.now().millisecondsSinceEpoch;
    await _writeTransaction<void>((txn) async {
      final rows = await txn.query(
        'history_records',
        where: 'id = ?',
        whereArgs: [recordId],
        limit: 1,
      );
      if (rows.isEmpty) return;
      final existing = HistoryRecord.fromMap(rows.first);
      var changed = false;
      final nextFiles = <HistoryFile>[];
      for (final f in existing.files) {
        final fKey = '${f.itemIndex}_${f.isImage}';
        final driveId = driveFileIdsByFileKey[fKey];
        if (driveId != null &&
            driveId.isNotEmpty &&
            f.status == FileStatus.found) {
          nextFiles.add(
            f.copyWith(
              status: FileStatus.cloudOnly,
              clearMediaId: true,
              driveFileId: driveId,
              freedAt: ts,
            ),
          );
          changed = true;
        } else {
          nextFiles.add(f);
        }
      }
      if (!changed) return;
      updated = HistoryRecord(
        id: existing.id,
        platform: existing.platform,
        platformDisplayName: existing.platformDisplayName,
        postId: existing.postId,
        authorName: existing.authorName,
        title: existing.title,
        caption: existing.caption,
        aiLabel: existing.aiLabel,
        aiLabelSource: existing.aiLabelSource,
        thumbnailUrl: existing.thumbnailUrl,
        postUrl: existing.postUrl,
        fileCount: nextFiles.where(isSavedHistoryFile).length,
        createdAt: existing.createdAt,
        itemsJson: existing.itemsJson,
        files: nextFiles,
        isDeleted: existing.isDeleted,
        downloadError: existing.downloadError,
        tagsUpdatedAt: existing.tagsUpdatedAt,
      );
      await txn.update(
        'history_records',
        updated!.toMap(),
        where: 'id = ?',
        whereArgs: [recordId],
      );
    });
    if (updated != null) {
      _remember(updated!);
      notifyChanged('mark freed post=${DevLog.shortHash(updated!.postId)}');
    }
    return updated;
  }

  /// v1.16 P3-1: persists [nextFiles] after recovering freed `cloudOnly` files
  /// back to `found` (e.g. via developer debug "取消已释放标记").
  Future<HistoryRecord?> recoverFreedFiles(
    int recordId,
    List<HistoryFile> nextFiles,
  ) async {
    HistoryRecord? updated;
    await _writeTransaction<void>((txn) async {
      final rows = await txn.query(
        'history_records',
        where: 'id = ?',
        whereArgs: [recordId],
        limit: 1,
      );
      if (rows.isEmpty) return;
      final existing = HistoryRecord.fromMap(rows.first);
      updated = HistoryRecord(
        id: existing.id,
        platform: existing.platform,
        platformDisplayName: existing.platformDisplayName,
        postId: existing.postId,
        authorName: existing.authorName,
        title: existing.title,
        caption: existing.caption,
        aiLabel: existing.aiLabel,
        aiLabelSource: existing.aiLabelSource,
        thumbnailUrl: existing.thumbnailUrl,
        postUrl: existing.postUrl,
        fileCount: nextFiles.where(isSavedHistoryFile).length,
        createdAt: existing.createdAt,
        itemsJson: existing.itemsJson,
        files: nextFiles,
        isDeleted: existing.isDeleted,
        downloadError: existing.downloadError,
        tagsUpdatedAt: existing.tagsUpdatedAt,
      );
      await txn.update(
        'history_records',
        updated!.toMap(),
        where: 'id = ?',
        whereArgs: [recordId],
      );
    });
    if (updated != null) {
      _remember(updated!);
      notifyChanged('recover freed post=${DevLog.shortHash(updated!.postId)}');
    }
    return updated;
  }

  /// Repairs only a uniquely identified history row with a different Drive index.
  Future<({int checked, int fixed})> repairDriveItemIndexes(
    Iterable<DriveUploadJobStatus> backups, {
    required bool dryRun,
  }) async {
    final byDriveId = <String, List<DriveUploadJobStatus>>{};
    for (final backup in backups) {
      final id = backup.driveFileId;
      if (id == null ||
          id.isEmpty ||
          backup.isPostJson ||
          backup.itemIndex < 1) {
        continue;
      }
      byDriveId.putIfAbsent(id, () => []).add(backup);
    }

    Future<({int checked, int fixed})> inspect(
      DatabaseExecutor database,
    ) async {
      var checked = 0;
      var fixed = 0;
      for (final row in await database.query('history_records')) {
        final record = HistoryRecord.fromMap(row);
        final files = List<HistoryFile>.of(record.files);
        var changed = false;
        for (var index = 0; index < files.length; index++) {
          final file = files[index];
          checked++;
          final matches = byDriveId[file.driveFileId];
          if (matches == null || matches.length != 1) continue;
          final backup = matches.single;
          if (backup.platform != record.platform ||
              backup.postId != record.postId ||
              backup.role != DriveBackupCoordinator.roleForFile(file, record) ||
              backup.itemIndex == file.itemIndex) {
            continue;
          }
          if (files.any(
            (other) =>
                other.itemIndex == backup.itemIndex &&
                other.isImage == file.isImage,
          )) {
            continue;
          }
          files[index] = file.copyWith(itemIndex: backup.itemIndex);
          fixed++;
          changed = true;
        }
        if (changed && !dryRun) {
          await database.update(
            'history_records',
            {
              'files_json': jsonEncode(
                files.map((file) => file.toMap()).toList(),
              ),
            },
            where: 'id = ?',
            whereArgs: [record.id],
          );
        }
      }
      return (checked: checked, fixed: fixed);
    }

    final result = dryRun
        ? await inspect(_db)
        : await _writeTransaction(inspect);
    if (!dryRun && result.fixed != 0) {
      _knownRecords.clear();
      notifyChanged('Drive item indexes repaired');
    }
    return result;
  }

  /// Strictly read-only read of all records (including soft-deleted rows),
  /// without triggering background file repairs or mutating in-memory caches.
  Future<List<HistoryRecord>> getAllIncludingDeletedReadOnly() async {
    final rows = await _db.query(
      'history_records',
      orderBy: 'created_at DESC, id DESC',
    );
    return rows.map(HistoryRecord.fromMap).toList();
  }

  /// Fetch a single record by primary key [id], regardless of `is_deleted`.
  Future<HistoryRecord?> getById(int id) async {
    final rows = await _db.query(
      'history_records',
      where: 'id = ?',
      whereArgs: [id],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    return HistoryRecord.fromMap(rows.first);
  }

  static const _createFreeSpaceJournalSql =
      'CREATE TABLE IF NOT EXISTS free_space_journal('
      'asset_id TEXT PRIMARY KEY,'
      'media_id TEXT NOT NULL,'
      'drive_file_id TEXT NOT NULL,'
      'platform TEXT NOT NULL,'
      'post_id TEXT NOT NULL,'
      'record_id INTEGER NOT NULL,'
      'file_key TEXT NOT NULL,'
      'freed_at INTEGER NOT NULL)';

  /// Total count of non-deleted records.
  Future<int> countActive() async {
    final result = await _db.rawQuery(
      'SELECT COUNT(*) as count FROM history_records WHERE is_deleted = 0',
    );
    return (result.first['count'] as num?)?.toInt() ?? 0;
  }

  /// Persist pending free-space entries before calling OS delete confirmation.
  Future<void> insertFreeSpaceJournalEntries(
    List<FreeSpaceJournalEntry> entries,
  ) async {
    if (entries.isEmpty) return;
    await _writeTransaction((txn) async {
      final batch = txn.batch();
      for (final e in entries) {
        batch.insert(
          'free_space_journal',
          e.toMap(),
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
        if (e.runId != null) {
          batch.update(
            'auto_free_run_item',
            {'outcome': 'requested', 'batch_no': e.batchNo},
            where: 'run_id = ? AND asset_id = ?',
            whereArgs: [e.runId, e.assetId],
          );
        }
      }
      await batch.commit(noResult: true);
    });
  }

  Future<List<FreeSpaceJournalEntry>> listFreeSpaceJournalEntries() async {
    final rows = await _db.query('free_space_journal', orderBy: 'freed_at ASC');
    return rows.map(FreeSpaceJournalEntry.fromMap).toList();
  }

  /// [runOutcomes] settles the run items of the same files in the same
  /// transaction, so a crash cannot clear one without the other.
  Future<void> deleteFreeSpaceJournalEntries(
    Iterable<String> assetIds, {
    Map<String, String> runOutcomes = const {},
  }) async {
    final ids = assetIds.where((id) => id.isNotEmpty).toList();
    if (ids.isEmpty) return;
    await _writeTransaction((txn) async {
      final batch = txn.batch();
      for (final id in ids) {
        final outcome = runOutcomes[id];
        if (outcome != null) {
          batch.rawUpdate(
            'UPDATE auto_free_run_item SET outcome = ? WHERE asset_id = ? AND '
            'run_id = (SELECT run_id FROM free_space_journal WHERE asset_id = ?)',
            [outcome, id, id],
          );
        }
        batch.delete(
          'free_space_journal',
          where: 'asset_id = ?',
          whereArgs: [id],
        );
      }
      await batch.commit(noResult: true);
    });
  }

  /// Bring a record back after an undo.
  ///
  /// Only the undo affordance may call this: it clears the soft-delete flag by
  /// design. Recovery paths (batch adoption, startup backfill) must go through
  /// [upsert] with `restoreDeleted: false` instead, so a record the user
  /// deleted does not come back by itself. [reason] shows up in the device log
  /// to make that distinction visible.
  Future<void> reinsert(HistoryRecord record, {String reason = 'undo'}) async {
    final id = await _writeTransaction((txn) async {
      final version = await _historyTagVersion(txn, record.postKey);
      return txn.insert(
        'history_records',
        record.toMap()
          ..remove('id')
          ..['tags_updated_at'] = version
          ..['is_deleted'] = 0,
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    });
    notifyChanged('reinsert ($reason) post=${DevLog.shortHash(record.postId)} id=$id');
  }

  /// Repairs existing new-pipeline history file rows that have a [mediaId]
  /// but are missing [relativePath], [filename], or [size]. Only fills empty
  /// fields; leaves all other fields untouched.
  Future<int> repairIncompleteTransferRows({
    Future<({String? filename, String? relativePath, int? size})?> Function(
      String mediaId,
    )?
    lookup,
  }) async {
    final rows = await _db.query('history_records', where: 'is_deleted = 0');
    var repairedCount = 0;
    for (final raw in rows) {
      final record = HistoryRecord.fromMap(raw);
      var recordChanged = false;
      final updatedFiles = <HistoryFile>[];
      for (final file in record.files) {
        final mediaId = file.mediaId;
        final needsRel =
            file.relativePath == null || file.relativePath!.isEmpty;
        final needsName = file.filename.isEmpty;
        final needsSize = file.size == null || file.size == 0;
        if (file.status == FileStatus.found &&
            mediaId != null &&
            mediaId.isNotEmpty &&
            (needsRel || needsName || needsSize)) {
          ({String? filename, String? relativePath, int? size})? info;
          if (lookup != null) {
            info = await lookup(mediaId);
          } else {
            final albumInfo = await MediaHeaderService.queryAlbum(mediaId);
            if (albumInfo != null) {
              info = (
                filename: null,
                relativePath: albumInfo.relativePath,
                size: null,
              );
            }
          }
          if (info != null) {
            final newName = needsName && (info.filename?.isNotEmpty == true)
                ? info.filename!
                : file.filename;
            final newRel = needsRel && (info.relativePath?.isNotEmpty == true)
                ? info.relativePath
                : file.relativePath;
            final newSize = needsSize && (info.size != null && info.size! > 0)
                ? info.size
                : file.size;
            if (newName != file.filename ||
                newRel != file.relativePath ||
                newSize != file.size) {
              updatedFiles.add(
                file.copyWith(
                  filename: newName,
                  relativePath: newRel,
                  size: newSize,
                ),
              );
              repairedCount++;
              recordChanged = true;
              continue;
            }
          }
        }
        updatedFiles.add(file);
      }
      if (recordChanged && record.id != null) {
        await updateFiles(record.id!, updatedFiles);
      }
    }
    if (repairedCount > 0) {
      DevLog.write('HIST', 'transfer_row_repaired count=$repairedCount');
    }
    return repairedCount;
  }
}

/// A stored thumbnail pointing at a video file (mp4 etc.) can never render
/// in an image widget: feeding it to Image.network downloads megabytes of
/// video into the image pipeline and freezes the list. Resolve the display
/// thumbnail defensively: stored poster first, then the embedded items.
String? displayThumbnail(HistoryRecord record) {
  if (record.itemsJson != null) {
    try {
      final decoded = jsonDecode(record.itemsJson!) as List;
      String? firstImage;
      for (final raw in decoded) {
        final map = (raw as Map).cast<String, Object?>();
        final type = map['type'] as String?;
        if (type == 'video' && map['posterUrl'] is String) {
          return map['posterUrl'] as String;
        }
        if (type == 'image' && firstImage == null) {
          firstImage = map['url'] as String?;
        }
      }
      if (firstImage != null) return firstImage;
    } catch (_) {
      // Fall through to the stored thumbnail.
    }
  }
  final stored = record.thumbnailUrl;
  if (stored != null && !_looksLikeVideo(stored)) return stored;
  return null;
}

bool _looksLikeVideo(String url) {
  final path = Uri.tryParse(url)?.path.toLowerCase() ?? '';
  return path.endsWith('.mp4') ||
      path.endsWith('.mov') ||
      path.endsWith('.webm') ||
      path.endsWith('.m3u8');
}

class FreeSpaceJournalEntry {
  const FreeSpaceJournalEntry({
    required this.assetId,
    required this.mediaId,
    required this.driveFileId,
    required this.platform,
    required this.postId,
    required this.recordId,
    required this.fileKey,
    required this.freedAt,
    this.runId,
    this.groupKey,
    this.source,
    this.batchNo,
  });

  final String assetId;
  final String mediaId;
  final String driveFileId;
  final String platform;
  final String postId;
  final int recordId;
  final String fileKey;
  final int freedAt;

  /// Set for a release confirmed from the auto-free reminder.
  final String? runId, groupKey, source;

  /// Only for the run item; the journal has no such column.
  final int? batchNo;

  Map<String, Object?> toMap() => {
    if (runId != null) 'run_id': runId,
    if (groupKey != null) 'group_key': groupKey,
    if (source != null) 'source': source,
    'asset_id': assetId,
    'media_id': mediaId,
    'drive_file_id': driveFileId,
    'platform': platform,
    'post_id': postId,
    'record_id': recordId,
    'file_key': fileKey,
    'freed_at': freedAt,
  };

  factory FreeSpaceJournalEntry.fromMap(Map<String, Object?> map) {
    return FreeSpaceJournalEntry(
      assetId: map['asset_id'] as String? ?? '',
      mediaId: map['media_id'] as String? ?? '',
      driveFileId: map['drive_file_id'] as String? ?? '',
      platform: map['platform'] as String? ?? '',
      postId: map['post_id'] as String? ?? '',
      recordId: (map['record_id'] as num?)?.toInt() ?? 0,
      fileKey: map['file_key'] as String? ?? '',
      freedAt: (map['freed_at'] as num?)?.toInt() ?? 0,
      runId: map['run_id'] as String?,
      groupKey: map['group_key'] as String?,
      source: map['source'] as String?,
    );
  }
}
