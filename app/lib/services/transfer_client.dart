import 'dart:async';
import 'package:flutter/services.dart';

import '../core/monotonic_clock.dart';

/// 传输任务状态快照
class TransferJobSnapshot {
  const TransferJobSnapshot({
    required this.jobId,
    required this.direction,
    required this.state,
    required this.retryCount,
    this.batchId,
    this.pairId,
    required this.category,
    required this.createdAt,
    required this.updatedAt,
    this.bytesRead = 0,
    this.totalBytes = 0,
    this.fakePlan,
    this.mediaId,
    this.title,
    this.relativePath,
    this.md5,
    this.fileSize = 0,
    this.provenanceStatus,
    this.historyPending = false,
    this.batchTotalCount = 0,
    this.itemIndex,
    this.platform,
    this.postId,
    this.driveAssetId,
    this.driveFileId,
    this.restoreStartedAtMicros,
    this.waitingWifi = false,
    this.cloudMissing = false,
    this.restoreFailure,
    this.postUrl,
    this.postTitle,
    this.breakpointBytes,
  });

  factory TransferJobSnapshot.fromMap(Map<dynamic, dynamic> map) {
    return TransferJobSnapshot(
      jobId: (map['jobId'] as String?) ?? '',
      direction: (map['direction'] as String?) ?? 'download',
      state: (map['state'] as String?) ?? 'queued',
      retryCount: (map['retryCount'] as num?)?.toInt() ?? 0,
      batchId: map['batchId'] as String?,
      pairId: map['pairId'] as String?,
      category: (map['category'] as String?) ?? 'image',
      createdAt: (map['createdAt'] as num?)?.toInt() ?? 0,
      updatedAt: (map['updatedAt'] as num?)?.toInt() ?? 0,
      bytesRead: (map['bytesRead'] as num?)?.toInt() ?? 0,
      totalBytes: (map['totalBytes'] as num?)?.toInt() ?? 0,
      fakePlan: map['fakePlan'] as String?,
      mediaId: map['mediaId'] as String?,
      title: map['title'] as String?,
      relativePath: map['relativePath'] as String?,
      md5: map['md5'] as String?,
      fileSize: (map['fileSize'] as num?)?.toInt() ?? 0,
      provenanceStatus: map['provenanceStatus'] as String?,
      historyPending: (map['historyPending'] as bool?) ?? false,
      batchTotalCount: (map['batchTotalCount'] as num?)?.toInt() ?? 0,
      itemIndex: (map['itemIndex'] as num?)?.toInt(),
      platform: map['platform'] as String?,
      postId: map['postId'] as String?,
      driveAssetId: map['driveAssetId'] as String?,
      driveFileId: map['driveFileId'] as String?,
      restoreStartedAtMicros: (map['restoreStartedAtMicros'] as num?)?.toInt(),
      waitingWifi: map['waitingWifi'] == true,
      cloudMissing: map['cloudMissing'] == true,
      restoreFailure: map['restoreFailure'] as String?,
      postUrl: map['postUrl'] as String?,
      postTitle: map['postTitle'] as String?,
      breakpointBytes: map['breakpointBytes'] as int?,
    );
  }

  final String jobId;
  final String direction;
  final String state;
  final int retryCount;
  final String? batchId;
  final String? pairId;
  final String category;
  final int createdAt;
  final int updatedAt;
  final int bytesRead;
  final int totalBytes;
  final String? fakePlan;
  final String? mediaId;
  final String? title;
  final String? relativePath;
  final String? md5;
  final int fileSize;
  final String? provenanceStatus;
  final bool historyPending;
  final int batchTotalCount;
  final int? itemIndex;
  final String? platform;
  final String? postId;
  final String? driveAssetId;
  final String? driveFileId;
  final int? restoreStartedAtMicros;
  final bool waitingWifi;
  final bool cloudMissing;
  final String? restoreFailure;
  final String? postUrl, postTitle;
  final int? breakpointBytes;
}

/// 传输事件基类
sealed class TransferEvent {
  const TransferEvent({required this.jobId});
  final String jobId;
}

