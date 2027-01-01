// The list the upload and the download queue share (v1.20 build 218): sections,
// one card per post, one row per file. The pages turn their own tasks into
// [QueueGroupView]s and carry out the operations.

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/models.dart';
import '../models/history_selection_model.dart';
import '../services/download_manager.dart';
import '../services/history_db.dart';
import '../services/local_thumbnail_tiers.dart';
import '../services/post_jump.dart';
import '../services/queue_log.dart';
import '../theme/app_theme.dart';
import 'download_tags.dart';
import 'drive_backup_badge.dart';
import 'history_cards.dart' show HistoryThumb, formatSavedAt;
import 'shared.dart';

enum QueueSection {
  active('进行中'),
  waiting('等待中'),
  attention('需要处理'),
  done('已完成');

  const QueueSection(this.label);
  final String label;

  /// The section of a post, from the sections of its files.
  static QueueSection of(Iterable<QueueSection> files) {
    const order = [active, attention, waiting];
    for (final section in order) {
      if (files.contains(section)) return section;
    }
    return done;
  }
}

enum QueueOp {
  pause,
  resume,
  retry,
  rebackup,
  redownload,
  cancel,
  discard,
  remove,
}

/// An action without a [label] is an icon button.
typedef QueueAction = ({
  QueueOp op,
  String tooltip,
  IconData icon,
  String? label,
});

QueueAction queueAction(
  QueueOp op,
  String tooltip, {
  IconData? icon,
  String? label,
}) => (
  op: op,
  tooltip: tooltip,
  label: label,
  icon:
      icon ??
      switch (op) {
        QueueOp.pause => Icons.pause_rounded,
        QueueOp.resume => Icons.play_arrow_rounded,
        QueueOp.retry || QueueOp.redownload => Icons.refresh,
        QueueOp.rebackup => Icons.cloud_upload_outlined,
        QueueOp.cancel || QueueOp.discard => Icons.close,
        QueueOp.remove => Icons.delete_outline,
      },
);

@immutable
class QueueFileView {
  const QueueFileView({
    required this.id,
    required this.title,
    required this.status,
    required this.section,
    required this.icon,
    this.itemIndex,
    this.cover,
    this.warning = false,
    this.progress,
    this.time,
    this.fileName,
    this.tapOp,
    this.actions = const [],
  });

  final String id;
  final String title;
  final String status;
  final QueueSection section;
  final IconData icon;

  /// The 1-based position in the post, for the thumbnail.
  final int? itemIndex;
  final MediaItem? cover;
  final bool warning;
  final double? progress;

  /// Epoch ms shown as "5 分钟前".
  final int? time;

  /// Offered by a long press.
  final String? fileName;

  /// What a tap does instead of opening the post.
  final QueueOp? tapOp;
  final List<QueueAction> actions;

  bool sameAs(QueueFileView other) =>
      id == other.id &&
      title == other.title &&
      status == other.status &&
      section == other.section &&
      icon == other.icon &&
      itemIndex == other.itemIndex &&
      cover?.url == other.cover?.url &&
      warning == other.warning &&
      progress == other.progress &&
      time == other.time &&
      fileName == other.fileName &&
      tapOp == other.tapOp &&
      listEquals(actions, other.actions);
}

@immutable
class QueueGroupView {
  const QueueGroupView({
    required this.key,
    required this.platform,
    required this.postId,
    required this.title,
    required this.section,
    required this.status,
    required this.files,
    this.postUrl,
    this.record,
    this.cover,
    this.warning = false,
    this.progress,
    this.busy = false,
    this.detail,
    this.noticeBatch,
    this.notice,
    this.actions = const [],
    this.expandedAction,
  });

  final String key;
  final String platform;

  /// Empty for a task of an old version that did not keep its post.
  final String postId;
  final String title;
  final QueueSection section;
  final String status;
  final List<QueueFileView> files;
  final String? postUrl;
  final HistoryRecord? record;
  final MediaItem? cover;
  final bool warning;
  final double? progress;

  /// Running with nothing to measure yet.
  final bool busy;
  final String? detail;

  /// The batch whose tags were not (all) added.
  final DownloadBatch? noticeBatch;

