import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

enum DriveBackupState {
  none,
  queued,
  waitingNetwork,
  waitingWifi,
  uploading,
  verifying,
  done,
  failed,
  skipped,
  cancelled,

  /// Reconciliation found the file locally present but missing on Drive
  /// (deleted, in the trash, or size mismatch). Kept assetId, cleared
  /// driveFileId. Auto-backup re-queues it; otherwise the badge shows
  /// "云端缺失" and offers "重新备份".
  cloudMissing,

  /// Restored from Drive catalog while the media file lives only on Drive.
  cloudOnly,

  /// Currently downloading a `cloudOnly` item back to the local album.
  restoring,

  /// The record came back from Drive, and the file on the phone is still to be
  /// compared with it: neither backed up nor releasable.
  unchecked;

  /// `confirm_copy…`: the post was saved again after a delete task, and Drive
  /// has not said yet whether the copy is still there.
  static DriveBackupState fromJob(String? state, String? reason) =>
      state == 'skipped' &&
          (reason == 'pending_check' ||
              reason == 'confirm_copy' ||
              reason == 'confirm_copy_check')
      ? unchecked
      : fromValue(state);

  static DriveBackupState fromValue(String? v) {
    switch (v) {
      case 'queued':
        return DriveBackupState.queued;
      case 'waiting_network':
        return DriveBackupState.waitingNetwork;
      case 'waiting_wifi':
        return DriveBackupState.waitingWifi;
      case 'uploading':
        return DriveBackupState.uploading;
      case 'verifying':
        return DriveBackupState.verifying;
      case 'done':
        return DriveBackupState.done;
      case 'failed':
        return DriveBackupState.failed;
      case 'skipped':
        return DriveBackupState.skipped;
      case 'cancelled':
        return DriveBackupState.cancelled;
      case 'cloud_missing':
        return DriveBackupState.cloudMissing;
      case 'cloud_only':
        return DriveBackupState.cloudOnly;
      case 'restoring':
        return DriveBackupState.restoring;
      default:
        return DriveBackupState.none;
    }
  }

  /// The same rule as the native `DriveJobState.isTerminal`: a file missing in
  /// the cloud waits for the user, nothing is running for it.
  bool get isTerminal =>
      this == DriveBackupState.cloudMissing ||
      this == DriveBackupState.done ||
      this == DriveBackupState.failed ||
      this == DriveBackupState.skipped ||
      this == DriveBackupState.unchecked ||
      this == DriveBackupState.cancelled;

  bool get isInFlight =>
      this == DriveBackupState.queued ||
      this == DriveBackupState.waitingNetwork ||
      this == DriveBackupState.waitingWifi ||
      this == DriveBackupState.uploading ||
      this == DriveBackupState.verifying;
}

class DriveOriginalResult {
  const DriveOriginalResult({
    required this.status,
    this.source,
    this.path,
    this.bytes = 0,
    this.expectedBytes = 0,
  });

  /// `ok` | `waiting_wifi` | `md5_mismatch` | `failed` | `cancelled`
  final String status;
  final String? source;
  final String? path;
  final int bytes;
  final int expectedBytes;

  bool get isOk => status == 'ok' && path != null && path!.isNotEmpty;
  bool get isWaitingWifi => status == 'waiting_wifi';
}

class DriveUploadRequestItem {
  const DriveUploadRequestItem({
    required this.mediaId,
    required this.platform,
    required this.postId,
    required this.itemIndex,
    this.role = 'main',
    required this.fileName,
    required this.mimeType,
    required this.downloadedAt,
    required this.expectedSize,
    this.assetId,
  });

  final String mediaId;
  final String platform;
  final String postId;
  final int itemIndex;
  final String role;
  final String fileName;
  final String mimeType;
  final int downloadedAt;
  final int expectedSize;
  final String? assetId;

  Map<String, Object?> toMap() => {
        'mediaId': mediaId,
        'platform': platform,
        'postId': postId,
        'itemIndex': itemIndex,
        'role': role,
        'fileName': fileName,
        'mimeType': mimeType,
        'downloadedAt': downloadedAt,
        'expectedSize': expectedSize,
        if (assetId != null) 'assetId': assetId,
      };
}

class DriveUploadJobStatus {
  DriveUploadJobStatus({
    required this.assetId,
    required this.mediaId,
    required this.platform,
    required this.postId,
    required this.itemIndex,
    required this.role,
    required this.fileName,
    required this.mimeType,
    required this.downloadedAt,
    required this.expectedSize,
    required this.uploadedBytes,
    required this.state,
    this.reason,
    this.driveFileId,
    this.queueHidden = false,
    this.kind = 'media',
    this.md5,
    this.localMissing = false,
    this.needsCheck = false,
    this.updatedAt = 0,
    this.addedAt = 0,
    this.completedAt,
    this.uploadSuccessAt,
    this.uploadSuccessAccount,
    this.uploadSuccessFileId,
    this.uploadSuccessMd5,
    this.uploadSuccessSize,
  });

