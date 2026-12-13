import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../state/providers.dart';
import '../develop/sections/local/mask_tint.dart';

/// 笔迹层（阶段 7b 第四段）：涂抹中真实结果出不来的帧里这一笔的笔迹，和松手时还没有真实结果、画面上的文档还没有
/// 包含它的那几笔的笔迹（[ViewportRenderState.liveTraces]）。画在基层、tile 之上，画笔 overlay 之下，**在这一层自己
/// 的那一帧里直接用 Canvas 画**：显示坐标的折线，宽度是落笔处笔的直径（压力控制大小的一笔逐点按压力缩，
/// [LiveTracePainter.outlineOf]），圆头圆角，半透明、硬边；局部画笔是蒙版提示的
/// 颜色，修饰工具是它原来范围示意的颜色（[LiveTrace.color]：主题色、25% 不透明度，`retouchTraceColor`）。不做
/// 离屏的 pass（手机上一个离屏 pass 连提交、GPU、往返约 5 ms：渲染出来的笔迹三个 pass，每帧 13–15 ms，还要排在备料
/// 后面）
class LiveTraceLayer extends ConsumerWidget {
  const LiveTraceLayer({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final traces = ref.watch(viewportRenderProvider.select((s) => s.liveTraces));
    if (traces.isEmpty) return const SizedBox.shrink();
    return IgnorePointer(
      child: SizedBox.expand(child: CustomPaint(painter: LiveTracePainter(traces))),
    );
  }
}

/// 修饰工具的笔迹的边：宽度上限（屏幕上的逻辑像素）、不透明度
const double kRetouchTraceEdge = 1.5;
const double kRetouchTraceEdgeAlpha = 0.8;

/// 蒙版提示的颜色（[kMaskTintFilter] 在覆盖率 1 处给出的颜色）
const Color kTraceColor = Color.fromARGB(89, 230, 40, 40); // 0.35 × 255 ≈ 89

/// 画 [traces]（公开给测试：画到一张图上核对几何）
class LiveTracePainter extends CustomPainter {
  final List<LiveTrace> traces;
  const LiveTracePainter(this.traces);

  /// 一笔的折线（只有一个点时是一个圆点）
  static ui.Path pathOf(LiveTrace t) {
    final path = ui.Path();
    final pts = t.points;
    // 从 [LiveTrace.from] 画起：它前面的那一段已经在真实结果里了
    final first = math.min(math.max(0, t.from), math.max(0, pts.length - 1));
    if (pts.isEmpty) return path;
    path.moveTo(pts[first].dx, pts[first].dy);
    if (pts.length - first == 1) {
      path.lineTo(pts[first].dx, pts[first].dy);
    } else {
      for (var i = first + 1; i < pts.length; i++) {
        path.lineTo(pts[i].dx, pts[i].dy);
      }
    }
    return path;
  }

  /// 逐点宽度的一笔（[LiveTrace.scale]）的轮廓：每个点一个圆、每一段一个两端宽度不同的四边形，绕向相同、一次
  /// 填充（自己和自己重叠的地方不会更深）。[shrink]：每一处的半径都减掉这么多（描边时清掉的内圈；减到 0 的不画）
  static ui.Path outlineOf(LiveTrace t, {double shrink = 0}) {
    final path = ui.Path()..fillType = ui.PathFillType.nonZero;
    final pts = t.points, scale = t.scale!;
    if (pts.isEmpty) return path;
    final first = math.min(math.max(0, t.from), pts.length - 1);
    double r(int i) => math.max(0.0, t.width * scale[i] / 2 - shrink);
    for (var i = first; i < pts.length; i++) {
      final ri = r(i);
      if (ri > 0) path.addOval(ui.Rect.fromCircle(center: pts[i], radius: ri));
      if (i == first) continue;
      final a = pts[i - 1], b = pts[i];
      final ra = r(i - 1);
      final d = b - a;
      final len = d.distance;
      if (len < 1e-6 || (ra <= 0 && ri <= 0)) continue;
      // 法向取 (dy, −dx)：四边形与 addOval 的圆同一个绕向
      final nx = d.dy / len, ny = -d.dx / len;
      path
        ..moveTo(a.dx + nx * ra, a.dy + ny * ra)
        ..lineTo(b.dx + nx * ri, b.dy + ny * ri)
        ..lineTo(b.dx - nx * ri, b.dy - ny * ri)
        ..lineTo(a.dx - nx * ra, a.dy - ny * ra)
        ..close();
    }
    return path;
  }

