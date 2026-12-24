// Lazy (sliver) two-column waterfalls for the history page (v1.11 batch 2).
//
// Batch 1 placed the 帖子 waterfall's cards with a MultiChildRenderObjectWidget
// and kept the 全部 waterfall in a shrink-wrapped masonry inside a
// SliverToBoxAdapter. Both had to build *every* card of a date group to know
// the group's height, so a 200-post group mounted 200 HistoryThumb widgets —
// and every mounted thumb starts its own local thumbnail request — before the
// user saw a dozen of them. Build 49 measured the result: 625 timeout lines
// and an in-flight peak of 416 native thumbnail requests.
//
// The placement never needed the measured heights, only *heights*, and a
// card's height is a function of its cover's aspect ratio, which the record
// already carries. So the heights come from the data
// ([LazyMasonrySliver.estimatedHeightOf]) and the cards are rendered by two
// lazy [SliverList]s side by side inside a [SliverCrossAxisGroup]: only the
// cards near the viewport (plus the viewport's own cache extent) exist, and
// the geometry is identical to measuring, because each card really is that
// tall (both cards are a plain AspectRatio).
//
// The columns are pure stacks with a constant gap, so "two independent lists"
// reproduces both placement rules exactly:
//
//   * [layoutBalancedMasonry] for the 帖子 waterfall (left column never the
//     shorter one, ties to the left, deterministic);
//   * [layoutGreedyMasonry] for the 全部 waterfall (classic staggered order).
//
// Build 204: a group outside the viewport's cache extent is one box of the
// height the same layout computed. A sliver list builds a card even there, so a
// library of 180 days built hundreds of cards nobody saw, and a jump had to
// build every card on the way. The lists also place their cards by the computed
// heights and report the exact column height instead of the average Flutter
// guesses, so a group is equally tall as a box, half built and fully built.

import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

import 'balanced_masonry.dart';

/// Lazy two-column masonry sliver.
///
/// [itemKeys] identify the items by content (not by position) so the lists can
/// keep an element when the order changes; [estimatedHeightOf] must return the
/// exact height the card will occupy at [columnWidth], derived from known data
/// only — nothing here may build a card to find out how tall it is.
class LazyMasonrySliver extends StatefulWidget {
  const LazyMasonrySliver({
    super.key,
    required this.itemKeys,
    required this.estimatedHeightOf,
    required this.itemBuilder,
    this.balanced = false,
    this.columnGap = kMasonryColumnGap,
    this.rowGap = kMasonryRowGap,
    this.tieThreshold = kMasonryTieThreshold,
  });

  /// One key per item, in display order.
  final List<String> itemKeys;

  /// Height of item [index] inside a column of [columnWidth] logical pixels.
  final double Function(int index, double columnWidth) estimatedHeightOf;

  /// Builds item [index] (the card itself, without padding).
  final Widget Function(BuildContext context, int index) itemBuilder;

  /// Balanced rule (帖子) instead of the staggered one (全部).
  final bool balanced;

  final double columnGap;
  final double rowGap;
  final double tieThreshold;

  @override
  State<LazyMasonrySliver> createState() => _LazyMasonrySliverState();
}

class _LazyMasonrySliverState extends State<LazyMasonrySliver> {
  double? _width;
  Widget? _columns;

  /// Height of the group, the gap below its last card included.
  double _height = 0;

  @override
  void didUpdateWidget(LazyMasonrySliver oldWidget) {
    super.didUpdateWidget(oldWidget);
    _columns = null;
  }

  static const String _keyPrefix = 'lazy-masonry:';

  @override
  Widget build(BuildContext context) {
    return SliverLayoutBuilder(
      builder: (BuildContext context, SliverConstraints constraints) {
        final double width = constraints.crossAxisExtent;
        if (_width == width && _columns != null) return _shown(constraints);
        _width = width;
        final double columnWidth = ((width - widget.columnGap) / 2).clamp(0.0, width);
        final List<double> heights = <double>[
          for (var i = 0; i < widget.itemKeys.length; i++)
            widget.estimatedHeightOf(i, columnWidth),
        ];
        final MasonryLayout layout = widget.balanced
            ? layoutBalancedMasonry(
                heights,
                tieThreshold: widget.tieThreshold,
                rowGap: widget.rowGap,
              )
            : layoutGreedyMasonry(heights, rowGap: widget.rowGap);

        final List<int> left = <int>[];
        final List<int> right = <int>[];
        for (var i = 0; i < heights.length; i++) {
          (layout.slots[i].column == 0 ? left : right).add(i);
        }

        final double leftHeight = _columnHeight(left, heights);
        final double rightHeight = _columnHeight(right, heights);
        _height = math.max(leftHeight, rightHeight);
        _columns = SliverCrossAxisGroup(
          slivers: <Widget>[
            _column(
              left,
              heights,
              leftHeight,
              leading: 0,
              trailing: widget.columnGap / 2,
            ),
            _column(
              right,
              heights,
              rightHeight,
              leading: widget.columnGap / 2,
              trailing: 0,
            ),
          ],
        );
        return _shown(constraints);
      },
    );
  }

  /// The cards, or a box of the same height while none of them is near the
  /// viewport.
  Widget _shown(SliverConstraints constraints) {
    final double start = constraints.scrollOffset + constraints.cacheOrigin;
    if (constraints.remainingCacheExtent > 0 && start < _height) {
      return _columns!;
    }
    return SliverToBoxAdapter(child: SizedBox(height: _height));
  }

  double _columnHeight(List<int> indices, List<double> heights) =>
      indices.fold(0, (sum, index) => sum + heights[index] + widget.rowGap);

  Widget _column(
    List<int> indices,
    List<double> heights,
    double height, {
    required double leading,
    required double trailing,
  }) {
    final Map<String, int> positions = <String, int>{
      for (var position = 0; position < indices.length; position++)
        '$_keyPrefix${widget.itemKeys[indices[position]]}': position,
    };
    return SliverVariedExtentList(
      itemExtentBuilder: (int position, _) => position < indices.length
          ? heights[indices[position]] + widget.rowGap
          : null,
      delegate: _ColumnDelegate(
        height,
        (BuildContext context, int position) {
          final int index = indices[position];
          return Padding(
            key: ValueKey<String>('$_keyPrefix${widget.itemKeys[index]}'),
            padding: EdgeInsets.only(
              left: leading,
              right: trailing,
              bottom: widget.rowGap,
            ),
            child: widget.itemBuilder(context, index),
          );
        },
        childCount: indices.length,
        findChildIndexCallback: (Key key) {
          if (key is! ValueKey<String>) return null;
          return positions[key.value];
        },
      ),
    );
  }
}

/// Reports the known height of the column: without it a list that has built
/// only some of its cards guesses the rest from their average, and everything
/// below the group moves while it scrolls into view.
class _ColumnDelegate extends SliverChildBuilderDelegate {
  _ColumnDelegate(
    this.height,
    super.builder, {
    super.childCount,
    super.findChildIndexCallback,
  });

  final double height;

  @override
  double? estimateMaxScrollOffset(
    int firstIndex,
    int lastIndex,
    double leadingScrollOffset,
    double trailingScrollOffset,
  ) => height;
}