/// 状态改变事件
class TransferStateChangeEvent extends TransferEvent {
  const TransferStateChangeEvent({
    required super.jobId,
    required this.from,
    required this.to,
    this.reason,
    required this.retryCount,
    this.requiredBytes = 0,
    this.availableBytes = 0,
  });

  final String from;
  final String to;
  final String? reason;
  final int retryCount;
  final int requiredBytes;
  final int availableBytes;

  String get shortId => jobId.length <= 8 ? jobId : jobId.substring(jobId.length - 8);

  String toLogString() {
    return '[XFER] job=$shortId state=$from->$to reason=${reason ?? "none"} retry=$retryCount';
  }
}

/// 传输进度事件
class TransferProgressEvent extends TransferEvent {
  const TransferProgressEvent({
    required super.jobId,
    required this.bytesRead,
    required this.totalBytes,
  });

  final int bytesRead;
  final int totalBytes;
}

/// 传输完成事件（带相册 mediaId、md5、文件名等）
class TransferCompletedEvent extends TransferEvent {
  const TransferCompletedEvent({
    required super.jobId,
    this.mediaId,
    this.md5,
    this.title,
    this.fileSize = 0,
    this.relativePath,
  });

  final String? mediaId;
  final String? md5;
  final String? title;
  final int fileSize;
  final String? relativePath;
}

/// 需要重新解析地址事件 (HTTP 403/410)
class TransferReresolveRequiredEvent extends TransferEvent {
  const TransferReresolveRequiredEvent({required super.jobId, this.reason});
  final String? reason;
}

/// 传输客户端（薄封装）
class TransferClient {
  Future<List<String>> enqueueDriveRestore(List<Map<String, Object?>> files) async {
    // Capture once for the whole restore, before any native work or retries.
    final startedAt = MonotonicClock.nowMicros();
    final result = await _methodChannel.invokeListMethod<String>(
      'enqueueDriveRestore',
      [
        for (final file in files) {...file, 'restoreStartedAtMicros': startedAt},
      ],
    );
    return result ?? const [];
  }
  TransferClient({
    MethodChannel? methodChannel,
    EventChannel? eventChannel,
    Duration enqueueTimeout = const Duration(seconds: 10),
  })  : _methodChannel = methodChannel ?? const MethodChannel(channelName),
        _eventChannel = eventChannel ?? const EventChannel('easysave/transfer/events'),
        _enqueueTimeout = enqueueTimeout;

  /// Method channel shared with `TransferChannels.METHOD_CHANNEL_NAME`;
  /// pinned by spec/transfer_channel_contract.json on both sides.
  static const String channelName = 'easysave/transfer';

  final MethodChannel _methodChannel;
  final EventChannel _eventChannel;
  final Duration _enqueueTimeout;

  Stream<TransferEvent>? _eventsStream;

  Stream<TransferEvent> get events {
    _eventsStream ??= _eventChannel.receiveBroadcastStream().map<TransferEvent>((dynamic raw) {
      final map = (raw as Map<dynamic, dynamic>?) ?? {};
      final type = map['type'] as String?;
      final jobId = (map['jobId'] as String?) ?? '';

      if (type == 'progress') {
        return TransferProgressEvent(
          jobId: jobId,
          bytesRead: (map['bytesRead'] as num?)?.toInt() ?? 0,
          totalBytes: (map['totalBytes'] as num?)?.toInt() ?? 0,
        );
      } else if (type == 'completed') {
        return TransferCompletedEvent(
          jobId: jobId,
          mediaId: map['mediaId'] as String?,
          md5: map['md5'] as String?,
          title: map['title'] as String?,
          fileSize: (map['fileSize'] as num?)?.toInt() ?? 0,
          relativePath: map['relativePath'] as String?,
        );
      } else if (type == 'reresolve_required') {
        return TransferReresolveRequiredEvent(
          jobId: jobId,
          reason: map['reason'] as String?,
        );
      } else {
        return TransferStateChangeEvent(
          jobId: jobId,
          from: (map['from'] as String?) ?? '',
          to: (map['to'] as String?) ?? '',
          reason: map['reason'] as String?,
          retryCount: (map['retryCount'] as num?)?.toInt() ?? 0,
          requiredBytes: (map['requiredBytes'] as num?)?.toInt() ?? 0,
          availableBytes: (map['availableBytes'] as num?)?.toInt() ?? 0,
        );
      }
    });
    return _eventsStream!;
  }

