import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../core/dev_log.dart';
import 'drive_post_json.dart';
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

class DriveQueueSummary {
  const DriveQueueSummary({
    required this.activeCount,
    required this.doneCount,
    required this.totalCount,
    required this.failedCount,
    this.pausedReason,
  });

  final int activeCount;
  final int doneCount;
  final int totalCount;
  final int failedCount;
  final String? pausedReason;

  bool get hasVisibleQueue => activeCount > 0 || failedCount > 0;
}

/// Manages the in-memory Google Drive backup state cache and queue actions.
///
/// Separates state-change notifications (used by history cards & badges per post)
/// from throttled byte-progress events (used only by the upload queue page),
/// preventing scroll jank during batch uploads.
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
  final Map<String, ValueNotifier<DriveBackupState>> _postStateNotifiers = {};
  final ValueNotifier<DriveQueueSummary> queueSummaryNotifier = ValueNotifier(
    const DriveQueueSummary(activeCount: 0, doneCount: 0, totalCount: 0, failedCount: 0),
  );
  final StreamController<DriveUploadEvent> _queueProgressController =
      StreamController<DriveUploadEvent>.broadcast();

  String? _pausedReason;
  bool _wifiOnly = true;
  bool _initialized = false;
  bool _initializing = false;
  StreamSubscription<DriveUploadEvent>? _sub;

  String? get pausedReason => _pausedReason;
  bool get wifiOnly => _wifiOnly;
  bool get isInitialized => _initialized;
  Stream<DriveUploadEvent> get progressEvents => _queueProgressController.stream;

  List<DriveUploadJobStatus> get allJobs => List.unmodifiable(_jobsByAssetId.values);

  static String postKey(String platform, String postId) =>
      '${canonicalPlatform(platform)}:$postId';

  /// The Drive `appProperties.assetId` used for the post JSON
  /// (`posts/<platform>_<postId>.json`), matching the native `upsertPost`
  /// (`assetId = "post:" + postKey`). Used to delete the JSON together with the
  /// media when the user asks to remove the Drive backup.
  static String postAssetId(String platform, String postId) =>
      'post:${canonicalPlatform(platform)}:${postId.trim()}';

  /// Last posts-JSON written per postKey: lets a re-completion after a content
  /// change re-write the JSON exactly once, and never spam identical upserts.
  final Map<String, String> _lastPostJson = {};

  String? driveFileIdForAsset(String assetId) => _jobsByAssetId[assetId]?.driveFileId;

  /// Builds this post's `posts/<platform>_<postId>.json` from the local catalog
  /// and upserts it on Drive. Driven by the native `post_complete` event (all
  /// files of the post reached DONE) and by content changes (item deleted,
  /// missing file restored, re-download). De-duplicated by postKey + content.
  Future<void> upsertPostJsonFor(String platform, String postId) async {
    try {
      final db = await HistoryDb.instance();
      final record = await db.getByPostId(postId, platform: canonicalPlatform(platform));
      if (record == null || record.isDeleted) return;
      final json = jsonEncode(PostJson.build(record, driveFileIdFor: driveFileIdForAsset));
      final dedupKey = postKey(platform, postId);
      if (_lastPostJson[dedupKey] == json) return;
      _lastPostJson[dedupKey] = json;
      await DriveUploadService.upsertPost(
        platform: canonicalPlatform(platform),
        postId: postId,
        json: json,
      );
    } catch (_) {
      // Best-effort: a later reconcile / backfill will retry.
    }
  }

  static String roleForFile(HistoryFile file) {
    if (file.pairId != null && !file.isImage) return 'live_video';
    return 'main';
  }

  /// Platforms the Drive queue accepts (must match Kotlin
  /// `DriveUploadScheduler.ALLOWED_PLATFORMS`).
  static const Set<String> allowedPlatforms = {'xhs', 'instagram', 'x', 'tiktok'};

  /// One normalization on both ends (Dart + Kotlin): trim + lowercase.
  static String canonicalPlatform(String platform) => platform.trim().toLowerCase();

  /// The single asset-id / badge-key rule shared by Dart and Kotlin:
  /// `{platform}:{postId}#{itemIndex}:{role}` (itemIndex is 1-based).
  static String badgeKey(String platform, String postId, int itemIndex, String role) =>
      '${canonicalPlatform(platform)}:$postId#$itemIndex:$role';

  static String assetIdForFile(HistoryRecord record, HistoryFile file) {
    final role = roleForFile(file);
    return badgeKey(record.platform, record.postId, file.itemIndex, role);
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
  /// failed > uploading/verifying > waitingNetwork/waitingWifi > queued > done (only when all non-skipped/non-cancelled are done).
  static DriveBackupState aggregateStates(Iterable<DriveBackupState> states) {
    final list = states.toList();
    if (list.isEmpty) return DriveBackupState.none;
    if (list.any((s) => s == DriveBackupState.failed)) return DriveBackupState.failed;
    if (list.any((s) => s == DriveBackupState.uploading)) return DriveBackupState.uploading;
    if (list.any((s) => s == DriveBackupState.verifying)) return DriveBackupState.verifying;
    if (list.any((s) => s == DriveBackupState.waitingNetwork)) return DriveBackupState.waitingNetwork;
    if (list.any((s) => s == DriveBackupState.waitingWifi)) return DriveBackupState.waitingWifi;
    if (list.any((s) => s == DriveBackupState.cloudMissing)) return DriveBackupState.cloudMissing;
    if (list.any((s) => s == DriveBackupState.queued)) return DriveBackupState.queued;
    final activeOrDone = list
        .where((s) => s != DriveBackupState.skipped && s != DriveBackupState.cancelled)
        .toList();
    if (activeOrDone.isNotEmpty && activeOrDone.every((s) => s == DriveBackupState.done)) {
      return DriveBackupState.done;
    }
    return DriveBackupState.none;
  }

  /// Returns a per-post [ValueListenable] that only notifies when that post's
  /// aggregated [DriveBackupState] changes (never on byte-progress ticks).
  ValueListenable<DriveBackupState> postStateListenable(String platform, String postId) {
    final key = postKey(platform, postId);
    return _postStateNotifiers.putIfAbsent(
      key,
      () => ValueNotifier<DriveBackupState>(statusForPost(platform, postId)),
    );
  }

  DriveBackupState statusForPost(String platform, String postId) {
    final jobs = _jobsByPostKey[postKey(platform, postId)];
    if (jobs == null || jobs.isEmpty) return DriveBackupState.none;
    return aggregateStates(jobs.map((j) => j.state));
  }

  /// Looks up the job for a history file by the canonical badge key only.
  /// A miss is treated as "not backed up": the old component-match fallback
  /// (itemIndex +/- 0/1) could mistake a neighbouring file for a backed-up one
  /// and later cause a wrong file to be deleted during space release.
  DriveUploadJobStatus? _jobForFile(HistoryRecord record, HistoryFile file) {
    final role = roleForFile(file);
    final canonical = badgeKey(record.platform, record.postId, file.itemIndex, role);
    final direct = _jobsByAssetId[canonical];
    if (direct != null) return direct;
    assert(() {
      DevLog.write(
        'DRIVE',
        '[DRIVE] badge_key post=${_shortHash(record.postId)} history=$canonical match=n',
        level: DevLogLevel.warn,
      );
      return true;
    }());
    return null;
  }

  static String _shortHash(String value) {
    // Privacy-safe short hash for logs (matches Kotlin DriveLog.shortHash shape).
    return value.length <= 6 ? value : value.substring(0, 6);
  }

  DriveBackupState statusForRecord(HistoryRecord record) {
    final uploadable = uploadableFilesForRecord(record);
    if (uploadable.isEmpty) {
      return statusForPost(record.platform, record.postId);
    }
    final fileStates = <DriveBackupState>[];
    for (final file in uploadable) {
      final job = _jobForFile(record, file);
      fileStates.add(job?.state ?? DriveBackupState.none);
    }
    final postJobs = _jobsByPostKey[postKey(record.platform, record.postId)] ?? const [];
    for (final job in postJobs) {
      if (job.role == 'xmp') {
        fileStates.add(job.state);
      }
    }
    return aggregateStates(fileStates);
  }

  /// True if ANY file or job belonging to [record] currently has a Drive backup
  /// (so delete confirmation offers "同时删除 Google Drive 上的备份").
  bool hasAnyDriveBackup(HistoryRecord record) {
    final postJobs = _jobsByPostKey[postKey(record.platform, record.postId)] ?? const [];
    if (postJobs.any((j) => j.state == DriveBackupState.done || (j.driveFileId?.isNotEmpty == true))) {
      return true;
    }
    for (final file in record.files) {
      final job = _jobsByAssetId[assetIdForFile(record, file)];
      if (job != null && (job.state == DriveBackupState.done || (job.driveFileId?.isNotEmpty == true))) {
        return true;
      }
    }
    return false;
  }

  double? progressForPost(String platform, String postId) {
    final jobs = _jobsByPostKey[postKey(platform, postId)];
    if (jobs == null || jobs.isEmpty) return null;
    var total = 0;
    var uploaded = 0;
    for (final j in jobs) {
      if (j.state == DriveBackupState.cancelled) continue;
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
        assetId: badgeKey(record.platform, record.postId, file.itemIndex, role),
      );
    }).toList();
  }

  List<String> assetIdsForRecord(HistoryRecord record) {
    final ids = <String>{
      for (final file in record.files) assetIdForFile(record, file),
      for (final file in record.files) '${record.platform}:${record.postId}#${file.itemIndex}:xmp',
      // P1-4: deleting a whole post's Drive backup also removes its posts JSON.
      postAssetId(record.platform, record.postId),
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
      _syncPostNotifiers();
      _updateQueueSummary();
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

  void _syncPostNotifiers([String? onlyPostKey]) {
    if (onlyPostKey != null) {
      final notifier = _postStateNotifiers[onlyPostKey];
      if (notifier != null) {
        final parts = onlyPostKey.split(':');
        if (parts.length >= 2) {
          final next = statusForPost(parts[0], parts.sublist(1).join(':'));
          if (notifier.value != next) notifier.value = next;
        }
      }
      return;
    }
    for (final entry in _postStateNotifiers.entries) {
      final parts = entry.key.split(':');
      if (parts.length >= 2) {
        final next = statusForPost(parts[0], parts.sublist(1).join(':'));
        if (entry.value.value != next) entry.value.value = next;
      }
    }
  }

  void _updateQueueSummary() {
    final relevant = _jobsByAssetId.values.where(
      (j) =>
          j.state != DriveBackupState.cancelled &&
          j.state != DriveBackupState.skipped &&
          !(j.state == DriveBackupState.done && j.reason == 'existing'),
    );
    var active = 0;
    var done = 0;
    var total = 0;
    var failed = 0;
    for (final j in relevant) {
      total++;
      if (!j.state.isTerminal) active++;
      if (j.state == DriveBackupState.done) done++;
      if (j.state == DriveBackupState.failed) failed++;
    }
    queueSummaryNotifier.value = DriveQueueSummary(
      activeCount: active,
      doneCount: done,
      totalCount: total,
      failedCount: failed,
      pausedReason: _pausedReason,
    );
  }

  void _onEvent(DriveUploadEvent event) {
    // P1-4: native scheduler finished every file of a post -> write its JSON.
    if (event.type == 'post_complete') {
      final key = event.assetId;
      final idx = key.indexOf(':');
      if (idx > 0) {
        unawaited(upsertPostJsonFor(key.substring(0, idx), key.substring(idx + 1)));
      }
      return;
    }
    // Byte-progress events go ONLY to the queue page stream; they never rebuild history badges!
    if (event.type == 'job_progress') {
      if (event.assetId.isNotEmpty) {
        final existing = _jobsByAssetId[event.assetId];
        if (existing != null) {
          _jobsByAssetId[event.assetId] = DriveUploadJobStatus(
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
            state: existing.state,
            reason: existing.reason,
            driveFileId: existing.driveFileId,
          );
        }
      }
      _queueProgressController.add(event);
      return;
    }

    if (event.type == 'queue_cleared') {
      unawaited(refresh());
      return;
    }

    var stateChanged = false;
    if (event.pausedReason != _pausedReason &&
        (event.type == 'queue_paused' ||
            event.type == 'queue_resumed' ||
            event.pausedReason != null)) {
      _pausedReason = event.pausedReason;
      stateChanged = true;
    }
    if (event.type == 'queue_resumed') {
      _pausedReason = null;
      stateChanged = true;
    }

    String? affectedPostKey;
    if (event.assetId.isNotEmpty) {
      final existing = _jobsByAssetId[event.assetId];
      if (existing != null) {
        final nextState = event.state != DriveBackupState.none ? event.state : existing.state;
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
          state: nextState,
          reason: event.reason ?? existing.reason,
          driveFileId: event.driveFileId ?? existing.driveFileId,
        );
        _jobsByAssetId[event.assetId] = updated;
        affectedPostKey = postKey(existing.platform, existing.postId);
        final list = _jobsByPostKey[affectedPostKey];
        if (list != null) {
          final idx = list.indexWhere((j) => j.assetId == event.assetId);
          if (idx >= 0) {
            list[idx] = updated;
          } else {
            list.add(updated);
          }
        }
        stateChanged = true;
      } else {
        unawaited(refresh());
        return;
      }
    }

    if (stateChanged) {
      _syncPostNotifiers(affectedPostKey);
      _updateQueueSummary();
      _queueProgressController.add(event);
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
    _queueProgressController.close();
    queueSummaryNotifier.dispose();
    for (final n in _postStateNotifiers.values) {
      n.dispose();
    }
    _postStateNotifiers.clear();
    super.dispose();
  }
}
