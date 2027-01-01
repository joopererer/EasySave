import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/dev_log.dart';
import '../services/history_db.dart';
import '../theme/app_theme.dart';

/// The star of a favourite (v1.20 build 214): a yellow outline, filled once the
/// post is a favourite.
class FavoriteStar extends StatelessWidget {
  const FavoriteStar({
    super.key,
    required this.favorite,
    this.size = 22,
    this.onMedia = false,
  });

  final bool favorite;
  final double size;

  /// Drawn over a picture: bright, with a shadow for light covers.
  final bool onMedia;

  @override
  Widget build(BuildContext context) => Icon(
    favorite ? Icons.star_rounded : Icons.star_outline_rounded,
    size: size,
    color: onMedia
        ? AppTokens.favorite.$2
        : AppTokens.tagColor(context, AppTokens.favorite),
    shadows: onMedia
        ? const [Shadow(color: Color(0xB3000000), blurRadius: 4)]
        : null,
  );
}

/// A star with its own tap area. The area is opaque, so a tap on it never
/// reaches the card behind; everything outside stays the card's.
class FavoriteStarButton extends StatelessWidget {
  const FavoriteStarButton({
    super.key,
    required this.favorite,
    required this.onToggle,
    this.onMedia = false,
  });

  static const extent = 40.0;

  final bool favorite;
  final VoidCallback onToggle;
  final bool onMedia;

  @override
  Widget build(BuildContext context) => Semantics(
    button: true,
    label: favorite ? '取消收藏' : '收藏',
    excludeSemantics: true,
    onTap: onToggle,
    child: GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () {
        HapticFeedback.lightImpact();
        onToggle();
      },
      child: SizedBox.square(
        dimension: extent,
        child: Center(
          child: FavoriteStar(favorite: favorite, onMedia: onMedia),
        ),
      ),
    ),
  );
}

/// Marks or unmarks [postKeys] and says so, with 撤销 for exactly the posts
/// that changed.
Future<void> changeFavorite(
  BuildContext context,
  Set<String> postKeys, {
  required bool favorite,
  VoidCallback? onChanged,
}) async {
  final messenger = ScaffoldMessenger.of(context);
  void say(String text, {SnackBarAction? action}) {
    if (!messenger.mounted) return;
    messenger
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(text),
          action: action,
          persist: false,
          duration: const Duration(seconds: 4),
        ),
      );
  }

  try {
    final db = await HistoryDb.instance();
    final result = await db.setHistoryFavorite(postKeys, favorite: favorite);
    onChanged?.call();
    final changed = result.changed;
    final full = result.full.length;
    if (changed.isEmpty && full > 0) {
      say(
        postKeys.length == 1
            ? '这个帖子已有 $historyTagLimit 个标签，无法收藏'
            : '$full 个帖子已有 $historyTagLimit 个标签，无法收藏',
      );
      return;
    }
    final verb = favorite ? '已收藏' : '已取消收藏';
    say(
      [
        postKeys.length == 1 ? verb : '$verb ${changed.length} 个帖子',
        if (full > 0) '$full 个已满 $historyTagLimit 个标签，未收藏',
      ].join('，'),
      action: changed.isEmpty
          ? null
          : SnackBarAction(
              label: '撤销',
              onPressed: () async {
                try {
                  await db.setHistoryFavorite(changed, favorite: !favorite);
                  onChanged?.call();
                } catch (error) {
                  DevLog.write('HIST', 'undo favourite: ${error.runtimeType}');
                  say('撤销失败，请重试');
                }
              },
            ),
    );
  } catch (error) {
    DevLog.write('HIST', 'change favourite: ${error.runtimeType}');
    say(favorite ? '收藏失败，请重试' : '取消收藏失败，请重试');
  }
}
