// v1.6 background task host. Runs in the FlutterEngine started by HostService
// (no Activity). Handles a submitted task end-to-end: extract link → parse →
// download → save to album → write history, then asks the native side to
// refresh the main UI / show an error notification.

import 'dart:async';
import 'dart:io' show FileSystemException;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../core/dev_log.dart';
import '../core/error_copy.dart';
import '../core/models.dart';
import '../core/media_request.dart';
import '../services/crash_report.dart';
import '../services/media_request_policy.dart';
import '../services/site_registry.dart';
import '../services/download_manager.dart';
import '../services/download_status_display.dart';
import '../services/download_claims.dart';
import '../services/clipboard_guard.dart';
import '../services/gallery_locator_service.dart';
import '../services/history_db.dart';
import '../services/drive_backup_state.dart' show DriveBackupCoordinator;
import '../services/links.dart';
import '../services/network_status.dart';
import '../services/parse_service.dart';
import '../services/preview_hd_cache.dart';
import '../services/preview_resources.dart';
import '../services/preview_stream.dart' show previewStreamKeyOf;
import '../services/shared_preview_cache.dart';
import '../services/settings.dart';
import '../services/update_service.dart';

const String _channelName = 'easysave/bgtask';

/// Deadlines for every await on a native channel in a background task
/// (v1.11 batch 3).
///
/// Build 55 device report: after the background engine had been destroyed for
/// being idle and then rebuilt, a submitted task logged `submit: mode=select
/// urls=1 source=bubble` and nothing else — no ShortLink, no ParseWebView, no
/// batch — while the notification stayed on 「准备中」. Any await on a channel
/// the rebuilt engine had not (re)registered, or on a platform call that never
/// answers, stops the whole task silently, because the step after it never
/// runs and nobody ever calls `idle`.
///
/// Now every such await has a deadline and a safe default, and every step logs
/// how long it took, so the log says exactly where a task stalled.
@visibleForTesting
Duration backgroundNativeTimeout = const Duration(seconds: 3);

/// Deadline of a startup step that is *supposed* to be quick: reading the
/// settings, asking the connectivity plugin, starting the parser and the
/// downloader.
///
/// It must never wrap work whose cost grows with the post: starting a batch
/// does one storage preflight per file (a ranged request), so an 8-image post
/// needs about 10 s and a 9-image one more. Build 56 put this deadline around
/// `batch-start`, and every 8+ image post was then logged as
/// `step=batch-start TIMEOUT -> safe default -> gave up`: the batch kept
/// downloading while the user was told 开始下载失败 (v1.11 build 57).
@visibleForTesting
Duration backgroundStepTimeout = const Duration(seconds: 10);

/// Longest a parse may take before the task gives up on that link. Parsing is
/// not a channel call (it drives a WebView), so it gets its own budget.
const Duration _parseTimeout = Duration(seconds: 120);

// Test seams (v1.11 batch 3): let a test drive the submit pipeline — including
// a rebuilt engine — without a device, a network or a WebView.
@visibleForTesting
Future<AppSettings> Function()? backgroundSettingsForTesting;

@visibleForTesting
Future<void> Function()? backgroundParserInitForTesting;

@visibleForTesting
Future<void> Function()? backgroundDownloadsInitForTesting;

@visibleForTesting
Future<ParsedPost> Function(
  String url, {
  required String source,
  Future<void> Function()? onCacheMiss,
})?
backgroundParseForTesting;

@visibleForTesting
Future<DownloadBatch> Function(
  ParsedPost post,
  List<int> indices,
  AppSettings settings, {
  void Function(DownloadBatch)? onBatchReady,
})?
backgroundStartBatchForTesting;

/// Told the tags of a batch that [backgroundStartBatchForTesting] starts.
@visibleForTesting
void Function(DownloadTagDraft tags)? backgroundBatchTagsForTesting;

/// When set, the select-mode flow uses this to produce panel items instead of
/// going through the real gallery-lookup + media-policy construction (which
/// requires native plugins unavailable in unit tests).
@visibleForTesting
List<Map<String, Object?>> Function(ParsedPost post)?
    backgroundSelectPanelItemsForTesting;

/// Pending "选择下载" panel: completed by the native panel's result callback.
typedef _Selection = ({List<int> indices, List<int> tagIds});
Completer<_Selection?>? _selectCompleter;

DownloadTagDraft nativeDownloadTags(List<int> ids, Iterable<int> offered) {
  final allowed = offered.toSet();
  return DownloadTagDraft.fromChoices([
    for (final id in ids.where(allowed.contains).toSet())
      if (id == newFavoriteTagId) historyFavoriteTag else id,
  ]);
}

/// 收藏 in the native panel while no post has it yet: picking it creates the
/// tag together with the link.
const newFavoriteTagId = -1;

