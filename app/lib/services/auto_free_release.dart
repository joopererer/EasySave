import 'dart:convert';

import '../core/dev_log.dart';
import 'auto_free_scheduler.dart';
import 'auto_free_service.dart';
import 'drive_upload_service.dart';
import 'free_space_service.dart';
import 'history_db.dart';

/// File counts of one release. Every selected file is in exactly one of them.
class AutoFreeReleaseResult {
  const AutoFreeReleaseResult({
    this.freed = 0,
    this.skipped = 0,
    this.failed = 0,
    this.unknown = 0,
    this.freedBytes = 0,
    this.stopped,
    this.message,
    this.groups = const {},
  });

  /// Why each selected group is still on the phone, by group key; null for
  /// the ones released.
  final Map<String, String?> groups;

  /// [skipped] were never handed to the system or were declined there;
  /// [failed] are still in the album after an approval; [unknown] could not be
  /// checked and are settled from the journal later.
  final int freed, skipped, failed, unknown, freedBytes;

  /// Why batches were left out: `user_cancelled`, `cancelled` or the cause of
  /// an [AutoFreeScanResult.invalidated].
  final String? stopped;

  /// Set when nothing was started.
  final String? message;

  String get summary => [
    '释放成功 $freed 个文件${freed > 0 ? '（${autoFreeSize(freedBytes)}）' : ''}',
    if (skipped > 0) '跳过 $skipped 个',
    if (failed > 0) '失败 $failed 个',
    if (unknown > 0) '待核对 $unknown 个',
  ].join('，');
}

/// Releases one batch through the system's confirmation.
typedef AutoFreeBatchRelease =
    Future<FreeSpaceResult> Function(
      List<HistoryRecord> records,
      Map<int, Set<int>> items,
      FreeSpaceRun run,
      FreeSpaceCancelToken cancel,
    );

/// Carries out a selection made on "待释放内容". Everything here runs in the
/// foreground, after the user pressed the button; the background check has no
/// path to it.
class AutoFreeRelease {
  AutoFreeRelease({
    required this.service,
    Future<HistoryDb> Function()? openDb,
    AutoFreeBatchRelease? release,
    Future<List<DriveFileMetadata>> Function(List<String>)? metadataLoader,
    Future<void> Function(AutoFreeReleaseResult)? notify,
    Future<void> Function(HistoryDb)? recover,
    int Function()? clock,
    this.maxUris = FreeSpaceService.maxUrisPerBatch,
  }) : _openDb = openDb ?? HistoryDb.instance,
       _release = release ?? _defaultRelease,
       _metadataLoader = metadataLoader ?? DriveUploadService.verifyDriveFiles,
       _notify = notify ?? _defaultNotify,
       _recover = recover ?? _defaultRecover,
       _clock = clock ?? (() => DateTime.now().millisecondsSinceEpoch);

  final AutoFreeService service;
  final int maxUris;
  final Future<HistoryDb> Function() _openDb;
  final AutoFreeBatchRelease _release;
  final Future<List<DriveFileMetadata>> Function(List<String>) _metadataLoader;
  final Future<void> Function(AutoFreeReleaseResult) _notify;
  final Future<void> Function(HistoryDb) _recover;
  final int Function() _clock;

  static Future<FreeSpaceResult> _defaultRelease(
    List<HistoryRecord> records,
    Map<int, Set<int>> items,
    FreeSpaceRun run,
    FreeSpaceCancelToken cancel,
  ) => FreeSpaceService.instance.freeSpaceForRecords(
    records,
    onlyItemIndicesByRecordId: items,
    autoRun: run,
    cancelToken: cancel,
  );

  static Future<void> _defaultNotify(AutoFreeReleaseResult result) =>
      AutoFreeScheduler.notifyResult(result.summary);

  static Future<void> _defaultRecover(HistoryDb db) =>
      FreeSpaceService.instance.recoverJournal(db: db);

