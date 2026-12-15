// Diagnostic counters for local thumbnails (v1.11).
//
// Build 48 report: on a real device every local thumbnail timed out after 5s
// (322 local_decode_failed lines) while DB reads and CDN covers were fine, and
// the log could not say which thumbnail, how long it waited or whether the
// system media service was stuck.
//
// This adds measurements only. Nothing here starts, retries, cancels or falls
// back anything: the widget keeps its own deadline and behaviour, and the
// counters are pure bookkeeping. The names say exactly what is measured:
//
//   * key                 the thumbnail identity (asset / kind / size);
//   * waited_ms           time from issuing the request to the result/timeout;
//   * inflight            local thumbnail requests issued, not yet resolved;
//   * concurrent_at_issue requests already unresolved when this one was
//                         issued, including itself — how crowded the queue was;
//   * oldest_ms           age of the oldest unresolved request;
//
// and the two reasons a wait can end badly:
//
//   * queue_timeout   the request was issued while other requests were already
//                     unresolved (concurrent_at_issue > 1), so it waited
//                     behind a backed-up native pipeline;
//   * system_timeout  the request was issued alone, so a single platform call
//                     never answered (a hung media service call).
//
// Build 49 (v1.11 batch 1) classified 625 timeouts as system_timeout while
// inflight peaked at 416: the old rule only looked at requests *still* open
// with a lower id at timeout time, and a whole flooded batch resolves in the
// same sweep, so each one after the first saw an almost empty set. The crowd
// is now recorded at issue time and cannot be washed away.
//
// Every 10 seconds — and once more when a burst goes idle, so a burst that
// lives shorter than the window is still summarised — one [ThumbStat] line
// reports the window.
//
// Why build 49 printed no summary on device: the periodic timer was cancelled
// as soon as nothing was in flight. On device a flooded batch was issued all
// at once and every request gave up at 5s, so the map went empty at 5s — 5s
// before the first 10s tick — and the timer died with it. The batch-1 tests
// missed it because they called `flushWindowForTesting()` directly instead of
// driving the timer. Both paths now share [_flushWindow]: the timer while
// something is in flight, and the idle transition when a burst ends.

import 'dart:async';

import 'package:flutter/foundation.dart';

import '../core/dev_log.dart';

/// One issued local-thumbnail request.
class ThumbnailRequest {
  ThumbnailRequest._(this.id, this.key, this.issuedAt, this.concurrentAtIssue);

  final int id;
  final String key;
  final DateTime issuedAt;

  /// Requests unresolved when this one was issued, including itself.
  final int concurrentAtIssue;

  /// Whether this request counts towards the scroll-to-top probe. Decided at
  /// issue time against the first-screen key set, because a request that was
  /// not counted must not decrement the probe's pending count when it ends
  /// (build 139).
  bool countsForScrollTop = false;

  /// Whether this request counts towards the scrollbar drag-settle probe.
  bool countsForDragSettle = false;

  bool get resolved => ThumbnailDiagnostics.instance._open[id] == null;
}

/// Snapshot of the thumbnail counters (v1.11 batch 3).
///
/// Lives beside the counters themselves so the [ModeSwitch] timing line can
/// difference two snapshots without the diagnostics depending on it.
class ThumbnailCounters {
  const ThumbnailCounters({
    required this.issued,
    required this.hits,
    required this.misses,
    this.resolved = 0,
  });

  /// Native thumbnail requests issued since the process started.
  final int issued;

  /// Thumbnails that found their decoded image in the image cache.
  final int hits;

  /// Thumbnails that had to issue a request.
  final int misses;

  /// Requests completed since the process started, whichever way they ended
  /// (frame, decode failure, deadline, card gone).
  ///
  /// The [ModeSwitch] line is closed on *this* — the requests issued after the
  /// switch have all finished — instead of on "nothing is in flight anywhere in
  /// the app". Build 55 device report: no `[ModeSwitch]` line at all, because a
  /// single long-lived or unrelated request elsewhere kept the app-wide
  /// in-flight count above zero, so the condition never came true.
  final int resolved;

  ThumbnailCounters operator -(ThumbnailCounters other) => ThumbnailCounters(
    issued: issued - other.issued,
    hits: hits - other.hits,
    misses: misses - other.misses,
    resolved: resolved - other.resolved,
  );
}

