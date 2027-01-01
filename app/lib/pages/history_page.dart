// History tab (ui-spec §2.4): three views (帖子 / 全部 / 创作者), waterfall and
// list layouts, compact toolbar with search / platform filter / sort / layout,
// sticky grouping, local-album thumbnails, multi-select and delete.
//
// Reuses GalleryLocatorService for local file resolution and GalleryBrowserPage
// for fullscreen viewing — no parallel implementations.

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:share_plus/share_plus.dart';
import 'package:url_launcher/url_launcher.dart';

import '../core/foreground_checks.dart';
import '../core/dev_log.dart';
import '../core/models.dart';
import '../models/history_selection_model.dart';
import '../services/auth.dart';
import '../services/creator_sort.dart';
import '../services/download_manager.dart';
import '../services/download_status_display.dart';
import '../services/drive_backup_state.dart';
import '../services/drive_restore_request.dart';
import '../services/drive_prototype_service.dart';
import '../services/drive_upload_service.dart';
import '../services/free_space_service.dart';
import '../services/gallery_locator_service.dart';
import '../services/history_db.dart';
import '../services/frame_timing_log.dart';
import '../services/history_decode_check.dart';
import '../services/history_deletion.dart';
import '../services/bubble_service.dart';
import '../services/history_io.dart';
import '../services/history_search.dart';
import '../services/history_post_lookup.dart';
import '../services/history_scroll_memory.dart';
import '../services/history_tag_groups.dart';
import '../services/selection_bar_style.dart';
import '../services/host_bridge.dart';
import '../services/live_pairs.dart';
import '../services/local_thumbnail_tiers.dart';
import '../services/media_delete_service.dart';
import '../services/network_status.dart';
import '../services/parse_service.dart';
import '../services/perf_trace.dart';
import '../services/settings.dart';
import '../services/site_registry.dart';
import '../services/unfinished_downloads.dart';
import '../services/local_thumbnail_queue.dart';
import '../services/thumbnail_diagnostics.dart';
import '../services/transfer_client.dart';
import '../theme/app_theme.dart';
import '../widgets/backfill_progress.dart';
import '../widgets/balanced_masonry_view.dart';
import '../widgets/delete_records_sheet.dart';
import '../widgets/drive_backup_badge.dart';
import '../widgets/free_space_sheet.dart';
import '../widgets/gallery_browser.dart';
import '../widgets/redownload_confirmation.dart';
import '../widgets/history_filter_bar.dart';
import '../widgets/history_fast_scrollbar.dart';
import '../widgets/history_browser_flow.dart';
import '../widgets/history_cards.dart';
import '../widgets/raster_scene.dart';
import '../widgets/history_search_widgets.dart';
import '../widgets/history_selection_bars.dart';
import '../widgets/favorite_star.dart';
import '../widgets/tag_actions.dart';
import '../widgets/tag_batch_sheet.dart';
import '../widgets/verified_asset_image.dart';
import 'cloud_backup_page.dart';
import 'download_queue_page.dart';
import 'upload_queue_page.dart';
import 'login_page.dart';
import 'tag_management_page.dart';
import 'preview_page.dart';

export '../models/history_selection_model.dart';

@visibleForTesting
Widget historyGroupSliver({
  required String title,
  required Color background,
  required Widget content,
  Widget? summary,
}) {
  return SliverMainAxisGroup(
    slivers: [
      if (title.isNotEmpty)
        SliverPersistentHeader(
          pinned: true,
          delegate: _StickyHeaderDelegate(title: title, background: background),
        ),
      if (summary != null) SliverToBoxAdapter(child: summary),
      content,
    ],
  );
}

String historyItemCountRange(int count) => count >= 10
    ? '10 项以上'
    : count >= 5
    ? '5–9 项'
    : count >= 2
    ? '2–4 项'
    : '1 项';

/// One button of the multi-select bar: what it does, its label, and the
/// positions in the selection it runs on.
@visibleForTesting
class HistorySelectionAction {
  const HistorySelectionAction(
    this.kind,
    this.label,
    this.targetIndices, {
    this.badgeCount,
    this.enabled = true,
  });

  final HistorySelectionActionKind kind;
  final String label;
  final List<int> targetIndices;
  final int? badgeCount;
  final bool enabled;

  factory HistorySelectionAction.fromModelItem(
    HistorySelectionActionItem item,
  ) => HistorySelectionAction(
    item.kind,
    item.displayLabel,
    item.targetIndices,
    badgeCount: item.badgeCount,
    enabled: item.enabled,
  );
}

/// Decides which buttons the multi-select bar offers.
///
/// [recoverable] says per selected item whether its media is still on this
/// device or in Drive; [cloudOnly] whether it has files that only exist in
/// Drive. A post that lost both cannot be shared or backed up, only parsed
/// again or removed.
///
/// An action no selected item can run is left out. When only part of the
/// selection can run it, the label carries that count and the action is bound
/// to those items, so a tap never silently skips posts. Post-level actions
/// ([HistorySelectionActionKind.backup], [HistorySelectionActionKind.delete])
/// are only offered while the posts view is active.
@visibleForTesting
String buildPartialShareConfirmMessage({
  required int shareCount,
  required int totalSelectedCount,
  int cloudOnlySkippedCount = 0,
}) {
  final skipped = totalSelectedCount - shareCount;
  if (skipped <= 0) return '将分享 $shareCount 个帖子。';
  if (cloudOnlySkippedCount >= skipped) {
    return '将分享 $shareCount 个帖子，另外 $skipped 个仅在云端，无法分享。';
  }
  if (cloudOnlySkippedCount > 0) {
    return '将分享 $shareCount 个帖子，另外 $skipped 个没有可分享的本地文件（含 $cloudOnlySkippedCount 个仅在云端）。';
  }
  return '将分享 $shareCount 个帖子，另外 $skipped 个没有可分享的本地文件。';
}

@visibleForTesting
String buildPartialMoreActionConfirmMessage({
  required HistorySelectionActionKind kind,
  required int applicableCount,
  required int totalSelectedCount,
}) {
  final skipped = totalSelectedCount - applicableCount;
  return switch (kind) {
    HistorySelectionActionKind.download =>
      '将下载 $applicableCount 个帖子中的仅在云端文件，另外 $skipped 个帖子没有仅在云端的文件。',
    HistorySelectionActionKind.redownload =>
      '将重下 $applicableCount 个帖子，另外 $skipped 个帖子无需重下。',
    HistorySelectionActionKind.recoverDeleted =>
      '将找回 $applicableCount 个已删除帖子，另外 $skipped 个帖子不适用找回。',
    _ => '将对 $applicableCount 个帖子执行操作，另外 $skipped 个帖子不适用。',
  };
}

HistorySelectionModel _buildSelectionModelFromFlags({
  required List<bool> recoverable,
  required List<bool> cloudOnly,
  required bool postMode,
  bool showDeleted = false,
  List<bool>? shareable,
  List<bool>? backupable,
  List<int> freeableFileCounts = const [],
  List<bool>? deletedRecoverable,
}) {
  final total = recoverable.length;
  if (total == 0) {
    return HistorySelectionModel.fromIndices(
      totalSelectedCount: 0,
      postMode: postMode,
      showDeleted: showDeleted,
      shareIndices: const [],
      backupIndices: const [],
      freeSpaceIndices: const [],
      downloadIndices: const [],
      redownloadIndices: const [],
      recoverDeletedIndices: const [],
    );
  }
  final shareIndices = shareable == null
      ? [
          for (var i = 0; i < total; i++)
            if (recoverable[i]) i,
        ]
      : [
          for (var i = 0; i < total; i++)
            if (i < shareable.length && shareable[i]) i,
        ];
  final backupIndices = backupable == null
      ? [
          for (var i = 0; i < total; i++)
            if (recoverable[i]) i,
        ]
      : [
          for (var i = 0; i < total; i++)
            if (i < backupable.length && backupable[i]) i,
        ];
  final freeSpaceIndices = [
    for (var i = 0; i < total; i++)
      if (i < freeableFileCounts.length && freeableFileCounts[i] > 0) i,
  ];
  final downloadIndices = [
    for (var i = 0; i < total; i++)
      if (i < cloudOnly.length && cloudOnly[i]) i,
  ];
  final redownloadIndices = [
    for (var i = 0; i < total; i++)
      if (!recoverable[i] || i >= cloudOnly.length || !cloudOnly[i]) i,
  ];
  final recoverDeletedIndices = [
    for (var i = 0; i < total; i++)
      if (deletedRecoverable != null &&
          i < deletedRecoverable.length &&
          deletedRecoverable[i])
        i,
  ];
  return HistorySelectionModel.fromIndices(
    totalSelectedCount: total,
    postMode: postMode,
    showDeleted: showDeleted,
    shareIndices: shareIndices,
    backupIndices: backupIndices,
    freeSpaceIndices: freeSpaceIndices,
    downloadIndices: downloadIndices,
    redownloadIndices: redownloadIndices,
    recoverDeletedIndices: recoverDeletedIndices,
  );
}

List<HistorySelectionAction> historySelectionActionsFromModel(
  HistorySelectionModel model,
) {
  if (model.totalSelectedCount == 0) return const [];
  final byKind = {for (final a in model.allActions) a.kind: a};
  final share = byKind[HistorySelectionActionKind.share]!;
  final backup = byKind[HistorySelectionActionKind.backup]!;
  final freeSpace = byKind[HistorySelectionActionKind.freeSpace]!;
  final delete = byKind[HistorySelectionActionKind.delete]!;
  return [
    if (model.postMode || share.enabled)
      HistorySelectionAction.fromModelItem(share),
    if (model.postMode) HistorySelectionAction.fromModelItem(backup),
    if (model.postMode || freeSpace.enabled)
      HistorySelectionAction.fromModelItem(freeSpace),
    if (model.postMode) HistorySelectionAction.fromModelItem(delete),
  ];
}

List<HistorySelectionAction> historySelectionMoreActionsFromModel(
  HistorySelectionModel model,
) {
  if (model.totalSelectedCount == 0) return const [];
  final byKind = {for (final a in model.allActions) a.kind: a};
  return [
    HistorySelectionAction.fromModelItem(
      byKind[HistorySelectionActionKind.download]!,
    ),
    HistorySelectionAction.fromModelItem(
      byKind[HistorySelectionActionKind.redownload]!,
    ),
    if (model.showDeleted)
      HistorySelectionAction.fromModelItem(
        byKind[HistorySelectionActionKind.recoverDeleted]!,
      ),
  ];
}

List<HistorySelectionAction> historySelectionActions({
  required List<bool> recoverable,
  required List<bool> cloudOnly,
  required bool cloudOnlyFilter,
  required bool postMode,
  List<bool>? shareable,
  List<bool>? backupable,
  List<int> freeableFileCounts = const [],
}) {
  final model = _buildSelectionModelFromFlags(
    recoverable: recoverable,
    cloudOnly: cloudOnly,
    postMode: postMode,
    shareable: shareable,
    backupable: backupable,
    freeableFileCounts: freeableFileCounts,
  );
  return historySelectionActionsFromModel(model);
}

/// Secondary actions shown inside the far-right "更多" (⋮) menu of
/// [HistorySelectionBar].
List<HistorySelectionAction> historySelectionMoreActions({
  required List<bool> recoverable,
  required List<bool> cloudOnly,
  required bool showDeleted,
  List<bool>? deletedRecoverable,
}) {
  final model = _buildSelectionModelFromFlags(
    recoverable: recoverable,
    cloudOnly: cloudOnly,
    postMode: true,
    showDeleted: showDeleted,
    deletedRecoverable: deletedRecoverable,
  );
  return historySelectionMoreActionsFromModel(model);
}

/// Bottom bar of the history multi-select mode, one button per action plus
/// an optional "更多" overflow menu on the far right.
class HistorySelectionBar extends StatelessWidget {
  const HistorySelectionBar({
    super.key,
    required this.actions,
    required this.onAction,
    this.moreActions = const [],
  });

