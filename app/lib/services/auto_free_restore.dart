import 'package:flutter/services.dart';

import '../core/dev_log.dart';
import 'auto_free_service.dart';
import 'drive_backup_state.dart';
import 'drive_prototype_service.dart';
import 'drive_restore_request.dart';
import 'drive_upload_service.dart';
import 'gallery_locator_service.dart';
import 'history_db.dart';
import 'storage_guard.dart';
import 'transfer_client.dart';

/// Outcomes of files a release removed from the phone.
const autoFreeReleased = {'freed', 'restoring', 'restored', 'restore_failed'};

/// Brings back what one release removed. The downloads belong to the transfer
/// service: they go on without this object, and history marks each file as
/// restored when it is recorded there.
class AutoFreeRestore {
  AutoFreeRestore({
    Future<HistoryDb> Function()? openDb,
    Future<DriveAuthState> Function()? authLoader,
    Future<List<DriveFileMetadata>> Function(List<String>)? metadataLoader,
    Future<List<String>> Function(List<Map<String, Object?>>)? enqueue,
    Future<List<TransferJobSnapshot>> Function()? transfers,
    Future<bool> Function(String mediaId)? isPresent,
    Future<String?> Function(HistoryFile file)? findByName,
    Future<MediaMd5Result> Function(String mediaId)? md5Loader,
    Future<int?> Function()? freeBytes,
    int Function()? clock,
  }) : _openDb = openDb ?? HistoryDb.instance,
       _authLoader = authLoader ?? DrivePrototypeService.getAuthState,
       _metadataLoader = metadataLoader ?? DriveUploadService.verifyDriveFiles,
       _enqueue = enqueue ?? TransferClient().enqueueDriveRestore,
       _transfers = transfers ?? TransferClient().snapshot,
       _isPresent = isPresent ?? _probe,
       _findByName = findByName ?? _defaultFind,
       _md5Loader = md5Loader ?? DriveUploadService.computeMediaMd5,
       _freeBytes = freeBytes ?? StorageGuard.freeBytes,
       _clock = clock ?? (() => DateTime.now().millisecondsSinceEpoch);

  final Future<HistoryDb> Function() _openDb;
  final Future<DriveAuthState> Function() _authLoader;
  final Future<List<DriveFileMetadata>> Function(List<String>) _metadataLoader;
  final Future<List<String>> Function(List<Map<String, Object?>>) _enqueue;
  final Future<List<TransferJobSnapshot>> Function() _transfers;
  final Future<bool> Function(String) _isPresent;
  final Future<String?> Function(HistoryFile) _findByName;
  final Future<MediaMd5Result> Function(String) _md5Loader;
  final Future<int?> Function() _freeBytes;
  final int Function() _clock;

  static Future<bool> _probe(String id) async =>
      await GalleryLocatorService.instance.probeReleasePresence(id) ==
      ReleasePresence.present;

  static Future<String?> _defaultFind(HistoryFile file) async {
    final gallery = GalleryLocatorService.instance;
    await gallery.ensureIndexed();
    return gallery.assetByExactName(file.filename)?.id;
  }