/// The tags the native panel offers for a post: 收藏 first, then every tag by
/// its last use. [markLinked] shows the ones the post already has as added.
Future<List<Map<String, Object>>> _offeredTags(
  MethodChannel channel,
  String key, {
  bool markLinked = true,
}) async {
  final offered = <Map<String, Object>>[];
  try {
    final catalog = await (await HistoryDb.instance()).downloadTagCatalog(key);
    final linked = {
      if (markLinked)
        for (final tag in catalog.byPost[key] ?? const <HistoryTag>[]) tag.id,
    };
    for (final tag in catalog.tags) {
      offered.add({
        'id': tag.id,
        'name': tag.name,
        'linked': linked.contains(tag.id),
        if (tag.isFavorite) 'favorite': true,
      });
    }
  } catch (_) {
    await _log(channel, 'SELECT reason=tag_read_failed');
  }
  if (!offered.any((tag) => tag['favorite'] == true)) {
    offered.insert(0, {
      'id': newFavoriteTagId,
      'name': historyFavoriteTag,
      'linked': false,
      'favorite': true,
    });
  }
  return offered;
}

/// What to tell about the tags of [batch]. Tags that were left out are told
/// even with [toasts] off: nothing else would show it.
String? downloadTagToast(DownloadBatch batch, {required bool toasts}) =>
    toasts || batch.skippedTags > 0 ? batch.tagNotice : null;

ParsedPost? _activeSelectPost;
final Map<int, PreviewHdCancelToken> _bubbleHdTokens = {};
final _bubblePublished = <int, PreviewHdEntry>{};
final _bubbleDiscards = <String, Future<void>>{};

/// Entry point executed by [HostService]'s FlutterEngine (see `backgroundMain`
/// in `main.dart`).
void backgroundEntry() {
  WidgetsFlutterBinding.ensureInitialized();
  CrashReport.install();
  // This isolate owns the batches it starts: it is the only one allowed to
  // save them to the album and write their history record (the main isolate
  // reads the same SharedPreferences snapshots and must ignore them).
  DownloadManager.owner = DownloadBatch.sourceBackground;
  HistoryDb.engine = 'background';
  final channel = MethodChannel(_channelName);
  channel.setMethodCallHandler((call) async {
    switch (call.method) {
      case 'submit':
        await _handleSubmit(channel, (call.arguments as Map?) ?? const {});
        break;
      case 'selectResult':
        final args = (call.arguments as Map?) ?? const {};
        final raw = args['indices'] as List?;
        final picked = raw == null
            ? null
            : [for (final e in raw) (e as num).toInt()];
        final c = _selectCompleter;
        _selectCompleter = null;
        _activeSelectPost = null;
        _bubblePublished.clear();
        for (final t in _bubbleHdTokens.values) {
          t.cancel();
        }
        _bubbleHdTokens.clear();
        if (c != null && !c.isCompleted) {
          c.complete(picked == null ? null : (
            indices: picked,
            tagIds: (args['tagIds'] as List? ?? const []).whereType<int>().toList(),
          ));
        }
        break;
      case 'previewHdDecodeFailed':
        final args = call.arguments as Map? ?? const {};
        final idx = (args['index'] as num?)?.toInt();
        final entry = _bubblePublished[idx];
        // Never construct a file from a platform argument.
        if (entry == null || entry.file.path != args['path']) return null;
        _bubblePublished.remove(idx);
        final discard = PreviewHdCache.instance.discardUndecodable(entry)
            .onError<FileSystemException>((_, _) {});
        _bubbleDiscards[entry.key] = discard;
        try {
          await discard;
        } finally {
          if (identical(_bubbleDiscards[entry.key], discard)) {
            _bubbleDiscards.remove(entry.key);
          }
        }
        break;
      case 'loadPreviewHd':
        final args = (call.arguments as Map?) ?? const {};
        final idx = (args['index'] as num?)?.toInt() ?? -1;
        final post = _activeSelectPost;
        if (post == null || idx < 0 || idx >= post.items.length) return null;
        final item = post.items[idx];
        if (item.type == 'video' || (item.isGif ?? false)) return null;
        _bubbleHdTokens.remove(idx)?.cancel();
        final token = PreviewHdCancelToken();
        _bubbleHdTokens[idx] = token;
        try {
          if (_bubbleDiscards.isNotEmpty) {
            await Future.wait(_bubbleDiscards.values.toList());
            if (token.isCancelled) return null;
          }
          final res = await PreviewHdCache.instance.loadHdImage(
            platform: post.platform,
            postId: post.id,
            itemIndex: idx + 1,
            item: item,
            cancelToken: token,
            entry: 'bubble',
          );
          if (token.isCancelled || !identical(post, _activeSelectPost)) return null;
          final entry = res.entry;
          if (entry != null) _bubblePublished[idx] = entry;
          return entry?.file.path;
        } finally {
          if (identical(_bubbleHdTokens[idx], token)) {
            _bubbleHdTokens.remove(idx);
          }
        }
      case 'cancelPreviewHd':
        final args = (call.arguments as Map?) ?? const {};
        final idx = (args['index'] as num?)?.toInt();
        if (idx != null) {
          _bubbleHdTokens.remove(idx)?.cancel();
        } else {
          for (final t in _bubbleHdTokens.values) {
            t.cancel();
          }
          _bubbleHdTokens.clear();
        }
        break;
      case 'mediaPolicyRejected':
        final values = call.arguments as Map? ?? const {};
        final code = values['code'] as String? ?? 'REQUEST_URL_REJECTED';
        final host = values['host'] as String? ?? '';
        final field = values['field'] as String? ?? '';
        final shape = values['shape'] as String? ?? '';
        if (RegExp(r'^REQUEST_[A-Z_]+$').hasMatch(code) &&
            RegExp(r'^[a-z0-9.:-]{0,253}$').hasMatch(host) &&
            RegExp(
              r'^(thumbRequest|imageRequest|videoRequest)$',
            ).hasMatch(field) &&
            RegExp(
              r'^(empty|relative|protocol-relative|scheme=[a-z][a-z0-9+.-]*)$',
            ).hasMatch(shape)) {
          await DevLog.write(
            'RequestPolicy',
            '$code host=$host${code == 'REQUEST_URL_REJECTED' ? ' field=$field shape=$shape' : ''}',
          );
        }
        break;
    }
    return null;
  });
  channel.invokeMethod('ready');
}