  final String assetId;
  final String mediaId;
  final String platform;
  final String postId;
  final int itemIndex;
  final String role;
  final String fileName;
  final String mimeType;
  final int downloadedAt;
  final int updatedAt;
  final int addedAt;
  final int? completedAt;
  final int? uploadSuccessAt;
  final String? uploadSuccessAccount;
  final String? uploadSuccessFileId;
  final String? uploadSuccessMd5;
  final int? uploadSuccessSize;
  final int expectedSize;
  final int uploadedBytes;
  final DriveBackupState state;
  final String? reason;
  final String? driveFileId;

  /// 1 when hidden by "清除已完成": still backed up (badge keeps showing it),
  /// but not shown in the upload-queue page.
  final bool queueHidden;

  /// A missing backup the user took off the queue. It counts nowhere in the
  /// queue, while its post keeps the "云端缺失" state.
  bool get removedMissing =>
      queueHidden && state == DriveBackupState.cloudMissing;

  /// `media` or `post` (the `posts/<platform>_<postId>.json` task, build 110).
  final String kind;

  /// Drive-reported MD5 of the uploaded bytes (null for the post JSON task).
  final String? md5;

  /// Asked for a missing backup in the queue only: the album has no file either.
  final bool localMissing;

  /// An old backup record without proof of its upload. It keeps showing as
  /// backed up, but its file may not be released before it was compared.
  final bool needsCheck;

  bool get isPostJson => kind == 'post';

  /// Drive has this file with other content, so it was not uploaded.
  bool get differsFromCloud =>
      state == DriveBackupState.skipped && driveDiffersText(reason) != null;

  factory DriveUploadJobStatus.fromMap(Map<Object?, Object?> map) {
    return DriveUploadJobStatus(
      assetId: map['assetId'] as String? ?? '',
      mediaId: map['mediaId'] as String? ?? '',
      platform: map['platform'] as String? ?? '',
      postId: map['postId'] as String? ?? '',
      itemIndex: (map['itemIndex'] as num?)?.toInt() ?? 1,
      role: map['role'] as String? ?? 'main',
      fileName: map['fileName'] as String? ?? '',
      mimeType: map['mimeType'] as String? ?? 'application/octet-stream',
      downloadedAt: (map['downloadedAt'] as num?)?.toInt() ?? 0,
      updatedAt: (map['updatedAt'] as num?)?.toInt() ?? 0,
      addedAt: (map['addedAt'] as num?)?.toInt() ?? 0,
      completedAt: (map['completedAt'] as num?)?.toInt(),
      uploadSuccessAt: (map['uploadSuccessAt'] as num?)?.toInt(),
      uploadSuccessAccount: map['uploadSuccessAccount'] as String?,
      uploadSuccessFileId: map['uploadSuccessFileId'] as String?,
      uploadSuccessMd5: map['uploadSuccessMd5'] as String?,
      uploadSuccessSize: (map['uploadSuccessSize'] as num?)?.toInt(),
      expectedSize: (map['expectedSize'] as num?)?.toInt() ?? 0,
      uploadedBytes: (map['uploadedBytes'] as num?)?.toInt() ?? 0,
      state: DriveBackupState.fromJob(
        map['state'] as String?,
        map['reason'] as String?,
      ),
      reason: map['reason'] as String?,
      driveFileId: map['driveFileId'] as String?,
      queueHidden: map['queueHidden'] as bool? ?? false,
      kind: map['kind'] as String? ?? 'media',
      md5: map['md5'] as String?,
      localMissing: map['localMissing'] as bool? ?? false,
      needsCheck: map['needsCheck'] as bool? ?? false,
    );
  }

