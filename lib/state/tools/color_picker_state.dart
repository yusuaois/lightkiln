import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Color at a point, RGB 0–255.
@immutable
class PickedColor {
  final int r, g, b;
  final double nx, ny; // normalized position, to place the overlay
  const PickedColor(this.r, this.g, this.b, this.nx, this.ny);

  int get luma =>
      ((r * 299 + g * 587 + b * 114) / 1000).round(); // Rec. 601 luma
  String get hex =>
      '#${r.toRadixString(16).padLeft(2, '0')}'
              '${g.toRadixString(16).padLeft(2, '0')}'
              '${b.toRadixString(16).padLeft(2, '0')}'
          .toUpperCase();
}

/// Whether the color picker is on.
class ColorPickerModeNotifier extends Notifier<bool> {
  @override
  bool build() => false;
  void toggle() => state = !state;
  void set(bool v) => state = v;
}

final colorPickerModeProvider = NotifierProvider<ColorPickerModeNotifier, bool>(
  ColorPickerModeNotifier.new,
);

/// The current color.
class PickedColorNotifier extends Notifier<PickedColor?> {
  @override
  PickedColor? build() => null;
  void set(PickedColor? c) => state = c;
}

final pickedColorProvider = NotifierProvider<PickedColorNotifier, PickedColor?>(
  PickedColorNotifier.new,
);
