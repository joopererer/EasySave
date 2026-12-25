import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../services/frame_timing_log.dart';
import '../services/viewport_admission.dart';

/// A Drive preview stored by the native private thumbnail cache.
class CloudThumbnail extends StatefulWidget {
  const CloudThumbnail({
    super.key,
    required this.assetId,
    required this.driveFileId,
    required this.fit,
    required this.placeholder,
  });

  final String assetId;
  final String driveFileId;
  final BoxFit fit;
  final Widget placeholder;

  @override
  State<CloudThumbnail> createState() => _CloudThumbnailState();
}

class _CloudThumbnailState extends State<CloudThumbnail>
    with VisibilityAwareAdmissionMixin
    implements VisibilityAdmissionHost {
  static const _channel = MethodChannel('easysave/drive');
  Future<Uint8List?>? _thumbnail;
  ScrollPosition? _scrollPosition;
  bool _visibilitySyncScheduled = false;
  bool? _reportedVisible;

  @override
  void initState() {
    super.initState();
    _startLoad();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final next = Scrollable.maybeOf(context)?.position;
    if (identical(next, _scrollPosition)) return;
    _scrollPosition?.removeListener(_onScrollPositionChanged);
    _scrollPosition = next;
    if (next == null) return;
    next.addListener(_onScrollPositionChanged);
    _scheduleVisibilitySync();
  }

  @override
  void didUpdateWidget(CloudThumbnail oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.assetId != oldWidget.assetId ||
        widget.driveFileId != oldWidget.driveFileId) {
      _startLoad();
    }
  }

  void _startLoad() {
    admissionRequestStart(() {
      if (!mounted) return;
      FrameTimingLog.instance.count('cloud_thumb_loaded');
      final future = _load();
      setState(() {
        _thumbnail = future;
      });
    });
  }

  void _admitNow() {
    if (!mounted) return;
    admissionNoteVisibility(true);
    if (!admissionHasOffscreenPending) return;
    admissionHasOffscreenPending = false;
  }

  @override
  void setVisibleAdmission(bool visible) {
    if (_reportedVisible == visible) return;
    _reportedVisible = visible;
    if (visible) {
      _admitNow();
      return;
    }
    admissionNoteVisibility(false);
  }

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
  void dispose() {
    _scrollPosition?.removeListener(_onScrollPositionChanged);
    _scrollPosition = null;
    admissionRevoke();
    super.dispose();
  }

  Future<Uint8List?> _load() async {
    try {
      return await _channel.invokeMethod<Uint8List>('loadCloudThumbnail', {
        'assetId': widget.assetId,
        'driveFileId': widget.driveFileId,
      });
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    }
  }

  @override
  Widget build(BuildContext context) {
    final future = _thumbnail;
    if (future == null) return widget.placeholder;
    return FutureBuilder<Uint8List?>(
      future: future,
      builder: (context, snapshot) {
        final bytes = snapshot.connectionState == ConnectionState.done
            ? snapshot.data
            : null;
        return bytes == null
            ? widget.placeholder
            : Image.memory(
                bytes,
                width: double.infinity,
                height: double.infinity,
                fit: widget.fit,
                excludeFromSemantics: true,
                errorBuilder: (_, _, _) => widget.placeholder,
              );
      },
    );
  }
}
