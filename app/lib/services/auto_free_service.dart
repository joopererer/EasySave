import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';

import '../core/dev_log.dart';
import 'download_manager.dart';
import 'drive_backup_state.dart';
import 'drive_prototype_service.dart';
import 'drive_upload_service.dart';
import 'free_space_service.dart';
import 'gallery_locator_service.dart';
import 'history_db.dart';
import 'settings.dart';
import 'auto_free_scheduler.dart';

class AutoFreeRule {
  const AutoFreeRule({
    this.enabled = false,
    this.weekly = true,
    this.lowSpace = true,
    this.chargingWifi = true,
    this.thresholdUnit = 'percent',
    this.thresholdValue = 10,
    this.savedDays = 90,
    this.backupDays = 7,
    this.revision = 0,
  });

  /// Debug builds and `-dev` packages. Only they offer 0 saved days, so test
  /// posts can be released at once; elsewhere a stored 0 reads as 90.
  static bool development = kDebugMode;

  static List<int> get savedDayChoices => [if (development) 0, 30, 90, 180];

  final bool enabled, weekly, lowSpace, chargingWifi;
  final String thresholdUnit;
  final double thresholdValue;
  final int savedDays, backupDays, revision;

  factory AutoFreeRule.fromRow(Map<String, Object?>? row) => AutoFreeRule(
    enabled: row?['enabled'] == 1,
    weekly: row?['weekly_enabled'] != 0,
    lowSpace: row?['low_enabled'] != 0,
    chargingWifi: row?['charging_wifi_enabled'] != 0,
    thresholdUnit: row?['threshold_unit'] as String? ?? 'percent',
    thresholdValue: (row?['threshold_value'] as num?)?.toDouble() ?? 10,
    savedDays: switch (row?['saved_days']) {
      0 when !development => 90,
      final int days => days,
      _ => 90,
    },
    backupDays: row?['backup_days'] as int? ?? 7,
    revision: row?['revision'] as int? ?? 0,
  );

  Map<String, Object?> toRow() => {
    'enabled': enabled ? 1 : 0,
    'weekly_enabled': weekly ? 1 : 0,
    'low_enabled': lowSpace ? 1 : 0,
    'charging_wifi_enabled': chargingWifi ? 1 : 0,
    'threshold_unit': thresholdUnit,
    'threshold_value': thresholdValue,
    'saved_days': savedDays,
    'backup_days': backupDays,
  };

  AutoFreeRule copyWith({
    bool? enabled,
    bool? weekly,
    bool? lowSpace,
    bool? chargingWifi,
    String? thresholdUnit,
    double? thresholdValue,
    int? savedDays,
    int? backupDays,
  }) => AutoFreeRule(
    enabled: enabled ?? this.enabled,
    weekly: weekly ?? this.weekly,
    lowSpace: lowSpace ?? this.lowSpace,
    chargingWifi: chargingWifi ?? this.chargingWifi,
    thresholdUnit: thresholdUnit ?? this.thresholdUnit,
    thresholdValue: thresholdValue ?? this.thresholdValue,
    savedDays: savedDays ?? this.savedDays,
    backupDays: backupDays ?? this.backupDays,
    revision: revision,
  );

  bool get valid =>
      savedDayChoices.contains(savedDays) &&
      backupDays >= 0 &&
      backupDays <= 365 &&
      thresholdValue.isFinite &&
      thresholdValue >= 1 &&
      ((thresholdUnit == 'percent' && thresholdValue <= 50) ||
          (thresholdUnit == 'gb' && thresholdValue <= 100));
}

class AutoFreeScanResult {
  const AutoFreeScanResult(
    this.groups,
    this.files,
    this.bytes,
    this.newlyVerified, {
    this.confirmed = 0,
    this.unverified = 0,
    this.items = const [],
    this.runId,
    this.completed = true,
    this.blocked = const [],
    this.assets = const [],
    this.dependencies = const [],
    this.accountKey,
    this.revision = 0,
  }) : cause = null;

  /// The account, the rule or the backup switch changed: nothing was checked.
  const AutoFreeScanResult.invalidated(this.cause)
    : blocked = const [],
      assets = const [],
      dependencies = const [],
      accountKey = null,
      revision = 0,
      groups = 0,
      files = 0,
      bytes = 0,
      newlyVerified = 0,
      confirmed = 0,
      unverified = 0,
      items = const [],
      runId = null,
      completed = false;

  final int groups, files, bytes, newlyVerified;
  final int confirmed;

  /// Old posts left for a later check, because this one could not verify them.
  final int unverified;
  final String? runId;
  final bool completed;

  /// Why nothing was checked: `disconnected`, `account_changed`,
  /// `backup_off`, `rule_changed` or `cancelled`.
  final String? cause;

  /// Items whose files differ from their backup. Never released.
  final List<AutoFreeBlockedItem> blocked;

  /// The backup record of every file in [items], and of what restoring them
  /// needs besides (post data, live-photo sidecar).
  final List<Map<String, Object?>> assets, dependencies;
  final String? accountKey;
  final int revision;

  /// The same check with fewer or reordered groups.
  AutoFreeScanResult withItems(
    List<({HistoryRecord record, FreeSpaceCandidateItem item})> items, {
    List<AutoFreeBlockedItem>? blocked,
    List<Map<String, Object?>>? assets,
  }) {
    final groups = {
      for (final (:record, :item) in items)
        '${record.postKey}#${item.itemIndex}',
    };
    return AutoFreeScanResult(
      groups.length,
      items.fold(0, (sum, entry) => sum + entry.item.files.length),
      items.fold(0, (sum, entry) => sum + entry.item.totalBytes),
      newlyVerified,
      confirmed: confirmed,
      unverified: unverified,
      items: List.unmodifiable(items),
      runId: runId,
      blocked: blocked ?? this.blocked,
      assets: [
        for (final row in assets ?? this.assets)
          if (groups.contains(row['group_key'])) row,
      ],
      dependencies: [
        for (final row in dependencies)
          if (groups.contains(row['group_key'])) row,
      ],
      accountKey: accountKey,
      revision: revision,
    );
  }

