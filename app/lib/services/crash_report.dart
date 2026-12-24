import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../core/dev_log.dart';

class CrashReport {
  static const _channel = MethodChannel('easysave/crash');
  static final _frame = RegExp(r'^#\d+\s+([A-Za-z0-9_.$<>-]+)(?:\s|$)');

  static void install() {
    final previous = FlutterError.onError;
    FlutterError.onError = (details) {
      if (!isExpectedCdnImageFailure(details)) {
        unawaited(_record(details.exception, details.stack));
      }
      previous?.call(details);
    };
    PlatformDispatcher.instance.onError = (error, stack) {
      unawaited(_record(error, stack));
      return true;
    };
  }

  /// The framework's image-resource error path already has a display fallback.
  /// Only the known exhausted CDN candidates are excluded from crash history.
  @visibleForTesting
  static bool isExpectedCdnImageFailure(FlutterErrorDetails details) {
    final error = details.exception;
    final top = _frame.firstMatch(details.stack?.toString() ?? '')?.group(1);
    return details.library == 'image resource service' &&
        error is StateError &&
        error.message == 'all image urls failed' &&
        top == 'CdnImage._fetchBytes';
  }

  static Future<void> reportPrevious() async {
    try {
      final entry = await _channel.invokeMethod<String>('take');
      if (entry != null) await DevLog.write('CRASH', entry);
    } catch (_) {}
  }

  static Future<void> _record(Object error, StackTrace? stack) async {
    final frames = stack
        .toString()
        .split('\n')
        .map((line) => _frame.firstMatch(line)?.group(1))
        .whereType<String>()
        .take(5)
        .toList();
    try {
      await _channel.invokeMethod<void>('record', {
        'type': error.runtimeType.toString(),
        'frames': frames,
      });
    } catch (_) {}
  }
}
