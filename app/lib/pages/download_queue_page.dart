// Download queue (history top entry): every batch the two engines know about,
// with per-file state, cancel / retry / delete. Batches of the other engine
// are read from the shared snapshots and force-adopted when acted upon.

import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../core/models.dart';
import '../services/download_manager.dart';
import '../services/download_status_display.dart';
import '../services/drive_backup_state.dart';
import '../services/history_io.dart' show RefreshCoalescer;
import '../services/network_status.dart';
import '../services/parse_service.dart';
import '../services/settings.dart';
import '../services/transfer_client.dart';
import '../services/unfinished_downloads.dart';
import '../services/queue_log.dart';
import '../widgets/transfer_queue.dart';

/// Media items of a batch, decoded from its stored `itemsJson`; used to show
/// a real preview next to each file instead of only its file name.
List<MediaItem> batchItems(DownloadBatch batch) {
  final raw = batch.itemsJson;
  if (raw == null || raw.isEmpty) return const [];
  try {
    final decoded = jsonDecode(raw);
    if (decoded is! List) return const [];
    final items = [
      for (final e in decoded)
        if (e is Map) MediaItem.fromJson(e.cast<String, dynamic>()),
    ];
    for (var index = 0; index < items.length; index++) {
      items[index].cachePostId = batch.postId;
      items[index].cacheItemIndex = index;
    }
    return items;
  } catch (_) {
    return const [];
  }
}

/// One record of one file: a job of a batch, a cloud restore, or a checkpoint
/// without a batch.
class _Entry {
  _Entry.job(DownloadBatch this.batch, DownloadJob this.job) : task = null;
  _Entry.task(TransferJobSnapshot this.task) : batch = null, job = null;

  final DownloadBatch? batch;
  final DownloadJob? job;
  final TransferJobSnapshot? task;

  bool get isRestore => task?.driveAssetId != null;
  bool get isDetached => task != null && !isRestore;
  int get itemIndex => job?.itemIndex ?? task?.itemIndex ?? 0;
  bool get isImage => job?.isImage ?? task?.category != 'video';

  bool get done => job?.state == JobState.done || task?.state == 'done';
  bool get canceled => job?.state == JobState.canceled;
  bool get failed =>
      job?.state == JobState.failed ||
      isRestore && (task!.state == 'failed' || task!.state == 'interrupted');
  bool get unfinished => !done && !canceled && !failed;

  int get time => batch?.updatedAt ?? task!.updatedAt;

  String get recordId =>
      job != null ? '${batch!.batchId}/${job!.key}' : task!.jobId;

  /// The same for every record of the file.
  String get fileId =>
      itemIndex > 0 ? '$itemIndex${isImage ? 'i' : 'v'}' : recordId;

  /// What the count of a post is based on: a Live photo is one item.
  String get item => itemIndex > 0 ? '$itemIndex' : recordId;

  double get ratio {
    if (done) return 1;
    final task = this.task;
    if (task != null) {
      return task.totalBytes > 0
          ? (task.bytesRead / task.totalBytes).clamp(0.0, 1.0)
          : 0;
    }
    return job!.progress.clamp(0.0, 1.0);
  }

  bool get sizeKnown =>
      done ||
      (task?.totalBytes ?? 0) > 0 ||
      (job?.expectedBytes ?? 0) > 0 ||
      (job?.fileBytes ?? 0) > 0;

  /// Whether this record says more about the file than [other]: what still
  /// runs, then the later one of a success and a failure, then a cancellation.
  bool outranks(_Entry other) {
    int rank(_Entry e) => e.unfinished
        ? 0
        : e.canceled
        ? 2
        : 1;
    final byRank = rank(this).compareTo(rank(other));
    if (byRank != 0) return byRank < 0;
    if (done != other.done && time == other.time) return done;
    return time > other.time;
  }
}

/// Everything the queue knows about one post.
class _Post {
  _Post(this.key, this.platform, this.postId);

  final String key;
  final String platform;
  final String postId;
  final List<DownloadBatch> batches = [];
  final List<TransferJobSnapshot> restores = [];
  final List<TransferJobSnapshot> detached = [];

  /// One record per file, in the order of the post.
  late final List<_Entry> files = _visibleFiles();

  Iterable<DownloadBatch> get openBatches =>
      batches.where((batch) => !batch.isTerminal);
  Iterable<TransferJobSnapshot> get openRestores =>
      restores.where((job) => _Entry.task(job).unfinished);

  bool get unfinished =>
      openBatches.isNotEmpty || openRestores.isNotEmpty || detached.isNotEmpty;

