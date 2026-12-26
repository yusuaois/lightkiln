import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import 'app_colors.dart';
import 'app_spacing.dart';

/// 滑块的轨道：中性灰；只从中性点填到拇指，中性点在两端之间时画一道刻度。
///
/// [neutral] 是中性点在轨道上的位置（0..1）；0 = 最小值那一端，即普通的「从起点填」。轨道两端离控件边缘 [inset]，
/// 与面板内容的左右边距对齐，和触控区的大小无关。[centerFromBottom] 给定时轨道（和拇指）的中心离控件底边这么远，
/// 触控区往上加高时轨道不跟着动；不给时在正中。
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

/// 两个把手的滑块的轨道：和 [NeutralTrackShape] 同一个矩形、同一条底线，两个把手之间填满；两边再画出羽化：
/// 从把手往外 [feather]（占整条轨道的比例）那么长，填充淡到没有，超出轨道的截掉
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
    // 蒙版在羽化里是 smoothstep：照它淡出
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

/// 滑块的触控区：控件的高由它决定；按下时画的光圈仍是半径 [paintRadius]
class HitOverlayShape extends RoundSliderOverlayShape {
  const HitOverlayShape({required this.hit, this.paintRadius = 14}) : super(overlayRadius: paintRadius);

  final double hit;
  final double paintRadius;

  @override
  Size getPreferredSize(bool isEnabled, bool isDiscrete) => Size(hit, hit);
}

/// 两个把手的滑块用的光圈：宽是 0，高照旧。
///
/// RangeSlider 拿光圈的宽当「指针在不在把手上」的范围；控件拆掉之后再来的指针事件还会按它去动已经释放的动画。
/// 宽是 0 就没有这个范围；按住把手时的光圈照画。
class RangeHitOverlayShape extends HitOverlayShape {
  const RangeHitOverlayShape({required super.hit, super.paintRadius});

  @override
  Size getPreferredSize(bool isEnabled, bool isDiscrete) => Size(0, hit);
}
