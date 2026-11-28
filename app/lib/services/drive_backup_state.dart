import 'dart:async';

import 'package:flutter/foundation.dart';

import 'drive_upload_service.dart';
import 'history_db.dart';

class UnbackedSummary {
  const UnbackedSummary({
    required this.postCount,
    required this.totalBytes,
    required this.records,
  });

  final int postCount;
  final int totalBytes;
  final List<HistoryRecord> records;
}

/// Manages the in-memory Google Drive backup state cache and queue actions.
///
/// Subscribes to [DriveUploadService.events] and incrementally updates
/// per-asset and per-post backup states without blocking UI scrolling.
class DriveBackupCoordinator extends ChangeNotifier {
  DriveBackupCoordinator._()
      : _eventStreamOverride = null,
        _snapshotLoaderOverride = null,
        _queueStatusLoaderOverride = null,
        _enqueueOverride = null;

  @visibleForTesting
  DriveBackupCoordinator.forTest({
    Stream<DriveUploadEvent>? eventStream,
    Future<List<DriveUploadJobStatus>> Function()? snapshotLoader,
    Future<DriveQueueStatus> Function()? queueStatusLoader,
    Future<int> Function(List<DriveUploadRequestItem>)? enqueueFn,
  })  : _eventStreamOverride = eventStream,
        _snapshotLoaderOverride = snapshotLoader,
        _queueStatusLoaderOverride = queueStatusLoader,
        _enqueueOverride = enqueueFn;

  static final DriveBackupCoordinator instance = DriveBackupCoordinator._();

  final Stream<DriveUploadEvent>? _eventStreamOverride;
  final Future<List<DriveUploadJobStatus>> Function()? _snapshotLoaderOverride;
  final Future<DriveQueueStatus> Function()? _queueStatusLoaderOverride;
  final Future<int> Function(List<DriveUploadRequestItem>)? _enqueueOverride;

  final Map<String, DriveUploadJobStatus> _jobsByAssetId = {};
  final Map<String, List<DriveUploadJobStatus>> _jobsByPostKey = {};
  String? _pausedReason;
  bool _wifiOnly = true;
  bool _initialized = false;
  bool _initializing = false;
  StreamSubscription<DriveUploadEvent>? _sub;

  String? get pausedReason => _pausedReason;
  bool get wifiOnly => _wifiOnly;
  bool get isInitialized => _initialized;

  List<DriveUploadJobStatus> get allJobs => List.unmodifiable(_jobsByAssetId.values);

  static String postKey(String platform, String postId) => '$platform:$postId';

  static String roleForFile(HistoryFile file) {
    if (file.pairId != null && !file.isImage) return 'live_video';
    return 'main';
  }

  static String assetIdForFile(HistoryRecord record, HistoryFile file) {
    final role = roleForFile(file);
    return '${record.platform}:${record.postId}#${file.itemIndex}:$role';
  }

  static String mimeTypeForFile(HistoryFile file) {
    if (!file.isImage) return 'video/mp4';
    final lower = file.filename.toLowerCase();
    if (lower.endsWith('.png')) return 'image/png';
    if (lower.endsWith('.webp')) return 'image/webp';
    if (lower.endsWith('.gif')) return 'image/gif';
    return 'image/jpeg';
  }

  /// Worst-case state aggregation for a post with multiple files/jobs:
  /// failed > uploading/verifying > waitingNetwork/waitingWifi > queued > done (only when all non-skipped are done).
  static DriveBackupState aggregateStates(Iterable<DriveBackupState> states) {
    final list = states.toList();
    if (list.isEmpty) return DriveBackupState.none;
    if (list.any((s) => s == DriveBackupState.failed)) return DriveBackupState.failed;
    if (list.any((s) => s == DriveBackupState.uploading)) return DriveBackupState.uploading;
    if (list.any((s) => s == DriveBackupState.verifying)) return DriveBackupState.verifying;
    if (list.any((s) => s == DriveBackupState.waitingNetwork)) return DriveBackupState.waitingNetwork;
    if (list.any((s) => s == DriveBackupState.waitingWifi)) return DriveBackupState.waitingWifi;
    if (list.any((s) => s == DriveBackupState.queued)) return DriveBackupState.queued;
    final nonSkipped = list.where((s) => s != DriveBackupState.skipped).toList();
    if (nonSkipped.isNotEmpty && nonSkipped.every((s) => s == DriveBackupState.done)) {
      return DriveBackupState.done;
    }
    return DriveBackupState.none;
  }