  /// Changes with what is shown about [noticeBatch], which changes in place.
  final String? notice;
  final List<QueueAction> actions;

  /// Offered above the files once they are shown.
  final QueueAction? expandedAction;

  /// Changes when the record can show other thumbnails.
  (int?, int) get _recordMark => (record?.id, record?.savedFiles.length ?? 0);

  bool sameHeaderAs(QueueGroupView other) =>
      key == other.key &&
      platform == other.platform &&
      postId == other.postId &&
      title == other.title &&
      section == other.section &&
      status == other.status &&
      postUrl == other.postUrl &&
      _recordMark == other._recordMark &&
      cover?.url == other.cover?.url &&
      warning == other.warning &&
      progress == other.progress &&
      busy == other.busy &&
      detail == other.detail &&
      identical(noticeBatch, other.noticeBatch) &&
      notice == other.notice &&
      expandedAction == other.expandedAction &&
      listEquals(actions, other.actions);
}

/// The title of a post in a queue.
String queuePostTitle(Iterable<String?> candidates) =>
    candidates
        .map((value) => value?.trim() ?? '')
        .where((value) => value.isNotEmpty)
        .firstOrNull ??
    '无标题';

/// "上传中 62% · 3/5 项 · 1 项失败". A post without media files has no count.
String queueStatusLine(
  String label, {
  required int done,
  required int total,
  int failed = 0,
}) => [
  label,
  if (total > 0) '$done/$total 项',
  if (failed > 0) '$failed 项失败',
].join(' · ');

enum _RowKind { section, group, file }

/// One line of the list. Two equal rows look the same, apart from what their
/// notifier says.
typedef _Row = ({
  _RowKind kind,
  String id,
  String group,
  QueueSection section,
  int count,
  bool open,
  bool last,
});

/// Holds what the list shows. Progress only reaches the rows it belongs to;
/// listeners of the controller itself hear about added, removed or moved rows.
class TransferQueueController extends ChangeNotifier {
  /// Kept for rows that are gone, since one may come back before the next
  /// frame and its widget still listens to the old notifier.
  final Map<String, _QuietNotifier<QueueGroupView>> _groups = {};
  final Map<String, _QuietNotifier<QueueFileView>> _files = {};
  List<String> _order = const [];
  List<_Row> _rows = const [];
  final Set<String> _expanded = {};
  bool _doneOpen = false;

  bool get isEmpty => _order.isEmpty;

  Iterable<QueueGroupView> get groups =>
      _order.map((key) => _groups[key]!.value);

  QueueGroupView? group(String key) => _groups[key]?.value;

  static String _fileKey(String group, String file) => '$group|$file';

  /// Shows [groups], in this order within each section.
  void update(List<QueueGroupView> groups) {
    _order = [for (final group in groups) group.key];
    _expanded.retainAll(_order.toSet());
    groups.forEach(_apply);
    _layout();
  }

  /// Shows a change to one post that is already in the list.
  void updateGroup(QueueGroupView group) {
    final old = _groups[group.key]?.value;
    if (old == null) return;
    _apply(group);
    if (old.section != group.section ||
        old.files.length != group.files.length) {
      _layout();
    }
  }

  void _apply(QueueGroupView group) {
    final notifier = _groups[group.key];
    // The rows of the files show thumbnails of the record.
    final newRecord = notifier?.value._recordMark != group._recordMark;
    if (notifier == null) {
      _groups[group.key] = _QuietNotifier(group);
    } else {
      // The files may have changed while the header looks the same.
      notifier.set(group, notify: !notifier.value.sameHeaderAs(group));
    }
    for (final file in group.files) {
      final key = _fileKey(group.key, file.id);
      final known = _files[key];
      if (known == null) {
        _files[key] = _QuietNotifier(file);
      } else {
        known.set(file, notify: newRecord || !known.value.sameAs(file));
      }
    }
  }

  void toggle(String key) {
    _expanded.contains(key) ? _expanded.remove(key) : _expanded.add(key);
    _layout();
  }

  void toggleDone() {
    _doneOpen = !_doneOpen;
    _layout();
  }

