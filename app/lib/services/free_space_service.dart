import 'dart:async';
import 'dart:math';


import '../core/dev_log.dart';
import 'download_manager.dart';
import 'drive_backup_state.dart';
import 'drive_upload_service.dart';
import 'gallery_locator_service.dart';
import 'history_db.dart';
import 'media_delete_service.dart';

/// Frozen backup record of one file, as shown when the user confirmed.
typedef FreeSpaceExpectation = ({
  String driveFileId,
  String mediaId,
  String md5,
  int size,
});

/// Where a batch belongs when it comes from the auto-free reminder.
class FreeSpaceRun {
  const FreeSpaceRun({
    required this.id,
    required this.batchNo,
    required this.expected,
  });

  final String id;
  final int batchNo;
  final Map<String, FreeSpaceExpectation> expected;
}

/// The one lock shared by manual release, the reminder and its recovery. It is
/// stored, so it also holds across engines and restarts.
class FreeSpaceLock {
  FreeSpaceLock._(this._db, this._owner, this.takenOver, this._clock) {
    _timer = Timer.periodic(
      const Duration(seconds: 20),
      (_) => unawaited(_renew()),
    );
  }

  static const leaseMs = 60 * 1000;
  static final _instance = Random.secure().nextInt(1 << 32).toRadixString(16);

  final HistoryDb _db;
  final String _owner;
  final bool takenOver;
  final int Function() _clock;
  late final Timer _timer;

  /// Read only, so a release that finds nothing to do writes nothing.
  static Future<bool> isHeld(HistoryDb db) =>
      db.freeSpaceLocked(DateTime.now().millisecondsSinceEpoch, leaseMs);

  /// Null while another release holds it.
  static Future<FreeSpaceLock?> acquire(
    HistoryDb db,
    String source, {
    int Function()? clock,
  }) async {
    final now = clock ?? () => DateTime.now().millisecondsSinceEpoch;
    final owner = Random.secure().nextInt(1 << 32).toRadixString(16);
    final got = await db.lockFreeSpace(
      owner: owner,
      source: source,
      instance: _instance,
      now: now(),
      leaseMs: leaseMs,
    );
    DevLog.write(
      'FREE',
      'lock source=$source '
          'result=${got.acquired
              ? got.takenOver
                    ? 'taken_over'
                    : 'acquired'
              : 'busy'}',
    );
    return got.acquired ? FreeSpaceLock._(db, owner, got.takenOver, now) : null;
  }

  Future<void> _renew() async {
    try {
      await _db.renewFreeSpaceLock(_owner, _clock(), leaseMs);
    } catch (_) {
      // The next beat tries again, well within the lease.
    }
  }

  Future<void> release() async {
    _timer.cancel();
    await _db.unlockFreeSpace(_owner);
  }
}

/// Machine-readable skip reasons for P3-2 free-space verification and deletion.
class FreeSpaceSkipReason {
  static const albumUnknown = 'album_unknown';
  static const groupBlocked = 'group_blocked';
  static const notAttempted = 'not_attempted';
  static const notFoundInAlbum = 'not_found_in_album';
  static const notBackedUp = 'not_backed_up';
  static const transferInProgress = 'transfer_in_progress';
  static const livePairIncomplete = 'live_pair_incomplete';
  static const cloudNotFound = 'cloud_not_found';
  static const cloudTrashed = 'cloud_trashed';
  static const sizeMismatch = 'size_mismatch';
  static const cloudError = 'cloud_error';
  static const md5Mismatch = 'md5_mismatch';
  static const md5Unavailable = 'md5_unavailable';
  static const thumbFailed = 'thumb_failed';
  static const stillPresent = 'still_present';
  static const userCancelled = 'user_cancelled';
  static const backupChanged = 'backup_changed';
  static const pendingCheck = 'pending_check';
}

enum FreeSpacePhase {
  checkingSupport,
  collectingCandidates,
  verifyingCloud,
  computingMd5,
  generatingThumbs,
  deletingBatch,
  rescanning,
  done,
}

class FreeSpaceProgress {
  const FreeSpaceProgress({
    required this.phase,
    this.processed = 0,
    this.total = 0,
    this.currentBatch = 0,
    this.totalBatches = 0,
    this.completedBatches = 0,
  });

  final FreeSpacePhase phase;
  final int processed;
  final int total;
  final int currentBatch;
  final int totalBatches;
  final int completedBatches;
}

class FreeSpaceCancelToken {
  bool _cancelled = false;
  bool get isCancelled => _cancelled;
  void cancel() {
    _cancelled = true;
  }
}

class FreeSpaceFileOutcome {
  const FreeSpaceFileOutcome({
    required this.assetId,
    required this.recordId,
    required this.fileKey,
    required this.freed,
    this.bytes = 0,
    this.skipReason,
    this.postKey,
    this.liveGroup,
  });

  final String assetId;
  final int recordId;
  final String fileKey;
  final bool freed;
  final int bytes;
  final String? skipReason;
  final String? postKey;
  final String? liveGroup;
}

class FreeSpaceSummary {
  FreeSpaceSummary(List<FreeSpaceFileOutcome> outcomes) {
    final blocked = <String>{};
    final released = <String>{};
    final groups = <String>{};
    final seen = <(String, String)>{};
    for (final outcome in outcomes) {
      final post = outcome.postKey ?? outcome.recordId.toString();
      if (!seen.add((post, outcome.fileKey))) continue;
      if (outcome.freed) {
        released.add(post);
        continue;
      }
      final reason = outcome.skipReason ?? FreeSpaceSkipReason.albumUnknown;
      if (reason == FreeSpaceSkipReason.groupBlocked) {
        blocked.add(post);
        groupBlockedCount++;
        continue;
      }
      final cancelled = reason == FreeSpaceSkipReason.userCancelled ||
          reason == FreeSpaceSkipReason.notAttempted;
      if (!cancelled) {
        if (outcome.liveGroup != null) groups.add(outcome.liveGroup!);
        if (reason != FreeSpaceSkipReason.notFoundInAlbum) {
          blocked.add(post);
          directFailureCount++;
        }
      }
      _reasonFiles.update(reason, (n) => n + 1, ifAbsent: () => 1);
      _reasonPosts.putIfAbsent(reason, () => <String>{}).add(post);
      final category = switch (reason) {
        FreeSpaceSkipReason.cloudNotFound || FreeSpaceSkipReason.cloudTrashed =>
          FreeSpaceSkipReason.notBackedUp,
        FreeSpaceSkipReason.sizeMismatch => FreeSpaceSkipReason.md5Mismatch,
        FreeSpaceSkipReason.notAttempted => FreeSpaceSkipReason.userCancelled,
        _ => reason,
      };
      fileCounts.update(category, (n) => n + 1, ifAbsent: () => 1);
      _posts.putIfAbsent(category, () => <String>{}).add(post);
    }
    blockedPostCount = blocked.length;
    releasedPostCount = released.length;
    incompleteLiveGroupCount = groups.length + (fileCounts[FreeSpaceSkipReason.livePairIncomplete] ?? 0);
  }

  final _reasonFiles = <String, int>{};
  final _reasonPosts = <String, Set<String>>{};
  final fileCounts = <String, int>{};
  final _posts = <String, Set<String>>{};
  int postsFor(String reason) => _posts[reason]?.length ?? 0;
  late final int blockedPostCount;
  late final int releasedPostCount;
  late final int incompleteLiveGroupCount;
  int directFailureCount = 0;
  int groupBlockedCount = 0;

  String get logCounts => [
    'released_posts=$releasedPostCount',
    'blocked_posts=$blockedPostCount',
    'direct_failures=$directFailureCount',
    'incomplete_groups=$incompleteLiveGroupCount',
    'group_blocked=$groupBlockedCount',
    for (final entry in _reasonFiles.entries)
      '${entry.key}_files=${entry.value} ${entry.key}_posts=${_reasonPosts[entry.key]!.length}',
  ].join(' ');
}

class FreeSpaceResult {
  const FreeSpaceResult({
    this.unsupportedPlatform = false,
    this.message,
    this.cancelled = false,
    this.userCancelled = false,
    this.totalCandidates = 0,
    this.freedCount = 0,
    this.freedBytes = 0,
    this.skippedCount = 0,
    this.totalBatches = 0,
    this.completedBatches = 0,
    this.skipReasons = const {},
    this.fileOutcomes = const [],
    this.requeuedAssetIds = const {},
  });

  final bool unsupportedPlatform;
  final String? message;
  final bool cancelled;
  final bool userCancelled;
  final int totalCandidates;
  final int freedCount;
  final int freedBytes;
  final int skippedCount;
  final int totalBatches;
  final int completedBatches;
  final Map<String, int> skipReasons;
  final List<FreeSpaceFileOutcome> fileOutcomes;
  final Set<String> requeuedAssetIds;

