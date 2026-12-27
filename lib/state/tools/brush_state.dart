import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Brush mode: painting, smart select by color, or subject by model.
enum BrushMode { paint, wand, subject }

/// Range and default of the size of the local brush, also for the dodge, burn and sponge presets.
///
/// This is radius ÷ output width. It is divided by the zoom on pointer down, so the size on screen
/// does not depend on the zoom. Shown as ×100.
const double kBrushRadiusMin = 0.001, kBrushRadiusMax = 0.30, kBrushRadiusDefault = 0.015;

/// Slider position t in [0, 1] → radius, on a logarithmic scale `min · (max / min)^t`, finer for
/// small sizes. Ends exactly at [kBrushRadiusMin] and [kBrushRadiusMax].
double brushRadiusFromSlider(double t) {
  if (!(t > 0)) return kBrushRadiusMin;
  if (t >= 1) return kBrushRadiusMax;
  return (kBrushRadiusMin * math.pow(kBrushRadiusMax / kBrushRadiusMin, t)).clamp(kBrushRadiusMin, kBrushRadiusMax);
}

/// Inverse of [brushRadiusFromSlider]. Radii outside the range map to the ends.
double brushRadiusToSlider(double radius) {
  if (!(radius > kBrushRadiusMin)) return 0;
  if (radius >= kBrushRadiusMax) return 1;
  return (math.log(radius / kBrushRadiusMin) / math.log(kBrushRadiusMax / kBrushRadiusMin)).clamp(0.0, 1.0);
}

/// Radius after one key press: ×1.2 or ÷1.2, but at least 0.001, the smallest step shown in the
/// panel, so that the number always changes.
double steppedBrushRadius(double radius, {required bool larger, required double min, required double max}) {
  final next = larger ? math.max(radius * 1.2, radius + 0.001) : math.min(radius / 1.2, radius - 0.001);
  return next.clamp(min, max);
}

/// Hardness after one key press: the next multiple of ten percent.
double steppedBrushHardness(double hardness, {required bool harder}) {
  final percent = (hardness * 100).round();
  final next = harder ? (percent ~/ 10 + 1) * 10 : ((percent + 9) ~/ 10 - 1) * 10;
  return next.clamp(0, 100) / 100;
}

/// Size as shown (radius × 100): one decimal below 10, none above.
String formatBrushSize(double radius) {
  final v = radius * 100;
  final one = v.toStringAsFixed(1);
  return double.parse(one) < 10 ? one : v.round().toString();
}

@immutable
class BrushSettings {
  // ---- Painting ----
  final double radius; // ÷ output width, default [kBrushRadiusDefault]
  final double hardness; // 0–1, default 0.7
  final double flow; // 0–1, default 1.0
  final bool erase; // erase instead of add
  final bool autoMask;
  final double tolerance; // color tolerance of Auto Mask, 0–1
  final BrushMode mode; // paint / wand / subject

  // ---- Smart select ----
  final double wandTolerance; // 0–1, default 0.08
  final bool wandInvert; // selects the background

  // ---- Transient UI state ----
  final bool wandBusy; // smart select running
  final bool samBusy; // subject segmentation running
  final bool samUnavailable; // model not available
  final bool samNegative; // next point excludes

  const BrushSettings({
    this.radius = kBrushRadiusDefault,
    this.hardness = 0.7,
    this.flow = 1.0,
    this.erase = false,
    this.autoMask = false,
    this.tolerance = 0.15,
    this.mode = BrushMode.paint,
    this.wandTolerance = 0.08,
    this.wandInvert = false,
    this.wandBusy = false,
    this.samBusy = false,
    this.samUnavailable = false,
    this.samNegative = false,
  });

  static const neutral = BrushSettings();

  BrushSettings copyWith({
    double? radius,
    double? hardness,
    double? flow,
    bool? erase,
    bool? autoMask,
    double? tolerance,
    BrushMode? mode,
    double? wandTolerance,
    bool? wandInvert,
    bool? wandBusy,
    bool? samBusy,
    bool? samUnavailable,
    bool? samNegative,
  }) => BrushSettings(
    radius: radius ?? this.radius,
    hardness: hardness ?? this.hardness,
    flow: flow ?? this.flow,
    erase: erase ?? this.erase,
    autoMask: autoMask ?? this.autoMask,
    tolerance: tolerance ?? this.tolerance,
    mode: mode ?? this.mode,
    wandTolerance: wandTolerance ?? this.wandTolerance,
    wandInvert: wandInvert ?? this.wandInvert,
    wandBusy: wandBusy ?? this.wandBusy,
    samBusy: samBusy ?? this.samBusy,
    samUnavailable: samUnavailable ?? this.samUnavailable,
    samNegative: samNegative ?? this.samNegative,
  );
}

class BrushSettingsNotifier extends Notifier<BrushSettings> {
  @override
  BrushSettings build() => BrushSettings.neutral;

  void setRadius(double v) => state = state.copyWith(radius: v);
  void setHardness(double v) => state = state.copyWith(hardness: v);
  void setFlow(double v) => state = state.copyWith(flow: v);
  void setErase(bool v) => state = state.copyWith(erase: v);
  void setAutoMask(bool v) => state = state.copyWith(autoMask: v);
  void setTolerance(double v) => state = state.copyWith(tolerance: v);
  void setMode(BrushMode v) => state = state.copyWith(mode: v);
  void setWandTolerance(double v) => state = state.copyWith(wandTolerance: v);
  void setWandInvert(bool v) => state = state.copyWith(wandInvert: v);
  void setWandBusy(bool v) => state = state.copyWith(wandBusy: v);
  void setSamBusy(bool v) => state = state.copyWith(samBusy: v);
  void setSamUnavailable(bool v) => state = state.copyWith(samUnavailable: v);
  void setSamNegative(bool v) => state = state.copyWith(samNegative: v);
}

final brushSettingsProvider =
    NotifierProvider<BrushSettingsNotifier, BrushSettings>(
      BrushSettingsNotifier.new,
    );