  DriveBackupState statusForPost(String platform, String postId) {
    final jobs = _jobsByPostKey[postKey(platform, postId)];
    if (jobs == null || jobs.isEmpty) return DriveBackupState.none;
    return aggregateStates(jobs.map((j) => j.state));
  }

  DriveBackupState statusForRecord(HistoryRecord record) {
    final uploadable = uploadableFilesForRecord(record);
    if (uploadable.isEmpty) {
      return statusForPost(record.platform, record.postId);
    }
    final fileStates = <DriveBackupState>[];
    for (final file in uploadable) {
      final job = _jobsByAssetId[assetIdForFile(record, file)];
      fileStates.add(job?.state ?? DriveBackupState.none);
    }
    // Include any sidecar (:xmp) jobs for this post as well.
    final postJobs = _jobsByPostKey[postKey(record.platform, record.postId)] ?? const [];
    for (final job in postJobs) {
      if (job.role == 'xmp') {
        fileStates.add(job.state);
      }
    }
    return aggregateStates(fileStates);
  }

  double? progressForPost(String platform, String postId) {
    final jobs = _jobsByPostKey[postKey(platform, postId)];
    if (jobs == null || jobs.isEmpty) return null;
    var total = 0;
    var uploaded = 0;
    for (final j in jobs) {
      if (j.expectedSize > 0) {
        total += j.expectedSize;
        uploaded += j.state == DriveBackupState.done ? j.expectedSize : j.uploadedBytes;
      }
    }
    if (total <= 0) return null;
    return (uploaded / total).clamp(0.0, 1.0);
  }

  List<HistoryFile> uploadableFilesForRecord(HistoryRecord record) {
    return record.files
        .where((f) =>
            f.mediaId != null &&
            f.mediaId!.isNotEmpty &&
            f.status != FileStatus.deleted &&
            f.status != FileStatus.notFound)
        .toList();
  }

  List<DriveUploadRequestItem> buildUploadItemsForRecord(HistoryRecord record) {
    final files = uploadableFilesForRecord(record);
    return files.map((file) {
      final role = roleForFile(file);
      return DriveUploadRequestItem(
        mediaId: file.mediaId!,
        platform: record.platform,
        postId: record.postId,
        itemIndex: file.itemIndex,
        role: role,
        fileName: file.filename,
        mimeType: mimeTypeForFile(file),
        downloadedAt: file.savedAt > 0 ? file.savedAt : record.createdAt.millisecondsSinceEpoch,
        expectedSize: file.size ?? 0,
        assetId: '${record.platform}:${record.postId}#${file.itemIndex}:$role',
      );
    }).toList();
  }

  List<String> assetIdsForRecord(HistoryRecord record) {
    final ids = <String>{
      for (final file in record.files) assetIdForFile(record, file),
      for (final file in record.files) '${record.platform}:${record.postId}#${file.itemIndex}:xmp',
    };
    final postJobs = _jobsByPostKey[postKey(record.platform, record.postId)] ?? const [];
    for (final j in postJobs) {
      ids.add(j.assetId);
    }
    return ids.toList();
  }

  List<String> assetIdsForFile(HistoryRecord record, HistoryFile file) {
    return [
      assetIdForFile(record, file),
      '${record.platform}:${record.postId}#${file.itemIndex}:xmp',
    ];
  }

  UnbackedSummary computeUnbackedSummary(List<HistoryRecord> records) {
    final unbacked = <HistoryRecord>[];
    var totalBytes = 0;
    for (final r in records) {
      if (r.isDeleted) continue;
      final files = uploadableFilesForRecord(r);
      if (files.isEmpty) continue;
      if (statusForRecord(r) == DriveBackupState.done) continue;
      unbacked.add(r);
      for (final f in files) {
        totalBytes += f.size ?? 0;
      }
    }
    return UnbackedSummary(
      postCount: unbacked.length,
      totalBytes: totalBytes,
      records: unbacked,
    );
  }