  Future<String> enqueue({
    String? jobId,
    String direction = 'download',
    String category = 'image',
    String? batchId,
    String? pairId,
    String? fakePlan,
    String? url,
    Map<String, String>? headers,
    String? cookie,
    List<String>? allowedCookieDomains,
    List<Map<String, dynamic>>? policyHosts,
    String? mime,
    String? policyKey,
    Map<String, dynamic>? provenance,
    int? batchTotalCount,
    String? platform,
    String? postId,
    int? itemIndex,
    String? role,
    String? mediaId,
  }) => _invokeEnqueue(
    jobId: jobId,
    direction: direction,
    category: category,
    batchId: batchId,
    pairId: pairId,
    fakePlan: fakePlan,
    url: url,
    headers: headers,
    cookie: cookie,
    allowedCookieDomains: allowedCookieDomains,
    policyHosts: policyHosts,
    mime: mime,
    policyKey: policyKey,
    provenance: provenance,
    batchTotalCount: batchTotalCount,
    platform: platform,
    postId: postId,
    itemIndex: itemIndex,
    role: role,
    mediaId: mediaId,
  );

  Future<String> enqueueWithLocalSource({
    String? jobId,
    String direction = 'download',
    String category = 'image',
    String? batchId,
    String? pairId,
    String? fakePlan,
    String? url,
    Map<String, String>? headers,
    String? cookie,
    List<String>? allowedCookieDomains,
    List<Map<String, dynamic>>? policyHosts,
    String? mime,
    String? policyKey,
    Map<String, dynamic>? provenance,
    int? batchTotalCount,
    String? platform,
    String? postId,
    int? itemIndex,
    String? role,
    String? mediaId,
    required String localSourcePath,
  }) => _invokeEnqueue(
    jobId: jobId,
    direction: direction,
    category: category,
    batchId: batchId,
    pairId: pairId,
    fakePlan: fakePlan,
    url: url,
    headers: headers,
    cookie: cookie,
    allowedCookieDomains: allowedCookieDomains,
    policyHosts: policyHosts,
    mime: mime,
    policyKey: policyKey,
    provenance: provenance,
    batchTotalCount: batchTotalCount,
    platform: platform,
    postId: postId,
    itemIndex: itemIndex,
    role: role,
    mediaId: mediaId,
    localSourcePath: localSourcePath,
  );

  Future<String> _invokeEnqueue({
    String? jobId,
    String direction = 'download',
    String category = 'image',
    String? batchId,
    String? pairId,
    String? fakePlan,
    String? url,
    Map<String, String>? headers,
    String? cookie,
    List<String>? allowedCookieDomains,
    List<Map<String, dynamic>>? policyHosts,
    String? mime,
    String? policyKey,
    Map<String, dynamic>? provenance,
    int? batchTotalCount,
    String? platform,
    String? postId,
    int? itemIndex,
    String? role,
    String? mediaId,
    String? localSourcePath,
  }) async {
    final result = await _methodChannel.invokeMethod<String>('enqueue', {
      if (jobId != null) 'jobId': jobId,
      'direction': direction,
      'category': category,
      if (batchId != null) 'batchId': batchId,
      if (pairId != null) 'pairId': pairId,
      if (fakePlan != null) 'fakePlan': fakePlan,
      if (url != null) 'url': url,
      if (headers != null) 'headers': headers,
      if (cookie != null) 'cookie': cookie,
      if (allowedCookieDomains != null) 'allowedCookieDomains': allowedCookieDomains,
      if (policyHosts != null) 'policyHosts': policyHosts,
      if (mime != null) 'mime': mime,
      if (policyKey != null) 'policyKey': policyKey,
      if (provenance != null) 'provenance': provenance,
      if (batchTotalCount != null && batchTotalCount > 0)
        'batchTotalCount': batchTotalCount,
      if (platform != null && platform.trim().isNotEmpty)
        'platform': platform.trim(),
      if (postId != null && postId.trim().isNotEmpty) 'postId': postId.trim(),
      if (itemIndex != null && itemIndex > 0) 'itemIndex': itemIndex,
      if (role != null && role.trim().isNotEmpty) 'role': role.trim(),
      if (mediaId != null && mediaId.trim().isNotEmpty)
        'mediaId': mediaId.trim(),
      if (localSourcePath != null && localSourcePath.trim().isNotEmpty)
        'localSourcePath': localSourcePath.trim(),
    }).timeout(_enqueueTimeout);
    if (result == null || result.trim().isEmpty) {
      throw StateError('TransferService enqueue returned empty jobId');
    }
    return result;
  }

