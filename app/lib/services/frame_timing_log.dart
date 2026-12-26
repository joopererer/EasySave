import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart' show AppLifecycleListener;

import '../core/dev_log.dart';

/// Leaves one paint effect of the saved page's cards out, so that its share of
/// the raster time can be read on a real device. Developer option, never saved.
enum RasterProbe {
  normal('正常'),
  noShadow('去掉阴影'),
  noClip('去掉圆角裁剪'),
  noGradient('去掉渐变遮罩'),
  noImage('去掉图片'),
  plain('阴影、圆角、渐变都去掉');

  const RasterProbe(this.label);
  final String label;

  bool get shadow => this != noShadow && this != plain;
  bool get clip => this != noClip && this != plain;
  bool get gradient => this != noGradient && this != plain;
  bool get image => this != noImage;
}

class FrameTimingLog {
  FrameTimingLog._() {
    var last = probe.value;
    probe.addListener(() {
      unawaited(
        DevLog.write(
          'PERF',
          '[PERF] probe_change from=${last.name} to=${probe.value.name}',
        ),
      );
      last = probe.value;
    });
  }
  static final instance = FrameTimingLog._();

  final List<FrameTiming> _frames = [];
  Timer? _timer;
  int _grids = 0;
  int _cards = 0;
  int _badges = 0;

  /// Counts builds without the reporting timer, for tests (v1.15 build 139).
  bool _counting = false;

  static const _interval = Duration(seconds: 2);

  /// Work that keeps the UI thread longer than one 60 Hz frame drops a frame.
  static const _budgetUs = 16667;

  /// What the cards leave out right now.
  final ValueNotifier<RasterProbe> probe = ValueNotifier(RasterProbe.normal);

  /// What the page is doing, printed with every report.
  String Function()? scene;

  /// Everything on screen, asked for once when rastering becomes slow.
  String Function()? slowScene;

  /// Display and overlay state that only the platform knows.
  Future<Map<String, Object?>> Function()? platformScene;

  /// A window counts as slow when half of its frames raster longer than this.
  static const slowRasterMs = 12.0;

  /// Fewer frames than this say little about a window.
  static const _slowMinFrames = 10;

  bool _slowRaster = false;
  AppLifecycleListener? _lifecycle;
  final Stopwatch _sinceResume = Stopwatch();

  final Map<String, int> _counts = {};
  final Map<String, ({int n, int totalUs, int maxUs, int over})> _work = {};
  Timer? _lagTimer;
  final Stopwatch _lagWatch = Stopwatch();
  int _lags = 0;
  int _lagMaxMs = 0;

  static const _lagStep = Duration(milliseconds: 20);

  /// Counts [name] in the running window.
  void count(String name, [int by = 1]) {
    if (_countingBuilds) _counts[name] = (_counts[name] ?? 0) + by;
  }

  @visibleForTesting
  int countForTesting(String name) => _counts[name] ?? 0;

  /// Runs [action] and adds the time it holds the UI thread to [name].
  T work<T>(String name, T Function() action) {
    if (!_countingBuilds) return action();
    final watch = Stopwatch()..start();
    try {
      return action();
    } finally {
      final us = watch.elapsedMicroseconds;
      final old = _work[name] ?? (n: 0, totalUs: 0, maxUs: 0, over: 0);
      _work[name] = (
        n: old.n + 1,
        totalUs: old.totalUs + us,
        maxUs: us > old.maxUs ? us : old.maxUs,
        over: old.over + (us > _budgetUs ? 1 : 0),
      );
    }
  }

  /// A timer that should fire every [_lagStep]: when it is late, something held
  /// the thread. Dart and the Android main thread share it, so a late tick
  /// without a slow `[PERF] work` entry points at native code.
  void _onLagTick(Timer _) {
    final late = _lagWatch.elapsedMilliseconds - _lagStep.inMilliseconds;
    _lagWatch.reset();
    if (late <= 16) return;
    _lags++;
    if (late > _lagMaxMs) _lagMaxMs = late;
  }

  /// The badges whose rotating arc is running right now. Each one repaints
  /// every frame, so the count is printed with the frame timings: a high
  /// raster_p90 with card=0 reads against it.
  final Set<Object> _animatingBadges = {};

  int get animatedBadgeCount => _animatingBadges.length;

