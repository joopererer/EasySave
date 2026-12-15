// Device log that is easy to collect during manual verification.
//
// Privacy rules (enforced here, not at the call sites):
//   * no cookie / authorization / token / account values — sensitive
//     key=value pairs are replaced with "<redacted>";
//   * URLs are reduced to host + path, so query parameters (xsec_token,
//     share_id, ...) never reach the file;
//   * the file lives in the app's **private** directory (not the external one),
//     is capped at 1 MB and rotates to a single backup file;
//   * release builds only record INFO and above.
//
// Use [DevLog.exportToExternal] to copy the (already redacted) log out of the
// private directory for a bug report.

import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

/// Severity of a log line.
enum DevLogLevel {
  debug,
  info,
  warn,
  error;

  bool get atLeastInfo => index >= DevLogLevel.info.index;
}

abstract final class DevLog {
  static String shortHash(String value) =>
      sha256.convert(utf8.encode(value)).toString().substring(0, 8);

  static const _channel = MethodChannel('easysave/dev_log');
  static Future<void> _tail = Future<void>.value();

  static Future<T> _serial<T>(Future<T> Function() operation) {
    final next = _tail.then((_) => operation());
    _tail = next.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return next;
  }

  /// Base name of the log file inside the app's private files directory.
  static const String fileName = 'v16dl.log';

  /// Maximum size of the active log file before it is rotated.
  static const int maxFileBytes = 1024 * 1024;

  /// Number of files kept (the active one plus one backup).
  static const int keepFiles = 2;

  static const String _redacted = '<redacted>';

  /// Recent lines kept in memory so a failed download batch can save the log
  /// around it (v1.11 batch 1). Capacity is generously above the 200 lines a
  /// snapshot takes from before the batch.
  static const int recentCapacity = 4096;

  static final List<String> _recent = <String>[];
  static int _totalLines = 0;

  /// Number of lines written since the process started.
  static int get totalLines => _totalLines;

  /// The last [count] lines, oldest first.
  static List<String> recentLines(int count) {
    if (count <= 0) return const <String>[];
    final from = _recent.length > count ? _recent.length - count : 0;
    return _recent.sublist(from);
  }

  /// Lines with absolute indices in `[fromLine, toLine)`; missing ends are
  /// clamped to what is still in memory.
  static List<String> linesInRange(int fromLine, int toLine) {
    if (toLine <= fromLine) return const <String>[];
    final firstKept = _totalLines - _recent.length;
    final start = fromLine < firstKept ? firstKept : fromLine;
    final end = toLine > _totalLines ? _totalLines : toLine;
    if (end <= start) return const <String>[];
    return _recent.sublist(start - firstKept, end - firstKept);
  }

  /// Clears the in-memory buffer (tests).
  @visibleForTesting
  static void resetRecentForTesting() {
    _recent.clear();
    _totalLines = 0;
  }

  @visibleForTesting
  static void appendRecentForTesting(String line) => _remember(line);

  static void _remember(String line) {
    _recent.add(line);
    _totalLines++;
    if (_recent.length > recentCapacity * 2) {
      _recent.removeRange(0, _recent.length - recentCapacity);
    }
  }

  /// Any http(s) URL inside a message.
  static final RegExp _urlPattern = RegExp(r'''https?://[^\s"'<>]+''');

  static final int _startTimeMs = DateTime.now().millisecondsSinceEpoch;
  static int get elapsedMs => DateTime.now().millisecondsSinceEpoch - _startTimeMs;

  /// Write a line to the log file (and to logcat for live debugging).
  ///
  /// [level] defaults to [DevLogLevel.info]; debug lines are dropped in
  /// release builds.
  static Future<void> write(
    String tag,
    String message, {
    DevLogLevel level = DevLogLevel.info,
  }) async {
    if (level == DevLogLevel.debug && kReleaseMode) return;
    final cleanTag = scrub(tag);
    var cleanMessage = scrub(message);
    if (cleanTag == 'V16DL' && !cleanMessage.startsWith('t=')) {
      cleanMessage = 't=$elapsedMs $cleanMessage';
    }
    final line =
        '[${level.name.toUpperCase()}] [$cleanTag] $cleanMessage'
            .replaceAll('\r', r'\r')
            .replaceAll('\n', r'\n');
    _remember(line);
    debugPrint(line);
    try {
      if (defaultTargetPlatform == TargetPlatform.android) {
        await _channel.invokeMethod<void>('append', '$line\n');
        return;
      }
      final dir = await _privateDir();
      if (dir == null) return;
      await _serial(() => _append(File('${dir.path}/$fileName'), line));
    } catch (_) {
      // Logging must never break the caller.
    }
  }