  DriveUploadJobStatus copyWith({
    int? expectedSize,
    int? uploadedBytes,
    DriveBackupState? state,
    String? reason,
    String? driveFileId,
  }) {
    return DriveUploadJobStatus(
      assetId: assetId,
      mediaId: mediaId,
      platform: platform,
      postId: postId,
      itemIndex: itemIndex,
      role: role,
      fileName: fileName,
      mimeType: mimeType,
      downloadedAt: downloadedAt,
      updatedAt: updatedAt,
      addedAt: addedAt,
      completedAt: completedAt,
      uploadSuccessAt: uploadSuccessAt,
      uploadSuccessAccount: uploadSuccessAccount,
      uploadSuccessFileId: uploadSuccessFileId,
      uploadSuccessMd5: uploadSuccessMd5,
      uploadSuccessSize: uploadSuccessSize,
      expectedSize: expectedSize ?? this.expectedSize,
      uploadedBytes: uploadedBytes ?? this.uploadedBytes,
      state: state ?? this.state,
      reason: reason ?? this.reason,
      driveFileId: driveFileId ?? this.driveFileId,
      queueHidden: queueHidden,
      kind: kind,
      md5: md5,
      localMissing: localMissing,
      needsCheck: needsCheck,
    );
  }
}

class DriveUploadEvent {
  DriveUploadEvent({
    required this.type,
    required this.assetId,
    required this.state,
    required this.uploadedBytes,
    required this.totalBytes,
    this.reason,
    this.driveFileId,
    this.pausedReason,
    this.nativeMs = 0,
    this.kind = 'media',
  });

  final String type;
  final String assetId;
  final DriveBackupState state;
  final int uploadedBytes;
  final int totalBytes;
  final String? reason;
  final String? driveFileId;
  final String? pausedReason;

  /// Milliseconds on the native clock when the event left Kotlin. Pairs with
  /// [receivedAtMs] for the `[DRIVE] badge_event` latency line (build 110).
  final int nativeMs;

  /// `media` or `post` (the posts JSON task).
  final String kind;

  /// Milliseconds on the Dart clock when the coordinator handled the event.
  final int receivedAtMs = DateTime.now().millisecondsSinceEpoch;

  factory DriveUploadEvent.fromMap(Map<Object?, Object?> map) {
    return DriveUploadEvent(
      type: map['type'] as String? ?? '',
      assetId: map['assetId'] as String? ?? '',
      state: DriveBackupState.fromJob(
        map['state'] as String?,
        map['reason'] as String?,
      ),
      uploadedBytes: (map['uploadedBytes'] as num?)?.toInt() ?? 0,
      totalBytes: (map['totalBytes'] as num?)?.toInt() ?? 0,
      reason: map['reason'] as String?,
      driveFileId: map['driveFileId'] as String?,
      pausedReason: map['pausedReason'] as String?,
      nativeMs: (map['nativeMs'] as num?)?.toInt() ?? 0,
      kind: map['kind'] as String? ?? 'media',
    );
  }
}

class CatalogSyncProgress {
  const CatalogSyncProgress({
    required this.stage,
    this.completed = 0,
    this.total = 0,
  });

  /// Native catalog sync stage or a restore-plan preparation stage.
  final String stage;
  final int completed;
  final int total;

  String get displayLabel {
    switch (stage) {
      case 'listing':
        return '列出文件…';
      case 'fetching_json':
        return total > 0 ? '拉取 JSON（$completed/$total）' : '拉取 JSON…';
      case 'comparing_local':
        return '对比本地…';
      case 'building_summary':
        return '生成摘要…';
      default:
        return '同步中…';
    }
  }
}

class DriveQueueStatus {
  DriveQueueStatus({
    required this.pausedReason,
    required this.wifiOnly,
    this.remoteMedia = const {},
  });

  final String? pausedReason;
  final bool wifiOnly;
  final Map<String, String> remoteMedia;
}

class DriveUploadService {
  static const MethodChannel _channel = MethodChannel('easysave/drive');
  static const EventChannel _events = EventChannel('easysave/drive/events');

  /// Whether a native side is listening on the Drive channel. Without it
  /// `receiveBroadcastStream()` reports a MissingPluginException through
  /// FlutterError instead of the stream, which would fail every widget test
  /// that mounts the history page.
  ///
  /// build 113: only a **positive** probe is cached. Caching a negative result
  /// permanently silenced the event bridge for the whole process whenever the
  /// first ping raced channel registration (or ran on an engine whose channels
  /// were not attached yet) — the coordinator then never re-subscribed. A
  /// failed probe now leaves the cache unset so the next call re-probes.
  static bool? _nativeAvailable;

  @visibleForTesting
  static void resetNativeAvailableForTesting() => _nativeAvailable = null;

  static Future<bool> nativeAvailable() async {
    final cached = _nativeAvailable;
    if (cached == true) return true;
    var ok = false;
    try {
      ok = await _channel.invokeMethod<bool>('ping') ?? false;
    } catch (_) {
      ok = false;
    }
    _nativeAvailable = ok;
    return ok;
  }

