import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:photo_manager_image_provider/photo_manager_image_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../core/dev_log.dart';
import '../services/frame_timing_log.dart';
import '../services/local_thumbnail_queue.dart';
import '../services/local_thumbnail_tiers.dart';
import '../services/thumbnail_diagnostics.dart';
import '../services/verified_media.dart';
import '../services/viewport_admission.dart';
import '../theme/app_theme.dart';

/// How long one local thumbnail may take before the card draws its fallback.
///
/// Per widget on purpose: a photo_manager call cannot be cancelled from Dart,
/// so waiting is all a timeout can stop. Every item owns its own deadline, and
/// nothing is shared between them — one file that never answers must not hold
/// a slot another file would otherwise use.
const Duration kLocalThumbnailTimeout = Duration(seconds: 5);

class VerifiedAssetImage extends StatefulWidget {
  const VerifiedAssetImage(
    this.asset, {
    super.key,
    required this.fallback,
    this.placeholder,
    this.isOriginal = false,
    this.thumbnailSize = LocalThumbnailTiers.medium,
    this.fit,
    this.width,
    this.height,
    this.verifyExistence,
    this.onFrame,
    this.onFailed,
    this.diagnosticsKey,
  });
  final AssetEntity asset;
  final Widget fallback;
  final Widget? placeholder;
  final bool isOriginal;
  final ThumbnailSize thumbnailSize;
  final BoxFit? fit;
  final double? width, height;
  final Future<bool> Function(String)? verifyExistence;

  /// Identity of the card slot this image fills (`<recordId>|<mediaId>`),
  /// used by the scroll-to-top probe to count cache hits of the first screen
  /// only (build 139). Measurement only: null keeps the old whole-window
  /// counting.
  final String? diagnosticsKey;

  /// Called once, when the first frame of this thumbnail has painted (v1.11
  /// batch 3). Measurement only: it never changes what the widget draws.
  final VoidCallback? onFrame;

  /// Called when this widget can no longer produce a frame — a decode error, a
  /// deadline that expired, or a file the album no longer holds. The viewer uses
  /// it to keep its placeholder on screen instead of hiding it behind an empty
  /// full-resolution layer (v1.11 batch 3). The widget's own fallback and
  /// timeout behaviour is unchanged.
  final VoidCallback? onFailed;

  /// Test seam for the existence check of an asset.
  @visibleForTesting
  static Future<bool> Function(String id)? existenceForTesting;

  /// Test seam for the decoded image of an asset.
  @visibleForTesting
  static ImageProvider Function(
    AssetEntity asset,
    bool isOriginal,
    ThumbnailSize size,
  )?
  providerForTesting;

  /// Delay before retrying an unanswered or failed local thumbnail (v1.12
  /// build 75). Shortened in build 139: a timed-out first-screen thumbnail
  /// must not stay a blank box for 20s while the user is looking at it.
  @visibleForTesting
  static Duration lateRetryDelay = const Duration(seconds: 2);

  /// How long a local thumbnail decode failure is remembered per `(mediaId, modified)`
  /// so cards fall back directly to cached/network covers without flickering or
  /// retrying native thumbnail decode on every rebuild.
  @visibleForTesting
  static Duration thumbFailureTtl = const Duration(hours: 24);

  /// Clock seam for local thumbnail failure TTL tests.
  @visibleForTesting
  static DateTime Function() clockForTesting = DateTime.now;

  /// Test seam for native `MediaMetadataRetriever` video frame extraction.
  @visibleForTesting
  static Future<String?> Function(AssetEntity asset, int maxSize)?
  extractVideoThumbForTesting;

  static const _mediaChannel = MethodChannel('easysave/media');
  static const _thumbFailPrefsKey = 'local_thumb_failed_v1';
  static final Map<String, DateTime> _localThumbFailures = {};
  static final Map<String, String> _extractedVideoThumbs = {};
  static final Map<String, Future<String?>> _inFlightVideoExtracts = {};
  static bool _prefsHydrated = false;

  static int _safeModified(AssetEntity asset) {
    try {
      return asset.modifiedDateSecond ?? 0;
    } catch (_) {
      return 0;
    }
  }

  /// Cache key binding a thumbnail decision to both MediaStore ID and
  /// modification time so replacing or re-downloading the asset invalidates it.
  static String thumbCacheKey(AssetEntity asset) =>
      '${asset.id}|${_safeModified(asset)}';

  static void _ensurePrefsHydrated() {
    if (_prefsHydrated) return;
    _prefsHydrated = true;
    unawaited(_hydrateThumbFailuresFromPrefs());
  }