  void _layout() {
    final rows = <_Row>[];
    for (final section in QueueSection.values) {
      final members = [
        for (final group in groups)
          if (group.section == section) group,
      ];
      if (members.isEmpty) continue;
      final shown = section != QueueSection.done || _doneOpen;
      rows.add((
        kind: _RowKind.section,
        id: section.name,
        group: '',
        section: section,
        count: members.length,
        open: shown,
        last: false,
      ));
      if (!shown) continue;
      for (final group in members) {
        final open = _expanded.contains(group.key);
        rows.add((
          kind: _RowKind.group,
          id: group.key,
          group: group.key,
          section: section,
          count: 0,
          open: open,
          last: !open || group.files.isEmpty,
        ));
        if (!open) continue;
        for (final (index, file) in group.files.indexed) {
          rows.add((
            kind: _RowKind.file,
            id: _fileKey(group.key, file.id),
            group: group.key,
            section: section,
            count: 0,
            open: false,
            last: index == group.files.length - 1,
          ));
        }
      }
    }
    if (listEquals(rows, _rows)) return;
    _rows = rows;
    notifyListeners();
  }
}

class _QuietNotifier<T> extends ValueNotifier<T> {
  _QuietNotifier(super.value);

  bool _notify = true;

  void set(T next, {required bool notify}) {
    _notify = notify;
    value = next;
    _notify = true;
  }

  @override
  void notifyListeners() {
    if (_notify) super.notifyListeners();
  }
}

class TransferQueueView extends StatefulWidget {
  const TransferQueueView({
    super.key,
    required this.queue,
    required this.controller,
    required this.emptyText,
    required this.onAction,
  });

  final QueueLog queue;
  final TransferQueueController controller;
  final String emptyText;

  /// [fileId] is null for an operation on the whole post.
  final void Function(QueueOp op, String groupKey, String? fileId) onAction;

  /// Hears the id of every group and file row that is built.
  @visibleForTesting
  static void Function(String id)? onRowBuilt;

  @override
  State<TransferQueueView> createState() => _TransferQueueViewState();
}

class _TransferQueueViewState extends State<TransferQueueView> {
  /// A row that did not change keeps its widget, so moving other rows does not
  /// build it again.
  Map<_Row, Widget> _built = {};

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.controller,
    builder: (context, _) {
      final rows = widget.controller._rows;
      if (rows.isEmpty) {
        return Center(
          child: Text(
            widget.emptyText,
            style: const TextStyle(color: AppTokens.textSecondary),
          ),
        );
      }
      final kept = rows.toSet();
      _built = {
        for (final entry in _built.entries)
          if (kept.contains(entry.key)) entry.key: entry.value,
      };
      final positions = {
        for (final (index, row) in rows.indexed) _keyOf(row).value: index,
      };
      return ListView.builder(
        padding: const EdgeInsets.fromLTRB(12, 0, 12, 24),
        itemCount: rows.length,
        findChildIndexCallback: (key) =>
            key is ValueKey<String> ? positions[key.value] : null,
        itemBuilder: (context, index) =>
            _built[rows[index]] ??= _row(rows[index]),
      );
    },
  );

  ValueKey<String> _keyOf(_Row row) => ValueKey('${row.kind.name}:${row.id}');

  Widget _row(_Row row) {
    final controller = widget.controller;
    return switch (row.kind) {
      _RowKind.section => _SectionHeader(
        key: _keyOf(row),
        section: row.section,
        count: row.count,
        open: row.open,
        onTap: row.section == QueueSection.done ? controller.toggleDone : null,
      ),
      _RowKind.group => ValueListenableBuilder(
        key: _keyOf(row),
        valueListenable: controller._groups[row.group]!,
        builder: (context, group, _) {
          TransferQueueView.onRowBuilt?.call(row.id);
          return _GroupCard(
            queue: widget.queue,
            group: group,
            open: row.open,
            last: row.last,
            onToggle: () => controller.toggle(row.group),
            onAction: (op) => widget.onAction(op, row.group, null),
          );
        },
      ),
      _RowKind.file => ValueListenableBuilder(
        key: _keyOf(row),
        valueListenable: controller._files[row.id]!,
        builder: (context, file, _) {
          TransferQueueView.onRowBuilt?.call(row.id);
          return _FileRow(
            queue: widget.queue,
            group: controller._groups[row.group]?.value,
            file: file,
            last: row.last,
            onAction: (op) => widget.onAction(op, row.group, file.id),
          );
        },
      ),
    };
  }
}