  static Stream<DriveUploadEvent> get events {
    // build 113: no cached-false gate. Returning an empty stream when a stale
    // probe said "unavailable" made every re-subscribe attempt a no-op — the
    // coordinator could never recover. Listening again on
    // `receiveBroadcastStream()` triggers a fresh native onListen, so a
    // re-subscribe re-attaches the sink. Callers still probe
    // `nativeAvailable()` before the first subscribe (widget-test safety).
    return _events
        .receiveBroadcastStream()
        .where((e) => e is Map)
        .map((e) => DriveUploadEvent.fromMap(e as Map<Object?, Object?>));
  }

  /// v1.15 P2-1: stream of native cloud catalog sync stage progress events.
  static Stream<CatalogSyncProgress> get catalogSyncEvents => events
      .where((e) => e.type == 'catalog_sync_progress')
      .map(
        (e) => CatalogSyncProgress(
          stage: e.reason ?? 'listing',
          completed: e.uploadedBytes,
          total: e.totalBytes,
        ),
      );

  static Future<int> enqueueUpload(List<DriveUploadRequestItem> files) async {
    final res = await _channel.invokeMapMethod<Object?, Object?>('enqueueUpload', {
      'files': files.map((f) => f.toMap()).toList(),
    });
    return (res?['enqueued'] as num?)?.toInt() ?? 0;
  }

  static Future<void> cancel(String assetId) async {
    await _channel.invokeMethod<void>('cancel', {'assetId': assetId});
  }

  static Future<void> cancelAllQueued() async {
    await _channel.invokeMethod<void>('cancelAllQueued');
  }

  static Future<void> retry(String assetId) async {
    await _channel.invokeMethod<void>('retry', {'assetId': assetId});
  }

  static Future<int> retryAllFailed() async {
    final res = await _channel.invokeMapMethod<Object?, Object?>('retryAllFailed');
    return (res?['retried'] as num?)?.toInt() ?? 0;
  }

  static Future<void> removeAllFailed() async {
    await _channel.invokeMethod<void>('removeAllFailed');
  }

  static Future<int> clearCompleted() async {
    final res = await _channel.invokeMapMethod<Object?, Object?>('clearCompleted');
    return (res?['cleared'] as num?)?.toInt() ?? 0;
  }

  static Future<int> clearAllJobs() async {
    final res = await _channel.invokeMapMethod<Object?, Object?>('clearAllJobs');
    return (res?['cleared'] as num?)?.toInt() ?? 0;
  }

  static Future<void> setUploadPolicy({required bool wifiOnly}) async {
    await _channel.invokeMethod<void>('setUploadPolicy', {'wifiOnly': wifiOnly});
  }

  static Future<void> pauseQueue(String reason) async {
    await _channel.invokeMethod<void>('pauseQueue', {'reason': reason});
  }

  static Future<void> resumeQueue() async {
    await _channel.invokeMethod<void>('resumeQueue');
  }

  static Future<Map<String, dynamic>> deleteDriveBackups(List<String> assetIds) async {
    final res = await _channel.invokeMapMethod<Object?, Object?>(
      'deleteDriveBackups',
      {'assetIds': assetIds},
    );
    return Map<String, dynamic>.from(res ?? const <String, dynamic>{});
  }

  /// Drops the Drive deletes of a post that have not run yet, because the post
  /// is being saved again. Best effort: the native queue checks once more before
  /// it uploads.
  static Future<void> cancelPendingDeletes(
    String platform,
    String postId,
  ) async {
    try {
      await _channel.invokeMethod<void>('cancelPendingDeletes', {
        'platform': platform,
        'postId': postId,
      });
    } catch (_) {}
  }

  /// build 111 fix 4: single-item delete where the user kept the Drive copy.
  /// Marks the job rows (no Drive call, no deletion); the rebuilt post JSON
  /// then lists those files with `localDeleted: true` so a future restore is
  /// the user's decision. Returns how many rows were actually marked.
  static Future<int> markLocalDeleted(List<String> assetIds) async {
    if (assetIds.isEmpty) return 0;
    final res = await _channel.invokeMapMethod<Object?, Object?>(
      'markLocalDeleted',
      {'assetIds': assetIds},
    );
    return (res?['marked'] as num?)?.toInt() ?? 0;
  }

  /// v1.15 P2-0a: whole-post delete where the user kept the Drive backup.
  /// Marks `drive_posts.local_deleted_at` and enqueues `kind=post`
  /// (`content_changed`) so cloud `posts/*.json` records `localDeleted: true`.
  static Future<Map<String, int>> markPostsLocalDeleted(
    List<Map<String, String>> posts,
  ) async {
    if (posts.isEmpty) return const {'marked': 0, 'enqueued': 0};
    final res = await _channel.invokeMapMethod<Object?, Object?>(
      'markPostsLocalDeleted',
      {'posts': posts},
    );
    return {
      'marked': (res?['marked'] as num?)?.toInt() ?? 0,
      'enqueued': (res?['enqueued'] as num?)?.toInt() ?? 0,
    };
  }