Future<void> _invoke(
  MethodChannel channel,
  String method, [
  dynamic args,
]) async {
  try {
    await channel
        .invokeMethod<void>(method, args)
        .timeout(backgroundNativeTimeout);
  } on TimeoutException {
    // A channel that is silent must not stop the task; DevLog has its own
    // guard, so this line cannot hang either.
    unawaited(
      DevLog.write(
        'BgTask',
        'event=native_timeout call=$method '
            'after=${backgroundNativeTimeout.inMilliseconds}ms',
      ),
    );
  } catch (_) {
    // Channel may be gone; nothing else we can do in a headless isolate.
  }
}

/// Runs one startup step (a native channel, a plugin, a settings read) with a
/// deadline and a safe default.
///
/// Returns null when the step timed out or failed; the caller then continues
/// with what it has, exactly as if the step had reported "unknown". Nothing
/// here decides behaviour beyond that default.
///
/// Only work that is *supposed* to be quick may be wrapped in this: a step whose
/// cost grows with the post (parsing, starting a batch, downloading) gets no
/// fixed deadline, because a slow-but-healthy step must never be read as a
/// failure (v1.11 build 57).
Future<T?> _step<T>(
  MethodChannel channel,
  String name,
  Future<T> Function() run, {
  Duration? timeout,
}) async {
  final watch = Stopwatch()..start();
  try {
    final value = await run().timeout(timeout ?? backgroundStepTimeout);
    unawaited(_log(channel, 'step=$name ok ${watch.elapsedMilliseconds}ms'));
    return value;
  } on TimeoutException {
    unawaited(
      _log(
        channel,
        'step=$name TIMEOUT after=${watch.elapsedMilliseconds}ms '
        '-> safe default',
      ),
    );
    return null;
  } catch (e) {
    unawaited(
      _log(
        channel,
        'step=$name FAILED type=${e.runtimeType} '
        'after=${watch.elapsedMilliseconds}ms -> safe default',
      ),
    );
    return null;
  }
}

/// The app's parse entry point; a test replaces it through
/// [backgroundParseForTesting].
Future<ParsedPost> _parsePost(
  String url, {
  required String source,
  Future<void> Function()? onCacheMiss,
}) async {
  final injected = backgroundParseForTesting;
  if (injected != null) {
    return injected(url, source: source, onCacheMiss: onCacheMiss);
  }
  final outcome = await parsePostOutcome(
    url,
    source: source,
    onCacheMiss: onCacheMiss,
  );
  return outcome.data;
}

/// Starts the batch through [DownloadManager]; a test replaces it through
/// [backgroundStartBatchForTesting].
Future<DownloadBatch> _startBatch(
  ParsedPost post,
  List<int> indices,
  AppSettings settings, {
  required DownloadTagDraft tags,
  void Function(DownloadBatch)? onBatchReady,
}) {
  final injected = backgroundStartBatchForTesting;
  if (injected != null) {
    backgroundBatchTagsForTesting?.call(tags);
    return injected(post, indices, settings, onBatchReady: onBatchReady);
  }
  final author = post.author.name ?? '';
  return DownloadManager.instance.startBatch(
    post,
    indices,
    album: settings.albumName,
    nameFor: (label, seq, ext) =>
        settings.fileName(postId: post.id, seq: seq, author: author),
    tags: tags,
    requestGalleryAccess: false,
    onBatchReady: onBatchReady,
  );
}

/// Log to the native sink. The message is scrubbed first: URLs lose their
/// query parameters (xsec_token, share_id, ...) and cookie/token-ish values
/// are redacted, so nothing sensitive can reach logcat.
Future<void> _log(MethodChannel channel, String msg) =>
    _invoke(channel, 'log', DevLog.scrub(msg));

