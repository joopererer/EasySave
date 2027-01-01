import 'dart:async';
import '../core/dev_log.dart';
import 'frame_timing_log.dart';

class HistoryRefreshCancelled implements Exception {}

/// Retry transient native reads with bounded backoff. Reuses an in-flight
/// attempt after a deadline instead of queueing duplicate SQLite requests.
Future<T> retryHistoryRead<T>(Future<T> Function() read, {HistoryDeadline? deadline}) async {
  Future<T>? pending;
  var settled = false;
  for (var attempt = 0; ; attempt++) {
    try {
      if (pending == null) {
        settled = false;
        FrameTimingLog.instance.count('refresh_db');
        pending = read().whenComplete(() => settled = true);
      }
      return await historyStep('refresh-db', () => pending!,
          timeout: const Duration(seconds: 6), deadline: deadline);
    } on HistoryRefreshCancelled {
      rethrow;
    } catch (error) {
      if (attempt >= 2) rethrow;
      if (settled || error is! TimeoutException) pending = null;
      await Future<void>.delayed(Duration(milliseconds: 200 * (attempt + 1)));
    }
  }
}

/// Page-owned deadlines are cancelled on disposal, even if native I/O hangs.
class HistoryDeadline {
  final _cancel = <void Function()>{};
  bool _disposed = false;
  bool get isDisposed => _disposed;
  Future<T> wait<T>(Future<T> source, Duration timeout) {
    if (_disposed) return Future.error(HistoryRefreshCancelled());
    final done = Completer<T>();
    late Timer timer;
    void cancel() {
      timer.cancel();
      if (!done.isCompleted) done.completeError(HistoryRefreshCancelled());
    }

    timer = Timer(timeout, () {
      if (!done.isCompleted)
        done.completeError(TimeoutException('history step'));
    });
    _cancel.add(cancel);
    source.then(
      (value) {
        if (!done.isCompleted) done.complete(value);
      },
      onError: (Object error, StackTrace stack) {
        if (!done.isCompleted) done.completeError(error, stack);
      },
    );
    return done.future.whenComplete(() {
      timer.cancel();
      _cancel.remove(cancel);
    });
  }

  void dispose() {
    _disposed = true;
    for (final cancel in _cancel.toList()) {
      cancel();
    }
    _cancel.clear();
  }
}

/// Timing diagnostics contain only a step name and elapsed milliseconds.
Future<T> historyStep<T>(
  String step,
  Future<T> Function() action, {
  Duration timeout = const Duration(seconds: 5),
  HistoryDeadline? deadline,
}) async {
  final watch = Stopwatch()..start();
  var completed = false;
  try {
    if (deadline?.isDisposed == true) throw HistoryRefreshCancelled();
    final source = action();
    final result = await (deadline == null
        ? source.timeout(timeout)
        : deadline.wait(source, timeout));
    completed = true;
    return result;
  } finally {
    DevLog.write(
      'HistoryTiming',
      'step=$step${completed ? "" : "-failed"} ms=${watch.elapsedMilliseconds}',
    );
  }
}

final _background = <Future<void>>{};
Future<void> historyBackground(
  String step,
  Future<void> Function() action, {
  Duration timeout = const Duration(seconds: 2),
  HistoryDeadline? deadline,
}) {
  final work = historyStep(
    step,
    action,
    timeout: timeout,
    deadline: deadline,
  ).catchError((Object _) {});
  _background.add(work);
  unawaited(work.whenComplete(() => _background.remove(work)));
  return work;
}

/// Allows regression tests to await bounded background work without changing
/// the user-facing deletion/refresh completion boundary.
Future<void> historyBackgroundSettled() async {
  while (_background.isNotEmpty) {
    await Future.wait(_background.toList());
  }
}

class HistoryRefreshController {
  HistoryRefreshController({this.mediaTimeout = const Duration(seconds: 5)});
  final Duration mediaTimeout;
  final deadline = HistoryDeadline();
  void dispose() => deadline.dispose();
  Future<void>? _load;
  Future<void>? _media;
  bool _queuedAgain = false;

  /// Run [load], then [media].
  ///
  /// A request that arrives while a read is running is never dropped: the
  /// running read may have started before the change committed, so a second
  /// read runs as soon as it finishes (v1.11 build 59 — a resume read that
  /// overlapped the other engine's write used to leave the page showing the
  /// state from before it).
  Future<void> refresh(
    Future<void> Function() load,
    Future<void> Function() media,
  ) {
    final inFlight = _load;
    if (inFlight != null) {
      _queuedAgain = true;
      return inFlight;
    }
    return _load = _refresh(load, media);
  }

  Future<void> _refresh(
    Future<void> Function() load,
    Future<void> Function() media,
  ) async {
    try {
      do {
        _queuedAgain = false;
        await historyStep('refresh-records', load,
            timeout: const Duration(seconds: 22), deadline: deadline);
        if (_media == null) {
          final work = historyBackground(
            'refresh-media',
            media,
            timeout: mediaTimeout,
            deadline: deadline,
          );
          _media = work;
          unawaited(work.whenComplete(() => _media = null));
        }
      } while (_queuedAgain && !deadline.isDisposed);
    } on HistoryRefreshCancelled {
      // A late native result must not keep a disposed page alive.
    } finally {
      _load = null;
    }
  }
}

/// Joins refresh requests that arrive close together.
///
/// The first request after a quiet time runs at once, so one change shows
/// without a delay. Requests within [quiet] of the last requested run wait
/// until none arrived for [quiet], but never longer than [maxWait]. No request
/// is lost.
class RefreshCoalescer {
  RefreshCoalescer(
    this._run, {
    required this.quiet,
    required this.maxWait,
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now;

  final void Function() _run;
  final Duration quiet;
  final Duration maxWait;
  final DateTime Function() _now;

  Timer? _timer;
  DateTime? _lastRun;
  DateTime? _waitingSince;
  bool _disposed = false;

  void request() {
    if (_disposed) return;
    final now = _now();
    final last = _lastRun;
    if (_timer == null && (last == null || now.difference(last) >= quiet)) {
      _fire();
      return;
    }
    final since = _waitingSince ??= now;
    final left = maxWait - now.difference(since);
    _timer?.cancel();
    _timer = Timer(
      left < quiet ? (left.isNegative ? Duration.zero : left) : quiet,
      _fire,
    );
  }

  /// A refresh started by another path covers everything requested so far. It
  /// does not delay the next request.
  void covered() {
    _timer?.cancel();
    _timer = null;
    _waitingSince = null;
  }

  void _fire() {
    covered();
    _lastRun = _now();
    _run();
  }

  void dispose() {
    _disposed = true;
    _timer?.cancel();
    _timer = null;
  }
}
