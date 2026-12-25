import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../core/dev_log.dart';
import '../metadata/metadata_service.dart';
import 'download_manager.dart';
import 'gallery_locator_service.dart';
import 'history_db.dart';
import 'site_registry.dart';

/// Outcome of one start-up check.
typedef HistoryRelinkResult = ({
  int checked,
  int repaired,
  int files,
  int unmatched,
  int readFailures,
});

/// Gives posts that lost every file row (v1.19.0 settled some downloads twice)
/// their album files back.
///
/// Only a file whose own provenance names the post and the item is linked; a
/// matching file name is not enough. The album is only read: no media and no
/// history record is created, changed on disk or deleted.
class HistoryRelinkService {
  HistoryRelinkService._();

  static final HistoryRelinkService instance = HistoryRelinkService._();

  static const _logTag = 'HistoryRelink';

  /// Posts whose complete check found nothing, so a failed download does not
  /// make every start read the album again.
  static const checkedKey = 'history_relink_checked_v1191';

  @visibleForTesting
  Future<XmpProvenance?> Function(AssetEntity asset)? provenanceForTesting;

  bool _running = false;

  Future<HistoryRelinkResult> run({HistoryDb? db}) async {
    const nothing = (
      checked: 0,
      repaired: 0,
      files: 0,
      unmatched: 0,
      readFailures: 0,
    );
    if (_running) return nothing;
    _running = true;
    try {
      final result = await _run(db ?? await HistoryDb.instance());
      DevLog.write(
        _logTag,
        'startup_relink checked=${result.checked} repaired=${result.repaired} '
        'files=${result.files} unmatched=${result.unmatched} '
        'read_failures=${result.readFailures}',
      );
      return result;
    } catch (e) {
      DevLog.write(
        _logTag,
        'startup_relink failed exception=${e.runtimeType}',
        level: DevLogLevel.warn,
      );
      return nothing;
    } finally {
      _running = false;
    }
  }

  static String _checkId(HistoryRecord record) =>
      '${record.postKey}@${record.createdAt.millisecondsSinceEpoch}';

  Future<HistoryRelinkResult> _run(HistoryDb db) async {
    final locator = GalleryLocatorService.instance;
    final prefs = await SharedPreferences.getInstance();
    final done = (prefs.getStringList(checkedKey) ?? const <String>[]).toSet();
    final busy = {
      for (final b in await DownloadManager.instance.liveBatches(readOnly: true))
        if (!b.isTerminal) b.postId,
    };
    final affected = [
      for (final r in await db.recordsWithoutFiles())
        if (!busy.contains(r.postId) && !done.contains(_checkId(r))) r,
    ];
    if (affected.isEmpty || !locator.hasAccess) {
      return (
        checked: affected.length,
        repaired: 0,
        files: 0,
        unmatched: affected.length,
        readFailures: 0,
      );
    }
    await locator.scanAlbum();

    // A file another post already links is spoken for.
    final linked = {
      for (final r in await db.getAllActiveForBackup())
        for (final f in r.files) f.mediaId,
    };
    final byPostId = <String, List<HistoryRecord>>{};
    for (final r in affected) {
      byPostId.putIfAbsent(r.postId, () => []).add(r);
    }
    final found = <int, Map<(int, bool), _Match>>{};
    var readFailures = 0;
    for (final asset in locator.getScannedAssets()) {
      if (linked.contains(asset.id)) continue;
      final isImage = asset.type == AssetType.image;
      if (!isImage && asset.type != AssetType.video) continue;
      final XmpProvenance? prov;
      try {
        prov = await (provenanceForTesting ?? locator.readAlbumProvenance)(asset);
      } catch (_) {
        readFailures++;
        continue;
      }
      final platform = prov?.platform;
      final index = prov?.itemIndex;
      if (prov == null || platform == null || index == null || index < 1) {
        continue;
      }
      for (final record in byPostId[prov.sourceId] ?? const <HistoryRecord>[]) {
        if (!SiteRegistry.current.sameSite(platform, record.platform) ||
            !_fitsItem(record, index, isImage: isImage)) {
          continue;
        }
        final slot = found.putIfAbsent(record.id!, () => {});
        final other = slot[(index, isImage)];
        // Copies of one item: the first one saved stands for it, as in a
        // history rebuild.
        if (other == null ||
            prov.capturedAt.isBefore(other.provenance.capturedAt)) {
          slot[(index, isImage)] = _Match(asset, prov);
        }
      }
    }

    var repaired = 0;
    var files = 0;
    final complete = locator.indexComplete && readFailures == 0;
    for (final record in affected) {
      final rows = <HistoryFile>[];
      for (final MapEntry(key: (index, isImage), value: match)
          in (found[record.id] ?? const <(int, bool), _Match>{}).entries) {
        if (!await locator.isPresent(match.asset.id)) continue;
        rows.add(
          HistoryFile(
            filename: match.asset.title ?? '',
            savedAt: match.provenance.capturedAt.millisecondsSinceEpoch,
            mediaId: match.asset.id,
            itemIndex: index,
            isImage: isImage,
            assetId: match.provenance.assetId,
            itemCount: match.provenance.itemCount,
            capturedBy: match.provenance.capturedBy,
            pairId: match.provenance.pairId,
            relativePath: await locator.getRelativePath(match.asset),
            status: FileStatus.found,
          ),
        );
      }
      if (rows.isNotEmpty && await db.relinkMissingFiles(record.id!, rows)) {
        repaired++;
        files += rows.length;
      } else if (complete && rows.isEmpty) {
        done.add(_checkId(record));
      }
    }
    await prefs.setStringList(checkedKey, done.toList());
    return (
      checked: affected.length,
      repaired: repaired,
      files: files,
      unmatched: affected.length - repaired,
      readFailures: readFailures,
    );
  }

  /// Whether item [index] of the post can be a file of this kind. A post
  /// without a stored item list cannot contradict the provenance.
  static bool _fitsItem(
    HistoryRecord record,
    int index, {
    required bool isImage,
  }) {
    final json = record.itemsJson;
    if (json == null || json.isEmpty) return true;
    try {
      final items = jsonDecode(json);
      if (items is! List || items.isEmpty) return true;
      if (index > items.length) return false;
      final item = items[index - 1];
      final type = item is Map ? item['type'] : null;
      return switch (type) {
        'live' => true,
        'video' => !isImage,
        _ => isImage,
      };
    } on FormatException {
      return true;
    }
  }
}

class _Match {
  const _Match(this.asset, this.provenance);
  final AssetEntity asset;
  final XmpProvenance provenance;
}