  final List<HistorySelectionAction> actions;
  final ValueChanged<HistorySelectionAction> onAction;
  final List<HistorySelectionAction> moreActions;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return SafeArea(
      child: Container(
        padding: const EdgeInsets.fromLTRB(16, 8, 8, 8),
        decoration: BoxDecoration(
          color: Theme.of(context).cardColor,
          boxShadow: AppTokens.cardShadow,
        ),
        child: Row(
          children: [
            for (var i = 0; i < actions.length; i++) ...[
              if (i > 0) const SizedBox(width: 8),
              Expanded(child: _button(context, scheme, actions[i])),
            ],
            if (moreActions.isNotEmpty) ...[
              const SizedBox(width: 4),
              PopupMenuButton<HistorySelectionAction>(
                key: const Key('selection_more_btn'),
                icon: const Icon(Icons.more_vert),
                tooltip: '更多',
                onSelected: onAction,
                itemBuilder: (ctx) => [
                  for (final act in moreActions)
                    PopupMenuItem<HistorySelectionAction>(
                      value: act,
                      enabled: act.enabled,
                      child: _menuAction(context, act),
                    ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _menuAction(BuildContext context, HistorySelectionAction action) {
    final colors = Theme.of(context).colorScheme;
    final tag = action.kind == HistorySelectionActionKind.tag;
    final color = tag
        ? AppTokens.selectionActionColor(
            context,
            action.kind,
            enabled: action.enabled,
          )
        : action.enabled
        ? null
        : colors.onSurface.withValues(alpha: .38);
    final count = action.badgeCount;
    final row = Row(
      spacing: 12,
      children: [
        Icon(historySelectionActionIcon(action.kind), size: 20, color: color),
        Text(
          tag || count == null ? action.label : '${action.label} ($count)',
          style: TextStyle(color: action.enabled ? null : color),
        ),
      ],
    );
    if (!tag) return row;
    return Tooltip(
      message: '${action.label}（${action.targetIndices.length} 个帖子）',
      child: Stack(
        children: [
          row,
          if (count != null)
            Positioned(
              right: 0,
              top: 0,
              child: _SelectionCountBadge(
                count: count,
                backgroundColor: AppTokens.primary,
              ),
            ),
        ],
      ),
    );
  }

  Widget _button(
    BuildContext context,
    ColorScheme scheme,
    HistorySelectionAction action,
  ) {
    final destructive = action.kind == HistorySelectionActionKind.delete;
    final shape = const StadiumBorder();
    final padding = const EdgeInsets.symmetric(vertical: 12);
    final icon = Icon(historySelectionActionIcon(action.kind), size: 18);
    // Keep uniform font size across all bar buttons; counts sit in a corner
    // badge overlay so they never change button width or label sizing.
    final label = FittedBox(
      fit: BoxFit.scaleDown,
      child: Text(
        action.label,
        maxLines: 1,
        softWrap: false,
        style: const TextStyle(fontSize: 13),
      ),
    );
    final button = destructive
        ? SizedBox(
            width: double.infinity,
            child: FilledButton.icon(
              style: FilledButton.styleFrom(
                backgroundColor: AppTokens.primary,
                disabledBackgroundColor: scheme.onSurface.withValues(
                  alpha: 0.12,
                ),
                disabledForegroundColor: scheme.onSurface.withValues(
                  alpha: 0.38,
                ),
                shape: shape,
                padding: padding,
              ),
              icon: icon,
              label: label,
              onPressed: action.enabled ? () => onAction(action) : null,
            ),
          )
        : SizedBox(
            width: double.infinity,
            child: OutlinedButton.icon(
              style: OutlinedButton.styleFrom(
                backgroundColor: action.enabled
                    ? SecondaryBg.beige(context)
                    : SecondaryBg.beige(context).withValues(alpha: 0.45),
                foregroundColor: scheme.onSurface,
                disabledForegroundColor: scheme.onSurface.withValues(
                  alpha: 0.38,
                ),
                side: BorderSide(
                  color: scheme.outline.withValues(
                    alpha: action.enabled ? 0.6 : 0.25,
                  ),
                ),
                shape: shape,
                padding: padding,
              ),
              icon: icon,
              label: label,
              onPressed: action.enabled ? () => onAction(action) : null,
            ),
          );
    final count = action.badgeCount;
    if (count == null || count <= 0) return button;
    return Stack(
      clipBehavior: Clip.none,
      children: [
        button,
        Positioned(
          top: -4,
          right: -2,
          child: IgnorePointer(
            child: _SelectionCountBadge(
              count: count,
              backgroundColor: destructive
                  ? scheme.inverseSurface
                  : AppTokens.primary,
            ),
          ),
        ),
      ],
    );
  }
}

class _SelectionCountBadge extends StatelessWidget {
  const _SelectionCountBadge({
    required this.count,
    required this.backgroundColor,
  });

  final int count;
  final Color backgroundColor;

  static const double kHeight = 18;

  @override
  Widget build(BuildContext context) {
    final text = count > 99 ? '99+' : '$count';
    return Container(
      height: kHeight,
      constraints: const BoxConstraints(minWidth: kHeight),
      padding: const EdgeInsets.symmetric(horizontal: 5),
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: backgroundColor,
        borderRadius: BorderRadius.circular(kHeight / 2),
      ),
      child: Text(
        text,
        style: const TextStyle(
          color: Colors.white,
          fontSize: 10,
          fontWeight: FontWeight.w600,
          height: 1.0,
          fontFeatures: [FontFeature.tabularFigures()],
        ),
      ),
    );
  }
}

enum BackupStatusFilter {
  all('全部'),
  backedUp('已备份'),
  unbacked('未备份'),
  cloudMissing('云端缺失'),
  cloudOnly('仅在云端');

  const BackupStatusFilter(this.label);
  final String label;
}

class HistoryPage extends StatefulWidget {
  const HistoryPage({
    super.key,
    this.onGoParse,
    this.onRedownloadPost,
    this.shortLinkResolver,
    this.onSelectionModeChanged,
    this.isActive = true,
    this.navigationBottomInset,
    this.navigationBarHeight,
    this.deletedSourceResolver = resolveDeletedSource,
  });

  final VoidCallback? onGoParse;
  final ValueChanged<String>? onRedownloadPost;

  /// Opens a short link for the search. Null uses the real network; tests
  /// inject.
  final Future<String> Function(String link)? shortLinkResolver;

  /// Lets the shell hide navigation while the page supplies selection actions.
  final ValueChanged<bool>? onSelectionModeChanged;
  final bool isActive;
  final double? navigationBottomInset;
  final double? navigationBarHeight;
  final Future<DeletedSource> Function(HistoryRecord) deletedSourceResolver;

  @override
  State<HistoryPage> createState() => HistoryPageState();
}

class HistoryPageState extends State<HistoryPage> with WidgetsBindingObserver {
  List<HistoryRecord> _records = [];

  /// Records this page removed, by id and by `platform:postId`, with the moment
  /// their delete committed (v1.11 build 59).
  ///
  /// Only a read that *started* before that moment can still return the row, so
  /// only such a read suppresses it; the entry is dropped as soon as a read
  /// that started after the delete lands. Keeping it for the session instead
  /// hid every post the page had deleted once — including one a later download
  /// brought back (`restoreDeleted`), which the database and the home list were
  /// already showing.
  final Map<int, DateTime> _deletedRecordIds = {};
  final Map<String, DateTime> _deletedPostKeys = {};

  bool _loading = true;
  String? _dbError;
  bool _opening = false;

  AppSettings? _settings;
  HistoryView _view = HistoryView.posts;
  HistoryLayout _layout = HistoryLayout.waterfall;
  HistorySort _sort = HistorySort.latest;

  /// 创作者 view ordering. A pure in-memory sort over the groups already
  /// derived from [_records]; it never adds a query or a native call.
  CreatorSort _creatorSort = CreatorSortState.defaults.mode;
  bool _creatorSortDescending = CreatorSortState.defaults.descending;

  /// 标签 view ordering, in memory over [_tagGroups].
  TagSort _tagSort = TagSortState.defaults.mode;
  bool _tagSortDescending = TagSortState.defaults.descending;

  /// The tag the posts are filtered by; [untaggedHistoryTagId] for posts
  /// without one. The 标签 view itself is never filtered by a tag.
  int? _tagId;

  /// The cards of the 标签 view, and the posts their covers point into. Kept
  /// while newer ones are computed.
  ({List<HistoryRecord> records, List<TagGroup> groups})? _tagGroups;
  List<HistoryRecord>? _tagGroupRecords;
  HistoryTagCatalog? _tagGroupTags;
  int _tagGroupRevision = 0;

  /// Before the first read every post would look untagged.
  bool _tagsRead = false;

  bool _searchOpen = false;
  String _query = '';
  final _searchController = TextEditingController();

  /// Whether the search field takes the focus, and the keyboard, when it opens.
  bool _focusSearch = true;
  Timer? _searchDebounce;
  int _searchRevision = 0;
  HistorySearchScope _searchScope = HistorySearchScope.all;
  Set<int> _selectedSearchTags = const {};
  HistoryTagCatalog _searchTags = const HistoryTagCatalog();
  bool _requestedInitialTags = false;
  int _tagReadRevision = 0;

  /// What the search input names, when it may be a link or an ID.
  HistoryPostLookup? _lookup;
  List<HistoryRecord>? _indexedRecords;
  HistoryTagCatalog? _indexedTags;
  HistorySearchIndex? _searchIndex;
  Map<String, HistorySearchResult>? _cachedSearchResults;
  String _platform = 'all';
  BackupStatusFilter _backupFilter = BackupStatusFilter.all;
  bool _showDeleted = false;
  bool _onlyFavorites = false;
  String? _author;

  bool _selectionMode = false;
  final _selectionOverlay = OverlayPortalController();
  final _selectionPanelKey = GlobalKey();
  final _selectionViewportKey = GlobalKey();
  double _selectionPanelOverlap = 0;
  bool _selectionPanelGrew = false;
  String? _selectionFocusKey;

  /// The [ModeSwitch] measurement of the switch in progress (v1.11 batch 3).
  ModeSwitchProbe? _modeSwitch;

  /// The modes entered so far and the last widget built for each, created the
  /// first time that mode is entered (v1.11 batch 3). Only the mode in view is
  /// ever in the tree.
  final Map<HistoryView, Widget> _modeSubtrees = {};

  /// Modes whose data changed while they were hidden. Nothing is rebuilt in
  /// them; the flag is cleared the moment they come back and are rebuilt from
  /// the current data.
  final Set<HistoryView> _modePendingUpdate = {};

  /// One scroll controller per mode. Each mode owns its own, so a list never
  /// inherits the offset of another; the offset itself comes from
  /// [_scrollMemory], keyed by mode + filter + sort (v1.11 batch 3).
  final Map<HistoryView, ScrollController> _modeScroll = {};

  /// Remembered positions, by mode + filter + sort (v1.11 batch 3).
  final HistoryScrollMemory _scrollMemory = HistoryScrollMemory();

  /// One key per card, so the card the user was looking at can be found again
  /// after a data update reorders the list.
  final Map<String, DateTime> _anchorDates = {};
  final Map<String, GlobalKey> _anchors = <String, GlobalKey>{};

  /// A position waiting for the target list to exist and have a height.
  _PendingScroll? _pendingScroll;
  int _pendingFrames = 0;

  /// Whether the floating "back to top" button is currently visible (v1.12.1 Item C).
  bool _showScrollToTop = false;

  /// Keys & cached threshold for first-row visibility detection (v1.13 P0-5).
  final GlobalKey _scrollContainerKey = GlobalKey();
  final GlobalKey _firstRowKey = GlobalKey();
  double? _cachedFirstRowThreshold;
  static const double _scrollHysteresisDp = 8.0;

  /// Post IDs for new items received while the user was away from the top (v1.12.1 Item D).
  final Set<String> _pendingNewPostIds = {};

  /// Every post read so far, with the time it was saved. Only one that is not
  /// here, or that was saved again since, is new content.
  final Map<String, DateTime> _knownPosts = {};

  /// Whether the records shown, and the latest ones read, include deleted
  /// ones. When this changes, the read shows another list, not new content.
  bool _shownWithDeleted = false;
  bool _readWithDeleted = false;

  /// Post IDs currently receiving a 1.5s subtle visual highlight after returning to top (v1.12.1 Item D).
  Set<String> _highlightedPostIds = {};
  Timer? _highlightTimer;

  // Keys: posts view -> 'p{recordId}'; all view -> 'm{recordId}:{itemIndex}'.
  final Set<String> _selected = {};

  @override
  void initState() {
    super.initState();
    SelectionBarStyleController.notifier.addListener(_selectionStyleChanged);
    WidgetsBinding.instance.addObserver(this);
    GalleryLocatorService.instance.addListener(_onLocatorChanged);
    HostBridge.historyRevision.addListener(_onHostHistoryChanged);
    DriveBackupCoordinator.instance.addListener(_onBackupStateChanged);
    DownloadManager.instance.addListener(_downloadRefresh.request);
    unawaited(DriveBackupCoordinator.instance.ensureInitialized());
    // Connectivity only changes what the cards say while a batch waits.
    NetworkStatus.instance.addListener(_refreshDownloads);
    // Batches of the other engine only exist as snapshots, so poll them.
    FrameTimingLog.instance
      ..scene = _perfScene
      ..slowScene = describeRasterScene
      ..platformScene = BubbleService.rasterScene;
    FrameTimingLog.instance.probe.addListener(_onProbeChanged);
    _downloadPoll = Timer.periodic(
      const Duration(seconds: 3),
      (_) => _refreshDownloads(),
    );
    _refreshDownloads();
    unawaited(_attachDbListener());
    _init();
  }

  void _onProbeChanged() {
    if (mounted) setState(() {});
  }

  /// The cards are drawn without an effect on purpose (developer option).
  Widget _probeNotice() {
    final colors = Theme.of(context).colorScheme;
    return Material(
      key: const Key('raster_probe_notice'),
      color: colors.tertiaryContainer,
      child: SafeArea(
        top: _searchOpen,
        bottom: false,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  '对照中：${FrameTimingLog.instance.probe.value.label}',
                  style: TextStyle(color: colors.onTertiaryContainer),
                ),
              ),
              TextButton(
                onPressed: () =>
                    FrameTimingLog.instance.probe.value = RasterProbe.normal,
                child: const Text('恢复正常'),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// Context of a frame timing report: no post, author or file in it.
  String _perfScene() {
    final uploads = DriveBackupCoordinator.instance.queueSummaryNotifier.value;
    return 'view=${_view.name} layout=${_layout.name} '
        'active=${widget.isActive} select=$_selectionMode '
        'scrolling=${LocalThumbnailQueue.instance.isScrollActive} '
        'downloads=${_unfinishedCount.value} uploads=${uploads.activeCount} '
        'records=${_records.length}';
  }

  HistoryDb? _listenedDb;

  Future<void> _attachDbListener() async {
    try {
      final db = await HistoryDb.instance();
      if (!mounted) return;
      _listenedDb = db;
      db.addListener(_onDbChanged);
    } catch (_) {}
  }

  void _onDbChanged() {
    if (!mounted) return;
    final reason = _listenedDb?.lastChangeReason ?? '';
    // Gallery scans and file repairs update file-location metadata on existing
    // records; reloading the whole page per scanned post would storm the DB.
    if (reason.startsWith('gallery scan') || reason.startsWith('file repair')) {
      FrameTimingLog.instance.count('notify_skipped');
      return;
    }
    if (!_searchOpen && (reason.endsWith(' tag') || reason.endsWith(' tags'))) {
      unawaited(_refreshSearchTags());
    }
    // The delete of this page reads the history itself once it is done.
    if (_deletingRecords) return;
    _changeRefresh.request();
  }

  bool _deletingRecords = false;

  /// History changes that arrive close together (a download that writes several
  /// posts, a backup that settles file by file) are read once.
  late final RefreshCoalescer _changeRefresh = RefreshCoalescer(
    () => unawaited(_reload()),
    quiet: const Duration(milliseconds: 400),
    maxWait: const Duration(seconds: 1),
  );

  /// A running download reports many times a second; the cards follow at most
  /// about three times a second.
  late final RefreshCoalescer _downloadRefresh = RefreshCoalescer(
    () => unawaited(_refreshDownloads()),
    quiet: const Duration(milliseconds: 300),
    maxWait: const Duration(milliseconds: 300),
  );

  Timer? _downloadPoll;
  bool _refreshingDownloads = false;
  bool _refreshDownloadsAgain = false;

  /// postId -> unfinished batch, for the pause / cancel controls on a card.
  Map<String, DownloadBatch> _downloadBatches = const {};

  /// What a card shows about the download of its post, per postId. A poll
  /// that changes nothing for a post leaves its notifier alone, so only the
  /// cards whose download actually moved rebuild (v1.15 build 139).
  final Map<String, ValueNotifier<_DownloadCardState>> _downloadStates = {};
  final Set<String> _downloadActivePostIds = {};

  /// Count of unfinished batches, for the queue badge.
  final ValueNotifier<int> _unfinishedCount = ValueNotifier<int>(0);

  /// The current record of one post, per postId. A history upsert that only
  /// changes an existing post replaces the record and notifies just that
  /// card, not the grid.
  final Map<String, ValueNotifier<HistoryRecord>> _recordStates = {};

  /// Item count behind the app bar subtitle; it moves while files arrive
  /// without the grid itself being rebuilt.
  final ValueNotifier<int> _itemCount = ValueNotifier<int>(0);

  /// A structural change (a post added, removed or moved) waits here, so a
  /// burst of upserts during a download lands as one grid rebuild.
  static const Duration _structuralWindow = Duration(milliseconds: 500);
  List<HistoryRecord>? _pendingStructuralRecords;
  Timer? _structuralTimer;
  DateTime? _lastStructuralFlush;

  /// A failed post with no download batch in memory (after a restart or a
  /// backup restore) keeps its failure on the record; its retry re-parses the
  /// original link.
  bool _recordFailed(HistoryRecord record) =>
      _downloadBatches[record.postId] == null && record.downloadError != null;

  /// Pause, resume or (when stalled) restart the download of [postId].
  Future<void> _toggleDownload(String postId) async {
    final batch = _downloadBatches[postId];
    if (batch == null) return;
    final dm = DownloadManager.instance;
    try {
      if (batch.isTerminal && batch.failedCount > 0) {
        await dm.retryBatch(await dm.forceAdopt(batch));
      } else if (batch.isPaused) {
        await dm.resumeBatch(batch);
      } else if (batch.isStalledAt(DateTime.now().millisecondsSinceEpoch)) {
        await dm.restartBatch(await dm.forceAdopt(batch));
      } else {
        await dm.pauseBatch(batch);
      }
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('操作失败，请稍后重试')));
      }
    }
    unawaited(_refreshDownloads());
  }

  /// Cancel the download of [postId] after a confirm; the half-made
  /// placeholder record is discarded by the manager.
  Future<void> _cancelDownload(String postId) async {
    final batch = _downloadBatches[postId];
    if (batch == null) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('取消下载？'),
        content: const Text('取消并删除已下载部分？'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('保留'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('取消并删除'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    try {
      final dm = DownloadManager.instance;
      await dm.cancelBatch(await dm.forceAdopt(batch), source: 'history_card');
    } catch (_) {
      // The next refresh shows the real state.
    }
    unawaited(_refreshDownloads());
    unawaited(_reload());
  }

  Future<void> _refreshDownloads() async {
    if (!mounted) return;
    if (_refreshingDownloads) {
      _refreshDownloadsAgain = true;
      return;
    }
    _refreshingDownloads = true;
    _refreshDownloadsAgain = false;
    _downloadRefresh.covered();
    try {
      final all = await DownloadManager.instance
          .liveBatches(reuseFinished: true)
          .timeout(const Duration(seconds: 2));
      if (!mounted) return;
      final unfinished = [
        for (final b in all)
          if (!b.cancelledByDeletion && (!b.isTerminal || b.failedCount > 0)) b,
      ];
      // Fresh objects for the pause / cancel actions; this alone rebuilds
      // nothing. Only a card whose download state changed is notified.
      _downloadBatches = {for (final b in unfinished) b.postId: b};
      _unfinishedCount.value = unfinished.length;
      final offline = !NetworkStatus.instance.online;
      final activeIds = {for (final b in unfinished) b.postId};
      for (final postId in _downloadActivePostIds.difference(activeIds)) {
        final state = _downloadStates[postId];
        if (state != null) state.value = const _DownloadCardState.none();
      }
      _downloadActivePostIds
        ..clear()
        ..addAll(activeIds);
      for (final b in unfinished) {
        _downloadStateOf(b.postId).value = _DownloadCardState.of(
          b,
          offline: offline,
        );
      }
    } catch (_) {
      // Progress display is best effort.
    } finally {
      _refreshingDownloads = false;
      if (_refreshDownloadsAgain && mounted) _downloadRefresh.request();
    }
  }

  ValueNotifier<_DownloadCardState> _downloadStateOf(String postId) =>
      _downloadStates.putIfAbsent(
        postId,
        () =>
            ValueNotifier<_DownloadCardState>(const _DownloadCardState.none()),
      );

  ValueNotifier<HistoryRecord> _recordStateOf(HistoryRecord record) =>
      _recordStates.putIfAbsent(
        record.postId,
        () => ValueNotifier<HistoryRecord>(record),
      );

  @override
  void dispose() {
    FrameTimingLog.instance.probe.removeListener(_onProbeChanged);
    if (FrameTimingLog.instance.scene == _perfScene) {
      FrameTimingLog.instance
        ..scene = null
        ..slowScene = null
        ..platformScene = null;
    }
    SelectionBarStyleController.notifier.removeListener(_selectionStyleChanged);
    _highlightTimer?.cancel();
    _historyRefresh.dispose();
    _changeRefresh.dispose();
    _downloadRefresh.dispose();
    _modeSwitch?.dispose();
    for (final controller in _modeScroll.values) {
      controller.dispose();
    }
    WidgetsBinding.instance.removeObserver(this);
    ForegroundChecks.drop(this);
    GalleryLocatorService.instance.removeListener(_onLocatorChanged);
    HostBridge.historyRevision.removeListener(_onHostHistoryChanged);
    DriveBackupCoordinator.instance.removeListener(_onBackupStateChanged);
    _listenedDb?.removeListener(_onDbChanged);
    _listenedDb = null;
    DownloadManager.instance.removeListener(_downloadRefresh.request);
    NetworkStatus.instance.removeListener(_refreshDownloads);
    _downloadPoll?.cancel();
    _structuralTimer?.cancel();
    _unfinishedCount.dispose();
    _itemCount.dispose();
    for (final notifier in _downloadStates.values) {
      notifier.dispose();
    }
    for (final notifier in _recordStates.values) {
      notifier.dispose();
    }
    _searchDebounce?.cancel();
    _searchController.dispose();
    super.dispose();
  }

  // The background engine finished a download and wrote history; reload so
  // the new records show up without a manual refresh.
  void _onHostHistoryChanged() {
    if (!mounted) return;
    _changeRefresh.request();
  }

  void _onBackupStateChanged() {
    if (!mounted) return;
    if (_showDeleted ||
        _exactHits.isNotEmpty ||
        _backupFilter != BackupStatusFilter.all) {
      setState(() {});
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      // Reload from the DB so records written by the background engine while
      // we were away (e.g. a share-to-background download) show up right away.
      ForegroundChecks.run(this, () {
        unawaited(_reload());
        _checkPermissionAndRefresh();
      });
    }
  }

  Future<void> _init() async {
    unawaited(_checkDriveChanges());
    final settings = await AppSettings.load();
    if (!mounted) return;
    setState(() {
      _settings = settings;
      _view = settings.historyView;
      _layout = settings.historyLayout;
      _sort = settings.historySort;
      _creatorSort = settings.creatorSort;
      _creatorSortDescending = settings.creatorSortDescending;
      _tagSort = settings.tagSort;
      _tagSortDescending = settings.tagSortDescending;
    });
    await _initPermissionsAndLoad();
  }

  Future<void> _persistPrefs() async {
    final settings = _settings;
    if (settings == null) return;
    settings.historyView = _view;
    settings.historyLayout = _layout;
    settings.historySort = _sort;
    settings.creatorSort = _creatorSort;
    settings.creatorSortDescending = _creatorSortDescending;
    settings.tagSort = _tagSort;
    settings.tagSortDescending = _tagSortDescending;
    await settings.save();
  }

  Future<void> _checkPermissionAndRefresh() async {
    final locator = GalleryLocatorService.instance;
    final oldPerm = locator.permission;
    final newPerm = await locator.checkPermission();
    if (!oldPerm.hasAccess && newPerm.hasAccess) {
      await locator.scanAlbum(force: true);
      await _reload();
    } else if (newPerm != oldPerm) {
      if (mounted) setState(() {});
    }
  }

  void _onLocatorChanged() {
    if (!mounted) return;
    FrameTimingLog.instance.count('page_rebuild_locator');
    setState(() {});
  }

  Future<void> _initPermissionsAndLoad() async {
    await _reload();
    if (!mounted) return;
    final locator = GalleryLocatorService.instance;
    await locator.checkPermission();
    if (!locator.permission.hasAccess) {
      await locator.requestPermission();
    }
    if (locator.hasAccess) {
      await locator.preloadMediaIds(_records);
      if (mounted) setState(() {});
      unawaited(_backgroundScanAndSync());
    }
  }

  Future<void> _backgroundScanAndSync() async {
    final locator = GalleryLocatorService.instance;
    await locator.scanAlbum();
    try {
      await FreeSpaceService.instance.recoverJournal(onlyOnce: true);
    } catch (_) {}
    if (_records.isNotEmpty) {
      await locator.syncAll(_records);
    }
    if (mounted) setState(() {});
  }

  /// Reload from DB; called by the shell every time the tab becomes visible.
  Future<void> reload() async {
    if (!mounted) return;
    unawaited(_checkDriveChanges());
    await _reload();
  }

  Future<void> _checkDriveChanges() async {
    try {
      await DriveUploadService.reconcile();
    } catch (_) {}
  }

  final _historyRefresh = HistoryRefreshController();
  Future<void> _reload() {
    _changeRefresh.covered();
    return _historyRefresh.refresh(_reloadRecords, _reloadMedia);
  }

  /// The day the page was last built for; the date groups depend on it.
  DateTime? _builtDay;

  Future<void> _reloadMedia() async {
    final locator = GalleryLocatorService.instance;
    if (locator.hasAccess) {
      await LocalThumbnailQueue.instance.waitUntilIdleForHeavyOp();
      ThumbnailDiagnostics.instance.beginHeavyOp();
      try {
        HistoryDb.logRefreshTrigger('*', 'media-refresh');
        await locator.preloadMediaIds(_records);
      } finally {
        ThumbnailDiagnostics.instance.endHeavyOp();
      }
      // Media found by the lookup is reported by the locator, which rebuilds
      // the page. Without any, only a new day changes what the page shows.
      if (mounted && _builtDay != DateUtils.dateOnly(DateTime.now())) {
        FrameTimingLog.instance.count('page_rebuild_media');
        setState(() {});
      }
    }
  }

  Future<void> _reloadRecords() async {
    if (!mounted) return;
    final silent = _records.isNotEmpty;
    if (!silent) {
      setState(() {
        _loading = true;
        _dbError = null;
      });
    }
    // Only a read that started before a delete committed can still return the
    // deleted rows (v1.11 build 59).
    final readStartedAt = DateTime.now();
    final withDeleted = _showDeleted;
    try {
      final records = await retryHistoryRead(
        () => HistoryDb.instance().then(
          (db) => withDeleted
              ? db.getAllIncludingDeletedReadOnly()
              : db.recent(limit: 10000),
        ),
        deadline: _historyRefresh.deadline,
      );
      if (!mounted) return;
      if (_searchOpen) {
        await _refreshSearchTags(rebuild: false);
        await _refreshLookup();
      }
      if (!mounted) return;
      final newRecords = withDeleted
          ? records
          : dropDeletedRecords(
              records,
              ids: _suppressedIds(readStartedAt),
              postKeys: _suppressedPostKeys(readStartedAt),
            );
      _readWithDeleted = withDeleted;
      FrameTimingLog.instance.work(
        'apply_records',
        () => _applyRecords(newRecords),
      );
      if (!_searchOpen && !_requestedInitialTags) {
        _requestedInitialTags = true;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && !_searchOpen) unawaited(_refreshSearchTags());
        });
      } else if (!_searchOpen) {
        // A download from the bubble or a restore writes tags without a tag
        // change of its own.
        unawaited(_refreshSearchTags(onlyIfChanged: true));
      }
      // Reads are serialised (one refresh at a time), so a delete older than
      // this read has served its purpose and can no longer be needed.
      _forgetDeletionsBefore(readStartedAt);
      // A quiet, read-only pass over stills the album already holds: a HEIC
      // this device cannot decode is marked so its card can say so. It runs
      // once per session, one file at a time, and never opens a decode path
      // that could stall the page.
      unawaited(HistoryDecodeCheck.runOnce());
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _dbError = _records.isEmpty ? '$e' : null;
      });
      if (e is TimeoutException) HistoryDb.retryPendingOpen();
    }
  }

  /// Applies a read. A post added, removed, moved or shown at another height
  /// is structural and rebuilds the grid, at most once per [_structuralWindow]; a change to
  /// existing records only rebuilds the cards whose post changed.
  void _applyRecords(List<HistoryRecord> read) {
    if (!mounted) return;
    final old = _records;
    final newRecords = keepUnchangedRecords(old, read);
    var structural = old.length != newRecords.length;
    if (!structural) {
      for (var i = 0; i < old.length; i++) {
        // The waterfall places its cards by their heights, so a new height is
        // a new layout, not a change to one card.
        if (old[i].postId != newRecords[i].postId ||
            !sameCardHeights(old[i], newRecords[i])) {
          structural = true;
          break;
        }
      }
    }
    if (structural || _pendingStructuralRecords != null) {
      // While a structural refresh is pending, the latest read wins.
      _scheduleStructuralRecords(newRecords);
      return;
    }
    // Same posts in the same order: swap the records without a grid rebuild
    // and notify only the cards whose content changed.
    _records = newRecords;
    _noteKnownPosts(newRecords);
    if (_loading || _dbError != null || _searchOpen) {
      setState(() {
        _loading = false;
        _dbError = null;
      });
    }
    _syncRecordStates(newRecords);
    _updateItemCount();
  }

  /// Takes [read] as the new baseline and returns the posts that are new
  /// content. Deleted posts and posts that only came back into the list, by
  /// 显示已删除 or by undoing a deletion, are not.
  Set<String> _noteKnownPosts(List<HistoryRecord> read) {
    final sameList = _shownWithDeleted == _readWithDeleted;
    _shownWithDeleted = _readWithDeleted;
    final added = <String>{};
    for (final record in read) {
      final known = _knownPosts[record.postId];
      if (known != null && !record.createdAt.isAfter(known)) continue;
      _knownPosts[record.postId] = record.createdAt;
      if (sameList && !record.isDeleted) added.add(record.postId);
    }
    return added;
  }

  /// Keeps one notifier per post and moves only the changed ones, so a card
  /// rebuilt by the grid still shows the record it had.
  void _syncRecordStates(List<HistoryRecord> records) {
    final byId = {for (final r in records) r.postId: r};
    for (final postId in _recordStates.keys.toList()) {
      // Dropping the map entry only forgets it; a card still on screen keeps
      // the notifier it was given until the grid rebuild replaces it.
      if (!byId.containsKey(postId)) {
        _recordStates.remove(postId);
        _downloadStates.remove(postId);
      }
    }
    for (final record in records) {
      final notifier = _recordStateOf(record);
      final current = notifier.value;
      if (!current.sameContent(record)) notifier.value = record;
    }
  }

  void _updateItemCount() {
    _itemCount.value = _filtered.fold<int>(
      0,
      (sum, r) =>
          sum + (_entryCounts[r] ??= savedMediaEntryCount(r.catalogFiles)),
    );
  }

  /// Entry count per record object; an unchanged record keeps its object.
  static final Expando<int> _entryCounts = Expando();

  void _scheduleStructuralRecords(List<HistoryRecord> records) {
    _pendingStructuralRecords = records;
    if (_structuralTimer != null) return;
    final last = _lastStructuralFlush;
    final elapsed = last == null ? null : DateTime.now().difference(last);
    if (elapsed == null || elapsed >= _structuralWindow) {
      _flushStructuralRecords();
      return;
    }
    _structuralTimer = Timer(
      _structuralWindow - elapsed,
      _flushStructuralRecords,
    );
  }

  void _flushStructuralRecords() {
    _structuralTimer = null;
    final newRecords = _pendingStructuralRecords;
    _pendingStructuralRecords = null;
    if (!mounted || newRecords == null) return;
    _lastStructuralFlush = DateTime.now();
    final addedPostIds = _noteKnownPosts(
      newRecords,
    ).difference({for (final r in _records) r.postId});
    final hadRecordsBefore = _records.isNotEmpty;
    final offset = _activeOffset;
    final isAwayFromTop = _isAwayFromTop(offset);
    final isUserScrolling =
        _activeAttached &&
        _activeController.hasClients &&
        _activeController.position.isScrollingNotifier.value;
    final shouldAutoScrollToTop =
        hadRecordsBefore &&
        addedPostIds.isNotEmpty &&
        !isAwayFromTop &&
        !isUserScrolling;
    // New or deleted records must not move the list: the card under the top
    // edge is held where it is (v1.11 batch 3). A read that changes nothing
    // restores the same offset, so pull-to-refresh is unchanged.
    final anchor = _captureAnchor();
    FrameTimingLog.instance.count('page_rebuild_records');
    setState(() {
      _markHiddenModesPending();
      _records = newRecords;
      if (hadRecordsBefore && isAwayFromTop && addedPostIds.isNotEmpty) {
        _pendingNewPostIds.addAll(addedPostIds);
      } else if (!isAwayFromTop) {
        _pendingNewPostIds.clear();
      }
      _loading = false;
      _dbError = null;
    });
    _syncRecordStates(newRecords);
    _updateItemCount();
    if (shouldAutoScrollToTop) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          unawaited(_scrollToTop());
        }
      });
    } else {
      _scheduleScroll(
        offset,
        anchorKey: anchor?.key,
        anchorDelta: anchor?.top ?? 0,
      );
    }
  }

  // ---------------------------------------------------------------- filtering

  bool _matchesBackupState(
    DriveBackupState state, {
    required bool hasCloudOnly,
  }) {
    switch (_backupFilter) {
      case BackupStatusFilter.all:
        return true;
      case BackupStatusFilter.backedUp:
        return state == DriveBackupState.done;
      case BackupStatusFilter.cloudMissing:
        return state == DriveBackupState.cloudMissing;
      case BackupStatusFilter.cloudOnly:
        return state == DriveBackupState.cloudOnly || hasCloudOnly;
      case BackupStatusFilter.unbacked:
        return state != DriveBackupState.done &&
            state != DriveBackupState.cloudMissing &&
            state != DriveBackupState.cloudOnly &&
            !hasCloudOnly;
    }
  }

  bool _matchesBackupFilter(HistoryRecord r) {
    if (_backupFilter == BackupStatusFilter.all) return true;
    if (_backupFilter == BackupStatusFilter.cloudOnly) {
      return r.files.any((file) => _inCloudOnlyFilter(r, file));
    }
    final state = DriveBackupCoordinator.instance.statusForRecord(r);
    return _matchesBackupState(
      state,
      hasCloudOnly: r.cloudOnlyFiles.isNotEmpty,
    );
  }

  bool _mediaEntryMatchesBackupFilter(HistoryRecord r, SavedMediaEntry entry) {
    if (_backupFilter == BackupStatusFilter.all) return true;
    if (_backupFilter == BackupStatusFilter.cloudOnly) {
      return [
        entry.image,
        entry.video,
      ].whereType<HistoryFile>().any((file) => _inCloudOnlyFilter(r, file));
    }
    final state = DriveBackupCoordinator.instance.statusForFile(r, entry.cover);
    return _matchesBackupState(
      state,
      hasCloudOnly: isCloudOnlyHistoryFile(entry.cover),
    );
  }

  bool _inCloudOnlyFilter(HistoryRecord record, HistoryFile file) {
    final drive = DriveBackupCoordinator.instance;
    if (isCloudOnlyHistoryFile(file)) {
      return !drive.isCloudMissingForAsset(
        DriveBackupCoordinator.assetIdForFile(record, file),
      );
    }
    if (!isMissingHistoryFile(file) &&
        (!_showDeleted || !isDeletedHistoryFile(file))) {
      return false;
    }
    final locator = GalleryLocatorService.instance;
    return drive.cloudFileId(record, file) != null &&
        locator.getAssetById(file.mediaId) == null &&
        locator.locateAsset(file, record.postId) == null;
  }

  List<HistoryRecord> get _filtered {
    final exact = _exactHits;
    if (_lookup?.replacesTextSearch ?? false) return exact;
    final exactKeys = {for (final r in exact) r.postKey};
    final matches = _searchActive
        ? _searchResults.values.map((r) => r.record)
        : _records;
    return exact.followedBy(
      matches.where((r) {
        if (exactKeys.contains(r.postKey)) return false;
        if (_platform != 'all' &&
            !SiteRegistry.current.sameSite(r.platform, _platform)) {
          return false;
        }
        if (!_matchesBackupFilter(r)) return false;
        if (_author != null && (r.authorName ?? '') != _author) return false;
        if (_tagId case final id?
            when !historyPostHasTag(_searchTags, r.postKey, id)) {
          return false;
        }
        if (_onlyFavorites && !_searchTags.isFavorite(r.postKey)) return false;
        return true;
      }),
    ).toList();
  }

  /// The posts the searched link or ID names. No filter hides them, and
  /// deleted ones are included: a saved post must not look unknown.
  List<HistoryRecord> get _exactHits => [
    for (final hit in _lookup?.records ?? const <HistoryRecord>[])
      _loadedRecord(hit.postKey) ?? hit,
  ];

  HistoryRecord? _loadedRecord(String postKey) =>
      _records.where((r) => r.postKey == postKey).firstOrNull;

  bool _isExactHit(HistoryRecord record) =>
      _lookup?.records.any((hit) => hit.postKey == record.postKey) ?? false;

  /// Whether the deleted files of [record] are shown.
  bool _showsDeletedOf(HistoryRecord record) =>
      _showDeleted || _isExactHit(record);

  bool get _searchActive =>
      _query.trim().isNotEmpty || _selectedSearchTags.isNotEmpty;

  Map<String, HistorySearchResult> get _searchResults {
    if (!identical(_records, _indexedRecords) ||
        !identical(_searchTags, _indexedTags)) {
      _indexedRecords = _records;
      _indexedTags = _searchTags;
      _searchIndex = HistorySearchIndex(_records, _searchTags);
      _cachedSearchResults = null;
    }
    return _cachedSearchResults ??= {
      for (final result in _searchIndex!.search(
        _query,
        scope: _searchScope,
        tagIds: _selectedSearchTags,
      ))
        result.record.postKey: result,
    };
  }

  Future<void> _refreshSearchTags({
    bool rebuild = true,
    bool onlyIfChanged = false,
  }) async {
    final revision = ++_tagReadRevision;
    try {
      final tags = await (await HistoryDb.instance()).readTagCatalog();
      if (!mounted || revision != _tagReadRevision) return;
      final first = !_tagsRead;
      _tagsRead = true;
      if (_searchTags.tags.isEmpty && tags.tags.isEmpty) {
        if (first && _view == HistoryView.tags) setState(() {});
        return;
      }
      if (onlyIfChanged && tags.sameLinksAs(_searchTags)) return;
      void update() {
        _searchTags = tags;
        _selectedSearchTags = _selectedSearchTags.intersection({
          for (final tag in tags.tags) tag.id,
        });
        // The tag was deleted or merged into another one.
        if (_tagId != null &&
            _tagId != untaggedHistoryTagId &&
            tags.tags.every((tag) => tag.id != _tagId)) {
          _tagId = null;
        }
      }

      if (rebuild) {
        setState(update);
        _updateItemCount();
      } else {
        update();
      }
    } catch (error) {
      DevLog.write('HIST', 'read history tags: $error');
    }
  }

  void _searchInputChanged(String value) {
    _searchDebounce?.cancel();
    final revision = ++_searchRevision;
    if (value.trim().isEmpty) {
      _applySearchQuery('', null);
      return;
    }
    _searchDebounce = Timer(
      const Duration(milliseconds: 200),
      () => unawaited(_runSearch(value, revision)),
    );
  }

  Future<void> _runSearch(String value, int revision) async {
    bool current() => mounted && _searchOpen && revision == _searchRevision;
    if (!current()) return;
    // Only for the log line, which waits for it. The results do not.
    final online = NetworkStatus.instance.hasNetwork();
    final input = classifyHistoryInput(value);
    // A word is searched at once. A post with this very ID is added on top.
    if (!input.exact) _applySearchQuery(value, null);
    var lookup = const HistoryPostLookup(kind: HistoryLookupKind.text);
    if (input.mayNamePost) {
      try {
        lookup = await lookupHistoryPost(
          value,
          await HistoryDb.instance(),
          resolve: widget.shortLinkResolver,
          onResolving: (lookup) {
            if (current()) _applySearchQuery(value, lookup);
          },
        );
      } catch (error) {
        // The message of a database error repeats the searched value.
        DevLog.write('HIST', 'search lookup failed: ${error.runtimeType}');
      }
      if (!current()) return;
      if (input.exact || lookup.records.isNotEmpty || lookup.removed) {
        _applySearchQuery(value, lookup);
      }
    }
    final results = _filtered.length;
    unawaited(
      online.then((online) => logHistorySearch(lookup, results, online: online)),
    );
  }