  FreeSpaceSummary get summary => FreeSpaceSummary(fileOutcomes);
}

/// Time threshold filter for candidate free-space scanning.
enum FreeSpaceTimeFilter {
  all(null, '全部时间'),
  days30(30, '30 天前'),
  days90(90, '90 天前'),
  days180(180, '180 天前');

  const FreeSpaceTimeFilter(this.ageDays, this.label);
  final int? ageDays;
  final String label;
}

/// Media type filter for candidate free-space scanning.
enum FreeSpaceMediaTypeFilter {
  all('全部类型'),
  imageAndLive('图片'),
  video('视频');

  const FreeSpaceMediaTypeFilter(this.label);
  final String label;
}

/// Sort order for candidate post list.
enum FreeSpaceSortOrder {
  sizeDesc('大小从大到小'),
  sizeAsc('大小从小到大'),
  timeDesc('最新保存'),
  timeAsc('最早保存');

  const FreeSpaceSortOrder(this.label);
  final String label;
}

/// Reusable filter criteria (used by P3-4 UI and reserved for v1.17 auto-free).
class FreeSpaceFilterCriteria {
  const FreeSpaceFilterCriteria({
    this.timeFilter = FreeSpaceTimeFilter.all,
    this.platform,
    this.mediaType = FreeSpaceMediaTypeFilter.all,
  });

  final FreeSpaceTimeFilter timeFilter;
  final String? platform;
  final FreeSpaceMediaTypeFilter mediaType;

  String toLogString() {
    final p = (platform == null || platform!.trim().isEmpty)
        ? 'all'
        : platform!.trim();
    return '${timeFilter.name}/$p/${mediaType.name}';
  }

  FreeSpaceFilterCriteria copyWith({
    FreeSpaceTimeFilter? timeFilter,
    String? platform,
    bool clearPlatform = false,
    FreeSpaceMediaTypeFilter? mediaType,
  }) =>
      FreeSpaceFilterCriteria(
        timeFilter: timeFilter ?? this.timeFilter,
        platform: clearPlatform ? null : (platform ?? this.platform),
        mediaType: mediaType ?? this.mediaType,
      );
}

/// A single logical media item eligible for freeing (Live Photo = 1 item).
class FreeSpaceCandidateItem {
  const FreeSpaceCandidateItem({
    required this.itemIndex,
    required this.isLive,
    required this.isVideo,
    required this.files,
    required this.totalBytes,
    required this.coverFile,
  });

  final int itemIndex;
  final bool isLive;
  final bool isVideo;
  final List<HistoryFile> files;
  final int totalBytes;
  final HistoryFile coverFile;

  bool matchesMediaType(FreeSpaceMediaTypeFilter filter) => switch (filter) {
    FreeSpaceMediaTypeFilter.all => true,
    FreeSpaceMediaTypeFilter.imageAndLive => !isVideo,
    FreeSpaceMediaTypeFilter.video => isVideo,
  };
}

/// Post-level group of eligible free-space items.
class FreeSpaceCandidatePost {
  const FreeSpaceCandidatePost({
    required this.record,
    required this.items,
    required this.totalBytes,
    required this.fileCount,
  });

  final HistoryRecord record;
  final List<FreeSpaceCandidateItem> items;
  final int totalBytes;
  final int fileCount;

  int get itemCount => items.length;
}

/// Result of [FreeSpaceService.scanCandidates].
class FreeSpaceCandidateScanResult {
  const FreeSpaceCandidateScanResult({
    required this.posts,
    required this.allPlatforms,
    required this.totalItems,
    required this.totalFiles,
    required this.totalBytes,
    required this.cumulativeFreedBytes,
    required this.elapsedMs,
  });

  final List<FreeSpaceCandidatePost> posts;
  final List<String> allPlatforms;
  final int totalItems;
  final int totalFiles;
  final int totalBytes;
  final int cumulativeFreedBytes;
  final int elapsedMs;
}

class FreeSpaceJournalRecoveryResult {
  const FreeSpaceJournalRecoveryResult({
    required this.checked,
    required this.freed,
    required this.discarded,
  });

  final int checked;
  final int freed;
  final int discarded;
}

class FreeSpaceLocalEstimate {
  const FreeSpaceLocalEstimate({
    required this.files,
    required this.fileCount,
    required this.estimatedBytes,
  });

  final List<HistoryFile> files;
  final int fileCount;
  final int estimatedBytes;
}

class _CandidateFile {
  _CandidateFile({
    required this.record,
    required this.file,
    required this.assetId,
    required this.fileKey,
    required this.driveFileId,
    required this.groupKey,
    required this.isLiveGroup,
    this.xmpDriveFileId,
  });

  final HistoryRecord record;
  final HistoryFile file;
  final String assetId;
  final String fileKey;
  final String driveFileId;
  final String groupKey;
  final bool isLiveGroup;
  final String? xmpDriveFileId;

  DriveFileMetadata? driveMeta;
  int resolvedBytes = 0;
}

/// Core P3-2 engine for safely freeing local copies of Drive-backed media.
///
/// Guarantees:
/// - Android 11+ (API 30+) only; older OS versions return `unsupportedPlatform`.
/// - Live photo `main` + `live_video` + `xmp` (if any) are handled atomically.
/// - Every candidate undergoes live Drive `files.get`, streaming local MD5, and
///   `freed_thumbs` generation before any `createDeleteRequest`.
/// - Pending delete batches are journaled in `history_db` (`free_space_journal`)
///   so process death never leaves `history_db` out of sync.
/// - Never modifies `drive_upload.db`, never sends `KIND_DELETE` / `Cancel`,
///   never sets `local_deleted_at`, and never rewrites Drive post JSON.
class FreeSpaceService {
  FreeSpaceService._();

  static final FreeSpaceService instance = FreeSpaceService._();

  static const int maxUrisPerBatch = 200;

  static const _busy = FreeSpaceResult(
    unsupportedPlatform: true,
    message: '另一项释放正在进行，请稍后再试',
  );
  bool _journalRecoveredThisLaunch = false;
  int _releasing = 0;
  Future<FreeSpaceJournalRecoveryResult>? _journalRecoveryInFlight;

  void resetJournalRecoveryForTesting() {
    _journalRecoveredThisLaunch = false;
    _journalRecoveryInFlight = null;
  }

  static String shortHash(String value) => DevLog.shortHash(value);

  /// Shared by the UI estimate, candidate scan and final release preflight.
  /// The media hashes are checked online immediately before deletion.
  static Map<String, String> recoveryBlockers(
    HistoryRecord record,
    int index,
    DriveUploadJobStatus? Function(String) jobFor,
    bool Function(String) restoring,
  ) {
    final files = record.files.where((f) => f.itemIndex == index).toList();
    final kind = DriveBackupCoordinator.restoreKind(record, index);
    final prefix = '${record.postKey}#$index';
    final issues = <String, String>{};
    final ids = <String>{};
    void check(String asset, {HistoryFile? file}) {
      final job = jobFor(asset);
      final id = job?.driveFileId?.trim() ?? '';
      if (restoring(asset) || (job != null && _isUploadActive(job.state))) {
        issues[asset] = FreeSpaceSkipReason.transferInProgress;
      } else if (job == null || job.state != DriveBackupState.done ||
          id.isEmpty || !ids.add(id) ||
          (job.fileName.trim().isEmpty && (file?.filename.trim().isEmpty ?? true))) {
        issues[asset] = FreeSpaceSkipReason.notBackedUp;
      } else if (job.needsCheck) {
        issues[asset] = FreeSpaceSkipReason.pendingCheck;
      } else if (kind == RestoreKind.live &&
          job.expectedSize <= 0 && (file?.size ?? 0) <= 0) {
        issues[asset] = FreeSpaceSkipReason.livePairIncomplete;
      }
    }

    if (kind == RestoreKind.ambiguous ||
        (kind == RestoreKind.live && files.any((f) =>
            isDeletedHistoryFile(f) || isCloudOnlyHistoryFile(f)))) {
      return {
        for (final file in files)
          DriveBackupCoordinator.assetIdForFile(record, file):
              FreeSpaceSkipReason.livePairIncomplete,
      };
    }
    for (final file in files) {
      check(DriveBackupCoordinator.assetIdForFile(record, file), file: file);
    }
    final xmp = '$prefix:xmp';
    if (jobFor(xmp) != null ||
        (kind == RestoreKind.live && files.any(DriveBackupCoordinator.expectsSidecar))) {
      check(xmp);
    }
    return issues;
  }