  /// Stable while the post downloads, so that groups do not change places.
  int get startedAt => [
    for (final batch in batches) batch.startedAt ~/ 1000,
    for (final task in [...restores, ...detached]) task.createdAt,
  ].fold(0, max);

  List<_Entry> _visibleFiles() {
    final byFile = <String, _Entry>{};
    for (final entry in [
      for (final batch in batches)
        for (final job in batch.jobs) _Entry.job(batch, job),
      for (final task in [...restores, ...detached]) _Entry.task(task),
    ]) {
      final known = byFile[entry.fileId];
      if (known == null || entry.outranks(known)) byFile[entry.fileId] = entry;
    }
    return byFile.values.toList()..sort((a, b) {
      final byItem = a.itemIndex.compareTo(b.itemIndex);
      if (byItem != 0) return byItem;
      return a.isImage == b.isImage ? 0 : (a.isImage ? -1 : 1);
    });
  }
}

/// Pausing keeps what is downloaded; a file being saved cannot stop any more.
bool _canPause(DownloadBatch batch, int now) =>
    !batch.isTerminal &&
    batch.supportsPause &&
    !batch.isStalledAt(now) &&
    batch.jobs.any(
      (job) =>
          !job.isFinishing &&
          (job.state == JobState.queued || job.state == JobState.active),
    );

bool _canResume(DownloadBatch batch, int now) =>
    !batch.isTerminal &&
    (batch.supportsPause ||
        resolveDownloadStatus(batch: batch).isStorageFull) &&
    (batch.isStalledAt(now) ||
        batch.jobs.any((job) => job.state == JobState.paused));

/// The section and the text of a file, see docs/tasks/build218-plan.md.
({QueueSection section, String label, DownloadStatusKind? kind})
downloadFileStatus(DownloadJob job, {bool stalled = false}) {
  switch (job.state) {
    case JobState.done:
      return (section: QueueSection.done, label: '已保存', kind: null);
    case JobState.canceled:
      return (section: QueueSection.done, label: '已取消', kind: null);
    default:
  }
  final status = resolveDownloadStatus(job: job);
  if (job.state == JobState.failed) {
    return (
      section: QueueSection.attention,
      label: status.label,
      kind: status.kind,
    );
  }
  final running =
      status.kind == DownloadStatusKind.downloading ||
      status.kind == DownloadStatusKind.queued;
  // The transfer service reports its own states; older jobs do not.
  if (running && job.transferState == null) {
    if (!NetworkStatus.instance.online) {
      return (
        section: QueueSection.waiting,
        label: '等待网络…联网后自动继续',
        kind: DownloadStatusKind.waitingNetwork,
      );
    }
    if (stalled) {
      return (
        section: QueueSection.attention,
        label: '已停滞',
        kind: DownloadStatusKind.stalled,
      );
    }
  }
  final section = switch (status.kind) {
    DownloadStatusKind.downloading ||
    DownloadStatusKind.finishing ||
    DownloadStatusKind.done => QueueSection.active,
    DownloadStatusKind.queued ||
    DownloadStatusKind.waitingNetwork ||
    DownloadStatusKind.userPaused => QueueSection.waiting,
    // These two go on by themselves.
    DownloadStatusKind.interrupted
        when status.label.startsWith('自动重试') || status.label.contains('等待网络') =>
      QueueSection.waiting,
    DownloadStatusKind.interrupted ||
    DownloadStatusKind.storageFull ||
    DownloadStatusKind.stalled ||
    DownloadStatusKind.failed => QueueSection.attention,
  };
  return (section: section, label: status.label, kind: status.kind);
}

/// The section of a restore or of a checkpoint without a batch.
QueueSection downloadTaskSection(TransferJobSnapshot task) =>
    switch (task.state) {
      'done' || 'canceled' => QueueSection.done,
      'failed' || 'interrupted' || 'storage_full' => QueueSection.attention,
      'queued' || 'waiting_network' || 'paused' => QueueSection.waiting,
      _ => QueueSection.active,
    };

class DownloadQueuePage extends StatefulWidget {
  const DownloadQueuePage({super.key});

  @override
  State<DownloadQueuePage> createState() => _DownloadQueuePageState();
}

class _DownloadQueuePageState extends State<DownloadQueuePage> {
  final _queue = TransferQueueController();
  final _records = QueuePostRecords();
  final _transfer = TransferClient();
  final _manager = DownloadManager.instance;

  List<DownloadBatch> _batches = const [];
  List<TransferJobSnapshot> _restores = const [];
  UnfinishedDownloads _downloads = UnfinishedDownloads.empty;

  /// The posts in view, by key.
  Map<String, _Post> _posts = const {};

