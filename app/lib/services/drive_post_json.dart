import 'history_db.dart';
import 'drive_backup_state.dart';

/// Builds the `posts/<platform>_<postId>.json` payload (P1-4).
///
/// Only user-visible metadata already present in the local catalog is emitted;
/// cookie / account / token values are deliberately excluded.
class PostJson {
  PostJson._();

  static Map<String, Object?> build(HistoryRecord record,
      {required String? Function(String assetId) driveFileIdFor}) {
    final post = record.toPost();
    final itemsByIndex = <int, dynamic>{};
    for (final item in post.items) {
      final idx = item.cacheItemIndex;
      if (idx != null) itemsByIndex[idx] = item;
    }

    final files = <Map<String, Object?>>[];
    for (final f in record.savedFiles) {
      final role = DriveBackupCoordinator.roleForFile(f, record);
      final assetId = DriveBackupCoordinator.assetIdForFile(record, f);
      final item = itemsByIndex[f.itemIndex - 1];
      files.add({
        'itemIndex': f.itemIndex,
        'role': role,
        'assetId': assetId,
        'driveFileId': driveFileIdFor(assetId),
        'fileName': f.filename,
        'mime': DriveBackupCoordinator.mimeTypeForFile(f),
        'size': f.size,
        'md5': f.md5,
        if (item != null && item.width != null) 'width': item.width,
        if (item != null && item.height != null) 'height': item.height,
        if (item != null && item.duration != null) 'duration': item.duration,
      });
    }

    final author = <String, Object?>{};
    if (record.authorName != null && record.authorName!.isNotEmpty) {
      author['name'] = record.authorName!;
    }

    return {
      'schema': 1,
      'platform': record.platform,
      'postId': record.postId,
      'sourceUrl': record.postUrl,
      if (record.title != null && record.title!.isNotEmpty) 'title': record.title!,
      if (author.isNotEmpty) 'author': author,
      'downloadedAt': record.createdAt.millisecondsSinceEpoch,
      if (record.aiLabel != null && record.aiLabel!.isNotEmpty) 'aiLabel': record.aiLabel!,
      if (record.aiLabelSource != null && record.aiLabelSource!.isNotEmpty)
        'aiLabelSource': record.aiLabelSource!,
      'files': files,
    };
  }
}
