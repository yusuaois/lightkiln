import 'dart:math' as math;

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

/// 滑块的触控区：控件的高由它决定；按下时画的光圈仍是半径 [paintRadius]
class HitOverlayShape extends RoundSliderOverlayShape {
  const HitOverlayShape({required this.hit, this.paintRadius = 14}) : super(overlayRadius: paintRadius);

  final double hit;
  final double paintRadius;

  @override
  Size getPreferredSize(bool isEnabled, bool isDiscrete) => Size(hit, hit);
}