  Future<bool> pause(String jobId) async {
    final res = await _methodChannel.invokeMethod<bool>('pause', {'jobId': jobId});
    return res ?? false;
  }

  Future<bool> resume(String jobId) async {
    final res = await _methodChannel.invokeMethod<bool>('resume', {'jobId': jobId});
    return res ?? false;
  }

  Future<bool> discardDownload(TransferJobSnapshot job) async =>
      await _methodChannel.invokeMethod<bool>('discardDownload', {
        'jobId': job.jobId,
        'createdAt': job.createdAt,
        'updatedAt': job.updatedAt,
      }).timeout(const Duration(seconds: 10)) ?? false;

  Future<bool> cancel(String jobId) async {
    final res = await _methodChannel.invokeMethod<bool>('cancel', {'jobId': jobId});
    return res ?? false;
  }

  Future<bool> retry(String jobId) async {
    final res = await _methodChannel.invokeMethod<bool>('retry', {'jobId': jobId});
    return res ?? false;
  }

  Future<bool> markFailed(String jobId, {String reason = 'reresolve_failed'}) async {
    try {
      final res = await _methodChannel.invokeMethod<bool>('markFailed', {
        'jobId': jobId,
        'reason': reason,
      });
      return res ?? false;
    } catch (_) {
      return false;
    }
  }

  Future<List<TransferJobSnapshot>> snapshot() => _snapshot(false);
  Future<List<TransferJobSnapshot>> queueSnapshot() => _snapshot(true);

  Future<List<TransferJobSnapshot>> _snapshot(bool details) async {
    final res = await _methodChannel.invokeMethod<List<dynamic>>(
      'snapshot',
      details ? {'downloadDetails': true} : null,
    );
    if (res == null) throw StateError('无法读取传输任务快照');
    return res
        .whereType<Map<dynamic, dynamic>>()
        .map((m) => TransferJobSnapshot.fromMap(m))
        .toList();
  }

  Future<Map<String, dynamic>> getJobFileInfo(String jobId) async {
    final res = await _methodChannel.invokeMethod<Map<dynamic, dynamic>>('getJobFileInfo', {'jobId': jobId});
    return res?.cast<String, dynamic>() ?? {'exists': false};
  }

  Future<String> computeMediaSha256({String? jobId, String? mediaId}) async {
    final res = await _methodChannel.invokeMethod<String>('computeMediaSha256', {
      if (jobId != null) 'jobId': jobId,
      if (mediaId != null) 'mediaId': mediaId,
    });
    return res ?? '';
  }

  Future<bool> deleteJobFile(String jobId) async {
    final res = await _methodChannel.invokeMethod<bool>('deleteJobFile', {'jobId': jobId});
    return res ?? false;
  }

  Future<bool> simulateNetwork(bool isAvailable) async {
    final res = await _methodChannel.invokeMethod<bool>('simulateNetwork', {'isAvailable': isAvailable});
    return res ?? false;
  }

  Future<bool> clearSelfCheckJobs() async {
    final res = await _methodChannel.invokeMethod<bool>('clearSelfCheckJobs');
    return res ?? false;
  }

  Future<bool> openInGallery(String mediaId, {String? mime}) async {
    final res = await _methodChannel.invokeMethod<bool>('openInGallery', {
      'mediaId': mediaId,
      if (mime != null) 'mime': mime,
    });
    return res ?? false;
  }