  /// Synchronous local-only eligibility check for UI entry points and the
  /// confirmation dialog. Enforces Live-photo group atomicity without touching
  /// the network or MediaStore.
  static FreeSpaceLocalEstimate localFreeableForRecord(
    HistoryRecord record, {
    DriveBackupCoordinator? coordinator,
    Set<int>? onlyItemIndices,
    DownloadBatch? activeDownloadBatch,
  }) {
    if (record.id == null || record.isDeleted) {
      return const FreeSpaceLocalEstimate(
        files: [],
        fileCount: 0,
        estimatedBytes: 0,
      );
    }
    final coord = coordinator ?? DriveBackupCoordinator.instance;
    final byItem = <int, List<HistoryFile>>{};
    for (final f in record.visibleFiles) {
      byItem.putIfAbsent(f.itemIndex, () => []).add(f);
    }
    final eligible = <HistoryFile>[];
    var totalBytes = 0;

    for (final entry in byItem.entries) {
      final itemIndex = entry.key;
      if (onlyItemIndices != null && !onlyItemIndices.contains(itemIndex)) {
        continue;
      }
      final groupFiles = entry.value;
      final nonCloudOnly = groupFiles
          .where((f) => f.status != FileStatus.cloudOnly)
          .toList();
      if (nonCloudOnly.isEmpty) continue;

      if (recoveryBlockers(record, itemIndex, coord.jobForAssetId,
          (id) => coord.isRestoringAsset(id) || coord.isRestoreWaitingWifi(id) ||
              coord.isRestoreWaitingNetwork(id)).isNotEmpty) {
        continue;
      }

      var groupOk = true;
      var groupBytes = 0;
      for (final f in nonCloudOnly) {
        final mediaId = f.mediaId?.trim() ?? '';
        if (f.status != FileStatus.found || mediaId.isEmpty) {
          groupOk = false;
          break;
        }
        final assetId = DriveBackupCoordinator.assetIdForFile(record, f);
        final restoring =
            coord.isRestoringAsset(assetId) ||
            coord.isRestoreWaitingWifi(assetId) ||
            coord.isRestoreWaitingNetwork(assetId);
        final downloading =
            activeDownloadBatch != null &&
            !activeDownloadBatch.isTerminal &&
            activeDownloadBatch.jobs.any(
              (j) =>
                  !j.isTerminal &&
                  j.itemIndex == f.itemIndex &&
                  j.isImage == f.isImage,
            );
        if (restoring || downloading) {
          groupOk = false;
          break;
        }
        final job = coord.jobForFile(record, f);
        final driveId = job?.driveFileId?.trim() ?? '';
        if (job == null ||
            job.state != DriveBackupState.done ||
            driveId.isEmpty) {
          groupOk = false;
          break;
        }
        final fileBytes = f.size ?? job.expectedSize;
        if (fileBytes > 0) groupBytes += fileBytes;
      }
      if (groupOk) {
        eligible.addAll(nonCloudOnly);
        totalBytes += groupBytes;
      }
    }

    return FreeSpaceLocalEstimate(
      files: List.unmodifiable(eligible),
      fileCount: eligible.length,
      estimatedBytes: totalBytes,
    );
  }

  static FreeSpaceLocalEstimate localFreeableForRecords(
    List<HistoryRecord> records, {
    DriveBackupCoordinator? coordinator,
    Map<String, DownloadBatch>? downloadBatchesByPostId,
  }) {
    final allFiles = <HistoryFile>[];
    var totalBytes = 0;
    for (final record in records) {
      final est = localFreeableForRecord(
        record,
        coordinator: coordinator,
        activeDownloadBatch: downloadBatchesByPostId?[record.postId],
      );
      allFiles.addAll(est.files);
      totalBytes += est.estimatedBytes;
    }
    return FreeSpaceLocalEstimate(
      files: List.unmodifiable(allFiles),
      fileCount: allFiles.length,
      estimatedBytes: totalBytes,
    );
  }

  /// Recovers any pending entries in `free_space_journal` left behind if the
  /// app was killed mid-delete. When [onlyOnce] is true, runs at most once per
  /// app launch once album presence can be verified.
  Future<FreeSpaceJournalRecoveryResult> recoverJournal({
    HistoryDb? db,
    Future<bool> Function(String mediaId)? isMediaPresent,
    bool? canVerifyPresence,
    bool onlyOnce = false,
  }) async {
    // The entries of a release under way are not left-overs.
    if (_releasing > 0) {
      return const FreeSpaceJournalRecoveryResult(
        checked: 0,
        freed: 0,
        discarded: 0,
      );
    }
    if (onlyOnce) {
      if (_journalRecoveredThisLaunch) {
        return const FreeSpaceJournalRecoveryResult(
          checked: 0,
          freed: 0,
          discarded: 0,
        );
      }
      final inflight = _journalRecoveryInFlight;
      if (inflight != null) return inflight;
    }

    final future = _runRecoverJournal(
      db: db,
      isMediaPresent: isMediaPresent,
      canVerifyPresence: canVerifyPresence,
      markDoneOnSuccess: onlyOnce,
    );
    if (onlyOnce) {
      _journalRecoveryInFlight = future;
    }
    try {
      return await future;
    } finally {
      if (onlyOnce && identical(_journalRecoveryInFlight, future)) {
        _journalRecoveryInFlight = null;
      }
    }
  }

  Future<FreeSpaceJournalRecoveryResult> _runRecoverJournal({
    HistoryDb? db,
    Future<bool> Function(String mediaId)? isMediaPresent,
    bool? canVerifyPresence,
    required bool markDoneOnSuccess,
  }) async {
    final historyDb = db ?? await HistoryDb.instance();
    final entries = await historyDb.listFreeSpaceJournalEntries();
    if (entries.isEmpty) {
      if (markDoneOnSuccess) {
        _journalRecoveredThisLaunch = true;
      }
      DevLog.write('FREE', 'journal_recover checked=0 freed=0 discarded=0');
      return const FreeSpaceJournalRecoveryResult(
        checked: 0,
        freed: 0,
        discarded: 0,
      );
    }

    final locator = GalleryLocatorService.instance;
    final canCheck = canVerifyPresence ?? locator.canVerifyPresence;
    if (!canCheck) {
      return FreeSpaceJournalRecoveryResult(
        checked: entries.length,
        freed: 0,
        discarded: 0,
      );
    }


    var freed = 0;
    var discarded = 0;
    final byRecord = <int, Map<String, String>>{};
    final freedAtByRecord = <int, int>{};
    final toDeleteAssetIds = <String>[];
    final outcomes = <String, String>{};

    for (final entry in entries) {
      final ReleasePresence presence;
      try {
        presence = isMediaPresent == null
            ? await locator.probeReleasePresence(entry.mediaId)
            : await isMediaPresent(entry.mediaId)
                ? ReleasePresence.present : ReleasePresence.absent;
      } catch (_) {
        continue;
      }
      if (presence == ReleasePresence.unknown) continue;
      toDeleteAssetIds.add(entry.assetId);
      if (entry.runId != null) {
        outcomes[entry.assetId] = presence == ReleasePresence.absent
            ? 'freed'
            : 'still_present';
      }
      if (presence == ReleasePresence.absent) {
        byRecord.putIfAbsent(entry.recordId, () => {})[entry.fileKey] =
            entry.driveFileId;
        final prevTs = freedAtByRecord[entry.recordId] ?? 0;
        if (entry.freedAt > prevTs) {
          freedAtByRecord[entry.recordId] = entry.freedAt;
        }
        freed++;
      } else {
        discarded++;
      }
    }

    for (final e in byRecord.entries) {
      await historyDb.markFilesFreed(
        e.key,
        driveFileIdsByFileKey: e.value,
        freedAtMs: freedAtByRecord[e.key],
      );
    }
    await historyDb.deleteFreeSpaceJournalEntries(
      toDeleteAssetIds,
      runOutcomes: outcomes,
    );
    await historyDb.closeStaleAutoFreeRuns(
      DateTime.now().millisecondsSinceEpoch,
    );
    if (markDoneOnSuccess && toDeleteAssetIds.length == entries.length) {
      _journalRecoveredThisLaunch = true;
    }

    DevLog.write(
      'FREE',
      'journal_recover checked=${entries.length} freed=$freed discarded=$discarded',
    );
    return FreeSpaceJournalRecoveryResult(
      checked: entries.length,
      freed: freed,
      discarded: discarded,
    );
  }

