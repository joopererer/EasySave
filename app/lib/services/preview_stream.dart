// Online playback of anonymous previews (build 195). The player, its network
// access and its cache are native; this controller only mirrors their state, so
// that the viewer can treat it like any other video.

import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:video_player/video_player.dart';

import '../core/dev_log.dart';
import '../core/media_request.dart';
import '../core/models.dart';
import 'media_request_policy.dart';
import 'preview_files.dart';
import 'preview_video.dart';
import 'site_registry.dart';

const previewPlaybackChannel = MethodChannel('easysave/preview_playback');
const previewPlaybackEvents = EventChannel('easysave/preview_playback/events');

/// This preview cannot be streamed at all; the download path is used instead.
class PreviewStreamUnavailable implements Exception {
  const PreviewStreamUnavailable({required this.needsCookie});

  /// The site needs the user's cookies, which streaming never sends.
  final bool needsCookie;
}

/// Streaming failed. [reason] is a fixed token, never an address.
class PreviewStreamFailure implements Exception {
  const PreviewStreamFailure(this.reason);
  final String reason;
}

/// What the native player may request: no cookies, and only declared hosts.
Future<Map<String, Object?>> previewStreamRequest(
  String url,
  String platform,
  MediaItem item,
) async {
  final site = SiteRegistry.current.byId(platform);
  if (site == null) {
    throw const MediaPolicyException('REQUEST_SITE_REJECTED', '');
  }
  final policy = MediaRequestPolicy(site);
  final MediaRequestResource? resource = policy
      .resourcesFor(item)
      .where((r) => r.url == url)
      .firstOrNull;
  if (resource == null) policy.rejectResource(url);
  final host = policy.validate(resource).host;
  if (resource.request.cookieDomains.any(
    (domain) => host == domain || host.endsWith('.$domain'),
  )) {
    throw const PreviewStreamUnavailable(needsCookie: true);
  }
  final authorized = await policy.authorize(resource);
  return {
    'url': authorized.uri.toString(),
    'headers': authorized.headers,
    'mediaHosts': (site.data['download'] as Map)['mediaHosts'],
    'expiresAtMs': ?resource.request.expiresAt?.millisecondsSinceEpoch,
  };
}

/// Cache identity of a preview, without any part of its address. The native
/// cache adds the content length. Empty: do not cache.
String previewStreamKey(String platform, MediaItem item) =>
    previewStreamKeyOf(platform, item.cachePostId ?? '', item.cacheItemIndex);

String previewStreamKeyOf(String platform, String post, int? index) =>
    post.isEmpty || index == null ? '' : '$platform|$post|$index';

typedef PreviewStreamOpener =
    Future<StreamPreviewController> Function(
      String url,
      String platform, {
      required MediaItem item,
      required bool load,
      required PreviewAsk ask,
      Duration position,
      bool muted,
      void Function(bool metered)? onIdle,
      VoidCallback? onProceed,
      VoidCallback? onReleased,
    });

/// A device without the native player.
Future<StreamPreviewController> noPreviewStream(
  String url,
  String platform, {
  required MediaItem item,
  required bool load,
  required PreviewAsk ask,
  Duration position = Duration.zero,
  bool muted = false,
  void Function(bool metered)? onIdle,
  VoidCallback? onProceed,
  VoidCallback? onReleased,
}) async => throw const PreviewStreamUnavailable(needsCookie: false);

/// Opens a stream. [load] says that the user asked for the video; otherwise it
/// only reads ahead a little, and never on a metered network.
///
/// [ask] is the question about mobile data or a lost connection. [onIdle] says
/// that nothing more happens until [StreamPreviewController.load].
Future<StreamPreviewController> openPreviewStream(
  String url,
  String platform, {
  required MediaItem item,
  required bool load,
  required PreviewAsk ask,
  Duration position = Duration.zero,
  bool muted = false,
  void Function(bool metered)? onIdle,
  VoidCallback? onProceed,
  VoidCallback? onReleased,
}) async {
  final request = await previewStreamRequest(url, platform, item);
  final id = ++StreamPreviewController._lastId;
  final int? texture;
  try {
    texture = await previewPlaybackChannel.invokeMethod<int>('create', {
      'session': id,
      'request': request,
      'key': previewStreamKey(platform, item),
      'load': load,
      'position': position.inMilliseconds,
      'muted': muted,
    });
  } on MissingPluginException {
    throw const PreviewStreamUnavailable(needsCookie: false);
  } on PlatformException catch (error) {
    throw PreviewStreamFailure(error.code);
  }
  if (texture == null) {
    throw const PreviewStreamUnavailable(needsCookie: false);
  }
  final stream = StreamPreviewController._(
    id,
    texture,
    ask,
    onIdle,
    onProceed,
    onReleased,
  );
  stream.value = stream.value.copyWith(volume: muted ? 0 : 1);
  stream._send('start');
  return stream;
}

class StreamPreviewController extends VideoPlayerController {
  StreamPreviewController._(
    this._id,
    this.textureId,
    this._ask,
    this._onIdle,
    this._onProceed,
    this._onReleased,
  ) : super.networkUrl(Uri.parse('preview:///clip.mp4')) {
    _ready.future.ignore();
    _subscription = _events.listen(_onEvent);
  }

  static int _lastId = DateTime.now().microsecondsSinceEpoch;
  static final Stream<Object?> _events = previewPlaybackEvents
      .receiveBroadcastStream();

