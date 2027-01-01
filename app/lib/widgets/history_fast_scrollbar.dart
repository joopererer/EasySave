import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../services/local_thumbnail_queue.dart';
import '../services/thumbnail_diagnostics.dart';

class HistoryFastScrollbar extends StatefulWidget {
  const HistoryFastScrollbar({
    super.key,
    required this.controller,
    required this.visibleMonth,
    required this.child,
  });

  final ScrollController controller;
  final String? Function() visibleMonth;
  final Widget child;

  @override
  State<HistoryFastScrollbar> createState() => _HistoryFastScrollbarState();
}

class _HistoryFastScrollbarState extends State<HistoryFastScrollbar> {
  static const _gestureChannel = MethodChannel('easysave/gesture_exclusion');
  static const double _hitWidth = 48.0;

  /// How far the touch area reaches above and below the thumb. The track is
  /// inset by the same amount, so it never leaves the list area.
  static const double _hitVerticalPadding = 8.0;
  static const double _thumbHeightExpanded = 48.0;
  static const double _thumbHeightCollapsed = 44.0;

  static const Key kThumbKey = ValueKey('fast_scrollbar_thumb');
  static const Key kHitTargetKey = ValueKey('fast_scrollbar_hit_target');

  final _trackKey = GlobalKey();
  final _position = ValueNotifier<double>(0);
  final _visible = ValueNotifier<bool>(false);
  final _month = ValueNotifier<String?>(null);
  Timer? _hideTimer;
  Timer? _dragSettleTimer;
  bool _dragging = false;
  bool _monthPending = false;
  bool _hasSpan = false;
  double _dragGrabOffset = 24.0;
  String? _lastExclusionSig;

