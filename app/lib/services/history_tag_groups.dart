// The 标签 view of the saved page (v1.20 build 216): which tags have visible
// posts, how many, and which posts the covers show.

import 'package:flutter/foundation.dart';

import 'creator_sort.dart';
import 'history_db.dart';

/// Which value the 标签 view is ordered by.
enum TagSort {
  /// When the tag was last given to a post (最近使用).
  recentlyUsed,

  /// Visible posts with the tag (帖子数).
  postCount,

  /// Tag name (名称).
  name,
}

/// Persisted choice: the sort key plus its direction.
class TagSortState {
  const TagSortState({required this.mode, required this.descending});

  static const TagSortState defaults = TagSortState(
    mode: TagSort.recentlyUsed,
    descending: true,
  );

  final TagSort mode;
  final bool descending;
}

/// Stands for "no tag" as a filter and as a card. Row IDs start at 1.
const untaggedHistoryTagId = 0;

/// Covers of a tag card.
const _coverCount = 4;

/// Above this many posts the grouping runs in another isolate. Below it the
/// copy to the isolate takes longer than the work.
const _backgroundThreshold = 100;

/// The posts to group, reduced to what crosses the isolate boundary cheaply.
class TagGroupInput {
  const TagGroupInput(this.savedAt, this.tagIds);

  factory TagGroupInput.of(
    List<HistoryRecord> records,
    HistoryTagCatalog catalog,
  ) => TagGroupInput(
    [for (final record in records) record.createdAt.millisecondsSinceEpoch],
    [
      for (final record in records)
        historyTagIdsForGrouping(catalog, record.postKey),
    ],
  );

  final List<int> savedAt;
  final List<List<int>> tagIds;
}

/// One tag with visible posts. [covers] are positions in the grouped posts,
/// newest first.
class TagGroup {
  const TagGroup(this.tagId, this.postCount, this.covers);

  final int tagId;
  final int postCount;
  final List<int> covers;
}

/// Favourites have the star and are not a category, so a post with no other
/// tag also counts as untagged.
List<int> historyTagIdsForGrouping(HistoryTagCatalog catalog, String postKey) {
  final tags = catalog.byPost[postKey] ?? const <HistoryTag>[];
  return [
    for (final tag in tags) tag.id,
    if (tags.every((tag) => tag.isFavorite)) untaggedHistoryTagId,
  ];
}

/// Whether the post belongs to the card or filter of [tagId].
bool historyPostHasTag(HistoryTagCatalog catalog, String postKey, int tagId) {
  final tags = catalog.byPost[postKey] ?? const <HistoryTag>[];
  return tagId == untaggedHistoryTagId
      ? tags.every((tag) => tag.isFavorite)
      : tags.any((tag) => tag.id == tagId);
}

List<TagGroup> groupPostsByTag(TagGroupInput input) {
  final counts = <int, int>{};
  final covers = <int, List<int>>{};
  for (var i = 0; i < input.savedAt.length; i++) {
    for (final id in input.tagIds[i]) {
      counts[id] = (counts[id] ?? 0) + 1;
      final newest = covers.putIfAbsent(id, () => []);
      var at = newest.length;
      while (at > 0 && input.savedAt[newest[at - 1]] < input.savedAt[i]) {
        at--;
      }
      if (at < _coverCount) {
        newest.insert(at, i);
        if (newest.length > _coverCount) newest.removeLast();
      }
    }
  }
  return [
    for (final entry in counts.entries)
      TagGroup(entry.key, entry.value, covers[entry.key]!),
  ];
}

/// Whether [groupPostsByTag] should run in another isolate for [postCount].
bool groupsTagsInBackground(int postCount) => postCount > _backgroundThreshold;

Future<List<TagGroup>> groupPostsByTagInBackground(TagGroupInput input) =>
    compute(groupPostsByTag, input, debugLabel: 'tag groups');

/// The cards in display order: 收藏, the tags in the chosen order, 未加标签.
/// The order applies to neither end.
List<TagGroup> sortTagGroups(
  List<TagGroup> groups,
  HistoryTagCatalog catalog, {
  required TagSort mode,
  required bool descending,
}) {
  final tags = {for (final tag in catalog.tags) tag.id: tag};
  TagGroup? favorite;
  TagGroup? untagged;
  final rest = <TagGroup>[];
  for (final group in groups) {
    if (group.tagId == untaggedHistoryTagId) {
      untagged = group;
    } else if (tags[group.tagId] case final tag?) {
      tag.isFavorite ? favorite = group : rest.add(group);
    }
  }
  int byName(TagGroup a, TagGroup b) =>
      compareCreatorNames(tags[a.tagId]!.name, tags[b.tagId]!.name);
  rest.sort((a, b) {
    final int primary;
    switch (mode) {
      case TagSort.recentlyUsed:
        final usedA = tags[a.tagId]!.lastUsedAt ?? 0;
        final usedB = tags[b.tagId]!.lastUsedAt ?? 0;
        // A tag without a time of use is last in both directions.
        if ((usedA > 0) != (usedB > 0)) return usedA > 0 ? -1 : 1;
        primary = usedA.compareTo(usedB);
      case TagSort.postCount:
        primary = a.postCount.compareTo(b.postCount);
      case TagSort.name:
        primary = byName(a, b);
    }
    if (primary != 0) return descending ? -primary : primary;
    final name = byName(a, b);
    return name != 0 ? name : a.tagId.compareTo(b.tagId);
  });
  return [?favorite, ...rest, ?untagged];
}
