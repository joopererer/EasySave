import 'package:characters/characters.dart';

import 'history_db.dart';
import 'history_text_normalization.dart';
import 'site_registry.dart';

enum HistorySearchField {
  title('标题', 4),
  caption('正文', 1),
  author('作者', 3),
  tag('标签', 5),
  topic('话题', 2),
  filename('文件名', 1);

  const HistorySearchField(this.label, this.weight);

  final String label;
  final int weight;
}

enum HistorySearchScope {
  all('全部', null),
  titleAndCaption('标题和正文', {
    HistorySearchField.title,
    HistorySearchField.caption,
  }),
  author('作者', {HistorySearchField.author}),
  tag('标签', {HistorySearchField.tag}),
  topic('话题', {HistorySearchField.topic}),
  filename('文件名', {HistorySearchField.filename});

  const HistorySearchScope(this.label, this.fields);

  final String label;
  final Set<HistorySearchField>? fields;

  bool includes(HistorySearchField field) => fields?.contains(field) ?? true;
}

class HistoryFieldMatch {
  const HistoryFieldMatch(
    this.field,
    this.text,
    this.start,
    this.end, {
    this.itemIndex,
    this.captionOffset,
  });

  final HistorySearchField field;
  final String text;
  final int start;
  final int end;
  final int? itemIndex;
  final int? captionOffset;

  String get matchedText => text.substring(start, end);
}

class HistorySearchResult {
  const HistorySearchResult(this.record, this.matches, {this.weight = 0});

  final HistoryRecord record;
  final List<HistoryFieldMatch> matches;
  final int weight;
}

final _xhsTopic = RegExp(r'[#＃]([^#＃\r\n]+?)[\[［]话题[\]］][#＃]');
final _instagramTopic = RegExp(
  r'(?:https?://|www\.)\S+|(?<![\p{L}\p{M}\p{N}_@＠#＃])'
  r'[#＃]([\p{L}\p{N}_][\p{L}\p{M}\p{N}_]*)',
  unicode: true,
  caseSensitive: false,
);

/// Strip only the XHS topic suffix for display. Search offsets remain in the
/// original caption, so translate both ends of each hit into display offsets.
({String text, int Function(int) offset}) historyCaptionDisplay(
  String platform,
  String caption,
) {
  if (SiteRegistry.current.canonicalId(platform.trim().toLowerCase()) !=
      'xhs') {
    return (text: caption, offset: (i) => i);
  }
  final removed = <({int start, int end})>[];
  final text = caption.replaceAllMapped(_xhsTopic, (match) {
    final keep = 1 + match.group(1)!.length;
    removed.add((start: match.start + keep, end: match.end));
    return match[0]!.substring(0, keep);
  });
  int offset(int raw) {
    var visible = raw;
    for (final span in removed) {
      if (span.start >= raw) break;
      visible -= raw.clamp(span.start, span.end) - span.start;
    }
    return visible;
  }

  return (text: text, offset: offset);
}

List<String> historyCaptionTopics(String platform, String? caption) =>
    _historyCaptionTopicLocations(
      platform,
      caption,
    ).map((topic) => topic.name).toList();

List<({String name, int offset})> _historyCaptionTopicLocations(
  String platform,
  String? caption,
) {
  if (caption == null || caption.isEmpty) return const [];
  final pattern = switch (SiteRegistry.current.canonicalId(
    platform.trim().toLowerCase(),
  )) {
    'xhs' => _xhsTopic,
    'instagram' => _instagramTopic,
    _ => null,
  };
  if (pattern == null) return const [];
  final keys = <String>{};
  return [
    for (final match in pattern.allMatches(caption))
      if (match.group(1) case final String raw)
        if (raw.trim() case final name
            when name.isNotEmpty && keys.add(historyTagKey(name)))
          (name: name, offset: match.start + 1 + raw.indexOf(name)),
  ];
}

bool isHistorySearchLink(String value) {
  final uri = Uri.tryParse(value);
  return uri != null &&
      (uri.scheme == 'https' || uri.scheme == 'http') &&
      uri.host.isNotEmpty &&
      !value.contains(RegExp(r'\s'));
}

final _nonAscii = RegExp(r'[^\x00-\x7f]');

class _SearchText {
  _SearchText(this.original) {
    if (!_nonAscii.hasMatch(original)) {
      folded = original.toLowerCase();
      return;
    }
    final width = foldHistoryWidth(original);
    folded = foldHistoryLatinCase(width);
    if (width.length == original.length && folded.length == width.length) {
      return;
    }
    final offsets = <int>[];
    final ends = <int>[];
    var start = 0;
    for (final grapheme in original.characters) {
      final next = start + grapheme.length;
      final normalized = foldHistoryLatinCase(foldHistoryWidth(grapheme));
      for (var i = 0; i < normalized.length; i++) {
        offsets.add(start);
        ends.add(next);
      }
      start = next;
    }
    _offsets = offsets;
    _ends = ends;
  }

