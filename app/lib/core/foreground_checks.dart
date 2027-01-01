import 'package:flutter/widgets.dart';

/// The checks that run when the app returns to the foreground.
///
/// A system dialog also ends with such a return. Work that opens several of
/// them holds the checks back; whatever was asked for meanwhile runs once
/// afterwards.
class ForegroundChecks {
  ForegroundChecks._();

  static int _holds = 0;
  static final Map<Object, VoidCallback> _missed = {};

  static bool get held => _holds > 0;

  /// Runs [check] now, or once after the current [hold]. One per [owner].
  static void run(Object owner, VoidCallback check) {
    if (held) {
      _missed[owner] = check;
    } else {
      check();
    }
  }

  /// Forgets the check of an [owner] that no longer exists.
  static void drop(Object owner) => _missed.remove(owner);

  static Future<T> hold<T>(Future<T> Function() action) async {
    _holds++;
    try {
      return await action();
    } finally {
      _holds--;
      if (!held) {
        final checks = _missed.values.toList();
        _missed.clear();
        final state = WidgetsBinding.instance.lifecycleState;
        // Not back yet: the return itself will run them all.
        if (state == null || state == AppLifecycleState.resumed) {
          for (final check in checks) {
            check();
          }
        }
      }
    }
  }
}