  static Future<void> _hydrateThumbFailuresFromPrefs() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_thumbFailPrefsKey);
      if (raw == null || raw.isEmpty) return;
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return;
      final now = clockForTesting();
      for (final entry in decoded.entries) {
        final key = entry.key?.toString() ?? '';
        final ms = entry.value is num ? (entry.value as num).toInt() : 0;
        if (key.isEmpty || ms <= 0) continue;
        final ts = DateTime.fromMillisecondsSinceEpoch(ms);
        if (now.difference(ts) < thumbFailureTtl) {
          _localThumbFailures.putIfAbsent(key, () => ts);
        }
      }
    } catch (_) {
      // Best-effort persistence only.
    }
  }

  static Future<void> _persistThumbFailures() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final now = clockForTesting();
      final trimmed = <String, int>{};
      for (final entry in _localThumbFailures.entries) {
        if (now.difference(entry.value) < thumbFailureTtl) {
          trimmed[entry.key] = entry.value.millisecondsSinceEpoch;
        }
      }
      if (trimmed.length > 500) {
        final keep = trimmed.entries.toList()
          ..sort((a, b) => a.value.compareTo(b.value));
        final cut = keep.sublist(keep.length - 500);
        trimmed
          ..clear()
          ..addEntries(cut);
      }
      await prefs.setString(_thumbFailPrefsKey, jsonEncode(trimmed));
    } catch (_) {
      // Best-effort persistence only.
    }
  }

  /// Returns true if local thumbnail decoding for [asset] already failed
  /// within [thumbFailureTtl].
  static bool isLocalThumbFailed(AssetEntity asset) {
    _ensurePrefsHydrated();
    final key = thumbCacheKey(asset);
    final ts = _localThumbFailures[key];
    if (ts == null) return false;
    if (clockForTesting().difference(ts) >= thumbFailureTtl) {
      _localThumbFailures.remove(key);
      return false;
    }
    return true;
  }

  /// Records that local thumbnail decoding (and video fallback, if applicable)
  /// failed for [asset] so subsequent builds immediately render fallback.
  static void recordLocalThumbFailure(AssetEntity asset) {
    final key = thumbCacheKey(asset);
    _localThumbFailures[key] = clockForTesting();
    unawaited(_persistThumbFailures());
  }

  /// Clears remembered local thumbnail failures for [mediaId].
  static void clearLocalThumbFailureForMediaId(String mediaId) {
    final prefix = '$mediaId|';
    _localThumbFailures.removeWhere((k, _) => k.startsWith(prefix));
    _extractedVideoThumbs.removeWhere((k, _) => k.startsWith(prefix));
  }

  static String? extractedVideoThumbPath(AssetEntity asset) {
    final path = _extractedVideoThumbs[thumbCacheKey(asset)];
    if (path == null || path.isEmpty) return null;
    if (extractVideoThumbForTesting == null && !File(path).existsSync()) {
      _extractedVideoThumbs.remove(thumbCacheKey(asset));
      return null;
    }
    return path;
  }

  static Future<String?> _extractVideoThumbOnce(
    AssetEntity asset,
    int maxSize,
  ) {
    final key = thumbCacheKey(asset);
    final cached = extractedVideoThumbPath(asset);
    if (cached != null) return Future.value(cached);
    final existing = _inFlightVideoExtracts[key];
    if (existing != null) return existing;
    final future = () async {
      try {
        final path = await (extractVideoThumbForTesting != null
            ? extractVideoThumbForTesting!(asset, maxSize)
            : _mediaChannel
                  .invokeMethod<String>('extractVideoThumb', {
                    'mediaId': asset.id,
                    'maxSize': maxSize,
                    'modifiedSec': _safeModified(asset),
                  })
                  .timeout(const Duration(seconds: 6)));
        if (path != null && path.isNotEmpty) {
          _extractedVideoThumbs[key] = path;
          return path;
        }
      } catch (_) {
        // Extraction unavailable or failed; caller falls back to cover.
      } finally {
        _inFlightVideoExtracts.remove(key);
      }
      return null;
    }();
    _inFlightVideoExtracts[key] = future;
    return future;
  }

  /// The image provider this widget shows; the gallery keeps the same
  /// provider alive so a revisited page reuses the decoded image.
  static ImageProvider providerFor(
    AssetEntity asset, {
    bool isOriginal = false,
    ThumbnailSize thumbnailSize = LocalThumbnailTiers.medium,
  }) =>
      providerForTesting?.call(asset, isOriginal, thumbnailSize) ??
      AssetEntityImageProvider(
        asset,
        isOriginal: isOriginal,
        thumbnailSize: thumbnailSize,
      );

  /// Pre-warm the image cache for [assets] at [thumbnailSize] so the first
  /// screen is already decoded when cards mount (scroll-to-top, build 140/142).
  /// Runs concurrently in the high-priority lane of [LocalThumbnailQueue].
  static Future<void> preloadFirstScreen(
    BuildContext context,
    List<AssetEntity> assets, {
    ThumbnailSize thumbnailSize = LocalThumbnailTiers.medium,
  }) async {
    if (assets.isEmpty) return;
    final futures = <Future<void>>[];
    for (final asset in assets) {
      final provider = providerFor(asset, thumbnailSize: thumbnailSize);
      if (PaintingBinding.instance.imageCache
          .statusForKey(provider)
          .keepAlive) {
        continue;
      }
      final completer = Completer<void>();
      late final LocalThumbJobHandle handle;
      handle = LocalThumbnailQueue.instance.enqueue(
        highPriority: true,
        onStart: (_, _) async {
          try {
            if (context.mounted) {
              await precacheImage(provider, context);
            }
          } catch (_) {
            // Best-effort: a missing asset must not block the scroll.
          } finally {
            handle.complete();
            if (!completer.isCompleted) completer.complete();
          }
        },
      );
      futures.add(completer.future);
    }
    if (futures.isNotEmpty) {
      await Future.wait(futures);
    }
  }

  /// Assets confirmed present in this session; a revisited page renders
  /// at once instead of waiting for another existence check.
  static final Set<String> _knownPresent = {};

  @visibleForTesting
  static void resetKnownPresentForTesting() {
    _knownPresent.clear();
    _localThumbFailures.clear();
    _extractedVideoThumbs.clear();
    _inFlightVideoExtracts.clear();
    LocalThumbnailQueue.instance.resetForTesting();
    _prefsHydrated = false;
    thumbFailureTtl = const Duration(hours: 24);
    clockForTesting = DateTime.now;
    extractVideoThumbForTesting = null;
  }

  @override
  State<VerifiedAssetImage> createState() => _VerifiedAssetImageState();
}