  /// The media items of a batch with the text they were decoded from.
  final Map<String, ({String? raw, List<MediaItem> items})> _items = {};

  static const _hiddenKey = 'downloadQueueHidden136';
  Set<String> _hidden = {};
  bool _loading = true;
  bool _busy = false;
  int _revision = 0;
  int _shown = 0;
  Timer? _poll;
  late final _refreshes = RefreshCoalescer(
    () => unawaited(_refresh()),
    quiet: const Duration(milliseconds: 500),
    maxWait: const Duration(milliseconds: 500),
  );

  @override
  void initState() {
    super.initState();
    _manager.addListener(_refreshes.request);
    _poll = Timer.periodic(
      const Duration(seconds: 2),
      (_) => _refreshes.request(),
    );
    _refreshes.request();
  }

  @override
  void dispose() {
    _manager.removeListener(_refreshes.request);
    _poll?.cancel();
    _refreshes.dispose();
    _queue.dispose();
    super.dispose();
  }

  Future<void> _refresh() async {
    if (!mounted) return;
    final revision = ++_revision;
    // Only an answer that a later refresh overtook is dropped. Dropping every
    // refresh that was followed by another would show nothing on a busy phone.
    bool outdated() => !mounted || revision < _shown;
    final list = await _manager.liveBatches(reuseFinished: true);
    final prefs = await SharedPreferences.getInstance();
    if (outdated()) return;
    _hidden = (prefs.getStringList(_hiddenKey) ?? const []).toSet();
    final batches = [
      for (final batch in list)
        if (!batch.cancelledByDeletion &&
            (!batch.isTerminal || !_hidden.contains(_batchKey(batch))))
          batch,
    ];
    if (_loading) {
      _batches = batches;
      _show();
      setState(() => _loading = false);
    }
    final snapshots = await _transfer.queueSnapshot().catchError(
      (Object _) => <TransferJobSnapshot>[
        ..._restores,
        ...{..._downloads.detached, ..._downloads.paused},
      ],
    );
    if (outdated()) return;
    _shown = revision;
    _batches = batches;
    _downloads = UnfinishedDownloads.match(batches, snapshots);
    _manager.unfinishedDownloads.value = _downloads;
    _restores = [
      for (final job in snapshots)
        if (job.driveAssetId != null &&
            job.state != 'canceled' &&
            (_Entry.task(job).unfinished ||
                !_hidden.contains(_restoreKey(job))))
          job,
    ];
    _show();
    final found = await _records.load([
      for (final post in _posts.values)
        (platform: post.platform, postId: post.postId),
    ]);
    if (found && mounted) _show();
  }

  void _show() {
    final posts = <String, _Post>{};
    _Post postOf(String platform, String postId, String fallback) {
      final key = postId.isEmpty
          ? fallback
          : DriveBackupCoordinator.postKey(platform, postId);
      return posts[key] ??= _Post(key, platform, postId);
    }

    for (final batch in _batches) {
      postOf(
        batch.platform,
        batch.postId,
        'batch:${batch.batchId}',
      ).batches.add(batch);
    }
    for (final (tasks, isRestore) in [
      (_restores, true),
      (_downloads.detached, false),
    ]) {
      for (final task in tasks) {
        final post = postOf(
          task.platform ?? '',
          task.postId ?? '',
          'task:${task.jobId}',
        );
        (isRestore ? post.restores : post.detached).add(task);
      }
    }
    final ids = {for (final batch in _batches) batch.batchId};
    _items.removeWhere((id, _) => !ids.contains(id));
    // Newest first; the key decides between posts of the same time.
    final order = posts.values.toList()
      ..sort((a, b) {
        final byTime = b.startedAt.compareTo(a.startedAt);
        return byTime != 0 ? byTime : a.key.compareTo(b.key);
      });
    _posts = posts;
    _queue.update([for (final post in order) _view(post)]);
  }

  List<MediaItem> _itemsOf(DownloadBatch batch) {
    final known = _items[batch.batchId];
    if (known != null && known.raw == batch.itemsJson) return known.items;
    final items = batchItems(batch);
    _items[batch.batchId] = (raw: batch.itemsJson, items: items);
    return items;
  }

  // ------------------------------------------------------------ what is shown