  /// Queues every group of [runId] that is not back yet. Returns a message
  /// when nothing could be started, otherwise null.
  Future<String?> start(
    String runId, {
    required Future<bool> Function() confirmMissingXmp,
  }) async {
    final db = await _openDb();
    await refresh(runId);
    final run = await db.autoFreeRun(runId);
    if (run == null) return '没有找到这次释放的记录';
    final auth = await _authLoader();
    if (!AutoFreeService.connected(auth)) return '请重新连接 Google Drive';
    if (auth.accountKey != run['account_key']) {
      return '当前连接的不是释放时使用的 Google 账号';
    }
    final id = DevLog.shortHash(runId);
    final groups = <String, List<Map<String, Object?>>>{};
    for (final item in await db.autoFreeRunItems(runId)) {
      if (const {'freed', 'restore_failed'}.contains(item['outcome'])) {
        groups.putIfAbsent(item['group_key'] as String, () => []).add(item);
      }
    }
    if (groups.isEmpty) return '没有需要恢复的内容';

    final failed = <String, String>{};
    final wanted =
        <String, ({HistoryRecord record, Set<String> present, int bytes})>{};
    var kept = 0;
    for (final MapEntry(key: group, value: items) in groups.entries) {
      final record = await db.getById(items.first['record_id'] as int);
      final index = items.first['item_index'] as int;
      final files = [
        for (final file in record?.files ?? const <HistoryFile>[])
          if (file.itemIndex == index) file,
      ];
      if (record == null || record.isDeleted || files.isEmpty) {
        failed[group] = 'record_missing';
        continue;
      }
      if (files.any(
        (file) => DriveBackupCoordinator.instance.isRestoringAsset(
          DriveBackupCoordinator.assetIdForFile(record, file),
        ),
      )) {
        failed[group] = 'already_restoring';
        continue;
      }
      final present = <String>{};
      var bytes = 0;
      for (final file in files) {
        final asset = DriveBackupCoordinator.assetIdForFile(record, file);
        final item = items.where((i) => i['asset_id'] == asset).firstOrNull;
        if (item == null) {
          // Never released: only counts while it is really there.
          if (file.status == FileStatus.found &&
              (file.mediaId?.isNotEmpty ?? false) &&
              await _isPresent(file.mediaId!)) {
            present.add(asset);
          }
          continue;
        }
        if (await _useLocal(db, record, file, item)) {
          present.add(asset);
          kept++;
        } else {
          bytes += item['size'] as int? ?? 0;
        }
      }
      if (present.length == files.length) continue;
      wanted[group] = (record: record, present: present, bytes: bytes);
    }

    // What the release recorded must still be what Drive has.
    final ids = {
      for (final group in wanted.keys)
        for (final item in groups[group]!) item['drive_file_id'] as String,
    }.toList();
    final cloud = <String, DriveFileMetadata>{};
    for (var i = 0; i < ids.length; i += 16) {
      try {
        for (final meta in await _metadataLoader(
          ids.skip(i).take(16).toList(),
        )) {
          cloud[meta.fileId] = meta;
        }
      } catch (_) {
        // Missing answers fail their groups below.
      }
    }
    for (final group in wanted.keys.toList()) {
      final reason = groups[group]!
          .where((item) => !wanted[group]!.present.contains(item['asset_id']))
          .map((item) => _cloudProblem(item, cloud[item['drive_file_id']]))
          .nonNulls
          .firstOrNull;
      if (reason == null) continue;
      wanted.remove(group);
      failed[group] = reason;
    }

    final bytes = wanted.values.fold<int>(0, (sum, group) => sum + group.bytes);
    final free = await _freeBytes();
    final full = free != null && bytes * 1.1 > free;
    if (full) {
      for (final group in wanted.keys) {
        failed[group] = 'storage_full';
      }
      wanted.clear();
    }

    var queued = 0;
    bool? withoutXmp;
    for (final MapEntry(key: group, value: want) in wanted.entries) {
      final index = groups[group]!.first['item_index'] as int;
      final record = want.record;
      final missing = [
        for (final file in record.files)
          if (file.itemIndex == index)
            DriveBackupCoordinator.assetIdForFile(record, file),
      ].where((asset) => !want.present.contains(asset)).toSet();
      // Before the request: a small file may be back before it returns.
      await db.settleAutoFreeItems(runId, {
        for (final item in groups[group]!)
          if (missing.contains(item['asset_id']))
            item['asset_id'] as String: (outcome: 'restoring', reason: null),
      });
      DriveBackupCoordinator.instance.markRestorePending(missing);
      String? reason;
      try {
        final jobs = await enqueueRestoreGroups(
          [(record, record.files.firstWhere((f) => f.itemIndex == index))],
          enqueue: _enqueue,
          isPresent: (record, file) => want.present.contains(
            DriveBackupCoordinator.assetIdForFile(record, file),
          ),
          confirmMissingXmp: () async =>
              withoutXmp ??= await confirmMissingXmp(),
        );
        if (jobs == null) {
          reason = 'xmp_unavailable';
        } else if (jobs.isEmpty) {
          reason = 'restore_enqueue_failed';
        } else {
          queued++;
        }
      } on PlatformException catch (error) {
        reason = error.code;
      } catch (_) {
        reason = 'restore_enqueue_failed';
      }
      if (reason != null) {
        DriveBackupCoordinator.instance.clearRestorePending(missing);
        failed[group] = reason;
      }
    }

    await db.settleAutoFreeItems(runId, {
      for (final MapEntry(key: group, value: reason) in failed.entries)
        for (final item in groups[group]!)
          // A partner found on the phone stays restored.
          if (!await _isRestored(db, runId, item['asset_id'] as String))
            item['asset_id'] as String: (
              outcome: 'restore_failed',
              reason: reason,
            ),
    });
    final counts = <String, int>{};
    for (final reason in failed.values) {
      counts.update(reason, (n) => n + 1, ifAbsent: () => 1);
    }
    DevLog.write(
      'FREE',
      'run=$id stage=restore_start groups=${groups.length} queued=$queued '
          'local_files=$kept failed=${failed.length}'
          '${counts.isEmpty ? '' : ' reasons=${counts.entries.map((e) => '${e.key}:${e.value}').join(',')}'}',
    );
    if (full) return '手机空间不足，恢复未开始';
    return null;
  }