  /// Whole groups only, so a live photo is never split between requests.
  static List<Set<String>> batchesOf(
    List<Map<String, Object?>> assets,
    int maxUris,
  ) {
    final sizes = <String, int>{};
    for (final asset in assets) {
      sizes.update(
        asset['group_key'] as String,
        (n) => n + 1,
        ifAbsent: () => 1,
      );
    }
    final batches = <Set<String>>[];
    var uris = 0;
    for (final MapEntry(key: group, value: size) in sizes.entries) {
      if (batches.isEmpty || uris + size > maxUris) {
        batches.add({});
        uris = 0;
      }
      batches.last.add(group);
      uris += size;
    }
    return batches;
  }

  Future<AutoFreeReleaseResult> run(
    AutoFreeScanResult shown,
    Set<int> recordIds, {
    FreeSpaceCancelToken? cancel,
    void Function(int batch, int batches)? onBatch,
  }) async {
    final token = cancel ?? FreeSpaceCancelToken();
    // The selection as shown. Nothing found later is added to it.
    final frozen = [
      for (final asset in shown.assets)
        if (recordIds.contains(asset['record_id'])) asset,
    ];
    final account = shown.accountKey;
    if (frozen.isEmpty || account == null) {
      return const AutoFreeReleaseResult(message: '没有选择内容');
    }
    final db = await _openDb();
    final lock = await FreeSpaceLock.acquire(db, 'auto', clock: _clock);
    if (lock == null) {
      return const AutoFreeReleaseResult(message: '另一项释放正在进行，请稍后再试');
    }
    String? runId;
    String? stopped;
    try {
      // Files an earlier request may still delete must be settled first.
      if ((await db.listFreeSpaceJournalEntries()).isNotEmpty) {
        await _recover(db);
        if ((await db.listFreeSpaceJournalEntries()).isNotEmpty) {
          return const AutoFreeReleaseResult(message: '上次释放还有文件待核对，请稍后再试');
        }
      }
      runId = await db.startAutoFreeRun(
        account,
        shown.revision,
        ruleSnapshot: jsonEncode(
          AutoFreeRule.fromRow(await db.loadAutoFreeRule(account)).toRow(),
        ),
        at: _clock(),
        bytes: frozen.fold(0, (sum, a) => sum + (a['size'] as int)),
        items: frozen,
      );
      if (runId == null) {
        return const AutoFreeReleaseResult(message: '提醒设置已变化，请刷新后重新选择');
      }
      final run = DevLog.shortHash(runId);
      final batches = batchesOf(frozen, maxUris);
      DevLog.write(
        'FREE',
        'run=$run stage=start groups=${batches.fold<int>(0, (n, b) => n + b.length)} '
            'files=${frozen.length} batches=${batches.length}',
      );
      for (var i = 0; i < batches.length && stopped == null; i++) {
        if (token.isCancelled) {
          stopped = 'cancelled';
          break;
        }
        onBatch?.call(i + 1, batches.length);
        stopped = await _batch(
          db,
          runId,
          run,
          i + 1,
          [
            for (final asset in frozen)
              if (batches[i].contains(asset['group_key'])) asset,
          ],
          shown.revision,
          token,
        );
      }
      if (stopped != null) await _leaveRest(db, runId, stopped);
      return await _finish(db, runId, run, stopped);
    } catch (error) {
      DevLog.write(
        'FREE',
        'run=${runId == null ? 'none' : DevLog.shortHash(runId)} '
            'stage=failed type=${error.runtimeType}',
      );
      if (runId == null) rethrow;
      await _leaveRest(db, runId, 'error');
      return await _finish(db, runId, DevLog.shortHash(runId), 'error');
    } finally {
      await lock.release();
    }
  }

