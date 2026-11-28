import 'package:flutter/services.dart';

enum DriveBackupState {
  none,
  queued,
  waitingNetwork,
  uploading,
  verifying,
  done,
  failed,
  skipped;

  static DriveBackupState fromValue(String? v) {
    switch (v) {
      case 'queued':
        return DriveBackupState.queued;
      case 'waiting_network':
        return DriveBackupState.waitingNetwork;
      case 'uploading':
        return DriveBackupState.uploading;
      case 'verifying':
        return DriveBackupState.verifying;
      case 'done':
        return DriveBackupState.done;
      case 'failed':
        return DriveBackupState.failed;
      case 'skipped':
        return DriveBackupState.skipped;
      default:
        return DriveBackupState.none;
    }
  }
}

class DriveUploadRequestItem {
  const DriveUploadRequestItem({
    required this.mediaId,
    required this.platform,
    required this.postId,
    required this.itemIndex,
    this.role = 'main',
    required this.fileName,
    required this.mimeType,
    required this.downloadedAt,
    required this.expectedSize,
    this.assetId,
  });

  final String mediaId;
  final String platform;
  final String postId;
  final int itemIndex;
  final String role;
  final String fileName;
  final String mimeType;
  final int downloadedAt;
  final int expectedSize;
  final String? assetId;

  Map<String, Object?> toMap() => {
        'mediaId': mediaId,
        'platform': platform,
        'postId': postId,
        'itemIndex': itemIndex,
        'role': role,
        'fileName': fileName,
        'mimeType': mimeType,
        'downloadedAt': downloadedAt,
        'expectedSize': expectedSize,
        if (assetId != null) 'assetId': assetId,
      };
}

class DriveUploadJobStatus {
  DriveUploadJobStatus({
    required this.assetId,
    required this.mediaId,
    required this.platform,
    required this.postId,
    required this.itemIndex,
    required this.role,
    required this.fileName,
    required this.mimeType,
    required this.downloadedAt,
    required this.expectedSize,
    required this.uploadedBytes,
    required this.state,
    this.reason,
    this.driveFileId,
  });

  final String assetId;
  final String mediaId;
  final String platform;
  final String postId;
  final int itemIndex;
  final String role;
  final String fileName;
  final String mimeType;
  final int downloadedAt;
  final int expectedSize;
  final int uploadedBytes;
  final DriveBackupState state;
  final String? reason;
  final String? driveFileId;

  factory DriveUploadJobStatus.fromMap(Map<Object?, Object?> map) {
    return DriveUploadJobStatus(
      assetId: map['assetId'] as String? ?? '',
      mediaId: map['mediaId'] as String? ?? '',
      platform: map['platform'] as String? ?? '',
      postId: map['postId'] as String? ?? '',
      itemIndex: (map['itemIndex'] as num?)?.toInt() ?? 1,
      role: map['role'] as String? ?? 'main',
      fileName: map['fileName'] as String? ?? '',
      mimeType: map['mimeType'] as String? ?? 'application/octet-stream',
      downloadedAt: (map['downloadedAt'] as num?)?.toInt() ?? 0,
      expectedSize: (map['expectedSize'] as num?)?.toInt() ?? 0,
      uploadedBytes: (map['uploadedBytes'] as num?)?.toInt() ?? 0,
      state: DriveBackupState.fromValue(map['state'] as String?),
      reason: map['reason'] as String?,
      driveFileId: map['driveFileId'] as String?,
    );
  }
}

class DriveUploadEvent {
  DriveUploadEvent({
    required this.type,
    required this.assetId,
    required this.state,
    required this.uploadedBytes,
    required this.totalBytes,
    this.reason,
    this.driveFileId,
  });

  final String type;
  final String assetId;
  final DriveBackupState state;
  final int uploadedBytes;
  final int totalBytes;
  final String? reason;
  final String? driveFileId;

  factory DriveUploadEvent.fromMap(Map<Object?, Object?> map) {
    return DriveUploadEvent(
      type: map['type'] as String? ?? '',
      assetId: map['assetId'] as String? ?? '',
      state: DriveBackupState.fromValue(map['state'] as String?),
      uploadedBytes: (map['uploadedBytes'] as num?)?.toInt() ?? 0,
      totalBytes: (map['totalBytes'] as num?)?.toInt() ?? 0,
      reason: map['reason'] as String?,
      driveFileId: map['driveFileId'] as String?,
    );
  }
}

class DriveUploadService {
  static const MethodChannel _channel = MethodChannel('easysave/drive');
  static const EventChannel _events = EventChannel('easysave/drive/events');

  static Stream<DriveUploadEvent> get events => _events
      .receiveBroadcastStream()
      .where((e) => e is Map)
      .map((e) => DriveUploadEvent.fromMap(e as Map<Object?, Object?>));

  static Future<int> enqueueUpload(List<DriveUploadRequestItem> files) async {
    final res = await _channel.invokeMapMethod<Object?, Object?>('enqueueUpload', {
      'files': files.map((f) => f.toMap()).toList(),
    });
    return (res?['enqueued'] as num?)?.toInt() ?? 0;
  }

  static Future<void> cancel(String assetId) async {
    await _channel.invokeMethod<void>('cancel', {'assetId': assetId});
  }

  static Future<void> retry(String assetId) async {
    await _channel.invokeMethod<void>('retry', {'assetId': assetId});
  }

  static Future<List<DriveUploadJobStatus>> snapshot() async {
    final res = await _channel.invokeListMethod<Object?>('snapshot');
    if (res == null) return const [];
    return res
        .whereType<Map<Object?, Object?>>()
        .map(DriveUploadJobStatus.fromMap)
        .toList();
  }
}