  bool isBadgeAnimating(Object badge) => _animatingBadges.contains(badge);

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
    if (!enabled) {
      _grids = _cards = _badges = 0;
      _counts.clear();
      _work.clear();
    }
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
      _timer = Timer.periodic(_interval, (_) => _report());
      _lagWatch
        ..reset()
        ..start();
      _lagTimer = Timer.periodic(_lagStep, _onLagTick);
      _slowRaster = false;
      _lifecycle = AppLifecycleListener(
        onResume: () => _sinceResume
          ..reset()
          ..start(),
      );
    } else {
      scheduler.removeTimingsCallback(_collect);
      _timer?.cancel();
      _timer = null;
      _lagTimer?.cancel();
      _lagTimer = null;
      _lagWatch.stop();
      _lifecycle?.dispose();
      _lifecycle = null;
      _sinceResume
        ..stop()
        ..reset();
      _lags = _lagMaxMs = 0;
      _frames.clear();
      _grids = _cards = _badges = 0;
      _counts.clear();
      _work.clear();
      probe.value = RasterProbe.normal;
    }
  }

  void _collect(List<FrameTiming> timings) => _frames.addAll(timings);

  void _report() {
    final rebuilds = '[PERF] rebuilds grid=$_grids card=$_cards badge=$_badges';
    _grids = _cards = _badges = 0;
    _reportWork();
    if (_frames.isEmpty) return;
    final build = _frames.map((t) => t.buildDuration.inMicroseconds).toList()
      ..sort();
    final raster = _frames.map((t) => t.rasterDuration.inMicroseconds).toList()
      ..sort();
    final n = _frames.length;
    final jank = _frames
        .where((t) => t.totalSpan.inMicroseconds > 16700)
        .length;
    // A frame can take longer than 16.7 ms from vsync to the end of its raster
    // without being dropped, so the two threads are also counted apart.
    final slowBuild = build.where((us) => us > _budgetUs).length;
    final slowRaster = raster.where((us) => us > _budgetUs).length;
    _frames.clear();
    String percentile(List<int> values, double p) =>
        (values[(n * p).ceil() - 1] / 1000).toStringAsFixed(2);
    unawaited(
      DevLog.write(
        'PERF',
        '[PERF] frames n=$n build_p50=${percentile(build, .5)} '
            'build_p90=${percentile(build, .9)} raster_p50=${percentile(raster, .5)} '
            'raster_p90=${percentile(raster, .9)} jank=$jank '
            'jank_build=$slowBuild jank_raster=$slowRaster '
            'probe=${probe.value.name} ${_scene()} '
            'animated_badges=${_animatingBadges.length}',
      ),
    );
    unawaited(DevLog.write('PERF', rebuilds));
    double ms(double p) => double.parse(percentile(raster, p));
    noteRaster(frames: n, p50: ms(.5), p90: ms(.9));
  }

  /// Records what is on screen when a window becomes slow. The following slow
  /// windows belong to the same time and are not recorded again.
  @visibleForTesting
  void noteRaster({
    required int frames,
    required double p50,
    required double p90,
  }) {
    if (frames < _slowMinFrames) return;
    final slow = p50 > slowRasterMs;
    if (slow == _slowRaster) return;
    _slowRaster = slow;
    if (slow) unawaited(_logSlowRaster(frames, p50, p90));
  }

  Future<void> _logSlowRaster(int frames, double p50, double p90) async {
    // Read before anything is awaited: the page may change meanwhile.
    final resumed = _sinceResume.isRunning
        ? '${_sinceResume.elapsedMilliseconds}'
        : 'none';
    var screen = 'cards=unknown';
    try {
      screen = slowScene?.call() ?? screen;
    } catch (_) {}
    final scene = _scene();
    final probeName = probe.value.name;
    final flutterHz = PlatformDispatcher.instance.displays.firstOrNull
        ?.refreshRate;
    Map<String, Object?> platform = const {};
    try {
      platform =
          await platformScene?.call().timeout(const Duration(seconds: 1)) ??
          platform;
    } catch (_) {}
    String flag(String key) => switch (platform[key]) {
      true => 'y',
      false => 'n',
      _ => 'unknown',
    };
    final hz = platform['refreshRate'];
    await DevLog.write(
      'PERF',
      '[PERF] slow_raster n=$frames raster_p50=$p50 raster_p90=$p90 '
          'display_hz=${hz is num ? hz.toStringAsFixed(1) : 'unknown'} '
          'flutter_hz=${flutterHz?.toStringAsFixed(1) ?? 'unknown'} '
          'since_resume_ms=$resumed bubble=${flag('bubble')} '
          'panel=${flag('panel')} $screen probe=$probeName $scene',
    );
  }

  String _scene() {
    try {
      return scene?.call() ?? 'view=none';
    } catch (_) {
      return 'view=unknown';
    }
  }

  void _reportWork() {
    if (_counts.isNotEmpty || _lags > 0) {
      final counts = [
        for (final e in _counts.entries) '${e.key}=${e.value}',
      ].join(' ');
      unawaited(
        DevLog.write(
          'PERF',
          '[PERF] counts $counts lag_over16=$_lags lag_max_ms=$_lagMaxMs',
        ),
      );
    }
    if (_work.isNotEmpty) {
      String ms(int us) => (us / 1000).toStringAsFixed(1);
      final work = [
        for (final e in _work.entries)
          '${e.key}:n=${e.value.n},total=${ms(e.value.totalUs)},'
              'max=${ms(e.value.maxUs)},over16=${e.value.over}',
      ].join(' ');
      unawaited(DevLog.write('PERF', '[PERF] work $work'));
    }
    _counts.clear();
    _work.clear();
    _lags = _lagMaxMs = 0;
  }
}