  Future<bool> updateUrlAndResume({
    required String jobId,
    required String url,
    Map<String, String>? headers,
    String? cookie,
    List<String>? allowedCookieDomains,
    List<Map<String, dynamic>>? policyHosts,
    String? mime,
    String? policyKey,
  }) async {
    final res = await _methodChannel.invokeMethod<bool>('updateUrlAndResume', {
      'jobId': jobId,
      'url': url,
      if (headers != null) 'headers': headers,
      if (cookie != null) 'cookie': cookie,
      if (allowedCookieDomains != null) 'allowedCookieDomains': allowedCookieDomains,
      if (policyHosts != null) 'policyHosts': policyHosts,
      if (mime != null) 'mime': mime,
      if (policyKey != null) 'policyKey': policyKey,
    }).timeout(_enqueueTimeout);
    return res ?? false;
  }

  Future<List<TransferJobSnapshot>> queryHistoryPending() async {
    final res = await _methodChannel.invokeMethod<List<dynamic>>('queryHistoryPending');
    if (res == null) return const [];
    return res
        .whereType<Map<dynamic, dynamic>>()
        .map((m) => TransferJobSnapshot.fromMap(m))
        .toList();
  }

  Future<bool> claimHistoryWrite(String batchId) async {
    try {
      final res = await _methodChannel.invokeMethod<bool>('claimHistoryWrite', {
        'batchId': batchId,
      });
      return res ?? true;
    } catch (_) {
      return true;
    }
  }

  Future<bool> claimMigration(String batchId) async {
    try {
      final res = await _methodChannel.invokeMethod<bool>('claimMigration', {
        'batchId': batchId,
      });
      return res ?? true;
    } catch (_) {
      return true;
    }
  }

  /// Per-file facts the native auto-backup needs. At ack time everything is
  /// known on the Dart side (it just wrote the history row), so the values
  /// travel with the ack; transfer.db stays only as a fallback.
  static Map<String, Object?> historyFileAckPayload({
    required String jobId,
    required String mediaId,
    required String platform,
    required String postId,
    required int itemIndex,
    required String role,
    String? fileName,
    String? mimeType,
    int? expectedSize,
    int? downloadedAt,
    String? assetId,
    String? driveFileId,
  }) => {
    'jobId': jobId,
    'mediaId': mediaId,
    'platform': platform,
    'postId': postId,
    'itemIndex': itemIndex,
    'role': role,
    if (fileName != null && fileName.isNotEmpty) 'fileName': fileName,
    if (mimeType != null && mimeType.isNotEmpty) 'mimeType': mimeType,
    if (expectedSize != null && expectedSize > 0) 'expectedSize': expectedSize,
    if (downloadedAt != null && downloadedAt > 0) 'downloadedAt': downloadedAt,
    if (assetId != null) 'assetId': assetId,
    if (driveFileId != null) 'driveFileId': driveFileId,
  };

  /// Post-level metadata for the native posts JSON task (build 110). The body
  /// of `posts/<platform>_<postId>.json` is generated natively, so the fields
  /// the native side cannot know must ride along with the same ack.
  /// Never include cookies, tokens or URL queries.
  static Map<String, Object?> historyPostAckPayload({
    required String platform,
    required String postId,
    String? sourceUrl,
    String? title,
    String? author,
    String? aiLabel,
    String? aiLabelSource,
    int? downloadedAt,
  }) => {
    'platform': platform,
    'postId': postId,
    if (sourceUrl != null && sourceUrl.isNotEmpty) 'sourceUrl': sourceUrl,
    if (title != null && title.isNotEmpty) 'title': title,
    if (author != null && author.isNotEmpty) 'author': author,
    if (aiLabel != null && aiLabel.isNotEmpty) 'aiLabel': aiLabel,
    if (aiLabelSource != null && aiLabelSource.isNotEmpty)
      'aiLabelSource': aiLabelSource,
    if (downloadedAt != null) 'downloadedAt': downloadedAt,
  };

  Future<bool> ackHistoryWritten(
    List<String> jobIds, {
    List<Map<String, Object?>>? files,
    List<Map<String, Object?>>? posts,
  }) async {
    if (jobIds.isEmpty) return true;
    try {
      final res = await _methodChannel.invokeMethod<bool>('ackHistoryWritten', {
        'jobIds': jobIds,
        if (files != null && files.isNotEmpty) 'files': files,
        if (posts != null && posts.isNotEmpty) 'posts': posts,
      });
      return res ?? false;
    } catch (_) {
      return false;
    }
  }
}

