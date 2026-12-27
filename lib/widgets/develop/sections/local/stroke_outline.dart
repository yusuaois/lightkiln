import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/document/document.dart';
import '../../../../core/geometry/geometry_chain.dart';
import '../../../../core/geometry/vec.dart';
import '../../../../core/geometry/view_transform.dart';
import '../../../../state/providers.dart';
import '../../../preview/live_trace_layer.dart';

/// 选中的笔画外面那一圈的宽度（屏幕上的逻辑像素）：贴着笔的是白的，再往外是黑的
const double kStrokeOutlineWhite = 1.2, kStrokeOutlineBlack = 1.3;

/// 画出来的形状离真的形状最多差多少（屏幕上的逻辑像素）
const double kStrokeOutlineError = 0.25;

/// 选中的那一笔的轮廓（[strokeSelectionProvider]），画在画笔 overlay 的光标下面。
///
/// 看的是 [renderDocumentProvider]，不等节流：拖大小时轮廓马上跟着变，画面随后到；按住对比时那里是原图，没有这一笔。
/// 自己一层，光标移动时不重画
class SelectedStrokeOutline extends ConsumerWidget {
  final Size displaySize;
  const SelectedStrokeOutline({super.key, required this.displaySize});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final sel = ref.watch(strokeSelectionProvider.select((s) => s.stroke));
    if (sel == null) return const SizedBox.shrink();
    final (stroke, chain) = ref.watch(
      renderDocumentProvider.select((doc) {
        final c = doc?.localById(sel.local)?.componentById(sel.component);
        return (c is BrushComponent ? c.strokeById(sel.id) : null, doc?.chain);
      }),
    );
    if (stroke == null || chain == null) return const SizedBox.shrink();
    return IgnorePointer(
      child: RepaintBoundary(
        child: CustomPaint(
          size: displaySize,
          painter: StrokeOutlinePainter(stroke: stroke, chain: chain, markScale: 1 / ref.watch(zoomScaleProvider)),
        ),
      ),
    );
  }
}

/// 沿一笔的外沿描一圈，线在笔的外侧，笔里面是空的。画布就是显示的那张照片，外面的截掉
class StrokeOutlinePainter extends CustomPainter {
  final Stroke stroke;
  final GeometryChain chain;

  /// 屏幕上 1 个逻辑像素在画布坐标里有多长（1 / 缩放）
  final double markScale;

  const StrokeOutlinePainter({required this.stroke, required this.chain, this.markScale = 1});

  @override
  void paint(Canvas canvas, Size size) {
    if (stroke.points.isEmpty) return;
    final shape = _StrokeShape.of(stroke, chain, size, kStrokeOutlineError * markScale);
    final white = kStrokeOutlineWhite * markScale, both = white + kStrokeOutlineBlack * markScale;
    final area = shape.bounds.inflate(both).intersect(Offset.zero & size);
    if (area.isEmpty) return;
    canvas
      ..save()
      ..clipRect(area)
      ..saveLayer(area, Paint());
    shape
      ..paint(canvas, both, Paint()..color = Colors.black54)
      ..paint(canvas, white, Paint()..color = Colors.white)
      ..paint(canvas, 0, Paint()..blendMode = BlendMode.clear);
    canvas
      ..restore()
      ..restore();
  }

  @override
  bool shouldRepaint(StrokeOutlinePainter old) =>
      !identical(old.stroke, stroke) || old.chain != chain || old.markScale != markScale;
}

/// 一笔在画布上的形状：粗细处处一样时是一条粗线（[width] 不是 null），不然是填满的一块（每个点一个圆，每一段一个
/// 四边形）
class _StrokeShape {
  final Path path;
  final double? width;
  final Rect bounds;
  const _StrokeShape._(this.path, this.width, this.bounds);

  /// 画出来：[extra] 是 0 时是这一笔自己，不然要盖住从外沿往外 [extra] 宽的一圈（里面画成什么不管）
  void paint(Canvas canvas, double extra, Paint paint) {
    final w = width;
    if (w != null || extra > 0) {
      paint
        ..style = PaintingStyle.stroke
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round
        ..strokeWidth = (w ?? 0) + 2 * extra;
    }
    canvas.drawPath(path, paint);
  }

  /// [error]：最多差多少（画布坐标）
  factory _StrokeShape.of(Stroke s, GeometryChain chain, Size size, double error) {
    final view = ViewTransform(outputSize: chain.sizeOf(GeoSpace.output), displaySize: size);
    final scale = view.outputLengthToDisplay(_maxScale(chain, s.points.pointBounds!));
    final radii = Float64List(s.points.length), sizes = LiveTrace.scaleOf(s);
    for (var i = 0; i < radii.length; i++) {
      radii[i] = s.radius * (sizes == null ? 1 : sizes[i]);
    }
    final kept = _thinned(s.points, radii, error / scale);
    Offset? at(double x, double y) {
      final o = chain.toOutput(Vec2(x, y));
      return o == null || !o.isFinite ? null : view.outputToDisplay(o);
    }

    if (!chain.lens.isIdentity || !chain.perspective.isIdentity) {
      final path = _Warped(at, scale, error).region(s.points, radii, kept);
      return _StrokeShape._(path, null, path.getBounds());
    }
    // 几何是相似变换：圆还是圆，粗细只差一个倍数
    final trace = LiveTrace(
      [for (final i in kept) at(s.points.x(i), s.points.y(i))!],
      2 * s.radius * scale,
      scale: sizes == null ? null : [for (final i in kept) sizes[i]],
    );
    if (sizes != null) {
      final path = LiveTracePainter.outlineOf(trace);
      return _StrokeShape._(path, null, path.getBounds());
    }
    final path = LiveTracePainter.pathOf(trace);
    return _StrokeShape._(path, trace.width, path.getBounds().inflate(trace.width / 2));
  }