  /// v1.15 P2-0a: clears post-level `localDeleted` markers (e.g. SnackBar undo)
  /// and re-enqueues `kind=post` (`content_changed`) for affected posts.
  static Future<Map<String, int>> clearPostsLocalDeleted(
    List<Map<String, String>> posts,
  ) async {
    if (posts.isEmpty) return const {'cleared': 0, 'enqueued': 0};
    final res = await _channel.invokeMapMethod<Object?, Object?>(
      'clearPostsLocalDeleted',
      {'posts': posts},
    );
    return {
      'cleared': (res?['cleared'] as num?)?.toInt() ?? 0,
      'enqueued': (res?['enqueued'] as num?)?.toInt() ?? 0,
    };
  }

  static Future<DriveQueueStatus> getQueueStatus() async {
    final res = await _channel.invokeMapMethod<Object?, Object?>('getQueueStatus');
    return DriveQueueStatus(
      pausedReason: res?['pausedReason'] as String?,
      wifiOnly: res?['wifiOnly'] as bool? ?? true,
      remoteMedia: Map<String, String>.from(
        (res?['remoteMedia'] as Map?) ?? const {},
      ),
    );
  }

  static Future<List<DriveUploadJobStatus>> snapshot() async {
    final res = await _channel.invokeListMethod<Object?>('snapshot');
    if (res == null) return const [];
    return res
        .whereType<Map<Object?, Object?>>()
        .map(DriveUploadJobStatus.fromMap)
        .toList();
  }

  /// How many old backups on this phone still have to be compared, and whether
  /// that is `running`, or waiting for the `battery` or a `transfer`.
  static Future<({int left, String state})> legacyCheckStatus() async {
    try {
      final res = await _channel.invokeMapMethod<Object?, Object?>(
        'legacyCheckStatus',
      );
      return (
        left: (res?['left'] as num?)?.toInt() ?? 0,
        state: res?['state'] as String? ?? 'idle',
      );
    } catch (_) {
      return (left: 0, state: 'idle');
    }
  }

  /// Writes the files that differ from their backup to the log and remembers
  /// since when. [clearedGroups] (`platform:post#item`) agree again. Only for
  /// the log: a failure never affects the check.
  static Future<void> recordMismatches(
    List<Map<String, String>> files,
    Set<String> clearedGroups,
  ) async {
    if (files.isEmpty && clearedGroups.isEmpty) return;
    try {
      await _channel.invokeMethod<void>('recordMismatches', {
        'files': files,
        'cleared': clearedGroups.toList(),
      });
    } catch (_) {}
  }

  /// P1-4 reconciliation (Drive Changes API). Pass [force] for the manual
  /// "立即检查" button (bypasses the 6-hour throttle).
  static Future<Map<String, dynamic>> reconcile({bool force = false}) async {
    final res = await _channel.invokeMapMethod<Object?, Object?>('reconcile', {
      'force': force,
    });
    return Map<String, dynamic>.from(res ?? const <String, dynamic>{});
  }

  /// v1.16 P3-1/P3-2: Generates persistent 420px JPEG thumbnails in
  /// `filesDir/freed_thumbs/` for local media items before freeing space.
  /// Returns summary counts (`total`, `ok`, `failed`, `ms`) and per-item
  /// `results` (`assetId`, `mediaId`, `ok`, `reason`).
  static Future<FreedThumbGenBatchResult> generateFreedThumbs(
    List<Map<String, String>> items,
  ) async {
    if (items.isEmpty) {
      return const FreedThumbGenBatchResult(
        total: 0,
        ok: 0,
        failed: 0,
        ms: 0,
        results: [],
      );
    }
    try {
      final res = await _channel.invokeMapMethod<Object?, Object?>(
        'generateFreedThumbs',
        {'items': items},
      );
      final rawResults = (res?['results'] as List<Object?>?) ?? const [];
      final parsedResults = <FreedThumbGenItemResult>[
        for (final r in rawResults)
          if (r is Map<Object?, Object?>)
            FreedThumbGenItemResult(
              assetId: (r['assetId'] as String?) ?? '',
              mediaId: (r['mediaId'] as String?) ?? '',
              ok: r['ok'] == true,
              reason: r['reason'] as String?,
            ),
      ];
      return FreedThumbGenBatchResult(
        total: (res?['total'] as num?)?.toInt() ?? 0,
        ok: (res?['ok'] as num?)?.toInt() ?? 0,
        failed: (res?['failed'] as num?)?.toInt() ?? 0,
        ms: (res?['ms'] as num?)?.toInt() ?? 0,
        results: parsedResults,
      );
    } on MissingPluginException {
      return const FreedThumbGenBatchResult(
        total: 0,
        ok: 0,
        failed: 0,
        ms: 0,
        results: [],
      );
    }
  }

