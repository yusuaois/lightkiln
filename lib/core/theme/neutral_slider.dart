import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import 'app_colors.dart';
import 'app_spacing.dart';

/// Neutral gray slider track, filled only from the neutral point to the thumb.
///
/// [neutral] is the position of the neutral point, 0–1; one between the ends gets a tick, 0 fills
/// from the start. The track is inset by [inset] to line up with the panel margins. With
/// [centerFromBottom] the track and the thumb stay at that distance from the bottom when the touch
/// area grows upward; otherwise they are centered.
class NeutralTrackShape extends SliderTrackShape with BaseSliderTrackShape {
  const NeutralTrackShape({this.neutral = 0, this.inset = AppSpacing.inset, this.centerFromBottom});

  final double neutral;
  final double inset;
  final double? centerFromBottom;

  @override
  Rect getPreferredRect({
    required RenderBox parentBox,
    Offset offset = Offset.zero,
    required SliderThemeData sliderTheme,
    bool isEnabled = false,
    bool isDiscrete = false,
  }) {
    final h = sliderTheme.trackHeight ?? 2;
    final w = math.max(0.0, parentBox.size.width - 2 * inset);
    final boxH = parentBox.size.height;
    final cy = centerFromBottom == null ? boxH / 2 : math.max(h / 2, boxH - centerFromBottom!);
    return Rect.fromLTWH(offset.dx + inset, offset.dy + cy - h / 2, w, h);
  }

  @override
  void paint(
    PaintingContext context,
    Offset offset, {
    required RenderBox parentBox,
    required SliderThemeData sliderTheme,
    required Animation<double> enableAnimation,
    required TextDirection textDirection,
    required Offset thumbCenter,
    Offset? secondaryOffset,
    bool isDiscrete = false,
    bool isEnabled = false,
    double additionalActiveTrackHeight = 0,
  }) {
    final rect = getPreferredRect(
      parentBox: parentBox,
      offset: offset,
      sliderTheme: sliderTheme,
      isEnabled: isEnabled,
      isDiscrete: isDiscrete,
    );
    if (rect.width <= 0) return;
    final canvas = context.canvas;
    final trackColor =
        (isEnabled ? sliderTheme.inactiveTrackColor : sliderTheme.disabledInactiveTrackColor) ?? AppColors.outline;
    final fillColor =
        (isEnabled ? sliderTheme.activeTrackColor : sliderTheme.disabledActiveTrackColor) ?? AppColors.instrumentFill;
    canvas.drawRRect(RRect.fromRectAndRadius(rect, Radius.circular(rect.height / 2)), Paint()..color = trackColor);

    final n = neutral.clamp(0.0, 1.0);
    final nx = textDirection == TextDirection.rtl ? rect.right - n * rect.width : rect.left + n * rect.width;
    final a = math.min(nx, thumbCenter.dx);
    final b = math.max(nx, thumbCenter.dx);
    if (b - a > 0.5) {
      final h = rect.height + 1;
      final cy = rect.center.dy;
      canvas.drawRRect(
        RRect.fromLTRBR(a, cy - h / 2, b, cy + h / 2, Radius.circular(h / 2)),
        Paint()..color = fillColor,
      );
    }
    if (n > 0 && n < 1) {
      final cy = rect.center.dy;
      canvas.drawLine(
        Offset(nx, cy - 5),
        Offset(nx, cy + 5),
        Paint()
          ..color = trackColor
          ..strokeWidth = 1,
      );
    }
  }
}

/// Track of a range slider, on the same rectangle as [NeutralTrackShape].
///
/// Filled between the thumbs, then fading out over [feather] (a fraction of the track) on both
/// sides, cut off at the ends of the track.
class FeatheredRangeTrackShape extends RangeSliderTrackShape {
  const FeatheredRangeTrackShape({this.feather = 0, this.inset = AppSpacing.inset});

  final double feather;
  final double inset;

  @override
  Rect getPreferredRect({
    required RenderBox parentBox,
    Offset offset = Offset.zero,
    required SliderThemeData sliderTheme,
    bool isEnabled = false,
    bool isDiscrete = false,
  }) => NeutralTrackShape(inset: inset).getPreferredRect(
    parentBox: parentBox,
    offset: offset,
    sliderTheme: sliderTheme,
    isEnabled: isEnabled,
    isDiscrete: isDiscrete,
  );

  @override
  void paint(
    PaintingContext context,
    Offset offset, {
    required RenderBox parentBox,
    required SliderThemeData sliderTheme,
    required Animation<double> enableAnimation,
    required Offset startThumbCenter,
    required Offset endThumbCenter,
    bool isEnabled = false,
    bool isDiscrete = false,
    required TextDirection textDirection,
  }) {
    final rect = getPreferredRect(
      parentBox: parentBox,
      offset: offset,
      sliderTheme: sliderTheme,
      isEnabled: isEnabled,
      isDiscrete: isDiscrete,
    );
    if (rect.width <= 0) return;
    final canvas = context.canvas;
    final trackColor =
        (isEnabled ? sliderTheme.inactiveTrackColor : sliderTheme.disabledInactiveTrackColor) ?? AppColors.outline;
    final fillColor =
        (isEnabled ? sliderTheme.activeTrackColor : sliderTheme.disabledActiveTrackColor) ?? AppColors.instrumentFill;
    canvas.drawRRect(RRect.fromRectAndRadius(rect, Radius.circular(rect.height / 2)), Paint()..color = trackColor);

    final a = math.min(startThumbCenter.dx, endThumbCenter.dx);
    final b = math.max(startThumbCenter.dx, endThumbCenter.dx);
    final h = rect.height + 1;
    final top = rect.center.dy - h / 2, bottom = rect.center.dy + h / 2;
    if (b - a > 0.5) canvas.drawRect(Rect.fromLTRB(a, top, b, bottom), Paint()..color = fillColor);

    final f = feather.clamp(0.0, 1.0) * rect.width;
    if (f <= 0.5) return;
    // The mask uses a smoothstep feather, so fade the same way.
    const stops = [0.0, 0.25, 0.5, 0.75, 1.0];
    final colors = [for (final t in stops) fillColor.withValues(alpha: fillColor.a * t * t * (3 - 2 * t))];
    void fade(double from, double to) {
      final part = Rect.fromLTRB(math.min(from, to), top, math.max(from, to), bottom).intersect(
        Rect.fromLTRB(rect.left, top, rect.right, bottom),
      );
      if (part.width <= 0) return;
      canvas.drawRect(
        part,
        Paint()..shader = ui.Gradient.linear(Offset(from, 0), Offset(to, 0), colors, stops),
      );
    }

    fade(a - f, a);
    fade(b + f, b);
  }
}

/// Touch area of a slider: sets the height of the control. The halo still has the radius
/// [paintRadius].
class HitOverlayShape extends RoundSliderOverlayShape {
  const HitOverlayShape({required this.hit, this.paintRadius = 14}) : super(overlayRadius: paintRadius);

  final double hit;
  final double paintRadius;

  @override
  Size getPreferredSize(bool isEnabled, bool isDiscrete) => Size(hit, hit);
}

/// Overlay of a range slider, with zero width and unchanged height.
///
/// RangeSlider uses the overlay width to test whether the pointer is on a thumb, and pointer events
/// that arrive after the control is gone would drive disposed animations. With zero width there is
/// no such area; the halo is still painted while a thumb is held.
class RangeHitOverlayShape extends HitOverlayShape {
  const RangeHitOverlayShape({required super.hit, super.paintRadius});

  @override
  Size getPreferredSize(bool isEnabled, bool isDiscrete) => Size(0, hit);
}