class _SectionHeader extends StatelessWidget {
  const _SectionHeader({
    super.key,
    required this.section,
    required this.count,
    required this.open,
    this.onTap,
  });

  final QueueSection section;
  final int count;
  final bool open;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) => InkWell(
    onTap: onTap,
    child: Padding(
      padding: const EdgeInsets.fromLTRB(4, 14, 4, 8),
      child: Row(
        children: [
          Expanded(
            child: Text(
              '${section.label} ($count)',
              style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
            ),
          ),
          if (onTap != null)
            Icon(open ? Icons.expand_less : Icons.expand_more, size: 20),
        ],
      ),
    ),
  );
}

Color _statusColor(
  BuildContext context,
  QueueSection section, {
  required bool warning,
}) {
  if (warning) return DriveBackupBadge.kFailedOrange;
  return switch (section) {
    QueueSection.active => AppTokens.selectionActionColor(
      context,
      HistorySelectionActionKind.backup,
    ),
    QueueSection.waiting => Theme.of(context).colorScheme.onSurfaceVariant,
    QueueSection.attention => Theme.of(context).colorScheme.error,
    QueueSection.done => AppTokens.selectionActionColor(
      context,
      HistorySelectionActionKind.download,
    ),
  };
}

/// The rounded card of a post is cut into one piece per row, so that a post
/// with many files is still built row by row.
class _CardPiece extends StatelessWidget {
  const _CardPiece({
    required this.first,
    required this.last,
    required this.onTap,
    required this.onLongPress,
    required this.child,
  });

  final bool first;
  final bool last;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    const radius = Radius.circular(16);
    return Padding(
      padding: EdgeInsets.only(bottom: last ? 10 : 0),
      child: Material(
        color: Theme.of(context).cardTheme.color ?? Theme.of(context).cardColor,
        clipBehavior: Clip.antiAlias,
        borderRadius: BorderRadius.vertical(
          top: first ? radius : Radius.zero,
          bottom: last ? radius : Radius.zero,
        ),
        child: InkWell(onTap: onTap, onLongPress: onLongPress, child: child),
      ),
    );
  }
}

class _GroupCard extends StatelessWidget {
  const _GroupCard({
    required this.queue,
    required this.group,
    required this.open,
    required this.last,
    required this.onToggle,
    required this.onAction,
  });

  final QueueLog queue;
  final QueueGroupView group;
  final bool open;
  final bool last;
  final VoidCallback onToggle;
  final void Function(QueueOp op) onAction;

  @override
  Widget build(BuildContext context) {
    final secondary = Theme.of(context).colorScheme.onSurfaceVariant;
    final small = TextStyle(fontSize: 12, color: secondary);
    final hasPost = group.postId.isNotEmpty;
    final texts = [
      ...group.actions.where((action) => action.label != null),
      if (open) ?group.expandedAction,
    ];
    return _CardPiece(
      first: true,
      last: last,
      onTap: hasPost
          ? () => PostJump.to(group.platform, group.postId, queue: queue)
          : null,
      onLongPress: hasPost ? () => _showCopyMenu(context, queue, group) : null,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 10, 4, 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                _Thumb(
                  size: 48,
                  record: group.record,
                  cover: group.cover,
                  platform: group.platform,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    spacing: 3,
                    children: [
                      Text(
                        group.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontWeight: FontWeight.w600),
                      ),
                      Wrap(
                        spacing: 6,
                        runSpacing: 2,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          if (group.platform.isNotEmpty)
                            PlatformTag(
                              platform: group.platform,
                              savedDisplayName:
                                  group.record?.platformDisplayName,
                            ),
                          if (hasPost)
                            Text(
                              group.postId.length > 8
                                  ? group.postId.substring(0, 8)
                                  : group.postId,
                              style: small,
                            ),
                        ],
                      ),
                      Text(
                        group.status,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12,
                          color: _statusColor(
                            context,
                            group.section,
                            warning: group.warning,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                for (final action in group.actions)
                  if (action.label == null) _ActionIcon(action, onAction),
                _SquareButton(
                  tooltip: open ? '收起' : '展开',
                  icon: open ? Icons.expand_less : Icons.expand_more,
                  onPressed: onToggle,
                ),
              ],
            ),
            if (group.section != QueueSection.done &&
                (group.busy || group.progress != null))
              Padding(
                padding: const EdgeInsets.only(top: 8, right: 8),
                child: LinearProgressIndicator(
                  value: group.busy ? null : group.progress,
                  minHeight: 3,
                  semanticsLabel: '整体进度',
                ),
              ),
            if (group.detail case final detail?)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Text(detail, style: small),
              ),
            if (group.noticeBatch case final batch?) DownloadTagNotice(batch),
            if (texts.isNotEmpty)
              Wrap(
                alignment: WrapAlignment.end,
                children: [
                  for (final action in texts)
                    TextButton(
                      onPressed: () => onAction(action.op),
                      child: Text(action.label!),
                    ),
                ],
              ),
          ],
        ),
      ),
    );
  }
}

