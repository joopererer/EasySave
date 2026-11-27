import 'package:flutter/services.dart';

class DriveAuthState {
  DriveAuthState({
    required this.signedIn,
    this.maskedEmail,
    this.displayName,
    required this.hasDriveScope,
  });

  final bool signedIn;
  final String? maskedEmail;
  final String? displayName;
  final bool hasDriveScope;

  factory DriveAuthState.fromMap(Map<Object?, Object?> map) {
    return DriveAuthState(
      signedIn: map['signedIn'] == true,
      maskedEmail: map['maskedEmail'] as String?,
      displayName: map['displayName'] as String?,
      hasDriveScope: map['hasDriveScope'] == true,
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
    await _channel.invokeMethod<void>('signOut');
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
