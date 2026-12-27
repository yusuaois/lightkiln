import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import 'app_colors.dart';
import 'app_spacing.dart';
import 'app_typography.dart';
import 'neutral_slider.dart';

/// Builds the dark [ThemeData] from a color scheme.
///
/// Gray seeds go through [_grayScheme], because [ColorScheme.fromSeed] would add a blue tint.
/// Surfaces and lines always become neutral gray ([_neutral]): the accent color only marks
/// selection, active switches, primary actions and keyboard focus.
ThemeData appTheme(ColorScheme seedScheme) {
  final scheme = _neutral(seedScheme);
  final focusSide = BorderSide(color: scheme.primary, width: 2);
  WidgetStateProperty<BorderSide?> sideOr(BorderSide? Function(Set<WidgetState> s) rest) =>
      WidgetStateProperty.resolveWith((s) => s.contains(WidgetState.focused) ? focusSide : rest(s));
  final focusOnly = ButtonStyle(side: sideOr((_) => null));
  // The text styles of component themes do not get the font of the text theme.
  final font = Typography.material2021(platform: defaultTargetPlatform).white.bodyMedium!;
  TextStyle text(TextStyle style, [Color color = AppColors.text]) => font.merge(style).copyWith(color: color);
  return ThemeData(
    useMaterial3: true,
    colorScheme: scheme,
    scaffoldBackgroundColor: AppColors.surround,
    textTheme: const TextTheme(
      headlineSmall: AppTypography.headline,
      titleLarge: AppTypography.headline,
      titleMedium: AppTypography.title,
      bodyLarge: AppTypography.body,
    ),
    appBarTheme: AppBarTheme(
      backgroundColor: AppColors.surround,
      foregroundColor: AppColors.text,
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      scrolledUnderElevation: 0,
      titleTextStyle: text(AppTypography.headline),
    ),
    dialogTheme: DialogThemeData(
      backgroundColor: AppColors.raised,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(AppRadii.sheet)),
      titleTextStyle: text(AppTypography.headline),
      contentTextStyle: text(AppTypography.body, AppColors.text2),
      // Small vertical insets: a phone in landscape with the keyboard open has little height left.
      insetPadding: const EdgeInsets.symmetric(horizontal: 40, vertical: 8),
    ),
    bottomSheetTheme: const BottomSheetThemeData(
      backgroundColor: AppColors.raised,
      surfaceTintColor: Colors.transparent,
      dragHandleColor: AppColors.text3,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(AppRadii.sheet))),
    ),
    popupMenuTheme: PopupMenuThemeData(
      color: AppColors.raised,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(AppRadii.control)),
      textStyle: text(AppTypography.body),
    ),
    dividerTheme: const DividerThemeData(color: AppColors.hairline),
    snackBarTheme: SnackBarThemeData(
      backgroundColor: AppColors.raised,
      contentTextStyle: text(AppTypography.body),
      actionTextColor: scheme.primary,
      behavior: SnackBarBehavior.floating,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(AppRadii.control)),
    ),
    // Keyboard focus: a 2 px accent outline on buttons, an accent background on InkWell.
    textButtonTheme: TextButtonThemeData(style: focusOnly),
    filledButtonTheme: FilledButtonThemeData(style: focusOnly),
    elevatedButtonTheme: ElevatedButtonThemeData(style: focusOnly),
    iconButtonTheme: IconButtonThemeData(style: focusOnly),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: ButtonStyle(
        side: sideOr(
          (s) => BorderSide(color: s.contains(WidgetState.disabled) ? AppColors.textOff : AppColors.outline),
        ),
      ),
    ),
    hoverColor: Colors.white.withValues(alpha: 0.08),
    splashColor: Colors.white.withValues(alpha: 0.06),
    highlightColor: Colors.white.withValues(alpha: 0.04),
    focusColor: scheme.primary.withValues(alpha: 0.24),
    pageTransitionsTheme: const PageTransitionsTheme(
      builders: {
        TargetPlatform.windows: FadeUpwardsPageTransitionsBuilder(),
        TargetPlatform.linux: FadeUpwardsPageTransitionsBuilder(),
        TargetPlatform.macOS: FadeUpwardsPageTransitionsBuilder(),
        TargetPlatform.android: FadeUpwardsPageTransitionsBuilder(),
        TargetPlatform.iOS: CupertinoPageTransitionsBuilder(),
      },
    ),
    // Sliders are neutral: track in [AppColors.outline], gray fill and thumb. The control is 24
    // high; rows that need a larger touch area add it themselves (DevelopSliderTile).
    sliderTheme: SliderThemeData(
      // Touch screens accept only horizontal drags. The panels scroll vertically, and a finger that
      // rests on a slider before scrolling must not change it.
      allowedInteraction: switch (defaultTargetPlatform) {
        TargetPlatform.android || TargetPlatform.iOS || TargetPlatform.fuchsia => SliderInteraction.slideOnly,
        _ => SliderInteraction.tapAndSlide,
      },
      trackHeight: 2.0,
      activeTrackColor: AppColors.instrumentFill,
      inactiveTrackColor: AppColors.outline,
      disabledActiveTrackColor: AppColors.textOff,
      disabledInactiveTrackColor: AppColors.hairline,
      thumbColor: AppColors.instrumentThumb,
      disabledThumbColor: AppColors.textOff,
      overlayColor: Colors.white.withValues(alpha: 0.12),
      trackShape: const NeutralTrackShape(),
      thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 7, elevation: 0, pressedElevation: 0),
      rangeThumbShape: const RoundRangeSliderThumbShape(enabledThumbRadius: 7, elevation: 0, pressedElevation: 0),
      overlayShape: const HitOverlayShape(hit: 24, paintRadius: 12),
      tickMarkShape: SliderTickMarkShape.noTickMark,
      valueIndicatorColor: AppColors.raised,
      valueIndicatorTextStyle: text(AppTypography.value),
    ),
  );
}