  /// Frees local album copies for eligible backed-up files in [records].
  Future<FreeSpaceResult> freeSpaceForRecords(
    List<HistoryRecord> records, {
    Set<int>? onlyItemIndices,
    Map<int, Set<int>>? onlyItemIndicesByRecordId,
    FreeSpaceCancelToken? cancelToken,
    void Function(FreeSpaceProgress progress)? onProgress,
    // Test / dependency-injection seams:
    HistoryDb? db,
    Future<bool> Function()? supportsBatchDelete,
    Future<List<DriveUploadJobStatus>> Function()? loadDriveSnapshot,
    Future<bool> Function(String mediaId)? isMediaPresent,
    Future<ReleasePresence> Function(String mediaId)? probeReleasePresence,
    Future<void> Function()? forceRescanAlbum,
    bool Function(String assetId)? isRestoringAsset,
    Future<bool> Function(
      String platform,
      String postId,
      int itemIndex,
      bool isImage,
    )? hasActiveDownload,
    Future<List<DriveFileMetadata>> Function(List<String> fileIds)?
        verifyDriveFiles,
    Future<MediaMd5Result> Function(String mediaId)? computeMediaMd5,
    Future<FreedThumbGenBatchResult> Function(List<Map<String, String>> items)?
        generateFreedThumbs,
    Future<MediaDeleteOutcome> Function(List<MediaRef> media)? deleteMedia,
    Future<Map<String, String>> Function(List<String> assetIds)?
        handleCloudMissing,
    Future<void> Function()? refreshDriveBackupState,
    int? nowMs,
    // A batch of the auto-free reminder, whose caller holds the lock.
    FreeSpaceRun? autoRun,
  }) async {
    final outcomes = <FreeSpaceFileOutcome>[];
    final run = autoRun == null
        ? Random.secure().nextInt(1 << 32).toRadixString(16)
        : shortHash(autoRun.id);
    FreeSpaceResult? result;
    if (autoRun == null &&
        await FreeSpaceLock.isHeld(db ?? await HistoryDb.instance())) {
      return _busy;
    }
    _releasing++;
    try {
      result = await _executeRelease(
        records,
        outcomes,
        run,
        onlyItemIndices: onlyItemIndices,
        onlyItemIndicesByRecordId: onlyItemIndicesByRecordId,
        cancelToken: cancelToken,
        onProgress: onProgress,
        db: db,
        supportsBatchDelete: supportsBatchDelete,
        loadDriveSnapshot: loadDriveSnapshot,
        isMediaPresent: isMediaPresent,
        probeReleasePresence: probeReleasePresence,
        forceRescanAlbum: forceRescanAlbum,
        isRestoringAsset: isRestoringAsset,
        hasActiveDownload: hasActiveDownload,
        verifyDriveFiles: verifyDriveFiles,
        computeMediaMd5: computeMediaMd5,
        generateFreedThumbs: generateFreedThumbs,
        deleteMedia: deleteMedia,
        handleCloudMissing: handleCloudMissing,
        refreshDriveBackupState: refreshDriveBackupState,
        nowMs: nowMs,
        autoRun: autoRun,
      );
      return result;
    } finally {
      _releasing--;
      final state = result == null
          ? 'error'
          : result.unsupportedPlatform
          ? 'unsupported'
          : result.cancelled || result.userCancelled
          ? 'cancelled'
          : result.totalCandidates == 0
          ? 'empty'
          : 'done';
      _logResult(state, outcomes);
    }
  }

  void _logResult(String state, List<FreeSpaceFileOutcome> outcomes) {
    final summary = FreeSpaceSummary(outcomes);
    DevLog.write('FREE', 'result state=$state '
        'released_files=${outcomes.where((o) => o.freed).length} '
        'cancelled=${outcomes.where((o) => o.skipReason == FreeSpaceSkipReason.userCancelled).length} '
        'not_attempted=${outcomes.where((o) => o.skipReason == FreeSpaceSkipReason.notAttempted).length} '
        '${summary.logCounts}');
  }