  static Future<void> notifyPostTagsChanged(Iterable<String> keys) async {
    if (keys.isEmpty) return;
    try {
      await _channel.invokeMethod<Object?>('notifyPostTagsChanged', keys.toSet().toList());
    } catch (_) {
      // Local commit is authoritative. Startup and reconciliation repair missed notifications.
    }
  }

  static Future<Map<String, int>> tagSyncStatus({bool reconcile = false}) async {
    try {
      final result = await _channel.invokeMapMethod<String, int>(
        reconcile ? 'reconcilePostTags' : 'postTagSyncStatus',
      );
      return result ?? const {'unavailable': 1};
    } on MissingPluginException {
      return const {'offline': 1};
    } catch (_) {
      return const {'unavailable': 1};
    }
  }

  /// build 110: the ONE way to (re)write a post's JSON. The native scheduler
  /// builds the body from drive_upload.db + transfer.db and uploads it as a
  /// low-priority `kind=post` queue task, so it completes even when only the
  /// background engine is alive. Returns whether a new task was queued
  /// (false = already pending, or nothing of the post is backed up).
  static Future<bool> enqueuePostJson({
    required String platform,
    required String postId,
    String reason = 'content_changed',
  }) async {
    try {
      final res = await _channel.invokeMapMethod<Object?, Object?>('enqueuePostJson', {
        'platform': platform,
        'postId': postId,
        'reason': reason,
      });
      return res?['queued'] as bool? ?? false;
    } catch (_) {
      return false;
    }
  }

  /// P1-4 "云端缺失 / 重新备份": re-queue a post's cloud-missing files that are
  /// still present locally. Returns `{enqueued, targets}`; when `targets > 0`
  /// and `enqueued == 0` the local file is also gone ("本机和云端都没有这个文件").
  static Future<Map<String, dynamic>> rebackupMissing({
    required String platform,
    String? postId,
  }) async {
    final res = await _channel.invokeMapMethod<Object?, Object?>('rebackupMissing', {
      'platform': platform,
      if (postId != null) 'postId': postId,
    });
    return Map<String, dynamic>.from(res ?? const <String, dynamic>{});
  }

  /// P3-3: immediately hand off locally-present assets whose Drive files were
  /// discovered missing/trashed during free-space verification, matching the
  /// reconciler's `processMissing` semantics (`requeued` vs `marked`).
  static Future<Map<String, String>> handleCloudMissing(
    List<String> assetIds,
  ) async {
    if (assetIds.isEmpty) return const <String, String>{};
    try {
      final res = await _channel.invokeMapMethod<Object?, Object?>(
        'handleCloudMissing',
        {'assetIds': assetIds},
      );
      if (res == null) return const <String, String>{};
      return {
        for (final entry in res.entries)
          if (entry.key is String && entry.value is String)
            entry.key as String: entry.value as String,
      };
    } catch (_) {
      return const <String, String>{};
    }
  }

  /// v1.15 P2-1: syncs Drive `posts/*.json` & `kind=media` into the local SQLite
  /// cache (`drive_post_cache` + `drive_remote_media_cache`) using incremental
  /// Changes API when available, and returns the cached snapshot.
  static Future<Map<String, dynamic>> syncRestoreCatalog({
    bool forceFull = false,
  }) async {
    final res = await _channel.invokeMapMethod<Object?, Object?>(
      'syncRestoreCatalog',
      {'forceFull': forceFull},
    );
    return Map<String, dynamic>.from(res ?? const <String, dynamic>{});
  }

  /// Read-only snapshot of Drive `posts/*.json` and `kind=media` files for the
  /// v1.15 restore dry-run in Developer Options. Reuses [syncRestoreCatalog].
  static Future<Map<String, dynamic>> fetchRestoreDryRunSnapshot({
    bool forceFull = false,
  }) =>
      syncRestoreCatalog(forceFull: forceFull);

