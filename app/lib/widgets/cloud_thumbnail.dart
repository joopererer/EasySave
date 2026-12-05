import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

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

class _CloudThumbnailState extends State<CloudThumbnail> {
  static const _channel = MethodChannel('easysave/drive');
  late Future<Uint8List?> _thumbnail;

  @override
  void initState() {
    super.initState();
    _thumbnail = _load();
  }

  @override
  void didUpdateWidget(CloudThumbnail oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.assetId != oldWidget.assetId ||
        widget.driveFileId != oldWidget.driveFileId) {
      _thumbnail = _load();
    }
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
  Widget build(BuildContext context) => FutureBuilder<Uint8List?>(
    future: _thumbnail,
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
