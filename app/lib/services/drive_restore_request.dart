import 'package:flutter/services.dart';

import '../core/dev_log.dart';
import 'drive_backup_state.dart';
import 'history_backfill_service.dart';
import 'history_db.dart';

typedef RestoreRow = (HistoryRecord, HistoryFile);

/// Validate the full history group even when only one member was selected.
Future<List<String>?> enqueueRestoreGroups(
  List<RestoreRow> files, {
  required Future<List<String>> Function(List<Map<String, Object?>> rows) enqueue,
  required Future<bool> Function() confirmMissingXmp,
  // Files still on the phone. They are checked with their pair, not fetched.
  bool Function(HistoryRecord record, HistoryFile file)? isPresent,
}) async {
  final groups = <String, List<Map<String, Object?>>>{};
  for (final (record, file) in files) {
    final prefix = '${record.postKey}#${file.itemIndex}';
    if (groups.containsKey(prefix)) continue;
    final kind = DriveBackupCoordinator.restoreKind(record, file.itemIndex);
    if (kind == RestoreKind.ambiguous) {
      DevLog.write('RESTORE', 'restore_reject item=${DevLog.shortHash(prefix)} reason=pair_ambiguous');
      throw PlatformException(code: 'pair_ambiguous');
    }
    final members = record.files.where((f) => f.itemIndex == file.itemIndex);
    final live = kind == RestoreKind.live;
    final expectXmp = live && members.any(DriveBackupCoordinator.expectsSidecar);
    groups[prefix] = [
      for (final member in members)
        {
          'platform': record.platform,
          'postId': record.postId,
          'itemIndex': member.itemIndex,
          'role': DriveBackupCoordinator.roleForFile(member, record),
          'live': live,
          if (expectXmp) 'expectXmp': true,
          if (isPresent?.call(record, member) ?? false) 'present': true,
          'filename': member.filename,
          'savedAt': member.savedAt,
          'mime': member.mimeType ?? DriveBackupCoordinator.mimeTypeForFile(member),
          // For a copy that was backed up without source information.
          'provenance': ?provenanceForHistoryFile(record, member, null)?.toJson(),
        },
    ];
  }
  while (true) {
    try {
      return await enqueue(groups.values.expand((rows) => rows).toList());
    } on PlatformException catch (error) {
      if (error.code != 'xmp_unavailable') rethrow;
      final matches = groups.entries.where((e) => DevLog.shortHash(e.key) == error.details);
      if (matches.length != 1) rethrow;
      final rows = matches.single.value;
      if (rows.first['allowMissingXmp'] == true || rows.first['live'] != true) rethrow;
      if (!await confirmMissingXmp()) return null;
      for (final row in rows) {
        row['allowMissingXmp'] = true;
      }
    }
  }
}

String restoreRejectionMessage(String code) => switch (code) {
  'already_restoring' => '这组文件正在恢复，请稍候',
  'storage_full' => '存储空间不足，恢复未开始',
  'binding_missing' => '未找到恢复所需的备份记录，请刷新云端目录后重试',
  'live_video_missing' => '未找到实况照片的动态视频，暂时无法完整恢复',
  'pair_ambiguous' => '无法确认实况照片的配对关系',
  'cloud_missing' || 'cloud_missing_state' || 'remote_unavailable' =>
    '暂时无法访问云端文件，请稍后重试',
  'remote_trashed' => '文件已移入 Google Drive 回收站',
  'needs_auth' => '请重新连接 Google Drive',
  'missing_metadata' || 'missing_md5' || 'missing_filename' || 'missing_size' =>
    '备份文件信息不完整，请刷新后重试',
  'xmp_unavailable' => '暂时无法获取来源信息文件（XMP）',
  _ => '无法开始从云端恢复',
};
