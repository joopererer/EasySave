import '../core/models.dart';
import 'download_manager.dart';
import 'site_registry.dart';
import 'transfer_client.dart';

extension DownloadCheckpoint on TransferJobSnapshot {
  bool get isDownload =>
      jobId.startsWith('xfer_') &&
      direction == 'download' &&
      driveAssetId == null;
  bool get parked =>
      const {'paused', 'storage_full', 'interrupted'}.contains(state);
  bool get unfinished => isDownload && state != 'done' && state != 'canceled';
  bool get canDiscard =>
      parked ||
      const {'waiting_network', 'waiting_pair', 'failed'}.contains(state);
  String get reason => switch (state) {
    'paused' => '主动暂停',
    'storage_full' => '空间不足',
    'interrupted' => '下载中断（网络或重试中断）',
    'waiting_network' => '等待网络',
    'waiting_pair' => '等待配对',
    'failed' => '下载失败',
    'finishing' => '正在保存到相册',
    _ => '下载中',
  };
  String get site =>
      SiteRegistry.current.byId(platform ?? '')?.displayName ?? '未知平台';
  String? get reliableLink {
    final url = postUrl;
    if (url == null ||
        postId == null ||
        postId!.isEmpty ||
        platform == null ||
        itemIndex == null ||
        itemIndex! < 1) {
      return null;
    }
    final site = SiteRegistry.current.match(url);
    if (site == null ||
        !SiteRegistry.current.sameSite(site.id, platform!) ||
        site.sourceId(Uri.parse(url)) != postId) {
      return null;
    }
    return url;
  }

  Duration elapsed(int now) => Duration(
    milliseconds: updatedAt > 0 && now > updatedAt ? now - updatedAt : 0,
  );
  String description(int now) {
    final age = elapsed(now);
    final since = age.inDays > 0
        ? '${age.inDays} 天'
        : age.inHours > 0
        ? '${age.inHours} 小时'
        : '${age.inMinutes} 分钟';
    final start = DateTime.fromMillisecondsSinceEpoch(
      createdAt,
    ).toString().substring(0, 10);
    return '$site · 已下载 ${downloadSize(bytesRead)} / ${totalBytes > 0 ? downloadSize(totalBytes) : "总大小未知"} · $start 开始\n$reason${parked ? ' · 已暂停 $since' : ''}';
  }
}

String downloadSize(int bytes) => bytes < 1024
    ? '$bytes B'
    : bytes < 1048576
    ? '${(bytes / 1024).toStringAsFixed(1)} KiB'
    : '${(bytes / 1048576).toStringAsFixed(2)} MiB';

class UnfinishedDownloads {
  const UnfinishedDownloads(this.paused, this.detached);
  final List<TransferJobSnapshot> paused, detached;
  static const empty = UnfinishedDownloads([], []);
  factory UnfinishedDownloads.match(
    Iterable<DownloadBatch> batches,
    List<TransferJobSnapshot> jobs,
  ) {
    final linked = {
      for (final batch in batches)
        if (!batch.cancelledByDeletion)
          for (final j in batch.jobs)
            if (!j.isTerminal || j.state == JobState.failed) j.transferJobId: j,
    };
    final paused = <TransferJobSnapshot>[], detached = <TransferJobSnapshot>[];
    for (final job in jobs.where((s) => s.unfinished)) {
      if (job.parked) paused.add(job);
      final j = linked[job.jobId];
      if (j == null || j.isTerminal && job.state != 'failed') detached.add(job);
    }
    detached.sort((a, b) => (a.parked ? 0 : 1).compareTo(b.parked ? 0 : 1));
    return UnfinishedDownloads(paused, detached);
  }
  int get bytes =>
      paused.fold(0, (n, j) => n + (j.breakpointBytes ?? j.bytesRead));
  String? reminder(int now) {
    final overdue =
        paused
            .map((j) => j.elapsed(now))
            .where((age) => age > const Duration(days: 3))
            .toList()
          ..sort();
    if (overdue.isEmpty) return null;
    return '有 ${overdue.length} 个下载已暂停${overdue.length > 1 ? '，最长 ' : ' '}${overdue.last.inDays} 天';
  }
}

// Never reuse the old transfer id. A parse failure, a redirect to a different
// post, or a failed enqueue must leave the previous checkpoint intact.
Future<bool> freshDownload(
  TransferJobSnapshot job, {
  required Future<ParsedPost> Function(String) parse,
  required Future<bool> Function(ParsedPost, int) start,
  required Future<bool> Function(TransferJobSnapshot) discard,
}) async {
  final link = job.reliableLink;
  if (link == null) return false;
  final post = await parse(link);
  final index = job.itemIndex! - 1;
  if (post.id != job.postId ||
      !SiteRegistry.current.sameSite(post.platform, job.platform!) ||
      index >= post.items.length) {
    return false;
  }
  if (!await start(post, index)) return false;
  return discard(job);
}
