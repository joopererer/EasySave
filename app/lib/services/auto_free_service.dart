import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../core/dev_log.dart';
import 'download_manager.dart';
import 'drive_backup_state.dart';
import 'drive_prototype_service.dart';
import 'drive_upload_service.dart';
import 'free_space_service.dart';
import 'gallery_locator_service.dart';
import 'history_db.dart';
import 'settings.dart';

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
    savedDays: row?['saved_days'] as int? ?? 90,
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
      [30, 90, 180].contains(savedDays) &&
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
    this.items = const [],
  });
  final int groups, files, bytes, newlyVerified;
  final int confirmed;
  final List<({HistoryRecord record, FreeSpaceCandidateItem item})> items;
}

/// Read-only media scan. The only writes are local backup evidence.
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
    int Function()? clock,
  }) : _authLoader = authLoader ?? DrivePrototypeService.getAuthState,
       _backupEnabled = backupEnabled ?? _defaultBackupEnabled,
       _snapshotLoader = snapshotLoader ?? DriveUploadService.snapshot,
       _activePostLoader = activePostLoader ?? _defaultActivePosts,
       _presenceProbe = presenceProbe ?? _defaultPresence,
       _restoringProbe = restoringProbe ?? _defaultRestoring,
       _metadataLoader = metadataLoader ?? DriveUploadService.verifyDriveFiles,
       _md5Loader = md5Loader ?? DriveUploadService.computeMediaMd5,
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
  final int Function() _clock;
  bool _scanning = false;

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
      'AUTO_FREE',
      'rule_changed account_hash=${DevLog.shortHash(account)}',
    );
  }

  Future<int?> lastScanAt(String account) async {
    final auth = await _authLoader();
    if (!connected(auth) || auth.accountKey != account) return null;
    return (await HistoryDb.instance()).autoFreeLastScan(account);
  }

  Future<bool> _current(String account, int revision, HistoryDb db) async {
    final auth = await _authLoader();
    final rule = AutoFreeRule.fromRow(await db.loadAutoFreeRule(account));
    return connected(auth) &&
        auth.accountKey == account &&
        await _backupEnabled() &&
        rule.enabled &&
        rule.revision == revision;
  }

  Future<AutoFreeScanResult> scan({
    int? nowMs,
    HistoryDb? historyDb,
    void Function(int done, int total)? onProgress,
  }) async {
    if (_scanning) throw StateError('scan already running');
    _scanning = true;
    try {
      final db = historyDb ?? await HistoryDb.instance();
      final auth = await _authLoader();
      if (!connected(auth)) return const AutoFreeScanResult(0, 0, 0, 0);
      final account = auth.accountKey!;
      final rule = AutoFreeRule.fromRow(await db.loadAutoFreeRule(account));
      if (!rule.valid || !await _current(account, rule.revision, db)) {
        return const AutoFreeScanResult(0, 0, 0, 0);
      }
      final now = nowMs ?? _clock();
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
      final candidates = await FreeSpaceService.instance.scanCandidates(
        db: db,
        nowMs: now,
        savedBeforeOrAt: now - leadAge * day,
        loadDriveSnapshot: () async => jobs,
        isMediaPresent: _presenceProbe,
        isRestoringAsset: restoring,
        loadActiveDownloadKeys: () async => {},
      );
      var groups = 0, files = 0, bytes = 0, verified = 0;
      var confirmed = 0, processed = 0;
      final items = <({HistoryRecord record, FreeSpaceCandidateItem item})>[];
      for (final post in candidates.posts) {
        final record = post.record;
        if (activePosts.contains(record.postKey) ||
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
          continue;
        }
        final postJob = byAsset['post:${record.postKey}'];
        if (postJob == null || postJob.state != DriveBackupState.done) {
          processed += post.items.length;
          continue;
        }
        for (final item in post.items) {
          onProgress?.call(processed, candidates.totalItems);
          processed++;
          if (!await _current(account, rule.revision, db)) {
            return const AutoFreeScanResult(0, 0, 0, 0);
          }
          final groupKey = '${record.postKey}#${item.itemIndex}';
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
                    (j.driveFileId?.isEmpty ?? true),
              )) {
            continue;
          }
          final evidence = <Map<String, Object?>>[];
          var allKnown = true;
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
            final cached = await db.autoFreeEvidence(account, job.assetId);
            final found = cached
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
                  : found?['verified_success_at'],
              'size': size,
              'md5': hash,
              'dependency_kind': job.role,
              'source': authentic
                  ? 'upload_success'
                  : found?['source'] ?? 'legacy_verified',
            });
          }
          if (!allKnown) continue;
          if (evidence.any((row) => row['verified_success_at'] == null)) {
            if (!await _verify(
              dependencies,
              media,
              evidence,
              isLive: item.isLive,
            )) {
              continue;
            }
            if (!await _current(account, rule.revision, db)) {
              return const AutoFreeScanResult(0, 0, 0, 0);
            }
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
            return const AutoFreeScanResult(0, 0, 0, 0);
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
        }
      }
      if (!await _current(account, rule.revision, db)) {
        return const AutoFreeScanResult(0, 0, 0, 0);
      }
      await db.recordAutoFreeScan(account, rule.revision, _clock());
      onProgress?.call(processed, candidates.totalItems);
      DevLog.write(
        'AUTO_FREE',
        'scan_end account_hash=${DevLog.shortHash(account)} '
            'confirmed=$confirmed eligible_groups=$groups eligible_files=$files eligible_bytes=$bytes legacy_verified=$verified',
      );
      return AutoFreeScanResult(
        groups,
        files,
        bytes,
        verified,
        confirmed: confirmed,
        items: List.unmodifiable(items),
      );
    } finally {
      _scanning = false;
    }
  }

  int _size(DriveUploadJobStatus job, HistoryFile? file) =>
      file?.size ??
      (job.expectedSize > 0 ? job.expectedSize : job.uploadedBytes);

  Future<bool> _verify(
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
        if (meta == null ||
            !meta.ok ||
            meta.trashed ||
            meta.size != expected['size'] ||
            meta.md5Checksum?.toLowerCase() != expected['md5']) {
          return false;
        }
        if (file != null) {
          final local = await _md5Loader(file.mediaId!);
          if (!local.ok ||
              local.size != meta.size ||
              local.md5?.toLowerCase() != meta.md5Checksum?.toLowerCase() ||
              ((local.sidecarRequired == true ||
                      (isLive &&
                          file.isImage &&
                          local.sidecarRequired != false)) &&
                  !dependencies.any((d) => d.role == 'xmp'))) {
            return false;
          }
        }
      }
      return true;
    } catch (_) {
      return false;
    }
  }
}
