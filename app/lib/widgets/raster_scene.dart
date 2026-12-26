import 'package:flutter/material.dart';

import '../core/dev_log.dart';
import '../services/frame_timing_log.dart';
import 'drive_backup_badge.dart';
import 'history_cards.dart';

/// What is on screen right now, for the record of a slow raster window: the
/// visible cards as short hashes, the badges that are animating, and anything
/// drawn over the page or blurred. Walks the onstage elements once.
String describeRasterScene([Element? from]) {
  final root = from ?? WidgetsBinding.instance.rootElement;
  final cards = <String>{};
  final badges = <String, int>{};
  var visibleBadges = 0;
  var barriers = 0;
  var snackBars = 0;
  var backdrops = 0;
  var imageFilters = 0;
  var shaderMasks = 0;

  void visit(Element element) {
    final widget = element.widget;
    final record = switch (widget) {
      WaterfallPostCard(:final record) => record,
      ListPostRow(:final record) => record,
      AllMediaCard(:final record) => record,
      _ => null,
    };
    if (record != null) cards.add(DevLog.shortHash(record.postId));
    switch (widget) {
      case DriveBackupBadge(:final state):
        if (FrameTimingLog.instance.isBadgeAnimating(
          (element as StatefulElement).state,
        )) {
          visibleBadges++;
          badges[state.name] = (badges[state.name] ?? 0) + 1;
        }
      // Every route has a barrier. Only dialogs and sheets give it a color.
      case ModalBarrier(:final color?) when color.a > 0:
        barriers++;
      case SnackBar():
        snackBars++;
      // Flutter keeps a disabled filter around every list for the stretch at
      // its end: only a filter that is being applied counts.
      case BackdropFilter(enabled: true):
        backdrops++;
      case ImageFiltered(enabled: true):
        imageFilters++;
      case ShaderMask():
        shaderMasks++;
    }
    element.debugVisitOnstageChildren(visit);
  }

  root?.debugVisitOnstageChildren(visit);
  final shown = cards.take(12).join(',');
  final types = [for (final e in badges.entries) '${e.key}:${e.value}'];
  final hidden = FrameTimingLog.instance.animatedBadgeCount - visibleBadges;
  return 'cards=${cards.length}[$shown] '
      'badges=${types.isEmpty ? 'none' : types.join(',')} '
      'badges_offscreen=$hidden dialog=$barriers snackbar=$snackBars '
      'backdrop_filter=$backdrops image_filter=$imageFilters '
      'shader_mask=$shaderMasks';
}