  void _updateGestureExclusion({
    required double hitTop,
    required double hitHeight,
    required bool active,
  }) {
    if (!mounted) return;
    if (!active || hitHeight <= 0) {
      if (_lastExclusionSig != 'empty') {
        _lastExclusionSig = 'empty';
        unawaited(_gestureChannel.invokeMethod('setRects', const <Map<String, int>>[]).catchError((_) {}));
      }
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final box = _trackKey.currentContext?.findRenderObject() as RenderBox?;
      if (box == null || !box.hasSize || !box.attached) return;
      final dpr = MediaQuery.devicePixelRatioOf(context);
      final clampedHeight = hitHeight.clamp(0.0, 180.0);
      final topLeft = box.localToGlobal(Offset(box.size.width - _hitWidth, hitTop));
      final bottomRight = box.localToGlobal(Offset(box.size.width, hitTop + clampedHeight));
      final rect = <String, int>{
        'left': (topLeft.dx * dpr).round(),
        'top': (topLeft.dy * dpr).round(),
        'right': (bottomRight.dx * dpr).round(),
        'bottom': (bottomRight.dy * dpr).round(),
      };
      final sig = '${rect['left']}:${rect['top']}:${rect['right']}:${rect['bottom']}';
      if (_lastExclusionSig != sig) {
        _lastExclusionSig = sig;
        unawaited(_gestureChannel.invokeMethod('setRects', [rect]).catchError((_) {}));
      }
    });
  }

  /// A finger on the right edge brings the thumb back. This only looks at the
  /// touch: the card or the list underneath still gets it.
  void _onPointerDown(PointerDownEvent event) {
    final box = context.findRenderObject() as RenderBox?;
    if (box == null ||
        !box.hasSize ||
        event.localPosition.dx < box.size.width - _hitWidth ||
        widget.controller.positions.length != 1) {
      return;
    }
    final position = widget.controller.position;
    if (!position.hasContentDimensions) return;
    final span = position.maxScrollExtent - position.minScrollExtent;
    _hasSpan = span > 0;
    if (!_hasSpan) return;
    _position.value = ((position.pixels - position.minScrollExtent) / span)
        .clamp(0.0, 1.0);
    _show();
  }

  void _show() {
    _hideTimer?.cancel();
    _visible.value = true;
    if (!_dragging) {
      _hideTimer = Timer(const Duration(milliseconds: 1500), () {
        _visible.value = false;
      });
    }
  }

  bool _onScroll(ScrollNotification event) {
    if (event.depth != 0 || event.metrics.axis != Axis.vertical) return false;
    if (event is ScrollStartNotification) {
      LocalThumbnailQueue.instance.setScrollActive(true);
    } else if (event is ScrollEndNotification) {
      LocalThumbnailQueue.instance.setScrollActive(false);
    }
    final metrics = event.metrics;
    final span = metrics.maxScrollExtent - metrics.minScrollExtent;
    _hasSpan = span > 0;
    if (_hasSpan) {
      _position.value = ((metrics.pixels - metrics.minScrollExtent) / span)
          .clamp(0.0, 1.0);
      if (!_dragging) {
        _show();
      }
    } else {
      _visible.value = false;
    }
    return false;
  }

  double? _trackLocalY(Offset globalPosition) {
    final box = _trackKey.currentContext?.findRenderObject() as RenderBox?;
    if (box == null || !box.hasSize || !box.attached) return null;
    return box.globalToLocal(globalPosition).dy;
  }

  /// How far the thumb travels, with room for its touch area at both ends.
  static double _extentFor(double trackHeight, double thumbHeight) =>
      (trackHeight - thumbHeight - _hitVerticalPadding * 2).clamp(
        0.0,
        double.infinity,
      );

  void _seekToThumbTop(double thumbTop, double extent) {
    if (!widget.controller.hasClients || extent <= 0) return;
    final position = widget.controller.position;
    final clampedTop = (thumbTop - _hitVerticalPadding).clamp(0.0, extent);
    final fraction = (clampedTop / extent).clamp(0.0, 1.0);
    _position.value = fraction;
    position.jumpTo(
      position.minScrollExtent +
          fraction * (position.maxScrollExtent - position.minScrollExtent),
    );
    if (_monthPending) return;
    _monthPending = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _monthPending = false;
      if (mounted && _dragging) _month.value = widget.visibleMonth();
    });
  }

  void _endDrag() {
    _dragging = false;
    _month.value = null;
    ThumbnailDiagnostics.instance.dragSettleStarted();
    LocalThumbnailQueue.instance.setScrollDragActive(false);
    _dragSettleTimer?.cancel();
    _dragSettleTimer = Timer(const Duration(milliseconds: 160), () {
      _dragSettleTimer = null;
      if (!mounted) return;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        ThumbnailDiagnostics.instance.dragSettleWindowReleased();
      });
    });
    _show();
  }

  @override
  void dispose() {
    unawaited(_gestureChannel.invokeMethod('setRects', const <Map<String, int>>[]).catchError((_) {}));
    LocalThumbnailQueue.instance.setScrollActive(false);
    if (_dragging) {
      LocalThumbnailQueue.instance.setScrollDragActive(
        false,
        settleDelay: Duration.zero,
      );
    }
    _hideTimer?.cancel();
    _dragSettleTimer?.cancel();
    _position.dispose();
    _visible.dispose();
    _month.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return NotificationListener<ScrollNotification>(
      onNotification: _onScroll,
      child: Stack(
        fit: StackFit.expand,
        children: [
          Listener(onPointerDown: _onPointerDown, child: widget.child),
          Positioned.fill(
            top: 8,
            bottom: 8,
            child: Align(
              alignment: Alignment.centerRight,
              child: SizedBox(
                key: _trackKey,
                width: _hitWidth,
                child: LayoutBuilder(
                  builder: (context, constraints) {
                    return ListenableBuilder(
                      listenable: Listenable.merge([
                        _position,
                        _visible,
                        _month,
                      ]),
                      builder: (context, _) {
                        final expanded = _dragging || _visible.value;
                        final thumbH = expanded
                            ? _thumbHeightExpanded
                            : _thumbHeightCollapsed;
                        final extent = _extentFor(
                          constraints.maxHeight,
                          thumbH,
                        );
                        final canDrag = extent > 0 &&
                            (_hasSpan ||
                                (widget.controller.positions.length == 1 &&
                                    widget.controller.position.maxScrollExtent >
                                        widget.controller.position.minScrollExtent));
                        final hitTop = _position.value * extent;
                        final thumbTop = hitTop + _hitVerticalPadding;
                        final hitHeight = thumbH + _hitVerticalPadding * 2;
                        _updateGestureExclusion(
                          hitTop: hitTop,
                          hitHeight: hitHeight,
                          active: canDrag && expanded,
                        );
                        if (!canDrag) {
                          return const SizedBox.shrink();
                        }
                        return Stack(
                          clipBehavior: Clip.none,
                          children: [
                            Positioned(
                              key: const ValueKey('fast_scrollbar_thumb_pos'),
                              top: thumbTop,
                              right: 4,
                              child: IgnorePointer(
                                child: AnimatedOpacity(
                                  opacity: expanded ? 1.0 : 0.0,
                                  duration: const Duration(milliseconds: 200),
                                  child: AnimatedContainer(
                                    key: kThumbKey,
                                    duration: const Duration(milliseconds: 160),
                                    curve: Curves.easeOutCubic,
                                    width: expanded ? 32 : 8,
                                    height: thumbH,
                                    decoration: BoxDecoration(
                                      color: Theme.of(
                                        context,
                                      ).colorScheme.primary,
                                      borderRadius: BorderRadius.circular(
                                        expanded ? 16 : 4,
                                      ),
                                      boxShadow: expanded
                                          ? const [
                                              BoxShadow(
                                                color: Colors.black26,
                                                blurRadius: 6,
                                                offset: Offset(0, 2),
                                              ),
                                            ]
                                          : null,
                                    ),
                                    child: expanded
                                        ? const Icon(
                                            Icons.unfold_more,
                                            size: 18,
                                            color: Colors.white,
                                          )
                                        : null,
                                  ),
                                ),
                              ),
                            ),
                            Positioned(
                              key: const ValueKey('fast_scrollbar_hit_pos'),
                              top: hitTop,
                              right: 0,
                              width: _hitWidth,
                              height: hitHeight,
                              child: IgnorePointer(
                                // A thumb that is fading out or gone must not
                                // swallow a tap on what is under it.
                                ignoring: !expanded,
                                child: GestureDetector(
                                key: kHitTargetKey,
                                behavior: HitTestBehavior.opaque,
                                onVerticalDragStart: (details) {
                                  _dragging = true;
                                  LocalThumbnailQueue.instance
                                      .setScrollDragActive(true);
                                  _show();
                                  final trackY = _trackLocalY(
                                    details.globalPosition,
                                  );
                                  if (trackY != null) {
                                    final dragExtent = _extentFor(
                                      constraints.maxHeight,
                                      _thumbHeightExpanded,
                                    );
                                    final currentThumbTop =
                                        _position.value * dragExtent +
                                        _hitVerticalPadding;
                                    _dragGrabOffset =
                                        (trackY - currentThumbTop).clamp(
                                      0.0,
                                      _thumbHeightExpanded,
                                    );
                                    _seekToThumbTop(
                                      trackY - _dragGrabOffset,
                                      dragExtent,
                                    );
                                  }
                                },
                                onVerticalDragUpdate: (details) {
                                  final trackY = _trackLocalY(
                                    details.globalPosition,
                                  );
                                  if (trackY == null) return;
                                  final dragExtent = _extentFor(
                                    constraints.maxHeight,
                                    _thumbHeightExpanded,
                                  );
                                  _seekToThumbTop(
                                    trackY - _dragGrabOffset,
                                    dragExtent,
                                  );
                                },
                                onVerticalDragEnd: (_) => _endDrag(),
                                onVerticalDragCancel: _endDrag,
                              ),
                              ),
                            ),
                            if (_month.value case final month?)
                              Positioned(
                                key: const ValueKey('fast_scrollbar_month_pos'),
                                top: thumbTop,
                                right: 44,
                                child: IgnorePointer(
                                  child: Chip(label: Text(month)),
                                ),
                              ),
                          ],
                        );
                      },
                    );
                  },
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
