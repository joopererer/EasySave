import 'package:flutter/foundation.dart';

/// Public view of a host that takes visibility reports, so a caller can drive
/// admission without knowing the (private) State class behind the widget.
abstract class VisibilityAdmissionHost {
  /// Reports that the host's card entered ([visible] true) or left the visible
  /// area; leaving cancels every load that has not started yet.
  void setVisibleAdmission(bool visible);
}

/// Visibility-based admission for work a card only needs while it can be seen
/// (build 139).
///
/// A native thumbnail call cannot be cancelled once issued, so the only real
/// cancellation point is *before* the request starts. A host that mixes this
/// in reports when its card leaves the visible area; work requested while the
/// card is off-screen is queued instead of started, and the queue is dropped
/// when the card goes off-screen again or leaves the tree — that is the
/// cancellation. A card that comes back starts everything it owes at once, so
/// visible cards are never made to wait behind off-screen ones.
///
/// A host that never reports visibility stays admitted: nothing changes for
/// callers that do not opt in.
mixin VisibilityAwareAdmissionMixin {
  final List<VoidCallback> _deferredAdmission = <VoidCallback>[];
  bool _admissionNotified = false;
  bool _offscreenPending = false;

  /// True once the host has reported visibility at least once. Before that
  /// the card is treated as visible and work starts immediately — the mount
  /// contract of existing callers.
  bool get admissionIsEnabled => _admissionNotified;

  /// True while the card may start deferred work.
  bool get admissionIsAdmitted => !_offscreenPending;

  /// True when work was owed while the card was off-screen; the host clears
  /// this by running the work once the card is admitted again.
  bool get admissionHasOffscreenPending => _offscreenPending;

  set admissionHasOffscreenPending(bool value) => _offscreenPending = value;

  /// Number of callbacks waiting for admission (diagnostics and tests).
  int get countAdmissionQueued => _deferredAdmission.length;

  /// The host reports that its card entered ([visible] true) or left the
  /// visible area. Leaving drops every queued callback: a request that never
  /// started is cancelled here. Entering runs what the card owes, in the
  /// order it was asked for.
  void admissionNoteVisibility(bool visible) {
    _admissionNotified = true;
    if (visible) {
      _offscreenPending = false;
      if (_deferredAdmission.isEmpty) return;
      final queued = List<VoidCallback>.of(_deferredAdmission);
      _deferredAdmission.clear();
      for (final callback in queued) {
        callback();
      }
      return;
    }
    _offscreenPending = true;
    admissionRevoke();
  }

  /// Runs [callback] now when admitted; otherwise queues it until the card is
  /// admitted again.
  void admissionRequestStart(VoidCallback callback) {
    if (admissionIsAdmitted) {
      callback();
      return;
    }
    _deferredAdmission.add(callback);
  }

  /// Drops every queued callback: the card left the visible area or the tree,
  /// so none of the work it asked for may still start.
  void admissionRevoke() {
    _deferredAdmission.clear();
  }
}