  /// Reads the searched post again after a change. A short link is not opened
  /// a second time.
  Future<void> _refreshLookup() async {
    final lookup = _lookup;
    final revision = _searchRevision;
    if (lookup == null || lookup.resolving) return;
    try {
      final fresh = await lookupHistoryPost(
        _query,
        await HistoryDb.instance(),
        online: false,
      );
      if (!mounted || revision != _searchRevision || _lookup != lookup) return;
      if (fresh.issue != null) return;
      for (final record in fresh.records) {
        final state = _recordStates[record.postId];
        if (state != null && !state.value.sameContent(record)) {
          state.value = record;
        }
      }
      _lookup = fresh;
    } catch (error) {
      DevLog.write('HIST', 'search lookup failed: ${error.runtimeType}');
    }
  }

  void _applySearchQuery(String query, HistoryPostLookup? lookup) {
    setState(() {
      _query = query;
      _lookup = lookup;
      _cachedSearchResults = null;
    });
    _afterPositionKeyChange();
    _updateItemCount();
  }

  void _resetSearch() {
    _searchDebounce?.cancel();
    _searchRevision++;
    _searchController.clear();
    _query = '';
    _searchScope = HistorySearchScope.all;
    _selectedSearchTags = const {};
    _lookup = null;
    _cachedSearchResults = null;
    _searchIndex = null;
    _indexedRecords = null;
    _indexedTags = null;
  }

  void _clearFilters() {
    setState(() {
      _platform = 'all';
      _backupFilter = BackupStatusFilter.all;
      _showDeleted = false;
      _onlyFavorites = false;
      _author = null;
      _tagId = null;
      _searchOpen = false;
      _resetSearch();
    });
    unawaited(_reload());
    _afterPositionKeyChange();
  }

  // ------------------------------------------------------------ post jumps

  int _jumpRevision = 0;

  /// While the list jumps to a post: the rows around it, and the height the
  /// others are given. The list lays out every row it passes in one frame, so
  /// real ones would hold it up for as long as hundreds of rows take to build.
  ({Set<String> real, double height})? _jumpRows;

  /// Shows one post in the post view and highlights it (v1.20 build 218).
  /// Filters and the search are only cleared when they hide it. A post that is
  /// deleted or unknown opens the search for its ID instead.
  /// Says how it ended, for the log: `ok`, `not_found` (the search opened),
  /// `selecting` (the selection was kept) or `cancelled` (a later jump, or the
  /// page went away).
  Future<String> showPost(String platform, String postId) async {
    final jump = ++_jumpRevision;
    final postKey = DriveBackupCoordinator.postKey(platform, postId);
    bool shown() => _filtered.any((record) => record.postKey == postKey);
    var record = _loadedRecord(postKey);
    if (record == null) {
      // The page may not have read the post yet.
      await _reload();
      if (!mounted || jump != _jumpRevision) return 'cancelled';
      _structuralTimer?.cancel();
      _flushStructuralRecords();
      record = _loadedRecord(postKey);
    }
    if (_selectionMode) {
      if (_view == HistoryView.posts && record != null && shown()) {
        return _revealPost(record, jump);
      }
      _showJumpHint('请先退出多选，再查看该帖子');
      return 'selecting';
    }
    if (record == null || record.isDeleted) {
      _searchPostId(postId);
      _showJumpHint('帖子已删除或不在当前列表中');
      return 'not_found';
    }
    if (_view != HistoryView.posts) {
      _rememberScrollNow();
      _beginModeSwitch(HistoryView.posts);
      setState(() => _view = HistoryView.posts);
      _updateItemCount();
    }
    if (!shown()) {
      _clearFilters();
      _showJumpHint('已清除筛选以显示该帖子');
    }
    return _revealPost(record, jump);
  }

