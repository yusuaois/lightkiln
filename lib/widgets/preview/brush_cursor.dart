import 'dart:math' as math;
import 'dart:ui';

import 'package:flutter/material.dart' show Colors;

import '../../core/geometry/geometry_chain.dart';
import '../../core/geometry/vec.dart';
import '../../core/geometry/view_transform.dart';
import '../../input/stroke_input_sampler.dart';

/// 平滑的笔尖落后指针超过这么远（屏幕上的逻辑像素）时，光标的圈和笔尖之间连一条线
const double kBrushLeashAbove = 2;

/// 正在画的一笔 [stroke] 要不要从光标 [cursor] 连一条线到笔尖：要的话是笔尖的位置（显示坐标），不要时为 null。
/// [markScale] = 1 / 缩放
Offset? brushLeashEnd(StrokeInputSampler? stroke, Offset? cursor, double markScale) {
  final tip = stroke?.smoothedTip;
  if (tip == null || cursor == null) return null;
  return (tip - cursor).distance > kBrushLeashAbove * markScale ? tip : null;
}

/// 从光标的圈心 [cursor] 到笔尖 [end] 的细线，笔尖那一头一个小圆点。线与点选十字同样；[scale] = 1 / 缩放
void drawBrushLeash(Canvas canvas, Offset cursor, Offset end, {double scale = 1}) {
  final outline = Paint()
    ..color = Colors.black54
    ..strokeWidth = 2.5 * scale;
  final line = Paint()
    ..color = Colors.white
    ..strokeWidth = 1.2 * scale;
  canvas.drawLine(cursor, end, outline);
  canvas.drawLine(cursor, end, line);
  canvas.drawCircle(end, 2.7 * scale, Paint()..color = Colors.black54);
  canvas.drawCircle(end, 2 * scale, Paint()..color = Colors.white);
}

/// 画笔光标上的笔尖：C 里以 [center] 为圆心、半径 [radiusC] 的圆（一笔的一个点实际画到的范围）在显示坐标里的样子。
///
/// 没有镜头校正、透视时几何是相似变换，笔尖在显示坐标里仍是圆（[circle]：圆心、半径）；有的时候把圆上的点逐个经
/// 几何链映射到输出、再到显示（[outer]），透视、镜头校正下是椭圆一类的形状。[inner]：硬度的内圈（覆盖率从这里往外
/// 变淡：半径 hardness · radiusC），硬度是 0 或 1 时没有。圆上没有像的点跳过，只画有像的那几段
class BrushTip {
  /// 圆心在显示坐标里的位置
  final Offset at;

  /// 相似变换时：外圈的半径（显示坐标）。否则为 null
  final double? circle;

  /// 不是相似变换时的外圈、内圈
  final Path? outer;
  final Path? inner;

  /// 内圈的半径与外圈之比（0 = 没有内圈）
  final double innerRatio;

  /// 外圈在显示坐标里的外包
  final Rect bounds;

  const BrushTip._(this.at, this.circle, this.outer, this.inner, this.innerRatio, this.bounds);

  /// 映射圆周时取的点数
  static const int segments = 96;

  /// [center]（C）没有像（定义域外）时为 null。[display]：圆心在显示坐标里的已知位置（指针所在处），相似变换时圆画在
  /// 这里，不经过 C 来回换算
  static BrushTip? of(
    GeometryChain chain,
    ViewTransform view,
    Vec2 center,
    double radiusC,
    double hardness, {
    Offset? display,
  }) {
    final o = chain.toOutput(center);
    if (o == null) return null;
    final at = display ?? view.outputToDisplay(o);
    final h = hardness.clamp(0.0, 1.0);
    final ratio = h > 0.02 && h < 0.98 ? h : 0.0;
    if (chain.lens.isIdentity && chain.perspective.isIdentity) {
      final s = chain.similarityAt(center)?.scale ?? 1.0;
      final r = view.outputLengthToDisplay(radiusC * s);
      return BrushTip._(at, r, null, null, ratio, Rect.fromCircle(center: at, radius: r));
    }
    final outer = _ring(chain, view, center, radiusC);
    if (outer == null) return null;
    final inner = ratio > 0 ? _ring(chain, view, center, radiusC * ratio)?.$1 : null;
    return BrushTip._(at, null, outer.$1, inner, ratio, outer.$2);
  }

  static (Path, Rect)? _ring(GeometryChain chain, ViewTransform view, Vec2 c, double r) {
    final path = Path();
    var open = false, any = false;
    var l = double.infinity, t = double.infinity, rt = -double.infinity, b = -double.infinity;
    for (var i = 0; i <= segments; i++) {
      final a = i * 2 * math.pi / segments;
      final o = chain.toOutput(Vec2(c.x + r * math.cos(a), c.y + r * math.sin(a)));
      if (o == null) {
        open = false;
        continue;
      }
      final d = view.outputToDisplay(o);
      open ? path.lineTo(d.dx, d.dy) : path.moveTo(d.dx, d.dy);
      open = true;
      any = true;
      l = math.min(l, d.dx);
      t = math.min(t, d.dy);
      rt = math.max(rt, d.dx);
      b = math.max(b, d.dy);
    }
    return any ? (path, Rect.fromLTRB(l, t, rt, b)) : null;
  }

  /// 外圈在屏幕上的大小（逻辑像素；[markScale] = 1 / 缩放）：外包较短的那一边的一半
  double screenRadius(double markScale) => math.min(bounds.width, bounds.height) / 2 / markScale;

  /// 画出来：外圈白线、黑色细边；内圈半透明的细线。线宽是屏幕上的大小（[markScale]）
  void paint(Canvas canvas, {double markScale = 1}) {
    final white = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.2 * markScale
      ..color = Colors.white;
    final dark = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 0.6 * markScale
      ..color = Colors.black54;
    final soft = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 0.8 * markScale
      ..color = const Color(0x99FFFFFF);
    final r = circle;
    if (r != null) {
      canvas.drawCircle(at, r, white);
      canvas.drawCircle(at, r, dark);
      if (innerRatio > 0) canvas.drawCircle(at, r * innerRatio, soft);
      return;
    }
    canvas.drawPath(outer!, white);
    canvas.drawPath(outer!, dark);
    final i = inner;
    if (i != null) canvas.drawPath(i, soft);
  }
}