  Future<void> ensureInitialized() async {
    if (_initialized || _initializing) return;
    _initializing = true;
    try {
      final ok = await refresh();
      if (!ok) return;
      _sub ??= (_eventStreamOverride ?? DriveUploadService.events).listen(
        _onEvent,
        onError: (_) {},
      );
      _initialized = true;
    } catch (_) {
      // Non-fatal in environments without platform channel (e.g. unit tests).
    } finally {
      _initializing = false;
    }
  }

  Future<bool> refresh() async {
    try {
      final jobs = await (_snapshotLoaderOverride != null
          ? _snapshotLoaderOverride()
          : DriveUploadService.snapshot());
      final status = await (_queueStatusLoaderOverride != null
          ? _queueStatusLoaderOverride()
          : DriveUploadService.getQueueStatus());
      _replaceSnapshot(jobs, status.pausedReason, status.wifiOnly);
      notifyListeners();
      return true;
    } catch (_) {
      return false;
    }
  }

  void _replaceSnapshot(
    List<DriveUploadJobStatus> jobs,
    String? pausedReason,
    bool wifiOnly,
  ) {
    _jobsByAssetId.clear();
    _jobsByPostKey.clear();
    for (final job in jobs) {
      _jobsByAssetId[job.assetId] = job;
      _jobsByPostKey.putIfAbsent(postKey(job.platform, job.postId), () => []).add(job);
    }
    _pausedReason = pausedReason;
    _wifiOnly = wifiOnly;
  }

  void _onEvent(DriveUploadEvent event) {
    var changed = false;
    if (event.pausedReason != _pausedReason &&
        (event.type == 'queue_paused' ||
            event.type == 'queue_resumed' ||
            event.pausedReason != null)) {
      _pausedReason = event.pausedReason;
      changed = true;
    }
    if (event.type == 'queue_resumed') {
      _pausedReason = null;
      changed = true;
    }

    if (event.assetId.isNotEmpty) {
      final existing = _jobsByAssetId[event.assetId];
      if (existing != null) {
        final updated = DriveUploadJobStatus(
          assetId: existing.assetId,
          mediaId: existing.mediaId,
          platform: existing.platform,
          postId: existing.postId,
          itemIndex: existing.itemIndex,
          role: existing.role,
          fileName: existing.fileName,
          mimeType: existing.mimeType,
          downloadedAt: existing.downloadedAt,
          expectedSize: event.totalBytes > 0 ? event.totalBytes : existing.expectedSize,
          uploadedBytes: event.uploadedBytes,
          state: event.state != DriveBackupState.none ? event.state : existing.state,
          reason: event.reason ?? existing.reason,
          driveFileId: event.driveFileId ?? existing.driveFileId,
        );
        _jobsByAssetId[event.assetId] = updated;
        final key = postKey(existing.platform, existing.postId);
        final list = _jobsByPostKey[key];
        if (list != null) {
          final idx = list.indexWhere((j) => j.assetId == event.assetId);
          if (idx >= 0) {
            list[idx] = updated;
          } else {
            list.add(updated);
          }
        }
        changed = true;
      } else {
        // New job (e.g. discovered sidecar) — refresh snapshot asynchronously.
        unawaited(refresh());
        return;
      }
    }

    if (changed) {
      notifyListeners();
    }
  }

  Future<int> enqueuePosts(List<HistoryRecord> records) async {
    final items = <DriveUploadRequestItem>[];
    for (final r in records) {
      items.addAll(buildUploadItemsForRecord(r));
    }
    if (items.isEmpty) return 0;
    final count = _enqueueOverride != null
        ? await _enqueueOverride(items)
        : await DriveUploadService.enqueueUpload(items);
    await refresh();
    return count;
  }

  @override
  void dispose() {
    _sub?.cancel();
    _sub = null;
    super.dispose();
  }
}