  void _showJumpHint(String text) => ScaffoldMessenger.of(context)
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(text)));

  void _searchPostId(String postId) {
    _rememberScrollNow();
    if (_view != HistoryView.posts) _beginModeSwitch(HistoryView.posts);
    setState(() {
      _view = HistoryView.posts;
      _searchOpen = true;
      // Nobody is typing here.
      _focusSearch = false;
      _resetSearch();
      _searchController.text = postId;
    });
    unawaited(_refreshSearchTags());
    _afterPositionKeyChange();
    _updateItemCount();
    _searchInputChanged(postId);
  }

  /// Scrolls to [record] and highlights it.
  ///
  /// Only the cards near the viewport and the first one of each group exist,
  /// so the place of any other post is not known. It is estimated from the
  /// nearest cards before and after it. Every jump builds nearer ones, until
  /// the card itself exists and can be placed exactly.
  Future<String> _revealPost(HistoryRecord record, int jump) async {
    try {
      await _scrollToPost(record, jump);
      return mounted && jump == _jumpRevision ? 'ok' : 'cancelled';
    } finally {
      if (mounted && jump == _jumpRevision && _jumpRows != null) {
        setState(() => _jumpRows = null);
      }
    }
  }

  Future<void> _scrollToPost(HistoryRecord record, int jump) async {
    final target = _postKey(record);
    var placed = false;
    for (var frame = 0; frame < 60 && !placed; frame++) {
      await WidgetsBinding.instance.endOfFrame;
      if (!mounted || jump != _jumpRevision || _view != HistoryView.posts) {
        return;
      }
      if (_loading ||
          _pendingScroll != null ||
          !_activeAttached ||
          !_activeController.position.hasContentDimensions) {
        continue;
      }
      final order = {
        for (final (index, post) in [
          for (final group in _groupPosts(_filtered)) ...group.posts,
        ].indexed)
          _postKey(post): index,
      };
      final wanted = order[target];
      if (wanted == null) return;
      final position = _activeController.position;
      final viewport = position.viewportDimension;
      // Below the pinned date, with a part of the post before it in view.
      final margin = viewport * 0.15;
      double? topOf(String key) => _anchorTarget(
        _PendingScroll(offset: 0, anchorKey: key, anchorDelta: margin),
      );
      final exact = topOf(target);
      double destination;
      if (exact != null) {
        destination = exact;
      } else {
        var before = (index: 0, top: 0.0);
        var after = (index: order.length, top: position.maxScrollExtent);
        for (final MapEntry(:key, value: index) in order.entries) {
          final nearer = index < wanted
              ? index >= before.index
              : index < after.index;
          if (!nearer || !_anchors.containsKey(key)) continue;
          final top = topOf(key);
          if (top == null) continue;
          if (index < wanted) {
            before = (index: index, top: top);
          } else {
            after = (index: index, top: top);
          }
        }
        destination =
            before.top +
            (after.top - before.top) *
                (wanted - before.index) /
                (after.index - before.index);
        // The estimate is where the list already is, and the card is still
        // missing: it is just outside, in the other column.
        if ((destination - position.pixels).abs() <= 1) {
          destination += frame.isEven ? viewport / 2 : -viewport / 2;
        }
      }
      destination = destination.clamp(0.0, position.maxScrollExtent);
      placed = exact != null && (position.pixels - destination).abs() <= 1;
      if (placed) break;
      if (_jumpRows == null &&
          (_searchOpen || _layout == HistoryLayout.list) &&
          (destination - position.pixels).abs() > viewport * 2) {
        final height = _builtRowHeight(order.keys);
        if (height != null) {
          final around = (viewport / height).ceil() + 2;
          setState(() {
            _jumpRows = (
              real: {
                for (final MapEntry(:key, value: index) in order.entries)
                  if ((index - wanted).abs() <= around) key,
              },
              height: height,
            );
          });
        }
      }
      _activeController.jumpTo(destination);
    }
    if (!placed) return;
    _scrollMemory.remember(_positionKey, _activeController.position.pixels);
    _updateScrollMetrics();
    _highlight({record.postId});
  }

  double? _builtRowHeight(Iterable<String> keys) {
    for (final key in keys) {
      final box = _anchors[key]?.currentContext?.findRenderObject();
      if (box is RenderBox && box.hasSize && box.size.height > 0) {
        return box.size.height;
      }
    }
    return null;
  }

  // ------------------------------------------------------- scroll positions

  /// The position the list is remembered at: mode + filter + sort (v1.11 batch
  /// 3). The layout is deliberately not part of it — switching 瀑布流 ↔ 列表
  /// keeps the card the user was looking at instead of starting a new position.
  HistoryScrollKey get _positionKey => HistoryScrollKey(
    view: _view.name,
    author: _author,
    platform: _platform,
    backup: _onlyFavorites ? '${_backupFilter.name}|fav' : _backupFilter.name,
    query: _selectedSearchTags.isEmpty && _searchScope == HistorySearchScope.all
        ? _query
        : '$_query|${_searchScope.name}|${(_selectedSearchTags.toList()..sort()).join(",")}',
    sort: _sort.name,
    creatorSort: _creatorSort.name,
    creatorSortDescending: _creatorSortDescending,
    tag: _tagId,
    tagSort: '${_tagSort.name}${_tagSortDescending ? '-' : '+'}',
  );

  ScrollController get _activeController =>
      _modeScroll.putIfAbsent(_view, () => _newController(_view));

  ScrollController _newController(HistoryView view) {
    final created = ScrollController();
    // Every scroll is remembered at the key it belongs to, so switching away
    // and back always finds the place it was left at.
    created.addListener(() {
      if (view == _view) {
        _rememberScrollNow();
        _updateScrollMetrics();
      }
    });
    return created;
  }

  Widget _wrapFirstRow(bool isFirst, Widget child) {
    if (!isFirst) return child;
    return KeyedSubtree(key: _firstRowKey, child: child);
  }

  double? _measureFirstRowThreshold(double offset) {
    final itemCtx = _firstRowKey.currentContext;
    if (itemCtx != null) {
      final itemBox = itemCtx.findRenderObject() as RenderBox?;
      if (itemBox != null && itemBox.attached && itemBox.hasSize) {
        final viewport = RenderAbstractViewport.maybeOf(itemBox);
        if (viewport != null) {
          final revealOffset = viewport.getOffsetToReveal(itemBox, 0.0).offset;
          if (revealOffset.isFinite && revealOffset >= 0) {
            final threshold = revealOffset + itemBox.size.height;
            if (threshold.isFinite && threshold > 0) {
              _cachedFirstRowThreshold = threshold;
            }
          }
        }
      }
    }
    return _cachedFirstRowThreshold;
  }

  bool _isAwayFromTop(double offset) {
    final threshold = _measureFirstRowThreshold(offset);
    if (threshold == null) {
      return offset > _scrollHysteresisDp;
    }
    final hideThreshold = (threshold - _scrollHysteresisDp).clamp(
      0.0,
      double.infinity,
    );
    return _showScrollToTop ? offset > hideThreshold : offset > threshold;
  }

  void _updateScrollMetrics() {
    if (!mounted || !_activeAttached) return;
    final controller = _activeController;
    if (!controller.hasClients) return;
    final offset = controller.offset;

    final shouldShow = _isAwayFromTop(offset);

    if (shouldShow != _showScrollToTop) {
      setState(() {
        _showScrollToTop = shouldShow;
      });
    }

    // D3: User manually scrolls back to top -> dismiss new content banner and highlight
    if ((!shouldShow || offset <= 10.0) && _pendingNewPostIds.isNotEmpty) {
      _consumePendingNewPosts();
    }
  }

  void _consumePendingNewPosts() {
    if (_pendingNewPostIds.isEmpty) return;
    final posts = Set<String>.from(_pendingNewPostIds);
    _pendingNewPostIds.clear();
    _highlight(posts);
  }

  void _highlight(Set<String> postIds) {
    _highlightTimer?.cancel();
    setState(() => _highlightedPostIds = postIds);
    _highlightTimer = Timer(const Duration(milliseconds: 1500), () {
      if (!mounted) return;
      setState(() {
        _highlightedPostIds.clear();
      });
    });
  }

  Future<void> _onTapNewContentBanner() async {
    _consumePendingNewPosts();
    await _scrollToTop();
  }

  Widget _buildNewContentBanner() {
    final count = _pendingNewPostIds.length;
    final show = count > 0;
    return AnimatedOpacity(
      opacity: show ? 1.0 : 0.0,
      duration: const Duration(milliseconds: 250),
      curve: Curves.easeInOut,
      child: IgnorePointer(
        ignoring: !show,
        child: Material(
          elevation: 4,
          borderRadius: BorderRadius.circular(20),
          color: Theme.of(context).colorScheme.primaryContainer,
          shadowColor: Colors.black26,
          child: InkWell(
            key: const ValueKey('history_new_content_banner'),
            borderRadius: BorderRadius.circular(20),
            onTap: _onTapNewContentBanner,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    Icons.arrow_upward_rounded,
                    size: 16,
                    color: Theme.of(context).colorScheme.onPrimaryContainer,
                  ),
                  const SizedBox(width: 6),
                  Text(
                    '有 $count 条新内容 ↑',
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      color: Theme.of(context).colorScheme.onPrimaryContainer,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  static const double _highlightBorder = 2;

  /// Height of a waterfall cell [width] wide: the card, plus the border
  /// [_highlightWrapper] keeps around it (transparent unless highlighted).
  static double _cellHeight(double width, double Function(double) cardHeight) =>
      cardHeight((width - 2 * _highlightBorder).clamp(0, double.infinity)) +
      2 * _highlightBorder;

  Widget _highlightWrapper(String postId, Widget child) {
    final isHighlighted = _highlightedPostIds.contains(postId);
    return AnimatedContainer(
      duration: const Duration(milliseconds: 300),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(AppTokens.cardRadius),
        border: Border.all(
          color: isHighlighted
              ? Theme.of(context).colorScheme.primary
              : Colors.transparent,
          width: _highlightBorder,
        ),
      ),
      child: child,
    );
  }

  Future<void> _scrollToTop() async {
    if (!_activeAttached) return;
    final controller = _activeController;
    if (!controller.hasClients) return;
    final offset = controller.offset;
    if (offset <= 0) return;
    final viewportHeight = controller.position.hasViewportDimension
        ? controller.position.viewportDimension
        : 800.0;

    // Jump to one screen below the top, then animate the last screen. Animating
    // the whole way builds every card it passes and decodes its thumbnails,
    // which evicts the first screen from the image cache right before the
    // user gets there.
    final start = offset < viewportHeight ? offset : viewportHeight;
    final diagnostics = ThumbnailDiagnostics.instance;
    final preloadSize =
        _view == HistoryView.creators || _view == HistoryView.tags
        ? LocalThumbnailTiers.small
        : LocalThumbnailTiers.medium;
    // Only the slots the first screen will show count towards cache_hit —
    // build 138 measured 167/824 because every card built on the way was
    // counted too (build 139).
    diagnostics.scrollTopStarted(_firstScreenKeys());
    // Preload in parallel without blocking the scroll jump/animation;
    // awaiting sequential getAssetByIdAsync calls before jumpTo inflated
    // first_screen_ms by 500-700ms even on 100% cache hit.
    unawaited(
      _firstScreenAssets().then((firstAssets) {
        if (firstAssets.isNotEmpty && mounted) {
          return VerifiedAssetImage.preloadFirstScreen(
            context,
            firstAssets,
            thumbnailSize: preloadSize,
          );
        }
      }),
    );
    if (offset > start) controller.jumpTo(start);
    // Short: the remaining distance is at most one screen.
    final durationMs = (start / viewportHeight * 300).clamp(120, 300).toInt();
    try {
      await controller.animateTo(
        0.0,
        duration: Duration(milliseconds: durationMs),
        curve: Curves.easeOutCubic,
      );
    } finally {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        diagnostics.scrollTopSettled();
      });
    }
  }

  /// Card-slot keys (`<recordId>|<mediaId>`) of the first screen of the
  /// current mode, in display order, capped at 12 — a generous first screen
  /// on any phone. Slots whose record has no id or whose file has no local
  /// media id are skipped: their thumbs cannot match a key anyway.
  Set<String> _firstScreenKeys() {
    final keys = <String>{};
    switch (_view) {
      case HistoryView.posts:
        for (final r in _filtered.take(12)) {
          final key = _coverSlotKey(r);
          if (key != null) keys.add(key);
        }
      case HistoryView.all:
        for (final group in _groupMedia(_filtered)) {
          for (final ref in group.media) {
            if (keys.length >= 16) break;
            final key = _mediaSlotKey(ref.record, ref.itemIndex);
            if (key != null) keys.add(key);
          }
          if (keys.length >= 16) break;
        }
      case HistoryView.creators:
        for (final group in _creatorGroups(_filtered)) {
          for (final ref in group.thumbs) {
            if (keys.length >= 12) break;
            final key = _mediaSlotKey(ref.record, ref.itemIndex);
            if (key != null) keys.add(key);
          }
          if (keys.length >= 12) break;
        }
      case HistoryView.tags:
        for (final ref in _tagCovers().take(12)) {
          final key = _mediaSlotKey(ref.record, ref.itemIndex);
          if (key != null) keys.add(key);
        }
    }
    return keys;
  }

  /// Resolves up to 12 first-screen [AssetEntity] objects matching [_firstScreenKeys]
  /// for the active view mode, so `preloadFirstScreen` warms the exact same slots.
  Future<List<AssetEntity>> _firstScreenAssets() async {
    final assets = <AssetEntity>[];
    final locator = GalleryLocatorService.instance;

    Future<void> addMedia(HistoryRecord r, int itemIndex) async {
      if (r.id == null) return;
      for (final f in r.files) {
        if (f.itemIndex == itemIndex &&
            f.mediaId != null &&
            f.mediaId!.isNotEmpty) {
          final entity =
              locator.getAssetById(f.mediaId) ??
              await locator.getAssetByIdAsync(f.mediaId);
          if (entity != null) assets.add(entity);
          return;
        }
      }
    }

    switch (_view) {
      case HistoryView.posts:
        for (final r in _filtered.take(12)) {
          if (r.id == null) continue;
          final candidates = _showDeleted
              ? r.visibleFilesWithDeleted
              : r.visibleFiles;
          for (final f in candidates) {
            final entity =
                locator.getAssetById(f.mediaId) ??
                await locator.getAssetByIdAsync(f.mediaId) ??
                locator.locateAsset(f, r.postId);
            if (entity != null) {
              assets.add(entity);
              break;
            }
          }
        }
      case HistoryView.all:
        for (final group in _groupMedia(_filtered)) {
          for (final ref in group.media) {
            if (assets.length >= 16) break;
            await addMedia(ref.record, ref.itemIndex);
          }
          if (assets.length >= 16) break;
        }
      case HistoryView.creators:
        for (final group in _creatorGroups(_filtered)) {
          for (final ref in group.thumbs) {
            if (assets.length >= 12) break;
            await addMedia(ref.record, ref.itemIndex);
          }
          if (assets.length >= 12) break;
        }
      case HistoryView.tags:
        for (final ref in _tagCovers().take(12)) {
          await addMedia(ref.record, ref.itemIndex);
        }
    }
    return assets;
  }

  /// Key of the slot [HistoryThumb] fills for a specific file of [r].
  String? _mediaSlotKey(HistoryRecord r, int itemIndex) {
    if (r.id == null) return null;
    for (final f in r.files) {
      if (f.itemIndex == itemIndex &&
          f.mediaId != null &&
          f.mediaId!.isNotEmpty) {
        return '${r.id}|${f.mediaId}';
      }
    }
    return null;
  }

  /// Key of the cover slot [HistoryThumb] fills for [r] (no itemIndex): the
  /// first visible file the gallery locator resolves to an asset, mirroring
  /// the widget's own lookup.
  String? _coverSlotKey(HistoryRecord r) {
    if (r.id == null) return null;
    final locator = GalleryLocatorService.instance;
    final candidates = _showDeleted
        ? r.visibleFilesWithDeleted
        : r.visibleFiles;
    for (final f in candidates) {
      final asset =
          locator.getAssetById(f.mediaId) ?? locator.locateAsset(f, r.postId);
      if (asset != null) return '${r.id}|${asset.id}';
    }
    return null;
  }

  Widget _buildScrollToTopButton() {
    return AnimatedOpacity(
      opacity: _showScrollToTop ? 1.0 : 0.0,
      duration: const Duration(milliseconds: 250),
      curve: Curves.easeInOut,
      child: IgnorePointer(
        ignoring: !_showScrollToTop,
        child: Material(
          elevation: 4,
          shape: const CircleBorder(),
          color: Theme.of(context).colorScheme.surface,
          shadowColor: Colors.black26,
          child: Tooltip(
            message: '返回顶部',
            child: InkWell(
              key: const ValueKey('history_scroll_to_top_button'),
              customBorder: const CircleBorder(),
              onTap: _scrollToTop,
              child: const SizedBox(
                width: 44,
                height: 44,
                child: Center(
                  child: Icon(Icons.arrow_upward_rounded, size: 22),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  bool get _activeAttached =>
      _activeController.hasClients && _activeController.positions.length == 1;

  double get _activeOffset => _activeAttached
      ? _activeController.position.pixels
      : (_scrollMemory.offsetFor(_positionKey) ?? 0);

  void _rememberScrollNow() {
    if (!_activeAttached) return;
    _scrollMemory.remember(_positionKey, _activeController.position.pixels);
  }

  /// After a filter or sort change: back to the top, except when the change
  /// goes back to the unfiltered list, which returns to where it was left.
  void _afterPositionKeyChange() {
    _cachedFirstRowThreshold = null;
    _pendingNewPostIds.clear();
    _highlightedPostIds.clear();
    final key = _positionKey;
    final remembered = _scrollMemory.offsetFor(key);
    final destination = destinationForChange(key, remembered: remembered);
    _scheduleScroll(
      destination == ScrollDestination.remembered ? remembered! : 0,
    );
  }

  /// A position for the list of the mode in view.
  ///
  /// [anchorKey] and [anchorDelta] name the card the user was looking at: when
  /// it is there after the rebuild, the list is put back so that card sits
  /// where it sat before. Nothing is applied before the target list has been
  /// laid out with a real height — restoring earlier is what clamped the offset
  /// away in build 55.
  void _scheduleScroll(
    double offset, {
    String? anchorKey,
    double anchorDelta = 0,
  }) {
    _pendingScroll = _PendingScroll(
      offset: offset,
      anchorKey: anchorKey,
      anchorDelta: anchorDelta,
    );
    _pendingFrames = 0;
    WidgetsBinding.instance.addPostFrameCallback(_applyPendingScroll);
  }

  void _applyPendingScroll(Duration _) {
    final pending = _pendingScroll;
    if (pending == null || !mounted) return;
    // Still reading, or nothing to lay out yet: wait for a frame with content.
    if (_loading || _dbError != null || _filtered.isEmpty) {
      _retryPendingScroll();
      return;
    }
    if (!_activeAttached || !_activeController.position.hasContentDimensions) {
      _retryPendingScroll();
      return;
    }
    final position = _activeController.position;
    final max = position.hasContentDimensions ? position.maxScrollExtent : 0.0;
    double? anchorOffset;
    if (pending.anchorKey != null) {
      anchorOffset = _anchorTarget(pending);
      // The card may not be built yet in the list that just replaced the old
      // one; a few frames are worth waiting for before falling back to the
      // pixel offset (which the new layout cannot compare to the old one).
      if (anchorOffset == null && _pendingFrames <= 8) {
        _retryPendingScroll();
        return;
      }
    }
    final resolved = resolveOffset(anchorOffset ?? pending.offset, max);
    _pendingScroll = null;
    if ((position.pixels - resolved).abs() > 0.5) {
      _activeController.jumpTo(resolved);
    }
    _scrollMemory.remember(_positionKey, resolved);
    _updateScrollMetrics();
  }

  /// Where the anchored card is now, or null when it is not built (yet).
  double? _anchorTarget(_PendingScroll pending) {
    final key = pending.anchorKey;
    if (key == null) return null;
    final box = _anchors[key]?.currentContext?.findRenderObject();
    if (box is! RenderBox || !box.attached) return null;
    final viewport = RenderAbstractViewport.maybeOf(box);
    if (viewport == null) return null;
    final reveal = viewport.getOffsetToReveal(box, 0).offset;
    if (!reveal.isFinite) return null;
    return anchorRestoreOffset(reveal: reveal, delta: pending.anchorDelta);
  }

  void _retryPendingScroll() {
    // A handful of frames is enough for a read to land and lay out; after that
    // the position is left alone instead of fighting the page.
    if (_pendingFrames++ > 120) {
      _pendingScroll = null;
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback(_applyPendingScroll);
  }

  /// The card under the top edge right now, and where it sits, for a data
  /// update or a layout switch that is about to reorder the list.
  ScrollAnchor? _captureAnchor({
    AnchorPreference preference = AnchorPreference.visible,
  }) {
    if (!_activeAttached) return null;
    final offset = _activeController.position.pixels;
    final candidates = <ScrollAnchor>[];
    for (final entry in _anchors.entries) {
      final box = entry.value.currentContext?.findRenderObject();
      if (box is! RenderBox || !box.attached) continue;
      final viewport = RenderAbstractViewport.maybeOf(box);
      if (viewport == null) continue;
      // Same measure as the restore below: where the list would have to stand
      // for this card to touch the top edge. `reveal - offset` is how far the
      // card is from the edge (negative: it starts above it).
      final reveal = viewport.getOffsetToReveal(box, 0).offset;
      if (!reveal.isFinite) continue;
      candidates.add(
        ScrollAnchor(
          key: entry.key,
          top: reveal - offset,
          height: box.size.height,
        ),
      );
    }
    final anchor = pickAnchor(candidates, preference: preference);
    return anchor;
  }

  /// Wraps a card with the key the anchor rules find it by (v1.11 batch 3).
  /// The card keeps its own key, so nothing about the list's own diffing
  /// changes.
  Widget _anchored(String itemKey, DateTime date, Widget child) {
    _anchorDates[itemKey] = date;
    return KeyedSubtree(
      key: _anchors.putIfAbsent(itemKey, GlobalKey.new),
      child: child,
    );
  }

  String? _visibleScrollMonth() {
    if (_view == HistoryView.creators || _view == HistoryView.tags) {
      return null;
    }
    final key = _captureAnchor()?.key;
    final date = _anchorDates[key];
    final record = _records
        .where(
          (r) => key == _postKey(r) || key?.startsWith('m${r.id}:') == true,
        )
        .firstOrNull;
    return switch (_sort) {
      HistorySort.latest || HistorySort.earliest =>
        date == null ? null : '${date.year} 年 ${date.month} 月',
      HistorySort.type => record == null ? null : postKindLabel(record),
      HistorySort.author => record?.authorName ?? '未知作者',
      HistorySort.mostFiles =>
        record == null
            ? null
            : historyItemCountRange(savedMediaEntryCount(record.savedFiles)),
    };
  }

  // -------------------------------------------------------------- selection

  String _postKey(HistoryRecord r) => 'p${r.id}';
  String _mediaKey(HistoryRecord r, int itemIndex) => 'm${r.id}:$itemIndex';

  /// A search row wraps its text anew beside the checkbox and gets another
  /// height. Holds the first row where it is; other rows keep their height.
  void _holdSearchRows() {
    if (!_searchOpen || _view != HistoryView.posts || !_activeAttached) return;
    final anchor = _captureAnchor();
    if (anchor == null) return;
    _scheduleScroll(
      _activeOffset,
      anchorKey: anchor.key,
      anchorDelta: anchor.top,
    );
  }

  void _enterSelection(String key) {
    HapticFeedback.mediumImpact();
    _holdSearchRows();
    setState(() {
      _selectionMode = true;
      _selected
        ..clear()
        ..add(key);
      _selectionFocusKey = _hasSelectionPanel ? key : null;
    });
    _selectionOverlay.show();
    widget.onSelectionModeChanged?.call(true);
    _checkSelectionPanel(reveal: true);
  }

  bool get _hasSelectionPanel => switch (SelectionBarStyleController.current) {
    SelectionBarStyle.c || SelectionBarStyle.d => true,
    _ => false,
  };

  double get _selectionFooterSpace => _selectionMode && _hasSelectionPanel
      ? (_selectionPanelOverlap + 12).clamp(0.0, double.infinity)
      : 0;

  SliverToBoxAdapter _selectionFooter(double spacing) => SliverToBoxAdapter(
    child: SizedBox(
      key: const Key('history_selection_footer'),
      height: spacing + _selectionFooterSpace,
    ),
  );

  void _selectionStyleChanged() {
    if (!_selectionMode) return;
    setState(() {
      _selectionPanelOverlap = 0;
      _selectionPanelGrew = false;
      _selectionFocusKey = null;
    });
    _checkSelectionPanel();
  }

  void _checkSelectionPanel({bool reveal = false}) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_selectionMode || !_hasSelectionPanel) return;
      final panel = _selectionPanelKey.currentContext?.findRenderObject();
      final viewport = _selectionViewportKey.currentContext?.findRenderObject();
      if (panel is! RenderBox ||
          !panel.hasSize ||
          viewport is! RenderBox ||
          !viewport.hasSize) {
        return;
      }
      final panelTop = panel.localToGlobal(Offset.zero).dy;
      final viewportBottom = viewport
          .localToGlobal(Offset(0, viewport.size.height))
          .dy;
      final overlap = viewportBottom - panelTop;
      if (overlap != _selectionPanelOverlap) {
        _selectionPanelGrew |= overlap > _selectionPanelOverlap;
        setState(() => _selectionPanelOverlap = overlap);
        if (reveal) {
          _checkSelectionPanel(reveal: true);
          return;
        }
      }
      if (!reveal) return;

      final focusKey = _selectionFocusKey;
      final grew = _selectionPanelGrew;
      _selectionFocusKey = null;
      _selectionPanelGrew = false;
      if (focusKey == null || !grew || !_activeAttached) return;
      final card = _anchors[focusKey]?.currentContext?.findRenderObject();
      if (card is! RenderBox || !card.hasSize) return;
      final cardBottom = card.localToGlobal(Offset(0, card.size.height)).dy;
      if (cardBottom <= panelTop) return;
      final position = _activeController.position;
      final target = (position.pixels + cardBottom - panelTop + 12).clamp(
        position.minScrollExtent,
        position.maxScrollExtent,
      );
      unawaited(
        position.animateTo(
          target,
          duration: const Duration(milliseconds: 200),
          curve: Curves.easeOutCubic,
        ),
      );
    });
  }

  FreeSpaceLocalEstimate _freeableEstimateForRecord(
    HistoryRecord record, {
    Set<int>? onlyItemIndices,
  }) {
    return FreeSpaceService.localFreeableForRecord(
      record,
      onlyItemIndices: onlyItemIndices,
      activeDownloadBatch: _downloadBatches[record.postId],
    );
  }

  Future<void> _freeSpaceForRecords(
    List<HistoryRecord> records, {
    Set<int>? onlyItemIndices,
    Map<int, Set<int>>? onlyItemIndicesByRecordId,
    int? totalSelectedPostCount,
  }) async {
    var fileCount = 0;
    var estimatedBytes = 0;
    final targetRecords = <HistoryRecord>[];
    for (final r in records) {
      final items = onlyItemIndicesByRecordId?[r.id ?? 0] ?? onlyItemIndices;
      final est = _freeableEstimateForRecord(r, onlyItemIndices: items);
      if (est.fileCount > 0) {
        targetRecords.add(r);
        fileCount += est.fileCount;
        estimatedBytes += est.estimatedBytes;
      }
    }
    if (targetRecords.isEmpty || fileCount == 0 || !mounted) return;

    var favoriteFiles = 0;
    try {
      final favorites = await (await HistoryDb.instance()).favoritePostKeys();
      for (final r in targetRecords) {
        if (!favorites.contains(r.postKey)) continue;
        final items = onlyItemIndicesByRecordId?[r.id ?? 0] ?? onlyItemIndices;
        favoriteFiles += _freeableEstimateForRecord(
          r,
          onlyItemIndices: items,
        ).fileCount;
      }
    } catch (error) {
      DevLog.write('FREE', 'read favourites: ${error.runtimeType}');
    }
    if (!mounted) return;

    String? partialNotice;
    if (totalSelectedPostCount != null &&
        totalSelectedPostCount > targetRecords.length) {
      final skippedPosts = totalSelectedPostCount - targetRecords.length;
      final mb = formatFreeSpaceMb(estimatedBytes);
      partialNotice =
          '将释放 ${targetRecords.length} 个帖子中的 $fileCount 个文件，约 $mb MB。另外 $skippedPosts 个帖子没有可以释放的文件。';
    }

    await runFreeSpaceUiFlow(
      context,
      records: targetRecords,
      fileCount: fileCount,
      estimatedBytes: estimatedBytes,
      partialNotice: partialNotice,
      favoriteFiles: favoriteFiles,
      onlyItemIndices: onlyItemIndices,
      runner:
          (
            recs, {
            Set<int>? onlyItemIndices,
            FreeSpaceCancelToken? cancelToken,
            void Function(FreeSpaceProgress progress)? onProgress,
          }) => FreeSpaceService.instance.freeSpaceForRecords(
            recs,
            onlyItemIndices: onlyItemIndices,
            onlyItemIndicesByRecordId: onlyItemIndicesByRecordId,
            cancelToken: cancelToken,
            onProgress: onProgress,
          ),
      onUpdated: () async {
        final db = await HistoryDb.instance();
        for (final r in targetRecords) {
          final id = r.id;
          if (id == null) continue;
          final fresh = await db.getById(id);
          if (fresh != null && mounted) {
            _recordStateOf(fresh).value = fresh;
          }
        }
        if (mounted) await _reload();
      },
    );
  }

  Future<bool> _confirmPartialSelectionAction({
    required String title,
    required String message,
    required String confirmLabel,
  }) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(title),
        content: Text(message),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(confirmLabel),
          ),
        ],
      ),
    );
    return confirmed == true;
  }

  Future<void> _backupRecords(
    List<HistoryRecord> records, {
    int? totalSelectedPostCount,
  }) async {
    if (records.isEmpty) return;
    if (totalSelectedPostCount != null &&
        totalSelectedPostCount > records.length) {
      final skipped = totalSelectedPostCount - records.length;
      final ok = await _confirmPartialSelectionAction(
        title: '备份所选帖子',
        message: '将备份 ${records.length} 个帖子，另外 $skipped 个已经备份。',
        confirmLabel: '备份',
      );
      if (!ok || !mounted) return;
    }
    try {
      final auth = await DrivePrototypeService.getAuthState();
      if (!auth.signedIn || !auth.hasDriveScope || auth.needsReauth) {
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: const Text('请先连接 Google Drive 后再备份'),
            action: SnackBarAction(
              label: '去连接',
              onPressed: () {
                Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => const CloudBackupPage(),
                  ),
                );
              },
            ),
          ),
        );
        return;
      }
      final count = await DriveBackupCoordinator.instance.enqueuePosts(records);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(count > 0 ? '已加入 $count 个文件到上传队列' : '所选帖子已在队列或无需上传'),
        ),
      );
    } catch (_) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('加入备份队列失败，请稍后重试')));
    }
  }

  void _exitSelection() {
    _holdSearchRows();
    setState(() {
      _selectionMode = false;
      _selectionPanelOverlap = 0;
      _selectionPanelGrew = false;
      _selectionFocusKey = null;
      _selected.clear();
    });
    _selectionOverlay.hide();
    widget.onSelectionModeChanged?.call(false);
  }

  void _toggleSelection(String key) {
    setState(() {
      if (_selected.contains(key)) {
        _selected.remove(key);
      } else {
        _selected.add(key);
      }
    });
    if (SelectionBarStyleController.current == SelectionBarStyle.d) {
      _selectionFocusKey = key;
      _selectionPanelGrew = false;
    }
  }

  /// The set of all selectable keys in the current view.
  Set<String> get _allKeys {
    if (_view == HistoryView.posts) {
      return {
        for (final r in _filtered)
          if (_canSelect(r)) _postKey(r),
      };
    }
    if (_view == HistoryView.all) {
      final keys = <String>{};
      for (final r in _filtered) {
        for (final entry in pairSavedMedia(r.savedFiles)) {
          keys.add(_mediaKey(r, entry.itemIndex));
        }
      }
      return keys;
    }
    return {};
  }

  void _selectAll() {
    final keys = _allKeys;
    setState(() {
      _selectionFocusKey = null;
      if (_selected.length == keys.length) {
        _selected.clear();
      } else {
        _selected
          ..clear()
          ..addAll(keys);
      }
    });
  }

  List<HistoryRecord> get _selectedRecords {
    final ids = <int>{
      for (final k in _selected)
        if (k.startsWith('p'))
          int.tryParse(k.substring(1)) ?? -1
        else if (k.startsWith('m'))
          int.tryParse(k.substring(1).split(':').first) ?? -1,
    }..remove(-1);
    return _records.where((r) => ids.contains(r.id)).toList();
  }

  List<HistThumbRef> get _selectedMedia {
    final refs = <HistThumbRef>[];
    for (final k in _selected) {
      if (!k.startsWith('m')) continue;
      final parts = k.substring(1).split(':');
      if (parts.length != 2) continue;
      final id = int.tryParse(parts[0]);
      final idx = int.tryParse(parts[1]);
      if (id == null || idx == null) continue;
      HistoryRecord? record;
      for (final r in _records) {
        if (r.id == id) {
          record = r;
          break;
        }
      }
      if (record != null) refs.add(HistThumbRef(record, idx));
    }
    return refs;
  }

  // ----------------------------------------------------------------- actions

  Future<void> _restoreCloudFiles(
    List<(HistoryRecord, HistoryFile)> files,
  ) async {
    if (files.isEmpty) return;
    final pendingAssetIds = <String>{
      for (final (record, file) in files)
        for (final member in record.files)
          if (member.itemIndex == file.itemIndex)
            DriveBackupCoordinator.assetIdForFile(record, member),
    };
    final coordinator = DriveBackupCoordinator.instance;
    if (pendingAssetIds.any(coordinator.isRestoringAsset)) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(restoreRejectionMessage('already_restoring'))),
      );
      return;
    }
    coordinator.markRestorePending(pendingAssetIds);
    String message;
    try {
      final ids = await enqueueRestoreGroups(
        files,
        enqueue: TransferClient().enqueueDriveRestore,
        confirmMissingXmp: () async {
          if (!mounted) return false;
          return await showDialog<bool>(
                context: context,
                builder: (ctx) => AlertDialog(
                  title: const Text('只恢复照片和视频？'),
                  content: const Text(
                    '暂时无法获取来源信息文件（XMP）。恢复后仍可在 EasySave 中播放实况，部分来源信息可能缺失。系统相册可能分开显示照片和视频。',
                  ),
                  actions: [
                    TextButton(
                      onPressed: () => Navigator.pop(ctx, false),
                      child: const Text('取消'),
                    ),
                    FilledButton(
                      onPressed: () => Navigator.pop(ctx, true),
                      child: const Text('只恢复照片和视频'),
                    ),
                  ],
                ),
              ) ?? false;
        },
      );
      if (ids == null) {
        DriveBackupCoordinator.instance.clearRestorePending(pendingAssetIds);
        return;
      }
      if (ids.isEmpty) {
        DriveBackupCoordinator.instance.clearRestorePending(pendingAssetIds);
      }
      message = ids.isEmpty ? '没有可恢复的文件' : '已加入从云端恢复队列';
    } on PlatformException catch (error) {
      DriveBackupCoordinator.instance.clearRestorePending(pendingAssetIds);
      message = restoreRejectionMessage(error.code);
    } catch (_) {
      message = '无法开始从云端恢复';
    }
    if (mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(message)));
    }
  }

  Future<void> _openOriginal(String url) async {
    final uri = Uri.tryParse(url);
    if (uri != null) {
      await launchUrl(uri, mode: LaunchMode.externalApplication);
    }
  }

  Future<void> _reparse(HistoryRecord record) async {
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Row(
          children: [
            SizedBox(
              width: 16,
              height: 16,
              child: CircularProgressIndicator(
                strokeWidth: 2,
                color: Colors.white,
              ),
            ),
            SizedBox(width: 12),
            Text('正在重新解析...'),
          ],
        ),
        duration: Duration(seconds: 10),
      ),
    );
    try {
      final outcome = await parsePostOutcome(
        record.postUrl,
        source: 'history_refresh',
        forceRefresh: true,
      );
      if (!mounted) return;
      ScaffoldMessenger.of(context).hideCurrentSnackBar();
      // Awaited so a multi-select "重下" opens the next post only after this
      // preview page closes.
      await PreviewPage.open(
        context,
        post: outcome.data,
        rawImages: outcome.rawImages,
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).hideCurrentSnackBar();

      final isLoginRequired =
          e is ParseFailure &&
          e.code == ParseErrorCode.loginRequired &&
          loginSiteIds.contains(platformFromKey(record.platform));
      final cachedPost = record.toPost();
      if (cachedPost.items.isNotEmpty) {
        unawaited(PreviewPage.open(context, post: cachedPost));
        if (isLoginRequired) {
          final platform = platformFromKey(record.platform);
          LoginExpiredBus.markParseLoginRequired(platform);
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: const Text('已使用本地记录打开预览（重新解析需登录）'),
              action: SnackBarAction(
                label: '去登录',
                onPressed: () async {
                  final loggedIn = await Navigator.of(context).push<bool>(
                    MaterialPageRoute<bool>(
                      builder: (_) => LoginPage(platform: platform),
                    ),
                  );
                  if (loggedIn == true && mounted) await _reparse(record);
                },
              ),
            ),
          );
        } else if (e is ParseFailure && e.code == ParseErrorCode.network) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: const Text('网络不可用，已使用本地记录打开预览'),
              action: SnackBarAction(
                label: '重试',
                onPressed: () {
                  if (mounted) unawaited(_reparse(record));
                },
              ),
            ),
          );
        }
        return;
      }

      if (isLoginRequired) {
        final platform = platformFromKey(record.platform);
        LoginExpiredBus.markParseLoginRequired(platform);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: const Text('该内容需要登录后查看，请先登录'),
            action: SnackBarAction(
              label: '去登录',
              onPressed: () async {
                final loggedIn = await Navigator.of(context).push<bool>(
                  MaterialPageRoute<bool>(
                    builder: (_) => LoginPage(platform: platform),
                  ),
                );
                if (loggedIn == true && mounted) await _reparse(record);
              },
            ),
          ),
        );
        return;
      }

      final msg = e is ParseFailure ? e.message : '$e';
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('解析失败：$msg')));
    }
  }

  void _openDownloadQueue() {
    Navigator.of(context)
        .push(
          MaterialPageRoute<void>(builder: (_) => const DownloadQueuePage()),
        )
        .then((_) {
          if (mounted) {
            unawaited(_refreshDownloads());
            unawaited(_reload());
          }
        });
  }

  /// Build the fullscreen browser items for a record and open it.
  Future<void> _openRecord(
    HistoryRecord record, {
    int? highlightItemIndex,
  }) async {
    if (_opening) return;
    _opening = true;

    try {
      final record0 = record;
      final showDeleted = _showsDeletedOf(record);
      final effectiveFiles = showDeleted
          ? record0.visibleFilesWithDeleted
          : record0.visibleFiles;
      final targetFiles = highlightItemIndex != null
          ? effectiveFiles
                .where((f) => f.itemIndex == highlightItemIndex)
                .toList()
          : effectiveFiles;
      final browsingDeleted =
          showDeleted &&
          (record0.isDeleted || targetFiles.any(isDeletedHistoryFile));
      final post = record0.toPost();
      // Everything the browser may show: present files **and** the ones the
      // album confirmed as gone. A post whose files all left the device still
      // opens, with a placeholder per item, instead of silently doing nothing
      // (v1.11 batch 4).
      final isDownloading = _downloadBatches.containsKey(record0.postId);
      final built = await savedBrowserItems(
        record: record0,
        files: effectiveFiles,
        post: post,
        highlightItemIndex: highlightItemIndex,
        allowRemoteFallback: isDownloading,
      );
      final items = built.items;
      final initial = built.initial;
      ParsedPost? checkedPost;

      final targetItems = highlightItemIndex == null
          ? items
          : items.where((item) => item.itemIndex == highlightItemIndex);
      if (items.isEmpty ||
          (highlightItemIndex == null &&
              !targetItems.any(
                (item) =>
                    item.canRecover ||
                    (!item.isDeleted && !item.missing && item.hasPreview) ||
                    item.cloudDriveFileId != null,
              ))) {
        if (!mounted) return;
        logOpenNoViewable(record0);
        final redownload = widget.onRedownloadPost;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: const Text('未找到可查看的媒体文件'),
            action: redownload == null
                ? null
                : SnackBarAction(
                    label: '重新下载',
                    onPressed: () => redownload(record0.postUrl),
                  ),
          ),
        );
        return;
      }

      if (!mounted) return;
      await Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (browserContext) => GalleryBrowserPage(
            items: items,
            initialIndex: initial,
            originalTotal: record0.originalItemCount,
            deletedIndices: deletedItemIndices(record0.files),
            authorName: record0.authorName ?? '',
            title: (record0.title?.isNotEmpty == true)
                ? record0.title!
                : record0.postId,
            platform: record0.platform,
            postUrl: record0.postUrl,
            aiLabel: record0.aiLabel,
            aiLabelSource: record0.aiLabelSource,
            tagPost: record0,
            onRedownloadItems: (indices) =>
                redownloadRecordItems(browserContext, record0, indices),
            onCheckDeletedSource: browsingDeleted
                ? (item) async {
                    final source = await widget.deletedSourceResolver(record0);
                    checkedPost = source.post;
                    if (source.post case final post?
                        when !preselectableIndices(post, {
                          item.index,
                        }).contains(item.index)) {
                      return '原帖中已找不到这项内容';
                    }
                    return source.reason;
                  }
                : null,
            onRedownloadDeletedItem: browsingDeleted
                ? (index) async {
                    if (!browserContext.mounted) return null;
                    return downloadDeletedItems(
                      browserContext,
                      record0,
                      indices: {index},
                      parsed: checkedPost,
                    );
                  }
                : null,
            onDeleteItem: (item, {required bool deleteAlbumFiles}) =>
                _deleteBrowserItem(
                  record0,
                  item,
                  deleteAlbumFiles: deleteAlbumFiles,
                ),
            onDeleteItems: (items, {required bool deleteAlbumFiles}) =>
                deleteBrowserItemsForRecord(
                  record0,
                  items,
                  deleteAlbumFiles: deleteAlbumFiles,
                  onChanged: () {
                    if (mounted) unawaited(_reload());
                  },
                ),
            onDeletePost: () => _deleteWholeRecord(record0),
            onReparse: () {
              Navigator.of(context).pop();
              _reparse(record0);
            },
            driveBackupState: DriveBackupCoordinator.instance.statusForRecord(
              record0,
            ),
            onBackupPost: () => _backupRecords([record0]),
            onRebackupMissing: () async {
              Map<String, dynamic> res;
              try {
                res = await DriveUploadService.rebackupMissing(
                  platform: record0.platform,
                  postId: record0.postId,
                );
              } catch (_) {
                res = const <String, dynamic>{};
              }
              await DriveBackupCoordinator.instance.refresh();
              if (!mounted) return;
              final enqueued = (res['enqueued'] as num?)?.toInt() ?? 0;
              final targets = (res['targets'] as num?)?.toInt() ?? 0;
              final message = enqueued > 0
                  ? '已重新加入备份队列（$enqueued 个文件）'
                  : (targets == 0 ? '没有需要补传的文件' : '本机和云端都没有这个文件');
              ScaffoldMessenger.of(
                context,
              ).showSnackBar(SnackBar(content: Text(message)));
            },
            canFreeItem: (item) {
              final current = _recordStateOf(record0).value;
              return _freeableEstimateForRecord(
                    current,
                    onlyItemIndices: {item.itemIndex},
                  ).fileCount >
                  0;
            },
            onFreeItem: (item) async {
              final current = _recordStateOf(record0).value;
              await _freeSpaceForRecords(
                [current],
                onlyItemIndices: {item.itemIndex},
              );
            },
            hasDriveBackup: DriveBackupCoordinator.instance.hasAnyDriveBackup(
              record0,
            ),
            onRestoreRefresh: () async {
              final id = record0.id;
              if (id == null) return null;
              final db = await HistoryDb.instance();
              final fresh = await db.getById(id);
              if (fresh == null) return null;
              final rebuilt = await savedBrowserItems(
                record: fresh,
                files: showDeleted
                    ? fresh.visibleFilesWithDeleted
                    : fresh.visibleFiles,
                post: fresh.toPost(),
                allowRemoteFallback: false,
              );
              return GalleryBrowserRefresh(items: rebuilt.items);
            },
            onRecoverItem: (item) => _recoverFiles(
              record0,
              record0.files.where(
                (file) =>
                    file.itemIndex == item.itemIndex &&
                    (item.type == 'live' || file.isImage == item.isImage),
              ),
            ),
            onDeleteDriveItems: (deletedItems, {required bool deleteDriveBackup}) async {
              final assetIds = <String>[];
              for (final item in deletedItems) {
                final matchingFiles = record0.files.where(
                  (f) => f.itemIndex == item.itemIndex,
                );
                for (final f in matchingFiles) {
                  assetIds.addAll(
                    DriveBackupCoordinator.instance.assetIdsForFile(record0, f),
                  );
                }
              }
              if (assetIds.isEmpty) return;
              try {
                if (deleteDriveBackup) {
                  // Checked: remove the Drive copies too, then rebuild the post
                  // JSON without the removed entries.
                  await DriveUploadService.deleteDriveBackups(assetIds);
                } else {
                  // build 111 fix 4: unchecked: the Drive copies stay; the job
                  // rows get a localDeleted marker so the rebuilt post JSON
                  // lists those files with `localDeleted: true` (and the time)
                  // — a future restore stays the user's decision.
                  await DriveUploadService.markLocalDeleted(assetIds);
                }
                // Deleting a single item keeps the posts JSON but rewrites it
                // so its `files` array reflects the choice above.
                if (!deleteDriveBackup) {
                  await DriveBackupCoordinator.instance.upsertPostJsonFor(
                    record0.platform,
                    record0.postId,
                  );
                }
                await DriveBackupCoordinator.instance.refresh();
              } catch (_) {}
            },
            onDeleteDrivePost: () async {
              // Whole-post deletion: assetIdsForRecord includes the posts JSON
              // asset id, so the JSON is removed together with the media.
              final assetIds = DriveBackupCoordinator.instance
                  .assetIdsForRecord(record0);
              if (assetIds.isNotEmpty) {
                try {
                  await DriveUploadService.deleteDriveBackups(assetIds);
                  await DriveBackupCoordinator.instance.refresh();
                } catch (_) {}
              }
            },
          ),
        ),
      );
      _reload();
    } finally {
      _opening = false;
    }
  }

  /// Delete one item from the open viewer (v1.11 batch 4).
  ///
  /// The row state is written by the shared flow so both browser entry points
  /// behave the same; the history page only refreshes its cards.
  Future<GalleryBrowserItemDeletion?> _deleteBrowserItem(
    HistoryRecord record,
    GalleryBrowserItem item, {
    required bool deleteAlbumFiles,
  }) => deleteBrowserItemForRecord(
    record,
    item,
    deleteAlbumFiles: deleteAlbumFiles,
    onChanged: () {
      if (mounted) unawaited(_reload());
    },
  );

  List<Map<String, String>> _drivePostRefsForRecords(
    List<HistoryRecord> records,
  ) {
    final posts = <Map<String, String>>[];
    final seen = <String>{};
    for (final r in records) {
      final platform = DriveBackupCoordinator.canonicalPlatform(r.platform);
      final postId = r.postId.trim();
      if (!DriveBackupCoordinator.allowedPlatforms.contains(platform) ||
          postId.isEmpty) {
        continue;
      }
      final key = '$platform:$postId';
      if (seen.add(key)) {
        posts.add({'platform': platform, 'postId': postId});
      }
    }
    return posts;
  }

  Future<void> _markPostsLocalDeletedBestEffort(
    List<HistoryRecord> records,
  ) async {
    final posts = _drivePostRefsForRecords(records);
    if (posts.isEmpty) return;
    try {
      await DriveUploadService.markPostsLocalDeleted(posts);
    } catch (_) {}
  }

  Future<void> _clearPostsLocalDeletedBestEffort(
    List<HistoryRecord> records,
  ) async {
    final posts = _drivePostRefsForRecords(records);
    if (posts.isEmpty) return;
    try {
      await DriveUploadService.clearPostsLocalDeleted(posts);
    } catch (_) {}
  }

  /// Every item of the post was deleted and the user agreed to drop the record.
  Future<void> _deleteWholeRecord(HistoryRecord record) async {
    final db = await HistoryDb.instance();
    await deleteRecordForGood(
      record,
      delete: (fresh) async {
        final deleted = await _deleteDatabaseRecords(db, [fresh]);
        if (deleted) {
          await _markPostsLocalDeletedBestEffort([fresh]);
        }
      },
    );
  }

  Future<void> _shareRecords(
    List<HistoryRecord> records, {
    int? totalSelectedPostCount,
    int cloudOnlySkippedCount = 0,
  }) async {
    if (totalSelectedPostCount != null &&
        totalSelectedPostCount > records.length) {
      final ok = await _confirmPartialSelectionAction(
        title: '分享所选帖子',
        message: buildPartialShareConfirmMessage(
          shareCount: records.length,
          totalSelectedCount: totalSelectedPostCount,
          cloudOnlySkippedCount: cloudOnlySkippedCount,
        ),
        confirmLabel: '分享',
      );
      if (!ok || !mounted) return;
    }
    final files = <XFile>[];
    final locator = GalleryLocatorService.instance;
    for (final r in records) {
      for (final f in r.savedFiles) {
        final asset =
            locator.getAssetById(f.mediaId) ?? locator.locateAsset(f, r.postId);
        if (asset == null) continue;
        try {
          final file = await asset.file;
          if (file != null && await file.exists()) files.add(XFile(file.path));
        } catch (_) {
          // Skip files we can't read.
        }
      }
    }
    final text = records.length == 1
        ? records.first.postUrl
        : records.map((r) => r.postUrl).join('\n');
    if (files.isEmpty) {
      await SharePlus.instance.share(ShareParams(text: text));
    } else {
      await SharePlus.instance.share(ShareParams(text: text, files: files));
    }
  }

  Future<void> _shareMedia(List<HistThumbRef> refs) async {
    final files = <XFile>[];
    final locator = GalleryLocatorService.instance;
    final urls = <String>{};
    for (final ref in refs) {
      final r = ref.record;
      urls.add(r.postUrl);
      HistoryFile? matched;
      for (final f in r.savedFiles) {
        if (f.itemIndex == ref.itemIndex) {
          matched = f;
          break;
        }
      }
      if (matched == null) continue;
      final asset =
          locator.getAssetById(matched.mediaId) ??
          locator.locateAsset(matched, r.postId);
      if (asset == null) continue;
      try {
        final file = await asset.file;
        if (file != null && await file.exists()) files.add(XFile(file.path));
      } catch (_) {
        // Skip unreadable files.
      }
    }
    final text = urls.join('\n');
    if (files.isEmpty) {
      await SharePlus.instance.share(ShareParams(text: text));
    } else {
      await SharePlus.instance.share(ShareParams(text: text, files: files));
    }
  }

  Future<void> _deleteRecords(List<HistoryRecord> records) async {
    final ids = records.map((r) => r.id).whereType<int>().toList();
    if (ids.isEmpty) return;
    if (records.every((record) => record.isDeleted)) {
      var deleteCloud = false;
      // Offer the cloud option only while Drive still holds a file for the
      // post; a post whose backup was already trashed settles with the
      // tombstone alone.
      final hasCloud = records.any(
        (record) => DriveBackupCoordinator.instance.hasAnyDriveBackup(record),
      );
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => StatefulBuilder(
          builder: (context, update) => AlertDialog(
            title: const Text('从记录中移除'),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Text('从记录中移除，此操作不可恢复'),
                if (hasCloud)
                  CheckboxListTile(
                    value: deleteCloud,
                    title: const Text('同时删除云端'),
                    onChanged: (value) =>
                        update(() => deleteCloud = value ?? false),
                  ),
              ],
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context, false),
                child: const Text('取消'),
              ),
              TextButton(
                onPressed: () => Navigator.pop(context, true),
                child: const Text('移除'),
              ),
            ],
          ),
        ),
      );
      if (confirmed != true) return;
      if (deleteCloud) {
        await DriveUploadService.deleteDriveBackups([
          for (final record in records)
            ...DriveBackupCoordinator.instance.assetIdsForRecord(record),
        ]);
      }
      await _deleteDatabaseRecords(await HistoryDb.instance(), records);
      return;
    }

    // The sheet reports what the user actually saved for these posts, not just
    // the rows that already carry a located album id: build 46 offered
    // "1 个文件" for two posts holding 3 + 4 files, because the other rows had
    // not been synced yet. It counts items (v1.11 build 59): a Live photo's
    // still and clip are one item, and the album delete still removes both.
    final savedItemCount = savedItemCountFor(records);
    final counts = deletionCountsForRecords(records);
    final itemSummary = savedItemCount > 0
        ? counts.format(nonLiveFallback: '$savedItemCount 项')
        : null;
    DevLog.write(
      'HIST',
      'delete sheet records=${records.length} files=${savedFileCountFor(records)} '
          'items=$savedItemCount${itemSummary != null ? ' summary=$itemSummary' : ''}',
    );
    if (!mounted) return;
    final hasDriveBackup = records.any(
      (r) => DriveBackupCoordinator.instance.hasAnyDriveBackup(r),
    );
    final result = await showDeleteRecordsSheet(
      context,
      recordCount: records.length,
      itemCount: savedItemCount,
      itemSummary: itemSummary,
      cancelDownloads: true,
      hasDriveBackup: hasDriveBackup,
    );
    if (result == null || !mounted) return;

    Future<String?> syncDriveAfterDelete() async {
      if (!result.deleteDriveBackup) {
        await _markPostsLocalDeletedBestEffort(records);
        return null;
      }
      final assetIds = <String>[
        for (final r in records)
          ...DriveBackupCoordinator.instance.assetIdsForRecord(r),
      ];
      if (assetIds.isEmpty) return null;
      try {
        final res = await DriveUploadService.deleteDriveBackups(assetIds);
        final failed = (res['failed'] as num?)?.toInt() ?? 0;
        await DriveBackupCoordinator.instance.refresh();
        if (failed > 0) return '部分 Google Drive 备份删除失败（$failed 个）';
        return null;
      } catch (_) {
        return 'Google Drive 备份删除失败，本地记录已删除';
      }
    }

    final preserveFiles = !result.deleteDriveBackup;
    final db = await HistoryDb.instance();
    if (!result.deleteFiles) {
      if (!await _deleteDatabaseRecords(
        db,
        records,
        preserveFilesAsDeleted: preserveFiles,
      )) {
        return;
      }
      final driveProblem = await syncDriveAfterDelete();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(driveProblem ?? '已删除 ${records.length} 条记录'),
          action: driveProblem == null && !result.deleteDriveBackup
              ? SnackBarAction(
                  label: '撤销',
                  onPressed: () async {
                    for (final record in records) {
                      await db.reinsert(record, reason: 'undo');
                    }
                    if (!result.deleteDriveBackup) {
                      await _clearPostsLocalDeletedBestEffort(records);
                    }
                    await _reload();
                  },
                )
              : null,
        ),
      );
      return;
    }

    // The user asked for the album files to go: resolve their current ids
    // first (a row whose album link was never refreshed has no id yet), then
    // hand them to the OS confirmation flow. Never claim a deletion that did
    // not happen.
    final media = await resolveDeletableMedia(records);
    if (!mounted) return;
    if (media.isEmpty) {
      if (!await _deleteDatabaseRecords(
        db,
        records,
        preserveFilesAsDeleted: preserveFiles,
      )) {
        return;
      }
      final driveProblem = await syncDriveAfterDelete();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            driveProblem ??
                (savedItemCount > 0
                    ? '未能在相册中找到这 $savedItemCount 项，仅删除了历史记录'
                    : '已删除 ${records.length} 条记录'),
          ),
        ),
      );
      return;
    }
    final MediaDeleteOutcome outcome;
    try {
      outcome = await MediaDeleteService.instance.deleteMedia(media);
    } on StateError catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(e.message)));
      }
      return;
    }
    if (!await _deleteDatabaseRecords(
      db,
      records,
      preserveFilesAsDeleted: preserveFiles,
    )) {
      return;
    }
    final driveProblem = await syncDriveAfterDelete();
    if (!mounted) return;
    final problem = outcome.problem;
    final deletedItems = deletableItemCountFor(records, media);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          problem == null
              ? (deletedItems > 0
                    ? '已删除 ${records.length} 条记录，并从相册删除 ${counts.format(nonLiveFallback: '$deletedItems 项')}${driveProblem != null ? '（$driveProblem）' : ''}'
                    : (driveProblem ?? '已删除 ${records.length} 条记录'))
              : '$problem，仅删除了 ${records.length} 条记录',
        ),
      ),
    );
  }

  // ------------------------------------------------------------- grouping
  Future<bool> _deleteDatabaseRecords(
    HistoryDb db,
    List<HistoryRecord> records, {
    bool preserveFilesAsDeleted = false,
  }) async {
    try {
      _deletingRecords = true;
      try {
        await deleteHistoryRecords(
          db,
          records,
          preserveFilesAsDeleted: preserveFilesAsDeleted,
        );
      } finally {
        _deletingRecords = false;
      }
      if (mounted) {
        final committedAt = DateTime.now();
        final ids = records.map((record) => record.id).whereType<int>().toSet();
        final posts = records.map(postKeyOf).toSet();
        // Remember what this page removed, and when: a read that was still in
        // flight when the delete committed must never put one of these posts
        // back on screen (build 46 left one of two deleted posts visible and
        // openable until the page was left). A read that starts *after* this
        // moment cannot return them, so the guard is dropped then — a post a
        // later download restores must show up again (v1.11 build 59).
        for (final id in ids) {
          _deletedRecordIds[id] = committedAt;
        }
        for (final post in posts) {
          _deletedPostKeys[post] = committedAt;
        }
        setState(
          () => _records = dropDeletedRecords(
            _records,
            ids: ids,
            postKeys: posts,
          ),
        );
        unawaited(_reload());
      }
      return true;
    } catch (_) {
      if (mounted) {
        // Some of the posts may be gone already.
        unawaited(_reload());
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('删除未完成，请重试')));
      }
      return false;
    }
  }

  /// Ids this page deleted after [readStartedAt] started reading: only those
  /// can still be in that read's result.
  Set<int> _suppressedIds(DateTime readStartedAt) => {
    for (final entry in _deletedRecordIds.entries)
      if (!entry.value.isBefore(readStartedAt)) entry.key,
  };

  Set<String> _suppressedPostKeys(DateTime readStartedAt) => {
    for (final entry in _deletedPostKeys.entries)
      if (!entry.value.isBefore(readStartedAt)) entry.key,
  };

  /// Drop the deletions a read that started at [readStartedAt] has overtaken.
  void _forgetDeletionsBefore(DateTime readStartedAt) {
    _deletedRecordIds.removeWhere((_, at) => at.isBefore(readStartedAt));
    _deletedPostKeys.removeWhere((_, at) => at.isBefore(readStartedAt));
  }

  /// Deletions the page is still guarding against, for tests (v1.11 build 59).
  @visibleForTesting
  int get guardedDeletionsForTesting =>
      _deletedRecordIds.length + _deletedPostKeys.length;

  String _dateGroupTitle(DateTime time) {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final date = DateTime(time.year, time.month, time.day);
    final diff = today.difference(date).inDays;
    if (diff == 0) return '今天';
    if (diff == 1) return '昨天';
    if (diff < 7) return '本周';
    return '${date.year}-${date.month.toString().padLeft(2, '0')}-${date.day.toString().padLeft(2, '0')}';
  }

  static const _kindOrder = ['视频', 'Live 图', 'GIF', '图片'];

  List<_PostGroup> _groupPosts(List<HistoryRecord> posts) {
    if (_searchOpen) return [_PostGroup('', posts)];
    switch (_sort) {
      case HistorySort.latest:
      case HistorySort.earliest:
        final sorted = [...posts]
          ..sort((a, b) {
            final cmp = _sort == HistorySort.latest
                ? b.createdAt.compareTo(a.createdAt)
                : a.createdAt.compareTo(b.createdAt);
            if (cmp != 0) return cmp;
            final aId = a.id ?? 0;
            final bId = b.id ?? 0;
            return _sort == HistorySort.latest
                ? bId.compareTo(aId)
                : aId.compareTo(bId);
          });
        final groups = <_PostGroup>[];
        for (final r in sorted) {
          final title = _dateGroupTitle(r.createdAt);
          if (groups.isNotEmpty && groups.last.title == title) {
            groups.last.posts.add(r);
          } else {
            groups.add(_PostGroup(title, [r]));
          }
        }
        return groups;
      case HistorySort.type:
        final byKind = <String, List<HistoryRecord>>{};
        for (final r in posts) {
          byKind.putIfAbsent(postKindLabel(r), () => []).add(r);
        }
        final ordered = _kindOrder.where(byKind.containsKey).toList()
          ..addAll(byKind.keys.where((k) => !_kindOrder.contains(k)));
        return [
          for (final kind in ordered)
            _PostGroup('$kind · ${byKind[kind]!.length}', byKind[kind]!),
        ];
      case HistorySort.mostFiles:
        final sorted = [...posts]
          ..sort(
            (a, b) => savedMediaEntryCount(
              b.savedFiles,
            ).compareTo(savedMediaEntryCount(a.savedFiles)),
          );
        return [_PostGroup('', sorted)];
      case HistorySort.author:
        final byAuthor = <String, List<HistoryRecord>>{};
        for (final r in posts) {
          byAuthor.putIfAbsent(r.authorName ?? '未知作者', () => []).add(r);
        }
        final authors = byAuthor.keys.toList()
          ..sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase()));
        return [
          for (final a in authors)
            _PostGroup('$a · ${byAuthor[a]!.length}', byAuthor[a]!),
        ];
    }
  }

  List<_MediaGroup> _groupMedia(List<HistoryRecord> records) {
    final all = <HistThumbRef>[];
    final searchGroups = <_MediaGroup>[];
    for (final r in records) {
      final start = all.length;
      final sourceFiles = _showsDeletedOf(r)
          ? r.catalogFilesWithDeleted
          : r.catalogFiles;
      for (final entry in pairSavedMedia(sourceFiles)) {
        if (!_isExactHit(r) &&
            !_mediaEntryMatchesBackupFilter(r, entry)) {
          continue;
        }
        all.add(HistThumbRef(r, entry.itemIndex));
      }
      if (_searchOpen && all.length > start) {
        searchGroups.add(
          _MediaGroup(
            r.title?.trim().isNotEmpty == true
                ? r.title!
                : r.authorName ?? r.postId,
            all.sublist(start),
            searchPostKey: r.postKey,
          ),
        );
      }
    }
    if (_searchOpen) return searchGroups;
    switch (_sort) {
      case HistorySort.latest:
      case HistorySort.earliest:
        all.sort((a, b) {
          final av = _fileSavedAt(a);
          final bv = _fileSavedAt(b);
          return _sort == HistorySort.latest
              ? bv.compareTo(av)
              : av.compareTo(bv);
        });
        final groups = <_MediaGroup>[];
        for (final ref in all) {
          final title = _dateGroupTitle(_fileSavedAt(ref));
          if (groups.isNotEmpty && groups.last.title == title) {
            groups.last.media.add(ref);
          } else {
            groups.add(_MediaGroup(title, [ref]));
          }
        }
        return groups;
      case HistorySort.type:
        final byKind = <String, List<HistThumbRef>>{};
        for (final ref in all) {
          final post = ref.record.toPost();
          final is1Based =
              ref.record.savedFiles.isNotEmpty &&
              ref.record.savedFiles.every((f) => f.itemIndex > 0);
          final zeroBased = is1Based ? ref.itemIndex - 1 : ref.itemIndex;
          final item = (zeroBased >= 0 && zeroBased < post.items.length)
              ? post.items[zeroBased]
              : ((ref.itemIndex >= 0 && ref.itemIndex < post.items.length)
                    ? post.items[ref.itemIndex]
                    : null);
          byKind.putIfAbsent(mediaKindLabel(item), () => []).add(ref);
        }
        final ordered = _kindOrder.where(byKind.containsKey).toList()
          ..addAll(byKind.keys.where((k) => !_kindOrder.contains(k)));
        return [
          for (final kind in ordered)
            _MediaGroup('$kind · ${byKind[kind]!.length}', byKind[kind]!),
        ];
      case HistorySort.mostFiles:
        all.sort((a, b) {
          final av = savedMediaEntryCount(a.record.savedFiles);
          final bv = savedMediaEntryCount(b.record.savedFiles);
          return bv.compareTo(av);
        });
        return [_MediaGroup('', all)];
      case HistorySort.author:
        final byAuthor = <String, List<HistThumbRef>>{};
        for (final ref in all) {
          byAuthor
              .putIfAbsent(ref.record.authorName ?? '未知作者', () => [])
              .add(ref);
        }
        final authors = byAuthor.keys.toList()
          ..sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase()));
        return [
          for (final a in authors)
            _MediaGroup('$a · ${byAuthor[a]!.length}', byAuthor[a]!),
        ];
    }
  }

  final _mediaSavedDates = Expando<DateTime>();

  DateTime _fileSavedAt(HistThumbRef ref) =>
      _mediaSavedDates[ref] ??= _readMediaSavedAt(ref);

  DateTime _readMediaSavedAt(HistThumbRef ref) {
    for (final f in ref.record.catalogFiles) {
      if (f.itemIndex == ref.itemIndex && f.savedAt > 0) {
        return DateTime.fromMillisecondsSinceEpoch(f.savedAt);
      }
    }
    return ref.record.createdAt;
  }

  // ------------------------------------------------------------------- build

  @override
  Widget build(BuildContext context) {
    _builtDay = DateUtils.dateOnly(DateTime.now());
    final style = SelectionBarStyleController.current;
    final legacy = style == SelectionBarStyle.legacy;
    final preserveFilters = !_selectionMode || !legacy;
    return OverlayPortal(
      controller: _selectionOverlay,
      overlayChildBuilder: (context) {
        if (!_selectionMode || legacy || !widget.isActive) {
          return const SizedBox.shrink();
        }
        final media = MediaQuery.of(context);
        return Align(
          alignment: Alignment.bottomCenter,
          child: MediaQuery(
            data: media.copyWith(
              padding: media.padding.copyWith(
                bottom: widget.navigationBottomInset ?? media.padding.bottom,
              ),
            ),
            child: _hasSelectionPanel
                ? NotificationListener<SizeChangedLayoutNotification>(
                    onNotification: (_) {
                      _checkSelectionPanel();
                      return true;
                    },
                    child: SizeChangedLayoutNotifier(
                      key: _selectionPanelKey,
                      child: _selectionBottomBar(style),
                    ),
                  )
                : _selectionBottomBar(style),
          ),
        );
      },
      child: PopScope(
        canPop: !_selectionMode && !_searchOpen,
        onPopInvokedWithResult: (didPop, _) {
          if (didPop) return;
          if (_selectionMode) {
            _exitSelection();
          } else if (_searchOpen) {
            _toggleSearch();
          }
        },
        child: Scaffold(
          appBar: _selectionMode
              ? _selectionAppBar()
              : _searchOpen
              ? null
              : _appBar(),
          body: Column(
            children: [
              if (FrameTimingLog.instance.probe.value != RasterProbe.normal)
                _probeNotice(),
              if (!_searchOpen) ...[
                _permissionBanners(),
                _videoBackfillHintBanner(),
              ],
              if (preserveFilters) ...[
                if (_searchOpen) _inertWhileSelecting(_searchField()),
                // The two queue buttons in this row keep working.
                _viewSwitcher(),
                _inertWhileSelecting(
                  Column(
                      children: [
                        if (!_searchOpen)
                          ValueListenableBuilder<UnfinishedDownloads>(
                            valueListenable: DownloadManager.instance.unfinishedDownloads,
                            builder: (context, downloads, _) {
                              final hint = downloads.reminder(DateTime.now().millisecondsSinceEpoch);
                              if (hint == null) return const SizedBox.shrink();
                              return TextButton.icon(
                                icon: const Icon(Icons.pause_circle_outline),
                                label: Text('$hint · 去处理'),
                                onPressed: () async {
                                  await Navigator.push(context, MaterialPageRoute<void>(
                                    builder: (_) => const DownloadQueuePage(),
                                  ));
                                  if (mounted) unawaited(_refreshDownloads());
                                },
                              );
                            },
                          ),
                        _activeFilterBar(),
                      ],
                  ),
                ),
              ],
              Expanded(
                child: Stack(
                  key: _selectionViewportKey,
                  children: [
                    Positioned.fill(
                      child: NotificationListener<UserScrollNotification>(
                        onNotification: (notification) {
                          if (notification.depth == 0 &&
                              notification.direction != ScrollDirection.idle) {
                            _selectionFocusKey = null;
                          }
                          return false;
                        },
                        child: _body(),
                      ),
                    ),
                    if (!_selectionMode)
                      Positioned(
                        top: 12,
                        left: 0,
                        right: 0,
                        child: Center(child: _buildNewContentBanner()),
                      ),
                    if (!_selectionMode)
                      Positioned(
                        right: 16,
                        bottom: 20,
                        child: _buildScrollToTopButton(),
                      ),
                  ],
                ),
              ),
            ],
          ),
          bottomNavigationBar: _selectionMode && legacy
              ? _selectionBottomBar(style)
              : null,
        ),
      ),
    );
  }

  /// The two queue entries on the toolbar: one shape, one size, one neutral
  /// background (build 105). Measured on the previous build: upload was
  /// `Padding(right:8)` + 40x40 circle + 24dp icon (0 padding) + custom
  /// count/failed overlays; download was 40x40 circle + 24dp icon inside a
  /// Material `Badge` and no outer padding. Now both go through this.
  Widget _queueCircleButton({
    required Key key,
    required IconData icon,
    required Color iconColor,
    required String tooltip,
    required VoidCallback onTap,
    int count = 0,
    bool failed = false,
  }) {
    return Padding(
      key: key,
      padding: const EdgeInsets.symmetric(horizontal: 4),
      child: Tooltip(
        message: tooltip,
        child: InkWell(
          borderRadius: BorderRadius.circular(999),
          onTap: onTap,
          child: SizedBox(
            width: 40,
            height: 40,
            child: Stack(
              clipBehavior: Clip.none,
              children: [
                Container(
                  width: 40,
                  height: 40,
                  alignment: Alignment.center,
                  padding: EdgeInsets.zero,
                  decoration: BoxDecoration(
                    // Neutral surface for both; activity is shown by badges.
                    color: Theme.of(
                      context,
                    ).colorScheme.surfaceContainerHighest,
                    shape: BoxShape.circle,
                  ),
                  child: Icon(icon, size: 24, color: iconColor),
                ),
                if (count > 0)
                  Positioned(top: -2, right: -2, child: _queueCountChip(count)),
                if (failed)
                  Positioned(
                    bottom: -2,
                    right: -2,
                    child: DriveBackupBadge(
                      state: DriveBackupState.failed,
                      size: 14,
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _queueCountChip(int count) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
      decoration: BoxDecoration(
        color: cs.primary,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Text(
        '$count',
        style: TextStyle(
          color: cs.onPrimary,
          fontSize: 10,
          fontWeight: FontWeight.w700,
        ),
      ),
    );
  }

  Widget _uploadQueueButton() {
    return ValueListenableBuilder<DriveQueueSummary>(
      valueListenable: DriveBackupCoordinator.instance.queueSummaryNotifier,
      builder: (context, summary, _) {
        final activeCount = summary.activeCount;
        final hasFailed = summary.failedCount > 0;
        return _queueCircleButton(
          key: const Key('upload_queue_button'),
          icon: Icons.cloud_upload_outlined,
          iconColor: AppTokens.selectionActionColor(
            context,
            HistorySelectionActionKind.backup,
          ),
          tooltip: activeCount > 0
              ? '云备份队列（$activeCount 项进行中/排队）'
              : (hasFailed ? '云备份队列（有失败任务）' : '云备份队列'),
          onTap: () async {
            await Navigator.of(context).push(
              MaterialPageRoute<void>(builder: (_) => const UploadQueuePage()),
            );
            if (!mounted) return;
            unawaited(DriveBackupCoordinator.instance.refresh());
          },
          count: activeCount,
          failed: hasFailed,
        );
      },
    );
  }

  Widget _queueButton() {
    return ValueListenableBuilder<UnfinishedDownloads>(
      valueListenable: DownloadManager.instance.unfinishedDownloads,
      builder: (context, downloads, _) => ValueListenableBuilder<int>(
      valueListenable: DriveBackupCoordinator.instance.activeRestoreCount,
      builder: (context, restoring, _) => ValueListenableBuilder<int>(
        valueListenable: _unfinishedCount,
        builder: (context, unfinished, _) {
          final count = unfinished + restoring + downloads.detached.length;
          return _queueCircleButton(
            key: const Key('download_queue_button'),
            icon: Icons.download_for_offline_outlined,
            iconColor: AppTokens.selectionActionColor(
              context,
              HistorySelectionActionKind.download,
            ),
            tooltip: count > 0 ? '下载队列（$count 个待完成）' : '下载队列',
            onTap: () async {
              await Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => const DownloadQueuePage(),
                ),
              );
              if (!mounted) return;
              unawaited(_refreshDownloads());
              unawaited(_reload());
            },
            count: count,
          );
        },
      ),
      ),
    );
  }

  PreferredSizeWidget _appBar() {
    return AppBar(
      title: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          const Text('已保存'),
          // Files keep arriving while a download runs, but that no longer
          // rebuilds the page: the count listens to its own notifier and
          // re-reads the filter, so both stay in step (v1.15 build 139).
          ValueListenableBuilder<int>(
            valueListenable: _itemCount,
            builder: (context, itemCount, _) {
              final filtered = _filtered;
              return Text(
                '${filtered.length} 个帖子 · $itemCount 项',
                style: const TextStyle(
                  fontSize: 12,
                  color: AppTokens.textSecondary,
                  fontWeight: FontWeight.normal,
                ),
              );
            },
          ),
        ],
      ),
      actions: [
        _toolbarButton(
          icon: Icons.search,
          active: _searchOpen || _query.trim().isNotEmpty,
          tooltip: '搜索',
          onTap: _toggleSearch,
        ),
        _platformMenu(),
        _backupStatusMenu(),
        if (!_searchOpen)
          if (_view == HistoryView.creators)
            _creatorSortMenu()
          else if (_view == HistoryView.tags)
            _tagSortMenu()
          else
            _sortMenu(),
        if (_view == HistoryView.posts && !_searchOpen)
          _toolbarButton(
            icon: _layout == HistoryLayout.waterfall
                ? Icons.view_list
                : Icons.grid_view,
            active: false,
            tooltip: _layout == HistoryLayout.waterfall ? '切换列表' : '切换瀑布流',
            onTap: () {
              // 瀑布流 ↔ 列表 keeps the first fully visible post on screen; the
              // pixel offsets of the two layouts are not comparable (v1.11
              // batch 3).
              final anchor = _captureAnchor(
                preference: AnchorPreference.aligned,
              );
              final offset = _activeOffset;
              setState(() {
                _cachedFirstRowThreshold = null;
                _layout = _layout == HistoryLayout.waterfall
                    ? HistoryLayout.list
                    : HistoryLayout.waterfall;
              });
              _persistPrefs();
              _scheduleScroll(
                offset,
                anchorKey: anchor?.key,
                anchorDelta: anchor?.top ?? 0,
              );
            },
          ),
        const SizedBox(width: 4),
      ],
    );
  }

  PreferredSizeWidget _selectionAppBar() {
    final keys = _allKeys;
    final allSelected = keys.isNotEmpty && _selected.length == keys.length;
    return AppBar(
      leading: IconButton(
        icon: const Icon(Icons.close),
        onPressed: _exitSelection,
      ),
      title: Text(
        '已选 ${_selected.length} 项',
        style: const TextStyle(fontWeight: FontWeight.w600),
      ),
      actions: [
        if (_view != HistoryView.creators && _view != HistoryView.tags)
          TextButton(
            onPressed: _selectAll,
            child: Text(allSelected ? '取消全选' : '全选'),
          ),
        const SizedBox(width: 4),
      ],
    );
  }

  /// The selected items: whole posts, or single media items in the "all" grid.
  List<_SelectionTarget> _selectionTargets() {
    if (_view == HistoryView.all) {
      return [
        for (final ref in _selectedMedia)
          _SelectionTarget(ref.record, ref.itemIndex),
      ];
    }
    return [
      for (final record in _selectedRecords) _SelectionTarget(record, null),
    ];
  }

  bool _hasLocalCopy(_SelectionTarget target) {
    final locator = GalleryLocatorService.instance;
    return target.files.any((file) {
      if (isSavedHistoryFile(file)) return true;
      if (isCloudOnlyHistoryFile(file)) return false;
      if (!locator.hasAccess) return file.mediaId?.isNotEmpty == true;
      return locator.getAssetById(file.mediaId) != null ||
          locator.locateAsset(file, target.record.postId) != null;
    });
  }

  bool _canShareTarget(_SelectionTarget target) =>
      target.files.any((f) => isSavedHistoryFile(f));

  bool _canBackupTarget(_SelectionTarget target) {
    if (!_canRecoverFiles(target.record, target.files)) return false;
    final hasLocal = target.files.any((f) => f.status == FileStatus.found);
    if (!hasLocal) return false;
    return resolveCardDriveState(
          target.record,
          DriveBackupCoordinator.instance.statusForRecord(target.record),
        ) !=
        DriveBackupState.done;
  }

  Widget _selectionBottomBar(SelectionBarStyle style) {
    final targets = _selectionTargets();
    final shareIndices = <int>[];
    final backupIndices = <int>[];
    final freeSpaceIndices = <int>[];
    final downloadIndices = <int>[];
    final redownloadIndices = <int>[];
    final recoverDeletedIndices = <int>[];
    var cloudOnlySkippedCount = 0;

    for (var i = 0; i < targets.length; i++) {
      final target = targets[i];
      final recoverable = _canRecoverFiles(target.record, target.files);
      final canShare = _canShareTarget(target);
      final hasCloudOnly = target.files.any(
        (f) => _inCloudOnlyFilter(target.record, f),
      );
      if (canShare) shareIndices.add(i);
      if (!canShare && hasCloudOnly) cloudOnlySkippedCount++;
      if (_canBackupTarget(target)) backupIndices.add(i);
      final freeableCount = _freeableEstimateForRecord(
        target.record,
        onlyItemIndices: target.itemIndex == null ? null : {target.itemIndex!},
      ).fileCount;
      if (freeableCount > 0) freeSpaceIndices.add(i);
      if (hasCloudOnly) downloadIndices.add(i);
      if (!recoverable || _hasLocalCopy(target)) redownloadIndices.add(i);
      if (target.record.isDeleted && recoverable) {
        recoverDeletedIndices.add(i);
      }
    }

    final postIndices = selectionPostIndices(
      targets.map((target) => target.record.postKey),
    );
    final allFavorite =
        postIndices.isNotEmpty &&
        postIndices.every(
          (i) => _searchTags.isFavorite(targets[i].record.postKey),
        );
    final model = HistorySelectionModel.fromIndices(
      totalSelectedCount: targets.length,
      postMode: _view != HistoryView.all,
      showDeleted: _showDeleted,
      shareIndices: shareIndices,
      backupIndices: backupIndices,
      freeSpaceIndices: freeSpaceIndices,
      downloadIndices: downloadIndices,
      redownloadIndices: redownloadIndices,
      recoverDeletedIndices: recoverDeletedIndices,
      tagPostIndices: postIndices,
      favoriteIndices: allFavorite
          ? postIndices
          : [
              for (final i in postIndices)
                if (!_searchTags.isFavorite(targets[i].record.postKey)) i,
            ],
      allFavorite: allFavorite,
    );

    void dispatch(HistorySelectionActionKind kind, List<int> indices) {
      _runSelectionAction(
        kind,
        [for (final i in indices) targets[i]],
        totalSelectedCount: targets.length,
        cloudOnlySkippedCount: cloudOnlySkippedCount,
      );
    }

    final navigationHeight = widget.navigationBarHeight;
    final barContentHeight = navigationHeight == null
        ? kBottomNavigationBarHeight
        : navigationHeight - (widget.navigationBottomInset ?? 0);
    return switch (style) {
      SelectionBarStyle.a => FixedIconSelectionBar(
        model: model,
        contentHeight: barContentHeight,
        onAction: (item) => dispatch(item.kind, item.targetIndices),
      ),
      SelectionBarStyle.b => AdaptiveIconSelectionBar(
        model: model,
        contentHeight: barContentHeight,
        onAction: (item) => dispatch(item.kind, item.targetIndices),
      ),
      SelectionBarStyle.c || SelectionBarStyle.d => PanelSelectionBar(
        model: model,
        onAction: (item) => dispatch(item.kind, item.targetIndices),
        grid: style == SelectionBarStyle.c,
        onSizeSettled: () => _checkSelectionPanel(reveal: true),
      ),
      SelectionBarStyle.legacy => HistorySelectionBar(
        actions: historySelectionActionsFromModel(model),
        moreActions: [
          ...historySelectionMoreActionsFromModel(model),
          for (final item in model.allActions)
            if (item.kind == HistorySelectionActionKind.tag ||
                item.kind == HistorySelectionActionKind.favorite)
              HistorySelectionAction.fromModelItem(item),
        ],
        onAction: (action) => dispatch(action.kind, action.targetIndices),
      ),
    };
  }

  Future<void> _runSelectionAction(
    HistorySelectionActionKind kind,
    List<_SelectionTarget> targets, {
    int? totalSelectedCount,
    int cloudOnlySkippedCount = 0,
  }) async {
    // A media selection can hold several items of one post; post-level
    // actions run once per post.
    final records = <HistoryRecord>[];
    for (final target in targets) {
      if (!records.contains(target.record)) records.add(target.record);
    }
    final totalPosts = _view != HistoryView.all ? totalSelectedCount : null;
    // Read before the selection ends: the button said which of the two it does.
    final markFavorite = !records.every(
      (record) => _searchTags.isFavorite(record.postKey),
    );
    _exitSelection();
    switch (kind) {
      case HistorySelectionActionKind.download:
        if (totalPosts != null && totalPosts > records.length) {
          final ok = await _confirmPartialSelectionAction(
            title: '下载到本机',
            message: buildPartialMoreActionConfirmMessage(
              kind: HistorySelectionActionKind.download,
              applicableCount: records.length,
              totalSelectedCount: totalPosts,
            ),
            confirmLabel: '下载',
          );
          if (!ok || !mounted) return;
        }
        await _restoreCloudFiles([
          for (final target in targets)
            for (final file in target.files)
              if (_inCloudOnlyFilter(target.record, file))
                (target.record, file),
        ]);
      case HistorySelectionActionKind.share:
        if (_view == HistoryView.all) {
          await _shareMedia([
            for (final target in targets)
              HistThumbRef(target.record, target.itemIndex!),
          ]);
        } else {
          await _shareRecords(
            records,
            totalSelectedPostCount: totalPosts,
            cloudOnlySkippedCount: cloudOnlySkippedCount,
          );
        }
      case HistorySelectionActionKind.backup:
        await _backupRecords(records, totalSelectedPostCount: totalPosts);
      case HistorySelectionActionKind.freeSpace:
        if (_view == HistoryView.all) {
          final byRecordId = <int, Set<int>>{};
          for (final target in targets) {
            final rid = target.record.id;
            final idx = target.itemIndex;
            if (rid != null && idx != null) {
              byRecordId.putIfAbsent(rid, () => <int>{}).add(idx);
            }
          }
          await _freeSpaceForRecords(
            records,
            onlyItemIndicesByRecordId: byRecordId,
          );
        } else {
          await _freeSpaceForRecords(
            records,
            totalSelectedPostCount: totalPosts,
          );
        }
      case HistorySelectionActionKind.redownload:
        final partial = totalPosts != null && totalPosts > records.length
            ? buildPartialMoreActionConfirmMessage(
                kind: HistorySelectionActionKind.redownload,
                applicableCount: records.length,
                totalSelectedCount: totalPosts,
              )
            : null;
        if (targets.any(_hasLocalCopy)) {
          final ok = await confirmLocalRedownload(context, detail: partial);
          if (!ok || !mounted) return;
        } else if (partial != null) {
          final ok = await _confirmPartialSelectionAction(
            title: '重下所选帖子',
            message: partial,
            confirmLabel: '重下',
          );
          if (!ok || !mounted) return;
        }
        // One post at a time: each parse opens its preview page, and the
        // next one starts only after that page closes.
        for (final record in records) {
          await _reparse(record);
        }
      case HistorySelectionActionKind.recoverDeleted:
        if (totalPosts != null && totalPosts > records.length) {
          final ok = await _confirmPartialSelectionAction(
            title: '找回已删除帖子',
            message: buildPartialMoreActionConfirmMessage(
              kind: HistorySelectionActionKind.recoverDeleted,
              applicableCount: records.length,
              totalSelectedCount: totalPosts,
            ),
            confirmLabel: '找回',
          );
          if (!ok || !mounted) return;
        }
        for (final record in records) {
          await _recoverRecord(record);
        }
      case HistorySelectionActionKind.favorite:
        await changeFavorite(context, {
          for (final record in records) record.postKey,
        }, favorite: markFavorite);
      case HistorySelectionActionKind.tag:
        await TagBatchSheet.show(context, records);
      case HistorySelectionActionKind.delete:
        await _deleteRecords(records);
    }
  }

  Widget _permissionBanners() {
    final locator = GalleryLocatorService.instance;
    if (locator.isDenied) {
      return _banner(
        color: Colors.amber.shade50,
        border: Colors.amber.shade200,
        textColor: Colors.amber.shade900,
        icon: Icons.info_outline,
        text: '未获得相册权限，无法定位本地文件',
        actionLabel: '去设置',
        onAction: () => locator.openSettings(),
      );
    }
    // Not yet granted (never asked / dismissed): offer to grant. Android 14
    // partial authorization is handled by the limited branch below.
    if (!locator.hasAccess) {
      return _banner(
        color: Colors.blue.shade50,
        border: Colors.blue.shade200,
        textColor: Colors.blue.shade900,
        icon: Icons.photo_outlined,
        text: '授权相册访问后可显示缩略图',
        actionLabel: '授权',
        onAction: () => locator.requestPermission(),
      );
    }
    if (locator.isLimited) {
      return _banner(
        color: Colors.blue.shade50,
        border: Colors.blue.shade200,
        textColor: Colors.blue.shade900,
        icon: Icons.info_outline,
        text: '仅授权了部分照片，未授权的媒体无法显示',
        actionLabel: '管理权限',
        onAction: () => locator.reRequestLimited(),
      );
    }
    return const SizedBox.shrink();
  }

  Widget _banner({
    required Color color,
    required Color border,
    required Color textColor,
    required IconData icon,
    required String text,
    required String actionLabel,
    required VoidCallback onAction,
  }) {
    return Container(
      margin: const EdgeInsets.fromLTRB(16, 8, 16, 0),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
      decoration: BoxDecoration(
        color: color,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: border),
      ),
      child: Row(
        children: [
          Icon(icon, color: textColor, size: 20),
          const SizedBox(width: 8),
          Expanded(
            child: Text(text, style: TextStyle(color: textColor, fontSize: 13)),
          ),
          TextButton(onPressed: onAction, child: Text(actionLabel)),
        ],
      ),
    );
  }

  Widget _videoBackfillHintBanner() {
    return VideoBackfillHintBanner(
      dismissed: _settings?.videoBackfillHintDismissed ?? true,
      records: _records,
      onDismiss: _dismissVideoBackfillHint,
      onBackfill: _startVideoBackfill,
    );
  }

  Future<void> _dismissVideoBackfillHint() async {
    setState(() {
      _settings?.videoBackfillHintDismissed = true;
    });
    await _settings?.save();
  }

  Future<void> _startVideoBackfill() async {
    setState(() {
      _settings?.videoBackfillHintDismissed = true;
    });
    await _settings?.save();

    if (!mounted) return;
    await runBackfillWithProgress(context);
    if (mounted) await _reload();
  }

  /// Starts the `[ModeSwitch]` measurement of a switch to [next] (v1.11 batch
  /// 3). The line reports the switch itself, so it is started before the new
  /// view is built and closed once every visible thumbnail has resolved.
  void _beginModeSwitch(HistoryView next) {
    if (next == _view) return;
    _modeSwitch?.dispose();
    final probe = ModeSwitchProbe(from: _view.name, to: next.name);
    _modeSwitch = probe;
    WidgetsBinding.instance.addPostFrameCallback((_) => probe.firstFrame());
  }

  /// Filters would change the list under the selection, so they are shown but
  /// do nothing until the selection ends.
  Widget _inertWhileSelecting(Widget child) => ExcludeSemantics(
    excluding: _selectionMode,
    child: IgnorePointer(ignoring: _selectionMode, child: child),
  );

  Widget _viewSwitcher() {
    final segments = <(HistoryView, String)>[
      (HistoryView.posts, _searchOpen ? '帖子列表' : '帖子'),
      (HistoryView.all, _searchOpen ? '图片视频' : '全部'),
      if (!_searchOpen) ...[
        (HistoryView.creators, '创作者'),
        (HistoryView.tags, '标签'),
      ],
    ];
    final switcher = _inertWhileSelecting(Container(
      padding: const EdgeInsets.all(3),
      decoration: BoxDecoration(
        color: SecondaryBg.beige(context),
        borderRadius: BorderRadius.circular(999),
      ),
      child: Row(
        children: [
          for (final (view, label) in segments)
            GestureDetector(
              key: ValueKey('view_switcher_${view.name}'),
              onTap: () {
                if (_view == view) return;
                // Remember the position of the view being left, and
                // start the one being entered where it was left
                // (v1.11 batch 3).
                _rememberScrollNow();
                _beginModeSwitch(view);
                setState(() {
                  _view = view;
                  _selected.clear();
                  _selectionMode = false;
                  if (view == HistoryView.tags) _tagId = null;
                });
                widget.onSelectionModeChanged?.call(false);
                _persistPrefs();
                _updateItemCount();
                _scheduleScroll(
                  _scrollMemory.offsetFor(_positionKey) ?? 0,
                );
              },
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 150),
                padding: EdgeInsets.symmetric(
                  // Four segments and the queue buttons fit a 360 dp
                  // screen up to a font scale of 1.3.
                  horizontal: _searchOpen ? 14 : 8,
                  vertical: 6,
                ),
                decoration: BoxDecoration(
                  color: _view == view
                      ? Theme.of(context).cardColor
                      : Colors.transparent,
                  borderRadius: BorderRadius.circular(999),
                ),
                child: Text(
                  label,
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: _view == view
                        ? FontWeight.w600
                        : FontWeight.normal,
                  ),
                ),
              ),
            ),
        ],
      ),
    ));
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
      child: Row(
        children: [
          if (_searchOpen)
            Expanded(
              child: ValueListenableBuilder<int>(
                valueListenable: _itemCount,
                builder: (context, _, _) => Text(
                  _view == HistoryView.posts
                      ? '找到 ${_filtered.length} 个帖子'
                      : '${_filtered.length} 个帖子 · ${_groupMedia(_filtered).fold(0, (count, group) => count + group.media.length)} 个图片 / 视频',
                  style: TextStyle(
                    fontSize: 13,
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
            ),
          if (_searchOpen) switcher,
          if (!_searchOpen) ...[
            // Larger fonts shrink the switcher instead of cutting it off.
            Expanded(
              child: Align(
                alignment: AlignmentDirectional.centerStart,
                child: FittedBox(fit: BoxFit.scaleDown, child: switcher),
              ),
            ),
            _uploadQueueButton(),
            _queueButton(),
          ],
        ],
      ),
    );
  }

  Widget _activeFilterBar() {
    final tags = <HistoryFilterTag>[
      if (_author != null)
        HistoryFilterTag(
          key: const ValueKey('filter_tag_author'),
          prefix: '创作者：',
          label: _author!.isEmpty ? '未知作者' : _author!,
          suffix: ' · ${_filtered.length} 个帖子',
          onClear: () {
            setState(() => _author = null);
            _afterPositionKeyChange();
          },
        ),
      if (_tagId case final id?)
        HistoryFilterTag(
          key: const ValueKey('filter_tag_tag'),
          prefix: id == untaggedHistoryTagId ? null : '标签：',
          label: _tagName(id),
          suffix: ' · ${_filtered.length} 个帖子',
          onClear: () {
            setState(() => _tagId = null);
            _afterPositionKeyChange();
            _updateItemCount();
          },
        ),
      if (_platform != 'all')
        HistoryFilterTag(
          key: const ValueKey('filter_tag_platform'),
          label: _platformLabel(_platform),
          onClear: () {
            setState(() => _platform = 'all');
            _afterPositionKeyChange();
          },
        ),
      if (_backupFilter != BackupStatusFilter.all)
        HistoryFilterTag(
          key: const ValueKey('filter_tag_backup'),
          prefix: '备份：',
          label: _backupFilter.label,
          onClear: () {
            setState(() => _backupFilter = BackupStatusFilter.all);
            _afterPositionKeyChange();
          },
        ),
      if (_onlyFavorites)
        HistoryFilterTag(
          key: const ValueKey('filter_tag_favorites'),
          label: '只看收藏',
          onClear: _toggleOnlyFavorites,
        ),
      if (_showDeleted)
        HistoryFilterTag(
          key: const ValueKey('filter_tag_deleted'),
          prefix: '状态：',
          label: '显示已删除',
          onClear: () {
            setState(() => _showDeleted = false);
            unawaited(_reload());
            _afterPositionKeyChange();
          },
        ),
    ];
    return HistoryFilterBar(tags: tags);
  }

  void _toggleOnlyFavorites() {
    setState(() => _onlyFavorites = !_onlyFavorites);
    if (_onlyFavorites) unawaited(_refreshSearchTags());
    _afterPositionKeyChange();
    _updateItemCount();
  }

  final Set<String> _changingFavorites = {};

  Future<void> _toggleFavorite(HistoryRecord record) async {
    if (!_changingFavorites.add(record.postKey)) return;
    try {
      await changeFavorite(context, {
        record.postKey,
      }, favorite: !_searchTags.isFavorite(record.postKey));
      if (mounted) await _refreshSearchTags(onlyIfChanged: true);
    } finally {
      _changingFavorites.remove(record.postKey);
    }
  }

  void _toggleSearch() {
    setState(() {
      _searchOpen = !_searchOpen;
      _focusSearch = true;
      if (!_searchOpen) {
        _resetSearch();
      } else if (_view == HistoryView.creators ||
          _view == HistoryView.tags) {
        _view = HistoryView.posts;
      }
    });
    if (_searchOpen) unawaited(_refreshSearchTags());
    _afterPositionKeyChange();
    _updateItemCount();
  }

  Widget _searchField() {
    return Column(
      children: [
        SafeArea(
          bottom: false,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
            child: Row(
              spacing: 6,
              children: [
                IconButton(
                  tooltip: '返回',
                  onPressed: _toggleSearch,
                  icon: const Icon(Icons.arrow_back_ios_new, size: 22),
                  constraints: const BoxConstraints.tightFor(
                    width: 40,
                    height: 40,
                  ),
                  padding: EdgeInsets.zero,
                ),
                Expanded(
                  child: ValueListenableBuilder<TextEditingValue>(
                    valueListenable: _searchController,
                    builder: (context, value, _) {
                      final colors = Theme.of(context).colorScheme;
                      return SizedBox(
                        height: 42,
                        child: TextField(
                          controller: _searchController,
                          autofocus: _focusSearch,
                          onChanged: _searchInputChanged,
                          style: const TextStyle(fontSize: 13),
                          textAlignVertical: TextAlignVertical.center,
                          decoration: InputDecoration(
                            hintText: '标题、正文、标签、链接、帖子 ID',
                            hintStyle: TextStyle(
                              fontSize: 13,
                              color: colors.onSurfaceVariant,
                            ),
                            prefixIcon: Icon(
                              Icons.search,
                              size: 18,
                              color: colors.onSurfaceVariant,
                            ),
                            prefixIconConstraints: const BoxConstraints(
                              minWidth: 42,
                            ),
                            suffixIcon: value.text.isEmpty
                                ? null
                                : Padding(
                                    padding: const EdgeInsets.only(right: 6),
                                    child: IconButton.filledTonal(
                                      tooltip: '清空',
                                      constraints:
                                          const BoxConstraints.tightFor(
                                            width: 28,
                                            height: 28,
                                          ),
                                      padding: EdgeInsets.zero,
                                      icon: const Icon(Icons.close, size: 14),
                                      onPressed: () {
                                        _searchController.clear();
                                        _searchInputChanged('');
                                      },
                                    ),
                                  ),
                            suffixIconConstraints: const BoxConstraints(
                              minWidth: 34,
                            ),
                            filled: true,
                            fillColor: colors.surfaceContainerHigh,
                            contentPadding: EdgeInsets.zero,
                            border: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(21),
                              borderSide: BorderSide.none,
                            ),
                          ),
                        ),
                      );
                    },
                  ),
                ),
              ],
            ),
          ),
        ),
        HistorySearchFacets(
          scope: _searchScope,
          catalog: _searchTags,
          selectedTags: _selectedSearchTags,
          onScope: (scope) {
            _searchScope = scope;
            _applySearchQuery(_query, _lookup);
          },
          onTag: (id) {
            final ids = {..._selectedSearchTags};
            if (!ids.add(id)) ids.remove(id);
            _selectedSearchTags = ids;
            _applySearchQuery(_query, _lookup);
          },
          onManage: () async {
            await TagManagementPage.open(context);
            if (mounted && _searchOpen) await _refreshSearchTags();
          },
        ),
      ],
    );
  }

  Widget _toolbarButton({
    required IconData icon,
    required bool active,
    required String tooltip,
    required VoidCallback onTap,
  }) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 2),
      child: Tooltip(
        message: tooltip,
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(999),
          child: Container(
            width: 34,
            height: 34,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: active ? SecondaryBg.pink(context) : Colors.transparent,
              shape: BoxShape.circle,
            ),
            child: Icon(icon, size: 18),
          ),
        ),
      ),
    );
  }

  Widget _platformMenu() {
    return PopupMenuButton<String>(
      key: const ValueKey('canonical-platform-filter'),
      tooltip: '平台筛选',
      onSelected: (v) {
        if (v == _platform) return;
        setState(() => _platform = v);
        // A platform filter is a filter change: top, unless it goes back to the
        // unfiltered list (v1.11 batch 3).
        _afterPositionKeyChange();
      },
      itemBuilder: (_) => [
        const PopupMenuItem(value: 'all', child: Text('全部')),
        for (final siteId in {
          ...SiteRegistry.current.sites
              .where((s) => s.enabled)
              .map((s) => s.id),
          ..._records.map((r) => SiteRegistry.current.canonicalId(r.platform)),
        })
          PopupMenuItem(value: siteId, child: Text(_platformLabel(siteId))),
      ],
      child: _toolbarButtonInner(
        icon: Icons.filter_list,
        active: _platform != 'all',
      ),
    );
  }

  Widget _backupStatusMenu() {
    return PopupMenuButton<Object>(
      key: const ValueKey('backup-status-filter'),
      tooltip: '备份状态筛选',
      onSelected: (v) {
        if (v == '__toggle_deleted__') {
          setState(() => _showDeleted = !_showDeleted);
          unawaited(_reload());
          _afterPositionKeyChange();
          return;
        }
        if (v == '__toggle_favorites__') {
          _toggleOnlyFavorites();
          return;
        }
        if (v is BackupStatusFilter && v != _backupFilter) {
          setState(() => _backupFilter = v);
          _afterPositionKeyChange();
        }
      },
      itemBuilder: (_) => [
        for (final f in BackupStatusFilter.values)
          PopupMenuItem<Object>(
            value: f,
            child: Text(f == _backupFilter ? '${f.label}（当前）' : f.label),
          ),
        const PopupMenuDivider(),
        PopupMenuItem<Object>(
          key: const ValueKey('toggle_only_favorites'),
          value: '__toggle_favorites__',
          child: Semantics(
            checked: _onlyFavorites,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                SizedBox(
                  width: 28,
                  child: Center(
                    child: FavoriteStar(favorite: _onlyFavorites, size: 20),
                  ),
                ),
                const SizedBox(width: 8),
                Text(_onlyFavorites ? '只看收藏（当前）' : '只看收藏'),
              ],
            ),
          ),
        ),
        PopupMenuItem<Object>(
          key: const ValueKey('toggle_show_deleted'),
          value: '__toggle_deleted__',
          child: Semantics(
            checked: _showDeleted,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                SizedBox(
                  width: 28,
                  child: IgnorePointer(
                    child: ExcludeSemantics(
                      child: Checkbox(
                        value: _showDeleted,
                        onChanged: (_) {},
                        visualDensity: VisualDensity.compact,
                        materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                const Text('显示已删除'),
              ],
            ),
          ),
        ),
      ],
      child: _toolbarButtonInner(
        icon: Icons.cloud_outlined,
        active:
            _backupFilter != BackupStatusFilter.all ||
            _showDeleted ||
            _onlyFavorites,
      ),
    );
  }

  /// Whether any of [files] is on this device or still in Drive.
  bool _canRecoverFiles(HistoryRecord record, Iterable<HistoryFile> files) {
    final locator = GalleryLocatorService.instance;
    return files.any((f) {
      if (isSavedHistoryFile(f) || isCloudOnlyHistoryFile(f)) return true;
      final localPresent = locator.hasAccess
          ? (locator.getAssetById(f.mediaId) != null ||
                locator.locateAsset(f, record.postId) != null)
          : null;
      return HistoryDb.canRecoverFile(record, f, localPresent: localPresent);
    });
  }

  bool _canRecoverRecord(HistoryRecord record) =>
      _canRecoverFiles(record, record.files);

  Future<void> _recoverRecord(HistoryRecord record) async {
    await _recoverFiles(record, record.files);
  }

  Future<FileStatus?> _recoverFiles(
    HistoryRecord record,
    Iterable<HistoryFile> files,
  ) async {
    final id = record.id;
    if (id == null) return null;
    final db = await HistoryDb.instance();
    final locator = GalleryLocatorService.instance;
    final cloud = <(HistoryRecord, HistoryFile)>[];
    var local = false;
    for (final file in files) {
      final asset = locator.hasAccess
          ? await locator.getAssetByIdAsync(file.mediaId) ??
                await locator.locateAssetAsync(
                  file,
                  record.postId,
                  platform: record.platform,
                )
          : null;
      if (asset != null) {
        local =
            await db.unhideRestoredFile(
              id,
              file.itemIndex,
              file.isImage,
              localPresent: true,
            ) ||
            local;
      } else if ((isCloudOnlyHistoryFile(file) ||
              DriveBackupCoordinator.instance.cloudFileId(record, file) != null) &&
          !DriveBackupCoordinator.instance.isRestoringAsset(
            DriveBackupCoordinator.assetIdForFile(record, file),
          )) {
        cloud.add((record, file));
      }
    }
    if (local) {
      unawaited(_clearPostsLocalDeletedBestEffort([record]));
    }
    if (cloud.isNotEmpty) {
      await _restoreCloudFiles(cloud);
    } else if (!local && mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('本机和云端均无文件，无法找回')));
    }
    return local ? FileStatus.found : null;
  }

  /// Whether [_withDeletedBadge] puts a badge into the bottom right corner.
  bool _hasCornerBadge(HistoryRecord record) =>
      !record.isDeleted &&
      (partialCloudOnlyItemCount(record) > 0 ||
          (_showsDeletedOf(record) &&
              record.files.any(isDeletedHistoryFile)));

  Widget _wrapDeletedCard(
    HistoryRecord record,
    Widget card, {
    bool badges = true,
  }) {
    return _withDeletedBadge(record, card, badges: badges);
  }

  /// What the badges of a post that is only partly on the phone say.
  List<Widget> _partialBadges(HistoryRecord record) {
    if (record.isDeleted) return const [];
    final deleted = _showsDeletedOf(record)
        ? record.files.where(isDeletedHistoryFile).length
        : 0;
    final cloudOnly = partialCloudOnlyItemCount(record);
    return [
      if (cloudOnly > 0)
        PartialFilesBadge(
          key: Key('cloud_only_files_badge_${record.postId}'),
          text: '含 $cloudOnly 项仅在云端',
        ),
      if (deleted > 0)
        PartialFilesBadge(
          key: Key('deleted_files_badge_${record.postId}'),
          text: '含 $deleted 个已删除',
        ),
    ];
  }

  /// [badges]: false when the card places its [_partialBadges] itself.
  Widget _withDeletedBadge(
    HistoryRecord record,
    Widget card, {
    bool badges = true,
  }) {
    if (!record.isDeleted) {
      final partial = badges ? _partialBadges(record) : const <Widget>[];
      if (partial.isEmpty) return card;
      final marked = Stack(
        children: [
          card,
          Positioned(
            right: 8,
            bottom: 8,
            child: IgnorePointer(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.end,
                spacing: 4,
                children: partial,
              ),
            ),
          ),
        ],
      );
      return _isExactHit(record) && record.files.any(isDeletedHistoryFile)
          ? _withDeletedActions(record, marked)
          : marked;
    }
    if (_searchOpen) return _withDeletedActions(record, card);
    return Stack(
      children: [
        Opacity(opacity: 0.55, child: card),
        if (record.id != null)
          Positioned(right: 8, bottom: 8, child: _recoverButton(record)),
      ],
    );
  }

  /// A search result with deleted files says so below the card, where nothing
  /// covers the text, and offers to get the files again.
  Widget _withDeletedActions(HistoryRecord record, Widget card) {
    final redownload = widget.onRedownloadPost;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (record.isDeleted) Opacity(opacity: 0.55, child: card) else card,
        if (!_selectionMode)
          Padding(
            padding: const EdgeInsets.only(left: 12),
            child: Wrap(
              alignment: WrapAlignment.end,
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 8,
              children: [
                if (record.isDeleted) ...[
                  Text(
                    '已删除',
                    key: Key('search_deleted_${record.postId}'),
                    style: TextStyle(
                      fontSize: 12,
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
                  ),
                  if (record.id != null) _recoverButton(record),
                ],
                TextButton(
                  key: Key('search_redownload_${record.postId}'),
                  onPressed: redownload == null
                      ? null
                      : () => redownload(record.postUrl),
                  child: const Text('重新下载'),
                ),
              ],
            ),
          ),
      ],
    );
  }

  Widget _recoverButton(HistoryRecord record) {
    final restoreLabel = DriveBackupCoordinator.instance.restoreActionLabel(
      record,
    );
    final canRecover = restoreLabel == null && _canRecoverRecord(record);
    return Material(
      color: canRecover
          ? Theme.of(context).colorScheme.primaryContainer
          : Theme.of(context).colorScheme.surfaceContainerHighest,
      borderRadius: BorderRadius.circular(14),
      elevation: 2,
      child: InkWell(
        key: Key('unhide_post_${record.postId}'),
        borderRadius: BorderRadius.circular(14),
        onTap: restoreLabel != null
            ? null
            : canRecover
            ? () => _recoverRecord(record)
            : () {
                ScaffoldMessenger.of(context).showSnackBar(
                  const SnackBar(content: Text('本机和云端均无文件，无法找回')),
                );
              },
        child: Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: 10,
            vertical: 4,
          ),
          child: Text(
            restoreLabel ?? (canRecover ? '找回' : '无法找回'),
            style: TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.w600,
              color: canRecover
                  ? Theme.of(context).colorScheme.onPrimaryContainer
                  : Theme.of(context).disabledColor,
            ),
          ),
        ),
      ),
    );
  }

  Widget _sortMenu() {
    return PopupMenuButton<HistorySort>(
      key: const ValueKey('sort-menu'),
      tooltip: '排序',
      onSelected: (v) {
        if (v == _sort) return;
        setState(() => _sort = v);
        _persistPrefs();
        // A new order starts at the top (v1.11 batch 3).
        _afterPositionKeyChange();
      },
      itemBuilder: (_) => const [
        PopupMenuItem(value: HistorySort.latest, child: Text('最新保存')),
        PopupMenuItem(value: HistorySort.earliest, child: Text('最早保存')),
        PopupMenuItem(value: HistorySort.type, child: Text('按类型')),
        PopupMenuItem(value: HistorySort.mostFiles, child: Text('项最多')),
        PopupMenuItem(value: HistorySort.author, child: Text('按作者')),
      ],
      child: _toolbarButtonInner(
        icon: Icons.swap_vert,
        active: _sort != HistorySort.latest,
      ),
    );
  }

  /// 创作者 sort menu (v1.11 batch 1): three keys, each with both directions.
  /// Only shown in the 创作者 view; the choice is persisted with the other
  /// history preferences.
  Widget _creatorSortMenu() {
    String label(CreatorSort mode) => switch (mode) {
      CreatorSort.postCount => '帖子数',
      CreatorSort.latestSaved => '最近保存',
      CreatorSort.name => '名称',
    };
    final atDefault =
        _creatorSort == CreatorSortState.defaults.mode &&
        _creatorSortDescending == CreatorSortState.defaults.descending;
    return PopupMenuButton<CreatorSortState>(
      key: const ValueKey('creator-sort-menu'),
      tooltip: '创作者排序',
      onSelected: (value) {
        setState(() {
          _creatorSort = value.mode;
          _creatorSortDescending = value.descending;
        });
        _persistPrefs();
        // 创作者 ordering is one of the page's own sorts: a change starts the
        // grid at the top (v1.11 batch 3).
        _afterPositionKeyChange();
      },
      itemBuilder: (_) => [
        for (final mode in CreatorSort.values)
          for (final descending in const [true, false])
            PopupMenuItem<CreatorSortState>(
              value: CreatorSortState(mode: mode, descending: descending),
              child: Text(
                '${label(mode)} · ${descending ? '降序' : '升序'}'
                '${_creatorSort == mode && _creatorSortDescending == descending ? ' （当前）' : ''}',
              ),
            ),
      ],
      child: _toolbarButtonInner(icon: Icons.swap_vert, active: !atDefault),
    );
  }

  /// 标签 sort menu, shaped like the creators' one.
  Widget _tagSortMenu() {
    String label(TagSort mode) => switch (mode) {
      TagSort.recentlyUsed => '最近使用',
      TagSort.postCount => '帖子数',
      TagSort.name => '名称',
    };
    final atDefault =
        _tagSort == TagSortState.defaults.mode &&
        _tagSortDescending == TagSortState.defaults.descending;
    return PopupMenuButton<TagSortState>(
      key: const ValueKey('tag-sort-menu'),
      tooltip: '标签排序',
      onSelected: (value) {
        setState(() {
          _tagSort = value.mode;
          _tagSortDescending = value.descending;
        });
        _persistPrefs();
        _afterPositionKeyChange();
      },
      itemBuilder: (_) => [
        for (final mode in TagSort.values)
          for (final descending in const [true, false])
            PopupMenuItem<TagSortState>(
              value: TagSortState(mode: mode, descending: descending),
              child: Text(
                '${label(mode)} · ${descending ? '降序' : '升序'}'
                '${_tagSort == mode && _tagSortDescending == descending ? ' （当前）' : ''}',
              ),
            ),
      ],
      child: _toolbarButtonInner(icon: Icons.swap_vert, active: !atDefault),
    );
  }

  Widget _toolbarButtonInner({required IconData icon, required bool active}) {
    return Container(
      width: 34,
      height: 34,
      margin: const EdgeInsets.symmetric(horizontal: 2),
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: active ? SecondaryBg.pink(context) : Colors.transparent,
        shape: BoxShape.circle,
      ),
      child: Icon(icon, size: 18),
    );
  }

  String _platformLabel(String key) => key == 'all'
      ? '全部'
      : platformLabel(
          key,
          savedDisplayName: _records
              .where(
                (r) =>
                    SiteRegistry.current.sameSite(r.platform, key) &&
                    r.platformDisplayName?.trim().isNotEmpty == true,
              )
              .map((r) => r.platformDisplayName)
              .firstOrNull,
        );

  Widget _body() {
    if (_loading) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_dbError != null) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text('记录读取失败：$_dbError'),
            const SizedBox(height: 8),
            FilledButton(onPressed: _reload, child: const Text('重试')),
          ],
        ),
      );
    }
    if (_records.isEmpty && !_searchOpen) {
      return _emptyAll();
    }
    if (_filtered.isEmpty) {
      return _emptyFiltered();
    }
    return _modeStack();
  }

  /// Shows the mode in view, and only that one (v1.11 batch 3).
  ///
  /// A mode is created the first time it is entered and remembered afterwards;
  /// while it is hidden nothing of it exists in the tree, so it cannot issue a
  /// thumbnail request and cannot react to a refresh. What it keeps is its
  /// scroll offset (through its own [ScrollController] and [PageStorage]) and
  /// its decoded thumbnails (through the image cache), and its data change is
  /// applied the moment it is switched back to. Lazy building is untouched: the
  /// visible mode still builds only the cards near the viewport.
  Widget _modeStack() {
    return KeyedSubtree(
      key: ValueKey('history_view_${_view.name}'),
      child: _modeBody(_view),
    );
  }

  Widget _modeBody(HistoryView view) {
    _modeSubtrees[view] = _buildModeView(view);
    _modePendingUpdate.remove(view);
    return _modeSubtrees[view]!;
  }

  Widget _buildModeView(HistoryView view) =>
      FrameTimingLog.instance.work('grid_build', () => _buildGridOf(view));

  Widget _buildGridOf(HistoryView view) {
    FrameTimingLog.instance.gridBuilt();
    final controller = _modeScroll.putIfAbsent(
      view,
      () => _newController(view),
    );
    final child = switch (view) {
      HistoryView.posts =>
        !_searchOpen && _layout == HistoryLayout.waterfall
            ? _postsWaterfall(controller)
            : _postsList(controller),
      HistoryView.all => _allWaterfall(controller),
      HistoryView.creators => _creators(controller),
      HistoryView.tags => _tags(controller),
    };
    return HistoryFastScrollbar(
      controller: controller,
      visibleMonth: _visibleScrollMonth,
      child: child,
    );
  }

  /// Data changed. Every hidden mode now owes itself a rebuild, which it gets
  /// the moment it is switched back to.
  void _markHiddenModesPending() {
    for (final view in _modeSubtrees.keys) {
      if (view != _view) _modePendingUpdate.add(view);
    }
  }

  /// Modes entered so far, for tests (v1.11 batch 3).
  @visibleForTesting
  Set<HistoryView> get keptModesForTesting =>
      Set<HistoryView>.of(_modeSubtrees.keys);

  /// Rows and visible rows, for tests.
  @visibleForTesting
  int get recordCountForTesting => _records.length;

  /// The records the page is showing, in the order it read them (v1.11
  /// build 59).
  @visibleForTesting
  List<HistoryRecord> get recordsForTesting => List.of(_records);

  @visibleForTesting
  int get filteredCountForTesting => _filtered.length;

  // The position rules are about where the list ends up, so they are asserted
  // on the real offsets rather than on the pixels of a rendered card
  // (v1.11 batch 3).

  @visibleForTesting
  double get scrollOffsetForTesting => _activeOffset;

  @visibleForTesting
  void scrollToForTesting(double offset) {
    if (!_activeAttached) return;
    _activeController.jumpTo(
      offset.clamp(0.0, _activeController.position.maxScrollExtent),
    );
  }

  /// The card nearest the top edge right now — what an update that must not
  /// move anything holds on to.
  @visibleForTesting
  String? get firstVisibleKeyForTesting => _captureAnchor()?.key;

  /// The first fully visible card — what a layout switch holds on to.
  @visibleForTesting
  String? get firstAlignedKeyForTesting =>
      _captureAnchor(preference: AnchorPreference.aligned)?.key;

  /// A card's top relative to the viewport edge and its height, for tests.
  @visibleForTesting
  (double, double)? itemPlacementForTesting(String key) {
    if (!_activeAttached) return null;
    final box = _anchors[key]?.currentContext?.findRenderObject();
    if (box is! RenderBox || !box.attached) return null;
    final viewport = RenderAbstractViewport.maybeOf(box);
    if (viewport == null) return null;
    final reveal = viewport.getOffsetToReveal(box, 0).offset;
    if (!reveal.isFinite) return null;
    return (reveal - _activeController.position.pixels, box.size.height);
  }

  @visibleForTesting
  HistoryScrollKey get scrollKeyForTesting => _positionKey;

  /// Hidden modes that still owe themselves a rebuild, for tests.
  @visibleForTesting
  Set<HistoryView> get pendingModeUpdatesForTesting =>
      Set<HistoryView>.of(_modePendingUpdate);

  /// Every card of the 帖子 mode in the order it is shown, with its group
  /// title (今天 / 昨天 / 本周 / a date), for tests (v1.11 build 59).
  @visibleForTesting
  List<({String group, int? id, String postId})> get postGroupsForTesting => [
    for (final group in _groupPosts(_filtered))
      for (final record in group.posts)
        (group: group.title, id: record.id, postId: record.postId),
  ];

  /// Delete [records] through the page's own delete path, for tests
  /// (v1.11 build 59).
  @visibleForTesting
  Future<void> deleteRecordsForTesting(List<HistoryRecord> records) async =>
      _deleteDatabaseRecords(await HistoryDb.instance(), records);

  Widget _emptyAll() {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            Icons.photo_library_outlined,
            size: 64,
            color: AppTokens.textSecondary,
          ),
          const SizedBox(height: 12),
          const Text('还没有下载记录，去首页解析第一条帖子吧'),
          const SizedBox(height: 8),
          FilledButton(onPressed: widget.onGoParse, child: const Text('去解析')),
        ],
      ),
    );
  }

  /// The searched link or ID names no saved post.
  Widget _emptyLookup(HistoryPostLookup lookup) {
    if (lookup.resolving) {
      return const Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          spacing: 12,
          children: [CircularProgressIndicator(), Text('正在识别短链接…')],
        ),
      );
    }
    final link = lookup.link;
    final parse = widget.onRedownloadPost;
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        spacing: 12,
        children: [
          Icon(
            lookup.issue == HistoryLookupIssue.offline
                ? Icons.wifi_off
                : Icons.search_off,
            size: 64,
            color: AppTokens.textSecondary,
          ),
          Text(switch (lookup.issue) {
            HistoryLookupIssue.offline => '需要联网才能识别短链接',
            HistoryLookupIssue.unresolved => '短链接暂时无法识别',
            null => lookup.removed ? '这个帖子的记录已彻底删除' : '没有保存过这个帖子',
          }),
          Wrap(
            spacing: 8,
            children: [
              if (lookup.issue != null)
                OutlinedButton(
                  onPressed: () => _searchInputChanged(_query),
                  child: const Text('重试'),
                ),
              if (link != null &&
                  parse != null &&
                  lookup.issue != HistoryLookupIssue.offline)
                FilledButton(
                  onPressed: () => parse(link),
                  child: const Text('解析这个链接'),
                ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _emptyFiltered() {
    if (_lookup case final lookup?
        when lookup.link != null ||
            ((lookup.exactId || lookup.removed) && _searchResults.isEmpty)) {
      return _emptyLookup(lookup);
    }
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.search_off, size: 64, color: AppTokens.textSecondary),
          const SizedBox(height: 12),
          const Text('没有找到匹配的记录'),
          const SizedBox(height: 8),
          OutlinedButton(onPressed: _clearFilters, child: const Text('清除筛选')),
        ],
      ),
    );
  }

  Widget _refreshWrapper(Widget child) {
    return RefreshIndicator(
      onRefresh: () async {
        await _reload();
        historyBackground(
          'refresh-scan',
          () async {
            final locator = GalleryLocatorService.instance;
            if (locator.hasAccess) {
              await LocalThumbnailQueue.instance.waitUntilIdleForHeavyOp();
              ThumbnailDiagnostics.instance.beginHeavyOp();
              try {
                await locator.scanAlbum(force: true);
              } finally {
                ThumbnailDiagnostics.instance.endHeavyOp();
              }
            }
            if (mounted) setState(() {});
          },
          timeout: const Duration(seconds: 5),
          deadline: _historyRefresh.deadline,
        );
      },
      child: child,
    );
  }

  /// A lazy masonry block for one group (v1.11 batch 2).
  ///
  /// The cards are laid out by two side-by-side sliver lists, so only the cards
  /// near the viewport exist and only those ask for a local thumbnail. The
  /// placement comes from [LazyMasonrySliver.estimatedHeightOf], i.e. from the
  /// cover's aspect ratio — never from measuring an off-screen card.
  /// [itemKeys] identify the ordered items so an element follows its content
  /// when the order changes.
  Widget _groupMasonry({
    required List<String> itemKeys,
    required double Function(int index, double columnWidth) estimatedHeightOf,
    required Widget Function(BuildContext, int) itemBuilder,
    bool balanced = false,
  }) {
    return SliverPadding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      sliver: LazyMasonrySliver(
        itemKeys: itemKeys,
        estimatedHeightOf: estimatedHeightOf,
        itemBuilder: itemBuilder,
        balanced: balanced,
      ),
    );
  }

  Widget _postsWaterfall(ScrollController controller) {
    final groups = _groupPosts(_filtered);
    return _refreshWrapper(
      KeyedSubtree(
        key: _scrollContainerKey,
        child: CustomScrollView(
          controller: controller,
          key: const PageStorageKey<String>('history_scroll_posts'),
          slivers: [
            const SliverToBoxAdapter(child: SizedBox(height: 8)),
            for (var gi = 0; gi < groups.length; gi++)
              historyGroupSliver(
                title: groups[gi].title,
                background: Theme.of(context).scaffoldBackgroundColor,
                content: _groupMasonry(
                  balanced: true,
                  itemKeys: [
                    for (final record in groups[gi].posts) 'wf-${record.id}',
                  ],
                  estimatedHeightOf: (index, columnWidth) => _cellHeight(
                    columnWidth,
                    (width) =>
                        waterfallCardHeight(groups[gi].posts[index], width),
                  ),
                  itemBuilder: (context, index) {
                    final record = groups[gi].posts[index];
                    final key = _postKey(record);
                    return _wrapFirstRow(
                      gi == 0 && index == 0,
                      _anchored(
                        key,
                        record.createdAt,
                        _highlightWrapper(
                          record.postId,
                          ValueListenableBuilder<DriveBackupState>(
                            valueListenable: DriveBackupCoordinator.instance
                                .postStateListenable(
                                  record.platform,
                                  record.postId,
                                ),
                            builder: (context, driveState, _) =>
                                // A history write or a download tick lands on this post's
                                // own notifiers, so the card refreshes without the grid
                                // being rebuilt (v1.15 build 139).
                                ValueListenableBuilder<HistoryRecord>(
                                  valueListenable: _recordStateOf(record),
                                  builder: (context, record, _) =>
                                      ValueListenableBuilder<
                                        _DownloadCardState
                                      >(
                                        valueListenable: _downloadStateOf(
                                          record.postId,
                                        ),
                                        builder: (context, dl, _) {
                                          final effectiveDriveState =
                                              resolveCardDriveState(
                                                record,
                                                driveState,
                                              );
                                          DriveBackupCoordinator.instance
                                              .noteCardBuild(
                                                record.platform,
                                                record.postId,
                                                effectiveDriveState,
                                              );
                                          return _wrapDeletedCard(
                                            record,
                                            WaterfallPostCard(
                                              key: ValueKey('wf-${record.id}'),
                                              record: record,
                                              partialBadges: _partialBadges(
                                                record,
                                              ),
                                              tagCount: _searchTags
                                                  .shownTags(record.postKey)
                                                  .length,
                                              favorite: _searchTags.isFavorite(
                                                record.postKey,
                                              ),
                                              onToggleFavorite: record.isDeleted
                                                  ? null
                                                  : () =>
                                                        _toggleFavorite(record),
                                              showDeleted: _showDeleted,
                                              selectionMode: _selectionMode,
                                              selected: _selected.contains(key),
                                              driveBackupState:
                                                  effectiveDriveState,
                                              downloadProgress:
                                                  dl.progress ??
                                                  (_recordFailed(record)
                                                      ? 0
                                                      : null),
                                              downloadPaused: dl.paused,
                                              downloadUserPaused: dl.userPaused,
                                              downloadStatusText: dl.statusText,
                                              downloadStalled: dl.stalled,
                                              downloadWaitingForNetwork:
                                                  dl.waitingForNetwork,
                                              downloadFailed:
                                                  dl.failed ||
                                                  _recordFailed(record),
                                              downloadIsFinishing:
                                                  dl.isFinishing,
                                              downloadSavingPhase:
                                                  dl.savingPhase,
                                              downloadFailureReason:
                                                  dl.failureReason ??
                                                  record.downloadError,
                                              downloadTransferState:
                                                  dl.transferState,
                                              downloadTotalKnown: dl.totalKnown,
                                              onToggleDownload:
                                                  _recordFailed(record)
                                                  ? () => _reparse(record)
                                                  : !dl.supportsPause &&
                                                        !dl.failed
                                                  ? null
                                                  : () => _toggleDownload(
                                                      record.postId,
                                                    ),
                                              onTapQueue: _openDownloadQueue,
                                              onCancelDownload: () =>
                                                  _cancelDownload(
                                                    record.postId,
                                                  ),
                                              onTap: () => _openRecord(record),
                                              onLongPress: () =>
                                                  _enterSelection(key),
                                              onToggleSelect: () =>
                                                  _toggleSelection(key),
                                            ),
                                            badges: false,
                                          );
                                        },
                                      ),
                                ),
                          ),
                        ),
                      ),
                    );
                  },
                ),
              ),
            _selectionFooter(96),
          ],
        ),
      ),
    );
  }

  Widget _postsList(ScrollController controller) {
    final groups = _groupPosts(_filtered);
    return _refreshWrapper(
      KeyedSubtree(
        key: _scrollContainerKey,
        child: CustomScrollView(
          controller: controller,
          key: const PageStorageKey<String>('history_scroll_posts_list'),
          slivers: [
            const SliverToBoxAdapter(child: SizedBox(height: 8)),
            for (var gi = 0; gi < groups.length; gi++)
              historyGroupSliver(
                title: groups[gi].title,
                background: Theme.of(context).scaffoldBackgroundColor,
                content: SliverPadding(
                  padding: EdgeInsets.symmetric(
                    horizontal: _searchOpen ? 12 : 16,
                  ),
                  sliver: SliverList(
                    delegate: SliverChildBuilderDelegate((context, index) {
                      final record = groups[gi].posts[index];
                      if (_jumpRows case final rows?
                          when !rows.real.contains(_postKey(record))) {
                        return _anchored(
                          _postKey(record),
                          record.createdAt,
                          SizedBox(height: rows.height),
                        );
                      }
                      return _postListRow(
                        record,
                        first: gi == 0 && index == 0,
                      );
                    }, childCount: groups[gi].posts.length),
                  ),
                ),
              ),
            _selectionFooter(24),
          ],
        ),
      ),
    );
  }

  /// A post that only the search by link or ID shows is not in the loaded
  /// list, and the selection works on that list.
  bool _canSelect(HistoryRecord record) =>
      _view == HistoryView.posts &&
      (!_isExactHit(record) || _loadedRecord(record.postKey) != null);

  Widget _postListRow(HistoryRecord record, {required bool first}) {
    final key = _postKey(record);
    final selectable = _canSelect(record);
    return _wrapFirstRow(
      first,
      _anchored(
        key,
        record.createdAt,
        _highlightWrapper(
          record.postId,
          Padding(
            padding: EdgeInsets.only(
              bottom: _searchOpen ? 8 : 12,
            ),
            child: Dismissible(
              key: ValueKey('row-${record.id}'),
              direction: _selectionMode || !selectable
                  ? DismissDirection.none
                  : DismissDirection.endToStart,
              background: Container(
                alignment: Alignment.centerRight,
                padding: const EdgeInsets.only(right: 20),
                decoration: BoxDecoration(
                  color: AppTokens.primary,
                  borderRadius: BorderRadius.circular(
                    AppTokens.cardRadius,
                  ),
                ),
                child: const Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      Icons.delete_outline,
                      color: Colors.white,
                    ),
                    SizedBox(width: 6),
                    Text(
                      '删除',
                      style: TextStyle(color: Colors.white),
                    ),
                  ],
                ),
              ),
              confirmDismiss: (_) async {
                await _deleteRecords([record]);
                return false;
              },
              child: ValueListenableBuilder<DriveBackupState>(
                valueListenable: DriveBackupCoordinator
                    .instance
                    .postStateListenable(
                      record.platform,
                      record.postId,
                    ),
                builder: (context, driveState, _) =>
                    // Same as the waterfall: this row follows its own
                    // record and download notifiers (v1.15 build 139).
                    ValueListenableBuilder<HistoryRecord>(
                      valueListenable: _recordStateOf(record),
                      builder: (context, record, _) =>
                          ValueListenableBuilder<
                            _DownloadCardState
                          >(
                            valueListenable: _downloadStateOf(
                              record.postId,
                            ),
                            builder: (context, dl, _) {
                              final effectiveDriveState =
                                  resolveCardDriveState(
                                    record,
                                    driveState,
                                  );
                              DriveBackupCoordinator.instance
                                  .noteCardBuild(
                                    record.platform,
                                    record.postId,
                                    effectiveDriveState,
                                  );
                              return _wrapDeletedCard(
                                record,
                                ListPostRow(
                                  record: record,
                                  tagCount: _searchTags
                                      .shownTags(
                                        record.postKey,
                                      )
                                      .length,
                                  favorite: _searchTags
                                      .isFavorite(
                                        record.postKey,
                                      ),
                                  onToggleFavorite:
                                      record.isDeleted
                                      ? null
                                      : () => _toggleFavorite(
                                          record,
                                        ),
                                  cornerBadge:
                                      _hasCornerBadge(record),
                                  searchMatches: _searchOpen
                                      ? _searchResults[record
                                                    .postKey]
                                                ?.matches ??
                                            const []
                                      : null,
                                  searchTags:
                                      _searchTags
                                          .byPost[record
                                          .postKey] ??
                                      const [],
                                  showDeleted: _showsDeletedOf(
                                                      record,
                                                    ),
                                  selectionMode:
                                      _selectionMode,
                                  selected: _selected
                                      .contains(key),
                                  driveBackupState:
                                      effectiveDriveState,
                                  downloadProgress:
                                      dl.progress ??
                                      (_recordFailed(record)
                                          ? 0
                                          : null),
                                  downloadPaused: dl.paused,
                                  downloadUserPaused:
                                      dl.userPaused,
                                  downloadStatusText:
                                      dl.statusText,
                                  downloadStalled: dl.stalled,
                                  downloadFailed:
                                      dl.failed ||
                                      _recordFailed(record),
                                  downloadIsFinishing:
                                      dl.isFinishing,
                                  downloadSavingPhase:
                                      dl.savingPhase,
                                  downloadFailureReason:
                                      dl.failureReason ??
                                      record.downloadError,
                                  downloadTransferState:
                                      dl.transferState,
                                  downloadTotalKnown:
                                      dl.totalKnown,
                                  onToggleDownload:
                                      _recordFailed(record)
                                      ? () => _reparse(record)
                                      : !dl.supportsPause &&
                                            !dl.failed
                                      ? null
                                      : () => _toggleDownload(
                                          record.postId,
                                        ),
                                  onTapQueue:
                                      _openDownloadQueue,
                                  onCancelDownload: () =>
                                      _cancelDownload(
                                        record.postId,
                                      ),
                                  onTap: () =>
                                      _openRecord(record),
                                  onLongPress: selectable
                                      ? () => _enterSelection(key)
                                      : null,
                                  onToggleSelect: selectable
                                      ? () => _toggleSelection(key)
                                      : null,
                                  onReparse: () =>
                                      _reparse(record),
                                  onOpenOriginal: () =>
                                      _openOriginal(
                                        record.postUrl,
                                      ),
                                ),
                              );
                            },
                          ),
                    ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _allWaterfall(ScrollController controller) {
    final groups = _groupMedia(_filtered);
    // A deleted post may have no picture left, but it was saved.
    final deletedHits = [
      for (final record in _exactHits)
        if (record.isDeleted) record,
    ];
    if (groups.isEmpty && deletedHits.isEmpty) return _emptyFiltered();
    return _refreshWrapper(
      KeyedSubtree(
        key: _scrollContainerKey,
        child: CustomScrollView(
          controller: controller,
          key: const PageStorageKey<String>('history_scroll_all'),
          slivers: [
            const SliverToBoxAdapter(child: SizedBox(height: 8)),
            for (final record in deletedHits)
              SliverPadding(
                padding: const EdgeInsets.symmetric(horizontal: 12),
                sliver: SliverToBoxAdapter(
                  child: _postListRow(
                    record,
                    first: record == deletedHits.first,
                  ),
                ),
              ),
            for (var gi = 0; gi < groups.length; gi++)
              if (_searchOpen) ...[
                SliverToBoxAdapter(child: _mediaSearchHeading(groups[gi])),
                SliverPadding(
                  padding: const EdgeInsets.fromLTRB(12, 0, 12, 14),
                  sliver: SliverGrid.builder(
                    gridDelegate:
                        const SliverGridDelegateWithFixedCrossAxisCount(
                          crossAxisCount: 4,
                          mainAxisSpacing: 4,
                          crossAxisSpacing: 4,
                        ),
                    itemCount: groups[gi].media.length,
                    itemBuilder: (_, index) =>
                        _historyMediaCard(
                          groups[gi],
                          index,
                          gi == 0 && deletedHits.isEmpty,
                        ),
                  ),
                ),
              ] else
                historyGroupSliver(
                  title: groups[gi].title,
                  background: Theme.of(context).scaffoldBackgroundColor,
                  content: _groupMasonry(
                    itemKeys: [
                      for (final ref in groups[gi].media)
                        'all-${ref.record.id}-${ref.itemIndex}',
                    ],
                    estimatedHeightOf: (index, columnWidth) {
                      final ref = groups[gi].media[index];
                      return _cellHeight(
                        columnWidth,
                        (width) => allMediaCardHeight(
                          allMediaItemFor(ref.record, ref.itemIndex),
                          width,
                        ),
                      );
                    },
                    itemBuilder: (_, index) =>
                        _historyMediaCard(
                          groups[gi],
                          index,
                          gi == 0 && deletedHits.isEmpty,
                        ),
                  ),
                ),
            _selectionFooter(96),
          ],
        ),
      ),
    );
  }

  Widget _mediaSearchHeading(_MediaGroup group) {
    final matches =
        _searchResults[group.searchPostKey]?.matches ??
        const <HistoryFieldMatch>[];
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 0, 12, 6),
      child: Row(
        children: [
          Expanded(
            child: Text(
              group.title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
            ),
          ),
          if (matches.isNotEmpty) ...[
            const SizedBox(width: 8),
            Flexible(flex: 2, child: HistorySearchMatches(matches: matches)),
          ],
        ],
      ),
    );
  }

  Widget _historyMediaCard(_MediaGroup group, int index, bool firstGroup) {
    final ref = group.media[index];
    final matches = _searchOpen
        ? _searchResults[ref.record.postKey]?.matches ??
              const <HistoryFieldMatch>[]
        : const <HistoryFieldMatch>[];
    final key = _mediaKey(ref.record, ref.itemIndex);
    final itemFiles = ref.record.files
        .where((f) => f.itemIndex == ref.itemIndex)
        .toList();
    final isDeletedItem =
        ref.record.isDeleted || itemFiles.any(isDeletedHistoryFile);
    final showDeleted = _showsDeletedOf(ref.record);
    final locator = GalleryLocatorService.instance;
    final canRecoverItem =
        showDeleted &&
        isDeletedItem &&
        itemFiles.any((f) {
          final localPresent = locator.hasAccess
              ? (locator.getAssetById(f.mediaId) != null ||
                    locator.locateAsset(f, ref.record.postId) != null)
              : null;
          return HistoryDb.canRecoverFile(
            ref.record,
            f,
            localPresent: localPresent,
          );
        });
    return _wrapFirstRow(
      firstGroup && index == 0,
      _anchored(
        key,
        _fileSavedAt(ref),
        _highlightWrapper(
          ref.record.postId,
          AllMediaCard(
            key: ValueKey('all-${ref.record.id}-${ref.itemIndex}'),
            record: ref.record,
            searchLayout: _searchOpen,
            filenameMatch: matches.any(
              (match) =>
                  match.field == HistorySearchField.filename &&
                  match.itemIndex == ref.itemIndex,
            ),
            itemIndex: ref.itemIndex,
            selectionMode: _selectionMode,
            selected: _selected.contains(key),
            favorite: _searchTags.isFavorite(ref.record.postKey),
            isDeleted: showDeleted && isDeletedItem,
            canRecover: canRecoverItem,
            onRecover: (showDeleted && isDeletedItem && ref.record.id != null)
                ? () async {
                    await _recoverFiles(ref.record, itemFiles);
                  }
                : null,
            onTap: () =>
                _openRecord(ref.record, highlightItemIndex: ref.itemIndex),
            onLongPress: () => _enterSelection(key),
            onToggleSelect: () => _toggleSelection(key),
          ),
        ),
      ),
    );
  }

  Widget _creators(ScrollController controller) {
    final creators = _creatorGroups(_filtered);
    return _refreshWrapper(
      KeyedSubtree(
        key: _scrollContainerKey,
        child: GridView.builder(
          controller: controller,
          key: const PageStorageKey<String>('history_scroll_creators'),
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
          gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: 2,
            crossAxisSpacing: 12,
            mainAxisSpacing: 16,
            childAspectRatio: 0.72,
          ),
          itemCount: creators.length,
          itemBuilder: (context, index) {
            final c = creators[index];
            return _wrapFirstRow(
              index == 0,
              _anchored(
                'c:${c.platform}:${c.authorName}',
                DateTime.fromMillisecondsSinceEpoch(c.latestSavedMs),
                CreatorCard(
                  authorName: c.authorName,
                  platform: c.platform,
                  savedDisplayName: _platformLabel(c.platform),
                  postCount: c.postCount,
                  itemCount: c.itemCount,
                  thumbs: c.thumbs,
                  onTap: () {
                    // 创作者 → 帖子 with this author is a filter change, so the list
                    // starts at its top (v1.11 batch 3) instead of inheriting the
                    // creators offset, which parked it at the end.
                    _rememberScrollNow();
                    setState(() {
                      _beginModeSwitch(HistoryView.posts);
                      _view = HistoryView.posts;
                      _author = c.authorName;
                    });
                    _afterPositionKeyChange();
                  },
                ),
              ),
            );
          },
        ),
      ),
    );
  }

  String _tagName(int id) => id == untaggedHistoryTagId
      ? '未加标签'
      : _searchTags.tags.where((tag) => tag.id == id).firstOrNull?.name ?? '';

  /// Groups [records] when they or their tags changed. A large list is grouped
  /// in the background, and the cards on screen stay until that is done.
  void _updateTagGroups(List<HistoryRecord> records) {
    if (identical(_searchTags, _tagGroupTags) &&
        listEquals(records, _tagGroupRecords)) {
      return;
    }
    _tagGroupRecords = records;
    _tagGroupTags = _searchTags;
    final revision = ++_tagGroupRevision;
    final input = TagGroupInput.of(records, _searchTags);
    if (!groupsTagsInBackground(records.length)) {
      _tagGroups = (records: records, groups: groupPostsByTag(input));
      return;
    }
    unawaited(() async {
      List<TagGroup> groups;
      try {
        groups = await groupPostsByTagInBackground(input);
      } catch (error) {
        DevLog.write('HIST', 'group tags: ${error.runtimeType}');
        groups = groupPostsByTag(input);
      }
      if (!mounted || revision != _tagGroupRevision) return;
      setState(() => _tagGroups = (records: records, groups: groups));
    }());
  }

  List<TagGroup> _sortedTagGroups() => sortTagGroups(
    _tagGroups?.groups ?? const [],
    _searchTags,
    mode: _tagSort,
    descending: _tagSortDescending,
  );

  /// One picture per post, newest post first. A post without a file keeps its
  /// cell, with the placeholder of a missing picture.
  List<HistThumbRef> _tagThumbs(TagGroup group) => [
    for (final index in group.covers)
      if (_tagGroups!.records[index] case final record)
        HistThumbRef(
          record,
          (_showDeleted ? record.catalogFilesWithDeleted : record.catalogFiles)
                  .firstOrNull
                  ?.itemIndex ??
              0,
        ),
  ];

  Iterable<HistThumbRef> _tagCovers() =>
      _sortedTagGroups().expand(_tagThumbs);

  Widget _tags(ScrollController controller) {
    if (_tagsRead) _updateTagGroups(_filtered);
    if (_tagGroups == null) {
      return const Center(child: CircularProgressIndicator());
    }
    final groups = _sortedTagGroups();
    final tags = {for (final tag in _searchTags.tags) tag.id: tag};
    return _refreshWrapper(
      KeyedSubtree(
        key: _scrollContainerKey,
        child: GridView.builder(
          controller: controller,
          key: const PageStorageKey<String>('history_scroll_tags'),
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
          gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: 2,
            crossAxisSpacing: 12,
            mainAxisSpacing: 16,
            childAspectRatio: 0.72,
          ),
          itemCount: groups.length,
          itemBuilder: (context, index) {
            final group = groups[index];
            final tag = tags[group.tagId];
            return _wrapFirstRow(
              index == 0,
              _anchored(
                't:${group.tagId}',
                DateTime.fromMillisecondsSinceEpoch(tag?.lastUsedAt ?? 0),
                TagCard(
                  key: ValueKey('tag_card_${group.tagId}'),
                  name: _tagName(group.tagId),
                  postCount: group.postCount,
                  thumbs: _tagThumbs(group),
                  favorite: tag?.isFavorite ?? false,
                  untagged: tag == null,
                  showDeleted: _showDeleted,
                  onTap: () {
                    _rememberScrollNow();
                    setState(() {
                      _beginModeSwitch(HistoryView.posts);
                      _view = HistoryView.posts;
                      _tagId = group.tagId;
                    });
                    _afterPositionKeyChange();
                    _updateItemCount();
                  },
                  onLongPress: tag == null
                      ? null
                      : () async {
                          HapticFeedback.mediumImpact();
                          final db = await HistoryDb.instance();
                          if (!context.mounted) return;
                          await showTagActions(context, db, _searchTags, tag);
                        },
                ),
              ),
            );
          },
        ),
      ),
    );
  }

  List<_CreatorGroup> _creatorGroups(List<HistoryRecord> records) {
    final map = <String, _CreatorGroup>{};
    for (final r in records) {
      final author = r.authorName ?? '';
      final group = map.putIfAbsent(
        '${SiteRegistry.current.canonicalId(r.platform)}:$author',
        () => _CreatorGroup(
          authorName: author,
          platform: SiteRegistry.current.canonicalId(r.platform),
        ),
      );
      group.postCount++;
      group.itemCount += savedMediaEntryCount(r.catalogFiles);
      final createdMs = r.createdAt.millisecondsSinceEpoch;
      if (createdMs > group.latestSavedMs) group.latestSavedMs = createdMs;
      for (final f in r.catalogFiles) {
        if (f.savedAt > group.latestSavedMs) group.latestSavedMs = f.savedAt;
        if (group.thumbs.length < 4) {
          group.thumbs.add(HistThumbRef(r, f.itemIndex));
        }
      }
    }
    // Ordering runs on the grouped data already in memory: no query and no
    // native sort-key call (build 35).
    return sortCreators(
      map.values.toList(),
      mode: _creatorSort,
      descending: _creatorSortDescending,
    );
  }

  // Entry removed from the app bar menu (see docs/tasks/HANDOFF.md); kept
  // until full catalog cleanup is scheduled.
  // ignore: unused_element
  Future<void> _confirmClearAll() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('清空历史记录？'),
        content: const Text('将删除全部下载记录，相册中的文件不受影响。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('清空'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    await HistoryDb.instance().then((db) => db.clear());
    await _reload();
    if (!mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(const SnackBar(content: Text('历史记录已清空')));
  }
}

/// What one card shows about the download of its post.
///
/// The page polls the download manager every few seconds. Holding the result
/// in a small comparable value per postId is what keeps a poll that moves one
/// download from rebuilding every card on screen (v1.15 build 139).
class _DownloadCardState {
  const _DownloadCardState({
    this.progress,
    this.paused = false,
    this.userPaused = false,
    this.statusText,
    this.stalled = false,
    this.failed = false,
    this.waitingForNetwork = false,
    this.offline = false,
    this.isFinishing = false,
    this.savingPhase,
    this.failureReason,
    this.supportsPause = true,
    this.transferState,
    this.totalKnown = false,
  });

  /// A post with no unfinished download: the card shows no overlay at all.
  const _DownloadCardState.none() : this();

  factory _DownloadCardState.of(DownloadBatch batch, {required bool offline}) {
    final now = DateTime.now().millisecondsSinceEpoch;
    DownloadJob? finishing;
    for (final job in batch.jobs) {
      if (job.isFinishing) {
        finishing = job;
        break;
      }
    }
    return _DownloadCardState(
      progress: batch.progress,
      paused: batch.isPaused,
      userPaused: batch.isUserPaused,
      statusText: batch.statusText,
      stalled: batch.isStalledAt(now),
      failed: batch.isTerminal && batch.failedCount > 0,
      waitingForNetwork: offline || batch.waitingForNetwork,
      offline: offline,
      isFinishing: finishing != null,
      savingPhase: finishing?.savingPhase,
      failureReason: batch.failureReason,
      supportsPause: batch.supportsPause,
      // Transfer-pipeline scalars: resolveDownloadStatus picks its new-pipeline
      // branch (percent labels, storage-full, network-wait) from these alone,
      // so the overlay no longer needs the batch object itself.
      transferState: batchTransferState(batch),
      totalKnown:
          batch.succeeded > 0 ||
          batch.jobs.any(
            (j) => (j.expectedBytes ?? 0) > 0 || (j.fileBytes ?? 0) > 0,
          ),
    );
  }

  final double? progress;
  final bool paused;
  final bool userPaused;
  final String? statusText;
  final bool stalled;
  final bool failed;
  final bool waitingForNetwork;
  final bool offline;
  final bool isFinishing;
  final String? savingPhase;
  final String? failureReason;
  final bool supportsPause;

  /// Aggregated transfer-pipeline state of the batch ('running', 'paused',
  /// 'storage_full', ...); null for legacy-pipeline batches.
  final String? transferState;

  /// Whether the download total size is known, so the overlay can show a
  /// percentage instead of a bare "下载中" label.
  final bool totalKnown;

  @override
  bool operator ==(Object other) =>
      other is _DownloadCardState &&
      progress == other.progress &&
      paused == other.paused &&
      userPaused == other.userPaused &&
      statusText == other.statusText &&
      stalled == other.stalled &&
      failed == other.failed &&
      waitingForNetwork == other.waitingForNetwork &&
      offline == other.offline &&
      isFinishing == other.isFinishing &&
      savingPhase == other.savingPhase &&
      failureReason == other.failureReason &&
      supportsPause == other.supportsPause &&
      transferState == other.transferState &&
      totalKnown == other.totalKnown;

  @override
  int get hashCode => Object.hash(
    progress,
    paused,
    userPaused,
    statusText,
    stalled,
    failed,
    waitingForNetwork,
    offline,
    isFinishing,
    savingPhase,
    failureReason,
    supportsPause,
    transferState,
    totalKnown,
  );
}

/// One entry of a multi-selection: a whole post ([itemIndex] null), or a
/// single media item while the "all" grid is in selection mode.
class _SelectionTarget {
  const _SelectionTarget(this.record, this.itemIndex);

  final HistoryRecord record;
  final int? itemIndex;

  Iterable<HistoryFile> get files => itemIndex == null
      ? record.files
      : record.files.where((f) => f.itemIndex == itemIndex);
}

class _PostGroup {
  _PostGroup(this.title, this.posts);
  final String title;
  final List<HistoryRecord> posts;
}

class _MediaGroup {
  _MediaGroup(this.title, this.media, {this.searchPostKey});
  final String title;
  final List<HistThumbRef> media;
  final String? searchPostKey;
}

class _CreatorGroup implements CreatorSortable {
  _CreatorGroup({required this.authorName, required this.platform});
  final String authorName;
  final String platform;
  int postCount = 0;

  /// Items, not files: a Live photo's still and clip are one item (v1.11
  /// build 59), so the 创作者 card reads 「N 帖 · N 项」.
  int itemCount = 0;

  /// Newest save among this creator's files (falls back to the post time), the
  /// 创作者 view's "最近保存" key.
  int latestSavedMs = 0;
  final List<HistThumbRef> thumbs = [];

  @override
  String get sortName => authorName;

  @override
  String get sortPlatform => platform;

  @override
  int get sortPostCount => postCount;

  @override
  int get sortLatestSavedMs => latestSavedMs;
}

class _StickyHeaderDelegate extends SliverPersistentHeaderDelegate {
  _StickyHeaderDelegate({required this.title, required this.background});

  final String title;
  final Color background;

  @override
  double get minExtent => 34;
  @override
  double get maxExtent => 34;

  @override
  Widget build(
    BuildContext context,
    double shrinkOffset,
    bool overlapsContent,
  ) {
    return Container(
      color: background,
      alignment: Alignment.centerLeft,
      padding: const EdgeInsets.only(left: 16, top: 6, bottom: 4),
      child: Text(
        title,
        style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
      ),
    );
  }

  @override
  bool shouldRebuild(covariant _StickyHeaderDelegate oldDelegate) =>
      oldDelegate.title != title || oldDelegate.background != background;
}

class VideoBackfillHintBanner extends StatelessWidget {
  const VideoBackfillHintBanner({
    super.key,
    required this.dismissed,
    required this.records,
    required this.onDismiss,
    required this.onBackfill,
  });

  final bool dismissed;
  final List<HistoryRecord> records;
  final VoidCallback onDismiss;
  final VoidCallback onBackfill;

  @override
  Widget build(BuildContext context) {
    if (dismissed) {
      return const SizedBox.shrink();
    }
    final hasVideoWithoutAssetId = records.any(
      (r) => r.savedFiles.any(
        (f) => !f.isImage && (f.assetId == null || f.assetId!.isEmpty),
      ),
    );
    if (!hasVideoWithoutAssetId) {
      return const SizedBox.shrink();
    }

    return Container(
      margin: const EdgeInsets.fromLTRB(16, 8, 16, 0),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
      decoration: BoxDecoration(
        color: Colors.blue.shade50,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: Colors.blue.shade200),
      ),
      child: Row(
        children: [
          Icon(
            Icons.video_library_outlined,
            color: Colors.blue.shade900,
            size: 20,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              '为已保存的图片和视频补写来源信息',
              style: TextStyle(color: Colors.blue.shade900, fontSize: 13),
            ),
          ),
          TextButton(
            style: TextButton.styleFrom(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
              minimumSize: Size.zero,
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            onPressed: onDismiss,
            child: Text(
              '不再提示',
              style: TextStyle(color: Colors.blue.shade700, fontSize: 12),
            ),
          ),
          const SizedBox(width: 8),
          TextButton(
            style: TextButton.styleFrom(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
              minimumSize: Size.zero,
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            onPressed: onBackfill,
            child: const Text(
              '去补写',
              style: TextStyle(fontWeight: FontWeight.bold, fontSize: 12),
            ),
          ),
        ],
      ),
    );
  }
}

/// A list position that is applied once the target list has been laid out
/// (v1.11 batch 3).
///
/// Restoring straight after a rebuild is what put the lists back at the top in
/// build 55: the content had no height yet, so the offset was clamped away.
class _PendingScroll {
  const _PendingScroll({
    required this.offset,
    this.anchorKey,
    this.anchorDelta = 0,
  });

  /// The pixel offset to return to.
  final double offset;

  /// The card the user was looking at, when the change was a data update or a
  /// layout switch: the list is then put back so that card stays in place.
  final String? anchorKey;

  /// That card's top relative to the viewport top when it was captured.
  final double anchorDelta;
}

/// Resolves the backup badge state for a post card/row in [HistoryPage].
///
/// When all visible files are `cloudOnly`, both `done` and `none` post states
/// are mapped to [DriveBackupState.cloudOnly] so freed posts on the same device
/// show "仅在云端" instead of "已备份". Partial `cloudOnly` posts keep their
/// existing [postDriveState] and display "含 N 项仅在云端" via [partialCloudOnlyItemCount].
@visibleForTesting
DriveBackupState resolveCardDriveState(
  HistoryRecord record,
  DriveBackupState postDriveState,
) {
  if (record.isDeleted) {
    return DriveBackupCoordinator.instance.statusForRecord(record);
  }
  final visible = record.visibleFiles;
  if (visible.isNotEmpty &&
      visible.every(isCloudOnlyHistoryFile) &&
      (postDriveState == DriveBackupState.done ||
          postDriveState == DriveBackupState.none ||
          postDriveState == DriveBackupState.skipped)) {
    return DriveBackupState.cloudOnly;
  }
  return postDriveState;
}

/// Returns the number of `cloudOnly` media items when [record] is partially
/// freed/cloudOnly (some visible files are `cloudOnly`, others are not).
/// Returns 0 when all or none of the visible files are `cloudOnly`.
@visibleForTesting
int partialCloudOnlyItemCount(HistoryRecord record) {
  if (record.isDeleted) return 0;
  final visible = record.visibleFiles;
  if (visible.isEmpty || visible.every(isCloudOnlyHistoryFile)) return 0;
  final cloud = visible.where(isCloudOnlyHistoryFile).toList();
  if (cloud.isEmpty) return 0;
  return savedMediaEntryCount(cloud);
}

/// Developer-only P3-1 helper (removed in P3-2): scans [locator] for freed
/// `cloudOnly` files (`freedAt != null`) in [record] and restores matched ones
/// to `found` with `mediaId` and cleared `freedAt`.
@visibleForTesting
Future<({HistoryRecord? record, int recoveredItems, int stillCloudItems})>
recoverFreedFilesFromLocator(
  HistoryDb db,
  GalleryLocatorService locator,
  HistoryRecord record,
) async {
  final nextFiles = <HistoryFile>[];
  final recoveredFiles = <HistoryFile>[];
  final stillCloudFiles = <HistoryFile>[];
  for (final f in record.files) {
    if (f.status == FileStatus.cloudOnly && f.freedAt != null) {
      final asset = await locator.locateAssetAsync(
        f,
        record.postId,
        platform: record.platform,
      );
      final isValidAsset =
          asset != null &&
          asset.id.isNotEmpty &&
          !asset.id.startsWith('fixed:') &&
          await locator.isPresent(asset.id);
      if (isValidAsset) {
        var relPath = f.relativePath;
        if (relPath == null || relPath.isEmpty) {
          relPath = await locator.getRelativePath(asset);
        }
        final restored = f.copyWith(
          status: FileStatus.found,
          mediaId: asset.id,
          relativePath: relPath,
          clearFreedAt: true,
        );
        nextFiles.add(restored);
        recoveredFiles.add(restored);
      } else {
        nextFiles.add(f);
        stillCloudFiles.add(f);
      }
    } else {
      nextFiles.add(f);
    }
  }
  HistoryRecord? updated;
  if (recoveredFiles.isNotEmpty && record.id != null) {
    updated = await db.recoverFreedFiles(record.id!, nextFiles);
  }
  return (
    record: updated,
    recoveredItems: savedMediaEntryCount(recoveredFiles),
    stillCloudItems: savedMediaEntryCount(stillCloudFiles),
  );
}