  QueueGroupView _view(_Post post) {
    final now = DateTime.now().millisecondsSinceEpoch;
    final record = _records[(platform: post.platform, postId: post.postId)];
    final covers = [for (final batch in post.batches) ..._itemsOf(batch)];
    final shown = [
      for (final entry in post.files) (entry, _fileView(entry, covers, now)),
    ];
    final counted = [
      for (final entry in post.files)
        if (!entry.canceled) entry,
    ];
    final items = {for (final entry in counted) entry.item};
    final open = {
      for (final entry in post.files)
        if (!entry.done) entry.item,
    };
    final failed = {
      for (final entry in counted)
        if (entry.failed || entry.task?.state == 'failed') entry.item,
    };
    final section = QueueSection.of(shown.map((file) => file.$2.section));
    final progress = counted.isEmpty
        ? 0.0
        : counted.fold(0.0, (sum, entry) => sum + entry.ratio) / counted.length;
    final parked = {for (final task in _downloads.paused) task.jobId: task};
    final checkpoints = <TransferJobSnapshot>{
      ...post.detached,
      for (final batch in post.batches)
        for (final job in batch.jobs) ?parked[job.transferJobId],
    }.toList();
    final onlyDetached =
        post.detached.isNotEmpty &&
        post.batches.isEmpty &&
        post.restores.isEmpty;
    final noticeBatch = post.batches
        .where((batch) => batch.tagNotice != null)
        .firstOrNull;
    return QueueGroupView(
      key: post.key,
      platform: post.platform,
      postId: post.postId,
      title: queuePostTitle([
        for (final batch in post.batches) batch.title,
        record?.title,
        for (final task in post.detached) task.postTitle,
        for (final task in post.restores) task.postTitle,
        record?.authorName,
        for (final batch in post.batches) batch.authorName,
        if (onlyDetached) '未完成的下载',
      ]),
      record: record,
      cover: covers.firstOrNull,
      postUrl: [
        record?.postUrl,
        for (final batch in post.batches) batch.postUrl,
        for (final task in [...post.restores, ...post.detached]) task.postUrl,
      ].where((url) => url?.trim().isNotEmpty == true).firstOrNull,
      section: section,
      status: queueStatusLine(
        _groupLabel(section, shown, progress),
        done: items.difference(open).length,
        total: items.length,
        failed: failed.length,
      ),
      progress: progress,
      busy: section == QueueSection.active && progress == 0,
      detail: switch (checkpoints.length) {
        0 => null,
        1 => checkpoints.single.description(now),
        final count =>
          '$count 个文件未下载完 · 已下载 ${downloadSize(checkpoints.fold(0, (sum, task) => sum + task.bytesRead))}',
      },
      noticeBatch: noticeBatch,
      notice: noticeBatch == null
          ? null
          : '${noticeBatch.tagNotice}|${noticeBatch.tagWriteFailed}|${noticeBatch.isTerminal}',
      files: [for (final (_, view) in shown) view],
      actions: _groupActions(post, section, now, onlyDetached: onlyDetached),
      expandedAction: _retryable(post).any((entry) => entry.job != null)
          ? queueAction(QueueOp.retry, '重试失败项', label: '重试失败项')
          : null,
    );
  }

  String _groupLabel(
    QueueSection section,
    List<(_Entry, QueueFileView)> files,
    double progress,
  ) {
    final members = [
      for (final (entry, view) in files)
        if (view.section == section) (entry, view),
    ];
    if (members.isEmpty) return '';
    switch (section) {
      case QueueSection.active:
        final running = members.where(
          (file) => !file.$2.status.startsWith('正在保存'),
        );
        if (running.isEmpty) return members.first.$2.status;
        final label = running.any((file) => !file.$1.isRestore)
            ? '下载中'
            : '从云端恢复中';
        final known = files.any(
          (file) => file.$1.sizeKnown || file.$1.ratio > 0,
        );
        return known ? '$label ${(progress * 100).round()}%' : label;
      case QueueSection.waiting:
        final states = [for (final (entry, _) in members) _groupState(entry)];
        for (final label in ['已暂停', '等待 Wi-Fi', '等待网络']) {
          if (states.contains(label)) return label;
        }
        return states.first;
      case QueueSection.attention:
        final states = [for (final (entry, _) in members) _groupState(entry)];
        for (final label in ['空间不足', '已中断', '已停滞']) {
          if (states.contains(label)) return label;
        }
        if (files.any((file) => file.$1.done)) return '部分成功';
        return states.first;
      case QueueSection.done:
        return members.any((file) => file.$1.done) ? '已完成' : '已取消';
    }
  }

