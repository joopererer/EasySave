import 'package:flutter/services.dart';

class DriveAuthState {
  DriveAuthState({
    required this.signedIn,
    this.maskedEmail,
    this.displayName,
    required this.hasDriveScope,
    this.needsReauth = false,
    this.accountKey,
  });

  final bool signedIn;
  final String? maskedEmail;
  final String? displayName;
  final bool hasDriveScope;
  final bool needsReauth;
  final String? accountKey;

  factory DriveAuthState.fromMap(Map<Object?, Object?> map) {
    return DriveAuthState(
      signedIn: map['signedIn'] == true,
      maskedEmail: map['maskedEmail'] as String?,
      displayName: map['displayName'] as String?,
      hasDriveScope: map['hasDriveScope'] == true,
      needsReauth: map['needsReauth'] == true,
      accountKey: map['accountKey'] as String?,
    );
  }
}

class DriveStorageQuota {
  DriveStorageQuota({
    required this.limitBytes,
    required this.usageBytes,
    required this.usageInDriveBytes,
    required this.usageInDriveTrashBytes,
  });

  final int? limitBytes;
  final int usageBytes;
  final int usageInDriveBytes;
  final int usageInDriveTrashBytes;

  int? get remainingBytes =>
      limitBytes != null ? (limitBytes! - usageBytes).clamp(0, limitBytes!) : null;

  factory DriveStorageQuota.fromMap(Map<Object?, Object?> map) {
    return DriveStorageQuota(
      limitBytes: (map['limitBytes'] as num?)?.toInt(),
      usageBytes: (map['usageBytes'] as num?)?.toInt() ?? 0,
      usageInDriveBytes: (map['usageInDriveBytes'] as num?)?.toInt() ?? 0,
      usageInDriveTrashBytes: (map['usageInDriveTrashBytes'] as num?)?.toInt() ?? 0,
    );
  }
}

class DrivePrototypeService {
  static const MethodChannel _channel = MethodChannel('easysave/drive_prototype');
  static const EventChannel _events = EventChannel('easysave/drive_prototype/events');

  static Stream<Map<Object?, Object?>> get events => _events
      .receiveBroadcastStream()
      .where((e) => e is Map)
      .cast<Map<Object?, Object?>>();

  static Future<DriveAuthState> getAuthState() async {
    final res = await _channel.invokeMapMethod<Object?, Object?>('getAuthState');
    return DriveAuthState.fromMap(res ?? const {});
  }

  static Future<DriveAuthState> connectDrive() async {
    final res = await _channel.invokeMapMethod<Object?, Object?>('connectDrive');
    final map = res ?? const {};
    return DriveAuthState(
      signedIn: map['signedIn'] == true,
      maskedEmail: map['maskedEmail'] as String?,
      displayName: map['displayName'] as String?,
      hasDriveScope: map['authorized'] == true,
      needsReauth: map['needsReauth'] == true,
    );
  }

  static Future<DriveAuthState> signIn() async {
    final res = await _channel.invokeMapMethod<Object?, Object?>('signIn');
    final map = res ?? const {};
    return DriveAuthState(
      signedIn: map['signedIn'] == true,
      maskedEmail: map['maskedEmail'] as String?,
      displayName: map['displayName'] as String?,
      hasDriveScope: false,
    );
  }

  static Future<bool> authorizeDrive() async {
    final res = await _channel.invokeMapMethod<Object?, Object?>('authorizeDrive');
    return res?['authorized'] == true;
  }

  static Future<void> signOut() async {
    await _channel.invokeMethod<void>('disconnectOnly');
  }

  static Future<void> disconnectOnly() async {
    await _channel.invokeMethod<void>('disconnectOnly');
  }

  static Future<void> disconnectAndRevoke() async {
    await _channel.invokeMethod<void>('disconnectAndRevoke');
  }

  static Future<DriveStorageQuota> getStorageQuota() async {
    final res = await _channel.invokeMapMethod<Object?, Object?>('getStorageQuota');
    return DriveStorageQuota.fromMap(res ?? const {});
  }

  static Future<void> testBackgroundToken({int delayMs = 10000}) async {
    await _channel.invokeMethod<void>('testBackgroundToken', {
      'delayMs': delayMs,
    });
  }

  static Future<String?> ensureEasySaveFolder() async {
    final res = await _channel.invokeMapMethod<Object?, Object?>('ensureEasySaveFolder');
    return res?['folderId'] as String?;
  }

  static Future<String?> uploadFile({
    required String filePath,
    required String fileName,
    required String mimeType,
    String? assetId,
    bool slowMode = false,
  }) async {
    final res = await _channel.invokeMapMethod<Object?, Object?>('uploadFile', {
      'filePath': filePath,
      'fileName': fileName,
      'mimeType': mimeType,
      'slowMode': slowMode,
      if (assetId != null) 'assetId': assetId,
    });
    return res?['uploadId'] as String?;
  }

  static Future<String?> resumeLatestUpload({bool slowMode = false}) async {
    final res = await _channel.invokeMapMethod<Object?, Object?>('resumeLatestUpload', {
      'slowMode': slowMode,
    });
    return res?['uploadId'] as String?;
  }

  static Future<Map<Object?, Object?>?> getLatestUploadSession() async {
    return _channel.invokeMapMethod<Object?, Object?>('getLatestUploadSession');
  }
}