  int get posts => {for (final entry in items) entry.record.postKey}.length;
  final List<({HistoryRecord record, FreeSpaceCandidateItem item})> items;
}

typedef AutoFreeBlockedItem = ({
  HistoryRecord record,
  FreeSpaceCandidateItem item,
  String reason,
});

/// One post of a check that is still running: what of it can be released now.
/// Empty lists mean that nothing can.
typedef AutoFreePostUpdate = ({
  String accountKey,
  int revision,
  String postKey,
  List<({HistoryRecord record, FreeSpaceCandidateItem item})> items,
  List<AutoFreeBlockedItem> blocked,
  List<Map<String, Object?>> assets,
});

/// Codes of [AutoFreeScanResult.blocked] in words.
String autoFreeBlockedReason(String code) => switch (code) {
  // Fewer pixels than on Drive: only then a compressed replacement is likely.
  'local_lower' => '本地文件的分辨率比云端备份低，可能被相册的“优化存储空间”替换成了压缩版，已跳过',
  'local_smaller' => '本地文件与云端备份不一致（本地较小），已跳过',
  'local_larger' => '本地文件与云端备份不一致（本地较大），已跳过',
  'local_md5' || 'size_mismatch' || 'md5_mismatch' => '本地文件已被修改，与云端备份不一致',
  'record_size' || 'record_md5' || 'backup_changed' => '云端备份与备份记录不一致',
  'cloud_not_found' => '云端备份不存在',
  'cloud_trashed' => '云端备份已移入回收站',
  'sidecar_differs' => '实况照片的来源信息文件与云端不一致',
  'sidecar_missing' || 'live_pair_incomplete' => '实况照片的部分文件尚未备份',
  _ => '无法读取本地文件',
};

/// `图片 3 · 视频 1 · 实况 1`. A live photo is one item, not two files.
String autoFreeKinds(Iterable<({bool live, bool video})> items) {
  var images = 0, videos = 0, lives = 0;
  for (final item in items) {
    item.live
        ? lives++
        : item.video
        ? videos++
        : images++;
  }
  return [
    if (images > 0) '图片 $images',
    if (videos > 0) '视频 $videos',
    if (lives > 0) '实况 $lives',
  ].join(' · ');
}

/// The post is a favourite, which automatic release never touches.
const autoFreeFavorite = 'favorite';

/// Why a release left a group on the phone.
String autoFreeSkipText(String? code) => switch (code) {
  'user_cancelled' => '你在系统确认中选择了取消',
  'cancelled' || 'not_attempted' || 'group_blocked' => '未执行',
  'still_present' => '系统未删除该文件',
  'requested' || 'unknown' => '结果待核对',
  'cloud_error' => '暂时无法连接 Google Drive',
  'transfer_in_progress' => '文件正在上传或下载',
  'thumb_failed' => '无法生成预览图',
  'not_found_in_album' => '相册中未找到该文件',
  'album_unknown' => '无法确认相册状态',
  'not_backed_up' => '尚未备份到 Google Drive',
  'pending_check' => '正在与云端文件核对，完成后可释放',
  'backup_changed' => '内容或备份在确认后有变化',
  autoFreeFavorite => '已收藏，自动释放会跳过',
  'rule_changed' ||
  'account_changed' ||
  'disconnected' ||
  'backup_off' => '提醒设置、账号或备份状态有变化',
  'unsupported' => '当前系统不支持批量释放',
  'local_lower' ||
  'local_smaller' ||
  'local_larger' ||
  'local_md5' ||
  'size_mismatch' ||
  'md5_mismatch' ||
  'record_size' ||
  'record_md5' ||
  'cloud_not_found' ||
  'cloud_trashed' ||
  'sidecar_differs' ||
  'sidecar_missing' ||
  'live_pair_incomplete' ||
  'local_unreadable' ||
  'md5_unavailable' => autoFreeBlockedReason(code!),
  _ => '释放时出错',
};

/// What the app shows about the reminder without scanning.
class AutoFreeStatus {
  const AutoFreeStatus({
    this.connected = false,
    this.autoBackup = false,
    this.rule = const AutoFreeRule(),
    this.accountKey,
    this.lastScanAt,
    this.posts = 0,
    this.files = 0,
    this.bytes = 0,
  });

  final bool connected, autoBackup;
  final AutoFreeRule rule;
  final String? accountKey;
  final int? lastScanAt;
  final int posts, files, bytes;

  String? get pausedReason => autoFreePausedReason(connected, autoBackup);
  bool get active => rule.enabled && pausedReason == null;
}

String? autoFreePausedReason(bool connected, bool autoBackup) => !connected
    ? '已暂停：请连接 Google Drive'
    : !autoBackup
    ? '已暂停：请开启自动备份'
    : null;

String autoFreeCount(int posts, int files) => '$posts 篇帖子 / $files 个文件';

String autoFreeSize(int bytes) => bytes >= 1e9
    ? '约 ${(bytes / 1e9).toStringAsFixed(1)} GB'
    : bytes >= 1e6
    ? '约 ${(bytes / 1e6).round()} MB'
    : '不到 1 MB';

