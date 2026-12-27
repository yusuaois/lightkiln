import 'package:flutter/foundation.dart';

/// Spacing.
class AppSpacing {
  AppSpacing._();

  /// Horizontal margin of panel content: section titles, labels and slider tracks start here.
  static const inset = 16.0;

  /// Minimum height of a tappable row (slider, switch, tab): 48 for touch, 32 for a mouse.
  static const hitTouch = 48.0;
  static const hitPointer = 32.0;
  static double hitFor(TargetPlatform p) =>
      p == TargetPlatform.android || p == TargetPlatform.iOS || p == TargetPlatform.fuchsia ? hitTouch : hitPointer;

  static const xs = 4.0;
  static const sm = 8.0;
  static const md = 12.0;
  static const lg = 16.0;
  static const xl = 20.0;
  static const xxl = 24.0;

  // ---- Sections ----
  static const sectionTop = 14.0;
  static const sectionBottom = 6.0;
  static const sectionHorizontal = lg; // 16

  // ── Slider tile ──
  static const sliderHorizontal = lg; // 16
  static const sliderVertical = xs; // 4
}

/// Corner radii.
class AppRadii {
  AppRadii._();

  static const small = 4.0; // Indicators, small marks
  static const control = 8.0; // Buttons, input fields, menus, rows
  static const card = 10.0; // Cards, such as the one around the preview
  static const sheet = 14.0; // Dialogs, bottom sheets
}