class ThumbnailDiagnostics extends ChangeNotifier {
  ThumbnailDiagnostics();

  static final ThumbnailDiagnostics instance = ThumbnailDiagnostics();

  /// Window of the summary line.
  static const Duration window = Duration(seconds: 10);

  final Map<int, ThumbnailRequest> _open = <int, ThumbnailRequest>{};
  int _nextId = 1;
  Timer? _timer;

  // Current window.
  int _ok = 0;
  int _decodeErrors = 0;
  int _queueTimeouts = 0;
  int _systemTimeouts = 0;
  int _totalMs = 0;
  int _completed = 0;
  int _maxMs = 0;
  int _maxInflight = 0;

  // Totals since the process started; the summary resets only the window.
  int _totalOk = 0;
  int _totalDecodeErrors = 0;
  int _totalQueueTimeouts = 0;
  int _totalSystemTimeouts = 0;
  int _heavyOpsInflight = 0;

  int get inflight => _open.length;
  int get heavyOpsInflight => _heavyOpsInflight;

  void beginHeavyOp() {
    _heavyOpsInflight++;
  }

  void endHeavyOp() {
    if (_heavyOpsInflight > 0) _heavyOpsInflight--;
  }

  // Bookkeeping for the [ModeSwitch] timing line (v1.11 batch 3): how many
  // thumbnails found their decoded image in the cache, how many had to issue a
  // request, and how many requests were issued in total.
  int _issued = 0;
  int _hits = 0;
  int _misses = 0;
  int _resolved = 0;

  /// Snapshot of the counters, for a caller that measures a window.
  ThumbnailCounters get counters => ThumbnailCounters(
    issued: _issued,
    hits: _hits,
    misses: _misses,
    resolved: _resolved,
  );

  /// A thumbnail found its decoded image in the image cache.
  ///
  /// [key] is the card-slot identity (`<recordId>|<mediaId>`) when the caller
  /// knows it. While a scroll-to-top probe with a first-screen key set is
  /// running, only keys of that set count towards the probe — the old
  /// behaviour counted every request issued anywhere in the app (build 139).
  void noteCacheHit({String? key}) {
    _hits++;
    if (_scrollTopWatch != null && _scrollTopCounts(key)) {
      _scrollTopHits++;
      _scrollTopPending++;
    }
    if (_dragSettleWatch != null) {
      _dragSettleMemHits++;
      _dragSettleFirstMs ??= _dragSettleWatch!.elapsedMilliseconds;
    }
    notifyListeners();
  }

  /// A thumbnail had to issue a native request. See [noteCacheHit] for [key].
  void noteCacheMiss({String? key}) {
    _misses++;
    if (_scrollTopWatch != null && _scrollTopCounts(key)) {
      _scrollTopMisses++;
      _scrollTopPending++;
    }
    if (_dragSettleWatch != null) {
      _dragSettleMisses++;
      _dragSettlePending++;
    }
    notifyListeners();
  }

  /// Whether a cache note with [key] belongs to the running scroll-to-top
  /// probe. Without a key set (old callers, tests) everything counts.
  bool _scrollTopCounts(String? key) {
    final keys = _scrollTopKeys;
    if (keys == null) return true;
    return key != null && keys.contains(key);
  }

  // Scroll-to-top probe (build 138): one line per tap on the back-to-top
  // button,
  //
  //   [PERF] scroll_top first_screen_ms=<n> cache_hit=<n>/<n>
  //
  // first_screen_ms runs from the tap to the last first frame of the
  // thumbnails the cards requested on the way (or to the deadline, with the
  // count that never arrived). cache_hit counts those thumbnails that found
  // their decoded image already in the image cache, over all of them.
  Stopwatch? _scrollTopWatch;
  int _scrollTopHits = 0;
  int _scrollTopMisses = 0;
  int _scrollTopPending = 0;
  bool _scrollTopSettled = false;
  Timer? _scrollTopDeadline;

  /// Card-slot keys of the first screen for the running probe, when the page
  /// could compute them. Null keeps the old count-everything behaviour.
  Set<String>? _scrollTopKeys;

  /// A thumbnail that never answers must not keep the line from appearing.
  static const Duration scrollTopDeadline = Duration(seconds: 5);