  Future<FreeSpaceResult> _executeRelease(
    List<HistoryRecord> records,
    List<FreeSpaceFileOutcome> outcomes,
    String run, {
    Set<int>? onlyItemIndices,
    Map<int, Set<int>>? onlyItemIndicesByRecordId,
    FreeSpaceCancelToken? cancelToken,
    void Function(FreeSpaceProgress progress)? onProgress,
    // Test / dependency-injection seams:
    HistoryDb? db,
    Future<bool> Function()? supportsBatchDelete,
    Future<List<DriveUploadJobStatus>> Function()? loadDriveSnapshot,
    Future<bool> Function(String mediaId)? isMediaPresent,
    Future<ReleasePresence> Function(String mediaId)? probeReleasePresence,
    Future<void> Function()? forceRescanAlbum,
    bool Function(String assetId)? isRestoringAsset,
    Future<bool> Function(
      String platform,
      String postId,
      int itemIndex,
      bool isImage,
    )? hasActiveDownload,
    Future<List<DriveFileMetadata>> Function(List<String> fileIds)?
        verifyDriveFiles,
    Future<MediaMd5Result> Function(String mediaId)? computeMediaMd5,
    Future<FreedThumbGenBatchResult> Function(List<Map<String, String>> items)?
        generateFreedThumbs,
    Future<MediaDeleteOutcome> Function(List<MediaRef> media)? deleteMedia,
    Future<Map<String, String>> Function(List<String> assetIds)?
        handleCloudMissing,
    Future<void> Function()? refreshDriveBackupState,
    int? nowMs,
    FreeSpaceRun? autoRun,
  }) async {
    onProgress?.call(const FreeSpaceProgress(phase: FreeSpacePhase.checkingSupport));
    final deleteSvc = MediaDeleteService.instance;
    final supported =
        await (supportsBatchDelete ?? deleteSvc.supportsBatchDelete)();
    if (!supported) {
      return const FreeSpaceResult(
        unsupportedPlatform: true,
        message: '系统版本不支持',
      );
    }

    final historyDb = db ?? await HistoryDb.instance();
    final locator = GalleryLocatorService.instance;
    Future<ReleasePresence> probe(String id, {bool afterDelete = false}) async {
      try {
        if (probeReleasePresence != null) return await probeReleasePresence(id);
        if (isMediaPresent != null) {
          if (await isMediaPresent(id)) return ReleasePresence.present;
          // Legacy delete-confirmation seam. A boolean precheck cannot prove absence.
          return afterDelete ? ReleasePresence.absent : ReleasePresence.unknown;
        }
        return await locator.probeReleasePresence(id);
      } catch (_) {
        return ReleasePresence.unknown;
      }
    }
    final rescanFn = forceRescanAlbum ??
        () => locator
            .scanAlbum(force: true)
            .timeout(const Duration(seconds: 10), onTimeout: () {});
    final restoringFn = isRestoringAsset ??
        (assetId) {
          final coord = DriveBackupCoordinator.instance;
          return coord.isRestoringAsset(assetId) ||
              coord.isRestoreWaitingWifi(assetId) ||
              coord.isRestoreWaitingNetwork(assetId);
        };
    final activeDlFn = hasActiveDownload ??
        (platform, postId, itemIndex, isImage) async {
          final batches = await DownloadManager.instance.liveBatches();
          for (final b in batches) {
            if (b.isTerminal || b.platform != platform || b.postId != postId) {
              continue;
            }
            for (final j in b.jobs) {
              if (!j.isTerminal &&
                  j.itemIndex == itemIndex &&
                  j.isImage == isImage) {
                return true;
              }
            }
          }
          return false;
        };
    final verifyDriveFn = verifyDriveFiles ?? DriveUploadService.verifyDriveFiles;
    final md5Fn = computeMediaMd5 ?? DriveUploadService.computeMediaMd5;
    final thumbFn =
        generateFreedThumbs ?? DriveUploadService.generateFreedThumbs;
    final deleteFn = deleteMedia ?? deleteSvc.deleteMedia;

    onProgress?.call(
      const FreeSpaceProgress(phase: FreeSpacePhase.collectingCandidates),
    );
    final jobs = await (loadDriveSnapshot ?? DriveUploadService.snapshot)();
    final mediaJobsByAssetId = <String, DriveUploadJobStatus>{
      for (final j in jobs)
        if (!j.isPostJson) j.assetId: j,
    };

    int skippedFiles() => outcomes.where((o) => !o.freed && !o.fileKey.endsWith('_xmp')).length;
    final liveGroups = <String>{};
    var stage = 'precheck';
    final skipCounts = <String, int>{};
    void addSkip(
      HistoryRecord record,
      HistoryFile file,
      String assetId,
      String reason, {
      String? role,
    }) {
      skipCounts[reason] = (skipCounts[reason] ?? 0) + 1;
      outcomes.add(
        FreeSpaceFileOutcome(
          assetId: assetId,
          postKey: record.postKey,
          liveGroup: liveGroups.lookup('${record.postKey}#${file.itemIndex}'),
          recordId: record.id ?? 0,
          fileKey: role == 'xmp' ? '${file.itemIndex}_xmp' : '${file.itemIndex}_${file.isImage}',
          freed: false,
          skipReason: reason,
        ),
      );
      final sourceRole = role ?? DriveBackupCoordinator.roleForFile(file, record);
      final group = shortHash('${record.postKey}#${file.itemIndex}');
      DevLog.write('FREE', 'verify_skip run=$run post=${shortHash(record.postKey)} '
          'group=$group asset=${shortHash(assetId)} role=$sourceRole stage=$stage reason=$reason');
    }

    // 1. Collect eligible candidates (with Live-photo group atomicity).
    final candidates = <_CandidateFile>[];
    final seen = <(String, int)>{};

    for (final record in records) {
      if (record.id == null || record.isDeleted) continue;
      final byItem = <int, List<HistoryFile>>{};
      for (final f in record.files) {
        byItem.putIfAbsent(f.itemIndex, () => []).add(f);
      }
      final allowedItems =
          onlyItemIndicesByRecordId?[record.id!] ?? onlyItemIndices;
      for (final entry in byItem.entries) {
        final itemIndex = entry.key;
        if (allowedItems != null && !allowedItems.contains(itemIndex)) {
          continue;
        }
        final groupFiles = entry.value;
        final isLiveGroup =
            groupFiles.length > 1 || groupFiles.any((f) => f.pairId != null);
        if (!seen.add((record.postKey, itemIndex))) continue;
        final groupKey = '${record.postKey}#$itemIndex';
        if (isLiveGroup) liveGroups.add(groupKey);

        final blockers = recoveryBlockers(
          record, itemIndex, (id) => mediaJobsByAssetId[id], restoringFn,
        );
        final xmpAssetId = '$groupKey:xmp';
        final xmpIssue = blockers[xmpAssetId];
        final xmpDriveId = mediaJobsByAssetId[xmpAssetId]?.driveFileId?.trim();

        final groupReasons = <String, String>{};
        final groupCandidates = <_CandidateFile>[];

        for (final f in groupFiles) {
          final fileKey = '${f.itemIndex}_${f.isImage}';
          final assetId = DriveBackupCoordinator.assetIdForFile(record, f);
          final mediaId = f.mediaId?.trim() ?? '';
          if (isDeletedHistoryFile(f) || isCloudOnlyHistoryFile(f)) continue;
          if (f.status != FileStatus.found || mediaId.isEmpty) {
            groupReasons[fileKey] = f.status == FileStatus.notFound
                ? FreeSpaceSkipReason.notFoundInAlbum
                : FreeSpaceSkipReason.albumUnknown;
            continue;
          }
          final presence = await probe(mediaId);
          if (presence == ReleasePresence.absent) {
            await historyDb.markReleaseAbsent(record, f);
            groupReasons[fileKey] = FreeSpaceSkipReason.notFoundInAlbum;
            continue;
          }
          if (presence == ReleasePresence.unknown) {
            groupReasons[fileKey] = FreeSpaceSkipReason.albumUnknown;
            continue;
          }
          final job = mediaJobsByAssetId[assetId];
          final downloading = await activeDlFn(
            record.platform,
            record.postId,
            f.itemIndex,
            f.isImage,
          );
          if (downloading) {
            groupReasons[fileKey] = FreeSpaceSkipReason.transferInProgress;
            continue;
          }
          final driveId = job?.driveFileId?.trim() ?? '';
          if (blockers.containsKey(assetId)) {
            groupReasons[fileKey] = blockers[assetId]!;
            continue;
          }
          groupCandidates.add(
            _CandidateFile(
              record: record,
              file: f,
              assetId: assetId,
              fileKey: fileKey,
              driveFileId: driveId,
              groupKey: groupKey,
              isLiveGroup: isLiveGroup,
              xmpDriveFileId: xmpDriveId,
            ),
          );
        }

        if (groupReasons.isEmpty && xmpIssue == null) {
          candidates.addAll(groupCandidates);
          continue;
        }
        if (xmpIssue != null && (groupCandidates.isNotEmpty || groupReasons.isNotEmpty)) {
          addSkip(record, groupFiles.first, xmpAssetId, xmpIssue, role: 'xmp');
        }
        for (final f in groupFiles) {
          if (isCloudOnlyHistoryFile(f) || isDeletedHistoryFile(f)) continue;
          final reason = groupReasons['${f.itemIndex}_${f.isImage}'];
          addSkip(record, f, DriveBackupCoordinator.assetIdForFile(record, f),
              reason ?? FreeSpaceSkipReason.groupBlocked);
        }
      }
    }

    void markRemaining() {
      final done = {for (final o in outcomes) (o.recordId, o.fileKey)};
      for (final c in candidates) {
        if (!done.contains((c.record.id, c.fileKey))) {
          addSkip(c.record, c.file, c.assetId, FreeSpaceSkipReason.notAttempted);
        }
      }
    }

    final requeuedAssetIds = <String>{};
    final totalInitialCandidates = skippedFiles() + candidates.length;
    FreeSpaceResult finishVerification({bool cancelled = false}) {
      if (cancelled) markRemaining();
      return FreeSpaceResult(
        cancelled: cancelled,
        totalCandidates: totalInitialCandidates,
        skippedCount: skippedFiles(),
        skipReasons: skipCounts,
        requeuedAssetIds: requeuedAssetIds,
        fileOutcomes: outcomes,
      );
    }

    DevLog.write('FREE', 'verify_start count=${candidates.length}');

    if (candidates.isEmpty) {
      DevLog.write(
        'FREE',
        'verify_done candidates=0 passed=0 skipped=${outcomes.length}',
      );
      return finishVerification(cancelled: cancelToken?.isCancelled == true);
    }

    if (cancelToken?.isCancelled == true) {
      return finishVerification(cancelled: true);
    }

    stage = 'verify';
    // 2. Drive metadata check (chunks of 16, 4-way concurrent natively).
    onProgress?.call(
      FreeSpaceProgress(
        phase: FreeSpacePhase.verifyingCloud,
        processed: 0,
        total: candidates.length,
      ),
    );
    final uniqueDriveIds = <String>{
      for (final c in candidates) c.driveFileId,
      for (final c in candidates)
        if (c.xmpDriveFileId != null) c.xmpDriveFileId!,
    }.toList();
    final metaByDriveId = <String, DriveFileMetadata>{};
    const chunkSize = 16;
    for (var offset = 0; offset < uniqueDriveIds.length; offset += chunkSize) {
      if (cancelToken?.isCancelled == true) {
        return finishVerification(cancelled: true);
      }
      final end = (offset + chunkSize).clamp(0, uniqueDriveIds.length);
      final chunk = uniqueDriveIds.sublist(offset, end);
      List<DriveFileMetadata> results;
      try {
        results = await verifyDriveFn(chunk);
      } catch (_) {
        results = const [];
      }
      for (final m in results) {
        metaByDriveId[m.fileId] = m;
      }
      onProgress?.call(
        FreeSpaceProgress(
          phase: FreeSpacePhase.verifyingCloud,
          processed: end.clamp(0, candidates.length),
          total: candidates.length,
        ),
      );
    }

    // 3. Local streaming MD5 check + size check.
    onProgress?.call(
      FreeSpaceProgress(
        phase: FreeSpacePhase.computingMd5,
        processed: 0,
        total: candidates.length,
      ),
    );
    final failedCandidates = <_CandidateFile, String>{};
    final cloudMissingAssets = <String>{};
    final xmpFailures = <String>{};

    for (var i = 0; i < candidates.length; i++) {
      if (cancelToken?.isCancelled == true) {
        return finishVerification(cancelled: true);
      }
      final c = candidates[i];
      final meta = metaByDriveId[c.driveFileId];
      if (meta == null) {
        failedCandidates[c] = FreeSpaceSkipReason.cloudError;
        continue;
      }
      if (!meta.ok || meta.trashed) {
        final reason = switch (meta.status) {
          'cloud_not_found' => FreeSpaceSkipReason.cloudNotFound,
          'cloud_trashed' => FreeSpaceSkipReason.cloudTrashed,
          _ => FreeSpaceSkipReason.cloudError,
        };
        failedCandidates[c] = reason;
        if (reason == FreeSpaceSkipReason.cloudNotFound ||
            reason == FreeSpaceSkipReason.cloudTrashed) {
          cloudMissingAssets.add(c.assetId);
        }
        continue;
      }
      if (c.xmpDriveFileId != null) {
        final xmpMeta = metaByDriveId[c.xmpDriveFileId!];
        final xmpJob = mediaJobsByAssetId['${c.groupKey}:xmp'];
        final expectedMd5 = xmpJob?.md5?.trim().toLowerCase();
        if (xmpMeta == null || !xmpMeta.ok || xmpMeta.trashed ||
            (xmpMeta.size ?? 0) <= 0 || (xmpMeta.md5Checksum?.isEmpty ?? true) ||
            xmpMeta.size != xmpJob?.expectedSize ||
            (expectedMd5 != null && expectedMd5.isNotEmpty &&
                expectedMd5 != xmpMeta.md5Checksum?.trim().toLowerCase())) {
          final reason = xmpMeta?.status == 'cloud_not_found'
              ? FreeSpaceSkipReason.cloudNotFound
              : xmpMeta?.status == 'cloud_trashed'
                  ? FreeSpaceSkipReason.cloudTrashed
                  : FreeSpaceSkipReason.cloudError;
          if (xmpFailures.add(c.groupKey)) {
            addSkip(c.record, c.file, '${c.groupKey}:xmp', reason, role: 'xmp');
          }
          failedCandidates[c] = FreeSpaceSkipReason.groupBlocked;
          if (reason == FreeSpaceSkipReason.cloudNotFound ||
              reason == FreeSpaceSkipReason.cloudTrashed) {
            cloudMissingAssets.add('${c.groupKey}:xmp');
          }
          continue;
        }
      }
      c.driveMeta = meta;

      final cloudMd5 = meta.md5Checksum?.trim().toLowerCase() ?? '';
      if (cloudMd5.isEmpty) {
        failedCandidates[c] = FreeSpaceSkipReason.md5Unavailable;
        continue;
      }

      MediaMd5Result md5Res;
      try {
        md5Res = await md5Fn(c.file.mediaId!);
      } catch (_) {
        md5Res = const MediaMd5Result(ok: false, reason: 'native_error');
      }
      if (!md5Res.ok || (md5Res.md5?.trim().isEmpty ?? true)) {
        failedCandidates[c] = FreeSpaceSkipReason.md5Unavailable;
        continue;
      }
      if (c.isLiveGroup && c.file.isImage && c.xmpDriveFileId == null &&
          md5Res.sidecarRequired != false) {
        failedCandidates[c] = FreeSpaceSkipReason.livePairIncomplete;
        continue;
      }
      final localSize = md5Res.size ?? c.file.size ?? 0;
      c.resolvedBytes = localSize > 0 ? localSize : (meta.size ?? 0);
      // The backup was made before the app added source information.
      final same =
          meta.size != null &&
          localSize > meta.size! &&
          await DriveUploadService.sameAsBackup(
            c.file.mediaId!,
            md5: cloudMd5,
            size: meta.size,
          );
      if (!same &&
          meta.size != null &&
          localSize > 0 &&
          meta.size != localSize) {
        failedCandidates[c] = autoRun == null
            ? FreeSpaceSkipReason.sizeMismatch
            : localSize < meta.size!
            ? 'local_smaller'
            : 'local_larger';
        continue;
      }
      if (!same && md5Res.md5!.trim().toLowerCase() != cloudMd5) {
        failedCandidates[c] = autoRun == null
            ? FreeSpaceSkipReason.md5Mismatch
            : 'local_md5';
        continue;
      }
      if (autoRun != null) {
        final expected = autoRun.expected[c.assetId];
        if (expected == null ||
            expected.driveFileId != c.driveFileId ||
            expected.mediaId != c.file.mediaId ||
            meta.size == null ||
            localSize <= 0) {
          failedCandidates[c] = FreeSpaceSkipReason.backupChanged;
          continue;
        }
        if (expected.size != (same ? meta.size : localSize)) {
          failedCandidates[c] = 'record_size';
          continue;
        }
        if (expected.md5 != cloudMd5) {
          failedCandidates[c] = 'record_md5';
          continue;
        }
      }

      onProgress?.call(
        FreeSpaceProgress(
          phase: FreeSpacePhase.computingMd5,
          processed: i + 1,
          total: candidates.length,
        ),
      );
    }

    // Immediately hand off cloud_trashed / cloud_not_found assets to the
    // Drive backup coordinator so badges update and auto-backup re-queues
    // them without waiting for the next reconcile pass. A release by the
    // reminder only reports: it never starts an upload.
    if (autoRun == null && cloudMissingAssets.isNotEmpty) {
      final handoffFn =
          handleCloudMissing ?? DriveUploadService.handleCloudMissing;
      Map<String, String> handoffActions;
      try {
        handoffActions = await handoffFn(cloudMissingAssets.toList());
      } catch (_) {
        handoffActions = const <String, String>{};
      }
      for (final entry in handoffActions.entries) {
        if (entry.value == 'requeued' && cloudMissingAssets.contains(entry.key)) {
          requeuedAssetIds.add(entry.key);
        }
        DevLog.write(
          'FREE',
          'cloud_missing_handoff asset=${shortHash(entry.key)} action=${entry.value}',
        );
      }
      if (handoffActions.isNotEmpty) {
        try {
          await (refreshDriveBackupState ??
              DriveBackupCoordinator.instance.refresh)();
        } catch (_) {}
      }
    }

    // Apply Live-group atomicity for Drive/MD5 failures.
    final groupsFailed = <String>{
      for (final c in failedCandidates.keys) c.groupKey,
    };
    final thumbCandidates = <_CandidateFile>[];
    for (final c in candidates) {
      final directReason = failedCandidates[c];
      if (directReason != null) {
        addSkip(c.record, c.file, c.assetId, directReason);
        continue;
      }
      if (c.isLiveGroup && groupsFailed.contains(c.groupKey)) {
        addSkip(
          c.record,
          c.file,
          c.assetId,
          FreeSpaceSkipReason.groupBlocked,
        );
        continue;
      }
      thumbCandidates.add(c);
    }

    if (thumbCandidates.isEmpty) {
      DevLog.write(
        'FREE',
        'verify_done candidates=${candidates.length} passed=0 skipped=${candidates.length}',
      );
      return finishVerification(cancelled: cancelToken?.isCancelled == true);
    }

    if (cancelToken?.isCancelled == true) {
      return finishVerification(cancelled: true);
    }

    // 4. Generate freed_thumbs (per visual item: main image or video).
    onProgress?.call(
      FreeSpaceProgress(
        phase: FreeSpacePhase.generatingThumbs,
        processed: 0,
        total: thumbCandidates.length,
      ),
    );
    final thumbByGroup = <String, _CandidateFile>{};
    for (final c in thumbCandidates) {
      final prev = thumbByGroup[c.groupKey];
      if (prev == null || (!prev.file.isImage && c.file.isImage)) {
        thumbByGroup[c.groupKey] = c;
      }
    }
    final thumbRequestItems = <Map<String, String>>[
      for (final c in thumbByGroup.values)
        {
          'assetId': c.assetId,
          'mediaId': c.file.mediaId!,
          'mimeType':
              c.file.mimeType ?? DriveBackupCoordinator.mimeTypeForFile(c.file),
        },
    ];
    FreedThumbGenBatchResult thumbResult;
    try {
      thumbResult = await thumbFn(thumbRequestItems);
    } catch (_) {
      thumbResult = FreedThumbGenBatchResult(
        total: thumbRequestItems.length,
        ok: 0,
        failed: thumbRequestItems.length,
        ms: 0,
        results: [
          for (final item in thumbRequestItems)
            FreedThumbGenItemResult(
              assetId: item['assetId'] ?? '',
              mediaId: item['mediaId'] ?? '',
              ok: false,
              reason: 'native_error',
            ),
        ],
      );
    }
    final thumbOkByAssetId = <String, bool>{
      for (final r in thumbResult.results) r.assetId: r.ok,
    };

    stage = 'thumbnail';
    final verifiedGroups = <List<_CandidateFile>>[];
    final verifiedCount = <int>[0];
    for (final groupKey in thumbByGroup.keys) {
      final rep = thumbByGroup[groupKey]!;
      final ok = thumbOkByAssetId[rep.assetId] ?? false;
      final members = thumbCandidates
          .where((c) => c.groupKey == groupKey)
          .toList();
      if (!ok) {
        for (final m in members) {
          addSkip(m.record, m.file, m.assetId, m == rep
              ? FreeSpaceSkipReason.thumbFailed : FreeSpaceSkipReason.groupBlocked);
        }
      } else {
        verifiedGroups.add(members);
        verifiedCount[0] += members.length;
      }
    }

    DevLog.write(
      'FREE',
      'verify_done candidates=${candidates.length} passed=${verifiedCount[0]} '
          'skipped=${candidates.length - verifiedCount[0]}',
    );

    if (verifiedGroups.isEmpty) {
      return finishVerification(cancelled: cancelToken?.isCancelled == true);
    }

    if (cancelToken?.isCancelled == true) {
      return finishVerification(cancelled: true);
    }

    stage = 'delete';
    // 5. Pack verified groups into <= 200 URI batches (never splitting a group).
    final batches = <List<_CandidateFile>>[];
    var currentBatch = <_CandidateFile>[];
    for (final group in verifiedGroups) {
      if (currentBatch.isNotEmpty &&
          currentBatch.length + group.length > maxUrisPerBatch) {
        batches.add(currentBatch);
        currentBatch = <_CandidateFile>[];
      }
      currentBatch.addAll(group);
    }
    if (currentBatch.isNotEmpty) {
      batches.add(currentBatch);
    }

    final totalBatches = batches.length;
    var completedBatches = 0;
    var freedCount = 0;
    var freedBytes = 0;
    var userCancelled = false;
    var cancelled = false;
    final freedAtTimestamp = nowMs ?? DateTime.now().millisecondsSinceEpoch;

    // From here on files can go. A batch of the reminder runs under the lock
    // its caller holds.
    FreeSpaceLock? lock;
    if (autoRun == null) {
      lock = await FreeSpaceLock.acquire(historyDb, 'manual');
      if (lock == null) return _busy;
    }
    try {
      if (lock?.takenOver ?? false) {
        await _runRecoverJournal(
          db: historyDb,
          isMediaPresent: isMediaPresent,
          markDoneOnSuccess: false,
        );
        if ((await historyDb.listFreeSpaceJournalEntries()).isNotEmpty) {
          return const FreeSpaceResult(
            unsupportedPlatform: true,
            message: '上次释放还有文件待核对，请稍后再试',
          );
        }
      }
      for (var bIdx = 0; bIdx < batches.length; bIdx++) {
        if (cancelToken?.isCancelled == true) {
          cancelled = true;
          break;
        }
        final batch = batches[bIdx];
        final batchNum = bIdx + 1;

        onProgress?.call(
          FreeSpaceProgress(
            phase: FreeSpacePhase.deletingBatch,
            currentBatch: batchNum,
            totalBatches: totalBatches,
            completedBatches: completedBatches,
          ),
        );

        // Album metadata is no longer available once the OS removes the file.
        for (final c in batch) {
          if (c.file.isImage || c.isLiveGroup) continue;
          try {
            final asset = await GalleryLocatorService.instance
                .getAssetByIdAsync(c.file.mediaId);
            if (asset != null && asset.id == c.file.mediaId) {
              await historyDb.saveVideoDuration(
                c.record,
                c.file,
                asset.videoDuration.inMilliseconds,
              );
            }
          } catch (_) {
            // A missing duration can be recovered later from Drive metadata.
          }
        }
        if (cancelToken?.isCancelled == true) {
          cancelled = true;
          break;
        }
        // Write journal entries BEFORE initiating OS delete confirmation.
        final journalEntries = <FreeSpaceJournalEntry>[
          for (final c in batch)
            FreeSpaceJournalEntry(
              assetId: c.assetId,
              mediaId: c.file.mediaId!,
              driveFileId: c.driveFileId,
              platform: c.record.platform,
              postId: c.record.postId,
              recordId: c.record.id!,
              fileKey: c.fileKey,
              freedAt: freedAtTimestamp,
              runId: autoRun?.id,
              groupKey: autoRun == null ? null : c.groupKey,
              source: autoRun == null ? null : 'auto',
              batchNo: autoRun?.batchNo,
            ),
        ];
        await historyDb.insertFreeSpaceJournalEntries(journalEntries);

        DevLog.write(
          'FREE',
          'delete_request run=$run batch=${autoRun?.batchNo ?? batchNum}${autoRun == null ? '/$totalBatches' : ''} uris=${batch.length}',
        );

        final refs = <MediaRef>[
          for (final c in batch)
            MediaRef(mediaId: c.file.mediaId!, isImage: c.file.isImage),
        ];
        MediaDeleteOutcome deleteOutcome;
        try {
          deleteOutcome = await deleteFn(refs);
        } catch (_) {
          deleteOutcome = MediaDeleteOutcome(
            approved: false,
            requested: refs.length,
          );
        }

        if (!deleteOutcome.approved) {
          await historyDb.deleteFreeSpaceJournalEntries(
            batch.map((c) => c.assetId),
            runOutcomes: {
              if (autoRun != null)
                for (final c in batch) c.assetId: 'user_cancelled',
            },
          );
          for (final c in batch) {
            addSkip(
              c.record,
              c.file,
              c.assetId,
              FreeSpaceSkipReason.userCancelled,
            );
          }
          DevLog.write(
            'FREE',
            'delete_result batch=$batchNum/$totalBatches approved=false freed=0 still_present=0',
          );
          userCancelled = true;
          break;
        }

        completedBatches++;
        onProgress?.call(
          FreeSpaceProgress(
            phase: FreeSpacePhase.rescanning,
            currentBatch: batchNum,
            totalBatches: totalBatches,
            completedBatches: completedBatches,
          ),
        );

        try {
          await rescanFn();
        } catch (_) {}

        final freedByRecord = <int, Map<String, String>>{};
        var batchFreed = 0;
        var batchStillPresent = 0;
        final confirmed = <String>[];

        for (final c in batch) {
          final presence = await probe(c.file.mediaId!, afterDelete: true);
          if (presence == ReleasePresence.unknown) {
            addSkip(
              c.record,
              c.file,
              c.assetId,
              FreeSpaceSkipReason.albumUnknown,
            );
            continue;
          }
          confirmed.add(c.assetId);
          if (presence == ReleasePresence.absent) {
            freedByRecord.putIfAbsent(c.record.id!, () => {})[c.fileKey] =
                c.driveFileId;
            batchFreed++;
            freedCount++;
            freedBytes += c.resolvedBytes;
            outcomes.add(
              FreeSpaceFileOutcome(
                assetId: c.assetId,
                postKey: c.record.postKey,
                recordId: c.record.id!,
                fileKey: c.fileKey,
                freed: true,
                bytes: c.resolvedBytes,
              ),
            );
          } else {
            batchStillPresent++;
            addSkip(
              c.record,
              c.file,
              c.assetId,
              FreeSpaceSkipReason.stillPresent,
            );
          }
        }

        // Update history_db first, then remove journal entries.
        for (final entry in freedByRecord.entries) {
          await historyDb.markFilesFreed(
            entry.key,
            driveFileIdsByFileKey: entry.value,
            freedAtMs: freedAtTimestamp,
          );
        }
        await historyDb.deleteFreeSpaceJournalEntries(
          confirmed,
          runOutcomes: {
            if (autoRun != null)
              for (final c in batch)
                c.assetId:
                    freedByRecord[c.record.id!]?.containsKey(c.fileKey) ?? false
                    ? 'freed'
                    : 'still_present',
          },
        );

        DevLog.write(
          'FREE',
          'delete_result batch=$batchNum/$totalBatches approved=true freed=$batchFreed still_present=$batchStillPresent',
        );
      }
    } finally {
      await lock?.release();
    }

    onProgress?.call(
      FreeSpaceProgress(
        phase: FreeSpacePhase.done,
        currentBatch: completedBatches,
        totalBatches: totalBatches,
        completedBatches: completedBatches,
      ),
    );

    if (cancelled || userCancelled) markRemaining();
    return FreeSpaceResult(
      cancelled: cancelled,
      userCancelled: userCancelled,
      totalCandidates: totalInitialCandidates,
      freedCount: freedCount,
      freedBytes: freedBytes,
      skippedCount: skippedFiles(),
      totalBatches: totalBatches,
      completedBatches: completedBatches,
      skipReasons: skipCounts,
      requeuedAssetIds: requeuedAssetIds,
      fileOutcomes: outcomes,
    );
  }