  /// v1.15 P2-2b: registers restored Drive files into `drive_upload.db` as
  /// `DONE` + `queueHidden = true` with `driveFileId`/`md5`/`size` so auto-backup
  /// never re-uploads already-backed-up restored items.
  static Future<int> registerRestoredDriveFiles(
    List<Map<String, Object?>> files,
  ) async {
    if (files.isEmpty) return 0;
    final res = await _channel.invokeMethod<int>(
      'registerRestoredDriveFiles',
      {'files': files},
    );
    return res ?? 0;
  }

  /// Loads a `cloudOnly` image at original resolution into `cache/drive_view`.
  static Future<DriveOriginalResult> loadDriveOriginal({
    required String assetId,
    required String driveFileId,
    bool allowMobile = false,
  }) async {
    try {
      final res = await _channel.invokeMapMethod<Object?, Object?>(
        'loadDriveOriginal',
        {
          'assetId': assetId,
          'driveFileId': driveFileId,
          'allowMobile': allowMobile,
        },
      );
      if (res == null) {
        return const DriveOriginalResult(status: 'failed');
      }
      return DriveOriginalResult(
        status: (res['status'] as String?) ?? 'failed',
        source: res['source'] as String?,
        path: res['path'] as String?,
        bytes: (res['bytes'] as num?)?.toInt() ?? 0,
        expectedBytes: (res['expectedBytes'] as num?)?.toInt() ?? 0,
      );
    } catch (_) {
      return const DriveOriginalResult(status: 'failed');
    }
  }

  static Future<void> cancelDriveOriginal(String driveFileId) async {
    if (driveFileId.trim().isEmpty) return;
    try {
      await _channel.invokeMethod<void>(
        'cancelDriveOriginal',
        {'driveFileId': driveFileId},
      );
    } catch (_) {}
  }

  /// Queries Drive `files.get` (`fields=id,trashed,size,md5Checksum`) with
  /// 4-way concurrency on the native side (bypasses Wi-Fi-only policy).
  static Future<List<DriveFileMetadata>> verifyDriveFiles(
    List<String> fileIds,
  ) async {
    if (fileIds.isEmpty) return const [];
    final raw = await _channel.invokeMethod<List<Object?>>(
      'verifyDriveFiles',
      {'fileIds': fileIds},
    );
    if (raw == null) return const [];
    return raw
        .whereType<Map<Object?, Object?>>()
        .map(DriveFileMetadata.fromMap)
        .toList();
  }

  /// Developer diagnostic: counts Drive media with more than one version.
  /// Reads lists only. The text is what the page shows.
  static Future<String> scanRevisions() async {
    try {
      final raw = await _channel.invokeMapMethod<String, Object?>(
        'scanRevisions',
      );
      final days = raw?['oldestDays'];
      final failed = raw?['failed'] as int? ?? 0;
      return '共 ${raw?['files'] ?? 0} 个文件，${raw?['multiple'] ?? 0} 个有多个历史版本'
          '${days == null ? '' : '，最早的版本在 $days 天前'}'
          '${failed == 0 ? '' : '，$failed 个未能读取'}';
    } on PlatformException catch (error) {
      return error.code == 'needs_auth' ? '检查失败：请重新授权 Google Drive' : '检查失败，请稍后重试';
    } on MissingPluginException {
      return '当前版本不支持此检查';
    }
  }

  /// Pixel size of a local file, read from the file itself.
  static Future<({int width, int height})?> mediaFrame(String mediaId) async {
    try {
      final raw = await _channel.invokeMapMethod<String, Object?>(
        'mediaFrame',
        {'mediaId': mediaId},
      );
      if (raw == null) return null;
      return (width: raw['width']! as int, height: raw['height']! as int);
    } catch (_) {
      return null;
    }
  }

  /// Streams the local MediaStore file identified by [mediaId] to compute its
  /// lowercase hex MD5 and byte size.
  static Future<MediaMd5Result> computeMediaMd5(String mediaId) async {
    final raw = await _channel.invokeMapMethod<Object?, Object?>(
      'computeMediaMd5',
      {'mediaId': mediaId},
    );
    if (raw == null) {
      return const MediaMd5Result(ok: false, reason: 'native_null');
    }
    return MediaMd5Result.fromMap(raw);
  }

  @visibleForTesting
  static Future<bool> Function(String mediaId, String md5, int size)?
  sameAsBackupOverride;

  /// Whether a file that differs from its backup ([md5], [size]) is the same
  /// content plus the source information this app wrote into it. False when in
  /// doubt.
  static Future<bool> sameAsBackup(
    String mediaId, {
    required String? md5,
    required int? size,
  }) async {
    if (mediaId.isEmpty || md5 == null || md5.isEmpty) return false;
    if (size == null || size <= 0) return false;
    final override = sameAsBackupOverride;
    if (override != null) return override(mediaId, md5, size);
    try {
      return await _channel.invokeMethod<bool>('sameAsBackup', {
            'mediaId': mediaId,
            'md5': md5,
            'size': size,
          }) ??
          false;
    } catch (_) {
      return false;
    }
  }

