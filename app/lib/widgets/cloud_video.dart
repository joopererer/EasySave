import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

class CloudVideo extends StatefulWidget {
  const CloudVideo({super.key, required this.asset, required this.file});

  final String asset;
  final String file;

  static _CloudVideoState? _active;
  static Future<void> stop() async {
    await _active?._finish();
  }

  @override
  State<CloudVideo> createState() => _CloudVideoState();
}

class _CloudVideoState extends State<CloudVideo> with WidgetsBindingObserver {
  static const _methods = MethodChannel('easysave/playback');
  static final _events = const EventChannel(
    'easysave/playback/events',
  ).receiveBroadcastStream();
  static int _sequence = 0;
  StreamSubscription<dynamic>? _subscription;
  int? _session;
  int? _texture;
  Map<dynamic, dynamic> _state = const {};
  String? _error;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) unawaited(_finish());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    unawaited(_finish(disposing: true));
    super.dispose();
  }

  Future<void> _finish({String? error, bool disposing = false}) async {
    final id = _session;
    if (id == null) return;
    if (CloudVideo._active == this) CloudVideo._active = null;
    _session = null;
    _texture = null;
    _state = const {};
    _error = error;
    unawaited(_subscription?.cancel());
    _subscription = null;
    if (!disposing && mounted) setState(() {});
    await _methods.invokeMethod<void>('release', {'session': id});
  }

  Future<void> _start() async {
    final id = ++_sequence;
    unawaited(CloudVideo.stop());
    CloudVideo._active = this;
    setState(() {
      _error = null;
      _session = id;
    });
    try {
      final wifi = await _methods.invokeMethod<bool>('wifi');
      if (_session != id) return;
      if (wifi != true) {
        _session = null;
        CloudVideo._active = null;
        setState(() => _error = 'wifi');
        return;
      }
      _subscription = _events.listen(
        (event) {
          if (_session != id || event is! Map || event['session'] != id) return;
          if (event['error'] != null || event['ended'] == true) {
            unawaited(_finish(error: event['error'] as String?));
          } else {
            setState(() => _state = event);
          }
        },
        onError: (Object _) {
          if (_session == id) unawaited(_finish(error: 'player'));
        },
      );
      final texture = await _methods.invokeMethod<int>('create', {
        'session': id,
        'asset': widget.asset,
        'file': widget.file,
      });
      if (_session != id) {
        await _methods.invokeMethod<void>('release', {'session': id});
        return;
      }
      setState(() => _texture = texture);
    } on PlatformException catch (e) {
      if (_session == id) await _finish(error: e.code);
    }
  }

  String _time(int ms) =>
      '${ms ~/ 60000}:${(ms ~/ 1000 % 60).toString().padLeft(2, '0')}';

  String get _message => switch (_error) {
    'wifi' => '请连接 Wi-Fi 后播放（下个版本支持移动数据确认）',
    'auth' => '请重新连接 Google Drive',
    'binding' => '暂时找不到云端备份，请刷新后重试',
    'changed' => '云端文件已更新，请重新播放',
    'missing' => '暂时无法访问云端文件',
    'trashed' => '云端备份已移入回收站',
    'permission' => '当前账号无权播放',
    'quota' => '请求过于频繁，请稍后重试',
    _ => '无法在线播放，可下载到本机后尝试其他播放器',
  };

  @override
  Widget build(BuildContext context) {
    final first = _texture != null && _state['first'] == true;
    final playing = _state['playing'] == true;
    final id = _session;
    final position = _state['position'] as int? ?? 0;
    final duration = _state['duration'] as int? ?? 0;
    return Stack(
      fit: StackFit.expand,
      children: [
        if (first)
          ColoredBox(
            color: Colors.black,
            child: Center(
              child: AspectRatio(
                aspectRatio: (_state['ratio'] as num).toDouble(),
                child: Texture(textureId: _texture!),
              ),
            ),
          ),
        Align(
          alignment: first ? const Alignment(0, .48) : Alignment.center,
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: Colors.black87,
              borderRadius: BorderRadius.circular(24),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (_error != null)
                  Padding(
                    padding: const EdgeInsets.all(12),
                    child: Text(
                      _message,
                      textAlign: TextAlign.center,
                      style: const TextStyle(color: Colors.white),
                    ),
                  ),
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (id == null)
                      IconButton(
                        tooltip: '播放云端视频',
                        onPressed: _start,
                        icon: const Icon(
                          Icons.play_arrow,
                          size: 36,
                          color: Colors.white,
                        ),
                      )
                    else ...[
                      if (!first || _state['buffering'] == true)
                        const Padding(
                          padding: EdgeInsets.all(12),
                          child: SizedBox.square(
                            dimension: 20,
                            child: CircularProgressIndicator(
                              strokeWidth: 2,
                              color: Colors.white,
                            ),
                          ),
                        ),
                      if (first) ...[
                        IconButton(
                          tooltip: playing ? '暂停' : '继续播放',
                          onPressed: () => _methods.invokeMethod<void>(
                            playing ? 'pause' : 'play',
                            {'session': id},
                          ),
                          icon: Icon(
                            playing ? Icons.pause : Icons.play_arrow,
                            color: Colors.white,
                          ),
                        ),
                        Text(
                          '${_time(position)} / ${_time(duration)}',
                          style: const TextStyle(color: Colors.white),
                        ),
                      ],
                      IconButton(
                        tooltip: '关闭播放',
                        onPressed: () => _finish(),
                        icon: const Icon(Icons.close, color: Colors.white),
                      ),
                    ],
                  ],
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}