  Future<bool> _isRestored(HistoryDb db, String runId, String asset) async =>
      (await db.autoFreeRunItems(runId)).any(
        (item) => item['asset_id'] == asset && item['outcome'] == 'restored',
      );

  static String? _cloudProblem(
    Map<String, Object?> item,
    DriveFileMetadata? meta,
  ) {
    if (meta == null) return 'cloud_error';
    if (meta.trashed || meta.status == 'cloud_trashed') return 'cloud_trashed';
    if (!meta.ok) {
      return meta.status == 'cloud_not_found'
          ? 'cloud_not_found'
          : 'cloud_error';
    }
    return meta.size == item['size'] &&
            meta.md5Checksum?.toLowerCase() ==
                (item['md5'] as String?)?.toLowerCase()
        ? null
        : 'backup_changed';
  }

  /// Links the history to an identical file that is on the phone already.
  Future<bool> _useLocal(
    HistoryDb db,
    HistoryRecord record,
    HistoryFile file,
    Map<String, Object?> item,
  ) async {
    final asset = item['asset_id'] as String;
    final md5 = (item['md5'] as String?)?.toLowerCase();
    if (md5 == null) return false;
    final candidates = <String?>{
      if (file.status == FileStatus.found) file.mediaId,
      item['media_id'] as String?,
    }.nonNulls.where((id) => id.isNotEmpty).toSet();
    try {
      if (await _findByName(file) case final found?) candidates.add(found);
    } catch (_) {
      // Without the album index the file is downloaded.
    }
    for (final id in candidates) {
      if (!await _isPresent(id)) continue;
      final MediaMd5Result local;
      try {
        local = await _md5Loader(id);
      } catch (_) {
        continue;
      }
      if (!local.ok) continue;
      if (local.md5?.toLowerCase() != md5 &&
          !await DriveUploadService.sameAsBackup(
            id,
            md5: md5,
            size: item['size'] as int?,
          )) {
        continue;
      }
      if (file.status == FileStatus.found && file.mediaId == id) {
        await db.markAutoFreeRestored(asset, md5, _clock());
        return true;
      }
      final now = _clock();
      return db.recordDriveRestore(
        platform: record.platform,
        postId: record.postId,
        assetId: asset,
        driveFileId: item['drive_file_id'] as String,
        mediaId: id,
        filename: file.filename,
        startedAt: now,
        relativePath: file.relativePath,
        md5: md5,
        size: item['size'] as int?,
      );
    }
    return false;
  }

