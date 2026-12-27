import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import 'app_colors.dart';
import 'app_spacing.dart';
import 'app_typography.dart';
import 'neutral_slider.dart';

/// 从种子色构建完整的暗色 [ThemeData]
///
/// 灰阶种子（白/灰/黑）走 [_grayScheme] 中性路径，避免
/// [ColorScheme.fromSeed] 注入默认蓝色调。无论种子是什么，面和线都换成中性灰（[_neutral]）：
/// 强调色只留给选中、开关打开、主要操作和键盘焦点
ThemeData appTheme(ColorScheme seedScheme) {
  final scheme = _neutral(seedScheme);
  final focusSide = BorderSide(color: scheme.primary, width: 2);
  WidgetStateProperty<BorderSide?> sideOr(BorderSide? Function(Set<WidgetState> s) rest) =>
      WidgetStateProperty.resolveWith((s) => s.contains(WidgetState.focused) ? focusSide : rest(s));
  final focusOnly = ButtonStyle(side: sideOr((_) => null));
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
      titleTextStyle: AppTypography.headline.copyWith(color: AppColors.text),
    ),
    dialogTheme: DialogThemeData(
      backgroundColor: AppColors.raised,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(AppRadii.sheet)),
      titleTextStyle: AppTypography.headline.copyWith(color: AppColors.text),
      contentTextStyle: AppTypography.body.copyWith(color: AppColors.text2),
      // 上下只留一点：手机横屏开着键盘时没多少高度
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
      textStyle: AppTypography.body.copyWith(color: AppColors.text),
    ),
    dividerTheme: const DividerThemeData(color: AppColors.hairline),
    snackBarTheme: SnackBarThemeData(
      backgroundColor: AppColors.raised,
      contentTextStyle: AppTypography.body.copyWith(color: AppColors.text),
      actionTextColor: scheme.primary,
      behavior: SnackBarBehavior.floating,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(AppRadii.control)),
    ),
    // 键盘焦点：按钮类加一圈 2 的强调色（Windows 上看得见）；InkWell 类用强调色的底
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
    // 滑块是中性的仪表：轨道 [AppColors.outline]，填充和拇指中性灰，不用强调色。控件高 24（和原来一样）；
    // 要更大触控区的行自己给（DevelopSliderTile）
    sliderTheme: SliderThemeData(
      // 触屏上只认横着拖：滑块在能上下滚的面板里，按着它停一下再滚，不能改到数值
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
      valueIndicatorTextStyle: AppTypography.value.copyWith(color: AppColors.text),
    ),
  );
}

/// 面和线换成中性灰（R = G = B），文字换成 [AppColors] 的内容色；强调色（primary 一组）、错误色照旧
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

/// 从种子色构建暗色 [ColorScheme]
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

/// 从灰度 seed 构建纯中性 ColorScheme
///
/// 种子色的 luma 会被重映射到 [148, 255] 区间：强调色做字时在对话框的底（raised）上也够 4.5:1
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
