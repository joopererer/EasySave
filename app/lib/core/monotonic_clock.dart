import 'dart:math' show max;

import 'package:flutter/foundation.dart' show visibleForTesting;

/// Epoch microseconds ordered within this isolate, including repeated clock ticks.
abstract final class MonotonicClock {
  static int _last = 0;
  static int Function()? _readForTesting;

  static int nowMicros() {
    final now =
        _readForTesting?.call() ?? DateTime.now().microsecondsSinceEpoch;
    return _last = max(now, _last + 1);
  }

  @visibleForTesting
  static void setClockForTesting(int Function()? read) {
    _readForTesting = read;
    _last = 0;
  }
}