  /// A few words for the state of a file that waits or needs the user.
  String _groupState(_Entry entry) {
    final task = entry.task;
    if (task != null) {
      return switch (task.state) {
        'waiting_network' => task.waitingWifi ? '等待 Wi-Fi' : '等待网络',
        'paused' => '已暂停',
        'storage_full' => '空间不足',
        'interrupted' when entry.isDetached => '已中断',
        'queued' => '排队中',
        _ => entry.isRestore ? '恢复失败' : '下载失败',
      };
    }
    final now = DateTime.now().millisecondsSinceEpoch;
    final status = downloadFileStatus(
      entry.job!,
      stalled: entry.batch!.isStalledAt(now),
    );
    return switch (status.kind) {
      _ when entry.failed => '下载失败',
      DownloadStatusKind.userPaused => '已暂停',
      DownloadStatusKind.waitingNetwork => '等待网络',
      DownloadStatusKind.queued => '排队中',
      DownloadStatusKind.storageFull => '空间不足',
      DownloadStatusKind.stalled => '已停滞',
      DownloadStatusKind.interrupted
          when status.section == QueueSection.attention =>
        '已中断',
      _ => status.label,
    };
  }

  List<QueueAction> _groupActions(
    _Post post,
    QueueSection section,
    int now, {
    required bool onlyDetached,
  }) {
    final resumable = post.batches.where((batch) => _canResume(batch, now));
    final pausable = post.batches.any((batch) => _canPause(batch, now));
    // A post that downloads offers a pause, even if a part of it stopped.
    final resume =
        resumable.isNotEmpty && !(pausable && section == QueueSection.active);
    final storageFull = resumable.any(
      (batch) => resolveDownloadStatus(batch: batch).isStorageFull,
    );
    final cancelable =
        post.openRestores.isNotEmpty ||
        post.openBatches.any(
          (batch) => batch.jobs.any((j) => !j.isTerminal && !j.isFinishing),
        ) ||
        post.detached.any((task) => task.state != 'finishing');
    final again = post.detached.any(_canDownloadAgain);
    return [
      if (resume)
        queueAction(QueueOp.resume, '继续下载', label: storageFull ? '清理后继续' : '继续')
      else if (pausable)
        queueAction(QueueOp.pause, '暂停下载'),
      if (_retryable(post).isNotEmpty) queueAction(QueueOp.retry, '重试'),
      if (onlyDetached && cancelable)
        queueAction(QueueOp.discard, '取消并释放空间', label: '取消并释放空间')
      else if (cancelable)
        queueAction(
          QueueOp.cancel,
          post.openBatches.isNotEmpty &&
                  post.openBatches.every((batch) => batch.isPaused)
              ? '取消并删除已下载部分'
              : '取消',
        )
      else if (!post.unfinished)
        queueAction(QueueOp.remove, '删除'),
      if (again) queueAction(QueueOp.redownload, '重新下载', label: '重新下载'),
    ];
  }

  static bool _canDownloadAgain(TransferJobSnapshot task) =>
      task.canDiscard && task.reliableLink != null;

  /// The failed files a retry can help.
  List<_Entry> _retryable(_Post post) => [
    for (final entry in post.files)
      if (entry.failed && !(entry.isRestore && _hasMissingMember(entry.task!)))
        entry,
  ];

  QueueFileView _fileView(_Entry entry, List<MediaItem> covers, int now) {
    final job = entry.job;
    final task = entry.task;
    final index = entry.itemIndex;
    final isLive = job?.isLivePhoto ?? task!.pairId != null;
    final status = job != null
        ? downloadFileStatus(job, stalled: entry.batch!.isStalledAt(now))
        : null;
    final fallback = job?.filename ?? task?.title ?? '';
    return QueueFileView(
      id: entry.fileId,
      title: [
        if (index > 0) '第 $index 项' else fallback.isEmpty ? '文件' : fallback,
        if (isLive) entry.isImage ? '实况图片' : '实况视频',
      ].join(' · '),
      status: status != null
          ? status.label
          : entry.isRestore
          ? '从云端恢复 · ${_restoreLabel(task!)}'
          : task!.description(now),
      section: status?.section ?? downloadTaskSection(task!),
      icon: entry.isRestore
          ? Icons.cloud_download_outlined
          : entry.isImage
          ? Icons.image_outlined
          : Icons.videocam_outlined,
      itemIndex: index > 0 ? index : null,
      cover: covers
          .where((item) => item.cacheItemIndex == index - 1)
          .firstOrNull,
      progress: entry.unfinished && entry.ratio > 0 ? entry.ratio : null,
      time: entry.done ? entry.time : null,
      actions: [
        if (job != null) ...[
          if (entry.failed || entry.canceled)
            queueAction(QueueOp.retry, '重试此文件'),
          if (entry.unfinished && !job.isFinishing)
            queueAction(QueueOp.cancel, '取消此文件'),
        ] else if (entry.isRestore) ...[
          if (entry.failed && !_hasMissingMember(task!))
            queueAction(QueueOp.retry, '重试此文件'),
          if (entry.unfinished)
            queueAction(QueueOp.cancel, '取消此文件')
          else if (entry.failed)
            queueAction(QueueOp.remove, '移除此文件'),
        ] else ...[
          if (_canDownloadAgain(task!))
            queueAction(QueueOp.redownload, '重新下载此文件'),
          if (task.state != 'finishing')
            queueAction(QueueOp.discard, '取消此文件并释放空间'),
        ],
      ],
    );
  }

