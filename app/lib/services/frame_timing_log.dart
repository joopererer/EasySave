import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';

import '../core/dev_log.dart';

class FrameTimingLog {
  FrameTimingLog._();
  static final instance = FrameTimingLog._();

  final List<FrameTiming> _frames = [];
  Timer? _timer;
  int _grids = 0;
  int _cards = 0;
  int _badges = 0;

  /// Counts builds without the reporting timer, for tests (v1.15 build 139).
  bool _counting = false;

  /// The badges whose rotating arc is running right now. Each one repaints
  /// every frame, so the count is printed with the frame timings: a high
  /// raster_p90 with card=0 reads against it.
  final Set<Object> _animatingBadges = {};

  int get animatedBadgeCount => _animatingBadges.length;

  bool get _countingBuilds => _timer != null || _counting;

  void gridBuilt() {
    if (_countingBuilds) _grids++;
  }

  /// Called by a badge when its arc starts or stops spinning.
  void badgeAnimating(Object badge, bool animating) {
    if (animating) {
      _animatingBadges.add(badge);
    } else {
      _animatingBadges.remove(badge);
    }
  }

  void cardBuilt() {
    if (_countingBuilds) _cards++;
  }

  void badgeBuilt() {
    if (_countingBuilds) _badges++;
  }

  /// Counts grid / card / badge builds with no timer and no log line, so a
  /// test can read what a refresh rebuilt (v1.15 build 139).
  @visibleForTesting
  void setCountingForTesting(bool enabled) {
    _counting = enabled;
    if (!enabled) _grids = _cards = _badges = 0;
  }

  @visibleForTesting
  int get gridsForTesting => _grids;

  @visibleForTesting
  int get cardsForTesting => _cards;

  @visibleForTesting
  int get badgesForTesting => _badges;

  void setEnabled(bool enabled) {
    if (enabled == (_timer != null)) return;
    final scheduler = SchedulerBinding.instance;
    if (enabled) {
      scheduler.addTimingsCallback(_collect);
      _timer = Timer.periodic(const Duration(seconds: 5), (_) => _report());
    } else {
      scheduler.removeTimingsCallback(_collect);
      _timer?.cancel();
      _timer = null;
      _frames.clear();
      _grids = _cards = _badges = 0;
    }
  }

  void _collect(List<FrameTiming> timings) => _frames.addAll(timings);

  void _report() {
    final rebuilds = '[PERF] rebuilds grid=$_grids card=$_cards badge=$_badges';
    _grids = _cards = _badges = 0;
    if (_frames.isEmpty) return;
    final build = _frames.map((t) => t.buildDuration.inMicroseconds).toList()
      ..sort();
    final raster = _frames.map((t) => t.rasterDuration.inMicroseconds).toList()
      ..sort();
    final n = _frames.length;
    final jank = _frames
        .where((t) => t.totalSpan.inMicroseconds > 16700)
        .length;
    _frames.clear();
    String percentile(List<int> values, double p) =>
        (values[(n * p).ceil() - 1] / 1000).toStringAsFixed(2);
    unawaited(
      DevLog.write(
        'PERF',
        '[PERF] frames n=$n build_p50=${percentile(build, .5)} '
            'build_p90=${percentile(build, .9)} raster_p50=${percentile(raster, .5)} '
            'raster_p90=${percentile(raster, .9)} jank=$jank '
            'animated_badges=${_animatingBadges.length}',
      ),
    );
    unawaited(DevLog.write('PERF', rebuilds));
  }
}
