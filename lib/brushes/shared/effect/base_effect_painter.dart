import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../../../core/geometry/geometry_chain.dart';
import '../../../core/geometry/view_transform.dart';

/// 效果画笔 Painter 基类：笔画路径 + 单点圆 + 光标环
class BaseEffectPainter extends CustomPainter {
  final List<Offset> strokePoints;
  final bool isPainting;
  final Offset? cursorPos;
  final bool isHovering;
  final double brushNorm;
  final double zoomScale;
  final Color cursorColor;
  final Size imageDisplaySize;

  /// 笔画点在镜头校正后、透视之前的空间（归一化）
  final GeometryChain geometry;

  BaseEffectPainter({
    required this.strokePoints,
    required this.isPainting,
    this.cursorPos,
    required this.isHovering,
    required this.brushNorm,
    this.zoomScale = 1.0,
    required this.cursorColor,
    required this.imageDisplaySize,
    required this.geometry,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final view = ChainView(geometry, imageDisplaySize, GeoSpace.lensCorrected);
    if (strokePoints.length > 1) {
      final strokePaint = Paint()
        ..color = cursorColor.withValues(alpha: 0.188)
        ..style = PaintingStyle.stroke
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round
        ..strokeWidth = brushNorm * 2.0 * imageDisplaySize.width / zoomScale;

      final path = Path();
      var started = false;
      for (final p in strokePoints) {
        final pt = view.spaceNormToDisplay(p);
        if (pt == null) continue;
        if (started) {
          path.lineTo(pt.dx, pt.dy);
        } else {
          path.moveTo(pt.dx, pt.dy);
          started = true;
        }
      }
      canvas.drawPath(path, strokePaint);
    } else if (strokePoints.length == 1) {
      final fillPaint = Paint()
        ..color = cursorColor.withValues(alpha: 0.188)
        ..style = PaintingStyle.fill;
      final c = view.spaceNormToDisplay(strokePoints.first);
      if (c != null) {
        canvas.drawCircle(
          c,
          brushNorm * imageDisplaySize.width / zoomScale,
          fillPaint,
        );
      }
    }

    // 光标环
    if (isHovering && cursorPos != null && !isPainting) {
      final r = brushNorm * imageDisplaySize.width / zoomScale;
      canvas.drawCircle(
        cursorPos!,
        r,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.5 / zoomScale
          ..color = cursorColor,
      );
    }
  }

  @override
  bool shouldRepaint(covariant BaseEffectPainter old) {
    return !listEquals(strokePoints, old.strokePoints) ||
        isPainting != old.isPainting ||
        cursorPos != old.cursorPos ||
        isHovering != old.isHovering ||
        brushNorm != old.brushNorm ||
        zoomScale != old.zoomScale ||
        cursorColor != old.cursorColor ||
        imageDisplaySize != old.imageDisplaySize ||
        geometry != old.geometry;
  }
}
