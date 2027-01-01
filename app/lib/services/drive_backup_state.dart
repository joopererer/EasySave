import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../core/dev_log.dart';
import 'frame_timing_log.dart';
import 'drive_upload_service.dart';
import 'history_db.dart';
import 'history_io.dart';
import 'live_pairs.dart';

enum RestoreKind { single, live, ambiguous }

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
  }) : _eventStreamOverride = eventStream,
       _snapshotLoaderOverride = snapshotLoader,
       _queueStatusLoaderOverride = queueStatusLoader,
       _enqueueOverride = enqueueFn;

  static final DriveBackupCoordinator instance = DriveBackupCoordinator._();

  final Stream<DriveUploadEvent>? _eventStreamOverride;
  final Future<List<DriveUploadJobStatus>> Function()? _snapshotLoaderOverride;
  final Future<DriveQueueStatus> Function()? _queueStatusLoaderOverride;
  final Future<int> Function(List<DriveUploadRequestItem>)? _enqueueOverride;

  final Map<String, DriveUploadJobStatus> _jobsByAssetId = {};
  Map<String, String> _remoteMedia = const {};
  Set<String> _restoringAssets = const {};
  Set<String> _restoreWifiAssets = const {};
  Set<String> _restoreNetworkAssets = const {};
  final Set<String> _pendingRestoreAssets = <String>{};
  final activeRestoreCount = ValueNotifier<int>(0);
  final Map<String, List<DriveUploadJobStatus>> _jobsByPostKey = {};
  final Map<String, ValueNotifier<DriveBackupState>> _postStateNotifiers = {};
  final ValueNotifier<DriveQueueSummary> queueSummaryNotifier = ValueNotifier(
    const DriveQueueSummary(
      activeCount: 0,
      doneCount: 0,
      totalCount: 0,
      failedCount: 0,
    ),
  );
  final StreamController<DriveUploadEvent> _queueProgressController =
      StreamController<DriveUploadEvent>.broadcast();

  String? _pausedReason;
  bool _wifiOnly = true;
  bool _initialized = false;
  bool _initializing = false;
  int _initAttempts = 0;
  Timer? _initRetry;
  StreamSubscription<DriveUploadEvent>? _sub;

  // build 113: event-bridge resilience. The build 111 field report showed 66
  // native state transitions with 0 Dart deliveries — the subscription died
  // silently and nothing rebuilt it. A dead subscription is now cleared, logged
  // and re-established with backoff; every resubscribe is followed by a
  // snapshot pull so events missed while the bridge was down are backfilled.
  bool _disposed = false;
  int _resubAttempts = 0;
  Timer? _resubRetry;

  /// Backoff base for event-bridge re-subscription. Production uses 600ms
  /// (doubling up to 30s); tests set it to zero so the retry timer fires on
  /// the next event-loop turn.
  @visibleForTesting
  Duration resubBackoffBase = const Duration(milliseconds: 600);

  String? get pausedReason => _pausedReason;
  bool get wifiOnly => _wifiOnly;
  bool get isInitialized => _initialized;
  Stream<DriveUploadEvent> get progressEvents =>
      _queueProgressController.stream;

  List<DriveUploadJobStatus> get allJobs =>
      List.unmodifiable(_jobsByAssetId.values);

  static String postKey(String platform, String postId) =>
      '${canonicalPlatform(platform)}:$postId';

  /// The Drive `appProperties.assetId` used for the post JSON
  /// (`posts/<platform>_<postId>.json`), matching the native `upsertPost`
  /// (`assetId = "post:" + postKey`). Used to delete the JSON together with the
  /// media when the user asks to remove the Drive backup.
  static String postAssetId(String platform, String postId) =>
      'post:${canonicalPlatform(platform)}:${postId.trim()}';

  String? driveFileIdForAsset(String assetId) =>
      _jobsByAssetId[assetId]?.driveFileId;

  bool isCloudMissingForAsset(String? assetId) =>
      _jobsByAssetId[assetId]?.state == DriveBackupState.cloudMissing;

  bool isRestoringAsset(String? assetId) =>
      assetId != null &&
      (_restoringAssets.contains(assetId) ||
          _pendingRestoreAssets.contains(assetId));
  bool isRestoreWaitingWifi(String? assetId) =>
      _restoreWifiAssets.contains(assetId);

  bool isRestoreWaitingNetwork(String? assetId) =>
      _restoreNetworkAssets.contains(assetId);

  void markRestorePending(Iterable<String> assetIds) {
    var added = false;
    for (final id in assetIds) {
      if (id.isNotEmpty && _pendingRestoreAssets.add(id)) {
        added = true;
      }
    }
    if (added) {
      notifyListeners();
    }
  }

  void clearRestorePending(Iterable<String> assetIds) {
    var removed = false;
    for (final id in assetIds) {
      if (_pendingRestoreAssets.remove(id)) {
        removed = true;
      }
    }
    if (removed) {
      notifyListeners();
    }
  }

  String? restoreActionLabel(HistoryRecord record, {int? itemIndex}) {
    final prefix = '${postKey(record.platform, record.postId)}#';
    bool matches(String assetId) => itemIndex == null
        ? assetId.startsWith(prefix)
        : assetId.startsWith('$prefix$itemIndex:');
    if (_restoreWifiAssets.any(matches)) return '等待 Wi-Fi';
    if (_restoreNetworkAssets.any(matches)) return '等待网络';
    if (_restoringAssets.any(matches)) return '下载中…';
    return null;
  }

  void updateRestoringAssets(
    Set<String> assets, {
    Set<String> waitingWifi = const {},
    Set<String> waitingNetwork = const {},
    int? activeCount,
  }) {
    activeRestoreCount.value = activeCount ?? assets.length;
    if (_pendingRestoreAssets.isNotEmpty) {
      for (final id in [...assets, ...waitingWifi, ...waitingNetwork]) {
        _pendingRestoreAssets.remove(id);
      }
    }
    if (setEquals(_restoringAssets, assets) &&
        setEquals(_restoreWifiAssets, waitingWifi) &&
        setEquals(_restoreNetworkAssets, waitingNetwork)) {
      return;
    }
    _restoreNetworkAssets = waitingNetwork;
    final affected = {..._restoringAssets, ...assets};
    _restoringAssets = assets;
    _restoreWifiAssets = waitingWifi;
    for (final assetId in affected) {
      final parsed = parseAssetId(assetId);
      if (parsed == null) continue;
      final notifier =
          _postStateNotifiers[postKey(parsed.platform, parsed.postId)];
      if (notifier != null) {
        notifier.value = statusForPost(parsed.platform, parsed.postId);
      }
    }
    notifyListeners();
  }

  /// Builds this post's `posts/<platform>_<postId>.json` from the native queue.
  ///
  /// build 110: the body is generated on the Kotlin side (transfer.db +
  /// drive_upload.db + the acked post metadata) and uploaded as a low-priority
  /// `kind=post` task, so it works with no Flutter engine alive. The Dart side
  /// only asks for a rewrite — used by UI-triggered cases such as "deleted one
  /// item", where the local catalog changed after the upload finished.
  Future<void> upsertPostJsonFor(String platform, String postId) async {
    try {
      await DriveUploadService.enqueuePostJson(
        platform: canonicalPlatform(platform),
        postId: postId,
        reason: 'content_changed',
      );
    } catch (_) {
      // Best-effort: a later reconcile / backfill will retry.
    }
  }

  static RestoreKind restoreKind(HistoryRecord record, int index) {
    final files = record.files.where((f) => f.itemIndex == index).toList();
    if (files.length == 1) {
      final file = files.single;
      if ((file.pairId?.isNotEmpty ?? false) ||
          file.assetId?.endsWith(':live_video') == true) {
        return RestoreKind.ambiguous;
      }
      final json = record.itemsJson;
      if (json != null && index > 0) {
        try {
          final items = jsonDecode(json);
          if (items is List && index <= items.length &&
              items[index - 1] is Map && items[index - 1]['type'] == 'live') {
            return RestoreKind.ambiguous;
          }
        } on FormatException {
          // A legacy record can still have a valid standalone file.
        }
      }
      return RestoreKind.single;
    }
    if (files.length != 2 || files.first.isImage == files.last.isImage ||
        pairingKeyOf(files.first) != pairingKeyOf(files.last)) {
      return RestoreKind.ambiguous;
    }
    final ids = files.map((f) => f.pairId).whereType<String>()
        .where((id) => id.isNotEmpty).toList();
    if (ids.length == 2) {
      return ids.first == ids.last ? RestoreKind.live : RestoreKind.ambiguous;
    }
    final video = files.firstWhere((f) => !f.isImage);
    final hasRole = video.assetId == badgeKey(record.platform, record.postId, index, 'live_video');
    final sameSave = files.every((f) => f.savedAt > 0) &&
        (files.first.savedAt - files.last.savedAt).abs() <= kSameDownloadPairWindowMs;
    return hasRole || sameSave ? RestoreKind.live : RestoreKind.ambiguous;
  }

  // Signed media is stored in this dedicated album with a separate XMP.
  static bool expectsSidecar(HistoryFile file) =>
      file.isImage && file.relativePath?.replaceAll('\\', '/').toLowerCase()
          .split('/').where((part) => part.isNotEmpty).join('/') == 'download/easysave';

  static String roleForFile(HistoryFile file, [HistoryRecord? record]) {
    if (!file.isImage && ((file.pairId?.isNotEmpty ?? false) ||
        (record != null && restoreKind(record, file.itemIndex) == RestoreKind.live))) {
      return 'live_video';
    }
    return 'main';
  }

  /// Platforms the Drive queue accepts (must match Kotlin
  /// `DriveUploadScheduler.ALLOWED_PLATFORMS`).
  static const Set<String> allowedPlatforms = {
    'xhs',
    'instagram',
    'x',
    'tiktok',
  };

  /// One normalization on both ends (Dart + Kotlin): trim + lowercase.
  static String canonicalPlatform(String platform) =>
      platform.trim().toLowerCase();

  /// The single asset-id / badge-key rule shared by Dart and Kotlin:
  /// `{platform}:{postId}#{itemIndex}:{role}` (itemIndex is 1-based).
  static String badgeKey(
    String platform,
    String postId,
    int itemIndex,
    String role,
  ) => '${canonicalPlatform(platform)}:$postId#$itemIndex:$role';

  static String assetIdForFile(HistoryRecord record, HistoryFile file) {
    final role = roleForFile(file, record);
    return badgeKey(record.platform, record.postId, file.itemIndex, role);
  }

  String? cloudFileId(
    HistoryRecord record,
    HistoryFile file, {
    Map<String, String>? remoteMedia,
    bool includeHistoryId = true,
  }) {
    final assetId = assetIdForFile(record, file);
    final job = _jobsByAssetId[assetId];
    final catalogId = remoteMedia?[assetId];
    if (catalogId != null &&
        catalogId.isNotEmpty &&
        (job?.state != DriveBackupState.cloudMissing ||
            (job?.driveFileId != null && job?.driveFileId != catalogId))) {
      return catalogId;
    }
    if (job?.state == DriveBackupState.cloudMissing ||
        job?.state == DriveBackupState.cancelled) {
      return null;
    }
    final cached = remoteMedia == null ? _remoteMedia[assetId] : null;
    if (cached != null && cached.isNotEmpty) return cached;
    if (job?.state == DriveBackupState.done &&
        job?.driveFileId?.isNotEmpty == true) {
      return job!.driveFileId;
    }
    if (!includeHistoryId) return null;
    final id = file.driveFileId;
    return id != null && id.isNotEmpty ? id : null;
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
  ///
  /// build 112: `none` means "this file has no task record yet" and never
  /// takes part in the vote. It must not veto an in-flight state, and it must
  /// not drag a post whose every other file is already done back to none —
  /// that is what erased the "排队/上传中" badge while a bubble download was
  /// auto-backing up. The post shows none only when it has no task at all.
  static const List<DriveBackupState> _aggregatePriority = [
    DriveBackupState.failed,
    DriveBackupState.restoring,
    DriveBackupState.uploading,
    DriveBackupState.verifying,
    DriveBackupState.waitingNetwork,
    DriveBackupState.waitingWifi,
    DriveBackupState.cloudMissing,
    DriveBackupState.queued,
    DriveBackupState.cloudOnly,
    DriveBackupState.unchecked,
  ];

  static DriveBackupState aggregateStates(Iterable<DriveBackupState> states) {
    final list = states.where((s) => s != DriveBackupState.none).toList();
    if (list.isEmpty) {
      return DriveBackupState.none;
    }
    for (final state in _aggregatePriority) {
      if (list.any((s) => s == state)) {
        return state;
      }
    }
    final activeOrDone = list
        .where(
          (s) =>
              s != DriveBackupState.skipped && s != DriveBackupState.cancelled,
        )
        .toList();
    if (activeOrDone.isNotEmpty &&
        activeOrDone.every((s) => s == DriveBackupState.done)) {
      return DriveBackupState.done;
    }
    return DriveBackupState.none;
  }

  /// Returns a per-post [ValueListenable] that only notifies when that post's
  /// aggregated [DriveBackupState] changes (never on byte-progress ticks).
  ValueListenable<DriveBackupState> postStateListenable(
    String platform,
    String postId,
  ) {
    final key = postKey(platform, postId);
    return _postStateNotifiers.putIfAbsent(
      key,
      () => ValueNotifier<DriveBackupState>(statusForPost(platform, postId)),
    );
  }

  DriveBackupState statusForPost(String platform, String postId) {
    final prefix = '${postKey(platform, postId)}#';
    if (_restoreWifiAssets.any((id) => id.startsWith(prefix))) {
      return DriveBackupState.waitingWifi;
    }
    if (_restoreNetworkAssets.any((id) => id.startsWith(prefix))) {
      return DriveBackupState.waitingNetwork;
    }
    if (_restoringAssets.any((id) => id.startsWith(prefix))) {
      return DriveBackupState.restoring;
    }
    final jobs = _jobsByPostKey[postKey(platform, postId)];
    if (jobs == null || jobs.isEmpty) return DriveBackupState.none;
    // The `posts/….json` task mirrors the media it describes; it must never be
    // the reason a post looks backed up.
    final mediaJobs = jobs.where((j) => !j.isPostJson).toList();
    if (mediaJobs.isEmpty) return DriveBackupState.none;
    return _exceptDiffering(
      aggregateStates(mediaJobs.map((j) => j.state)),
      mediaJobs,
    );
  }

  /// A post with a file that differs from Drive is not backed up, even when all
  /// its other files are.
  static DriveBackupState _exceptDiffering(
    DriveBackupState state,
    Iterable<DriveUploadJobStatus> jobs,
  ) =>
      (state == DriveBackupState.done ||
              state == DriveBackupState.unchecked ||
              state == DriveBackupState.none) &&
          jobs.any((job) => job.differsFromCloud)
      ? DriveBackupState.skipped
      : state;

  DriveBackupState statusForFile(HistoryRecord record, HistoryFile file) {
    FrameTimingLog.instance.count('badge_state');
    if (isRestoreWaitingWifi(assetIdForFile(record, file))) {
      return DriveBackupState.waitingWifi;
    }
    if (isRestoreWaitingNetwork(assetIdForFile(record, file))) {
      return DriveBackupState.waitingNetwork;
    }
    if (isRestoringAsset(assetIdForFile(record, file))) {
      return DriveBackupState.restoring;
    }
    final job = _jobForFile(record, file);
    if (cloudFileId(record, file, includeHistoryId: false) != null &&
        (job == null || job.state == DriveBackupState.done)) {
      return DriveBackupState.done;
    }
    if (job != null &&
        !(job.differsFromCloud && file.status == FileStatus.cloudOnly)) {
      return job.state;
    }
    if (file.status == FileStatus.cloudOnly) return DriveBackupState.cloudOnly;
    return DriveBackupState.none;
  }

  DriveUploadJobStatus? jobForAssetId(String assetId) =>
      _jobsByAssetId[assetId];

  DriveUploadJobStatus? jobForFile(HistoryRecord record, HistoryFile file) =>
      _jobForFile(record, file);

  /// Looks up the job for a history file by the canonical badge key only.
  /// A miss is treated as "not backed up": the old component-match fallback
  /// (itemIndex +/- 0/1) could mistake a neighbouring file for a backed-up one
  /// and later cause a wrong file to be deleted during space release.
  DriveUploadJobStatus? _jobForFile(HistoryRecord record, HistoryFile file) {
    final role = roleForFile(file, record);
    final canonical = badgeKey(
      record.platform,
      record.postId,
      file.itemIndex,
      role,
    );
    final direct = _jobsByAssetId[canonical];
    if (direct != null) return direct;
    assert(() {
      DevLog.write(
        'DRIVE',
        '[DRIVE] badge_key post=${DevLog.shortHash(record.postId)} history=${DevLog.shortHash(canonical)} match=n',
        level: DevLogLevel.warn,
      );
      return true;
    }());
    return null;
  }

  /// Splits a media asset id `{platform}:{postId}#{itemIndex}:{role}` back into
  /// its parts. The platform never contains ':' or '#'; the postId may contain
  /// ':' (handled like [postKey]). Returns null for anything else, in which
  /// case the caller falls back to a snapshot refresh.
  static ({String platform, String postId, int itemIndex, String role})?
  parseAssetId(String assetId) {
    final hashIdx = assetId.indexOf('#');
    if (hashIdx <= 0) return null;
    final colonIdx = assetId.indexOf(':');
    if (colonIdx <= 0 || colonIdx > hashIdx) return null;
    final platform = assetId.substring(0, colonIdx);
    final postId = assetId.substring(colonIdx + 1, hashIdx);
    final tail = assetId.substring(hashIdx + 1).split(':');
    if (platform.isEmpty || postId.isEmpty || tail.length != 2) return null;
    final itemIndex = int.tryParse(tail[0]);
    if (itemIndex == null) return null;
    return (
      platform: platform,
      postId: postId,
      itemIndex: itemIndex,
      role: tail[1],
    );
  }

  /// Kick the reconciler from the badge log when a post's aggregated state
  /// changes. Written once per state transition so a burst of progress events
  /// never floods the log.
  final Map<String, DriveBackupState> _lastLoggedRebuild = {};

  void _logPostStateRebuilt(String postKeyValue, DriveBackupState state) {
    if (!kDebugMode) return;
    final previous = _lastLoggedRebuild[postKeyValue];
    if (previous == state) return;
    _lastLoggedRebuild[postKeyValue] = state;
    final now = DateTime.now().millisecondsSinceEpoch;
    DevLog.write(
      'DRIVE',
      '[DRIVE] badge_card post=${DevLog.shortHash(postKeyValue)} state=${state.name} rebuild_ms=$now',
    );
  }

  void _logBadgeTrace({
    required String postKeyValue,
    required String assetId,
    required String step,
    required DriveBackupState state,
    required bool changed,
  }) {
    unawaited(
      DevLog.write(
        'DRIVE',
        '[DRIVE] badge_trace post=${DevLog.shortHash(postKeyValue)} '
            'asset=${DevLog.shortHash(assetId)} step=$step '
            'state=${state.name} changed=${changed ? 'y' : 'n'}',
      ),
    );
  }

  final Map<String, DriveBackupState> _lastCardBuildState = {};

  /// Records when a history card rebuilt its badge. build 110 logged every
  /// rebuild of every card (scroll alone produced 2691 `badge_rebuild` lines);
  /// a line is now written only when the card actually renders a different
  /// state, so the log answers "did the rebuild that followed this
  /// `badge_event` change the badge?" without flooding. Together with
  /// `badge_event` this shows whether the delay sat in the channel hop or in
  /// the widget rebuild.
  void noteCardBuild(String platform, String postId, DriveBackupState state) {
    if (!kDebugMode) return;
    final key = postKey(platform, postId);
    final previous = _lastCardBuildState[key];
    if (previous == state) return;
    _lastCardBuildState[key] = state;
    final now = DateTime.now().millisecondsSinceEpoch;
    unawaited(
      DevLog.write(
        'DRIVE',
        '[DRIVE] badge_rebuild post=${DevLog.shortHash(key)} state=${state.name} rebuild_ms=$now',
      ),
    );
  }

  DriveBackupState statusForRecord(HistoryRecord record) {
    FrameTimingLog.instance.count('badge_state');
    final prefix = '${postKey(record.platform, record.postId)}#';
    if (_restoreWifiAssets.any((id) => id.startsWith(prefix))) {
      return DriveBackupState.waitingWifi;
    }
    if (statusForPost(record.platform, record.postId) ==
        DriveBackupState.restoring) {
      return DriveBackupState.restoring;
    }
    if (record.isDeleted) {
      return aggregateStates([
        for (final file in record.files)
          isCloudMissingForAsset(assetIdForFile(record, file))
              ? DriveBackupState.cloudMissing
              : cloudFileId(record, file) != null
              ? DriveBackupState.done
              : DriveBackupState.none,
      ]);
    }
    final visible = record.visibleFiles;
    if (visible.isNotEmpty && visible.every(isCloudOnlyHistoryFile)) {
      final postState = statusForPost(record.platform, record.postId);
      if (postState == DriveBackupState.restoring ||
          postState == DriveBackupState.cloudMissing ||
          postState == DriveBackupState.failed) {
        return postState;
      }
      return DriveBackupState.cloudOnly;
    }
    final uploadable = uploadableFilesForRecord(record);
    if (uploadable.isEmpty) {
      return statusForPost(record.platform, record.postId);
    }
    final fileStates = <DriveBackupState>[];
    for (final file in uploadable) {
      final job = _jobForFile(record, file);
      fileStates.add(job?.state ?? DriveBackupState.none);
    }
    final postJobs =
        _jobsByPostKey[postKey(record.platform, record.postId)] ?? const [];
    for (final job in postJobs) {
      if (job.role == 'xmp') {
        fileStates.add(job.state);
      }
    }
    return _exceptDiffering(
      aggregateStates(fileStates),
      postJobs.where((job) => !job.isPostJson),
    );
  }

  /// True if ANY file or job belonging to [record] currently has a Drive backup
  /// (so delete confirmation offers "同时删除 Google Drive 上的备份").
  bool hasAnyDriveBackup(HistoryRecord record) {
    final postJobs =
        (_jobsByPostKey[postKey(record.platform, record.postId)] ?? const [])
            .where((j) => !j.isPostJson);
    if (postJobs.any(
      (j) =>
          j.state == DriveBackupState.done ||
          (j.driveFileId?.isNotEmpty == true),
    )) {
      return true;
    }
    for (final file in record.files) {
      final job = _jobsByAssetId[assetIdForFile(record, file)];
      if (job != null &&
          (job.state == DriveBackupState.done ||
              (job.driveFileId?.isNotEmpty == true))) {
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
        uploaded += j.state == DriveBackupState.done
            ? j.expectedSize
            : j.uploadedBytes;
      }
    }
    if (total <= 0) return null;
    return (uploaded / total).clamp(0.0, 1.0);
  }

  List<HistoryFile> uploadableFilesForRecord(HistoryRecord record) {
    return record.files
        .where(
          (f) =>
              f.mediaId != null &&
              f.mediaId!.isNotEmpty &&
              f.status != FileStatus.deleted &&
              f.status != FileStatus.notFound &&
              f.status != FileStatus.cloudOnly,
        )
        .toList();
  }

  List<DriveUploadRequestItem> buildUploadItemsForRecord(HistoryRecord record) {
    final files = uploadableFilesForRecord(record);
    return files.map((file) {
      final role = roleForFile(file, record);
      return DriveUploadRequestItem(
        mediaId: file.mediaId!,
        platform: record.platform,
        postId: record.postId,
        itemIndex: file.itemIndex,
        role: role,
        fileName: file.filename,
        mimeType: mimeTypeForFile(file),
        downloadedAt: file.savedAt > 0
            ? file.savedAt
            : record.createdAt.millisecondsSinceEpoch,
        expectedSize: file.size ?? 0,
        assetId: badgeKey(record.platform, record.postId, file.itemIndex, role),
      );
    }).toList();
  }

  List<String> assetIdsForRecord(HistoryRecord record) {
    final ids = <String>{
      for (final file in record.files) assetIdForFile(record, file),
      for (final file in record.files)
        '${record.platform}:${record.postId}#${file.itemIndex}:xmp',
      // P1-4: deleting a whole post's Drive backup also removes its posts JSON.
      postAssetId(record.platform, record.postId),
    };
    final postJobs =
        _jobsByPostKey[postKey(record.platform, record.postId)] ?? const [];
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
    if (_initialized || _initializing || _disposed) return;
    _initializing = true;
    try {
      final hasNative =
          _eventStreamOverride != null ||
          await DriveUploadService.nativeAvailable();
      // build 113: a failed probe no longer locks the coordinator out for the
      // process lifetime (DriveUploadService only caches positive results now),
      // so returning here simply leaves this instance uninitialized — a later
      // call (page open, app resume) re-probes and retries.
      if (!hasNative) return; // unit tests / channel not registered yet
      // Subscribe BEFORE the first snapshot. build 109 only subscribed after a
      // successful refresh, so when the snapshot call failed at cold start (or
      // the app was opened while the bubble engine was downloading) no
      // subscription existed and the badge waited for an unrelated refresh.
      _subscribeEvents();
      final ok = await refresh();
      if (ok) {
        _initialized = true;
        return;
      }
      if (_initAttempts < 5) {
        _initAttempts++;
        _initRetry?.cancel();
        _initRetry = Timer(const Duration(milliseconds: 600), () {
          _initRetry = null;
          unawaited(ensureInitialized());
        });
      }
    } catch (_) {
      // Non-fatal in environments without platform channel (e.g. unit tests).
    } finally {
      _initializing = false;
    }
  }

  /// Whether the Drive event bridge currently holds a live subscription.
  /// Cleared by onError/onDone so a dead bridge is detectable (build 113).
  bool get eventBridgeAlive => _sub != null;

  /// build 113 (foreground recovery): rebuild the event subscription if it
  /// died while the app was backgrounded, then pull a snapshot to catch up.
  /// Called from the shell's `AppLifecycleState.resumed` handler.
  Future<void> ensureEventBridge() async {
    if (_disposed) return;
    if (!_initialized) {
      await ensureInitialized();
      return;
    }
    if (_sub != null) return;
    if (_eventStreamOverride == null) {
      final hasNative = await DriveUploadService.nativeAvailable();
      if (!hasNative) return;
    }
    _subscribeEvents();
    _resubAttempts++;
    unawaited(
      DevLog.write(
        'DRIVE',
        '[DRIVE] event_bridge state=resubscribed attempt=$_resubAttempts cause=resume',
      ),
    );
    await refresh();
  }

  /// (Re)subscribes to the Drive event stream: first subscription, backoff
  /// retry, and foreground recovery all funnel through here.
  void _subscribeEvents() {
    _sub?.cancel();
    _sub = null;
    _resubRetry?.cancel();
    _resubRetry = null;
    final stream = _eventStreamOverride ?? DriveUploadService.events;
    _sub = stream.listen(
      _onEvent,
      onError: (Object error) => _onStreamLost(error),
      onDone: () => _onStreamLost(null),
      // build 113: detach on error so the retry installs exactly one listener.
      // Without this the errored subscription kept delivering to _onEvent and
      // every re-subscribe silently doubled the event stream.
      cancelOnError: true,
    );
  }

  void _onStreamLost(Object? error) {
    if (_disposed) return;
    _sub = null;
    _resubAttempts++;
    // build 113: never swallow stream errors. The lost/resubscribed pair makes
    // bridge health visible in v16dl.log (the build 111 report could only be
    // diagnosed by a 66:0 emit/receive mismatch).
    unawaited(
      DevLog.write(
        'DRIVE',
        '[DRIVE] event_bridge state=lost attempt=$_resubAttempts '
            'cause=${error == null ? 'done' : error.runtimeType}',
      ),
    );
    _scheduleResubscribe();
  }

  void _scheduleResubscribe() {
    if (_disposed) return;
    _resubRetry?.cancel();
    final baseMs = resubBackoffBase.inMilliseconds;
    var ms = baseMs;
    if (baseMs > 0) {
      // 0.6s, 1.2s, 2.4s … capped at 30s.
      final shift = (_resubAttempts - 1).clamp(0, 6).toInt();
      ms = (baseMs * (1 << shift)).clamp(baseMs, 30000).toInt();
    }
    _resubRetry = Timer(Duration(milliseconds: ms), () {
      _resubRetry = null;
      if (_disposed || _sub != null) return;
      _subscribeEvents();
      unawaited(
        DevLog.write(
          'DRIVE',
          '[DRIVE] event_bridge state=resubscribed attempt=$_resubAttempts',
        ),
      );
      // Backfill whatever the bridge missed while it was down.
      unawaited(refresh());
    });
  }

  // Reading the queue takes two native calls, and the second one reads the
  // database. State events keep arriving meanwhile and are newer than the job
  // list that is about to be applied.
  int _refreshStarted = 0;
  int _refreshApplied = 0;
  int _refreshesRunning = 0;
  int _eventSeq = 0;
  final Map<String, int> _eventSeqByAssetId = {};

  void _markEvent(String assetId) {
    if (_refreshesRunning > 0) _eventSeqByAssetId[assetId] = ++_eventSeq;
  }

  Future<bool> refresh() async {
    final id = ++_refreshStarted;
    final sinceEvent = _eventSeq;
    _refreshesRunning++;
    try {
      final jobs = await (_snapshotLoaderOverride != null
          ? _snapshotLoaderOverride()
          : DriveUploadService.snapshot());
      final status = await (_queueStatusLoaderOverride != null
          ? _queueStatusLoaderOverride()
          : DriveUploadService.getQueueStatus());
      // A refresh that started later has already been applied.
      if (id < _refreshApplied) return true;
      _refreshApplied = id;
      _replaceSnapshot(
        _withNewerEvents(jobs, sinceEvent),
        status.pausedReason,
        status.wifiOnly,
      );
      _remoteMedia = status.remoteMedia;
      FrameTimingLog.instance
        ..count('drive_refresh')
        ..count('badge_state', _postStateNotifiers.length)
        ..work('drive_sync', () {
          _syncPostNotifiers();
          _updateQueueSummary();
        });
      notifyListeners();
      return true;
    } catch (_) {
      return false;
    } finally {
      if (--_refreshesRunning == 0) _eventSeqByAssetId.clear();
    }
  }

  /// [jobs] with the state of every job an event has changed since [sinceEvent].
  List<DriveUploadJobStatus> _withNewerEvents(
    List<DriveUploadJobStatus> jobs,
    int sinceEvent,
  ) {
    final newer = {
      for (final entry in _eventSeqByAssetId.entries)
        if (entry.value > sinceEvent) entry.key: ?_jobsByAssetId[entry.key],
    };
    if (newer.isEmpty) return jobs;
    return [
      for (final job in jobs)
        if (newer.remove(job.assetId) case final current?)
          job.copyWith(
            expectedSize: current.expectedSize,
            uploadedBytes: current.uploadedBytes,
            state: current.state,
            reason: current.reason,
            driveFileId: current.driveFileId,
          )
        else
          job,
      ...newer.values,
    ];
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
      if (job.kind != 'delete') {
        _jobsByPostKey
            .putIfAbsent(postKey(job.platform, job.postId), () => [])
            .add(job);
      }
    }
    _pausedReason = pausedReason;
    _wifiOnly = wifiOnly;
  }

  void _syncPostNotifiers([String? onlyPostKey, String? traceAssetId]) {
    if (onlyPostKey != null) {
      final parts = onlyPostKey.split(':');
      if (parts.length >= 2) {
        final next = statusForPost(parts[0], parts.sublist(1).join(':'));
        final notifier = _postStateNotifiers[onlyPostKey];
        final didChange = notifier != null && notifier.value != next;
        if (traceAssetId != null) {
          _logBadgeTrace(
            postKeyValue: onlyPostKey,
            assetId: traceAssetId,
            step: 'computed',
            state: next,
            changed: didChange,
          );
        }
        if (notifier != null) {
          if (didChange) notifier.value = next;
          _logPostStateRebuilt(onlyPostKey, next);
        }
        if (traceAssetId != null) {
          _logBadgeTrace(
            postKeyValue: onlyPostKey,
            assetId: traceAssetId,
            step: 'notified',
            state: next,
            changed: didChange,
          );
        }
      }
      return;
    }
    for (final entry in _postStateNotifiers.entries) {
      final parts = entry.key.split(':');
      if (parts.length >= 2) {
        final next = statusForPost(parts[0], parts.sublist(1).join(':'));
        if (entry.value.value != next) entry.value.value = next;
        _logPostStateRebuilt(entry.key, next);
      }
    }
  }

  void _updateQueueSummary() {
    final relevant = _jobsByAssetId.values.where(
      (j) =>
          j.state != DriveBackupState.cancelled &&
          j.state != DriveBackupState.unchecked &&
          j.state != DriveBackupState.skipped &&
          !j.removedMissing &&
          !(j.state == DriveBackupState.done && j.reason == 'existing'),
    );
    var active = 0;
    var done = 0;
    var total = 0;
    var failed = 0;
    for (final j in relevant) {
      // Upkeep, not files of the user: it stays out of the count. The queue
      // page lists it, and one that fails is still marked.
      if (j.kind != 'media') {
        if (j.state == DriveBackupState.failed) failed++;
        continue;
      }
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

  static const _deletePrefix = 'delete:';

  /// Each finished delete removes the record of a file. A long run of them reads
  /// the queue at the start and then at most every 5 seconds.
  late final RefreshCoalescer _deleteRefresh = RefreshCoalescer(
    () => unawaited(refresh()),
    quiet: const Duration(seconds: 1),
    maxWait: const Duration(seconds: 5),
  );

  /// A delete is no backup: it never reaches a badge or the upload count
  /// (build 209). The queue page lists it, and the next snapshot shows which
  /// files have lost their copy.
  void _onDeleteEvent(DriveUploadEvent event) {
    if (event.type == 'job_progress') return;
    final known = _jobsByAssetId[event.assetId];
    if (known != null) {
      _jobsByAssetId[event.assetId] = known.copyWith(
        expectedSize: known.expectedSize,
        uploadedBytes: known.uploadedBytes,
        state: event.state,
        reason: event.reason,
        driveFileId: event.driveFileId,
      );
      _markEvent(event.assetId);
    }
    _queueProgressController.add(event);
    if (known == null || event.state.isTerminal) _deleteRefresh.request();
  }

  void _onEvent(DriveUploadEvent event) {
    FrameTimingLog.instance.count('drive_event');
    // A delivered event is the only real proof the bridge is alive; it resets
    // the re-subscribe backoff (build 113).
    if (_resubAttempts > 0) _resubAttempts = 0;
    if (event.kind == 'delete' || event.assetId.startsWith(_deletePrefix)) {
      _onDeleteEvent(event);
      return;
    }
    // Badge latency probe (build 110): one line per native event carrying both
    // clocks, so a slow badge shows whether the hop or the card rebuild lost
    // the time.
    if (event.assetId.isNotEmpty && event.type != 'job_progress') {
      final parsedForTrace = parseAssetId(event.assetId);
      final tracePostKey = parsedForTrace != null
          ? postKey(parsedForTrace.platform, parsedForTrace.postId)
          : event.assetId;
      _logBadgeTrace(
        postKeyValue: tracePostKey,
        assetId: event.assetId,
        step: 'recv',
        state: event.state,
        changed: false,
      );
      unawaited(
        DevLog.write(
          'DRIVE',
          '[DRIVE] badge_event asset=${DevLog.shortHash(event.assetId)} '
              'state=${event.state.name} native_ms=${event.nativeMs} '
              'dart_recv_ms=${event.receivedAtMs}',
        ),
      );
    }
    // Legacy path: build 109 emitted `post_complete` and expected a live Flutter
    // engine to write the JSON. build 110 queues a native `kind=post` task, so
    // this only remains as a harmless fallback for an older native side.
    if (event.type == 'post_complete') {
      final key = event.assetId;
      final idx = key.indexOf(':');
      if (idx > 0) {
        unawaited(
          upsertPostJsonFor(key.substring(0, idx), key.substring(idx + 1)),
        );
      }
      return;
    }
    // Byte-progress events go ONLY to the queue page stream; they never rebuild history badges!
    if (event.type == 'job_progress') {
      if (event.assetId.isNotEmpty) {
        final existing = _jobsByAssetId[event.assetId];
        if (existing != null) {
          _jobsByAssetId[event.assetId] = existing.copyWith(
            expectedSize: event.totalBytes > 0
                ? event.totalBytes
                : existing.expectedSize,
            uploadedBytes: event.uploadedBytes,
          );
        }
      }
      _queueProgressController.add(event);
      return;
    }

    if (event.type == 'catalog_sync_progress') {
      return;
    }

    if (event.type == 'queue_cleared' || event.type == 'snapshot_changed') {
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
        final nextState = event.state != DriveBackupState.none
            ? event.state
            : existing.state;
        final updated = existing.copyWith(
          expectedSize: event.totalBytes > 0
              ? event.totalBytes
              : existing.expectedSize,
          uploadedBytes: event.uploadedBytes,
          state: nextState,
          reason: event.reason,
          driveFileId: event.driveFileId,
        );
        _jobsByAssetId[event.assetId] = updated;
        _markEvent(event.assetId);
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
        _logBadgeTrace(
          postKeyValue: affectedPostKey,
          assetId: event.assetId,
          step: 'mapped',
          state: nextState,
          changed: existing.state != nextState,
        );
      } else if (event.kind == 'post') {
        _logBadgeTrace(
          postKeyValue: event.assetId,
          assetId: event.assetId,
          step: 'mapped',
          state: event.state,
          changed: false,
        );
        // The posts JSON task is not part of any badge; pull a fresh snapshot so
        // the queue page shows it.
        unawaited(refresh());
        return;
      } else {
        // build 110: a media job_state event for an asset we have never seen —
        // the bubble engine enqueued the post after our last snapshot, so the
        // card was bound to its listenable before the job existed. Build the
        // job from the event itself and update that post's notifier
        // synchronously: the badge appears in the same event-loop turn instead
        // of waiting for a snapshot round-trip (which is what froze the badge
        // in the field). The event only carries badge-relevant fields; the
        // next refresh() replaces the placeholder ones (mediaId, fileName…).
        final parsed = parseAssetId(event.assetId);
        if (parsed == null) {
          _logBadgeTrace(
            postKeyValue: event.assetId,
            assetId: event.assetId,
            step: 'mapped',
            state: event.state,
            changed: false,
          );
          unawaited(refresh());
          return;
        }
        final resolvedState = event.state != DriveBackupState.none
            ? event.state
            : DriveBackupState.queued;
        final job = DriveUploadJobStatus(
          assetId: event.assetId,
          mediaId: '',
          platform: parsed.platform,
          postId: parsed.postId,
          itemIndex: parsed.itemIndex,
          role: parsed.role,
          fileName: '',
          mimeType: 'application/octet-stream',
          downloadedAt: 0,
          expectedSize: event.totalBytes,
          uploadedBytes: event.uploadedBytes,
          state: resolvedState,
          reason: event.reason,
          driveFileId: event.driveFileId,
        );
        _jobsByAssetId[event.assetId] = job;
        _markEvent(event.assetId);
        affectedPostKey = postKey(parsed.platform, parsed.postId);
        _jobsByPostKey.putIfAbsent(affectedPostKey, () => []).add(job);
        stateChanged = true;
        _logBadgeTrace(
          postKeyValue: affectedPostKey,
          assetId: event.assetId,
          step: 'mapped',
          state: resolvedState,
          changed: true,
        );
      }
    }

    if (stateChanged) {
      _syncPostNotifiers(
        affectedPostKey,
        event.assetId.isNotEmpty ? event.assetId : null,
      );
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
    _disposed = true;
    _deleteRefresh.dispose();
    _initRetry?.cancel();
    _initRetry = null;
    _resubRetry?.cancel();
    _resubRetry = null;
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
