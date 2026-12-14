// A still that shows something immediately and sharpens in place (v1.11 batch 3).
//
// The viewer used to draw a local still as one `Image(isOriginal: true)`: an
// empty box while the full-resolution file decoded, then the picture popping in
// at its natural size. A remote still had a thumbnail underneath, but the two
// layers were sized independently, so the sharp frame could arrive in a
// different box than the soft one and the picture jumped.
//
// [StagedPhoto] gives both layers the *same* box — the final frame's aspect
// ratio, i.e. the display frame of the sharp image — so:
//
//   * a compatible thumbnail is contained in the original frame;
//   * the full-resolution image fades in on top over [kStagedPhotoCrossfade],
//     inside the same frame, so nothing moves;
//   * only thumbnails are used as placeholders, never the original bytes;
//   * when the full image fails, the placeholder stays visible and the retry
//     affordance of the full layer is shown with it.
//
// A GIF does not use this: it is an animation from the first frame, so there is
// nothing to fade into.

import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

import '../services/perf_trace.dart';

/// Cross-fade from the placeholder to the full-resolution frame.
const Duration kStagedPhotoCrossfade = Duration(milliseconds: 200);

/// The signals a full-resolution layer must report.
class StagedPhotoSignals {
  const StagedPhotoSignals({
    required this.onFrame,
    required this.onFailure,
    this.onDecoded,
  });

  final ValueChanged<double?>? onDecoded;
  void decoded(double? aspect) {
    if (onDecoded != null) {
      onDecoded!(aspect);
    } else {
      onFrame();
    }
  }

  /// The first frame of the full-resolution image painted.
  final VoidCallback onFrame;

  /// The full-resolution image will not arrive (error, timeout, file gone),
  /// so whatever the layer draws instead — a retry hint — is shown at once.
  final VoidCallback onFailure;
}

class StagedPhoto extends StatefulWidget {
  const StagedPhoto({
    super.key,
    required this.aspectRatio,
    required this.placeholder,
    required this.buildFull,
    this.loadingIndicator,
  });

  /// Width / height of the final image, or null when the source did not say.
  /// When known, both layers are laid out in exactly this frame.
  final double? aspectRatio;

  /// The low-resolution layer: a thumbnail that is usually already decoded.
  final Widget placeholder;
  final Widget? loadingIndicator;

  /// Builds the full-resolution layer. It must report through [signals].
  final Widget Function(StagedPhotoSignals signals) buildFull;

  @override
  State<StagedPhoto> createState() => _StagedPhotoState();
}

class _StagedPhotoState extends State<StagedPhoto> {
  bool _fullVisible = false;

  double? _thumbnailAspect;
  double? _fullAspect;
  bool _cut = false;

  void _thumbnailDecoded(double aspect) {
    if (widget.aspectRatio != null ||
        _thumbnailAspect != null ||
        _fullVisible) {
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && !_fullVisible && _thumbnailAspect == null) {
        setState(() => _thumbnailAspect = aspect);
      }
    });
  }

  void _revealFull([double? decoded]) {
    if (_fullVisible || !mounted) return;
    // A frame can arrive while this very subtree is being built (a decoded
    // image resolves synchronously inside `Image`); setState during build is
    // not allowed, so that case waits for the end of the frame.
    if (SchedulerBinding.instance.schedulerPhase ==
        SchedulerPhase.persistentCallbacks) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _revealFull(decoded);
      });
      return;
    }
    setState(() {
      _fullVisible = true;
      if (widget.aspectRatio != null) return;
      final thumb = _thumbnailAspect;
      final same =
          thumb != null &&
          decoded != null &&
          viewerAspectMatches(thumb, decoded);
      _cut = !same && decoded != null;
      _fullAspect = same ? thumb : decoded;
    });
  }

  @override
  Widget build(BuildContext context) {
    final full = widget.buildFull(
      StagedPhotoSignals(
        onFrame: _revealFull,
        onFailure: _revealFull,
        onDecoded: _revealFull,
      ),
    );
    final layers = Stack(
      fit: StackFit.passthrough,
      alignment: Alignment.center,
      children: [
        const Positioned.fill(child: ColoredBox(color: Colors.black)),
        _ThumbnailStage(
          waiting: !_fullVisible && widget.loadingIndicator == null,
          child: _cut ? const SizedBox.expand() : widget.placeholder,
        ),
        if (!_fullVisible && widget.loadingIndicator != null)
          Positioned.fill(child: widget.loadingIndicator!),
        AnimatedOpacity(
          opacity: _fullVisible ? 1 : 0,
          duration: _cut ? Duration.zero : kStagedPhotoCrossfade,
          curve: Curves.easeOut,
          child: full,
        ),
      ],
    );
    final aspect = widget.aspectRatio ?? _fullAspect ?? _thumbnailAspect;
    // Keep the stream subtrees mounted as an unknown aspect becomes known.
    return LayoutBuilder(
      builder: (_, bounds) {
        final ratio = aspect ?? bounds.biggest.aspectRatio;
        if (!ratio.isFinite || ratio <= 0) return layers;
        return AspectRatio(aspectRatio: ratio, child: layers);
      },
    );
  }
}

