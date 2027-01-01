import 'dart:async';

import 'package:flutter/material.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:photo_manager_image_provider/photo_manager_image_provider.dart';

import '../services/free_space_service.dart';
import '../services/history_db.dart';

/// User-facing explanation for each [FreeSpaceSkipReason].
String freeSpaceSkipReasonLabel(String reason, {bool requeued = false}) {
  final suffix = requeued ? '并重新备份' : '';
  return switch (reason) {
    FreeSpaceSkipReason.cloudTrashed => '云端备份已移入回收站，已保留本机文件$suffix',
    FreeSpaceSkipReason.cloudNotFound => '暂时无法找到云端备份，已保留本机文件$suffix',
    FreeSpaceSkipReason.notBackedUp => '尚未备份到 Google Drive',
    FreeSpaceSkipReason.pendingCheck => '正在与云端文件核对，完成后可释放',
    FreeSpaceSkipReason.sizeMismatch ||
    FreeSpaceSkipReason.md5Mismatch =>
      '本机文件与云端备份不一致，已保留本机文件',
    FreeSpaceSkipReason.md5Unavailable => '无法校验文件完整性',
    FreeSpaceSkipReason.livePairIncomplete => '实况照片的部分文件尚未备份',
    FreeSpaceSkipReason.thumbFailed => '无法生成预览图',
    FreeSpaceSkipReason.transferInProgress => '文件正在上传或下载',
    FreeSpaceSkipReason.cloudError => '暂时无法连接 Google Drive，请稍后重试',
    FreeSpaceSkipReason.groupBlocked => '同组受阻',
    FreeSpaceSkipReason.albumUnknown => '无法确认相册状态',
    FreeSpaceSkipReason.notAttempted => '未执行',
    FreeSpaceSkipReason.userCancelled => '已取消',
    FreeSpaceSkipReason.stillPresent => '系统未删除该文件',
    FreeSpaceSkipReason.notFoundInAlbum => '相册中未找到该文件',
    _ => '未能释放该文件',
  };
}

Iterable<String> _summaryLines(FreeSpaceSummary summary) sync* {
  final unbacked = summary.postsFor(FreeSpaceSkipReason.notBackedUp);
  if (unbacked > 0) yield '$unbacked 个帖子还没备份';
  final groups = summary.incompleteLiveGroupCount;
  if (groups > 0) yield '$groups 组实况照片不完整';
  const labels = {
    FreeSpaceSkipReason.notFoundInAlbum: '已不在相册',
    FreeSpaceSkipReason.albumUnknown: '无法确认相册状态',
    FreeSpaceSkipReason.md5Mismatch: '本地与云端不一致',
    FreeSpaceSkipReason.userCancelled: '已取消或未执行',
    FreeSpaceSkipReason.transferInProgress: '正在上传或下载',
    FreeSpaceSkipReason.pendingCheck: '正在与云端核对',
    FreeSpaceSkipReason.cloudError: '无法确认云端状态',
    FreeSpaceSkipReason.md5Unavailable: '无法校验文件完整性',
    FreeSpaceSkipReason.thumbFailed: '无法生成预览图',
    FreeSpaceSkipReason.stillPresent: '仍在相册中',
  };
  for (final entry in labels.entries) {
    final count = summary.fileCounts[entry.key] ?? 0;
    if (count > 0) yield '$count 个文件${entry.value}';
  }
}

String formatFreeSpaceMb(int bytes) {
  if (bytes <= 0) return '0.00';
  return (bytes / (1024 * 1024)).toStringAsFixed(2);
}

String freeSpaceProgressLabel(FreeSpaceProgress progress) {
  switch (progress.phase) {
    case FreeSpacePhase.checkingSupport:
    case FreeSpacePhase.collectingCandidates:
      return '正在准备校验...';
    case FreeSpacePhase.verifyingCloud:
      if (progress.total > 0) {
        return '校验云端备份 ${progress.processed}/${progress.total}';
      }
      return '正在校验云端备份...';
    case FreeSpacePhase.computingMd5:
      if (progress.total > 0) {
        return '校验文件完整性 ${progress.processed}/${progress.total}';
      }
      return '正在校验文件完整性...';
    case FreeSpacePhase.generatingThumbs:
      return '正在生成本地预览图...';
    case FreeSpacePhase.deletingBatch:
      if (progress.totalBatches > 1) {
        return '系统删除确认（第 ${progress.currentBatch}/${progress.totalBatches} 批）';
      }
      return '正在请求系统删除...';
    case FreeSpacePhase.rescanning:
      if (progress.totalBatches > 1) {
        return '正在确认删除结果（第 ${progress.currentBatch}/${progress.totalBatches} 批）';
      }
      return '正在确认删除结果...';
    case FreeSpacePhase.done:
      return '完成';
  }
}