  bool _hasMissingMember(TransferJobSnapshot job) =>
      job.cloudMissing ||
      (job.pairId != null &&
          _restores.any(
            (other) => other.pairId == job.pairId && other.cloudMissing,
          ));

  String _restoreLabel(TransferJobSnapshot job) => switch (job.state) {
    'waiting_network' => job.waitingWifi ? '等待 Wi-Fi' : '等待网络',
    'queued' => '排队中',
    'finishing' => '正在写入相册',
    'waiting_pair' => '等待同组文件',
    'failed' || 'interrupted' => _restoreFailureLabel(job),
    'done' => '已完成',
    _ => '下载中',
  };

  String _restoreFailureLabel(TransferJobSnapshot job) {
    if (_hasMissingMember(job)) {
      return '暂时无法访问云端文件，请从已保存页重新尝试';
    }
    return switch (job.restoreFailure) {
      'needs_auth' => 'Google Drive 需要重新授权',
      'md5_mismatch' || 'restore_metadata_changed' => '云端文件校验失败',
      'network_error_while_validated' => '网络连接失败',
      final String code when code.startsWith('http_') =>
        'Google Drive HTTP ${code.substring(5)}',
      _ => '恢复失败',
    };
  }

  // --------------------------------------------------------------- operations

  String _batchKey(DownloadBatch batch) =>
      'batch:${batch.batchId}:${batch.updatedAt}';
  String _restoreKey(TransferJobSnapshot job) =>
      'restore:${job.jobId}:${job.updatedAt}';

  /// Takes finished records out of the queue. The files stay in the album.
  Future<void> _hide({
    Iterable<DownloadBatch> batches = const [],
    Iterable<TransferJobSnapshot> restores = const [],
  }) async {
    for (final batch in batches) {
      if (!await _manager.canDropDownloadBatch(batch)) {
        throw StateError('仍有未完成的下载，请先处理或取消');
      }
    }
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(
      _hiddenKey,
      {
        ..._hidden,
        ...batches.map(_batchKey),
        ...restores.map(_restoreKey),
      }.toList(),
    );
  }

  Future<void> _clearTerminal({required bool failed}) => _run(
    failed ? 'remove_failed' : 'clear_completed',
    () => _hide(
      batches: [
        for (final batch in _batches)
          if (batch.isTerminal && (batch.failedCount > 0) == failed) batch,
      ],
      restores: [
        for (final job in _restores)
          if (failed ? _Entry.task(job).failed : job.state == 'done') job,
      ],
    ),
  );

