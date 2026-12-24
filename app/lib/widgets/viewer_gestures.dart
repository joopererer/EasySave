// Gesture rules shared by the download preview and the saved viewer (build 193):
//
// - Once a second finger touches the screen, the whole gesture is a zoom until
//   every finger is lifted. It never turns the page.
// - Only a single finger, within 30 degrees of horizontal from press to lift,
//   turns the page.
// - A zoomed picture pans first. The page follows only when the finger keeps
//   sliding after the picture reached its edge.

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

/// Whether [travel] is flat enough to turn the page.
bool isPageSwipe(Offset travel) =>
    travel.dx != 0 &&
    travel.dy.abs() <= travel.dx.abs() * math.tan(math.pi / 6) + 1e-6;

/// Tracks one press-to-lift gesture of the viewer and moves its page.
class ViewerPaging {
  ViewerPaging(this.pages);

  final PageController pages;

  /// Set by the viewer: a zoomed picture owns single-finger drags.
  bool Function() isZoomed = () => false;

  /// Set by the viewer: a pull-down that already started closes the viewer.
  bool Function() isPullingDown = () => false;

  int _fingers = 0;
  bool _multiTouch = false;
  Offset _start = Offset.zero;
  Offset _last = Offset.zero;
  Drag? _drag;
  int _origin = 0;

  int get fingers => _fingers;
  bool get multiTouch => _multiTouch;
  bool get dragging => _drag != null;
  Offset get travel => _last - _start;

  void pointerDown(PointerDownEvent event) {
    _fingers++;
    if (_fingers == 1) {
      _multiTouch = false;
      _start = _last = event.position;
    } else {
      _multiTouch = true;
      cancel();
    }
  }

  void pointerMove(PointerMoveEvent event) {
    if (!_multiTouch) _last = event.position;
  }

  void pointerUp(PointerEvent event) {
    if (!_multiTouch && event is PointerUpEvent) _last = event.position;
    _fingers = math.max(0, _fingers - 1);
  }

  bool get canTurn => !_multiTouch && !isPullingDown() && isPageSwipe(travel);

  void begin() {
    if (_drag != null || !pages.hasClients) return;
    _origin = pages.page?.round() ?? 0;
    _drag = pages.position.drag(DragStartDetails(), () => _drag = null);
  }

  void update(double dx) => _drag?.update(
    DragUpdateDetails(
      globalPosition: Offset.zero,
      delta: Offset(dx, 0),
      primaryDelta: dx,
    ),
  );

  void end(double velocity) {
    final drag = _drag;
    if (drag == null) return;
    if (!canTurn) return cancel();
    _drag = null;
    drag.end(
      DragEndDetails(
        velocity: Velocity(pixelsPerSecond: Offset(velocity, 0)),
        primaryVelocity: velocity,
      ),
    );
  }

  /// The gesture turned out not to be a page turn: go back to where it began.
  void cancel() {
    final drag = _drag;
    if (drag == null) return;
    drag.cancel();
    _drag = null;
    if (!pages.hasClients) return;
    unawaited(
      pages.animateToPage(
        _origin,
        duration: const Duration(milliseconds: 200),
        curve: Curves.easeOut,
      ),
    );
  }
}

class ViewerPagingScope extends InheritedWidget {
  const ViewerPagingScope({
    super.key,
    required this.paging,
    required super.child,
  });

  final ViewerPaging paging;

  static ViewerPaging? maybeOf(BuildContext context) =>
      context.getInheritedWidgetOfExactType<ViewerPagingScope>()?.paging;

  @override
  bool updateShouldNotify(ViewerPagingScope oldWidget) =>
      paging != oldWidget.paging;
}

/// Keeps the bounce and the snapping, but leaves drags to [ViewerPageSwipe].
class ViewerPagePhysics extends BouncingScrollPhysics {
  const ViewerPagePhysics({super.parent});

  @override
  ViewerPagePhysics applyTo(ScrollPhysics? ancestor) =>
      ViewerPagePhysics(parent: buildParent(ancestor));

  @override
  bool shouldAcceptUserOffset(ScrollMetrics position) => false;
}

/// Turns the pages of the [PageView] in [child] with [ViewerPaging]'s rules.
class ViewerPageSwipe extends StatelessWidget {
  const ViewerPageSwipe({super.key, required this.paging, required this.child});

  final ViewerPaging paging;
  final Widget child;

  void _step(int delta) {
    if (!paging.pages.hasClients) return;
    unawaited(
      paging.pages.animateToPage(
        (paging.pages.page?.round() ?? 0) + delta,
        duration: const Duration(milliseconds: 250),
        curve: Curves.easeOut,
      ),
    );
  }

  @override
  Widget build(BuildContext context) => ViewerPagingScope(
    paging: paging,
    child: Semantics(
      // The page view no longer owns a drag recognizer that exposes these.
      onScrollLeft: () => _step(1),
      onScrollRight: () => _step(-1),
      child: RawGestureDetector(
        behavior: HitTestBehavior.opaque,
        gestures: {
          _PageSwipeRecognizer:
              GestureRecognizerFactoryWithHandlers<_PageSwipeRecognizer>(
                () => _PageSwipeRecognizer(paging),
                (recognizer) =>
                    recognizer.gestureSettings = MediaQuery.maybeGestureSettingsOf(
                      context,
                    ),
              ),
        },
        child: child,
      ),
    ),
  );
}

class _PageSwipeRecognizer extends OneSequenceGestureRecognizer {
  _PageSwipeRecognizer(this.paging);

  final ViewerPaging paging;
  int? _pointer;
  bool _started = false;
  Offset _origin = Offset.zero;
  Offset _last = Offset.zero;
  VelocityTracker? _velocity;

