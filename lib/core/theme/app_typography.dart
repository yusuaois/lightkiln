import 'package:flutter/material.dart';

/// Text styles. New code uses the four sizes (11 / 12 / 14 / 16) and two weights of the scale; the
/// older names below are being replaced.
class AppTypography {
  AppTypography._();

  // ---- Scale ----
  /// Hints, units, tab labels, minor metadata.
  static const caption = TextStyle(fontSize: 11);

  /// Section tags of the editing panels, in fixed English capitals.
  static const sectionTag = TextStyle(fontSize: 11, fontWeight: FontWeight.w600, letterSpacing: 1.4);

  /// Slider labels, row labels, small buttons.
  static const label = TextStyle(fontSize: 12);

  /// Values: tabular figures in the same font.
  static const value = TextStyle(
    fontSize: 12,
    fontWeight: FontWeight.w500,
    fontFeatures: [FontFeature.tabularFigures()],
  );

  /// Dialog text, settings rows, lists.
  static const body = TextStyle(fontSize: 14);

  /// Row titles in the settings and small titles in panels. No capitals or letter spacing.
  static const title = TextStyle(fontSize: 14, fontWeight: FontWeight.w600);

  /// Titles of dialogs and pages.
  static const headline = TextStyle(fontSize: 16, fontWeight: FontWeight.w600);

  // ---- Labels ----
  static const labelSmall = TextStyle(fontSize: 10, letterSpacing: 1.4);
  static const labelMedium = TextStyle(fontSize: 10.5);

  // ---- Body text ----
  static const bodySmall = TextStyle(fontSize: 11);
  static const bodyMedium = TextStyle(fontSize: 11.5);
  static const bodyLarge = TextStyle(fontSize: 12);

  // ---- Titles ----
  static const titleSmall = TextStyle(fontSize: 12.5);
  static const titleMedium = TextStyle(
    fontSize: 13.5,
    fontWeight: FontWeight.w600,
  );

  // ---- Headlines ----
  static const headlineSmall = TextStyle(fontSize: 15);
  static const headlineMedium = TextStyle(fontSize: 16);
}