bool canCancelFreeSpacePhase(FreeSpacePhase phase) {
  return switch (phase) {
    FreeSpacePhase.checkingSupport ||
    FreeSpacePhase.collectingCandidates ||
    FreeSpacePhase.verifyingCloud ||
    FreeSpacePhase.computingMd5 ||
    FreeSpacePhase.generatingThumbs =>
      true,
    FreeSpacePhase.deletingBatch ||
    FreeSpacePhase.rescanning ||
    FreeSpacePhase.done =>
      false,
  };
}

/// Confirmation dialog shown before running [FreeSpaceService.freeSpaceForRecords].
Future<bool> showFreeSpaceConfirmDialog(
  BuildContext context, {
  required int fileCount,
  required int estimatedBytes,
  String? partialNotice,
  int favoriteFiles = 0,
}) async {
  final mb = formatFreeSpaceMb(estimatedBytes);
  final leadText = (partialNotice != null && partialNotice.isNotEmpty)
      ? partialNotice
      : '将从手机相册删除 $fileCount 个文件（约 $mb MB），Google Drive 中的备份会保留；';
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: const Text('释放手机空间'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(leadText),
          if (favoriteFiles > 0) ...[
            const SizedBox(height: 8),
            Text(
              '其中 $favoriteFiles 个文件属于已收藏的帖子',
              key: const Key('free_space_favorite_notice'),
              style: const TextStyle(fontWeight: FontWeight.w600),
            ),
          ],
          if (partialNotice != null && partialNotice.isNotEmpty) ...[
            const SizedBox(height: 8),
            const Text('Google Drive 中的备份会保留；'),
          ],
          const SizedBox(height: 8),
          const Text('帖子仍会显示在已保存页，标为"仅在云端"，随时可以下载回来；'),
          const SizedBox(height: 8),
          const Text('注意：如果之后在 Google Drive 中删除这些备份，就只能从原帖重新下载；'),
          const SizedBox(height: 8),
          const Text(
            '部分手机（如小米）会把删除的文件暂存在系统相册的"最近删除"中，需要清空后才能真正释放空间。',
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(ctx, false),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(ctx, true),
          child: const Text('释放'),
        ),
      ],
    ),
  );
  return confirmed == true;
}

typedef FreeSpaceRunner = Future<FreeSpaceResult> Function(
  List<HistoryRecord> records, {
  Set<int>? onlyItemIndices,
  FreeSpaceCancelToken? cancelToken,
  void Function(FreeSpaceProgress progress)? onProgress,
});