/// Read-only media scan. The only writes are local backup evidence and the
/// list of candidates found.
class AutoFreeService {
  AutoFreeService({
    Future<DriveAuthState> Function()? authLoader,
    Future<bool> Function()? backupEnabled,
    Future<List<DriveUploadJobStatus>> Function()? snapshotLoader,
    Future<Set<String>> Function()? activePostLoader,
    Future<bool> Function(String)? presenceProbe,
    bool Function(String)? restoringProbe,
    Future<List<DriveFileMetadata>> Function(List<String>)? metadataLoader,
    Future<MediaMd5Result> Function(String)? md5Loader,
    Future<({int width, int height})?> Function(String)? frameLoader,
    Future<void> Function(List<Map<String, String>>, Set<String>)?
    mismatchRecorder,
    int Function()? clock,
  }) : _authLoader = authLoader ?? DrivePrototypeService.getAuthState,
       _backupEnabled = backupEnabled ?? _defaultBackupEnabled,
       _snapshotLoader = snapshotLoader ?? DriveUploadService.snapshot,
       _activePostLoader = activePostLoader ?? _defaultActivePosts,
       _presenceProbe = presenceProbe ?? _defaultPresence,
       _restoringProbe = restoringProbe ?? _defaultRestoring,
       _metadataLoader = metadataLoader ?? DriveUploadService.verifyDriveFiles,
       _md5Loader = md5Loader ?? DriveUploadService.computeMediaMd5,
       _frameLoader = frameLoader ?? DriveUploadService.mediaFrame,
       _mismatchRecorder =
           mismatchRecorder ?? DriveUploadService.recordMismatches,
       _clock = clock ?? (() => DateTime.now().millisecondsSinceEpoch);

  static final instance = AutoFreeService();
  final Future<DriveAuthState> Function() _authLoader;
  final Future<bool> Function() _backupEnabled;
  final Future<List<DriveUploadJobStatus>> Function() _snapshotLoader;
  final Future<Set<String>> Function() _activePostLoader;
  final Future<bool> Function(String) _presenceProbe;
  final bool Function(String) _restoringProbe;
  final Future<List<DriveFileMetadata>> Function(List<String>) _metadataLoader;
  final Future<MediaMd5Result> Function(String) _md5Loader;
  final Future<({int width, int height})?> Function(String) _frameLoader;
  final Future<void> Function(
    List<Map<String, String>> files,
    Set<String> clearedGroups,
  )
  _mismatchRecorder;
  final int Function() _clock;
  bool _scanning = false;

  /// How far the current check got, for the failure log.
  String stage = 'idle';

  static Future<bool> _defaultBackupEnabled() async =>
      (await AppSettings.load()).driveAutoBackup;
  static Future<Set<String>> _defaultActivePosts() async => {
    for (final batch in await DownloadManager.instance.liveBatches())
      if (!batch.isTerminal) '${batch.platform}:${batch.postId}',
  };
  static Future<bool> _defaultPresence(String id) async =>
      await GalleryLocatorService.instance.probeReleasePresence(id) ==
      ReleasePresence.present;
  static bool _defaultRestoring(String asset) {
    final coordinator = DriveBackupCoordinator.instance;
    return coordinator.isRestoringAsset(asset) ||
        coordinator.isRestoreWaitingWifi(asset) ||
        coordinator.isRestoreWaitingNetwork(asset);
  }

  static bool connected(DriveAuthState auth) =>
      auth.signedIn &&
      auth.hasDriveScope &&
      !auth.needsReauth &&
      (auth.accountKey?.isNotEmpty ?? false);

  Future<AutoFreeRule> loadRule(String account) async {
    final db = await HistoryDb.instance();
    final auth = await _authLoader();
    if (!connected(auth) || auth.accountKey != account) {
      return const AutoFreeRule();
    }
    await db.deactivateOtherAutoFreeAccounts(account);
    return AutoFreeRule.fromRow(await db.loadAutoFreeRule(account));
  }

  Future<void> saveRule(String account, AutoFreeRule rule) async {
    if (!rule.valid) throw ArgumentError('invalid auto-free rule');
    final auth = await _authLoader();
    if (!connected(auth) || auth.accountKey != account) {
      throw StateError('account changed');
    }
    await (await HistoryDb.instance()).saveAutoFreeRule(account, rule.toRow());
    DevLog.write(
      'FREE',
      'rule_changed account_hash=${DevLog.shortHash(account)} enabled=${rule.enabled}',
    );
    // The reminder on screen, if any, described the old rule.
    await AutoFreeScheduler.apply(enabled: rule.enabled, dismiss: true);
  }

  /// Reads stored results only: no scan, no request.
  Future<AutoFreeStatus> status() async {
    final auth = await _authLoader();
    if (!connected(auth)) return const AutoFreeStatus();
    final account = auth.accountKey!;
    final db = await HistoryDb.instance();
    await db.deactivateOtherAutoFreeAccounts(account);
    final rule = AutoFreeRule.fromRow(await db.loadAutoFreeRule(account));
    final found = rule.enabled ? await db.autoFreeCandidates(account) : null;
    return AutoFreeStatus(
      connected: true,
      autoBackup: await _backupEnabled(),
      rule: rule,
      accountKey: account,
      lastScanAt: await db.autoFreeLastScan(account),
      posts: found?.posts ?? 0,
      files: found?.files ?? 0,
      bytes: found?.bytes ?? 0,
    );
  }

