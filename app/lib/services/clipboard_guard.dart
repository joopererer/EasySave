// Pure decisions behind the parse tab's clipboard prompt and stale-input
// handling. Kept free of Flutter / database imports so they are unit-tested.

import '../metadata/url_normalizer.dart';
import 'links.dart';
import 'site_registry.dart';

/// A history entry reduced to what link matching needs.
typedef KnownPost = ({String postUrl, String postId});

/// Host + path without "www." and trailing slashes; query and fragment are
/// ignored so tracking parameters never defeat the comparison.
String linkKey(String url) {
  try {
    final uri = Uri.parse(url.trim());
    final host = uri.host.replaceFirst('www.', '');
    return '$host${uri.path}'.replaceAll(RegExp(r'/+$'), '');
  } catch (_) {
    return url.trim();
  }
}

/// Best-effort post identity for a link: XHS note id (24-hex or alphanumeric),
/// Douyin/TikTok video/note id, Instagram shortcode, X status id, Bilibili BV/av id, Weibo detail id.
String? postIdOfUrl(String url) {
  final site = SiteRegistry.current.match(url.trim());
  final uri = Uri.tryParse(url.trim());
  return site == null || uri == null ? null : site.sourceId(uri);
}

/// True when [link] matches a history entry by canonical url or post id.
/// [resolvedUrl] is the redirect target of a short link (optional); it lets
/// an xhslink match the record stored under its canonical url.
bool isLinkKnown(
  String link,
  Iterable<KnownPost> records, {
  String? resolvedUrl,
}) {
  final key = linkKey(link);
  if (records.any((r) => linkKey(r.postUrl) == key ||
      sameCanonicalUrl(r.postUrl, link))) {
    return true;
  }
  if (resolvedUrl != null && resolvedUrl.trim().isNotEmpty) {
    final resKey = linkKey(resolvedUrl);
    if (records.any((r) => linkKey(r.postUrl) == resKey ||
        sameCanonicalUrl(r.postUrl, resolvedUrl))) {
      return true;
    }
  }
  final id =
      postIdOfUrl(link) ??
      (resolvedUrl == null ? null : postIdOfUrl(resolvedUrl));
  if (id == null) return false;
  final idLower = id.toLowerCase();
  return records.any(
    (r) =>
        r.postId.toLowerCase() == idLower ||
        postIdOfUrl(r.postUrl)?.toLowerCase() == idLower,
  );
}

/// True when the input box only holds supported links that are all already in
/// history — leftovers of a previous session that must not be re-parsed and
/// should be cleared. Unknown text (a link being typed or not yet downloaded)
/// is never stale.
bool inputIsStale(String inputText, bool Function(String link) isKnown) {
  final links = extractLinks(inputText);
  return links.isNotEmpty && links.every(isKnown);
}

/// The key under which the clipboard prompt remembers a text, so the prompt
/// is not shown twice for it. Must match the keys used by the parse page.
String? clipboardKeyOf(String text) {
  final yt = extractYouTubeLink(text);
  if (yt != null) return yt;
  final links = extractLinks(text);
  if (links.isEmpty) return null;
  if (links.length > 1) return 'batch:${links.join('|')}';
  return links.single;
}

/// Platform + post id of a link, i.e. the identity the queue dedupe needs.
/// [resolvedUrl] is the redirect target of a short link (optional).
({String platform, String postId})? postIdentityOfUrl(
  String link, {
  String? resolvedUrl,
}) {
  String? extract(String url) {
    final site = SiteRegistry.current.match(url.trim());
    final uri = Uri.tryParse(url.trim());
    if (site == null || uri == null) return null;
    final id = site.sourceId(uri);
    if (id == null || id.isEmpty) return null;
    return '${site.id}\u0000$id';
  }
  final raw = extract(link) ??
      (resolvedUrl == null ? null : extract(resolvedUrl));
  if (raw == null) return null;
  final parts = raw.split('\u0000');
  return (platform: parts[0], postId: parts[1]);
}

/// Why the clipboard download prompt is suppressed (build 114). The reason is
/// the value of the `[CLIP] skip reason=` log line.
enum ClipPromptSkipReason {
  /// The post is in the history (any engine wrote it), matched by canonical
  /// url or post id.
  inHistory,

  /// A non-terminal batch for this post exists (main or background engine).
  inQueue,

  /// This exact clipboard content was already prompted (or resolved) before;
  /// the prompt shows at most once per content.
  alreadyPrompted,
}

/// Pure clipboard-prompt decision (build 114). Everything the caller needs to
/// know — in order of priority: already prompted (no IO), in history, in
/// queue — then whether to show the prompt. Kept free of Flutter and database
/// imports so it is unit-tested like the rest of this file.
({bool showPrompt, ClipPromptSkipReason? reason}) clipPromptDecision({
  required String? promptedKey,
  required bool inHistory,
  required bool inQueue,
}) {
  if (promptedKey != null) {
    return (showPrompt: false, reason: ClipPromptSkipReason.alreadyPrompted);
  }
  if (inHistory) {
    return (showPrompt: false, reason: ClipPromptSkipReason.inHistory);
  }
  if (inQueue) {
    return (showPrompt: false, reason: ClipPromptSkipReason.inQueue);
  }
  return (showPrompt: true, reason: null);
}

/// Floating-bubble deduplication decision (Issue 2).
///
/// Returns the action to take when a link is opened (e.g. from the floating
/// bubble): skip (already on preview), open cached (in history), or parse fresh.
enum BubbleAction {
  /// Already viewing this exact post's preview page - do nothing.
  skipAlreadyOnPreview,

  /// Post is in history but not on the current preview - open cached preview.
  openCached,

  /// Fresh parse needed - not in history and not currently on preview.
  parseFresh,
}

/// Decide what to do when opening [link]: skip if already on its preview page,
/// open cached preview if in history, or parse fresh otherwise.
///
/// - [link]: the URL being opened (possibly a short link)
/// - [currentPreviewPostId]: post ID of the top PreviewPage route, or null if
///   no PreviewPage is on the stack
/// - [knownPosts]: history records to check for cached preview
/// - [resolvedUrl]: optional redirect target of a short link
BubbleAction decideBubbleAction(
  String link, {
  required String? currentPreviewPostId,
  required Iterable<KnownPost> knownPosts,
  String? resolvedUrl,
}) {
  // Extract post ID from the link (try both the original and resolved URL)
  final linkId =
      postIdOfUrl(link) ??
      (resolvedUrl == null ? null : postIdOfUrl(resolvedUrl));

  // 1. If we're already on this post's preview page, skip navigation
  if (linkId != null &&
      currentPreviewPostId != null &&
      linkId.toLowerCase() == currentPreviewPostId.toLowerCase()) {
    return BubbleAction.skipAlreadyOnPreview;
  }

  // 2. If this post is in history, open cached preview
  if (isLinkKnown(link, knownPosts, resolvedUrl: resolvedUrl)) {
    return BubbleAction.openCached;
  }

  // 3. Fresh parse needed
  return BubbleAction.parseFresh;
}
