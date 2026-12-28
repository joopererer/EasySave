import 'dart:async';

import 'package:flutter/material.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:photo_manager_image_provider/photo_manager_image_provider.dart';

import '../core/dev_log.dart';
import '../services/free_space_service.dart';
import '../services/history_db.dart';
import '../services/gallery_locator_service.dart';
import '../widgets/free_space_sheet.dart';

String formatFreeSpaceGb(int bytes) {
  if (bytes <= 0) return '0.00 GB';
  return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
}

String _formatItemSize(int bytes) {
  if (bytes <= 0) return '0 MB';
  const gb = 1024 * 1024 * 1024;
  if (bytes >= gb) {
    return '${(bytes / gb).toStringAsFixed(2)} GB';
  }
  return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
}

String _platformDisplayName(String platform) => switch (platform.toLowerCase()) {
  'xhs' || 'xiaohongshu' => '小红书',
  'instagram' || 'ig' => 'Instagram',
  'tiktok' => 'TikTok',
  'youtube' || 'yt' => 'YouTube',
  'weibo' => '微博',
  'bilibili' || 'bili' => '哔哩哔哩',
  'douyin' => '抖音',
  'twitter' || 'x' => 'X',
  _ => platform,
};

/// Batch free-space management page (`我的 → 云备份 → 释放空间`).
class FreeSpacePage extends StatefulWidget {
  const FreeSpacePage({
    super.key,
    this.scanCandidatesOverride,
    this.runFreeSpaceOverride,
    this.onConfigureAutoFree,
  });
  final VoidCallback? onConfigureAutoFree;

  final Future<FreeSpaceCandidateScanResult> Function(
    FreeSpaceFilterCriteria criteria,
    FreeSpaceSortOrder sortOrder,
  )?
  scanCandidatesOverride;

  final Future<FreeSpaceResult?> Function(
    BuildContext context, {
    required List<FreeSpaceCandidatePost> selectedPosts,
    required int totalFiles,
    required int totalBytes,
  })?
  runFreeSpaceOverride;

  @override
  State<FreeSpacePage> createState() => _FreeSpacePageState();
}

class _FreeSpacePageState extends State<FreeSpacePage> {
  FreeSpaceFilterCriteria _criteria = const FreeSpaceFilterCriteria();
  FreeSpaceSortOrder _sortOrder = FreeSpaceSortOrder.sizeDesc;

  bool _loading = true;
  bool _running = false;
  FreeSpaceCandidateScanResult? _scanResult;
  final Set<int> _selectedRecordIds = <int>{};
  int _scanGeneration = 0;

  @override
  void initState() {
    super.initState();
    unawaited(_reloadCandidates(resetSelection: true));
  }

  Future<void> _reloadCandidates({bool resetSelection = false}) async {
    final gen = ++_scanGeneration;
    setState(() => _loading = true);
    try {
      final res =
          await (widget.scanCandidatesOverride?.call(_criteria, _sortOrder) ??
              FreeSpaceService.instance.scanCandidates(
                criteria: _criteria,
                sortOrder: _sortOrder,
              ));
      if (!mounted || gen != _scanGeneration) return;
      final availableIds = <int>{
        for (final p in res.posts)
          if (p.record.id != null) p.record.id!,
      };
      setState(() {
        _scanResult = res;
        _loading = false;
        if (resetSelection) {
          _selectedRecordIds
            ..clear()
            ..addAll(availableIds);
        } else {
          _selectedRecordIds.retainAll(availableIds);
          if (_selectedRecordIds.isEmpty && availableIds.isNotEmpty) {
            _selectedRecordIds.addAll(availableIds);
          }
        }
      });
    } catch (_) {
      if (!mounted || gen != _scanGeneration) return;
      setState(() => _loading = false);
    }
  }

  List<FreeSpaceCandidatePost> get _posts => _scanResult?.posts ?? const [];

  List<FreeSpaceCandidatePost> get _selectedPosts => [
    for (final p in _posts)
      if (p.record.id != null && _selectedRecordIds.contains(p.record.id)) p,
  ];

  int get _selectedBytes =>
      _selectedPosts.fold<int>(0, (sum, p) => sum + p.totalBytes);

  int get _selectedFileCount =>
      _selectedPosts.fold<int>(0, (sum, p) => sum + p.fileCount);

  void _selectAll() {
    setState(() {
      _selectedRecordIds
        ..clear()
        ..addAll(
          _posts.map((p) => p.record.id).whereType<int>(),
        );
    });
  }

  void _deselectAll() {
    setState(() => _selectedRecordIds.clear());
  }

