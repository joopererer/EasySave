// Finding one saved post by its link or ID in the search of the saved page
// (v1.20 build 216).

import 'dart:async';
import 'dart:io';

import '../core/dev_log.dart';
import 'clipboard_guard.dart';
import 'history_db.dart';
import 'history_search.dart';
import 'links.dart';
import 'network_status.dart';
import 'site_registry.dart';

/// How the input was understood. [logName] is what the log says.
enum HistoryLookupKind {
  link('link'),
  shortLink('short_link'),
  id('id'),
  text('text');

  const HistoryLookupKind(this.logName);

  final String logName;
}

enum HistoryLookupIssue {
  /// The short link has to be opened to know its post, and its site cannot be
  /// reached.
  offline,

  /// The site answered without naming a post, or took too long.
  unresolved,
}

class HistoryPostLookup {
  const HistoryPostLookup({
    required this.kind,
    this.link,
    this.platform,
    this.records = const [],
    this.exactId = false,
    this.removed = false,
    this.resolving = false,
    this.issue,
    this.cached,
  });

  final HistoryLookupKind kind;

  /// The supported link in the input, null for an ID or text.
  final String? link;
  final String? platform;

  /// The saved posts, deleted ones included.
  final List<HistoryRecord> records;

  /// The input can only be an ID, not a word.
  final bool exactId;

  /// The post was saved once, and its record was deleted for good.
  final bool removed;

  /// A short link is being opened.
  final bool resolving;
  final HistoryLookupIssue? issue;

  /// Whether the post of a short link was already known on this device. Null
  /// for every other input.
  final bool? cached;

  /// A link, or an ID that is saved, leaves nothing for the text search.
  bool get replacesTextSearch =>
      link != null || (exactId && records.isNotEmpty);

  HistoryPostLookup withRecords(List<HistoryRecord> records) =>
      HistoryPostLookup(
        kind: kind,
        link: link,
        platform: platform,
        records: records,
        exactId: exactId,
        removed: removed,
        resolving: resolving,
        issue: issue,
        cached: cached,
      );
}

/// Xiaohongshu note IDs, and the long numbers of X and TikTok.
final _exactId = RegExp(r'^(?:[0-9a-fA-F]{24}|\d{15,20})$');

/// Anything that may be an ID, such as an Instagram shortcode. It may be a
/// word as well, so it only counts when a saved post has this very ID.
final _possibleId = RegExp(r'^[A-Za-z0-9_-]{5,64}$');

/// The one supported link in [input], which may be a whole share text.
String? historyLookupLink(String input) {
  final links = extractLinks(input, limit: 2);
  return links.length == 1 ? links.single : null;
}

/// What [input] may be, before anything is read. With [exact] it is a link or
/// an ID and no word.
({bool mayNamePost, bool exact}) classifyHistoryInput(String input) {
  final value = input.trim();
  final exact =
      _exactId.hasMatch(value) ||
      isHistorySearchLink(value) ||
      historyLookupLink(value) != null;
  return (mayNamePost: exact || _possibleId.hasMatch(value), exact: exact);
}

/// Looks for the post [input] names. [onResolving] runs before a short link is
/// opened over the network.
Future<HistoryPostLookup> lookupHistoryPost(
  String input,
  HistoryDb db, {
  bool? online,
  Future<String> Function(String link)? resolve,
  void Function(HistoryPostLookup lookup)? onResolving,
}) async {
  final value = input.trim();
  final link = historyLookupLink(value);
  if (link == null) return _lookupId(value, db);

  final site = SiteRegistry.current.match(link)!;
  final isShort = site.shortLink(Uri.parse(link)) != null;
  final kind = isShort ? HistoryLookupKind.shortLink : HistoryLookupKind.link;

  Future<HistoryPostLookup> found(
    String platform,
    String postId, {
    bool cached = true,
  }) async => HistoryPostLookup(
        cached: isShort ? cached : null,
        kind: kind,
        link: link,
        platform: SiteRegistry.current.canonicalId(platform),
        records: await db.findPostsById(postId, platform: platform),
        removed: await db.isPostRemoved(postId, platform: platform),
      );

  final key = await db.findSavedPostKeyByLink(link);
  if (key != null) {
    final split = key.indexOf(':');
    return found(key.substring(0, split), key.substring(split + 1));
  }
  if (!isShort) {
    return HistoryPostLookup(kind: kind, link: link, platform: site.id);
  }
  final known = await db.resolvedPostOf(link);
  if (known != null) return found(known.platform, known.postId);

  HistoryPostLookup failed(HistoryLookupIssue issue) => HistoryPostLookup(
    kind: kind,
    link: link,
    platform: site.id,
    issue: issue,
    cached: false,
  );
  if (!(online ?? await NetworkStatus.instance.hasNetwork())) {
    return failed(HistoryLookupIssue.offline);
  }
  onResolving?.call(
    HistoryPostLookup(
      kind: kind,
      link: link,
      platform: site.id,
      resolving: true,
    ),
  );
  try {
    final target =
        await (resolve ??
            (link) => resolveShortLink(link, forHistoryLookup: true))(link);
    final post = target == link ? null : postIdentityOfUrl(target);
    if (post == null) return failed(HistoryLookupIssue.unresolved);
    await db.rememberResolvedLink(link, post.platform, post.postId);
    return found(post.platform, post.postId, cached: false);
  } catch (error) {
    DevLog.write('HIST', 'search short link failed: ${error.runtimeType}');
    // The time limit of a connection and the one of the whole request end in
    // different errors. Both say nothing about the network, so it is asked.
    final timedOut =
        error is TimeoutException ||
        (error is SocketException && error.message.contains('timed out'));
    final offline = timedOut
        ? !(await NetworkStatus.instance.query()).online
        : isNetworkError(error);
    return failed(
      offline ? HistoryLookupIssue.offline : HistoryLookupIssue.unresolved,
    );
  }
}

Future<HistoryPostLookup> _lookupId(String value, HistoryDb db) async {
  // A link no site supports is still compared with the saved addresses.
  if (isHistorySearchLink(value)) {
    final key = await db.findSavedPostKeyByLink(value);
    return HistoryPostLookup(
      kind: HistoryLookupKind.link,
      records: key == null
          ? const []
          : await db.findPostsById(
              key.substring(key.indexOf(':') + 1),
              platform: key.substring(0, key.indexOf(':')),
            ),
    );
  }
  final exactId = _exactId.hasMatch(value);
  if (!exactId && !_possibleId.hasMatch(value)) {
    return const HistoryPostLookup(kind: HistoryLookupKind.text);
  }
  final records = await db.findPostsById(value);
  final removed = records.isEmpty && await db.isPostRemoved(value);
  return HistoryPostLookup(
    kind: exactId || removed || records.isNotEmpty
        ? HistoryLookupKind.id
        : HistoryLookupKind.text,
    platform: records.length == 1
        ? SiteRegistry.current.canonicalId(records.single.platform)
        : null,
    records: records,
    exactId: exactId,
    removed: removed,
  );
}

/// Only what kind of search it was: no link, ID or search word. [online] is
/// what the system said about the network when the search started.
void logHistorySearch(HistoryPostLookup lookup, int results, {bool? online}) =>
    DevLog.write(
      'HIST',
      [
        'search platform=${lookup.platform ?? '-'}',
        'match=${lookup.kind.logName}',
        'results=$results',
        if (lookup.issue case final issue?) 'issue=${issue.name}',
        if (lookup.cached case final cached?) 'cache=${cached ? 'hit' : 'miss'}',
        if (online != null) 'sys=${online ? 'online' : 'offline'}',
      ].join(' '),
    );