  /// Returns why the remaining batches must not start, or null.
  Future<String?> _batch(
    HistoryDb db,
    String runId,
    String run,
    int number,
    List<Map<String, Object?>> frozen,
    int revision,
    FreeSpaceCancelToken token,
  ) async {
    final only = <int, Set<String>>{};
    for (final asset in frozen) {
      only
          .putIfAbsent(asset['record_id'] as int, () => {})
          .add(asset['group_key'] as String);
    }
    // Same rule, account, versions, downloads and restores as when confirmed?
    final now = await service.check(
      historyDb: db,
      only: only,
      mayVerify: () async => false,
    );
    if (!now.completed) return now.cause;
    if (now.revision != revision) return 'rule_changed';

    final skipped = <String, String>{};
    final current = {for (final asset in now.assets) asset['asset_id']: asset};
    for (final asset in frozen) {
      final group = asset['group_key'] as String;
      final same = current[asset['asset_id']];
      if (same == null || same['content_version'] != asset['content_version']) {
        skipped.putIfAbsent(group, () => FreeSpaceSkipReason.backupChanged);
      }
    }
    // A group that gained a file since is no longer the one confirmed.
    final known = {for (final asset in frozen) asset['asset_id']};
    for (final asset in now.assets) {
      if (!known.contains(asset['asset_id'])) {
        skipped.putIfAbsent(
          asset['group_key'] as String,
          () => FreeSpaceSkipReason.backupChanged,
        );
      }
    }
    for (final (:record, :item, :reason) in now.blocked) {
      skipped['${record.postKey}#${item.itemIndex}'] = reason;
    }
    // The post data and sidecar a restore needs; the media itself is compared
    // by the release below.
    final needed = [
      for (final row in now.dependencies)
        if (!skipped.containsKey(row['group_key'])) row,
    ];
    final ids = {for (final row in needed) row['drive_file_id'] as String};
    final remote = <String, DriveFileMetadata>{};
    for (var i = 0; i < ids.length; i += 16) {
      try {
        for (final meta in await _metadataLoader(
          ids.skip(i).take(16).toList(),
        )) {
          remote[meta.fileId] = meta;
        }
      } catch (_) {
        // Missing answers skip their groups.
      }
    }
    for (final row in needed) {
      final meta = remote[row['drive_file_id']];
      if (meta == null ||
          !meta.ok ||
          meta.trashed ||
          meta.size != row['size'] ||
          meta.md5Checksum?.toLowerCase() != row['md5']) {
        skipped.putIfAbsent(
          row['group_key'] as String,
          () => meta?.trashed == true
              ? FreeSpaceSkipReason.cloudTrashed
              : meta?.status == 'cloud_not_found'
              ? FreeSpaceSkipReason.cloudNotFound
              : meta?.ok == true
              ? 'record_md5'
              : FreeSpaceSkipReason.cloudError,
        );
      }
    }

    // The last look before the system is asked: a post may have become a
    // favourite after the list was shown, or while Drive was answering.
    final favorites = await db.favoritePostKeys();
    if (favorites.isNotEmpty) {
      for (final asset in frozen) {
        final group = asset['group_key'] as String;
        if (favorites.contains(group.substring(0, group.lastIndexOf('#')))) {
          skipped[group] = autoFreeFavorite;
        }
      }
    }

    final going = [
      for (final asset in frozen)
        if (!skipped.containsKey(asset['group_key'])) asset,
    ];
    DevLog.write(
      'FREE',
      'run=$run stage=recheck batch=$number uris=${going.length} '
          'skipped_groups=${skipped.length}${_counts(skipped.values)}',
    );
    await db.settleAutoFreeItems(runId, {
      for (final asset in frozen)
        if (skipped[asset['group_key']] case final reason?)
          asset['asset_id'] as String: (outcome: 'skipped', reason: reason),
    });
    if (going.isEmpty) return null;

    final groups = {for (final asset in going) asset['group_key']};
    final records = <int, HistoryRecord>{};
    final items = <int, Set<int>>{};
    for (final (:record, :item) in now.items) {
      if (!groups.contains('${record.postKey}#${item.itemIndex}')) continue;
      records[record.id!] = record;
      items.putIfAbsent(record.id!, () => {}).add(item.itemIndex);
    }
    final result = await _release(
      records.values.toList(),
      items,
      FreeSpaceRun(
        id: runId,
        batchNo: number,
        expected: {
          for (final asset in going)
            asset['asset_id'] as String: (
              driveFileId: asset['drive_file_id'] as String,
              mediaId: asset['media_id'] as String,
              md5: asset['md5'] as String,
              size: asset['size'] as int,
            ),
        },
      ),
      token,
    );

    // Files that reached the system are settled together with the journal.
    // What is left did not get that far.
    final waiting = {
      for (final row in await db.autoFreeRunItems(runId))
        if (row['outcome'] == null) row['asset_id'] as String,
    };
    final reasons = {
      for (final outcome in result.fileOutcomes)
        if (!outcome.freed) outcome.assetId: outcome.skipReason,
    };
    // A blocked partner says nothing by itself: show what blocked the group.
    final byGroup = <String, String>{};
    for (final asset in going) {
      final group = asset['group_key'] as String;
      final reason = reasons[asset['asset_id']] ?? reasons['$group:xmp'];
      if (reason != null && reason != FreeSpaceSkipReason.groupBlocked) {
        byGroup.putIfAbsent(group, () => reason);
      }
    }
    await db.settleAutoFreeItems(runId, {
      for (final asset in going)
        if (waiting.contains(asset['asset_id']))
          asset['asset_id'] as String: (
            outcome: 'skipped',
            reason:
                byGroup[asset['group_key']] ??
                (result.unsupportedPlatform
                    ? 'unsupported'
                    : FreeSpaceSkipReason.notAttempted),
          ),
    });
    DevLog.write(
      'FREE',
      'run=$run stage=result batch=$number freed=${result.freedCount} '
          'skipped=${result.skippedCount}${_counts(result.fileOutcomes.map((o) => o.skipReason).nonNulls)}',
    );
    if (result.userCancelled) return 'user_cancelled';
    if (result.cancelled) return 'cancelled';
    return result.unsupportedPlatform ? 'unsupported' : null;
  }