  /// [r]（C）里局部尺度最大有多大：看四角和中间
  static double _maxScale(GeometryChain chain, Rect r) {
    var best = 0.0;
    for (final p in [r.center, r.topLeft, r.topRight, r.bottomLeft, r.bottomRight]) {
      final s = chain.similarityAt(Vec2(p.dx, p.dy))?.scale ?? 0;
      if (s.isFinite) best = math.max(best, s);
    }
    return best > 0 ? best : 1;
  }

  /// 抽稀（Douglas–Peucker）：留下哪几个点。去掉的点，位置和半径离留下的连线都不超过 [error]（C 像素）
  static List<int> _thinned(StrokePoints pts, Float64List radii, double error) {
    final n = pts.length, kept = <int>[0];
    void split(int a, int b) {
      final ax = pts.x(a), ay = pts.y(a), dx = pts.x(b) - ax, dy = pts.y(b) - ay;
      final len2 = dx * dx + dy * dy;
      var worst = error, at = -1;
      for (var i = a + 1; i < b; i++) {
        final px = pts.x(i) - ax, py = pts.y(i) - ay;
        final t = len2 == 0 ? 0.0 : ((px * dx + py * dy) / len2).clamp(0.0, 1.0);
        final ex = px - dx * t, ey = py - dy * t;
        final off = math.max(math.sqrt(ex * ex + ey * ey), (radii[i] - radii[a] - (radii[b] - radii[a]) * t).abs());
        if (off > worst) (worst, at) = (off, i);
      }
      if (at < 0) return;
      split(a, at);
      kept.add(at);
      split(at, b);
    }

    if (n > 1) {
      split(0, n - 1);
      kept.add(n - 1);
    }
    return kept;
  }
}

/// 有透视、镜头校正时的一笔：笔尖不是圆，圆周和各段的边上的点逐个从 C 换到画布
class _Warped {
  final Offset? Function(double x, double y) at;

  /// 1 个 C 像素在画布上最长有多长；最多差多少（画布坐标）
  final double scale, error;
  _Warped(this.at, this.scale, this.error);

  final path = Path()..fillType = PathFillType.nonZero;

  Path region(StrokePoints pts, Float64List radii, List<int> kept) {
    double? before;
    for (var k = 0; k < kept.length; k++) {
      final i = kept[k], x = pts.x(i), y = pts.y(i), r = radii[i];
      final after = k + 1 < kept.length ? _segment(pts, radii, i, kept[k + 1]) : null;
      // 两头，还有粗细在变的地方：圆从四边形里露出来，整个画上
      final even = (k == 0 || radii[kept[k - 1]] == r) && (after == null || radii[kept[k + 1]] == r);
      if (before == null || after == null || !even) {
        _sector(x, y, r, 0, 2 * math.pi);
      } else {
        // 拐弯处：外侧补一个扇形
        final turn = (after - before + 3 * math.pi) % (2 * math.pi) - math.pi;
        turn > 0 ? _sector(x, y, r, before, turn) : _sector(x, y, r, after + math.pi, -turn);
      }
      before = after;
    }
    return path;
  }

  /// 两点之间的四边形，两头各多出屏幕上 1 个像素，和旁边的叠上，不留缝。回它左边那条边的法向的角度，两点重合时为 null
  double? _segment(StrokePoints pts, Float64List radii, int a, int b) {
    final dx = pts.x(b) - pts.x(a), dy = pts.y(b) - pts.y(a), len = math.sqrt(dx * dx + dy * dy);
    if (len == 0) return null;
    final ux = dx / len, uy = dy / len, ra = radii[a], rb = radii[b], lap = error / kStrokeOutlineError / scale;
    final ax = pts.x(a) - ux * lap, ay = pts.y(a) - uy * lap, bx = pts.x(b) + ux * lap, by = pts.y(b) + uy * lap;
    _polygon([
      ..._edge(ax + uy * ra, ay - ux * ra, bx + uy * rb, by - ux * rb),
      ..._edge(bx - uy * rb, by + ux * rb, ax - uy * ra, ay + ux * ra),
    ]);
    return math.atan2(-ux, uy);
  }

  /// 圆心在 (x, y) 的扇形，从 [from] 往前转 [sweep]（2π 是整个圆）；绕向和四边形一样
  void _sector(double x, double y, double r, double from, double sweep) {
    // 弦高 r(1 − cos(π / n)) 不超过 [error]
    final full = r * scale <= error ? 12 : (math.pi / math.acos(1 - error / (r * scale))).ceil().clamp(12, 96);
    final n = math.max(1, (sweep / (2 * math.pi) * full).ceil());
    _polygon([
      at(x, y),
      for (var i = 0; i <= n; i++) at(x + r * math.cos(from + sweep * i / n), y + r * math.sin(from + sweep * i / n)),
    ]);
  }

  /// C 里的一段直线在画布上可能是弯的（镜头校正）：按中点离弦多远分成几段
  List<Offset?> _edge(double ax, double ay, double bx, double by) {
    final a = at(ax, ay), b = at(bx, by), m = at((ax + bx) / 2, (ay + by) / 2);
    if (a == null || b == null || m == null) return [a, m, b];
    final n = math.sqrt((m - (a + b) / 2).distance / error).ceil().clamp(1, 32);
    return [a, for (var i = 1; i < n; i++) at(ax + (bx - ax) * i / n, ay + (by - ay) * i / n), b];
  }

  /// 没有像的点跳过
  void _polygon(List<Offset?> points) {
    final seen = points.nonNulls.toList();
    if (seen.length > 2) path.addPolygon(seen, true);
  }
}