  Future<void> _executeFreeSpace() async {
    final selected = _selectedPosts;
    if (selected.isEmpty || _running) return;
    final totalFiles = _selectedFileCount;
    final totalBytes = _selectedBytes;
    setState(() => _running = true);
    try {
      if (widget.runFreeSpaceOverride != null) {
        await widget.runFreeSpaceOverride!(
          context,
          selectedPosts: selected,
          totalFiles: totalFiles,
          totalBytes: totalBytes,
        );
      } else {
        final byRecordId = <int, Set<int>>{
          for (final p in selected)
            if (p.record.id != null)
              p.record.id!: {for (final i in p.items) i.itemIndex},
        };
        var favoriteItems = 0;
        try {
          final favorites = await (await HistoryDb.instance())
              .favoritePostKeys();
          for (final p in selected) {
            if (favorites.contains(p.record.postKey)) {
              favoriteItems += p.itemCount;
            }
          }
        } catch (error) {
          DevLog.write('FREE', 'read favourites: ${error.runtimeType}');
        }
        if (!mounted) return;
        await runFreeSpaceUiFlow(
          context,
          favoriteItems: favoriteItems,
          records: [for (final p in selected) p.record],
          fileCount: totalFiles,
          estimatedBytes: totalBytes,
          onlyItemIndicesByRecordId: byRecordId,
        );
      }
      if (!mounted) return;
      await _reloadCandidates(resetSelection: true);
    } finally {
      if (mounted) {
        setState(() => _running = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final res = _scanResult;
    final totalItems = res?.totalItems ?? 0;
    final totalBytes = res?.totalBytes ?? 0;
    final cumulativeFreedBytes = res?.cumulativeFreedBytes ?? 0;
    final platforms = res?.allPlatforms ?? const <String>[];
    final posts = _posts;
    final selectedBytes = _selectedBytes;
    final allSelected =
        posts.isNotEmpty && _selectedRecordIds.length == posts.length;

    return Scaffold(
      appBar: AppBar(
        title: const Text('释放空间'),
        actions: [
          if (widget.onConfigureAutoFree != null)
            IconButton(
              tooltip: '配置自动释放提醒',
              icon: const Icon(Icons.settings_outlined),
              onPressed: widget.onConfigureAutoFree,
            ),
          if (posts.isNotEmpty)
            TextButton(
              key: const Key('free_space_select_toggle'),
              onPressed: allSelected ? _deselectAll : _selectAll,
              child: Text(allSelected ? '取消全选' : '全选'),
            ),
        ],
      ),
      body: Column(
        children: [
          // Top summary header
          Container(
            width: double.infinity,
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
            color: Theme.of(context).colorScheme.surfaceContainerLow,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '可释放 $totalItems 项，共 ${formatFreeSpaceGb(totalBytes)}',
                  key: const Key('free_space_summary_available'),
                  style: Theme.of(context).textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  '累计已释放 ${formatFreeSpaceGb(cumulativeFreedBytes)}',
                  key: const Key('free_space_summary_cumulative'),
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),

          // Filter & sort bar
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  _FilterDropdown<FreeSpaceTimeFilter>(
                    key: const Key('free_space_time_filter'),
                    value: _criteria.timeFilter,
                    items: FreeSpaceTimeFilter.values,
                    labelOf: (v) => v.label,
                    onChanged: (v) {
                      setState(() {
                        _criteria = _criteria.copyWith(timeFilter: v);
                      });
                      unawaited(_reloadCandidates(resetSelection: true));
                    },
                  ),
                  const SizedBox(width: 8),
                  _FilterDropdown<String?>(
                    key: const Key('free_space_platform_filter'),
                    value: _criteria.platform,
                    items: [null, ...platforms],
                    labelOf: (v) =>
                        v == null ? '全部平台' : _platformDisplayName(v),
                    onChanged: (v) {
                      setState(() {
                        _criteria = v == null
                            ? _criteria.copyWith(clearPlatform: true)
                            : _criteria.copyWith(platform: v);
                      });
                      unawaited(_reloadCandidates(resetSelection: true));
                    },
                  ),
                  const SizedBox(width: 8),
                  _FilterDropdown<FreeSpaceMediaTypeFilter>(
                    key: const Key('free_space_type_filter'),
                    value: _criteria.mediaType,
                    items: FreeSpaceMediaTypeFilter.values,
                    labelOf: (v) => v.label,
                    onChanged: (v) {
                      setState(() {
                        _criteria = _criteria.copyWith(mediaType: v);
                      });
                      unawaited(_reloadCandidates(resetSelection: true));
                    },
                  ),
                  const SizedBox(width: 8),
                  _FilterDropdown<FreeSpaceSortOrder>(
                    key: const Key('free_space_sort_order'),
                    value: _sortOrder,
                    items: FreeSpaceSortOrder.values,
                    labelOf: (v) => v.label,
                    onChanged: (v) {
                      setState(() => _sortOrder = v);
                      unawaited(_reloadCandidates(resetSelection: false));
                    },
                  ),
                ],
              ),
            ),
          ),
          const Divider(height: 1),

          // Post list
          Expanded(
            child: _loading && res == null
                ? const Center(child: CircularProgressIndicator())
                : posts.isEmpty
                ? const Center(
                    child: Padding(
                      padding: EdgeInsets.all(24),
                      child: Text(
                        '没有符合条件的可释放文件',
                        style: TextStyle(color: Colors.grey),
                      ),
                    ),
                  )
                : ListView.separated(
                    itemCount: posts.length,
                    separatorBuilder: (_, _) => const Divider(height: 1),
                    itemBuilder: (context, index) {
                      final post = posts[index];
                      final rid = post.record.id;
                      final checked =
                          rid != null && _selectedRecordIds.contains(rid);
                      final title = (post.record.title ?? '').trim().isNotEmpty
                          ? post.record.title!.trim()
                          : post.record.postUrl;
                      return CheckboxListTile(
                        key: ValueKey('free_space_post_${rid ?? index}'),
                        value: checked,
                        onChanged: rid == null
                            ? null
                            : (val) {
                                setState(() {
                                  if (val == true) {
                                    _selectedRecordIds.add(rid);
                                  } else {
                                    _selectedRecordIds.remove(rid);
                                  }
                                });
                              },
                        secondary: _CandidateThumb(post: post),
                        title: Text(
                          title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        subtitle: Text(
                          '${_platformDisplayName(post.record.platform)} · ${post.itemCount} 项 · ${_formatItemSize(post.totalBytes)}',
                        ),
                      );
                    },
                  ),
          ),
        ],
      ),
      bottomNavigationBar: SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
          child: FilledButton(
            key: const Key('free_space_submit_btn'),
            onPressed: (_selectedPosts.isEmpty || _running)
                ? null
                : _executeFreeSpace,
            child: Text('释放 ${formatFreeSpaceGb(selectedBytes)}'),
          ),
        ),
      ),
    );
  }
}