  // Scrollbar drag-settle probe (build 144):
  //   [PERF] drag_settle visible=<n> mem_hit=<n> first_ms=<n> all_ms=<n>
  Stopwatch? _dragSettleWatch;
  int _dragSettleMemHits = 0;
  int _dragSettleMisses = 0;
  int _dragSettlePending = 0;
  int? _dragSettleFirstMs;
  bool _dragSettleReleased = false;
  Timer? _dragSettleDeadline;

  void dragSettleStarted() {
    _dragSettleDeadline?.cancel();
    _dragSettleWatch = Stopwatch()..start();
    _dragSettleMemHits = 0;
    _dragSettleMisses = 0;
    _dragSettlePending = 0;
    _dragSettleFirstMs = null;
    _dragSettleReleased = false;
    _dragSettleDeadline = Timer(scrollTopDeadline, _closeDragSettle);
  }

  void dragSettleWindowReleased() {
    if (_dragSettleWatch == null) return;
    _dragSettleReleased = true;
    _maybeCloseDragSettle();
  }

  void _maybeCloseDragSettle() {
    if (!_dragSettleReleased || _dragSettlePending > 0) return;
    _closeDragSettle();
  }

  void _closeDragSettle() {
    final watch = _dragSettleWatch;
    if (watch == null) return;
    _dragSettleWatch = null;
    _dragSettleDeadline?.cancel();
    _dragSettleDeadline = null;
    final allMs = watch.elapsedMilliseconds;
    final firstMs = _dragSettleFirstMs ?? allMs;
    final visible = _dragSettleMemHits + _dragSettleMisses;
    unawaited(
      DevLog.write(
        'PERF',
        'drag_settle visible=$visible '
            'mem_hit=$_dragSettleMemHits '
            'first_ms=$firstMs '
            'all_ms=$allMs',
      ),
    );
  }

  /// True while a scroll to the top is being measured.
  bool get scrollTopMeasuring => _scrollTopWatch != null;

  /// True while the running probe only counts its first-screen key set.
  bool get scrollTopKeysActive => _scrollTopWatch != null && _scrollTopKeys != null;

  /// True while a scroll-to-top probe is active and [key] belongs to its
  /// first-screen key set.
  bool isFirstScreenKey(String? key) =>
      _scrollTopWatch != null && _scrollTopCounts(key);

  /// Emits one `[PERF] first_screen_item` line for a card in the first screen
  /// after scroll-to-top.
  void logFirstScreenItem({
    required String keyHash,
    required String size,
    required bool memHit,
    required bool diskHit,
    required int queuePos,
    required int waitMs,
    required int decodeMs,
    required String path,
  }) {
    unawaited(
      DevLog.write(
        'PERF',
        '[PERF] first_screen_item '
            'key=$keyHash '
            'size=$size '
            'mem_hit=${memHit ? 'y' : 'n'} '
            'disk_hit=${diskHit ? 'y' : 'n'} '
            'queue_pos=$queuePos '
            'wait_ms=$waitMs '
            'decode_ms=$decodeMs '
            'path=$path',
      ),
    );
  }

  /// The back-to-top button was tapped. [firstScreenKeys] are the card slots
  /// of the first screen (`<recordId>|<mediaId>`); when given, cache_hit and
  /// pending only cover those, not every request issued on the way (build
  /// 139).
  void scrollTopStarted([Set<String>? firstScreenKeys]) {
    _scrollTopDeadline?.cancel();
    _scrollTopWatch = Stopwatch()..start();
    _scrollTopKeys = firstScreenKeys;
    _scrollTopHits = 0;
    _scrollTopMisses = 0;
    _scrollTopPending = 0;
    _scrollTopSettled = false;
    _scrollTopDeadline = Timer(scrollTopDeadline, _closeScrollTop);
  }

  /// The scroll reached the top; every thumbnail of the first screen has been
  /// requested by now.
  void scrollTopSettled() {
    if (_scrollTopWatch == null) return;
    _scrollTopSettled = true;
    _maybeCloseScrollTop();
  }

  void _maybeCloseScrollTop() {
    if (!_scrollTopSettled || _scrollTopPending > 0) return;
    _closeScrollTop();
  }