class _FileRow extends StatelessWidget {
  const _FileRow({
    required this.queue,
    required this.group,
    required this.file,
    required this.last,
    required this.onAction,
  });

  final QueueLog queue;
  final QueueGroupView? group;
  final QueueFileView file;
  final bool last;
  final void Function(QueueOp op) onAction;

  @override
  Widget build(BuildContext context) {
    final group = this.group;
    final hasPost = group != null && group.postId.isNotEmpty;
    final tapOp = file.tapOp;
    return _CardPiece(
      first: false,
      last: last,
      onTap: tapOp != null
          ? () => onAction(tapOp)
          : hasPost
          ? () => PostJump.to(group.platform, group.postId, queue: queue)
          : null,
      onLongPress: hasPost || file.fileName != null
          ? () => _showCopyMenu(context, queue, group, fileName: file.fileName)
          : null,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Divider(height: 1),
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 6, 4, 6),
            child: Row(
              children: [
                _Thumb(
                  size: 36,
                  record: file.itemIndex == null ? null : group?.record,
                  itemIndex: file.itemIndex,
                  cover: file.cover,
                  platform: group?.platform ?? '',
                  icon: file.icon,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        file.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 13),
                      ),
                      Text(
                        file.status,
                        style: TextStyle(
                          fontSize: 12,
                          color: _statusColor(
                            context,
                            file.section,
                            warning: file.warning,
                          ),
                        ),
                      ),
                      if (file.progress case final progress?)
                        Padding(
                          padding: const EdgeInsets.only(top: 4),
                          child: LinearProgressIndicator(
                            value: progress,
                            minHeight: 3,
                          ),
                        ),
                    ],
                  ),
                ),
                if (_timeLabel(file.time) case final time?)
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 6),
                    child: Text(
                      time,
                      style: TextStyle(
                        fontSize: 11,
                        color: Theme.of(context).colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                for (final action in file.actions)
                  _ActionIcon(action, onAction),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

String? _timeLabel(int? time) {
  if (time == null || time <= 0) return null;
  final date = DateTime.fromMillisecondsSinceEpoch(time);
  final minutes = DateTime.now().difference(date).inMinutes;
  if (minutes <= 0) return '刚刚';
  if (minutes < 60) return '$minutes 分钟前';
  return formatSavedAt(date);
}

class _ActionIcon extends StatelessWidget {
  const _ActionIcon(this.action, this.onAction);

  final QueueAction action;
  final void Function(QueueOp op) onAction;

  @override
  Widget build(BuildContext context) => _SquareButton(
    tooltip: action.tooltip,
    icon: action.icon,
    onPressed: () => onAction(action.op),
  );
}

class _SquareButton extends StatelessWidget {
  const _SquareButton({
    required this.tooltip,
    required this.icon,
    required this.onPressed,
  });

  final String tooltip;
  final IconData icon;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) => IconButton(
    tooltip: tooltip,
    icon: Icon(icon, size: 20),
    padding: EdgeInsets.zero,
    constraints: const BoxConstraints.tightFor(width: 40, height: 40),
    style: IconButton.styleFrom(
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
    ),
    onPressed: onPressed,
  );
}

/// The saved file or cover, then the cover of the post on its site.
class _Thumb extends StatelessWidget {
  const _Thumb({
    required this.size,
    required this.record,
    required this.cover,
    required this.platform,
    this.itemIndex,
    this.icon = Icons.image_outlined,
  });

  final double size;
  final HistoryRecord? record;
  final MediaItem? cover;
  final String platform;
  final int? itemIndex;
  final IconData icon;

  @override
  Widget build(BuildContext context) {
    final cover = this.cover;
    // Until the file is saved only the site has a picture of it.
    final saved =
        this.record?.visibleFiles.any(
          (file) => itemIndex == null || file.itemIndex == itemIndex,
        ) ??
        false;
    final record = saved || cover == null ? this.record : null;
    return ClipRRect(
      borderRadius: BorderRadius.circular(10),
      child: SizedBox.square(
        dimension: size,
        child: record != null
            ? HistoryThumb(
                record: record,
                itemIndex: itemIndex,
                width: size,
                height: size,
                brokenIconSize: 18,
                thumbnailSize: LocalThumbnailTiers.small,
              )
            : cover != null
            ? CoverImage(
                item: cover,
                platform: platform,
                cacheWidth: (size * 3).round(),
                width: size,
                height: size,
              )
            : ColoredBox(
                color: SecondaryBg.beige(context),
                child: Icon(icon, size: 20),
              ),
      ),
    );
  }
}

Future<void> _showCopyMenu(
  BuildContext context,
  QueueLog queue,
  QueueGroupView? group, {
  String? fileName,
}) async {
  final messenger = ScaffoldMessenger.of(context);
  final link = group?.postUrl?.trim() ?? '';
  final chosen = await showModalBottomSheet<bool>(
    context: context,
    showDragHandle: true,
    builder: (sheet) {
      Widget entry(
        String action,
        IconData icon,
        String label,
        String value,
        String copied,
      ) => ListTile(
        leading: Icon(icon),
        title: Text(label),
        subtitle: Text(value, maxLines: 2, overflow: TextOverflow.ellipsis),
        onTap: () async {
          Navigator.pop(sheet, true);
          try {
            await Clipboard.setData(ClipboardData(text: value));
          } catch (_) {
            queue.write(action, 'failed');
            rethrow;
          }
          queue.write(action, 'ok');
          messenger.showSnackBar(SnackBar(content: Text(copied)));
        },
      );
      return SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (fileName != null && fileName.isNotEmpty)
              entry(
                'copy_name',
                Icons.insert_drive_file_outlined,
                '复制文件名',
                fileName,
                '文件名已复制',
              ),
            if (group != null && group.postId.isNotEmpty)
              entry('copy_id', Icons.tag, '复制帖子 ID', group.postId, '帖子 ID 已复制'),
            if (link.isNotEmpty)
              entry('copy_link', Icons.link, '复制原帖链接', link, '链接已复制'),
          ],
        ),
      );
    },
  );
  if (chosen != true) queue.write('copy', 'cancelled');
}

/// The posts of a queue by their key. The loaded history answers at once;
/// deleted or older posts are read from the database.
class QueuePostRecords {
  final Map<String, HistoryRecord?> _read = {};

  HistoryRecord? operator [](({String platform, String postId}) post) =>
      HistoryDb.knownPost(post.platform, post.postId) ??
      _read[_key(post.platform, post.postId)];

  static String _key(String platform, String postId) =>
      HistoryDb.queueKey(platform, postId);

  /// Reads the posts that are not known yet. True when some were found.
  Future<bool> load(Iterable<({String platform, String postId})> posts) async {
    final db = HistoryDb.ready;
    if (db == null) return false;
    final missing = {
      for (final post in posts)
        if (post.postId.isNotEmpty &&
            HistoryDb.knownPost(post.platform, post.postId) == null &&
            !_read.containsKey(_key(post.platform, post.postId)))
          _key(post.platform, post.postId): post.postId,
    };
    if (missing.isEmpty) return false;
    final found = await db.postsByIds(missing.values);
    for (final key in missing.keys) {
      _read[key] = found[key];
    }
    return missing.keys.any((key) => found[key] != null);
  }
}