  /// What the last check found, as far as it is still on the phone. Reads the
  /// history only: no album, no Drive. Null when nothing is stored.
  Future<({AutoFreeScanResult result, int at})?> stored({
    HistoryDb? historyDb,
  }) async {
    final auth = await _authLoader();
    if (!connected(auth)) return null;
    final account = auth.accountKey!;
    final db = historyDb ?? await HistoryDb.instance();
    final rule = AutoFreeRule.fromRow(await db.loadAutoFreeRule(account));
    final at = await db.autoFreeLastScan(account);
    final rows = await db.autoFreePending(account, rule.revision);
    if (!rule.enabled || at == null || rows.isEmpty) return null;
    final groups = <String, List<Map<String, Object?>>>{};
    for (final row in rows) {
      groups.putIfAbsent(row['group_key'] as String, () => []).add(row);
    }
    final records = await db.getByIds({
      for (final row in rows) row['record_id'] as int,
    });
    final favorites = await db.favoritePostKeys();
    final items = <({HistoryRecord record, FreeSpaceCandidateItem item})>[];
    final blocked = <AutoFreeBlockedItem>[];
    final assets = <Map<String, Object?>>[];
    for (final group in groups.values) {
      final record = records[group.first['record_id']];
      final index = group.first['item_index'] as int;
      if (record == null || record.isDeleted) continue;
      if (favorites.contains(record.postKey)) continue;
      final files = [
        for (final file in record.files)
          if (file.itemIndex == index && file.status == FileStatus.found) file,
      ];
      // Released, deleted or saved again since.
      if (files.length != group.length ||
          files.any((f) => !group.any((row) => row['media_id'] == f.mediaId))) {
        continue;
      }
      final skipped = group.first['outcome'] == 'skipped';
      final item = _itemOf(
        index,
        files,
        bytes: skipped
            ? null
            : group.fold<int>(
                0,
                (sum, row) => sum + (row['size'] as int? ?? 0),
              ),
      );
      if (skipped) {
        final reason = group.first['reason_code'] as String?;
        if (reason != null) {
          blocked.add((record: record, item: item, reason: reason));
        }
        continue;
      }
      items.add((record: record, item: item));
      // The same rows a check returns: the outcome belongs to that run.
      assets.addAll([
        for (final row in group)
          {...row}
            ..remove('outcome')
            ..remove('reason_code'),
      ]);
    }
    if (items.isEmpty && blocked.isEmpty) return null;
    items.sort((a, b) => b.record.createdAt.compareTo(a.record.createdAt));
    return (
      result: AutoFreeScanResult(
        0,
        0,
        0,
        0,
        accountKey: account,
        revision: rule.revision,
      ).withItems(items, blocked: blocked, assets: assets),
      at: at,
    );
  }

  static FreeSpaceCandidateItem _itemOf(
    int index,
    List<HistoryFile> files, {
    int? bytes,
  }) => FreeSpaceCandidateItem(
    itemIndex: index,
    isLive: files.length > 1 || files.any((file) => file.pairId != null),
    isVideo: files.length == 1 && !files.first.isImage,
    files: files,
    totalBytes: bytes ?? files.fold(0, (sum, file) => sum + (file.size ?? 0)),
    coverFile: files.firstWhere(
      (file) => file.isImage,
      orElse: () => files.first,
    ),
  );

  /// A check for the list on screen: [onPost] gets every post as soon as it is
  /// done, instead of all of them at the end.
  Future<AutoFreeScanResult> checkLive({
    required void Function(AutoFreePostUpdate) onPost,
    HistoryDb? historyDb,
    void Function(int done, int total)? onProgress,
    bool Function()? cancelled,
  }) {
    _onPost = onPost;
    return check(
      historyDb: historyDb,
      mayVerify: () async => false,
      onProgress: onProgress,
      cancelled: cancelled,
    ).whenComplete(() => _onPost = null);
  }

  void Function(AutoFreePostUpdate)? _onPost;

  Future<int?> lastScanAt(String account) async {
    final auth = await _authLoader();
    if (!connected(auth) || auth.accountKey != account) return null;
    return (await HistoryDb.instance()).autoFreeLastScan(account);
  }

  Future<DriveAuthState> authState() => _authLoader();
  Future<bool> autoBackupEnabled() => _backupEnabled();

  Future<bool> isCurrent(String account, int revision, HistoryDb db) =>
      _current(account, revision, db);

  Future<bool> _current(String account, int revision, HistoryDb db) async =>
      await _changed(account, revision, db) == null;

  Future<String?> _changed(String account, int revision, HistoryDb db) async {
    final auth = await _authLoader();
    if (!connected(auth)) return 'disconnected';
    if (auth.accountKey != account) return 'account_changed';
    if (!await _backupEnabled()) return 'backup_off';
    final rule = AutoFreeRule.fromRow(await db.loadAutoFreeRule(account));
    return rule.enabled && rule.revision == revision ? null : 'rule_changed';
  }

  Future<AutoFreeScanResult> scan({
    int? nowMs,
    HistoryDb? historyDb,
    void Function(int done, int total)? onProgress,
  }) => check(nowMs: nowMs, historyDb: historyDb, onProgress: onProgress);