  void _closeScrollTop() {
    final watch = _scrollTopWatch;
    if (watch == null) return;
    _scrollTopWatch = null;
    _scrollTopKeys = null;
    _scrollTopDeadline?.cancel();
    _scrollTopDeadline = null;
    unawaited(
      DevLog.write(
        'PERF',
        '[PERF] scroll_top first_screen_ms=${watch.elapsedMilliseconds} '
            'cache_hit=$_scrollTopHits/${_scrollTopHits + _scrollTopMisses} '
            'pending=$_scrollTopPending',
      ),
    );
  }

  @visibleForTesting
  int get successes => _totalOk;
  @visibleForTesting
  int get queueTimeouts => _totalQueueTimeouts;
  @visibleForTesting
  int get systemTimeouts => _totalSystemTimeouts;
  @visibleForTesting
  int get decodeErrors => _totalDecodeErrors;

  /// Registers a request that is about to be issued.
  ///
  /// [countKey] is the card-slot identity used to decide whether this request
  /// belongs to the running scroll-to-top probe's first-screen key set; the
  /// logged [key] stays the thumbnail identity.
  ThumbnailRequest begin(String key, {String? countKey}) {
    final request = ThumbnailRequest._(
      _nextId++,
      key,
      DateTime.now(),
      _open.length + 1,
    );
    request.countsForScrollTop =
        _scrollTopWatch != null && _scrollTopCounts(countKey);
    request.countsForDragSettle = _dragSettleWatch != null;
    _open[request.id] = request;
    _issued++;
    if (_open.length > _maxInflight) _maxInflight = _open.length;
    _timer ??= Timer.periodic(window, (_) => _flushWindow());
    notifyListeners();
    return request;
  }

  /// A frame arrived.
  void succeeded(ThumbnailRequest? request) {
    if (request == null) return;
    final elapsed = _resolve(request);
    if (elapsed == null) return;
    _ok++;
    _totalOk++;
    _account(elapsed, log: 'event=local_decode_ok');
    _afterChange();
  }

  /// The provider reported an error (a decode failure, not a timeout).
  void failed(ThumbnailRequest? request, {String reason = 'decode'}) {
    if (request == null) return;
    final elapsed = _resolve(request);
    if (elapsed == null) return;
    _decodeErrors++;
    _totalDecodeErrors++;
    _account(
      elapsed,
      log:
          'event=local_decode_failed '
          'kind=${_kindOf(request.key)} reason=$reason key=${DevLog.shortHash(request.key)}',
    );
    _afterChange();
  }

  /// The widget's own deadline expired before a frame arrived.
  ///
  /// [timeout] is the deadline that expired, used only to report how far over
  /// the request is when it finally gives up.
  void timedOut(ThumbnailRequest? request, {Duration? timeout}) {
    if (request == null) return;
    final now = DateTime.now();
    final older = _open.values.where((other) => other.id < request.id).length;
    var oldest = 0;
    for (final other in _open.values) {
      final age = now.difference(other.issuedAt).inMilliseconds;
      if (age > oldest) oldest = age;
    }
    // Queued means: this request was already waiting behind others the moment
    // it was issued. Requests of a flooded batch all time out in the same
    // sweep, so "is somebody else still open right now" cannot be the test.
    final queued = request.concurrentAtIssue > 1;
    final elapsed = _resolve(request);
    if (elapsed == null) return;

    if (queued) {
      _queueTimeouts++;
      _totalQueueTimeouts++;
    } else {
      _systemTimeouts++;
      _totalSystemTimeouts++;
    }
    _account(
      elapsed,
      log:
          'event=local_decode_failed '
          'kind=${_kindOf(request.key)} '
          'reason=${queued ? 'queue_timeout' : 'system_timeout'} '
          'key=${DevLog.shortHash(request.key)} '
          'timeout_ms=${timeout?.inMilliseconds ?? 0} '
          'older_unresolved=$older '
          'concurrent_at_issue=${request.concurrentAtIssue} '
          'oldest_unresolved_ms=$oldest',
    );
    _afterChange();
  }

