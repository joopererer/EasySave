import 'dart:async';

import 'package:flutter/material.dart';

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
  final _position = ValueNotifier<double>(0);
  final _visible = ValueNotifier<bool>(false);
  final _month = ValueNotifier<String?>(null);
  Timer? _hideTimer;
  bool _dragging = false;
  bool _monthPending = false;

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
    final metrics = event.metrics;
    final span = metrics.maxScrollExtent - metrics.minScrollExtent;
    if (span > 0) {
      _position.value = ((metrics.pixels - metrics.minScrollExtent) / span)
          .clamp(0.0, 1.0);
      _show();
    } else {
      _visible.value = false;
    }
    return false;
  }

  void _seek(double y, double extent) {
    if (!widget.controller.hasClients || extent <= 0) return;
    final position = widget.controller.position;
    final fraction = ((y - 22) / extent).clamp(0.0, 1.0);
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
    Timer(const Duration(milliseconds: 160), () {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        ThumbnailDiagnostics.instance.dragSettleWindowReleased();
      });
    });
    _show();
  }

  @override
  void dispose() {
    if (_dragging) {
      LocalThumbnailQueue.instance.setScrollDragActive(
        false,
        settleDelay: Duration.zero,
      );
    }
    _hideTimer?.cancel();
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
          widget.child,
          Positioned.fill(
            top: 8,
            bottom: 8,
            child: Align(
              alignment: Alignment.centerRight,
              child: SizedBox(
                width: 36,
                child: LayoutBuilder(
                  builder: (context, constraints) {
                    final extent = constraints.maxHeight - 44;
                    return ListenableBuilder(
                      listenable: Listenable.merge([
                        _position,
                        _visible,
                        _month,
                      ]),
                      builder: (context, _) => IgnorePointer(
                        ignoring: !_visible.value || extent <= 0,
                        child: AnimatedOpacity(
                          opacity: _visible.value && extent > 0 ? 1 : 0,
                          duration: const Duration(milliseconds: 200),
                          child: GestureDetector(
                            onVerticalDragStart: (details) {
                              _dragging = true;
                              LocalThumbnailQueue.instance.setScrollDragActive(true);
                              _show();
                              _seek(details.localPosition.dy, extent);
                            },
                            onVerticalDragUpdate: (details) =>
                                _seek(details.localPosition.dy, extent),
                            onVerticalDragEnd: (_) => _endDrag(),
                            onVerticalDragCancel: _endDrag,
                            child: Stack(
                              clipBehavior: Clip.none,
                              children: [
                                Positioned(
                                  top: _position.value * extent,
                                  right: 4,
                                  child: Container(
                                    width: 8,
                                    height: 44,
                                    decoration: BoxDecoration(
                                      color: Theme.of(
                                        context,
                                      ).colorScheme.primary,
                                      borderRadius: BorderRadius.circular(4),
                                    ),
                                  ),
                                ),
                                if (_month.value case final month?)
                                  Positioned(
                                    top: _position.value * extent,
                                    right: 34,
                                    child: Chip(label: Text(month)),
                                  ),
                              ],
                            ),
                          ),
                        ),
                      ),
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
