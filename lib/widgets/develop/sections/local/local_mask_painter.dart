import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import '../../../../core/geometry/vec.dart';
import '../../../../core/geometry/view_transform.dart';
import '../../../../core/theme/app_colors.dart';
import '../../../../core/models/local_adjustment.dart';
import '../../../../core/models/mask_shape.dart';
import '../../../../brushes/shared/stamp/stamp_painter_utils.dart';

class MaskPainter extends CustomPainter {
  final List<LocalAdjustment> locals;
  final String? selectedId;
  final Size displaySize;
  final List<Offset>? inProgressPoints;
  final double brushRadiusNorm;
  final bool brushErase;
  final ui.Image? baseViz;
  final Color primaryColor;

  /// 蒙版数据是归一化的输出坐标，显示换算只走这里
  ViewTransform get _view => ViewTransform.normalized(displaySize: displaySize);

  Offset _pt(double x, double y) => _view.outputToDisplay(Vec2(x, y));

  MaskPainter({
    required this.locals,
    required this.selectedId,
    required this.displaySize,
    required this.primaryColor,
    this.inProgressPoints,
    this.brushRadiusNorm = 0.08,
    this.brushErase = false,
    this.baseViz,
  });

  @override
  void paint(Canvas canvas, Size size) {
    for (final l in locals) {
      final selected = l.id == selectedId;
      final stroke = Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = selected ? 2.0 : 1.0
        ..color = selected ? primaryColor : AppColors.disabledText;
      final fill = Paint()
        ..style = PaintingStyle.fill
        ..color = selected ? primaryColor : AppColors.faintText;

      final shape = l.mask;
      if (shape is LinearGradientMask) {
        _paintLinear(canvas, shape, stroke, fill, selected);
      } else if (shape is RadialGradientMask) {
        _paintRadial(canvas, shape, stroke, fill, selected);
      } else if (shape is BrushMask) {
        final ip = selected ? inProgressPoints : null;
        _paintBrush(canvas, shape, selected, ip);
      }
    }
  }

  void _paintLinear(
    Canvas canvas,
    LinearGradientMask m,
    Paint stroke,
    Paint fill,
    bool selected,
  ) {
    final s = _pt(m.startX, m.startY);
    final e = _pt(m.endX, m.endY);
    canvas.drawLine(s, e, stroke);
    final r = selected ? 7.0 : 5.0;
    canvas.drawCircle(s, r, fill);
    canvas.drawCircle(e, r, fill);
  }

  void _paintRadial(
    Canvas canvas,
    RadialGradientMask m,
    Paint stroke,
    Paint fill,
    bool selected,
  ) {
    final c = _pt(m.centerX, m.centerY);
    final path = Path();
    const N = 64;
    final cs = math.cos(m.rotation);
    final sn = math.sin(m.rotation);
    for (int i = 0; i <= N; i++) {
      final theta = i * 2 * math.pi / N;
      final lx = m.radiusX * math.cos(theta);
      final ly = m.radiusY * math.sin(theta);
      final wx = lx * cs - ly * sn;
      final wy = lx * sn + ly * cs;
      final p = c + _pt(wx, wy);
      if (i == 0) {
        path.moveTo(p.dx, p.dy);
      } else {
        path.lineTo(p.dx, p.dy);
      }
    }
    path.close();
    canvas.drawPath(path, stroke);
    final r = selected ? 7.0 : 5.0;
    canvas.drawCircle(c, r, fill);
    if (selected) {
      final right =
          c +
          _pt(m.radiusX * math.cos(m.rotation), m.radiusX * math.sin(m.rotation));
      final bottom =
          c +
          _pt(-m.radiusY * math.sin(m.rotation), m.radiusY * math.cos(m.rotation));
      canvas.drawCircle(right, r, fill);
      canvas.drawCircle(bottom, r, fill);
    }
  }

