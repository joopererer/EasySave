// Lifetime of the private files that remote video previews play from.
//
// A file belongs to one video. While a preview is open (a "session"), closing
// the player keeps the file so that the same video never downloads twice. The
// file goes away when another item is shown or the preview is closed.

import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

import '../core/dev_log.dart';

/// Android owns the storage quota: it is shared with the overlay's player.
class PreviewStorage {
  const PreviewStorage();
  static const _channel = MethodChannel('easysave/preview_files');

  Future<File> acquire() async => Platform.isAndroid
      ? File((await _channel.invokeMethod<String>('acquire'))!)
      : File(
          '${(await getTemporaryDirectory()).path}/policy_preview_${DateTime.now().microsecondsSinceEpoch}.mp4',
        );

  Future<void> reserve(File file, int bytes) async {
    if (Platform.isAndroid) {
      await _channel.invokeMethod<void>('reserve', {
        'path': file.path,
        'bytes': bytes,
      });
    }
  }

  /// Not playing any more: keep it, but let the quota reclaim it.
  Future<void> park(File file) async {
    if (Platform.isAndroid) {
      await _channel.invokeMethod<void>('park', file.path);
    }
  }

  /// False when a parked file was reclaimed in the meantime.
  Future<bool> reuse(File file) async => Platform.isAndroid
      ? await _channel.invokeMethod<bool>('reuse', file.path) ?? false
      : await file.exists();

  Future<void> delete(File file) async {
    if (Platform.isAndroid) {
      await _channel.invokeMethod<void>('release', file.path);
    } else if (await file.exists()) {
      await file.delete();
    }
  }
}

typedef PreviewDownload<P> = Future<void> Function(
  File file,
  http.Client client,
  void Function(P) onProgress,
);

class PreviewCancelled implements Exception {
  const PreviewCancelled();
}

class _Entry {
  http.Client client = http.Client();
  final listeners = <void Function(Object)>{};
  late Future<File> ready;
  Object? progress;
  File? file;
  int users = 0;
  bool done = false;
  final _left = Completer<void>();
  bool get cancelled => _left.isCompleted;
  Future<void> get left => _left.future;
  void cancel() {
    if (!cancelled) _left.complete();
    client.close();
  }

  bool keep = true;
}

/// One player's hold on a preview file. [release] is safe to call twice.
class PreviewLease {
  PreviewLease._(this.file, this._release);
  final Future<File> file;
  final void Function({bool discard}) _release;
  bool _released = false;

  bool get released => _released;

  void release({bool discard = false}) {
    if (_released) return;
    _released = true;
    _release(discard: discard);
  }
}

class PreviewFiles {
  PreviewFiles({this.storage = const PreviewStorage()});

  static PreviewFiles instance = PreviewFiles();

  final PreviewStorage storage;
  final _entries = <String, _Entry>{};
  final _cleanups = <Future<void>>{};
  int _sessions = 0;

  static String keyOf(String platform, String url) => '$platform|$url';

  void openSession() => _sessions++;

  void closeSession() {
    if (_sessions > 0) _sessions--;
    if (_sessions == 0) keepOnly(null);
  }

  /// Another item is on screen: every other video's file goes away, at once or
  /// as soon as its player lets go of it.
  void keepOnly(String? key) {
    for (final MapEntry(key: other, value: entry) in [..._entries.entries]) {
      if (other == key) continue;
      entry.keep = false;
      if (entry.users == 0) _drop(other, entry);
    }
  }

  PreviewLease lease<P extends Object>(
    String key,
    PreviewDownload<P> download, {
    void Function(P)? onProgress,
  }) {
    var entry = _entries[key];
    if (entry == null) {
      entry = _entries[key] = _Entry();
      _start(key, entry, download);
    } else if (entry.users == 0) {
      _resume(key, entry, download);
    }
    final active = entry
      ..users += 1
      ..keep = true;
    void listener(Object value) => onProgress?.call(value as P);
    active.listeners.add(listener);
    final progress = active.progress;
    if (!active.done && progress != null) listener(progress);
    return PreviewLease._(active.ready, ({bool discard = false}) {
      active.listeners.remove(listener);
      active.users--;
      if (discard) active.keep = false;
      if (active.users > 0) return;
      if (!active.done || !active.keep || _sessions == 0) {
        _drop(key, active);
      } else {
        _cleanup(storage.park(active.file!));
      }
    });
  }

  void _start<P extends Object>(
    String key,
    _Entry entry,
    PreviewDownload<P> download,
  ) {
    entry.ready = _download(key, entry, download);
    // A caller that already left must not turn this into an uncaught error.
    entry.ready.ignore();
  }

  /// Play a parked file again, or fetch it anew if the quota reclaimed it.
  void _resume<P extends Object>(
    String key,
    _Entry entry,
    PreviewDownload<P> download,
  ) {
    entry.ready = () async {
      final file = entry.file!;
      try {
        if (await storage.reuse(file)) return file;
      } catch (_) {
        // Treat an unanswered request like a reclaimed file.
      }
      entry
        ..done = false
        ..progress = null
        ..client = http.Client();
      return _download(key, entry, download);
    }();
    entry.ready.ignore();
  }

  Future<File> _download<P extends Object>(
    String key,
    _Entry entry,
    PreviewDownload<P> download,
  ) async {
    // The file of the item just left still counts against the quota.
    if (_cleanups.isNotEmpty) {
      await Future.any([Future.wait([..._cleanups]), entry.left]);
    }
    File? file;
    try {
      if (entry.cancelled) throw const PreviewCancelled();
      file = await storage.acquire();
      await download(file, entry.client, (value) {
        entry.progress = value;
        for (final listener in [...entry.listeners]) {
          listener(value);
        }
      });
      if (entry.cancelled) throw const PreviewCancelled();
      entry
        ..file = file
        ..done = true;
      return file;
    } catch (_) {
      if (identical(_entries[key], entry)) _entries.remove(key);
      if (file != null) _cleanup(storage.delete(file));
      rethrow;
    } finally {
      entry.client.close();
    }
  }

  void _drop(String key, _Entry entry) {
    if (identical(_entries[key], entry)) _entries.remove(key);
    if (entry.done) {
      _cleanup(storage.delete(entry.file!));
    } else {
      // The download notices, and deletes its own partial file.
      entry.cancel();
      _cleanup(entry.ready.then((_) {}, onError: (_) {}));
    }
  }

  void _cleanup(Future<void> work) {
    late final Future<void> tracked;
    tracked = work
        .catchError((Object _) {
          unawaited(DevLog.write('PreviewPlayer', 'event=cleanup_failed'));
        })
        .whenComplete(() => _cleanups.remove(tracked));
    _cleanups.add(tracked);
  }
}
