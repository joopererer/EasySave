// Design tokens from docs/design/ui-spec.md (sampled from the mockups).

import 'package:flutter/material.dart';

import '../models/history_selection_model.dart';

abstract final class AppTokens {
  static const background = Color(0xFFFAF6F1);
  static const card = Colors.white;
  static const gradientStart = Color(0xFFFC494C);
  static const gradientEnd = Color(0xFFFA662E);
  static const _actionColors = {
    HistorySelectionActionKind.share: (textPrimary, darkTextPrimary),
    HistorySelectionActionKind.backup: (Color(0xFF176BA9), Color(0xFF5AA9F0)),
    HistorySelectionActionKind.freeSpace: (
      Color(0xFF976505),
      Color(0xFFF5B841),
    ),
    HistorySelectionActionKind.download: (Color(0xFF3D7A24), Color(0xFF8BD46E)),
    HistorySelectionActionKind.redownload: (
      Color(0xFFAB3A67),
      Color(0xFFF28CB1),
    ),
    HistorySelectionActionKind.recoverDeleted: (
      Color(0xFF1A8A7D),
      Color(0xFF2EC4B6),
    ),
    HistorySelectionActionKind.favorite: favorite,
    HistorySelectionActionKind.tag: tagPurple,
    HistorySelectionActionKind.delete: (primary, primary),
  };

  static Color selectionActionColor(
    BuildContext context,
    HistorySelectionActionKind kind, {
    bool enabled = true,
  }) {
    final theme = Theme.of(context);
    if (!enabled) return theme.colorScheme.onSurface.withValues(alpha: 0.38);
    final (light, dark) = _actionColors[kind]!;
    return theme.brightness == Brightness.dark ? dark : light;
  }

  static const primary = Color(0xFFEA3B48);
  static const pinkBg = Color(0xFFFFDCD7);
  static const beigeBg = Color(0xFFF3E9E1);
  static const thumbPlaceholder = Color(0xFFE6DDD4);
  static const textPrimary = Color(0xFF1E130F);
  static const textSecondary = Color(0xFFA89B92);

  static const darkBackground = Color(0xFF1A1412);
  static const darkCard = Color(0xFF26201C);
  static const darkPrimary = Color(0xFFF26A75);
  static const darkPinkBg = Color(0xFF4A2622);
  static const darkBeigeBg = Color(0xFF33291F);
  static const darkThumbPlaceholder = Color(0xFF3D342E);
  static const darkTextPrimary = Color(0xFFF5ECE6);
  static const darkTextSecondary = Color(0xFF8D7F76);

  static const mainGradient = LinearGradient(
    colors: [gradientStart, gradientEnd],
  );

  static const cardShadow = [
    BoxShadow(color: Color(0x14000000), blurRadius: 16, offset: Offset(0, 4)),
  ];

  static const cardRadius = 24.0;
  static const thumbRadius = 16.0;

  /// The star of a favourite (v1.20): light theme, then dark theme and media.
  static const favorite = (Color(0xFFC98A00), Color(0xFFFFC93C));

  // ── Tag palette (v1.17) ──────────────────────────────────────────
  // Light-theme values first, then dark-theme values.
  static const tagPurple = (Color(0xFF6B3FCC), Color(0xFFA98BF5));
  static const tagLightPurple = (
    Color(0xFF7A55DD),
    Color(0xFFC7B6F7),
  ); // "some" state text
  static const tagStroke = (
    Color(0xFF4A3D6E),
    Color(0xFF5B4B86),
  ); // capsule border
  static const tagOnSolid = (
    Color(0xFFF5ECE6),
    Color(0xFF1C1430),
  ); // text on solid fill
  static Color tagColor(BuildContext context, (Color, Color) pair) =>
      Theme.of(context).brightness == Brightness.dark ? pair.$2 : pair.$1;
}

ThemeData buildLightTheme() {
  final scheme = ColorScheme.fromSeed(
    seedColor: AppTokens.primary,
    brightness: Brightness.light,
  ).copyWith(primary: AppTokens.primary, surface: AppTokens.card);
  return ThemeData(
    colorScheme: scheme,
    scaffoldBackgroundColor: AppTokens.background,
    useMaterial3: true,
    cardTheme: const CardThemeData(
      color: AppTokens.card,
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.all(Radius.circular(AppTokens.cardRadius)),
      ),
    ),
  );
}

ThemeData buildDarkTheme() {
  final scheme = ColorScheme.fromSeed(
    seedColor: AppTokens.primary,
    brightness: Brightness.dark,
  ).copyWith(primary: AppTokens.darkPrimary, surface: AppTokens.darkCard);
  return ThemeData(
    colorScheme: scheme,
    scaffoldBackgroundColor: AppTokens.darkBackground,
    useMaterial3: true,
    cardTheme: const CardThemeData(
      color: AppTokens.darkCard,
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.all(Radius.circular(AppTokens.cardRadius)),
      ),
    ),
  );
}

/// Pink/beige secondary backgrounds, dark-mode aware.
class SecondaryBg {
  static Color pink(BuildContext context) =>
      Theme.of(context).brightness == Brightness.dark
      ? AppTokens.darkPinkBg
      : AppTokens.pinkBg;

  static Color beige(BuildContext context) =>
      Theme.of(context).brightness == Brightness.dark
      ? AppTokens.darkBeigeBg
      : AppTokens.beigeBg;

  static Color thumbPlaceholder(BuildContext context) =>
      Theme.of(context).brightness == Brightness.dark
      ? AppTokens.darkThumbPlaceholder
      : AppTokens.thumbPlaceholder;
}

/// Dark/light aware colors for [AiLabelBadge] on card surfaces vs photo overlays.
abstract final class AiBadgePalette {
  static Color text(BuildContext context, {bool onMedia = false}) {
    if (onMedia) return Colors.white;
    return Theme.of(context).brightness == Brightness.dark
        ? const Color(0xFFFFB4AB)
        : const Color(0xFFB71C1C);
  }

  static Color border(BuildContext context) =>
      Theme.of(context).colorScheme.primary;

  static Color background(BuildContext context, {bool onMedia = false}) {
    if (onMedia) return Colors.black.withValues(alpha: 0.48);
    return Theme.of(context).brightness == Brightness.dark
        ? const Color(0x2EF26A75)
        : const Color(0x1FEA3B48);
  }
}
