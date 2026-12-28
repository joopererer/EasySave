import 'package:flutter/material.dart';

enum HistorySelectionActionKind {
  download,
  share,
  backup,
  freeSpace,
  redownload,
  recoverDeleted,
  favorite,
  tag,
  delete,
}

/// The icon of a multi-select action.
IconData historySelectionActionIcon(HistorySelectionActionKind kind) =>
    switch (kind) {
      HistorySelectionActionKind.download => Icons.cloud_download_outlined,
      HistorySelectionActionKind.share => Icons.share,
      HistorySelectionActionKind.backup => Icons.cloud_upload_outlined,
      HistorySelectionActionKind.freeSpace => Icons.cleaning_services_outlined,
      HistorySelectionActionKind.redownload => Icons.refresh,
      HistorySelectionActionKind.recoverDeleted =>
        Icons.restore_from_trash_outlined,
      HistorySelectionActionKind.favorite => Icons.star_outline_rounded,
      HistorySelectionActionKind.tag => Icons.label_outline,
      HistorySelectionActionKind.delete => Icons.delete_outline,
    };

String historySelectionActionLabel(HistorySelectionActionKind kind) =>
    switch (kind) {
      HistorySelectionActionKind.share => '分享',
      HistorySelectionActionKind.backup => '备份',
      HistorySelectionActionKind.freeSpace => '释放',
      HistorySelectionActionKind.download => '下载到本机',
      HistorySelectionActionKind.redownload => '重下',
      HistorySelectionActionKind.recoverDeleted => '找回',
      HistorySelectionActionKind.favorite => '收藏',
      HistorySelectionActionKind.tag => '标签',
      HistorySelectionActionKind.delete => '删除',
    };

/// One action item computed by [HistorySelectionModel] and shared across all
/// multi-select bar schemes.
@immutable
class HistorySelectionActionItem {
  const HistorySelectionActionItem({
    required this.kind,
    required this.label,
    required this.icon,
    required this.targetIndices,
    required this.badgeCount,
    required this.enabled,
    required this.availabilitySummary,
  });

  final HistorySelectionActionKind kind;
  final String label;
  final IconData icon;
  final List<int> targetIndices;
  final int? badgeCount;
  final bool enabled;
  final String availabilitySummary;

  int get applicableCount => targetIndices.length;

  String get displayLabel => label;
}

/// Single source of truth for multi-select action applicability, badges, and
/// global ordering across all selection bar schemes.
@immutable
class HistorySelectionModel {
  const HistorySelectionModel({
    required this.totalSelectedCount,
    required this.postMode,
    required this.showDeleted,
    required this.allActions,
  });

  /// 收藏 comes right before 标签, in models that were told about favourites.
  static const List<HistorySelectionActionKind> globalOrder = [
    HistorySelectionActionKind.share,
    HistorySelectionActionKind.backup,
    HistorySelectionActionKind.freeSpace,
    HistorySelectionActionKind.download,
    HistorySelectionActionKind.redownload,
    HistorySelectionActionKind.recoverDeleted,
    HistorySelectionActionKind.tag,
    HistorySelectionActionKind.delete,
  ];

  final int totalSelectedCount;
  final bool postMode;
  final bool showDeleted;
  final List<HistorySelectionActionItem> allActions;

  List<HistorySelectionActionItem> get enabledActions =>
      allActions.where((a) => a.enabled).toList(growable: false);

  factory HistorySelectionModel.fromIndices({
    required int totalSelectedCount,
    required bool postMode,
    required bool showDeleted,
    required List<int> shareIndices,
    required List<int> backupIndices,
    required List<int> freeSpaceIndices,
    required List<int> downloadIndices,
    required List<int> redownloadIndices,
    required List<int> recoverDeletedIndices,
    List<int>? tagPostIndices,
    /// The posts the favourite action applies to; null leaves it out.
    List<int>? favoriteIndices,
    /// Every selected post is a favourite: the action removes the mark.
    bool allFavorite = false,
  }) {
    if (totalSelectedCount <= 0) {
      return HistorySelectionModel(
        totalSelectedCount: 0,
        postMode: postMode,
        showDeleted: showDeleted,
        allActions: const [],
      );
    }

    int? partialBadge(int count) =>
        (count <= 0 || count == totalSelectedCount) ? null : count;

    String summary(int count) => postMode ? '$count 个帖子可用' : '$count 项可用';

    final allIndices = List<int>.unmodifiable(
      List.generate(totalSelectedCount, (i) => i),
    );

    HistorySelectionActionItem buildItem(
      HistorySelectionActionKind kind,
      List<int> indices, {
      bool? enabledOverride,
      int? Function(int count)? badgeOverride,
      bool countPosts = false,
      String? label,
      IconData? icon,
    }) {
      final frozen = List<int>.unmodifiable(indices);
      final count = frozen.length;
      final enabled = enabledOverride ?? count > 0;
      return HistorySelectionActionItem(
        kind: kind,
        label: label ?? historySelectionActionLabel(kind),
        icon: icon ?? historySelectionActionIcon(kind),
        targetIndices: frozen,
        badgeCount: badgeOverride != null
            ? badgeOverride(count)
            : partialBadge(count),
        enabled: enabled,
        availabilitySummary: countPosts ? '$count 个帖子' : summary(count),
      );
    }

    final items = <HistorySelectionActionItem>[
      buildItem(HistorySelectionActionKind.share, shareIndices),
      buildItem(
        HistorySelectionActionKind.backup,
        postMode ? backupIndices : const [],
        enabledOverride: postMode && backupIndices.isNotEmpty,
        badgeOverride: postMode ? null : (_) => null,
      ),
      buildItem(HistorySelectionActionKind.freeSpace, freeSpaceIndices),
      buildItem(HistorySelectionActionKind.download, downloadIndices),
      buildItem(HistorySelectionActionKind.redownload, redownloadIndices),
      buildItem(
        HistorySelectionActionKind.recoverDeleted,
        (postMode && showDeleted) ? recoverDeletedIndices : const [],
        enabledOverride:
            postMode && showDeleted && recoverDeletedIndices.isNotEmpty,
        badgeOverride: (postMode && showDeleted) ? null : (_) => null,
      ),
      if (favoriteIndices != null)
        buildItem(
          HistorySelectionActionKind.favorite,
          favoriteIndices,
          label: allFavorite ? '取消收藏' : null,
          icon: allFavorite ? Icons.star_rounded : null,
          badgeOverride: (_) => null,
          countPosts: true,
        ),
      buildItem(
        HistorySelectionActionKind.tag,
        tagPostIndices ?? allIndices,
        badgeOverride: postMode ? (_) => null : partialBadge,
        countPosts: true,
      ),
      buildItem(
        HistorySelectionActionKind.delete,
        postMode ? allIndices : const [],
        enabledOverride: postMode,
        badgeOverride: (_) => null,
      ),
    ];

    return HistorySelectionModel(
      totalSelectedCount: totalSelectedCount,
      postMode: postMode,
      showDeleted: showDeleted,
      allActions: List<HistorySelectionActionItem>.unmodifiable(items),
    );
  }
}

/// Keep the first selected item for each canonical post, in selection order.
List<int> selectionPostIndices(Iterable<String> postKeys) {
  final seen = <String>{};
  return [
    for (final (index, key) in postKeys.indexed)
      if (seen.add(key)) index,
  ];
}