  /// Remembers that source information was written into the file of [assetId].
  /// True when Drive has the original.
  static Future<bool> recordContentLink({
    required String assetId,
    required ({String md5, int size}) original,
    required ({String md5, int size}) written,
  }) async {
    try {
      return await _channel.invokeMethod<bool>('recordContentLink', {
        'assetId': assetId,
        'originalMd5': original.md5,
        'originalSize': original.size,
        'writtenMd5': written.md5,
            'writtenSize': written.size,
          }) ??
          false;
    } catch (_) {
      // The file is still recognised by leaving the information out.
      return false;
    }
  }
}

/// A local file that differs from the one on Drive is not uploaded. In words,
/// or null for the other reasons of a skipped job.
String? driveDiffersText(String? reason) => switch (reason) {
  'local_smaller' => '与云端不一致：本地文件较小，云端原文件已保留',
  'local_larger' => '与云端不一致：本地文件较大，云端原文件已保留',
  'local_md5' => '与云端不一致：大小相同但内容不同，云端原文件已保留',
  'unverified' => '与云端不一致：没有校验信息，无法确认内容，云端原文件已保留',
  _ => null,
};

class DriveFileMetadata {
  const DriveFileMetadata({
    required this.fileId,
    required this.ok,
    required this.status,
    this.trashed = false,
    this.size,
    this.md5Checksum,
    this.httpCode,
    this.createdAt,
    this.modifiedAt,
    this.width,
    this.height,
  });

  final String fileId;
  final bool ok;
  final String status; // ok | cloud_not_found | cloud_trashed | cloud_error
  final bool trashed;
  final int? size;
  final String? md5Checksum;
  final int? httpCode;

  /// When Drive got the file, and when it last changed there (epoch ms). An
  /// upload can replace the content in place, so the last upload was between.
  final int? createdAt, modifiedAt;

  /// Pixels, when Drive has read the image or video.
  final int? width, height;

  factory DriveFileMetadata.fromMap(Map<Object?, Object?> map) {
    return DriveFileMetadata(
      fileId: map['fileId'] as String? ?? '',
      ok: map['ok'] as bool? ?? false,
      status: map['status'] as String? ?? 'cloud_error',
      trashed: map['trashed'] as bool? ?? false,
      size: (map['size'] as num?)?.toInt(),
      md5Checksum: map['md5Checksum'] as String?,
      httpCode: (map['httpCode'] as num?)?.toInt(),
      createdAt: _epoch(map['createdTime']),
      modifiedAt: _epoch(map['modifiedTime']),
      width: (map['width'] as num?)?.toInt(),
      height: (map['height'] as num?)?.toInt(),
    );
  }
}

int? _epoch(Object? time) =>
    DateTime.tryParse(time as String? ?? '')?.millisecondsSinceEpoch;

class MediaMd5Result {
  const MediaMd5Result({
    required this.ok,
    this.sidecarRequired,
    this.md5,
    this.size,
    this.reason,
    this.modifiedAt,
    this.hasProvenance,
  });

  /// The file's own modification time (epoch ms).
  final int? modifiedAt;

  /// Whether source information written by this app is in the file.
  final bool? hasProvenance;
  final bool ok;
  final String? md5;
  final int? size;
  final String? reason;

  final bool? sidecarRequired;

  factory MediaMd5Result.fromMap(Map<Object?, Object?> map) {
    return MediaMd5Result(
      sidecarRequired: map['sidecarRequired'] as bool?,
      ok: map['ok'] as bool? ?? false,
      md5: map['md5'] as String?,
      size: (map['size'] as num?)?.toInt(),
      reason: map['reason'] as String?,
      modifiedAt: (map['modifiedAt'] as num?)?.toInt(),
      hasProvenance: map['hasProvenance'] as bool?,
    );
  }
}

class FreedThumbGenItemResult {
  const FreedThumbGenItemResult({
    required this.assetId,
    required this.mediaId,
    required this.ok,
    this.reason,
  });

  final String assetId;
  final String mediaId;
  final bool ok;
  final String? reason;
}

class FreedThumbGenBatchResult {
  const FreedThumbGenBatchResult({
    required this.total,
    required this.ok,
    required this.failed,
    required this.ms,
    required this.results,
  });

  final int total;
  final int ok;
  final int failed;
  final int ms;
  final List<FreedThumbGenItemResult> results;
}

