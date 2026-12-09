import 'dart:async';

import 'package:flutter/foundation.dart';

/// Priority-aware Dart-side scheduler for local gallery thumbnail decodes
/// (`VerifiedAssetImage` -> `AssetEntityImageProvider` -> `photo_manager`).
///
/// Without a Dart-side queue, scrolling a large list floods `photo_manager`'s
/// native FIFO thread pool with 50–100+ unthrottled requests, causing
/// `scroll_top` first-screen thumbnails to wait behind stale off-screen work.
///
/// * Normal requests are capped at [normalMaxConcurrent] (4) so the native
///   pool is never saturated, and queued jobs whose cards leave the viewport
///   or dispose are cancelled before ever entering `photo_manager`.
/// * High-priority requests (`preloadFirstScreen` and `scroll_top` first-screen
///   cards) jump ahead of all normal requests and may use up to
///   [highMaxConcurrent] (6) slots so 2 fast-lane slots remain available even
///   when 4 normal native calls are in flight.
class LocalThumbnailQueue {
  LocalThumbnailQueue();

  static final LocalThumbnailQueue instance = LocalThumbnailQueue();

  static const int normalMaxConcurrent = 4;
  static const int highMaxConcurrent = 6;

  final List<LocalThumbJobHandle> _highQueue = <LocalThumbJobHandle>[];
  final List<LocalThumbJobHandle> _normalQueue = <LocalThumbJobHandle>[];
  int _inFlight = 0;

  /// True while the user is dragging the fast scrollbar or within the 150ms
  /// settle window afterwards. During this window no new native thumbnail
  /// requests are issued; cards show cached images or visible placeholders.
  final ValueNotifier<bool> dragSuppressed = ValueNotifier<bool>(false);
  Timer? _settleTimer;
  bool _scrollActive = false;

  bool get isDragSuppressed => dragSuppressed.value;
  bool get isScrollActive => _scrollActive;

  void setScrollActive(bool active) {
    _scrollActive = active;
  }

  bool get isBusyForHeavyOp =>
      isDragSuppressed ||
      _scrollActive ||
      _highQueue.isNotEmpty;

  /// Waits briefly for active scrolling, scrollbar dragging, or high-priority
  /// first-screen thumbnail decodes to settle before launching heavy
  /// `photo_manager` scans.
  Future<void> waitUntilIdleForHeavyOp({
    Duration maxWait = const Duration(milliseconds: 1500),
  }) async {
    if (!isBusyForHeavyOp) return;
    final deadline = DateTime.now().add(maxWait);
    while (isBusyForHeavyOp && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  }

  int get inFlight => _inFlight;
  int get highQueued => _highQueue.length;
  int get normalQueued => _normalQueue.length;

  /// Updates scrollbar-drag suppression. Starting a drag immediately drops
  /// queued normal jobs; ending a drag waits [settleDelay] (default 150ms)
  /// before allowing visible cards to resume in the high-priority lane.
  void setScrollDragActive(
    bool active, {
    Duration settleDelay = const Duration(milliseconds: 150),
  }) {
    _settleTimer?.cancel();
    _settleTimer = null;
    if (active) {
      for (final job in _normalQueue) {
        job._cancelled = true;
        job._completed = true;
      }
      _normalQueue.clear();
      dragSuppressed.value = true;
      return;
    }
    if (settleDelay <= Duration.zero) {
      dragSuppressed.value = false;
      return;
    }
    _settleTimer = Timer(settleDelay, () {
      _settleTimer = null;
      dragSuppressed.value = false;
    });
  }

  /// Enqueues a thumbnail decode job and returns a handle to complete or
  /// cancel it.
  LocalThumbJobHandle enqueue({
    required bool highPriority,
    required void Function(int queuePos, int waitMs) onStart,
  }) {
    final queuePos = highPriority
        ? _highQueue.length + 1
        : _highQueue.length + _normalQueue.length + 1;
    final handle = LocalThumbJobHandle._(
      queue: this,
      highPriority: highPriority,
      enqueuedAt: DateTime.now(),
      queuePos: queuePos,
      onStart: onStart,
    );
    if (highPriority) {
      _highQueue.add(handle);
    } else {
      _normalQueue.add(handle);
    }
    _pump();
    return handle;
  }

  void _pump() {
    while (true) {
      LocalThumbJobHandle? next;
      if (_highQueue.isNotEmpty && _inFlight < highMaxConcurrent) {
        next = _highQueue.removeAt(0);
      } else if (_normalQueue.isNotEmpty && _inFlight < normalMaxConcurrent) {
        next = _normalQueue.removeAt(0);
      } else {
        break;
      }
      if (next._cancelled || next._completed) continue;
      next._started = true;
      _inFlight++;
      final waitMs = DateTime.now().difference(next.enqueuedAt).inMilliseconds;
      next._onStart(next.queuePos, waitMs);
    }
  }

  void _finish(LocalThumbJobHandle handle) {
    if (handle._completed) return;
    handle._completed = true;
    if (handle._started) {
      if (_inFlight > 0) _inFlight--;
      scheduleMicrotask(_pump);
    } else {
      _highQueue.remove(handle);
      _normalQueue.remove(handle);
    }
  }

  @visibleForTesting
  void resetForTesting() {
    _settleTimer?.cancel();
    _settleTimer = null;
    dragSuppressed.value = false;
    _highQueue.clear();
    _normalQueue.clear();
    _inFlight = 0;
  }
}

class LocalThumbJobHandle {
  LocalThumbJobHandle._({
    required LocalThumbnailQueue queue,
    required this.highPriority,
    required this.enqueuedAt,
    required this.queuePos,
    required void Function(int queuePos, int waitMs) onStart,
  })  : _queue = queue,
        _onStart = onStart;

  final LocalThumbnailQueue _queue;
  final bool highPriority;
  final DateTime enqueuedAt;
  final int queuePos;
  final void Function(int queuePos, int waitMs) _onStart;

  bool _started = false;
  bool _completed = false;
  bool _cancelled = false;

  /// Marks the decode as finished (frame arrived, errored, or timed out),
  /// releasing its concurrency slot. Safe to call multiple times.
  void complete() => _queue._finish(this);

  /// Cancels the job if still queued, or releases its slot if already started.
  /// Safe to call multiple times.
  void cancel() {
    _cancelled = true;
    _queue._finish(this);
  }
}