  static String _counts(Iterable<String> reasons) {
    final counts = <String, int>{};
    for (final reason in reasons) {
      counts.update(reason, (n) => n + 1, ifAbsent: () => 1);
    }
    return counts.isEmpty
        ? ''
        : ' reasons=${counts.entries.map((e) => '${e.key}:${e.value}').join(',')}';
  }

  Future<void> _leaveRest(HistoryDb db, String runId, String reason) async =>
      db.settleAutoFreeItems(runId, {
        for (final row in await db.autoFreeRunItems(runId))
          if (row['outcome'] == null)
            row['asset_id'] as String: (
              outcome: 'not_attempted',
              reason: reason,
            ),
      });

  Future<AutoFreeReleaseResult> _finish(
    HistoryDb db,
    String runId,
    String run,
    String? stopped,
  ) async {
    await db.finishAutoFreeRun(
      runId,
      _clock(),
      stopped: stopped == null || stopped == 'error' ? null : 'cancelled',
    );
    final counts = <String?, int>{};
    var bytes = 0;
    final groups = <String, String?>{};
    for (final row in await db.autoFreeRunItems(runId)) {
      final outcome = row['outcome'] as String?;
      final key = row['group_key'] as String;
      if (outcome == 'freed') {
        groups.putIfAbsent(key, () => null);
      } else {
        groups[key] ??= outcome == 'skipped' || outcome == 'not_attempted'
            ? row['reason_code'] as String? ?? 'not_attempted'
            : outcome ?? 'not_attempted';
      }
      counts.update(row['outcome'] as String?, (n) => n + 1, ifAbsent: () => 1);
      if (row['outcome'] == 'freed') bytes += row['size'] as int;
    }
    final result = AutoFreeReleaseResult(
      freed: counts['freed'] ?? 0,
      skipped:
          (counts['skipped'] ?? 0) +
          (counts['user_cancelled'] ?? 0) +
          (counts['not_attempted'] ?? 0),
      failed: counts['still_present'] ?? 0,
      unknown: counts['requested'] ?? 0,
      freedBytes: bytes,
      stopped: stopped,
      groups: groups,
    );
    DevLog.write(
      'FREE',
      'run=$run stage=end freed=${result.freed} bytes=$bytes '
          'skipped=${result.skipped} failed=${result.failed} '
          'unknown=${result.unknown} stopped=${stopped ?? 'none'}',
    );
    try {
      await _notify(result);
    } catch (_) {
      // The page shows the same counts.
    }
    return result;
  }
}