  /// [mayVerify] is asked before each old post that needs Drive and a local
  /// MD5; when it says no the post waits for a later check. Without it every
  /// old post is verified (the user asked for the scan).
  Future<AutoFreeScanResult> check({
    int? nowMs,
    HistoryDb? historyDb,
    void Function(int done, int total)? onProgress,
    Future<bool> Function()? mayVerify,
    bool Function()? cancelled,
    int triggers = 0,
    // A release looks at its own groups again, without replacing the
    // stored candidates.
    Map<int, Set<String>>? only,
  }) async {
    if (_scanning) throw StateError('scan already running');
    _scanning = true;
    final foreground = HistoryDb.engine != 'auto_free' && only == null;
    if (foreground) await AutoFreeScheduler.foregroundCheck(true);
    try {
      stage = 'precondition';
      _mismatches.clear();
      _gaps.clear();
      _different.clear();
      final live = only == null ? _onPost : null;
      _frames.clear();
      final db = historyDb ?? await HistoryDb.instance();
      final auth = await _authLoader();
      if (!connected(auth)) {
        return const AutoFreeScanResult.invalidated('disconnected');
      }
      final account = auth.accountKey!;
      final rule = AutoFreeRule.fromRow(await db.loadAutoFreeRule(account));
      Future<AutoFreeScanResult?> invalid() async {
        final cause = await _changed(account, rule.revision, db);
        return cause == null ? null : AutoFreeScanResult.invalidated(cause);
      }

      if (!rule.valid) {
        return const AutoFreeScanResult.invalidated('rule_changed');
      }
      if (await invalid() case final result?) return result;
      final now = nowMs ?? _clock();
      stage = 'candidates';
      final marks = await db.autoFreeBlocked(account);
      final favorites = await db.favoritePostKeys();
      final jobs = await _snapshotLoader();
      final byAsset = {for (final job in jobs) job.assetId: job};
      final activePosts = await _activePostLoader();
      final restoring = _restoringProbe;
      // Start evidence collection early, but never shorten either eligibility gate.
      const day = Duration.millisecondsPerDay;
      final leadAge = (rule.savedDays - rule.backupDays).clamp(
        0,
        rule.savedDays,
      );
      Future<FreeSpaceCandidateScanResult> scanPosts({
        Future<bool> Function(FreeSpaceCandidatePost)? onPost,
      }) => FreeSpaceService.instance.scanCandidates(
        db: db,
        onPost: onPost,
        onRecord: onPost == null ? null : onProgress,
        nowMs: now,
        savedBeforeOrAt: now - leadAge * day,
        loadDriveSnapshot: () async => jobs,
        isMediaPresent: _presenceProbe,
        isRestoringAsset: restoring,
        loadActiveDownloadKeys: () async => {},
        onlyRecordIds: only?.keys.toSet(),
      );
      final candidates = live == null ? await scanPosts() : null;
      stage = 'evidence';
      var groups = 0, files = 0, bytes = 0, verified = 0;
      var confirmed = 0, processed = 0, unverified = 0;
      final items = <({HistoryRecord record, FreeSpaceCandidateItem item})>[];
      final found = <Map<String, Object?>>[], needed = <Map<String, Object?>>[];
      final blocked = <AutoFreeBlockedItem>[];
      final blockedRows = <Map<String, Object?>>[];
      final cleared = <String>{};
      // The uploader left these alone, because Drive has another version.
      blocked.addAll([
        for (final item in await _differing(db, jobs, only))
          if (!favorites.contains(item.record.postKey)) item,
      ]);
      _different.removeWhere((group, _) => favorites.contains(group.split('#').first));
      // A limited check starts somewhere else each time, so posts that keep
      // failing cannot use up every run.
      final posts = candidates?.posts ?? const [];
      final first = mayVerify == null || posts.isEmpty
          ? 0
          : Random().nextInt(posts.length);
      // Returns a result only when the whole check has to stop.
      Future<AutoFreeScanResult?> visit(FreeSpaceCandidatePost post) async {
        if (cancelled?.call() ?? false) {
          return const AutoFreeScanResult.invalidated('cancelled');
        }
        final record = post.record;
        if (favorites.contains(record.postKey) ||
            activePosts.contains(record.postKey) ||
            record.files.any(
              (file) => restoring(
                DriveBackupCoordinator.assetIdForFile(record, file),
              ),
            ) ||
            jobs.any(
              (j) =>
                  j.platform == record.platform &&
                  j.postId == record.postId &&
                  (j.state != DriveBackupState.done || restoring(j.assetId)),
            )) {
          processed += post.items.length;
          return null;
        }
        final postJob = byAsset['post:${record.postKey}'];
        if (postJob == null || postJob.state != DriveBackupState.done) {
          processed += post.items.length;
          return null;
        }
        for (final item in post.items) {
          final groupKey = '${record.postKey}#${item.itemIndex}';
          if (only != null && !only[record.id]!.contains(groupKey)) continue;
          if (candidates != null) {
            onProgress?.call(processed, candidates.totalItems);
          }
          processed++;
          if (await invalid() case final result?) return result;
          if (await db.autoFreeRestoreProtected(account, groupKey, now)) {
            continue;
          }
          if (item.files.any(DriveBackupCoordinator.expectsSidecar) &&
              byAsset['$groupKey:xmp'] == null) {
            continue;
          }
          final media = {
            for (final file in item.files)
              DriveBackupCoordinator.assetIdForFile(record, file): file,
          };
          final dependencies = <DriveUploadJobStatus>[
            for (final asset in media.keys)
              if (byAsset[asset] != null) byAsset[asset]!,
            if (byAsset['$groupKey:xmp'] != null) byAsset['$groupKey:xmp']!,
            postJob,
          ];
          if (dependencies.length < media.length + 1 ||
              dependencies.any(
                (j) =>
                    j.state != DriveBackupState.done ||
                    j.needsCheck ||
                    (j.driveFileId?.isEmpty ?? true),
              )) {
            continue;
          }
          void block(String reason) {
            blocked.add((record: record, item: item, reason: reason));
            final asset = media.keys.first;
            _different.update(
              groupKey,
              (read) => (
                asset: read.asset,
                driveFileId: read.driveFileId,
                type: read.type,
                reason: reason,
                time: read.time,
                source: read.source,
              ),
              ifAbsent: () => (
                asset: asset,
                driveFileId: byAsset[asset]!.driveFileId ?? '',
                type: _typeOf(media[asset]!),
                reason: reason,
                time: 'cached',
                source: 'cached',
              ),
            );
            for (final entry in media.entries) {
              blockedRows.add({
                'group_key': groupKey,
                'record_id': record.id,
                'item_index': item.itemIndex,
                'asset_id': entry.key,
                'media_id': entry.value.mediaId,
                'drive_file_id': byAsset[entry.key]!.driveFileId,
                'selected': 0,
                'outcome': 'skipped',
                'reason_code': reason,
              });
            }
          }

          // Differed from the backup the last time both were read.
          final mark = media.entries
              .map((e) {
                final row = marks[e.key];
                return row != null &&
                        row['media_id'] == e.value.mediaId &&
                        row['drive_file_id'] == byAsset[e.key]!.driveFileId
                    ? row['reason_code'] as String
                    : null;
              })
              .nonNulls
              .firstOrNull;
          if (mark != null && mayVerify != null && !await mayVerify()) {
            unverified++;
            block(mark);
            continue;
          }
          final evidence = <Map<String, Object?>>[];
          var allKnown = true, waiting = false;
          for (final job in dependencies) {
            final file = media[job.assetId];
            if (job.uploadSuccessAccount != null &&
                job.uploadSuccessAccount != account) {
              allKnown = false;
              break;
            }
            var hash =
                job.md5?.trim().toLowerCase() ??
                file?.md5?.trim().toLowerCase();
            var size = _size(job, file);
            final cached = await db.autoFreeEvidence(account, job.assetId);
            if (file != null &&
                mayVerify != null &&
                ((hash?.isEmpty ?? true) || size <= 0)) {
              // Reuse the fingerprint of an earlier check instead of reading
              // the file again. It counts only if the version still matches.
              final known = cached
                  .where((r) => r['drive_file_id'] == job.driveFileId)
                  .firstOrNull;
              if (known != null) {
                if (hash?.isEmpty ?? true) hash = known['md5'] as String;
                if (size <= 0) size = known['size'] as int;
              } else if (!await mayVerify()) {
                waiting = true;
                break;
              }
            }
            if (file != null && ((hash?.isEmpty ?? true) || size <= 0)) {
              try {
                final local = await _md5Loader(file.mediaId!);
                if (local.ok) {
                  hash ??= local.md5?.trim().toLowerCase();
                  if (hash?.isEmpty ?? false) {
                    hash = local.md5?.trim().toLowerCase();
                  }
                  if (size <= 0) size = local.size ?? 0;
                }
              } catch (_) {
                // A missing local fingerprint cannot become backup evidence.
              }
            }
            if (hash == null || hash.isEmpty || size <= 0) {
              allKnown = false;
              break;
            }
            final version = sha256
                .convert(
                  utf8.encode(
                    jsonEncode([
                      job.assetId,
                      job.driveFileId,
                      hash,
                      size,
                      file?.mediaId,
                      job.uploadSuccessAt,
                      job.uploadSuccessAccount,
                    ]),
                  ),
                )
                .toString();
            final earlier = cached
                .where((r) => r['content_version'] == version)
                .firstOrNull;
            final receiptAt = job.uploadSuccessAt;
            final authentic =
                receiptAt != null &&
                receiptAt > 0 &&
                receiptAt <= _clock() &&
                job.uploadSuccessAccount == account &&
                (file == null || job.mediaId == file.mediaId) &&
                job.uploadSuccessFileId == job.driveFileId &&
                job.uploadSuccessMd5?.toLowerCase() == hash &&
                job.uploadSuccessSize == size;
            evidence.add({
              'account_key': account,
              'asset_id': job.assetId,
              'content_version': version,
              'drive_file_id': job.driveFileId,
              'verified_success_at': authentic
                  ? receiptAt
                  : earlier?['verified_success_at'],
              'size': size,
              'md5': hash,
              'dependency_kind': job.role,
              'source': authentic
                  ? 'upload_success'
                  : earlier?['source'] ?? 'legacy_verified',
            });
          }
          if (waiting) {
            unverified++;
            continue;
          }
          if (!allKnown) continue;
          if (mark != null ||
              evidence.any((row) => row['verified_success_at'] == null)) {
            if (mayVerify != null && !await mayVerify()) {
              unverified++;
              continue;
            }
            final problem = await _verify(
              dependencies,
              media,
              evidence,
              isLive: item.isLive,
            );
            if (problem != null) {
              // Offline says nothing about the files: keep what was known.
              if (problem != 'cloud_error') {
                block(problem);
              } else if (mark != null) {
                block(mark);
              } else {
                unverified++;
              }
              continue;
            }
            if (mark != null) cleared.add(groupKey);
            if (await invalid() case final result?) return result;
            final verifiedAt = _clock();
            // Legacy evidence is committed only once every dependency passed.
            for (final row in evidence) {
              row['verified_success_at'] ??= verifiedAt;
            }
            verified++;
          }
          if (!await db.saveAutoFreeEvidenceForRule(
            account,
            rule.revision,
            evidence,
          )) {
            return const AutoFreeScanResult.invalidated('rule_changed');
          }
          confirmed++;
          final savedCutoff = now - rule.savedDays * day;
          if (item.files.any((file) => file.savedAt > savedCutoff)) continue;
          final cutoff =
              (nowMs ?? _clock()) -
              rule.backupDays * Duration.millisecondsPerDay;
          if (evidence.any(
            (row) => (row['verified_success_at'] as int) > cutoff,
          )) {
            continue;
          }
          groups++;
          files += item.files.length;
          bytes += item.totalBytes;
          items.add((record: record, item: item));
          for (final row in evidence) {
            final file = media[row['asset_id']];
            if (file == null) {
              needed.add({...row, 'group_key': groupKey});
              continue;
            }
            found.add({
              'group_key': groupKey,
              'record_id': record.id,
              'item_index': item.itemIndex,
              'asset_id': row['asset_id'],
              'media_id': file.mediaId,
              'drive_file_id': row['drive_file_id'],
              'md5': row['md5'],
              'size': row['size'],
              'backup_success_at': row['verified_success_at'],
              'content_version': row['content_version'],
            });
          }
        }
        return null;
      }

      AutoFreeScanResult? stopped;
      if (live == null) {
        for (final post in posts.skip(first).followedBy(posts.take(first))) {
          if (await visit(post) case final result?) return result;
        }
      } else {
        await scanPosts(
          onPost: (post) async {
            final from = (items.length, blocked.length, found.length);
            stopped = await visit(post);
            if (stopped != null) return false;
            live((
              accountKey: account,
              revision: rule.revision,
              postKey: post.record.postKey,
              items: items.sublist(from.$1),
              blocked: blocked.sublist(from.$2),
              assets: found.sublist(from.$3),
            ));
            return true;
          },
        );
        if (stopped case final result?) return result;
      }
      if (await invalid() case final result?) return result;
      stage = 'save';
      if (only == null) {
        await db.recordAutoFreeScan(account, rule.revision, _clock());
        await db.clearAutoFreeBlocked(account, cleared);
        await _mismatchRecorder([
          for (final entry in _different.entries)
            {
              'assetId': entry.value.asset,
              'driveFileId': entry.value.driveFileId,
              'postKey': entry.key.split('#').first,
              'type': entry.value.type,
              'reason': entry.value.reason,
              'time': entry.value.time,
              'source': entry.value.source,
            },
        ], cleared);
      }
      // A simulated clock must not leave candidates that are not due.
      final runId = nowMs != null || only != null
          ? null
          : await db.saveAutoFreeCandidates(
              account,
              rule.revision,
              ruleSnapshot: jsonEncode(rule.toRow()),
              triggers: triggers,
              at: _clock(),
              groups: groups,
              bytes: bytes,
              items: [...found, ...blockedRows],
            );
      onProgress?.call(processed, processed);
      DevLog.write(
        'FREE',
        'scan_end account_hash=${DevLog.shortHash(account)} '
            'confirmed=$confirmed eligible_groups=$groups eligible_files=$files eligible_bytes=$bytes legacy_verified=$verified unverified=$unverified'
            '${_reasonCounts(blocked)}'
            '${_mismatches.isEmpty ? '' : ' mismatch=${_mismatches.entries.map((e) => '${e.key}:${e.value}').join(',')}'}'
            '${_gaps.isEmpty ? '' : ' gap=${_gaps.entries.map((e) => '${e.key}:${e.value}').join(',')}'}'
            '${_frames.isEmpty ? '' : ' resolution=${_frames.entries.map((e) => '${e.key}:${e.value}').join(',')}'}',
      );
      return AutoFreeScanResult(
        groups,
        files,
        bytes,
        verified,
        confirmed: confirmed,
        unverified: unverified,
        items: List.unmodifiable(items),
        runId: runId,
        blocked: List.unmodifiable(blocked),
        assets: List.unmodifiable(found),
        dependencies: List.unmodifiable(needed),
        accountKey: account,
        revision: rule.revision,
      );
    } finally {
      _scanning = false;
      if (foreground) await AutoFreeScheduler.foregroundCheck(false);
    }
  }