  void _paintBrush(
    Canvas canvas,
    BrushMask m,
    bool selected,
    List<Offset>? inProgress,
  ) {
    final hasIp = inProgress != null && inProgress.isNotEmpty;
    final hasBase = selected && baseViz != null;
    if (m.strokes.isEmpty && !hasIp && !hasBase) return;
    final tint = primaryColor.withValues(alpha: selected ? 0.22 : 0.10);

    canvas.saveLayer(Offset.zero & displaySize, Paint());
    if (hasBase) {
      canvas.drawImageRect(
        baseViz!,
        Rect.fromLTWH(
          0,
          0,
          baseViz!.width.toDouble(),
          baseViz!.height.toDouble(),
        ),
        Offset.zero & displaySize,
        Paint(),
      );
    }
    for (final s in m.strokes) {
      _overlayStroke(canvas, s.points, s.radius, s.erase, tint);
    }
    if (hasIp) {
      _overlayStroke(canvas, inProgress, brushRadiusNorm, brushErase, tint);
    }
    canvas.restore();
  }

  void _overlayStroke(
    Canvas canvas,
    List<Offset> pts,
    double radiusNorm,
    bool erase,
    Color tint,
  ) {
    if (pts.isEmpty) return;
    final paint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round
      ..strokeWidth = _view.outputLengthToDisplay(radiusNorm * 2);
    if (erase) {
      paint
        ..blendMode = BlendMode.dstOut
        ..color = const Color(0xFFFFFFFF);
    } else {
      paint.color = tint;
    }
    if (pts.length == 1) {
      final fill = Paint()..style = PaintingStyle.fill;
      if (erase) {
        fill
          ..blendMode = BlendMode.dstOut
          ..color = const Color(0xFFFFFFFF);
      } else {
        fill.color = tint;
      }
      canvas.drawCircle(
        _pt(pts[0].dx, pts[0].dy),
        _view.outputLengthToDisplay(radiusNorm),
        fill,
      );
      return;
    }
    final p0 = _pt(pts[0].dx, pts[0].dy);
    final path = Path()..moveTo(p0.dx, p0.dy);
    for (int i = 1; i < pts.length; i++) {
      final p = _pt(pts[i].dx, pts[i].dy);
      path.lineTo(p.dx, p.dy);
    }
    canvas.drawPath(path, paint);
  }

  @override
  bool shouldRepaint(MaskPainter old) =>
      !identical(old.locals, locals) ||
      old.selectedId != selectedId ||
      old.displaySize != displaySize ||
      old.brushRadiusNorm != brushRadiusNorm ||
      old.brushErase != brushErase ||
      old.baseViz != baseViz ||
      !_listEq(old.inProgressPoints, inProgressPoints);

  static bool _listEq(List<Offset>? a, List<Offset>? b) {
    if (identical(a, b)) return true;
    if (a == null || b == null) return false;
    return a.length == b.length;
  }
}

/// 独立的光标绘制器，仅在光标位置变化时重绘（不影响遮罩层）
class MaskCursorPainter extends CustomPainter {
  final Offset? cursorScreen;
  final double brushRadiusNorm;
  final bool wandMode;
  final bool subjectNegative;
  final Size displaySize;
  final Color primaryColor;
  final double zoomScale;

  MaskCursorPainter({
    required this.cursorScreen,
    required this.brushRadiusNorm,
    required this.wandMode,
    required this.subjectNegative,
    required this.displaySize,
    required this.primaryColor,
    this.zoomScale = 1.0,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final c = cursorScreen;
    if (c == null) return;
    if (wandMode) {
      final p1 = Paint()
        ..color = Colors.black54
        ..strokeWidth = 2.5;
      final p2 = Paint()
        ..color = AppColors.textPrimary
        ..strokeWidth = 1.2;
      const len = 11.0;
      for (final p in [p1, p2]) {
        canvas.drawLine(c + const Offset(-len, 0), c + const Offset(len, 0), p);
        canvas.drawLine(c + const Offset(0, -len), c + const Offset(0, len), p);
      }
      canvas.drawCircle(
        c,
        3,
        Paint()
          ..color = subjectNegative ? AppColors.semanticError : primaryColor,
      );
      return;
    }
    drawTargetCursor(
      canvas,
      c,
      ViewTransform.normalized(
        displaySize: displaySize,
      ).outputLengthToDisplay(brushRadiusNorm),
      zoomScale,
    );
  }

  @override
  bool shouldRepaint(MaskCursorPainter old) =>
      old.cursorScreen != cursorScreen ||
      old.brushRadiusNorm != brushRadiusNorm ||
      old.wandMode != wandMode ||
      old.subjectNegative != subjectNegative ||
      old.zoomScale != zoomScale;
}
