import 'package:flutter/material.dart';

/// Colors by role, for a neutral dark theme.
///
/// New code uses the roles. The older names after them remain for the preview area, the develop
/// page and tests. Contrast ratios are given on surround / surface / inset / raised.
class AppColors {
  AppColors._();

  // ---- Surfaces (R = G = B: no color cast around the preview) ----
  static const surround = Color(0xFF121212); // Behind the cards
  static const surface = Color(0xFF1E1E1E); // Cards, panels, the preview card
  static const inset = Color(0xFF242424); // Toolbars, tab rows and input fields inside panels
  static const raised = Color(0xFF2A2A2A); // Dialogs, menus, bottom sheets

  // ---- Text and icons ----
  static const text = Color(0xFFEBEBEB); // Titles, labels, changed values; 15.7 / 14.0 / 13.0 / 12.0
  static const text2 = Color(0xFFA8A8A8); // Slider labels, descriptions, inactive tabs; 7.9 / 7.0 / 6.5 / 6.0
  static const text3 = Color(0xFF949494); // Neutral values, hints, empty states; 6.2 / 5.5 / 5.1 / 4.7
  static const textOff = Color(0x61FFFFFF); // White 38%: disabled controls only

  // ---- Lines ----
  static const hairline = Color(0x14FFFFFF); // White 8%: dividers that carry no information
  static const outline = Color(0xFF737373); // Control borders, slider tracks; 4.0 / 3.5 / 3.3 / 3.0

  // ---- Sliders: neutral, without the accent color ----
  static const instrumentFill = Color(0xFFD6D6D6); // From the neutral point to the thumb
  static const instrumentThumb = Color(0xFFEBEBEB);

  // ---- Signals: results only ----
  static const error = Color(0xFFF47067); // 6.6 / 5.8 / 5.4 / 5.0
  static const warning = Color(0xFFFFCA28);
  static const success = Color(0xFF66BB6A);
  static const windowClose = Color(0xFFC42B1C); // Close button of the window under the mouse, as in Windows

  // ---- Backgrounds ----
  static const pureBlack = Color(0xFF000000); // Preview area and fullscreen
  static const scaffoldBg = Color(0xFF121212); // Main screen
  static const panelBg = Color(0xFF1E1E1E); // Cards and panels
  static const elevatedBg = Color(0xFF2A2A2A); // Raised layers such as dialogs
  static const fallbackBg = Color(0xFF1A1A1A);

  // ---- Text ----
  static const textPrimary = Color(0xFFFFFFFF); // Titles and active items
  // Older names, as opacities of white.
  static Color get disabledText => Colors.white.withValues(alpha: 0.38);
  static Color get faintText => Colors.white.withValues(alpha: 0.50);
  static Color get mediumText => Colors.white.withValues(alpha: 0.60);
  static Color get prominentText => Colors.white.withValues(alpha: 0.87);

  // ---- Active and highlighted ----
  static Color get activeValue => Colors.white.withValues(alpha: 0.95);

  // ---- Borders and dividers ----
  static Color get subtleBorder => Colors.white.withValues(alpha: 0.05);
  static Color get faintBorder => Colors.white.withValues(alpha: 0.12);
  static Color get lightBorder => Colors.white.withValues(alpha: 0.15);
  static Color get dividerLine => Colors.white.withValues(alpha: 0.08);

  // ---- Semantic colors, only where nothing else works ----
  static const semanticSuccess = success;
  static const semanticWarning = warning;
  static const semanticError = error;

  // ---- Channel colors ----
  // Histogram.
  static const histRed = Color(0xFFFF6464);
  static const histGreen = Color(0xFF60E060);
  static const histBlue = Color(0xFF6088FF);
  // Curves: RGB and luminance.
  static const curveRed = Color(0xFFE5534B);
  static const curveGreen = Color(0xFF4CAF50);
  static const curveBlue = Color(0xFF5B8DEF);
  static const curveLum = Color(0xFFCCCCCC);
  // The eight HSL bands.
  static const hslBand0 = Color(0xFFE53935);
  static const hslBand1 = Color(0xFFFB8C00);
  static const hslBand2 = Color(0xFFFDD835);
  static const hslBand3 = Color(0xFF43A047);
  static const hslBand4 = Color(0xFF00ACC1);
  static const hslBand5 = Color(0xFF1E88E5);
  static const hslBand6 = Color(0xFF8E24AA);
  static const hslBand7 = Color(0xFFD81B60);

  // ---- Debug log ----
  // Tags by category.
  static const debugInfra = Color(0xFF7986CB); // indigo-300: Core/Infra
  static const debugAi = Color(0xFFCE93D8); // purple-200: AI/ML
  static const debugImageIO = Color(0xFF80CBC4); // teal-200: Image I/O
  static const debugProcessing = Color(0xFF90CAF9); // blue-200: Processing
  static const debugExportIO = Color(0xFFFFCC80); // orange-200: Export/IO
  static const debugSystem = Color(0xFFB0BEC5); // blue-gray-200: System
  // Timestamps and rows.
  static const debugTimestamp = Color(0xFF666666);
  static const debugRowAlt = Color(0x05FFFFFF); // white 2%
  static const debugErrorBg = Color(0x10EF5350); // error 6%
  static const debugErrorBorder = Color(0x60EF5350); // error 38%
}