/// Runs the confirmation → progress (cancellable during verification) → result
/// flow for [records]. Returns the [FreeSpaceResult] if executed, or `null`
/// if cancelled at the confirmation dialog.
Future<FreeSpaceResult?> runFreeSpaceUiFlow(
  BuildContext context, {
  required List<HistoryRecord> records,
  required int fileCount,
  required int estimatedBytes,
  String? partialNotice,
  int favoriteFiles = 0,
  Set<int>? onlyItemIndices,
  Map<int, Set<int>>? onlyItemIndicesByRecordId,
  FreeSpaceRunner? runner,
  Future<void> Function()? onUpdated,
  Widget Function(HistoryFile? file)? skippedThumbBuilder,
}) async {
  if (fileCount <= 0 || records.isEmpty) return null;
  final confirmed = await showFreeSpaceConfirmDialog(
    context,
    fileCount: fileCount,
    estimatedBytes: estimatedBytes,
    partialNotice: partialNotice,
    favoriteFiles: favoriteFiles,
  );
  if (!confirmed || !context.mounted) return null;

  final cancelToken = FreeSpaceCancelToken();
  final progressNotifier = ValueNotifier<FreeSpaceProgress>(
    const FreeSpaceProgress(phase: FreeSpacePhase.checkingSupport),
  );

  var dialogOpen = true;
  unawaited(
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => _FreeSpaceProgressDialog(
        progress: progressNotifier,
        onCancel: () => cancelToken.cancel(),
      ),
    ).whenComplete(() {
      dialogOpen = false;
    }),
  );

  FreeSpaceResult res;
  try {
    void updateProgress(FreeSpaceProgress p) {
      if (!progressNotifier.value.phase.index.isNaN) {
        progressNotifier.value = p;
      }
    }

    res = runner != null
        ? await runner(
            records,
            onlyItemIndices: onlyItemIndices,
            cancelToken: cancelToken,
            onProgress: updateProgress,
          )
        : await FreeSpaceService.instance.freeSpaceForRecords(
            records,
            onlyItemIndices: onlyItemIndices,
            onlyItemIndicesByRecordId: onlyItemIndicesByRecordId,
            cancelToken: cancelToken,
            onProgress: updateProgress,
          );
  } finally {
    if (dialogOpen && context.mounted) {
      Navigator.of(context, rootNavigator: true).pop();
    }
    progressNotifier.dispose();
  }

  if (onUpdated != null) {
    try {
      await onUpdated();
    } catch (_) {}
  }

  if (!context.mounted) return res;

  if (res.unsupportedPlatform) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(res.message ?? '系统版本不支持')),
    );
    return res;
  }

  if (res.cancelled && res.freedCount == 0 && res.skippedCount == 0) {
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('已取消释放')),
    );
    return res;
  }

  await showFreeSpaceResultSheet(
    context,
    result: res,
    records: records,
    skippedThumbBuilder: skippedThumbBuilder,
  );
  return res;
}

class _FreeSpaceProgressDialog extends StatefulWidget {
  const _FreeSpaceProgressDialog({
    required this.progress,
    required this.onCancel,
  });

  final ValueNotifier<FreeSpaceProgress> progress;
  final VoidCallback onCancel;

  @override
  State<_FreeSpaceProgressDialog> createState() =>
      _FreeSpaceProgressDialogState();
}

class _FreeSpaceProgressDialogState extends State<_FreeSpaceProgressDialog> {
  bool _cancelling = false;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<FreeSpaceProgress>(
      valueListenable: widget.progress,
      builder: (ctx, progress, _) {
        final cancellable = canCancelFreeSpacePhase(progress.phase);
        final label = _cancelling && cancellable
            ? '正在取消...'
            : freeSpaceProgressLabel(progress);
        return AlertDialog(
          title: const Text('释放手机空间'),
          content: Row(
            children: [
              const SizedBox(
                width: 24,
                height: 24,
                child: CircularProgressIndicator(strokeWidth: 2.5),
              ),
              const SizedBox(width: 16),
              Expanded(child: Text(label)),
            ],
          ),
          actions: [
            if (cancellable)
              TextButton(
                onPressed: _cancelling
                    ? null
                    : () {
                        setState(() => _cancelling = true);
                        widget.onCancel();
                      },
                child: const Text('取消'),
              ),
          ],
        );
      },
    );
  }
}

Future<void> showFreeSpaceResultSheet(
  BuildContext context, {
  required FreeSpaceResult result,
  required List<HistoryRecord> records,
  Widget Function(HistoryFile? file)? skippedThumbBuilder,
}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (ctx) => FreeSpaceResultSheet(
      result: result,
      records: records,
      skippedThumbBuilder: skippedThumbBuilder,
    ),
  );
}

class FreeSpaceResultSheet extends StatelessWidget {
  const FreeSpaceResultSheet({
    super.key,
    required this.result,
    required this.records,
    this.skippedThumbBuilder,
  });

  final FreeSpaceResult result;
  final List<HistoryRecord> records;
  final Widget Function(HistoryFile? file)? skippedThumbBuilder;

  Map<String, HistoryFile> _buildFileLookup() {
    final map = <String, HistoryFile>{};
    for (final r in records) {
      final rid = r.id ?? 0;
      for (final f in r.files) {
        map['$rid:${f.itemIndex}_${f.isImage}'] = f;
      }
    }
    return map;
  }