  @visibleForTesting
  void resetForTesting() {
    _open.clear();
    _nextId = 1;
    _timer?.cancel();
    _timer = null;
    _ok = 0;
    _decodeErrors = 0;
    _queueTimeouts = 0;
    _systemTimeouts = 0;
    _totalMs = 0;
    _completed = 0;
    _maxMs = 0;
    _maxInflight = 0;
    _totalOk = 0;
    _totalDecodeErrors = 0;
    _totalQueueTimeouts = 0;
    _totalSystemTimeouts = 0;
    _issued = 0;
    _hits = 0;
    _misses = 0;
    _resolved = 0;
    _scrollTopDeadline?.cancel();
    _scrollTopDeadline = null;
    _scrollTopWatch = null;
    _scrollTopKeys = null;
    _scrollTopPending = 0;
    _dragSettleDeadline?.cancel();
    _dragSettleDeadline = null;
    _dragSettleWatch = null;
    _dragSettleMemHits = 0;
    _dragSettleMisses = 0;
    _dragSettlePending = 0;
    _dragSettleFirstMs = null;
    _dragSettleReleased = false;
    _heavyOpsInflight = 0;
  }

  /// Frees a request without recording an outcome (e.g. the card scrolled
  /// away or was rebuilt).
  void abandon(ThumbnailRequest? request) {
    if (request == null) return;
    if (_open.remove(request.id) != null) {
      _resolved++;
      if (request.countsForScrollTop) _scrollTopClosed();
      if (request.countsForDragSettle) _dragSettleClosed(resolvedFrame: false);
      _afterChange();
    }
  }

  Duration? _resolve(ThumbnailRequest request) {
    if (_open.remove(request.id) == null) return null;
    _resolved++;
    if (request.countsForScrollTop) _scrollTopClosed();
    if (request.countsForDragSettle) _dragSettleClosed(resolvedFrame: true);
    return DateTime.now().difference(request.issuedAt);
  }

  void _dragSettleClosed({required bool resolvedFrame}) {
    final watch = _dragSettleWatch;
    if (watch == null) return;
    if (resolvedFrame) {
      _dragSettleFirstMs ??= watch.elapsedMilliseconds;
    }
    if (_dragSettlePending > 0) {
      _dragSettlePending--;
    }
    _maybeCloseDragSettle();
  }

  /// A request of the scroll-to-top probe ended (frame, failure, timeout or
  /// card gone), so it no longer holds the line back.
  void _scrollTopClosed() {
    if (_scrollTopWatch == null || _scrollTopPending <= 0) return;
    _scrollTopPending--;
    _maybeCloseScrollTop();
  }

  /// Keeps the periodic timer alive only while something is in flight, so the
  /// diagnostics never leave a timer behind (and never outlive the app's own
  /// idle state). A burst that ends before the window closes is summarised
  /// right here — that is the case build 49 dropped on the floor.
  void _afterChange() {
    notifyListeners();
    if (_open.isNotEmpty) return;
    _flushWindow();
  }

  void _account(Duration elapsed, {required String log}) {
    final ms = elapsed.inMilliseconds;
    _totalMs += ms;
    _completed++;
    if (ms > _maxMs) _maxMs = ms;
    if (log.isNotEmpty) {
      unawaited(
        DevLog.write('ThumbLoad', '$log waited_ms=$ms inflight=$inflight'),
      );
    }
  }

  /// Emits the summary line and resets the window counters.
  void _flushWindow() {
    final idle = _open.isEmpty;
    if (_completed > 0 || !idle) {
      final average = _completed == 0 ? 0 : _totalMs ~/ _completed;
      unawaited(
        DevLog.write(
          'ThumbStat',
          'window_s=${window.inSeconds} ok=$_ok '
              'timeout=${_queueTimeouts + _systemTimeouts} '
              'queue=$_queueTimeouts system=$_systemTimeouts '
              'decode_fail=$_decodeErrors avg_ms=$average max_ms=$_maxMs '
              'max_inflight=$_maxInflight inflight=$inflight '
              'heavy_ops_inflight=$_heavyOpsInflight',
        ),
      );
      _ok = 0;
      _decodeErrors = 0;
      _queueTimeouts = 0;
      _systemTimeouts = 0;
      _totalMs = 0;
      _completed = 0;
      _maxMs = 0;
      _maxInflight = 0;
    }
    if (idle) {
      _timer?.cancel();
      _timer = null;
    }
  }

  static String _kindOf(String key) =>
      key.contains('/original/') ? 'original' : 'thumb';
}