  /// 逐点宽度的一笔：画法与等宽的一样（填充；修饰工具另描一圈边；擦除只描轮廓），形状换成 [outlineOf]
  void _paintVarying(Canvas canvas, LiveTrace t) {
    final w = t.width;
    final fill = Paint()
      ..style = PaintingStyle.fill
      ..isAntiAlias = true;
    final outline = outlineOf(t);
    final c = t.color;
    if (!t.erase) {
      canvas.drawPath(outline, fill..color = c ?? kTraceColor);
      if (c == null) return;
    }
    final edge = (w / 6).clamp(0.5, t.erase ? 2.0 : kRetouchTraceEdge);
    if (!t.erase && w <= 2 * edge) return;
    canvas.saveLayer(null, Paint());
    canvas.drawPath(
      outline,
      fill..color = t.erase ? const Color.fromARGB(200, 230, 40, 40) : c!.withValues(alpha: kRetouchTraceEdgeAlpha),
    );
    if (w > 2 * edge) {
      canvas.drawPath(
        outlineOf(t, shrink: edge),
        Paint()
          ..style = PaintingStyle.fill
          ..isAntiAlias = true
          ..blendMode = BlendMode.clear,
      );
    }
    canvas.restore();
  }

  @override
  void paint(Canvas canvas, Size size) {
    for (final t in traces) {
      if (t.points.isEmpty) continue;
      if (t.scale != null) {
        _paintVarying(canvas, t);
        continue;
      }
      final path = pathOf(t);
      final w = t.width;
      final stroke = Paint()
        ..style = PaintingStyle.stroke
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round
        ..strokeWidth = w
        ..isAntiAlias = true
        ..color = t.color ?? kTraceColor;
      if (!t.erase) {
        // 一次 draw：自己和自己重叠的地方不会更深
        canvas.drawPath(path, stroke);
        // 修饰工具的笔迹另描一圈边（同一个颜色、不透明）：填充很淡，盖在亮的内容上看不清这一笔的范围；
        // 边只在外缘，下面要修的内容照样看得见
        final c = t.color;
        if (c != null) _edge(canvas, path, w, c.withValues(alpha: kRetouchTraceEdgeAlpha));
        continue;
      }
      // 擦除：只描出这一笔的轮廓（空心），和画的区分开。轮廓线宽在屏幕上约 2 个像素以内，取直径的 1/6 封顶
      final edge = (w / 6).clamp(0.5, 2.0);
      canvas.saveLayer(null, Paint());
      canvas.drawPath(path, stroke..color = const Color.fromARGB(200, 230, 40, 40));
      if (w > 2 * edge) {
        canvas.drawPath(
          path,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeCap = StrokeCap.round
            ..strokeJoin = StrokeJoin.round
            ..strokeWidth = w - 2 * edge
            ..blendMode = BlendMode.clear,
        );
      }
      canvas.restore();
    }
  }

  /// [path]（宽 [w] 的折线）的外缘描一圈 [color]：宽 [w] 的画上去、中间宽 w − 2·边 的清掉
  static void _edge(Canvas canvas, ui.Path path, double w, Color color) {
    final edge = (w / 6).clamp(0.5, kRetouchTraceEdge);
    if (w <= 2 * edge) return;
    canvas.saveLayer(null, Paint());
    canvas.drawPath(
      path,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round
        ..strokeWidth = w
        ..color = color,
    );
    canvas.drawPath(
      path,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round
        ..strokeWidth = w - 2 * edge
        ..blendMode = BlendMode.clear,
    );
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant LiveTracePainter old) => !identical(old.traces, traces);
}