  int _size(DriveUploadJobStatus job, HistoryFile? file) =>
      file?.size ??
      (job.expectedSize > 0 ? job.expectedSize : job.uploadedBytes);

  /// The file of each blocked group, for the log. `cached` where this check did
  /// not read it.
  final _different =
      <
        String,
        ({
          String asset,
          String driveFileId,
          String type,
          String reason,
          String time,
          String source,
        })
      >{};

  static String _typeOf(HistoryFile file) => file.isImage ? 'image' : 'video';

  /// Files that differ from their backup, by kind, for the log of a check.
  final _mismatches = <String, int>{};

  /// The smaller ones by media type and by how much is missing: a few KB are
  /// metadata, more is a new encoding.
  final _gaps = <String, int>{};

  static String _gap(int bytes) => bytes < 10 * 1024
      ? 'under_10k'
      : bytes <= 1024 * 1024
      ? '10k_1m'
      : 'over_1m';

  /// The same files by resolution: a compressed replacement has fewer pixels.
  final _frames = <String, int>{};

  Future<String> _compareFrames(String mediaId, DriveFileMetadata cloud) async {
    final local = await _frameLoader(mediaId);
    final width = cloud.width, height = cloud.height;
    if (local == null || width == null || height == null) return 'unknown';
    // Either side may or may not have applied the rotation.
    final mine = local.width * local.height, theirs = width * height;
    if (mine < theirs) return 'local_lower';
    if (mine > theirs) return 'local_higher';
    return min(local.width, local.height) == min(width, height)
        ? 'same'
        : 'unknown';
  }