  static bool _isUploadActive(DriveBackupState state) =>
      state == DriveBackupState.queued ||
      state == DriveBackupState.uploading ||
      state == DriveBackupState.verifying ||
      state == DriveBackupState.waitingWifi ||
      state == DriveBackupState.waitingNetwork;

  /// Scans local records for backed-up items eligible for freeing space
  /// (no network calls). Applies [criteria] and sorts by [sortOrder].
  Future<FreeSpaceCandidateScanResult> scanCandidates({
    int? savedBeforeOrAt,
    FreeSpaceFilterCriteria criteria = const FreeSpaceFilterCriteria(),
    FreeSpaceSortOrder sortOrder = FreeSpaceSortOrder.sizeDesc,
    HistoryDb? db,
    Future<List<DriveUploadJobStatus>> Function()? loadDriveSnapshot,
    Future<bool> Function(String mediaId)? isMediaPresent,
    bool Function(String assetId)? isRestoringAsset,
    Future<Set<String>> Function()? loadActiveDownloadKeys,
    int? nowMs,
    Set<int>? onlyRecordIds,
    // Every post as soon as it is found; false ends the scan.
    Future<bool> Function(FreeSpaceCandidatePost post)? onPost,
    void Function(int done, int total)? onRecord,
  }) async {
    final sw = Stopwatch()..start();
    final historyDb = db ?? await HistoryDb.instance();
    final records = await historyDb.getAllActiveForBackup();
    final jobs = await (loadDriveSnapshot ?? DriveUploadService.snapshot)();
    final mediaJobsByAssetId = <String, DriveUploadJobStatus>{
      for (final j in jobs)
        if (!j.isPostJson) j.assetId: j,
    };

    final restoringFn = isRestoringAsset ??
        (assetId) {
          final coord = DriveBackupCoordinator.instance;
          return coord.isRestoringAsset(assetId) ||
              coord.isRestoreWaitingWifi(assetId) ||
              coord.isRestoreWaitingNetwork(assetId);
        };

    final activeDownloadKeys = await (loadActiveDownloadKeys ??
        () async {
          final keys = <String>{};
          try {
            final batches = await DownloadManager.instance.liveBatches();
            for (final b in batches) {
              if (b.isTerminal) continue;
              for (final j in b.jobs) {
                if (!j.isTerminal) {
                  keys.add('${b.platform}:${b.postId}#${j.itemIndex}:${j.isImage}');
                }
              }
            }
          } catch (_) {}
          return keys;
        })();

    final now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    final ageDays = criteria.timeFilter.ageDays;
    final cutoffMs =
        ageDays == null ? null : now - ageDays * Duration.millisecondsPerDay;
    final platformFilter = criteria.platform?.trim().toLowerCase();

    var cumulativeFreedBytes = 0;
    final allPlatformSet = <String>{};
    final filteredPosts = <FreeSpaceCandidatePost>[];
    var totalItems = 0;
    var totalFiles = 0;
    var totalBytes = 0;

    for (var idx = 0; idx < records.length; idx++) {
      if (idx > 0 && idx % 50 == 0) {
        await Future<void>.delayed(Duration.zero);
      }
      onRecord?.call(idx, records.length);
      final record = records[idx];
      if (record.id == null || record.isDeleted) continue;
      if (onlyRecordIds != null && !onlyRecordIds.contains(record.id)) continue;

      for (final f in record.files) {
        if (f.freedAt != null) {
          final assetId = DriveBackupCoordinator.assetIdForFile(record, f);
          final bytes = f.size ?? mediaJobsByAssetId[assetId]?.expectedSize ?? 0;
          if (bytes > 0) cumulativeFreedBytes += bytes;
        }
      }

      if (cutoffMs != null &&
          record.createdAt.millisecondsSinceEpoch > cutoffMs) {
        continue;
      }

      final byItem = <int, List<HistoryFile>>{};
      for (final f in record.files) {
        byItem.putIfAbsent(f.itemIndex, () => []).add(f);
      }

      final postItems = <FreeSpaceCandidateItem>[];
      for (final entry in byItem.entries) {
        final itemIndex = entry.key;
        final groupFiles = entry.value;
        if (savedBeforeOrAt != null &&
            groupFiles.any((f) => f.savedAt <= 0 || f.savedAt > savedBeforeOrAt)) {
          continue;
        }
        final nonCloudFiles =
            groupFiles.where((f) => f.status != FileStatus.cloudOnly).toList();
        if (nonCloudFiles.isEmpty) continue;

        final isLiveGroup =
            groupFiles.length > 1 || groupFiles.any((f) => f.pairId != null);
        if (recoveryBlockers(record, itemIndex, (id) => mediaJobsByAssetId[id],
            restoringFn).isNotEmpty) {
          continue;
        }

        final eligibleFiles = <HistoryFile>[];
        var groupBytes = 0;
        for (final f in nonCloudFiles) {
          final mediaId = f.mediaId?.trim() ?? '';
          if (f.status != FileStatus.found || mediaId.isEmpty) break;
          if (isMediaPresent != null) {
            var present = false;
            try {
              present = await isMediaPresent(mediaId);
            } catch (_) {
              present = false;
            }
            if (!present) break;
          }
          final assetId = DriveBackupCoordinator.assetIdForFile(record, f);
          final job = mediaJobsByAssetId[assetId];
          final dlKey =
              '${record.platform}:${record.postId}#${f.itemIndex}:${f.isImage}';
          if (job == null || activeDownloadKeys.contains(dlKey)) break;
          eligibleFiles.add(f);
          final fBytes = f.size ?? job.expectedSize;
          if (fBytes > 0) groupBytes += fBytes;
        }

        if (eligibleFiles.length != nonCloudFiles.length) continue;

        final isVideo = !isLiveGroup && eligibleFiles.every((f) => !f.isImage);
        final coverFile = eligibleFiles.firstWhere(
          (f) => f.isImage,
          orElse: () => eligibleFiles.first,
        );
        final item = FreeSpaceCandidateItem(
          itemIndex: itemIndex,
          isLive: isLiveGroup,
          isVideo: isVideo,
          files: List.unmodifiable(eligibleFiles),
          totalBytes: groupBytes,
          coverFile: coverFile,
        );
        if (item.matchesMediaType(criteria.mediaType)) {
          postItems.add(item);
        }
      }

      if (postItems.isEmpty) continue;
      allPlatformSet.add(record.platform);

      if (platformFilter != null &&
          platformFilter.isNotEmpty &&
          record.platform.toLowerCase() != platformFilter) {
        continue;
      }

      final postBytes = postItems.fold<int>(0, (sum, i) => sum + i.totalBytes);
      final postFiles = postItems.fold<int>(0, (sum, i) => sum + i.files.length);
      filteredPosts.add(
        FreeSpaceCandidatePost(
          record: record,
          items: List.unmodifiable(postItems),
          totalBytes: postBytes,
          fileCount: postFiles,
        ),
      );
      totalItems += postItems.length;
      totalFiles += postFiles;
      totalBytes += postBytes;
      if (onPost != null && !await onPost(filteredPosts.last)) break;
    }

    filteredPosts.sort((a, b) => switch (sortOrder) {
      FreeSpaceSortOrder.sizeDesc => b.totalBytes.compareTo(a.totalBytes),
      FreeSpaceSortOrder.sizeAsc => a.totalBytes.compareTo(b.totalBytes),
      FreeSpaceSortOrder.timeDesc =>
          b.record.createdAt.compareTo(a.record.createdAt),
      FreeSpaceSortOrder.timeAsc =>
          a.record.createdAt.compareTo(b.record.createdAt),
    });

    final sortedPlatforms = allPlatformSet.toList()..sort();
    sw.stop();
    DevLog.write(
      'FREE',
      'scan_candidates total_items=$totalItems total_bytes=$totalBytes filter=${criteria.toLogString()} ms=${sw.elapsedMilliseconds}',
    );
    return FreeSpaceCandidateScanResult(
      posts: List.unmodifiable(filteredPosts),
      allPlatforms: List.unmodifiable(sortedPlatforms),
      totalItems: totalItems,
      totalFiles: totalFiles,
      totalBytes: totalBytes,
      cumulativeFreedBytes: cumulativeFreedBytes,
      elapsedMs: sw.elapsedMilliseconds,
    );
  }

  /// Reserved for v1.17 automatic free-space execution using [criteria].
  Future<FreeSpaceResult> freeSpaceByCriteria(
    FreeSpaceFilterCriteria criteria, {
    FreeSpaceCancelToken? cancelToken,
    void Function(FreeSpaceProgress progress)? onProgress,
    HistoryDb? db,
    int? nowMs,
  }) async {
    final FreeSpaceCandidateScanResult scan;
    try {
      scan = await scanCandidates(criteria: criteria, db: db, nowMs: nowMs);
    } catch (_) {
      _logResult('error', const []);
      rethrow;
    }
    if (scan.posts.isEmpty) {
      _logResult('empty', const []);
      return const FreeSpaceResult();
    }
    final records = [for (final p in scan.posts) p.record];
    final itemIndicesByRecord = <int, Set<int>>{
      for (final p in scan.posts)
        if (p.record.id != null)
          p.record.id!: {for (final item in p.items) item.itemIndex},
    };
    return freeSpaceForRecords(
      records,
      onlyItemIndicesByRecordId: itemIndicesByRecord,
      cancelToken: cancelToken,
      onProgress: onProgress,
      db: db,
      nowMs: nowMs,
    );
  }
}