class _VerifiedAssetImageState extends State<VerifiedAssetImage>
    with WidgetsBindingObserver, VisibilityAwareAdmissionMixin
    implements VisibilityAdmissionHost {
  Future<bool>? _exists;
  bool _verifiedPresent = false;
  bool _failed = false;
  bool _frameSeen = false;
  bool _timedOut = false;
  bool _lateArrived = false;
  int _retryCount = 0;
  static const int _maxRetries = 3;
  bool _videoExtractAttempted = false;
  String? _extractedVideoPath;
  Timer? _watchdog;
  Timer? _retryTimer;
  DateTime? _requestStartTime;
  DateTime? _decodeStartTime;
  ImageStream? _imageStream;
  ImageStreamListener? _streamListener;
  ImageInfo? _imageInfo;
  LocalThumbJobHandle? _thumbJob;
  bool _memHitAtStart = false;
  bool _countsForScrollTop = false;
  bool _firstScreenLogged = false;
  bool _highPriorityJob = false;
  bool _loadStarted = false;
  bool _pendingDragResume = false;
  bool _isInitialVisibleLoad = false;
  bool _streamErrorPending = false;
  bool _streamAttached = false;
  int _queuePos = 0;
  int _waitMs = 0;



  /// The list that hosts this card, watched so entering or leaving the
  /// visible area is reported for real (build 139). Null outside any list.
  ScrollPosition? _scrollPosition;
  bool _visibilitySyncScheduled = false;
  bool? _reportedVisible;

  /// Diagnostic handle for the current request (v1.11 batch 1). Bookkeeping
  /// only: it never decides what the widget draws.
  ThumbnailRequest? _request;

  String get _thumbKey =>
      '${widget.asset.id}/${widget.isOriginal ? 'original' : 'thumb'}/'
      '${widget.thumbnailSize.width}x${widget.thumbnailSize.height}';

  ImageProvider? _cachedProvider;
  ImageProvider get _provider =>
      _cachedProvider ??= VerifiedAssetImage.providerFor(
        widget.asset,
        isOriginal: widget.isOriginal,
        thumbnailSize: widget.thumbnailSize,
      );

  Future<bool> _verify() async {
    final id = widget.asset.id;
    final present =
        await (widget.verifyExistence ??
            VerifiedAssetImage.existenceForTesting ??
            mediaExists)(id);
    _verifiedPresent = present;
    if (present) {
      VerifiedAssetImage._knownPresent.add(id);
      if (_streamErrorPending && mounted) {
        _streamErrorPending = false;
        _invalidate();
      }
    } else {
      VerifiedAssetImage._knownPresent.remove(id);
    }
    return present;
  }

  bool get _hasTerminalLocalThumbState =>
      !widget.isOriginal &&
      (VerifiedAssetImage.isLocalThumbFailed(widget.asset) ||
          _extractedVideoPath != null);

  void _initLoadState({bool clearVideoExtract = false}) {
    if (clearVideoExtract) {
      _videoExtractAttempted = false;
    }
    _extractedVideoPath = widget.isOriginal
        ? null
        : VerifiedAssetImage.extractedVideoThumbPath(widget.asset);
    _verifiedPresent = false;
    _failed =
        !widget.isOriginal &&
        VerifiedAssetImage.isLocalThumbFailed(widget.asset);
    _timedOut = false;
    _frameSeen = false;
    _imageInfo = null;
    _lateArrived = false;
    _loadStarted = false;
    _pendingDragResume = false;
    _streamErrorPending = false;
    _streamAttached = false;
    _retryCount = 0;
    if (_failed) {
      _cachedProvider = null;
      _exists = Future.value(true);
      _watchdog?.cancel();
      _retryTimer?.cancel();
      _cleanupStream();
      ThumbnailDiagnostics.instance.abandon(_request);
      _request = null;
      return;
    }
    _exists = _verify();
    if (_extractedVideoPath != null) {
      _cachedProvider = null;
      _watchdog?.cancel();
      _retryTimer?.cancel();
      _cleanupStream();
      return;
    }
    _cachedProvider = VerifiedAssetImage.providerFor(
      widget.asset,
      isOriginal: widget.isOriginal,
      thumbnailSize: widget.thumbnailSize,
    );
    _ensureLoadStarted(initialVisible: false);
  }

  void _ensureLoadStarted({bool initialVisible = false}) {
    if (!mounted ||
        widget.isOriginal ||
        _failed ||
        _extractedVideoPath != null) {
      return;
    }
    if (_loadStarted) return;
    if (LocalThumbnailQueue.instance.isDragSuppressed) {
      _pendingDragResume = true;
      return;
    }
    _loadStarted = true;
    _isInitialVisibleLoad = initialVisible;
    _startWatchdog();
    _listenToStream();
  }

  void _listenToStream() {
    if (widget.isOriginal) return;
    // Off-screen cards do not start a native request: a photo_manager call
    // cannot be cancelled once issued, so the cancellation point is here —
    // the queued start is dropped when the card leaves the visible area or
    // the tree (build 139).
    admissionRequestStart(_startStreamListen);
  }

  void _startStreamListen() {
    if (!mounted || widget.isOriginal) return;
    if (LocalThumbnailQueue.instance.isDragSuppressed) {
      _pendingDragResume = true;
      _loadStarted = false;
      _watchdog?.cancel();
      ThumbnailDiagnostics.instance.abandon(_request);
      _request = null;
      return;
    }
    _cleanupStream();
    _requestStartTime = DateTime.now();
    final cacheHit = PaintingBinding.instance.imageCache
        .statusForKey(_provider)
        .keepAlive;
    _memHitAtStart = cacheHit;
    _countsForScrollTop = ThumbnailDiagnostics.instance.isFirstScreenKey(
      widget.diagnosticsKey,
    );
    if (cacheHit) {
      _queuePos = 0;
      _waitMs = 0;
      _decodeStartTime = DateTime.now();
      _highPriorityJob = false;
      _attachProviderStream();
      return;
    }
    _highPriorityJob = _countsForScrollTop || _isInitialVisibleLoad;
    _thumbJob = LocalThumbnailQueue.instance.enqueue(
      highPriority: _highPriorityJob,
      onStart: (queuePos, waitMs) {
        if (!mounted || widget.isOriginal) {
          _thumbJob?.complete();
          return;
        }
        _queuePos = queuePos;
        _waitMs = waitMs;
        _decodeStartTime = DateTime.now();
        _attachProviderStream();
      },
    );
  }

  void _attachProviderStream() {
    if (!mounted || widget.isOriginal) return;
    _streamAttached = true;
    _armWatchdogTimer();
    final stream = _provider.resolve(ImageConfiguration.empty);
    _imageStream = stream;
    _streamListener = ImageStreamListener(
      _handleImageFrame,
      onError: _handleImageError,
    );
    stream.addListener(_streamListener!);
  }

  void _cleanupStream() {
    _thumbJob?.cancel();
    _thumbJob = null;
    _streamAttached = false;
    if (_streamListener != null && _imageStream != null) {
      _imageStream!.removeListener(_streamListener!);
    }
    _streamListener = null;
    _imageStream = null;
  }

  /// Measurement only: whether the thumbnail came from memory, and whether it
  /// was decoded larger than the box it fills.
  void _noteDecoded(ImageInfo info, bool fromMemory) {
    final perf = FrameTimingLog.instance;
    perf.count(fromMemory ? 'thumb_memory' : 'thumb_loaded');
    final box = context.findRenderObject();
    if (box is! RenderBox || !box.hasSize) return;
    final dpr = View.of(context).devicePixelRatio;
    final shown = box.size.width * box.size.height * dpr * dpr;
    if (shown > 0 && info.image.width * info.image.height > shown * 1.5) {
      perf.count('thumb_oversized');
    }
  }

  void _handleImageFrame(ImageInfo info, bool synchronousCall) {
    _thumbJob?.complete();
    _thumbJob = null;
    if (!mounted) return;
    final now = DateTime.now();
    if (_countsForScrollTop && !_firstScreenLogged) {
      _firstScreenLogged = true;
      final decodeMs = _memHitAtStart || _decodeStartTime == null
          ? 0
          : now.difference(_decodeStartTime!).inMilliseconds;
      final path = _memHitAtStart
          ? 'VerifiedAssetImage->ImageCache'
          : (_highPriorityJob
                ? 'VerifiedAssetImage->LocalThumbQueue(high)'
                : 'VerifiedAssetImage->LocalThumbQueue(normal)');
      ThumbnailDiagnostics.instance.logFirstScreenItem(
        keyHash: DevLog.shortHash(_thumbKey),
        size: '${widget.thumbnailSize.width}x${widget.thumbnailSize.height}',
        memHit: _memHitAtStart,
        diskHit: false,
        queuePos: _queuePos,
        waitMs: _waitMs,
        decodeMs: decodeMs,
        path: path,
      );
    }
    if (_retryCount > 0 && _imageInfo == null) {
      unawaited(
        DevLog.write('ThumbLoad', 'event=late_retry key=${DevLog.shortHash(_thumbKey)} result=ok'),
      );
      setState(() {
        _imageInfo = info;
        _timedOut = false;
        _lateArrived = true;
        _frameSeen = true;
      });
      return;
    }
    if (_timedOut) {
      final lateMs = _requestStartTime != null
          ? now.difference(_requestStartTime!).inMilliseconds
          : 0;
      unawaited(
        DevLog.write(
          'ThumbLoad',
          'event=late_ok key=${DevLog.shortHash(_thumbKey)} late_ms=$lateMs',
        ),
      );
      _retryTimer?.cancel();
      _retryTimer = null;
      setState(() {
        _imageInfo = info;
        _timedOut = false;
        _lateArrived = true;
        _frameSeen = true;
      });
      return;
    }
    final needPaint = _imageInfo == null;
    _imageInfo = info;
    if (needPaint) _noteDecoded(info, synchronousCall);
    if (!_frameSeen) {
      _frameSeen = true;
      _watchdog?.cancel();
      ThumbnailDiagnostics.instance.succeeded(_request);
      _request = null;
      widget.onFrame?.call();
    }
    if (needPaint && !synchronousCall) {
      setState(() {});
    }
  }

  void _handleImageError(Object exception, StackTrace? stackTrace) {
    _thumbJob?.complete();
    _thumbJob = null;
    if (!mounted) return;
    if (_retryCount > 0) {
      unawaited(
        DevLog.write(
          'ThumbLoad',
          'event=late_retry key=${DevLog.shortHash(_thumbKey)} result=fail',
        ),
      );
    }
    if (_verifiedPresent) {
      _invalidate();
    } else {
      _streamErrorPending = true;
    }
  }

  void _scheduleRetry() {
    if (_hasTerminalLocalThumbState || _failed) return;
    _retryTimer?.cancel();
    _retryTimer = Timer(VerifiedAssetImage.lateRetryDelay, () {
      if (!mounted ||
          _frameSeen ||
          _imageInfo != null ||
          _retryCount >= _maxRetries ||
          _hasTerminalLocalThumbState ||
          _failed) {
        return;
      }
      // A card that timed out while off-screen retries the moment it is
      // admitted again, so the first screen never keeps a blank box after a
      // queue_timeout (build 139).
      if (!admissionIsAdmitted) admissionHasOffscreenPending = true;
      admissionRequestStart(_attemptRetry);
    });
  }

  void _attemptRetry() {
    if (!mounted ||
        _frameSeen ||
        _imageInfo != null ||
        _retryCount >= _maxRetries ||
        _hasTerminalLocalThumbState ||
        _failed) {
      return;
    }
    _retryCount++;
    _cachedProvider = null;
    _startStreamListen();
  }

  /// Starts this item's own deadline. A HEIC the platform rejects can leave the
  /// thumbnail request unanswered; after [kLocalThumbnailTimeout] the card
  /// draws its fallback (network cover or placeholder) instead of an empty box,
  /// and the item is logged. Nothing global is held: the abandoned native call
  /// keeps running and its late frame is adopted via late_ok (v1.12 build 75).
  void _startWatchdog() {
    // The request (and the deadline that watches it) only starts once the
    // card is admitted; an off-screen card neither occupies a native decode
    // slot nor counts towards inflight (build 139).
    admissionRequestStart(_startWatchdogAdmitted);
  }

  void _startWatchdogAdmitted() {
    if (!mounted) return;
    _watchdog?.cancel();
    _retryTimer?.cancel();
    ThumbnailDiagnostics.instance.abandon(_request);
    _timedOut = false;
    _frameSeen = false;
    final cached = PaintingBinding.instance.imageCache
        .statusForKey(_provider)
        .keepAlive;
    if (cached) {
      ThumbnailDiagnostics.instance.noteCacheHit(key: widget.diagnosticsKey);
    } else {
      ThumbnailDiagnostics.instance.noteCacheMiss(key: widget.diagnosticsKey);
    }
    _request = ThumbnailDiagnostics.instance.begin(
      _thumbKey,
      countKey: widget.diagnosticsKey,
    );
    _armWatchdogTimer();
  }

  void _armWatchdogTimer() {
    _watchdog?.cancel();
    final id = widget.asset.id;
    _watchdog = Timer(kLocalThumbnailTimeout, () {
      if (!mounted || _frameSeen || _failed) return;
      _timedOut = true;
      _thumbJob?.cancel();
      _thumbJob = null;
      ThumbnailDiagnostics.instance.timedOut(
        _request,
        timeout: kLocalThumbnailTimeout,
      );
      _request = null;
      if (mounted && widget.asset.id == id) setState(() {});
      widget.onFailed?.call();
      _scheduleRetry();
    });
  }

  /// Runs everything the card owes once it becomes visible again: the load
  /// that was deferred while off-screen, and the retry of a request that
  /// timed out before the card was ever admitted.
  void _admitNow() {
    if (!mounted) return;
    admissionNoteVisibility(true);
    if (!admissionHasOffscreenPending) return;
    admissionHasOffscreenPending = false;
    if (_frameSeen || _imageInfo != null || _failed) return;
    _retryTimer?.cancel();
    _retryTimer = null;
    _attemptRetry();
  }

  void _onDragSuppressedChanged() {
    if (!mounted) return;
    if (LocalThumbnailQueue.instance.isDragSuppressed) {
      if (_thumbJob != null && !_frameSeen && _imageInfo == null) {
        _thumbJob?.cancel();
        _thumbJob = null;
        _loadStarted = false;
        _pendingDragResume = true;
        _watchdog?.cancel();
        ThumbnailDiagnostics.instance.abandon(_request);
        _request = null;
      }
      return;
    }
    if (_pendingDragResume &&
        !_frameSeen &&
        _imageInfo == null &&
        !_failed &&
        !_hasTerminalLocalThumbState &&
        _isWithinViewport()) {
      _pendingDragResume = false;
      _ensureLoadStarted(initialVisible: true);
    }
  }

  /// Host hook: report that this thumbnail entered ([visible] true) or left
  /// the visible area. Leaving cancels every load that has not started yet.
  /// Production callers do not invoke it directly: [_onScrollPositionChanged]
  /// drives it from the list that hosts the card (build 139).
  @override
  void setVisibleAdmission(bool visible) {
    if (_reportedVisible == visible) return;
    _reportedVisible = visible;
    if (visible) {
      _admitNow();
      _ensureLoadStarted(initialVisible: true);
      return;
    }
    admissionNoteVisibility(false);
    _thumbJob?.cancel();
    _thumbJob = null;
  }

  /// True when the card overlaps the viewport of the list that hosts it.
  /// Outside any list the card is always visible, so a plain page keeps the
  /// mount contract and never reports admission at all.
  bool _isWithinViewport() {
    final scrollable = Scrollable.maybeOf(context);
    if (scrollable == null) return true;
    final box = context.findRenderObject();
    if (box is! RenderBox || !box.attached || !box.hasSize) return false;
    final viewportBox = scrollable.context.findRenderObject();
    if (viewportBox is! RenderBox ||
        !viewportBox.attached ||
        !viewportBox.hasSize) {
      return false;
    }
    final topLeft = box.localToGlobal(Offset.zero, ancestor: viewportBox);
    return (topLeft & box.size).overlaps(Offset.zero & viewportBox.size);
  }

  /// The list moved: re-check this card once the frame is laid out. One
  /// callback per frame per card, no matter how many scroll events arrive.
  void _onScrollPositionChanged() {
    if (!mounted) return;
    _scheduleVisibilitySync();
  }

  void _scheduleVisibilitySync() {
    if (_visibilitySyncScheduled || !mounted) return;
    _visibilitySyncScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _visibilitySyncScheduled = false;
      if (!mounted) return;
      setVisibleAdmission(_isWithinViewport());
    });
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    LocalThumbnailQueue.instance.dragSuppressed.addListener(
      _onDragSuppressedChanged,
    );
    _initLoadState(clearVideoExtract: true);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final next = Scrollable.maybeOf(context)?.position;
    if (next == null) {
      _scrollPosition?.removeListener(_onScrollPositionChanged);
      _scrollPosition = null;
      _ensureLoadStarted(initialVisible: false);
      return;
    }
    if (identical(next, _scrollPosition)) return;
    _scrollPosition?.removeListener(_onScrollPositionChanged);
    _scrollPosition = next;
    next.addListener(_onScrollPositionChanged);
    _scheduleVisibilitySync();
  }

  @override
  void dispose() {
    LocalThumbnailQueue.instance.dragSuppressed.removeListener(
      _onDragSuppressedChanged,
    );
    _scrollPosition?.removeListener(_onScrollPositionChanged);
    _scrollPosition = null;
    _watchdog?.cancel();
    _retryTimer?.cancel();
    // The card left the tree: drop every load that has not started yet —
    // this is where an off-screen card's request is cancelled (build 139).
    admissionRevoke();
    _cleanupStream();
    ThumbnailDiagnostics.instance.abandon(_request);
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      if (_hasTerminalLocalThumbState || _failed) return;
      _startWatchdog();
      _listenToStream();
      final exists = _verify();
      setState(() {
        _exists = exists;
      });
    }
  }

  @override
  void didUpdateWidget(VerifiedAssetImage old) {
    super.didUpdateWidget(old);
    if (old.asset.id != widget.asset.id ||
        VerifiedAssetImage._safeModified(old.asset) !=
            VerifiedAssetImage._safeModified(widget.asset) ||
        old.isOriginal != widget.isOriginal) {
      _retryTimer?.cancel();
      _initLoadState(clearVideoExtract: true);
      if (_scrollPosition == null) {
        _ensureLoadStarted(initialVisible: false);
      } else if (admissionIsAdmitted) {
        _ensureLoadStarted(initialVisible: _reportedVisible == true);
      }
    }
  }

  void _invalidate() {
    if (_failed) return;
    final asset = widget.asset;
    if (!widget.isOriginal &&
        asset.type == AssetType.video &&
        !_videoExtractAttempted) {
      _videoExtractAttempted = true;
      _watchdog?.cancel();
      _retryTimer?.cancel();
      _cleanupStream();
      ThumbnailDiagnostics.instance.failed(_request);
      _request = null;
      final maxSize = widget.thumbnailSize.width > widget.thumbnailSize.height
          ? widget.thumbnailSize.width
          : widget.thumbnailSize.height;
      unawaited(
        VerifiedAssetImage._extractVideoThumbOnce(asset, maxSize).then((path) {
          if (!mounted ||
              VerifiedAssetImage.thumbCacheKey(widget.asset) !=
                  VerifiedAssetImage.thumbCacheKey(asset)) {
            return;
          }
          if (path != null && path.isNotEmpty) {
            setState(() {
              _extractedVideoPath = path;
            });
            return;
          }
          VerifiedAssetImage.recordLocalThumbFailure(asset);
          setState(() {
            _failed = true;
          });
          widget.onFailed?.call();
        }),
      );
      return;
    }
    _failed = true;
    _watchdog?.cancel();
    _retryTimer?.cancel();
    _cleanupStream();
    ThumbnailDiagnostics.instance.failed(_request);
    _request = null;
    if (!widget.isOriginal) {
      VerifiedAssetImage.recordLocalThumbFailure(asset);
    } else {
      VerifiedAssetImage._knownPresent.remove(asset.id);
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && widget.asset.id == asset.id) setState(() {});
      widget.onFailed?.call();
    });
  }

  Widget _buildPlaceholder(BuildContext context) {
    if (widget.placeholder != null) {
      return widget.placeholder!;
    }
    final double? w = widget.width;
    final double? h = widget.height;
    return ColoredBox(
      color: SecondaryBg.thumbPlaceholder(context),
      child: SizedBox(
        width: w ?? (h != null ? h * 0.75 : 80),
        height: h ?? (w != null ? w / 0.75 : 80),
      ),
    );
  }

  Widget? _buildSmallCachedPreviewIfAvailable() {
    if (widget.isOriginal ||
        widget.thumbnailSize == LocalThumbnailTiers.small ||
        !LocalThumbnailQueue.instance.isDragSuppressed) {
      return null;
    }
    final smallProvider = VerifiedAssetImage.providerFor(
      widget.asset,
      isOriginal: false,
      thumbnailSize: LocalThumbnailTiers.small,
    );
    if (!PaintingBinding.instance.imageCache
        .statusForKey(smallProvider)
        .keepAlive) {
      return null;
    }
    return Image(
      image: smallProvider,
      key: ValueKey('small-preview-${widget.asset.id}'),
      fit: widget.fit,
      gaplessPlayback: true,
      width: widget.width,
      height: widget.height,
    );
  }

  /// Reports a file the album no longer holds, once the frame that draws the
  /// fallback is done (never during build).
  void _reportMissing() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      widget.onFailed?.call();
    });
  }

  @override
  Widget build(BuildContext context) {
    if (_failed ||
        (!widget.isOriginal &&
            VerifiedAssetImage.isLocalThumbFailed(widget.asset))) {
      return widget.fallback;
    }
    if (_extractedVideoPath != null) {
      return Image.file(
        File(_extractedVideoPath!),
        key: ValueKey('vthumb-${widget.asset.id}'),
        fit: widget.fit,
        gaplessPlayback: true,
        width: widget.width,
        height: widget.height,
        frameBuilder: (context, child, frame, wasSync) {
          if (frame != null && !_frameSeen) {
            _frameSeen = true;
            widget.onFrame?.call();
          }
          return child;
        },
        errorBuilder: (_, _, _) {
          VerifiedAssetImage.recordLocalThumbFailure(widget.asset);
          return widget.fallback;
        },
      );
    }
    return FutureBuilder<bool>(
      future: _exists,
      initialData: VerifiedAssetImage._knownPresent.contains(widget.asset.id)
          ? true
          : null,
      builder: (context, snapshot) {
        if (_failed) return widget.fallback;
        if (_timedOut && _imageInfo == null) return widget.fallback;
        if (snapshot.connectionState == ConnectionState.done &&
            snapshot.data != true) {
          PaintingBinding.instance.imageCache.evict(_provider);
          ThumbnailDiagnostics.instance.abandon(_request);
          _request = null;
          _reportMissing();
          return widget.fallback;
        }
        if (snapshot.data != true &&
            !PaintingBinding.instance.imageCache
                .statusForKey(_provider)
                .keepAlive) {
          return _buildSmallCachedPreviewIfAvailable() ??
              _buildPlaceholder(context);
        }
        final Widget imageWidget;
        if (_lateArrived && _imageInfo != null) {
          imageWidget = RawImage(
            key: ValueKey('raw-${widget.asset.id}'),
            image: _imageInfo!.image,
            fit: widget.fit,
            width: widget.width,
            height: widget.height,
          );
        } else if (widget.isOriginal ||
            _streamAttached ||
            _imageInfo != null ||
            PaintingBinding.instance.imageCache
                .statusForKey(_provider)
                .keepAlive) {
          imageWidget = Image(
            image: _provider,
            key: ValueKey(widget.asset.id),
            fit: widget.fit,
            gaplessPlayback: true,
            width: widget.width,
            height: widget.height,
            frameBuilder: (context, child, frame, wasSync) {
              if (frame != null && !_frameSeen) {
                _frameSeen = true;
                _watchdog?.cancel();
                ThumbnailDiagnostics.instance.succeeded(_request);
                _request = null;
                widget.onFrame?.call();
              }
              if (frame == null && !wasSync && !widget.isOriginal) {
                return _buildSmallCachedPreviewIfAvailable() ??
                    _buildPlaceholder(context);
              }
              return child;
            },
            errorBuilder: (_, _, _) {
              _invalidate();
              return widget.fallback;
            },
          );
        } else {
          imageWidget =
              _buildSmallCachedPreviewIfAvailable() ??
              _buildPlaceholder(context);
        }

        if (_lateArrived) {
          return AnimatedSwitcher(
            duration: const Duration(milliseconds: 180),
            child: KeyedSubtree(
              key: ValueKey('late-${widget.asset.id}'),
              child: imageWidget,
            ),
          );
        }
        return imageWidget;
      },
    );
  }
}