  Future<List<AutoFreeBlockedItem>> _differing(
    HistoryDb db,
    List<DriveUploadJobStatus> jobs,
    Map<int, Set<String>>? only,
  ) async {
    final reasons = <String, String>{};
    final sources = <String, DriveUploadJobStatus>{};
    for (final job in jobs) {
      if (job.state != DriveBackupState.skipped ||
          driveDiffersText(job.reason) == null) {
        continue;
      }
      final group = '${job.platform}:${job.postId}#${job.itemIndex}';
      if (job.role == 'xmp') {
        reasons.putIfAbsent(group, () => 'sidecar_differs');
        sources.putIfAbsent(group, () => job);
      } else {
        reasons[group] = job.reason!;
        sources[group] = job;
      }
    }
    if (reasons.isEmpty) return const [];
    final result = <AutoFreeBlockedItem>[];
    for (final record in await db.getAllActiveForBackup()) {
      final indices = {for (final file in record.files) file.itemIndex};
      for (final index in indices) {
        final group = '${record.postKey}#$index';
        final reason = reasons[group];
        if (reason == null ||
            (only != null && !(only[record.id]?.contains(group) ?? false))) {
          continue;
        }
        final files = [
          for (final file in record.files)
            if (file.itemIndex == index && file.status == FileStatus.found)
              file,
        ];
        if (files.isEmpty) continue;
        final job = sources[group]!;
        _different[group] = (
          asset: job.assetId,
          driveFileId: job.driveFileId ?? '',
          type: job.role == 'xmp'
              ? 'xmp'
              : job.mimeType.startsWith('video/')
              ? 'video'
              : 'image',
          reason: reason,
          time: 'cached',
          source: 'cached',
        );
        result.add((
          record: record,
          item: _itemOf(index, files),
          reason: reason,
        ));
      }
    }
    return result;
  }