  /// Does [action] and logs how it ended. False means that the native side
  /// refused it.
  Future<void> _run(String name, Future<Object?> Function() action) async {
    if (_busy) return QueueLog.download.write(name, 'busy');
    setState(() => _busy = true);
    var result = 'failed';
    try {
      result = await action() == false ? 'refused' : 'ok';
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('操作失败：$e')));
      }
    } finally {
      QueueLog.download.write(name, result);
      if (mounted) setState(() => _busy = false);
      await _refresh();
    }
  }

  Future<bool> _confirm(
    String name, {
    required String title,
    required String content,
    required String action,
    required String keep,
  }) async {
    final ok =
        await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: Text(title),
            content: Text(content),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: Text(keep),
              ),
              TextButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: Text(action),
              ),
            ],
          ),
        ) ==
        true;
    if (!ok) QueueLog.download.write(name, 'cancelled');
    return ok;
  }

  Future<void> _onAction(QueueOp op, String groupKey, String? fileId) async {
    final post = _posts[groupKey];
    if (_busy) return QueueLog.download.write(op.name, 'busy');
    if (post == null) return QueueLog.download.write(op.name, 'not_found');
    if (fileId != null) {
      final entry = post.files
          .where((entry) => entry.fileId == fileId)
          .firstOrNull;
      if (entry == null) return QueueLog.download.write(op.name, 'not_found');
      return _onFileAction(op, entry);
    }
    switch (op) {
      case QueueOp.pause:
        await _run(op.name, () async {
          final now = DateTime.now().millisecondsSinceEpoch;
          for (final batch in post.batches) {
            if (_canPause(batch, now)) await _manager.pauseBatch(batch);
          }
          return null;
        });
      case QueueOp.resume:
        await _run(op.name, () async {
          final now = DateTime.now().millisecondsSinceEpoch;
          for (final batch in post.batches) {
            if (!_canResume(batch, now)) continue;
            if (batch.isStalledAt(now) && !batch.isPaused) {
              await _manager.restartBatch(await _manager.forceAdopt(batch));
            } else {
              await _manager.resumeBatch(batch);
            }
          }
          return null;
        });
      case QueueOp.retry:
        await _run(op.name, () => _retry(_retryable(post)));
      case QueueOp.cancel:
        await _cancelPost(post);
      case QueueOp.remove:
        await _removePost(post);
      case QueueOp.discard:
        await _handleDetached(post.detached, again: false);
      case QueueOp.redownload:
        await _handleDetached(
          post.detached.where(_canDownloadAgain).toList(),
          again: true,
        );
      case QueueOp.rebackup:
        break;
    }
  }

  Future<void> _onFileAction(QueueOp op, _Entry entry) async {
    final task = entry.task;
    switch (op) {
      case QueueOp.retry:
        await _run(op.name, () => _retry([entry]));
      case QueueOp.cancel:
        final ok = await _confirm(
          op.name,
          title: '取消下载？',
          content: '取消并删除已下载部分？',
          action: '取消并删除',
          keep: '保留',
        );
        if (!ok) return;
        await _run(
          op.name,
          () => task != null
              ? _transfer.cancel(task.jobId)
              : _manager.cancelJob(
                  entry.batch!,
                  entry.job!,
                  source: 'queue_job',
                ),
        );
      case QueueOp.remove when task != null:
        await _run(op.name, () => _hide(restores: [task]));
      case QueueOp.discard || QueueOp.redownload when task != null:
        await _handleDetached([task], again: op == QueueOp.redownload);
      default:
    }
  }

  Future<bool> _retry(List<_Entry> entries) async {
    var accepted = true;
    final keys = <String, Set<String>>{};
    for (final entry in entries) {
      if (entry.task case final task?) {
        accepted &= await _transfer.retry(task.jobId);
      } else {
        (keys[entry.batch!.batchId] ??= {}).add(entry.job!.key);
      }
    }
    if (keys.isEmpty) return accepted;
    // Read again: the page shares finished batches with later refreshes.
    for (final batch in await _manager.liveBatches()) {
      final wanted = keys[batch.batchId];
      if (wanted == null) continue;
      final owned = await _manager.forceAdopt(batch);
      final failed = {
        for (final job in owned.jobs)
          if (job.state == JobState.failed) job.key,
      };
      if (failed.length == wanted.length && wanted.containsAll(failed)) {
        await _manager.retryBatch(owned);
        continue;
      }
      for (final job in [...owned.jobs]) {
        if (wanted.contains(job.key)) await _manager.retryJob(owned, job);
      }
    }
    return accepted;
  }

  Future<void> _cancelPost(_Post post) async {
    final batches = post.openBatches.toList();
    final withFailures = batches.any(
      (batch) => batch.usesNewTransferPipeline && batch.failedCount > 0,
    );
    final paused =
        batches.isNotEmpty && batches.every((batch) => batch.isPaused);
    final ok = await _confirm(
      QueueOp.cancel.name,
      title: '取消下载？',
      content: '取消并删除${withFailures ? '未完成项和失败项的' : ''}已下载部分？已保存到相册的文件不受影响。',
      action: paused ? '取消并删除已下载部分' : '取消并删除',
      keep: '取消',
    );
    if (!ok) return;
    await _run(QueueOp.cancel.name, () async {
      var accepted = true;
      for (final batch in batches) {
        if (batch.usesNewTransferPipeline && batch.failedCount > 0) {
          await _manager.cancelBatch(batch);
          await _manager.discardFailedDownloads(batch);
        }
        await _manager.removeBatch(batch, source: 'queue_remove');
      }
      for (final job in post.openRestores) {
        accepted &= await _transfer.cancel(job.jobId);
      }
      await _discard(post.detached);
      return accepted;
    });
  }

  Future<void> _removePost(_Post post) async {
    final batches = [...post.batches];
    final failed = batches
        .where((b) => b.usesNewTransferPipeline && b.failedCount > 0)
        .toList();
    final ok = await _confirm(
      QueueOp.remove.name,
      title: '删除下载记录？',
      content:
          '只删除队列记录，不会删除已保存到相册的文件。'
          '${failed.isEmpty ? '' : '失败文件已下载的部分会一起删除。'}',
      action: '删除',
      keep: '取消',
    );
    if (!ok) return;
    await _run(QueueOp.remove.name, () async {
      for (final batch in failed) {
        await _manager.discardFailedDownloads(batch);
      }
      await _hide(batches: batches, restores: post.restores);
      return null;
    });
  }

  /// The two files of a Live photo are handled together.
  static List<TransferJobSnapshot> _onePerPair(
    Iterable<TransferJobSnapshot> tasks,
  ) {
    final pairs = <String>{};
    return [
      for (final task in tasks)
        if (task.state != 'finishing' &&
            (task.pairId == null || pairs.add(task.pairId!)))
          task,
    ];
  }

  Future<void> _discard(Iterable<TransferJobSnapshot> tasks) async {
    for (final task in _onePerPair(tasks)) {
      if (!await _transfer.discardDownload(task)) {
        throw StateError('任务已变化或操作失败，请刷新下载队列核对');
      }
    }
  }

  Future<void> _handleDetached(
    List<TransferJobSnapshot> tasks, {
    required bool again,
  }) async {
    final label = again ? '重新下载' : '取消并释放空间';
    final name = (again ? QueueOp.redownload : QueueOp.discard).name;
    final ok = await _confirm(
      name,
      title: '$label？',
      content:
          '${again ? "将重新解析原帖并从头下载，新任务建立后删除旧断点。" : "将取消任务并删除已下载部分，无法继续。"}${tasks.any((task) => task.pairId != null) ? "同组实况文件会一起处理。" : ""}已保存到相册的文件不受影响。',
      action: label,
      keep: '返回',
    );
    if (!ok || !mounted) return;
    await _run(name, () async {
      try {
        if (!again) {
          await _discard(tasks);
          return null;
        }
        var success = true;
        for (final task in _onePerPair(tasks)) {
          success &= await _downloadAgain(task);
        }
        if (success) return null;
      } catch (_) {}
      throw StateError('任务已变化或操作失败，请刷新下载队列核对');
    });
  }

  Future<bool> _downloadAgain(TransferJobSnapshot task) => freshDownload(
    task,
    parse: (url) async => (await parsePostOutcome(
      url,
      source: 'queue_redownload',
      forceRefresh: true,
    )).data,
    start: (post, index) async {
      final settings = await AppSettings.load();
      final batch = await _manager.startBatch(
        post,
        [index],
        album: settings.albumName,
        nameFor: (label, seq, ext) => settings.fileName(
          postId: post.id,
          seq: seq,
          author: post.author.name ?? '',
        ),
      );
      return batch.jobs.isNotEmpty &&
          batch.jobs.every(
            (j) => j.state != JobState.failed && j.state != JobState.canceled,
          );
    },
    discard: _transfer.discardDownload,
  );

  Future<void> _cancelAll() async {
    final ok = await _confirm(
      'cancel_all',
      title: '全部取消？',
      content: '取消并删除所有任务已下载部分？',
      action: '全部取消',
      keep: '保留',
    );
    if (ok) {
      await _run('cancel_all', () => _manager.cancelAll(source: 'queue_all'));
    }
  }

  // ------------------------------------------------------------------- build

  Widget _menu() => PopupMenuButton<String>(
    tooltip: '下载队列操作',
    enabled: !_busy,
    onSelected: (action) => unawaited(switch (action) {
      'cancel_all' => _cancelAll(),
      'retry_failed' => _run(
        'retry_failed',
        () => _retry([for (final post in _posts.values) ..._retryable(post)]),
      ),
      'clear_failed' => _clearTerminal(failed: true),
      _ => _clearTerminal(failed: false),
    }),
    itemBuilder: (_) => [
      if (_batches.any((batch) => !batch.isTerminal))
        const PopupMenuItem(value: 'cancel_all', child: Text('全部取消')),
      if (_posts.values.any((post) => _retryable(post).isNotEmpty))
        const PopupMenuItem(value: 'retry_failed', child: Text('重试全部失败')),
      const PopupMenuItem(value: 'clear_failed', child: Text('清空失败')),
      const PopupMenuItem(value: 'clear_completed', child: Text('清空已完成')),
    ],
  );

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('下载队列'), actions: [_menu()]),
    body: _loading
        ? const Center(child: CircularProgressIndicator())
        : TransferQueueView(
            queue: QueueLog.download,
            controller: _queue,
            emptyText: '没有正在下载的任务',
            onAction: (op, group, file) =>
                unawaited(_onAction(op, group, file)),
          ),
  );
}