  @override
  bool isPointerAllowed(PointerDownEvent event) =>
      _pointer == null &&
      !paging.isZoomed() &&
      super.isPointerAllowed(event);

  @override
  void addAllowedPointer(PointerDownEvent event) {
    super.addAllowedPointer(event);
    _pointer = event.pointer;
    _started = false;
    _origin = _last = event.position;
    _velocity = VelocityTracker.withKind(event.kind);
  }

  @override
  void handleEvent(PointerEvent event) {
    if (event.pointer != _pointer) return;
    if (event is PointerMoveEvent) {
      _velocity!.addPosition(event.timeStamp, event.position);
      if (paging.multiTouch || paging.isPullingDown()) return _giveUp();
      if (_started) {
        paging.update(event.position.dx - _last.dx);
      } else {
        final travel = event.position - _origin;
        if (travel.dx.abs() > computeHitSlop(event.kind, gestureSettings) &&
            isPageSwipe(travel)) {
          _started = true;
          resolve(GestureDisposition.accepted);
          paging.begin();
        }
      }
      _last = event.position;
    } else if (event is PointerUpEvent) {
      if (_started) {
        final speed = _velocity!.getVelocity().pixelsPerSecond.dx;
        paging.end(
          speed.abs() < kMinFlingVelocity
              ? 0
              : speed.clamp(-kMaxFlingVelocity, kMaxFlingVelocity),
        );
      } else {
        resolve(GestureDisposition.rejected);
      }
      stopTrackingPointer(event.pointer);
    } else if (event is PointerCancelEvent) {
      _giveUp();
    }
  }

  void _giveUp() {
    final pointer = _pointer;
    if (pointer == null) return;
    if (_started) paging.cancel();
    resolve(GestureDisposition.rejected);
    // A rejection normally stopped tracking already.
    if (_pointer != null) stopTrackingPointer(pointer);
  }

  @override
  void rejectGesture(int pointer) {
    if (pointer != _pointer) return;
    if (_started) paging.cancel();
    stopTrackingPointer(pointer);
  }

  @override
  void didStopTrackingLastPointer(int pointer) {
    _pointer = null;
    _started = false;
  }

  @override
  String get debugDescription => 'viewer page swipe';
}

/// An [InteractiveViewer] that reports zooming and hands a drag that keeps
/// going past the picture's edge over to the page.
class ViewerZoom extends StatefulWidget {
  const ViewerZoom({
    super.key,
    required this.child,
    this.controller,
    this.maxScale = 4,
    this.clipBehavior = Clip.hardEdge,
    this.onZoomChanged,
    this.onInteractionStart,
  });

  final Widget child;
  final TransformationController? controller;
  final double maxScale;
  final Clip clipBehavior;
  final ValueChanged<bool>? onZoomChanged;
  final VoidCallback? onInteractionStart;

  @override
  State<ViewerZoom> createState() => _ViewerZoomState();
}

class _ViewerZoomState extends State<ViewerZoom> {
  TransformationController? _own;
  bool _zoomed = false;
  bool _turning = false;
  double _lastX = 0;
  double _past = 0;

  late final TransformationController _transform =
      widget.controller ?? (_own = TransformationController());

  @override
  void initState() {
    super.initState();
    _transform.addListener(_onTransform);
  }

  @override
  void dispose() {
    _transform.removeListener(_onTransform);
    _own?.dispose();
    final report = widget.onZoomChanged;
    if (_zoomed && report != null) {
      // A picture that comes back starts unzoomed.
      WidgetsBinding.instance.addPostFrameCallback((_) => report(false));
    }
    super.dispose();
  }

  void _onTransform() {
    final zoomed = _transform.value.getMaxScaleOnAxis() > 1.05;
    if (zoomed == _zoomed) return;
    _zoomed = zoomed;
    widget.onZoomChanged?.call(zoomed);
  }

  void _onStart(ScaleStartDetails details) {
    _lastX = _transform.value.getTranslation().x;
    _past = 0;
    _turning = false;
    widget.onInteractionStart?.call();
  }

  void _onUpdate(ScaleUpdateDetails details) {
    final paging = ViewerPagingScope.maybeOf(context);
    final x = _transform.value.getTranslation().x;
    final delta = details.focalPointDelta.dx;
    final unused = delta - (x - _lastX);
    _lastX = x;
    if (paging == null || !_zoomed) return;
    if (paging.multiTouch || details.pointerCount != 1) {
      _turning = false;
      return;
    }
    if (_turning) {
      final before = _past;
      _past += delta;
      if (before.sign != _past.sign) {
        // The finger came all the way back: the picture pans again.
        paging.cancel();
        _turning = false;
        _past = 0;
      } else {
        paging.update(delta);
      }
      return;
    }
    _past = unused.abs() > 0.5 ? _past + unused : 0;
    if (_past.abs() > kTouchSlop && paging.canTurn) {
      paging.begin();
      _turning = paging.dragging;
    }
  }

  void _onEnd(ScaleEndDetails details) {
    if (_turning) {
      ViewerPagingScope.maybeOf(context)
          ?.end(details.velocity.pixelsPerSecond.dx);
    }
    _turning = false;
    _past = 0;
  }

  @override
  Widget build(BuildContext context) => InteractiveViewer(
    transformationController: _transform,
    minScale: 1,
    maxScale: widget.maxScale,
    clipBehavior: widget.clipBehavior,
    onInteractionStart: _onStart,
    onInteractionUpdate: _onUpdate,
    onInteractionEnd: _onEnd,
    child: widget.child,
  );
}