class _FilterDropdown<T> extends StatelessWidget {
  const _FilterDropdown({
    super.key,
    required this.value,
    required this.items,
    required this.labelOf,
    required this.onChanged,
  });

  final T value;
  final List<T> items;
  final String Function(T) labelOf;
  final ValueChanged<T> onChanged;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10),
      decoration: BoxDecoration(
        border: Border.all(
          color: Theme.of(context).colorScheme.outlineVariant,
        ),
        borderRadius: BorderRadius.circular(20),
      ),
      child: DropdownButtonHideUnderline(
        child: DropdownButton<T>(
          value: items.contains(value) ? value : items.first,
          isDense: true,
          items: [
            for (final item in items)
              DropdownMenuItem<T>(
                value: item,
                child: Text(
                  labelOf(item),
                  style: const TextStyle(fontSize: 13),
                ),
              ),
          ],
          onChanged: (v) {
            if (v != null || items.contains(null)) {
              onChanged(v as T);
            }
          },
        ),
      ),
    );
  }
}

class _CandidateThumb extends StatelessWidget {
  const _CandidateThumb({required this.post});

  final FreeSpaceCandidatePost post;

  @override
  Widget build(BuildContext context) {
    final firstItem = post.items.isNotEmpty ? post.items.first : null;
    final mediaId = firstItem?.coverFile.mediaId;
    final asset = mediaId == null
        ? null
        : GalleryLocatorService.instance.getAssetById(mediaId);
    return ClipRRect(
      borderRadius: BorderRadius.circular(6),
      child: SizedBox(
        width: 48,
        height: 48,
        child: asset != null
            ? AssetEntityImage(
                asset,
                isOriginal: false,
                thumbnailSize: const ThumbnailSize.square(120),
                fit: BoxFit.cover,
              )
            : Container(
                color: Theme.of(context).colorScheme.surfaceContainerHighest,
                child: Icon(
                  firstItem?.isVideo == true
                      ? Icons.videocam_outlined
                      : Icons.photo_outlined,
                  size: 22,
                ),
              ),
      ),
    );
  }
}