  final int _id;
  final int textureId;
  final PreviewAsk _ask;
  final void Function(bool metered)? _onIdle;
  final VoidCallback? _onProceed;
  final VoidCallback? _onReleased;
  late final StreamSubscription<Object?> _subscription;
  final _ready = Completer<void>();
  final _shown = Completer<void>();
  bool _gone = false;
  bool _waiting = false;
  int _question = 0;

  void _send(String method, [Map<String, Object?> arguments = const {}]) {
    if (_gone && method != 'release') return;
    unawaited(
      previewPlaybackChannel
          .invokeMethod<void>(method, {'session': _id, ...arguments})
          .catchError((Object error) {
            unawaited(
              DevLog.write(
                'PreviewPlayer',
                'event=channel_failed method=$method '
                    'type=${playbackFailureType(error)}',
              ),
            );
          }),
    );
  }

  void _onEvent(Object? event) {
    if (_gone || event is! Map || event['session'] != _id) return;
    if (event['released'] != null) {
      _end(const PreviewCancelled());
      _onReleased?.call();
      return;
    }
    final hold = event['hold'];
    if (hold is String) {
      _waiting = true;
      _question++;
      if (hold == 'idle') {
        _onIdle?.call(event['idleMetered'] == true);
      } else {
        unawaited(_hold(event));
      }
      return;
    }
    final error = event['error'];
    if (error is String) {
      final shown = value.isInitialized;
      _end(PreviewStreamFailure(error));
      if (shown) value = VideoPlayerValue.erroneous(error);
      return;
    }
    if (_waiting && event['waiting'] != true) {
      _waiting = false;
      _question++;
      _onProceed?.call();
      if (_gone) return;
    }
    Duration ms(String key) =>
        Duration(milliseconds: (event[key] as num? ?? 0).toInt());
    final duration = ms('duration');
    value = value.copyWith(
      duration: duration,
      size: Size(
        (event['width'] as num? ?? 0).toDouble(),
        (event['height'] as num? ?? 0).toDouble(),
      ),
      position: ms('position'),
      buffered: [DurationRange(Duration.zero, ms('buffered'))],
      isInitialized: value.isInitialized || event['first'] == true,
      isPlaying: event['playing'] == true,
      isBuffering: event['buffering'] == true,
      isCompleted: event['ended'] == true,
      volume: (event['volume'] as num?)?.toDouble(),
    );
    if (value.isInitialized) {
      settle();
      if (!_shown.isCompleted) _shown.complete();
    }
  }

  Future<void> _hold(Map event) async {
    final question = _question;
    final network = event['network'] as String?;
    try {
      await _ask(
        PreviewHold(
          metered: network != null,
          receivedBytes: (event['received'] as num? ?? 0).toInt(),
          totalBytes: (event['total'] as num?)?.toInt(),
        ),
      );
    } catch (error) {
      if (question == _question) fail(error);
      return;
    }
    // The network may have changed while the question was open.
    if (question == _question) load(approved: network);
  }

  /// Gives up before the first picture.
  void fail(Object error) {
    if (!_ready.isCompleted) _ready.completeError(error);
  }

  /// Accepts a stream that waits for the user before its first picture.
  void settle() {
    if (!_ready.isCompleted) _ready.complete();
  }

  /// Completes with the first picture, or when there will never be one.
  Future<void> get shown => _shown.future;

  /// The native player is gone already.
  void _end(Object error) {
    _gone = true;
    _question++;
    unawaited(_subscription.cancel());
    fail(error);
    if (!_shown.isCompleted) _shown.complete();
  }

  /// The user asked for this video. [approved] is the metered network they
  /// agreed to, for this playback only.
  void load({String? approved}) => _send('load', {'approved': approved});

  /// Completes with the first picture, or with [settle].
  @override
  Future<void> initialize() => _ready.future;

  @override
  Future<void> play() async {
    if (_gone) return;
    value = value.copyWith(isPlaying: true, isCompleted: false);
    _send('play');
  }

  @override
  Future<void> pause() async {
    if (_gone) return;
    value = value.copyWith(isPlaying: false);
    _send('pause');
  }

  /// Also withdraws the consent to use mobile data.
  void pauseForBackground() {
    if (_gone) return;
    value = value.copyWith(isPlaying: false);
    _send('pause', {'reason': 'background'});
  }

  @override
  Future<void> seekTo(Duration position) async {
    if (_gone) return;
    value = value.copyWith(position: position, isCompleted: false);
    _send('seek', {'position': position.inMilliseconds});
  }

  @override
  Future<void> setVolume(double volume) async {
    if (_gone) return;
    value = value.copyWith(volume: volume);
    _send('volume', {'volume': volume});
  }

  @override
  Future<void> setLooping(bool looping) async {
    if (_gone) return;
    value = value.copyWith(isLooping: looping);
    _send('loop', {'loop': looping});
  }

  @override
  Future<Duration?> get position async => value.position;

  @override
  Future<void> dispose() async {
    if (!_gone) {
      _end(const PreviewCancelled());
      _send('release');
    }
    // The viewer may give up the player from inside one of its notifications.
    await Future<void>.value();
    await super.dispose();
  }
}

/// The picture of [controller], streamed or not.
Widget previewVideoView(VideoPlayerController controller) =>
    controller is StreamPreviewController
    ? Texture(textureId: controller.textureId)
    : VideoPlayer(controller);