  @override
  Widget build(BuildContext context) {
    final mb = formatFreeSpaceMb(result.freedBytes);
    final summary = result.summary;
    final skipped = result.fileOutcomes.where((o) => !o.freed).toList();
    final fileLookup = _buildFileLookup();
    final scheme = Theme.of(context).colorScheme;

    return SafeArea(
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.of(context).size.height * 0.75,
        ),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 4, 20, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                '已释放 ${result.freedCount} 个文件，节省 $mb MB',
                style: Theme.of(context).textTheme.titleMedium?.copyWith(
                  fontWeight: FontWeight.w600,
                ),
              ),
              if (result.totalBatches > 1) ...[
                const SizedBox(height: 4),
                Text(
                  '共 ${result.totalBatches} 批，已完成 ${result.completedBatches} 批',
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ],
              if (result.freedCount > 0) ...[
                const SizedBox(height: 12),
                Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: scheme.surfaceContainerHighest.withValues(alpha: 0.6),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Text(
                    '部分手机（如小米）会把删除的文件暂存在系统相册的"最近删除"中，清空后即可真正释放空间。',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ),
              ],
              if (skipped.isNotEmpty) ...[
                const SizedBox(height: 12),
                Flexible(
                  child: SingleChildScrollView(
                    child: ExpansionTile(
                      tilePadding: EdgeInsets.zero,
                      childrenPadding: const EdgeInsets.only(bottom: 8),
                      title: Text('${summary.blockedPostCount} 个帖子有项目未释放'),
                      subtitle: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          for (final line in _summaryLines(summary)) Text(line),
                        ],
                      ),
                      children: [
                        for (final outcome in skipped)
                          _SkippedOutcomeTile(
                            outcome: outcome,
                            requeued: result.requeuedAssetIds.contains(outcome.assetId),
                            file:
                                fileLookup['${outcome.recordId}:${outcome.fileKey}'],
                            thumbBuilder: skippedThumbBuilder,
                          ),
                      ],
                    ),
                  ),
                ),
              ],
              const SizedBox(height: 12),
              FilledButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('完成'),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _SkippedOutcomeTile extends StatelessWidget {
  const _SkippedOutcomeTile({
    required this.outcome,
    required this.requeued,
    required this.file,
    this.thumbBuilder,
  });

  final FreeSpaceFileOutcome outcome;
  final bool requeued;
  final HistoryFile? file;
  final Widget Function(HistoryFile? file)? thumbBuilder;

  @override
  Widget build(BuildContext context) {
    final reasonText = freeSpaceSkipReasonLabel(
      outcome.skipReason ?? '',
      requeued: requeued,
    );
    final filename = file?.filename;
    return ListTile(
      contentPadding: EdgeInsets.zero,
      leading: SizedBox(
        width: 44,
        height: 44,
        child: ClipRRect(
          borderRadius: BorderRadius.circular(6),
          child: thumbBuilder != null
              ? thumbBuilder!(file)
              : _SkippedFileThumb(file: file),
        ),
      ),
      title: Text(reasonText, style: const TextStyle(fontSize: 13)),
      subtitle: (filename != null && filename.isNotEmpty)
          ? Text(
              filename,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 11),
            )
          : null,
    );
  }
}

class _SkippedFileThumb extends StatefulWidget {
  const _SkippedFileThumb({required this.file});

  final HistoryFile? file;

  @override
  State<_SkippedFileThumb> createState() => _SkippedFileThumbState();
}

class _SkippedFileThumbState extends State<_SkippedFileThumb> {
  Future<AssetEntity?>? _future;

  @override
  void initState() {
    super.initState();
    final mediaId = widget.file?.mediaId?.trim() ?? '';
    if (mediaId.isNotEmpty) {
      _future = AssetEntity.fromId(mediaId).catchError((_) => null);
    }
  }

  @override
  Widget build(BuildContext context) {
    final isImage = widget.file?.isImage ?? true;
    final placeholder = Container(
      color: Theme.of(context).colorScheme.surfaceContainerHighest,
      alignment: Alignment.center,
      child: Icon(
        isImage ? Icons.image_outlined : Icons.videocam_outlined,
        size: 20,
      ),
    );
    final future = _future;
    if (future == null) return placeholder;
    return FutureBuilder<AssetEntity?>(
      future: future,
      builder: (ctx, snap) {
        final entity = snap.data;
        if (entity == null) return placeholder;
        return Image(
          image: AssetEntityImageProvider(
            entity,
            isOriginal: false,
            thumbnailSize: const ThumbnailSize.square(120),
          ),
          fit: BoxFit.cover,
          errorBuilder: (_, _, _) => placeholder,
        );
      },
    );
  }
}
