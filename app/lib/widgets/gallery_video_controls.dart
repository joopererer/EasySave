import 'dart:async';

import 'package:flutter/material.dart';
import '../services/preview_video.dart';

/// A network preview is still being downloaded, or has stopped with a failure.
class PreviewVideoLoadStatus extends StatelessWidget {
  const PreviewVideoLoadStatus({
    super.key,
    this.progress,
    this.error,
    this.onRetry,
  });

  final PreviewTransferProgress? progress;
  final String? error;
  final VoidCallback? onRetry;

  @override
  Widget build(BuildContext context) {
    final transfer = progress;
    final percent = transfer?.percent;
    final label = percent != null
        ? '加载中 $percent%'
        : transfer == null
        ? '正在加载…'
        : '已加载 ${(transfer.receivedBytes / (1024 * 1024)).toStringAsFixed(1)} MiB';
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (error == null) ...[
              CircularProgressIndicator(
                value: percent == null ? null : percent / 100,
                color: Colors.white,
              ),
              const SizedBox(height: 12),
              Text(label, style: const TextStyle(color: Colors.white)),
            ] else ...[
              Text(
                error!,
                style: const TextStyle(color: Colors.white),
                textAlign: TextAlign.center,
              ),
              if (onRetry != null)
                TextButton(onPressed: onRetry, child: const Text('重试')),
            ],
          ],
        ),
      ),
    );
  }
}

/// Shared full-screen controls. Dragging previews locally and commits one seek.
class GalleryVideoControls extends StatefulWidget {
  static const double thumbnailHeight = 56;
  // Bottom action row (48) + its vertical padding (8 + 12).
  static const double actionHeight = 68;
  static const double barSpace = 76;

  const GalleryVideoControls({
    super.key,
    required this.child,
    required this.playing,
    required this.muted,
    required this.position,
    required this.duration,
    required this.buffered,
    required this.onPlay,
    required this.onPause,
    required this.onMute,
    required this.onSeek,
    this.onLongPress,
    this.playLabel = '继续播放',
    this.loading = false,
    this.ready = true,
    this.hasThumbStrip = false,
  });

  final Widget child;
  final bool playing, muted, loading, ready;
  final bool hasThumbStrip;
  final Duration position, duration, buffered;
  final VoidCallback onPlay, onPause, onMute;
  final ValueChanged<Duration>? onSeek;
  final VoidCallback? onLongPress;
  final String playLabel;

  @override
  State<GalleryVideoControls> createState() => _GalleryVideoControlsState();
}

class _GalleryVideoControlsState extends State<GalleryVideoControls> {
  Timer? _timer;
  bool _visible = true;
  double? _drag;

  @override
  void initState() {
    super.initState();
    _hideLater();
  }

  @override
  void didUpdateWidget(GalleryVideoControls oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.playing != oldWidget.playing ||
        widget.ready != oldWidget.ready) {
      _visible = true;
      _hideLater();
    }
  }

  void _hideLater() {
    _timer?.cancel();
    if (widget.playing && widget.ready && _drag == null) {
      _timer = Timer(
        const Duration(seconds: 3),
        () => setState(() => _visible = false),
      );
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  void _commit(double? fraction) {
    if (fraction != null) {
      widget.onSeek?.call(
        Duration(
          milliseconds: (fraction * widget.duration.inMilliseconds).round(),
        ),
      );
    }
    setState(() => _drag = null);
    _hideLater();
  }

  String _clock(int milliseconds) {
    final seconds = milliseconds ~/ 1000;
    return '${seconds ~/ 60}:${(seconds % 60).toString().padLeft(2, '0')}';
  }

  Widget _progress() => LayoutBuilder(
    builder: (context, bounds) {
      final length = widget.duration.inMilliseconds;
      final elapsed = _drag == null
          ? widget.position.inMilliseconds.clamp(0, length)
          : (_drag! * length).round();
      final enabled = length > 0 && widget.onSeek != null;
      double ratio(Duration d) =>
          length > 0 ? (d.inMilliseconds / length).clamp(0, 1) : 0;
      double fraction(Offset offset) =>
          (offset.dx / bounds.maxWidth).clamp(0, 1);
      void preview(Offset offset) {
        _timer?.cancel();
        setState(() => _drag = fraction(offset));
      }

      return GestureDetector(
        key: const Key('gallery-video-progress'),
        behavior: HitTestBehavior.opaque,
        onTapUp: enabled ? (d) => _commit(fraction(d.localPosition)) : null,
        onHorizontalDragStart: enabled ? (d) => preview(d.localPosition) : null,
        onHorizontalDragUpdate: enabled
            ? (d) => preview(d.localPosition)
            : null,
        onHorizontalDragEnd: enabled ? (_) => _commit(_drag) : null,
        onHorizontalDragCancel: enabled ? () => _commit(null) : null,
        child: SizedBox(
          height: 40,
          child: Stack(
            alignment: Alignment.center,
            children: [
              LinearProgressIndicator(
                value: ratio(widget.buffered),
                color: Colors.white24,
                backgroundColor: Colors.white12,
              ),
              LinearProgressIndicator(
                value: _drag ?? ratio(widget.position),
                color: const Color(0xFFFF2442),
                backgroundColor: Colors.transparent,
              ),
              Positioned(
                left: 0,
                right: 0,
                bottom: 0,
                height: 15,
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Text(
                    '${_clock(elapsed)} / ${_clock(length)}',
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 11,
                      height: 1.15,
                      fontFeatures: [FontFeature.tabularFigures()],
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      );
    },
  );

  @override
  Widget build(BuildContext context) => GestureDetector(
    behavior: HitTestBehavior.opaque,
    onLongPress: widget.onLongPress,
    onTap: () {
      setState(() => _visible = !_visible);
      _hideLater();
    },
    child: Stack(
      alignment: Alignment.center,
      children: [
        widget.child,
        if (widget.loading && widget.playing)
          const Center(child: CircularProgressIndicator(color: Colors.white))
        else if (!widget.playing)
          GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: widget.onPlay,
            child: Tooltip(
              message: widget.playLabel,
              child: Container(
                width: 72,
                height: 72,
                decoration: BoxDecoration(
                  color: Colors.black.withValues(alpha: 0.45),
                  shape: BoxShape.circle,
                ),
                child: const Icon(
                  Icons.play_arrow,
                  color: Colors.white,
                  size: 44,
                ),
              ),
            ),
          ),
        if (widget.ready && _visible)
          Positioned(
            bottom:
                GalleryVideoControls.actionHeight +
                8 +
                (widget.hasThumbStrip
                    ? GalleryVideoControls.thumbnailHeight
                    : 0),
            left: 16,
            // 15 dp outer margin + 29 dp cloud/info buttons + 12 dp gap.
            right: 56,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
              decoration: BoxDecoration(
                color: Colors.black54,
                borderRadius: BorderRadius.circular(20),
              ),
              child: Row(
                children: [
                  IconButton(
                    tooltip: widget.playing ? '暂停' : '播放',
                    icon: Icon(
                      widget.playing ? Icons.pause : Icons.play_arrow,
                      color: Colors.white,
                    ),
                    onPressed: widget.playing ? widget.onPause : widget.onPlay,
                  ),
                  Expanded(child: _progress()),
                  const SizedBox(width: 8),
                  IconButton(
                    tooltip: widget.muted ? '取消静音' : '静音',
                    icon: Icon(
                      widget.muted ? Icons.volume_off : Icons.volume_up,
                      color: Colors.white,
                      size: 20,
                    ),
                    onPressed: widget.onMute,
                  ),
                ],
              ),
            ),
          ),
      ],
    ),
  );
}