/// The aspect ratio to hand [StagedPhoto] for an item, or null when unknown.
double? stagedAspectRatio(num? width, num? height) {
  if (width == null || height == null || width <= 0 || height <= 0) return null;
  return width / height;
}

// Only spin for a local thumbnail once it is known to be a crop.
// Stop as soon as the original succeeds or reports failure.
class _ThumbnailStage extends InheritedWidget {
  const _ThumbnailStage({required this.waiting, required super.child});
  final bool waiting;
  @override
  bool updateShouldNotify(_ThumbnailStage oldWidget) =>
      oldWidget.waiting != waiting;
}

bool viewerAspectMatches(double actual, double expected) =>
    (actual - expected).abs() <= expected * .01 + 1e-8;

/// Keep the decoded thumbnail off screen until its composition can be checked.
/// A square album crop is not a safe stand-in for a portrait, even with contain.
class ViewerThumbnail extends StatefulWidget {
  const ViewerThumbnail({
    super.key,
    required this.provider,
    required this.aspect,
    this.onFrame,
    this.onSkipped,
  });

  final ImageProvider provider;
  final double? aspect;
  final ValueChanged<ViewerPlaceholderState>? onSkipped;
  final VoidCallback? onFrame;

  @override
  State<ViewerThumbnail> createState() => _ViewerThumbnailState();
}

class _ViewerThumbnailState extends State<ViewerThumbnail> {
  ImageStream? _stream;
  ImageInfo? _frame;
  bool _mismatch = false;
  late final _listener = ImageStreamListener(
    _received,
    onError: (_, _) {
      widget.onSkipped?.call(ViewerPlaceholderState.decodeFailed);
    },
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _resolve();
  }

  @override
  void didUpdateWidget(ViewerThumbnail oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.provider != widget.provider ||
        oldWidget.aspect != widget.aspect) {
      _resolve();
    }
  }

  void _resolve() {
    _stream?.removeListener(_listener);
    _frame?.dispose();
    _frame = null;
    _mismatch = false;
    _stream = widget.provider.resolve(createLocalImageConfiguration(context));
    _stream!.addListener(_listener);
  }

  void _received(ImageInfo info, bool synchronous) {
    final image = info.image;
    final actual = image.width / image.height;
    final expected = widget.aspect;
    if (expected != null && !viewerAspectMatches(actual, expected)) {
      widget.onSkipped?.call(ViewerPlaceholderState.aspectMismatch);
      info.dispose();
      _frame?.dispose();
      _frame = null;
      _mismatch = true;
      if (!synchronous) setState(() {});
      return;
    }
    _frame?.dispose();
    _mismatch = false;
    _frame = info;
    if (expected == null) {
      context.findAncestorStateOfType<_StagedPhotoState>()?._thumbnailDecoded(
        actual,
      );
    }
    widget.onFrame?.call();
    if (!synchronous) setState(() {});
  }

  @override
  void dispose() {
    _stream?.removeListener(_listener);
    _frame?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final image = RawImage(image: _frame?.image, fit: BoxFit.contain);
    if (!_mismatch) return image;
    return Stack(
      fit: StackFit.expand,
      children: [
        image,
        Builder(
          builder: (context) =>
              context
                      .dependOnInheritedWidgetOfExactType<_ThumbnailStage>()
                      ?.waiting ==
                  true
              ? const ViewerLoadingIndicator()
              : const SizedBox.shrink(),
        ),
      ],
    );
  }
}

// Matches SelectPanelView.PreviewSpinner, independent of Flutter theme.
class ViewerLoadingIndicator extends StatefulWidget {
  const ViewerLoadingIndicator({super.key});
  @override
  State<ViewerLoadingIndicator> createState() => _ViewerLoadingIndicatorState();
}

class _ViewerLoadingIndicatorState extends State<ViewerLoadingIndicator>
    with SingleTickerProviderStateMixin {
  late final _spin = AnimationController(
    vsync: this,
    duration: const Duration(seconds: 1),
  )..repeat();

  @override
  void dispose() {
    _spin.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => IgnorePointer(
    child: Center(
      child: RotationTransition(
        turns: _spin,
        child: const CustomPaint(
          size: Size.square(48),
          painter: _ViewerSpinnerPainter(),
        ),
      ),
    ),
  );
}

class _ViewerSpinnerPainter extends CustomPainter {
  const _ViewerSpinnerPainter();
  @override
  void paint(Canvas canvas, Size size) {
    final center = size.center(Offset.zero);
    canvas.drawCircle(center, 24, Paint()..color = const Color(0x99000000));
    canvas.drawArc(
      Rect.fromCircle(center: center, radius: 14),
      0,
      4 * math.pi / 3,
      false,
      Paint()
        ..color = Colors.white
        ..style = PaintingStyle.stroke
        ..strokeWidth = 3
        ..strokeCap = StrokeCap.round,
    );
  }

  @override
  bool shouldRepaint(_ViewerSpinnerPainter oldDelegate) => false;
}
