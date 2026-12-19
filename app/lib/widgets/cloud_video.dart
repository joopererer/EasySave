import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../services/network_status.dart';
import 'gallery_video_controls.dart';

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
  bool _background = false;
  bool _paused = false;
  Timer? _timeout;
  final _elapsed = Stopwatch();

  void _networkChanged() {
    if (_error == 'wifi' && NetworkStatus.instance.networkType == 'wifi') {
      unawaited(_recheckWifi());
    }
  }

  Future<void> _recheckWifi() async {
    final available = await _methods.invokeMethod<bool>('wifi');
    if (mounted && _error == 'wifi' && available == true) {
      setState(() => _error = null);
    }
  }

  Future<void> _command(
    String method, [
    Map<String, Object> args = const {},
  ]) async {
    final id = _session;
    if (id == null) return;
    await _methods.invokeMethod<void>(method, {'session': id, ...args});
  }

  void _pause(String reason) {
    if (_session == null || _paused) return;
    setState(() => _paused = true);
    unawaited(_command('pause', {'reason': reason}));
  }

  void _play() {
    if (_background) return;
    if (_session == null) {
      unawaited(_start());
    } else {
      setState(() => _paused = false);
      unawaited(_command('play'));
    }
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    NetworkStatus.instance.addListener(_networkChanged);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _background = false;
      _timeout?.cancel();
      if (_elapsed.elapsed >= const Duration(minutes: 5)) {
        unawaited(_finish(reason: 'timeout'));
      }
      _elapsed.stop();
      _elapsed.reset();
      if (_error == 'wifi') unawaited(_recheckWifi());
    } else if (!_background) {
      _background = true;
      _pause('background');
      if (_session != null) {
        _elapsed.start();
        _timeout = Timer(const Duration(minutes: 5), () {
          if (_background) unawaited(_finish(reason: 'timeout'));
        });
      }
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    NetworkStatus.instance.removeListener(_networkChanged);
    _timeout?.cancel();
    unawaited(_finish(disposing: true));
    super.dispose();
  }

  Future<void> _finish({
    String? error,
    bool disposing = false,
    String reason = 'page',
  }) async {
    final id = _session;
    if (id == null) return;
    if (CloudVideo._active == this) CloudVideo._active = null;
    _session = null;
    _texture = null;
    _timeout?.cancel();
    _paused = false;
    _state = const {};
    _error = error;
    unawaited(_subscription?.cancel());
    _subscription = null;
    if (!disposing && mounted) setState(() {});
    await _methods.invokeMethod<void>('release', {
      'session': id,
      'reason': reason,
    });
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
      if (_background || _paused) {
        await _finish(reason: 'uncreated');
        return;
      }
      if (wifi != true) {
        _session = null;
        CloudVideo._active = null;
        setState(() => _error = 'wifi');
        return;
      }
      _subscription = _events.listen(
        (event) {
          if (_session != id || event is! Map || event['session'] != id) return;
          if (event['error'] != null || event['released'] == true) {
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
        await _methods.invokeMethod<void>('release', {
          'session': id,
          'reason': 'late',
        });
        return;
      }
      setState(() => _texture = texture);
    } on PlatformException catch (e) {
      if (_session == id) await _finish(error: e.code);
    }
  }

  String get _message => switch (_error) {
    'wifi' => '请连接 Wi-Fi 后播放',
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
    final playing = !_paused && _session != null && _state['playing'] != false;
    final message = Center(
      child: ColoredBox(
        color: Colors.black54,
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Text(
            _message,
            textAlign: TextAlign.center,
            style: const TextStyle(color: Colors.white),
          ),
        ),
      ),
    );
    if (_error == 'wifi') {
      return GestureDetector(onTap: _recheckWifi, child: message);
    }
    Duration time(String key) =>
        Duration(milliseconds: _state[key] as int? ?? 0);
    return GalleryVideoControls(
      ready: first,
      playLabel: _session == null ? '播放云端视频' : '继续播放',
      loading: !first || _state['buffering'] == true,
      playing: playing,
      muted: _state['muted'] == true,
      position: time('position'),
      duration: time('duration'),
      buffered: time('buffered'),
      onPause: () => _pause('user'),
      onPlay: _play,
      onMute: () => _command('mute', {'muted': _state['muted'] != true}),
      onSeek: _state['seekable'] == true
          ? (value) => _command('seek', {'position': value.inMilliseconds})
          : null,
      child: first
          ? ColoredBox(
              color: Colors.black,
              child: Center(
                child: AspectRatio(
                  aspectRatio: (_state['ratio'] as num).toDouble(),
                  child: Texture(textureId: _texture!),
                ),
              ),
            )
          : _error != null
          ? Padding(padding: const EdgeInsets.only(top: 180), child: message)
          : const SizedBox.expand(),
    );
  }
}