  /// Settles files whose download ended without reaching the history, and
  /// returns what the others wait for, by asset.
  Future<Map<String, String>> refresh(String runId) async {
    final db = await _openDb();
    final open = [
      for (final item in await db.autoFreeRunItems(runId))
        if (item['outcome'] == 'restoring') item['asset_id'] as String,
    ];
    if (open.isEmpty) return const {};
    final List<TransferJobSnapshot> jobs;
    try {
      jobs = await _transfers();
    } catch (_) {
      return {for (final asset in open) asset: '正在恢复'};
    }
    // A retry leaves the failed download of the first try in the list.
    final latest = <String, TransferJobSnapshot>{};
    for (final job in jobs) {
      final asset = job.driveAssetId;
      if (asset == null) continue;
      final seen = latest[asset];
      if (seen == null || job.createdAt >= seen.createdAt) latest[asset] = job;
    }
    final waiting = <String, String>{};
    final ended = <String, ({String outcome, String? reason})>{};
    for (final asset in open) {
      final job = latest[asset];
      if (job == null) {
        // Queued a moment ago, or lost with the transfer database.
        if (DriveBackupCoordinator.instance.isRestoringAsset(asset)) {
          waiting[asset] = '正在恢复';
        } else {
          ended[asset] = (outcome: 'restore_failed', reason: 'interrupted');
        }
      } else if (const {
        'failed',
        'canceled',
        'interrupted',
      }.contains(job.state)) {
        ended[asset] = (
          outcome: 'restore_failed',
          reason: job.state == 'failed'
              ? job.restoreFailure ?? 'restore_failed'
              : job.state,
        );
      } else {
        waiting[asset] = switch (job.state) {
          _ when job.waitingWifi => '等待 Wi-Fi',
          'waiting_network' => '等待网络',
          'storage_full' => '手机空间不足，等待释放空间',
          'paused' => '已暂停',
          'done' => '正在核对',
          _ when job.totalBytes > 0 =>
            '正在恢复 ${(job.bytesRead * 100 / job.totalBytes).clamp(0, 100).toInt()}%',
          _ => '正在恢复',
        };
      }
    }
    if (ended.isNotEmpty) {
      // One may have been recorded since the list was read.
      final still = {
        for (final item in await db.autoFreeRunItems(runId))
          if (item['outcome'] == 'restoring') item['asset_id'],
      };
      ended.removeWhere((asset, _) => !still.contains(asset));
      await db.settleAutoFreeItems(runId, ended);
      DevLog.write(
        'FREE',
        'run=${DevLog.shortHash(runId)} stage=restore_failed files=${ended.length} '
            'reasons=${{for (final end in ended.values) end.reason}.join(',')}',
      );
    }
    return waiting;
  }
}

/// Reasons kept with `restore_failed`, in words.
String autoFreeRestoreFailure(String? code) => switch (code) {
  'record_missing' => '历史记录已删除，无法恢复到原帖',
  'cloud_not_found' || 'cloud_missing' => '云端备份不存在',
  'cloud_trashed' => '文件已移入 Google Drive 回收站',
  'cloud_error' => '暂时无法连接 Google Drive，请稍后重试',
  'backup_changed' => '云端文件与释放时的备份不一致',
  'storage_full' => '手机空间不足',
  'restored_md5' || 'md5_mismatch' => '下载的文件校验不一致',
  'canceled' => '已取消',
  'interrupted' => '恢复被中断',
  'restore_failed' || null => '下载失败，请重试',
  _ => restoreRejectionMessage(code),
};