/// Starts one batch and reports it the moment it is queued (v1.11 build 57).
///
/// A batch is "started" as soon as it is registered and its jobs are queued:
/// `DOWNLOAD started` and the bubble progress go out then, and the per-file
/// preflight (a storage check per file, which is why a big post needs 10 s or
/// more) continues in the background. Nothing here has a deadline, and a start
/// that fails *after* the batch was queued keeps the batch's own reporting:
/// the real outcome of the download is what the user sees.
///
/// Returns normally once the batch was queued; rethrows when the start failed
/// before anything was queued (no album access, nothing left to download), so
/// the caller can report it exactly as before.
Future<void> _beginBatch(
  MethodChannel channel,
  ParsedPost post,
  List<int> indices,
  AppSettings settings,
  DateTime started,
  String url,
  bool toasts, {
  required bool selected,
  DownloadTagDraft tags = DownloadTagDraft.empty,
}) async {
  final watch = Stopwatch()..start();
  DownloadBatch? queued;
  final pending = _startBatch(
    post,
    indices,
    settings,
    tags: tags,
    onBatchReady: (batch) {
      if (tags.order.isNotEmpty) {
        unawaited(_invoke(channel, 'unmountSelectPanel'));
      }
      queued = batch;
      unawaited(recordBatchAliasUrl(batch.batchId, url));
      unawaited(
        _announceBatchStarted(
          channel,
          batch,
          started,
          url,
          toasts,
          selected: selected,
        ),
      );
    },
  );
  try {
    await pending;
  } on AlreadyDownloading {
    // An existing batch already owns these files: not a failure, and not this
    // task's to report.
    rethrow;
  } catch (e) {
    if (queued == null) rethrow;
    await _log(
      channel,
      'step=batch-start late failure type=${e.runtimeType} '
      'after=${watch.elapsedMilliseconds}ms (batch already queued)',
    );
    return;
  }
  await _log(
    channel,
    'step=batch-start ok ${watch.elapsedMilliseconds}ms '
    'files=${queued?.jobs.length ?? 0}',
  );
  if (queued?.usesNewTransferPipeline == true) {
    unawaited(
      DevLog.write(
        'V16HOST',
        'transfer_enqueue_ms=${watch.elapsedMilliseconds} files=${queued?.jobs.length ?? 0}',
      ),
    );
  }
}

/// The report of a batch that is queued: the tile and bubble switch to real
/// progress before the first file has been preflighted, and the batch is
/// watched to its end here.
Future<void> _announceBatchStarted(
  MethodChannel channel,
  DownloadBatch batch,
  DateTime started,
  String url,
  bool toasts, {
  required bool selected,
}) async {
  await _log(
    channel,
    'DOWNLOAD started ${batch.jobs.length} files items=${batch.itemTotal}'
    '${selected ? ' (selected)' : ''}',
  );
  // The toast counts items: a Live photo's still and clip are one item, so the
  // user hears the same number the bubble, the panel and the completion note
  // show (v1.11 build 58).
  if (toasts) await _toast(channel, '开始下载 ${batch.itemTotal} 项');
  await _awaitBatchAndNotify(channel, batch, started, url, toasts);
}

Future<void> _notify(MethodChannel channel, String msg) =>
    _invoke(channel, 'notify', msg);

/// Quick, glanceable feedback for a background download (share / tile /
/// bubble). Gated by the user's "后台下载结果提示" setting.
Future<void> _toast(MethodChannel channel, String msg) =>
    _invoke(channel, 'toast', msg);

/// Error notification that carries the link + code + message so tapping it can
/// open the app on the same error page as a manual parse.
Future<void> _error(
  MethodChannel channel,
  String url,
  String code,
  String message,
) =>
    _invoke(channel, 'error', {
      'url': url,
      'code': code,
      'message': displayErrorMessage(code, message),
    });

/// Drive the Quick Settings tile state (active + subtitle).
Future<void> _tile(MethodChannel channel, bool active, String? subtitle) =>
    _invoke(channel, 'tile', {'active': active, 'subtitle': subtitle});

/// Drive the floating bubble state (with optional error details so tapping the
/// error bubble can open the same error page as a manual parse).
Future<void> _bubble(
  MethodChannel channel,
  bool active,
  int done,
  int total,
  String? label,
  bool error, [
  String? url,
  String? code,
  String? message,
]) =>
    _invoke(channel, 'bubble', {
      'active': active,
      'done': done,
      'total': total,
      'label': label,
      'error': error,
      'url': url,
      'code': code,
      'message': message != null ? displayErrorMessage(code ?? ParseErrorCode.invalidPage, message) : null,
    });

/// Build the caption text (title + body) for the bubble's "复制文案".
String _captionText(ParsedPost post) {
  final parts = <String>[];
  final t = post.title?.trim() ?? '';
  if (t.isNotEmpty) parts.add(t);
  final c = post.caption?.trim() ?? '';
  if (c.isNotEmpty) parts.add(c);
  return parts.join('\n\n');
}