/// Replaces surfaces and lines by neutral grays and text by [AppColors]. Accent and error colors
/// stay.
ColorScheme _neutral(ColorScheme s) => s.copyWith(
  surface: AppColors.surface,
  onSurface: AppColors.text,
  onSurfaceVariant: AppColors.text2,
  surfaceDim: AppColors.surround,
  surfaceBright: AppColors.raised,
  surfaceContainerLowest: AppColors.surround,
  surfaceContainerLow: AppColors.surface,
  surfaceContainer: AppColors.inset,
  surfaceContainerHigh: AppColors.raised,
  surfaceContainerHighest: const Color(0xFF333333),
  surfaceTint: Colors.transparent,
  outline: AppColors.outline,
  outlineVariant: const Color(0xFF3A3A3A),
  inverseSurface: const Color(0xFFE6E6E6),
  onInverseSurface: AppColors.surface,
  error: AppColors.error,
);

/// Builds a dark [ColorScheme] from a seed color.
ColorScheme customColorScheme(int seed) {
  final r = (seed >> 16) & 0xFF;
  final g = (seed >> 8) & 0xFF;
  final b = seed & 0xFF;
  final isGray = (r - g).abs() <= 2 && (g - b).abs() <= 2 && (r - b).abs() <= 2;
  if (isGray) return _grayScheme(seed);

  return ColorScheme.fromSeed(
    seedColor: Color(seed),
    brightness: Brightness.dark,
  ).copyWith(surface: AppColors.surface, onSurface: AppColors.textPrimary);
}

/// Builds a neutral [ColorScheme] from a gray seed.
///
/// The luma of the seed is mapped to 148–255, so that accent text has a contrast of 4.5:1 on
/// dialogs too.
ColorScheme _grayScheme(int seed) {
  final r = (seed >> 16) & 0xFF;
  final g = (seed >> 8) & 0xFF;
  final b = seed & 0xFF;
  final v = (r * 0.299 + g * 0.587 + b * 0.114).round();
  final mv = 148 + (v * 107 / 255).round();
  final primary = Color.fromARGB(255, mv, mv, mv);
  final cv = (mv * 0.30).round();
  final container = Color.fromARGB(255, cv, cv, cv);

  return ColorScheme.fromSeed(
    seedColor: primary,
    brightness: Brightness.dark,
  ).copyWith(
    primary: primary,
    onPrimary: AppColors.surround,
    primaryContainer: container,
    onPrimaryContainer: primary,
    secondary: primary,
    onSecondary: AppColors.surround,
    secondaryContainer: container,
    onSecondaryContainer: primary,
    tertiary: primary,
    onTertiary: AppColors.surround,
    tertiaryContainer: container,
    onTertiaryContainer: primary,
    surface: AppColors.surface,
    onSurface: AppColors.textPrimary,
    surfaceTint: primary,
  );
}