  /// Copy the current log (already redacted) to the app's external files
  /// directory so it can be pulled with adb. Nothing is written there
  /// automatically.
  static Future<String?> exportToExternal() async {
    try {
      if (defaultTargetPlatform == TargetPlatform.android) {
        return await _channel.invokeMethod<String>('export');
      }
      final dir = await _privateDir();
      final external = await getExternalStorageDirectory();
      if (dir == null || external == null) return null;
      final source = File('${dir.path}/$fileName');
      if (!await source.exists()) return null;
      final target = File('${external.path}/$fileName');
      await source.copy(target.path);
      return target.path;
    } catch (_) {
      return null;
    }
  }

  /// Remove every log file (app private dir).
  static Future<void> clear() async {
    try {
      if (defaultTargetPlatform == TargetPlatform.android) {
        await _channel.invokeMethod<void>('clear');
        return;
      }
      final dir = await _privateDir();
      if (dir == null) return;
      for (var i = 0; i < keepFiles; i++) {
        final name = i == 0 ? fileName : '$fileName.$i';
        final f = File('${dir.path}/$name');
        if (await f.exists()) await f.delete();
      }
    } catch (_) {
      // Best effort.
    }
  }

  /// The app's private files directory (internal storage, app only).
  static Future<Directory?> _privateDir() async {
    try {
      final dir = await getApplicationSupportDirectory();
      if (!await dir.exists()) await dir.create(recursive: true);
      return dir;
    } catch (_) {
      return null;
    }
  }

  /// Append a line, rotating when the file grows past [maxFileBytes].
  static Future<void> _append(File file, String line) async {
    final lockFile = File('${file.path}.lock');
    final lock = await lockFile.open(mode: FileMode.write);
    try {
      await lock.lock(FileLock.exclusive);
      var length = await file.exists() ? await file.length() : 0;
      final text = '$line\n';
      if (length + text.length > maxFileBytes) {
        await _rotate(file);
      }
      final output = await file.open(mode: FileMode.append);
      try {
        await output.writeString(text);
        await output.flush();
      } finally {
        await output.close();
      }
    } finally {
      await lock.unlock();
      await lock.close();
    }
  }

  /// v16dl.log -> v16dl.log.1 (the previous backup is dropped).
  static Future<void> _rotate(File file) async {
    try {
      final backup = File('${file.path}.1');
      if (await backup.exists()) await backup.delete();
      await file.rename(backup.path);
    } catch (_) {
      // If the rename fails we simply keep appending to the current file.
    }
  }

  /// Remove sensitive data from a message:
  ///   * Cookie / Set-Cookie headers: entire value replaced with `<redacted>`
  ///   * `authorization: ...`, `xsec_token=...` -> `<redacted>`
  ///   * `https://host/path?a=b` -> `host/path`
  static String scrub(String message) {
    var out = message;
    // 1. Cookie / Set-Cookie headers: redact everything after the colon.
    //    These headers can contain multiple key=value pairs separated by
    //    semicolons, so we must redact the entire line to prevent leaking
    //    any session token.
    out = out.replaceAllMapped(
      RegExp(r'''\b(Cookie|Set-Cookie)\s*:\s*.*''', caseSensitive: false),
      (m) => '${m.group(1)}: $_redacted',
    );
    // 2. Other sensitive key=value / key: value pairs.
    //    The value side allows an optional "Bearer "/"Basic " prefix and
    //    non-separator characters so we grab the whole token-shaped token in
    //    one go (e.g. "authorization: Bearer eyJhbGciOi.J9.sig"). Also
    //    supports quoted values.
    out = out.replaceAllMapped(
      RegExp(
        r'''([A-Za-z0-9_.-]*(?:authorization|auth|token|password|passwd|secret|session|api[_-]?key|sig|signature)[A-Za-z0-9_.-]*)\s*[=:]\s*(?:(?:Bearer|Basic)\s+)?("[^"]*"|'[^']*'|[^\s,;)]+)''',
        caseSensitive: false,
      ),
      (m) => '${m.group(1)}=$_redacted',
    );
    // 3. fallback for a stray "Bearer xxx" that didn't follow a sensitive
    //    key (e.g. an exception message saying "missing Bearer abc").
    out = out.replaceAllMapped(
      RegExp(r'''\b(Bearer|Basic)\s+[A-Za-z0-9._\-]+''', caseSensitive: false),
      (m) => _redacted,
    );
    // 4. URLs -> host + path (no query, no fragment)
    out = out.replaceAllMapped(_urlPattern, (m) => _hostPath(m.group(0)!));
    return out;
  }

  /// `https://host/path?query#frag` -> `host/path`
  static String _hostPath(String url) {
    try {
      final uri = Uri.parse(url);
      if (uri.host.isEmpty) return '<url>';
      final path = uri.path.isEmpty ? '' : uri.path;
      return '${uri.host}$path';
    } catch (_) {
      return '<url>';
    }
  }
}