Future<void> _handleSubmit(
  MethodChannel channel,
  Map<dynamic, dynamic> args,
) async {
  final mode = args['mode']?.toString() ?? 'all';
  final source = args['source']?.toString() ?? 'background';
  final text = args['text']?.toString();
  var urls = (args['urls'] as List?)?.map((e) => '$e').toList() ?? <String>[];
  if (urls.isEmpty && text != null && text.isNotEmpty) {
    urls = extractLinks(text);
  }
  // Every step of a submit logs where it is: build 55 stopped right after this
  // line, and without the steps below the log could not say why.
  await _log(
    channel,
    'submit: step=received mode=$mode urls=${urls.length} source=$source',
  );
  await _invoke(channel, 'keepAlive');
  // A settings read that does not answer falls back to the defaults, so the
  // task continues (album name, name pattern and toast setting are all the
  // same values a fresh install uses).
  final settings =
      await _step<AppSettings>(
        channel,
        'settings',
        () => backgroundSettingsForTesting?.call() ?? AppSettings.load(),
      ) ??
      AppSettings();
  final toasts = settings.backgroundToast;
  final emptyHint = args['hint']?.toString() ?? '没有可解析的链接';

  if (urls.isEmpty) {
    await _log(channel, 'no supported link in input');
    await _invoke(channel, 'toast', emptyHint);
    await _invoke(channel, 'stop');
    return;
  }
  if (toasts) await _toast(channel, '下载准备中…');

  // Connectivity is display only; an unknown state counts as online and the
  // downloader decides for itself.
  await _step<void>(channel, 'network', () => NetworkStatus.instance.start());
  await _log(channel, 'step=network online=${NetworkStatus.instance.online}');

  await _step<void>(
    channel,
    'parser-init',
    () =>
        backgroundParserInitForTesting?.call() ?? ParserManager.instance.init(),
  );
  await _step<void>(
    channel,
    'downloads-init',
    () =>
        backgroundDownloadsInitForTesting?.call() ??
        DownloadManager.instance.init(),
  );

  var anyStarted = false;
  // 长按"全部下载": asked once per submit, for every link in the text.
  final asksTags = mode == 'all_tags';
  DownloadTagDraft? chosenTags;
  var tagsCancelled = false;
  for (final raw in urls) {
    final url = raw.trim();
    if (url.isEmpty) continue;
    unawaited(
      markBubbleLinkActive(url).timeout(
        backgroundNativeTimeout,
        onTimeout: () {},
      ),
    );
    final started = DateTime.now();
    final sw = Stopwatch()..start();
    try {
      final parseSource = mode == 'select'
          ? 'bubble_select'
          : 'bubble_background';
      await _log(channel, 'step=parse begin source=$parseSource');
      await _invoke(channel, 'parseStarted', {'source': parseSource});
      final post = await _parsePost(
        url,
        source: parseSource,
        onCacheMiss: () async {
          await _notify(channel, '正在解析…');
          await _tile(channel, true, '解析中…');
          await _bubble(channel, true, 0, 0, '解析中…', false);
        },
      ).timeout(_parseTimeout);
      await _log(channel, 'step=parse done ${sw.elapsedMilliseconds}ms');
      await _invoke(channel, 'parseFinished', {
        'result': 'ok',
        'elapsedMs': sw.elapsedMilliseconds,
      });
      if (mode == 'caption') {
        final cap = _captionText(post);
        // The headless engine has no PlatformPlugin, so Clipboard.setData would
        // hang; set it natively via HostService instead.
        await _invoke(channel, 'clipboard', cap);
        await _log(channel, 'CAPTION copied ${cap.length} chars');
        anyStarted = true;
        await _tile(channel, false, null);
        await _bubble(channel, false, 1, 1, null, false);
        if (toasts) await _toast(channel, '文案已复制');
        await _notify(channel, '文案已复制到剪贴板');
        await _invoke(channel, 'idle');
        continue;
      }
      final tagsOnly = asksTags && chosenTags == null && post.items.isNotEmpty;
      if (mode == 'select' || tagsOnly) {
        if (post.items.isEmpty) {
          await _notify(channel, '该帖子没有可保存的内容');
          break;
        }
        var completer = Completer<_Selection?>();
        _selectCompleter = completer;
        List<Map<String, Object?>> panelItems;
        final testPanelItems = backgroundSelectPanelItemsForTesting;
        if (tagsOnly) {
          panelItems = const [];
        } else if (testPanelItems != null) {
          panelItems = testPanelItems(post);
        } else {
        // Which items of this post were already downloaded (so the panel can
        // mark them and the user can just fetch what is missing).
        final savedIdx = <int>{};
        final savedAssets = <int, String>{};
        try {
          final found = await GalleryLocatorService.instance
              .findDownloadedAssets(post, refreshAlbum: true)
              .timeout(backgroundStepTimeout);
          for (final entry in found.entries) {
            savedIdx.add(entry.key);
            final id = entry.value.id;
            if (id.isNotEmpty) savedAssets[entry.key] = id;
          }
        } catch (e) {
          await _log(
            channel,
            'SELECT history lookup failed type=${e.runtimeType}',
          );
        }
        final site = SiteRegistry.current.byId(post.platform);
        if (site == null) {
          throw const MediaPolicyException('REQUEST_SITE_REJECTED', '');
        }
        final mediaPolicy = MediaRequestPolicy(site);
        Future<Map<String, Object?>> nativeRequirement(
          MediaRequestResource resource,
          String identity,
        ) async {
          final uri = mediaPolicy.validate(resource);
          if (resource.role == MediaResourceRole.image ||
              resource.role == MediaResourceRole.poster ||
              (resource.role == MediaResourceRole.fallback &&
                  resource.fallbackFor != MediaResourceRole.video)) {
            return {
              'cacheIdentity': safeCacheLabel(identity),
              'cacheKey': opaquePreviewKey(identity),
              if (resource.request.expiresAt != null)
                'expiresAtMs':
                    resource.request.expiresAt!.millisecondsSinceEpoch,
              'sharedImageKey': SharedThumbnailCache.instance.registerResource(
                mediaPolicy,
                resource,
                identity: identity,
              ),
            };
          }

          final requiresCookie = resource.request.cookieDomains.any(
            (domain) => uri.host == domain || uri.host.endsWith('.$domain'),
          );
          if (requiresCookie) return {'requiresAppPreview': true};
          final authorized = await mediaPolicy.authorize(resource);
          return {
            'url': authorized.uri.toString(),
            'headers': authorized.headers,
            'mediaHosts': (site.data['download'] as Map)['mediaHosts'],
            if (resource.request.expiresAt != null)
              'expiresAtMs': resource.request.expiresAt!.millisecondsSinceEpoch,
          };
        }

        panelItems = <Map<String, Object?>>[];
        for (var i = 0; i < post.items.length; i++) {
          final item = post.items[i];
          final identity = thumbnailIdentity(
            post.platform,
            post.id,
            item.cacheItemIndex ?? i,
            item.type == 'video' ? 'poster' : 'thumb',
          );
          final resources = mediaPolicy.resourcesFor(item);
          final thumbUrl =
              item.thumbnailUrl ??
              (item.type != 'video'
                  ? item.url
                  : item.posterUrl != null &&
                        item.posterUrl != item.url &&
                        item.posterUrl != item.videoUrl
                  ? item.posterUrl
                  : item.videoUrl != null && item.videoUrl != item.url
                  ? item.url
                  : null);
          final fullIdentity = item.thumbnailUrl == null
              ? identity
              : thumbnailIdentity(post.platform, post.id, i, 'image');
          Future<Map<String, Object?>> forUrl(
            String? url, {
            bool full = false,
          }) async {
            if (url == null || url.isEmpty) return {'requiresAppPreview': true};
            final resource = resources.where((r) => r.url == url).firstOrNull;
            if (resource == null) {
              mediaPolicy.rejectResource(url);
            }
            return nativeRequirement(resource, full ? fullIdentity : identity);
          }

          Future<List<Map<String, Object?>>> imageFallbacks(
            String? url, {
            bool full = false,
          }) async {
            final candidates = previewImageCandidates(resources, url);
            return [
              for (final resource in candidates.skip(1))
                await nativeRequirement(
                  resource,
                  full ? fullIdentity : identity,
                ),
            ];
          }

          panelItems.add({
            if ((item.width ?? 0) > 0) 'imageWidth': item.width!.toInt(),
            if ((item.height ?? 0) > 0) 'imageHeight': item.height!.toInt(),
            'gif': item.isGif ?? false,
            'hasSeparateThumb': thumbUrl != null && thumbUrl != item.url,
            'thumbRequest': await forUrl(thumbUrl),
            'imageRequest': await forUrl(item.url, full: true),
            'thumbFallbacks': await imageFallbacks(thumbUrl),
            'imageFallbacks': await imageFallbacks(item.url, full: true),
            'videoRequest': {
              ...await forUrl(item.videoUrl ?? item.url),
              // The viewer of the App finds the same video under this key.
              'streamKey': previewStreamKeyOf(
                post.platform,
                post.id,
                item.cacheItemIndex ?? i,
              ),
            },
            'video': item.type == 'video',
            'live':
                item.type == 'live' &&
                item.videoUrl != null &&
                item.videoUrl!.isNotEmpty,
            'openOnHold': post.platform == 'tiktok' && item.type == 'video',
            'saved': savedIdx.contains(i),
            // MediaStore id of the saved copy: the panel opens that file
            // directly for a fullscreen preview instead of fetching the
            // original again.
            if (savedAssets[i] != null) 'savedMediaId': savedAssets[i],
          });
        }
        } // else (real panel items construction)
        _bubblePublished.clear();
        _activeSelectPost = post;
        // Every tag; the panel shows those of the post first.
        final offeredTags = !tagsOnly && testPanelItems != null
            ? const <Map<String, Object>>[]
            : await _offeredTags(
                channel,
                DriveBackupCoordinator.postKey(post.platform, post.id),
                // One answer serves every link, so nothing counts as added.
                markLinked: urls.length == 1 || !tagsOnly,
              );
        await _invoke(channel, 'showSelectPanel', {
          if (offeredTags.isNotEmpty) 'recentTags':offeredTags,
          if (tagsOnly) 'tagsOnly': true,
          'stickyPreview': settings.bubblePreviewSticky,
          'postUrl': url,
          'postTitle': post.title,
          'aiLabel': post.aiLabel?.toJson(),
          'items': panelItems,
        });
        // Keep the engine alive while the user picks.
        final picker = Timer.periodic(
          const Duration(seconds: 20),
          (_) => _invoke(channel, 'keepAlive'),
        );
        var cancelled = false;
        try {
          while (true) {
            final selection = await completer.future;
            _selectCompleter = null;
            final tags = nativeDownloadTags(selection?.tagIds ?? [],
                offeredTags.where((e)=>e['linked']!=true).map((e)=>e['id'] as int));
            final indices = selection == null
                ? const <int>[]
                : tagsOnly
                ? [for (var i = 0; i < post.items.length; i++) i]
                : selection.indices;
            if (tags.order.isEmpty || indices.isEmpty) {
              await _invoke(channel, 'unmountSelectPanel');
            }
            if (indices.isEmpty) {
              cancelled = true;
              tagsCancelled = tagsOnly;
              await _log(channel, 'SELECT cancelled');
              await _tile(channel, false, null);
              await _bubble(channel, false, 0, 0, null, false);
              await _invoke(channel, 'idle');
              break;
            }
            try {
              await _beginBatch(channel,post,indices,settings,started,url,toasts,
                selected:!tagsOnly,tags:tags);
              anyStarted = true;
              if (tagsOnly) chosenTags = tags;
              break;
            } catch (error) {
              if (tags.order.isEmpty) rethrow;
              completer = Completer<_Selection?>();
              _selectCompleter = completer;
              _activeSelectPost = post;
              final retry = await channel.invokeMethod<bool>('retrySelectPanel')
                  .timeout(backgroundNativeTimeout);
              if (retry != true) rethrow;
              await _toast(channel, error is AlreadyDownloading ? '已在下载中' : '加入下载队列失败，请重试');
            }
          }
        } finally {
          picker.cancel();
          _selectCompleter = null;
          _activeSelectPost = null;
        }
        // Nothing was started for a cancelled panel, so the rest of the links
        // is left alone too.
        if (tagsOnly && !cancelled) continue;
        break;
      }
      if (post.items.isEmpty) {
        await _log(
          channel,
          'PARSE OK but no items (${sw.elapsedMilliseconds}ms)',
        );
        await _notify(channel, '该帖子没有可保存的内容');
        continue;
      }
      await _beginBatch(
        channel,
        post,
        [for (var i = 0; i < post.items.length; i++) i],
        settings,
        started,
        url,
        toasts,
        selected: false,
        tags: chosenTags ?? DownloadTagDraft.empty,
      );
      anyStarted = true;
      unawaited(clearBubbleLinkActive(url));
    } on TimeoutException {
      await _log(
        channel,
        'step=parse TIMEOUT after=${_parseTimeout.inSeconds}s',
      );
      if (toasts) await _toast(channel, '解析超时，请重试');
      await _tile(channel, false, null);
      await _bubble(
        channel,
        false,
        0,
        0,
        null,
        true,
        url,
        ParseErrorCode.invalidPage,
        '解析超时',
      );
      await _error(channel, url, ParseErrorCode.invalidPage, '解析超时');
    } on AlreadyDownloading {
      if (toasts) await _toast(channel, '已在下载中');
      await _tile(channel, false, null);
      await _bubble(channel, false, 0, 0, null, false);
      await _invoke(channel, 'idle');
      // This request is handled by an existing batch, not a parse failure.
      anyStarted = true;
    } on ParseFailure catch (e) {
      final safeMessage = displayErrorMessage(e.code, e.message);
      await _log(
        channel,
        'PARSE FAIL[${e.code}] (${sw.elapsedMilliseconds}ms)',
      );
      if (e.code == ParseErrorCode.loginRequired) {
        if (toasts) await _toast(channel, '需要登录：$safeMessage');
      } else if (toasts) {
        await _toast(channel, '解析失败：$safeMessage');
      }
      await _tile(channel, false, null);
      await _bubble(channel, false, 0, 0, null, true, url, e.code, safeMessage);
      await _error(channel, url, e.code, safeMessage);
    } on MediaPolicyException catch (e) {
      await _log(channel, 'REQUEST POLICY ${e.code} host=${e.host}');
      if (toasts) await _toast(channel, '该资源地址不在允许范围内');
      await _tile(channel, false, null);
      await _bubble(
        channel,
        false,
        0,
        0,
        null,
        true,
        null,
        e.code,
        '该资源地址不在允许范围内',
      );
      await _error(channel, '', e.code, '该资源地址不在允许范围内');
    } catch (e) {
      await _log(
        channel,
        'ERROR (${sw.elapsedMilliseconds}ms) type=${e.runtimeType}',
      );
      final safeMessage = displayErrorMessage(ParseErrorCode.invalidPage, null);
      if (toasts) await _toast(channel, '处理失败');
      await _tile(channel, false, null);
      await _bubble(
        channel,
        false,
        0,
        0,
        null,
        true,
        url,
        ParseErrorCode.invalidPage,
        safeMessage,
      );
      await _error(channel, url, ParseErrorCode.invalidPage, safeMessage);
    } finally {
      unawaited(
        clearBubbleLinkActive(url).timeout(
          backgroundNativeTimeout,
          onTimeout: () {},
        ),
      );
    }
  }

  if (!anyStarted && !tagsCancelled) {
    await _tile(channel, false, null);
    await _bubble(channel, false, 0, 0, null, true);
    await _invoke(channel, 'idle');
  }
}