  /// Was the file changed after it was uploaded?
  static String _modified(MediaMd5Result local, DriveFileMetadata cloud) {
    final at = local.modifiedAt;
    if (at == null || cloud.createdAt == null) return 'time_unknown';
    if (at <= cloud.createdAt!) return 'before_upload';
    return at > (cloud.modifiedAt ?? cloud.createdAt!)
        ? 'after_upload'
        : 'time_unclear';
  }

  /// Adding source information to old files leaves no record of its own. It
  /// shows as such information in a file that changed well after it was saved.
  static String _provenance(MediaMd5Result local, HistoryFile file) {
    if (local.hasProvenance == null) return 'source_unknown';
    if (!local.hasProvenance!) return 'source_none';
    final at = local.modifiedAt;
    if (at == null || file.savedAt <= 0) return 'source_unknown';
    return at > file.savedAt + 10 * Duration.millisecondsPerMinute
        ? 'source_added_later'
        : 'source_at_save';
  }

  /// ` blocked=local_smaller:9,record_md5:2`, or nothing.
  static String _reasonCounts(List<AutoFreeBlockedItem> blocked) {
    final counts = <String, int>{};
    for (final entry in blocked) {
      counts.update(entry.reason, (n) => n + 1, ifAbsent: () => 1);
    }
    return counts.isEmpty
        ? ''
        : ' blocked=${counts.entries.map((e) => '${e.key}:${e.value}').join(',')}';
  }

  /// Compares phone, Drive and backup record. Null when all agree, otherwise
  /// what differs.
  Future<String?> _verify(
    List<DriveUploadJobStatus> dependencies,
    Map<String, HistoryFile> media,
    List<Map<String, Object?>> evidence, {
    required bool isLive,
  }) async {
    try {
      final remote = await _metadataLoader(
        dependencies.map((j) => j.driveFileId!).toList(),
      );
      final byId = {for (final entry in remote) entry.fileId: entry};
      for (final job in dependencies) {
        final file = media[job.assetId];
        final meta = byId[job.driveFileId];
        final expected = evidence.firstWhere(
          (row) => row['asset_id'] == job.assetId,
        );
        if (meta == null) return 'cloud_error';
        if (meta.trashed || meta.status == 'cloud_trashed') {
          return 'cloud_trashed';
        }
        if (!meta.ok) {
          return meta.status == 'cloud_not_found'
              ? 'cloud_not_found'
              : 'cloud_error';
        }
        final cloudMd5 = meta.md5Checksum?.toLowerCase();
        if (file != null) {
          final local = await _md5Loader(file.mediaId!);
          if (!local.ok) return 'local_unreadable';
          final size = local.size, cloudSize = meta.size;
          if (size == null || cloudSize == null) return 'local_unreadable';
          final differs = size < cloudSize
              ? 'local_smaller'
              : size > cloudSize
              ? 'local_larger'
              : local.md5?.toLowerCase() != cloudMd5
              ? 'local_md5'
              : null;
          if (differs != null &&
              !(size > cloudSize &&
                  await DriveUploadService.sameAsBackup(
                    file.mediaId!,
                    md5: cloudMd5,
                    size: cloudSize,
                  ))) {
            _different[job.assetId.substring(
              0,
              job.assetId.lastIndexOf(':'),
            )] = (
              asset: job.assetId,
              driveFileId: job.driveFileId!,
              type: _typeOf(file),
              reason: differs,
              time: _modified(local, meta),
              source: _provenance(local, file).replaceFirst('source_', ''),
            );
            _mismatches.update(
              '$differs/${_modified(local, meta)}/${_provenance(local, file)}',
              (n) => n + 1,
              ifAbsent: () => 1,
            );
            final frame = await _compareFrames(file.mediaId!, meta);
            _frames.update(frame, (n) => n + 1, ifAbsent: () => 1);
            if (size < cloudSize) {
              _gaps.update(
                '${file.isImage ? 'image' : 'video'}/${_gap(cloudSize - size)}',
                (n) => n + 1,
                ifAbsent: () => 1,
              );
              if (frame == 'local_lower') return 'local_lower';
            }
            return differs;
          }
          if ((local.sidecarRequired == true ||
                  (isLive && file.isImage && local.sidecarRequired != false)) &&
              !dependencies.any((d) => d.role == 'xmp')) {
            return 'sidecar_missing';
          }
        }
        if (meta.size != expected['size']) return 'record_size';
        if (cloudMd5 != expected['md5']) return 'record_md5';
      }
      return null;
    } catch (_) {
      return 'cloud_error';
    }
  }
}