  final String original;
  late final String folded;
  List<int>? _offsets;
  List<int>? _ends;

  int start(int offset) => _offsets?[offset] ?? offset;
  int end(int offset) => _ends?[offset - 1] ?? offset;
}

class _SearchFieldValue {
  _SearchFieldValue(
    this.field,
    String value, {
    this.itemIndex,
    this.captionOffset,
  }) : text = _SearchText(value);

  final HistorySearchField field;
  final _SearchText text;
  final int? itemIndex;
  final int? captionOffset;
}

class _SearchDocument {
  _SearchDocument(this.record, List<HistoryTag> tags)
    : tags = {for (final tag in tags) tag.id},
      fields = [
        if (record.title case final String title)
          _SearchFieldValue(HistorySearchField.title, title),
        if (record.caption case final String caption)
          _SearchFieldValue(
            HistorySearchField.caption,
            caption,
            captionOffset: 0,
          ),
        if (record.authorName case final String author)
          _SearchFieldValue(HistorySearchField.author, author),
        for (final tag in tags)
          _SearchFieldValue(HistorySearchField.tag, tag.name),
        for (final topic in _historyCaptionTopicLocations(
          record.platform,
          record.caption,
        ))
          _SearchFieldValue(
            HistorySearchField.topic,
            topic.name,
            captionOffset: topic.offset,
          ),
        for (final file in record.files)
          _SearchFieldValue(
            HistorySearchField.filename,
            file.filename,
            itemIndex: file.itemIndex,
          ),
      ];

  final HistoryRecord record;
  final Set<int> tags;
  final List<_SearchFieldValue> fields;
}

/// Prepare searchable text once per loaded snapshot. The query loop runs
/// only sub-string matching, offset lookups and ranking.
class HistorySearchIndex {
  HistorySearchIndex(Iterable<HistoryRecord> records, HistoryTagCatalog catalog)
    : _documents = [
        for (final record in records)
          _SearchDocument(record, catalog.byPost[record.postKey] ?? const []),
      ];

  final List<_SearchDocument> _documents;

  List<HistorySearchResult> search(
    String raw, {
    HistorySearchScope scope = HistorySearchScope.all,
    Set<int> tagIds = const {},
    String? linkedPostKey,
  }) {
    final query = _SearchText(raw.trim()).folded;
    final tagQuery = collapseHistoryWhitespace(query);
    final topicQuery = query.startsWith('#') ? query.substring(1) : query;
    final link = isHistorySearchLink(raw.trim());
    if (link && linkedPostKey == null) return const [];
    final results = <HistorySearchResult>[];
    for (final doc in _documents) {
      if (!doc.tags.containsAll(tagIds)) continue;
      if (link) {
        if (doc.record.postKey == linkedPostKey) {
          results.add(HistorySearchResult(doc.record, const []));
        }
        continue;
      }
      if (query.isEmpty) {
        results.add(HistorySearchResult(doc.record, const []));
        continue;
      }
      final matches = <HistoryFieldMatch>[];
      var weight = 0;
      for (final value in doc.fields) {
        if (!scope.includes(value.field)) continue;
        final needle = switch (value.field) {
          HistorySearchField.topic => topicQuery,
          HistorySearchField.tag => tagQuery,
          _ => query,
        };
        if (needle.isEmpty) continue;
        final text = value.text;
        var found = text.folded.indexOf(needle);
        if (found < 0) continue;
        final rank =
            value.field == HistorySearchField.tag && text.folded != needle
            ? 3
            : value.field.weight;
        if (rank > weight) weight = rank;
        while (found >= 0) {
          final next = found + needle.length;
          final start = text.start(found);
          final end = text.end(next);
          if (matches.isEmpty ||
              !identical(matches.last.text, text.original) ||
              matches.last.field != value.field ||
              matches.last.itemIndex != value.itemIndex ||
              matches.last.start != start ||
              matches.last.end != end) {
            matches.add(
              HistoryFieldMatch(
                value.field,
                text.original,
                start,
                end,
                itemIndex: value.itemIndex,
                captionOffset: value.captionOffset,
              ),
            );
          }
          found = text.folded.indexOf(needle, next);
        }
      }
      if (matches.isNotEmpty) {
        results.add(HistorySearchResult(doc.record, matches, weight: weight));
      }
    }
    if (query.isNotEmpty && !link) {
      results.sort((a, b) {
        final score = b.weight.compareTo(a.weight);
        if (score != 0) return score;
        final date = b.record.createdAt.compareTo(a.record.createdAt);
        return date != 0
            ? date
            : (b.record.id ?? 0).compareTo(a.record.id ?? 0);
      });
    }
    return results;
  }
}