/// Keep the engine alive while the batch downloads, then report the outcome
/// (log + notification), ask the UI to refresh, and go idle.
Future<void> _awaitBatchAndNotify(
  MethodChannel channel,
  DownloadBatch batch,
  DateTime started,
  String url,
  bool toasts,
) async {
  final keepAlive = Timer.periodic(
    const Duration(seconds: 20),
    (_) => _invoke(channel, 'keepAlive'),
  );
  final total = batch.itemTotal;
  var lastDone = -1;
  var failed = 0;
  try {
    while (!batch.isTerminal) {
      if (batch.usesNewTransferPipeline) {
        await DownloadManager.instance.syncTransferBatchesFromSnapshot();
      }
      final updated = await DownloadManager.instance.reloadBatchSnapshot(batch.batchId);
      if (updated != null) {
        batch = updated;
      }
      // Every number reported here counts items, not files: a Live photo's
      // still and clip are one item and the batch only counts it once
      // (v1.11 build 58).
      final done = batch.itemDone;
      final status = resolveDownloadStatus(batch: batch);
      final bubbleLabel = status.isStorageFull
          ? status.shortLabel
          : (status.isUserPaused
              ? '已暂停'
              : (status.isWaitingNetwork
                  ? '等待网络'
                  : (status.isFinishing
                      ? status.label
                      : (status.isInterrupted
                          ? status.shortLabel
                          : (status.isFailed ? '下载失败' : null)))));
      if (done != lastDone || status.isFinishing || status.isStorageFull || status.isUserPaused) {
        lastDone = done;
        await _tile(channel, true, '$done/$total');
        await _bubble(channel, true, done, total, bubbleLabel, false);
      }
      if (batch.isTerminal) break;
      await Future<void>.delayed(const Duration(milliseconds: 500));
    }
    // Give _afterTerminal() (gallery link + history write) time to run.
    await Future<void>.delayed(const Duration(milliseconds: 1000));
    if (batch.pendingTags.order.isNotEmpty) {
      final deadline = Stopwatch()..start();
      while (deadline.elapsed < backgroundStepTimeout) {
        final latest = await DownloadManager.instance.reloadBatchSnapshot(batch.batchId);
        if (latest == null) break;
        batch = latest;
        if (batch.historyWritten || batch.pendingTags.order.isEmpty) break;
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
    }
    final tagToast = downloadTagToast(batch, toasts: toasts);
    if (tagToast != null) await _toast(channel, tagToast);
    final ok = batch.itemDone;
    failed = batch.itemFailed;
    final secs = DateTime.now().difference(started).inSeconds;
    if (failed > 0) {
      await _log(
        channel,
        'DOWNLOAD failed: $ok/$total ok, $failed failed, ${secs}s '
        '(files=${batch.doneCount}/${batch.jobs.length}, '
        'failedFiles=${batch.failedCount})',
      );
      if (toasts) await _toast(channel, '下载失败：成功 $ok/$total 项');
    } else {
      await _log(
        channel,
        'DOWNLOAD done: $ok/$total in ${secs}s '
        '(files=${batch.doneCount}/${batch.jobs.length})',
      );
      // 图片格式 (v1.11 batch 3): say when the original bytes were kept in a
      // container this device may not display, or when JPEG was asked for and
      // no jpeg candidate existed.
      final formatNote = imageFormatCompletionNote(batch);
      if (toasts) {
        await _toast(
          channel,
          formatNote == null
              ? '下载完成：$ok/$total 项'
              : '下载完成：$ok/$total 项 · $formatNote',
        );
      }
    }
    await _invoke(channel, 'historyChanged');
  } finally {
    keepAlive.cancel();
    await _tile(channel, false, null);
    await _bubble(
      channel,
      false,
      batch.itemDone,
      total,
      null,
      failed > 0,
      failed > 0 ? url : null,
      failed > 0 ? ParseErrorCode.invalidPage : null,
      failed > 0 ? '下载失败' : null,
    );
    await _invoke(channel, 'idle');
  }
}
