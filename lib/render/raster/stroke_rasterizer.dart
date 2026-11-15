import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';

import '../../core/document/stroke.dart';
import '../../core/geometry/raster_frame.dart';
import '../graph/intermediate_format.dart';
import '../graph/shader_registry.dart';
import '../graph/v2/named_uniforms.dart';

/// 一块最多的点数（`dab_coverage.frag` 的 `uPts[32]`）
const kStrokeChunkPoints = 32;

/// shader 里按组剔除的每组线段数（`dab_coverage.frag` 的 GROUP_SEGS；8 组覆盖一块的 31 段）
const _kGroupSegments = 4;

/// flow = 1 时传给 shader 的 ln(1 − flow)（exp(−30·F) 在 F ≥ 0.5 时已经低于 8-bit 精度）
const _kLogFlowOne = -30.0;

/// 抗锯齿宽度（LOD 像素）：软边窄于它时按它展开，0.5 等值线不动
const kStrokeAaPx = 1.0;

/// 一笔在某个画布（覆盖率 frame）上的折线：每点画布坐标、半径（画布像素，含压力）、ln(1 − flow)
///
/// 确定性：同一笔、同一个 frame，结果逐位相同（交互预览可以直接晋升为缓存，§3.1.7）。
/// 输入点直接作为折线顶点，不按间距重采样；只合并相距不到 [minStep] 画布像素的相邻点
/// （粗 LOD 下限制工作量，误差在亚像素以内），端点总是保留
@immutable
final class StrokePolyline {
  final Float64List x, y, r, logFlow;

  const StrokePolyline._(this.x, this.y, this.r, this.logFlow);

  int get length => x.length;

  /// 最大半径（画布像素）
  double get maxRadius => r.fold(0.0, math.max);

  factory StrokePolyline.of(Stroke s, RasterFrame frame, {double minStep = 0.25}) {
    final pts = s.points;
    final n = pts.length;
    // 半径换算：C 像素 → 画布像素（两个轴的比例取几何平均，frame 一般是各向同性的）
    final sx = frame.width / frame.extent.width;
    final sy = frame.height / frame.extent.height;
    final scale = math.sqrt(sx * sy);
    double d2(int a, int b) {
      final dx = (pts.x(a) - pts.x(b)) * sx, dy = (pts.y(a) - pts.y(b)) * sy;
      return dx * dx + dy * dy;
    }

    final min2 = minStep * minStep;
    final keep = <int>[0];
    for (var i = 1; i < n; i++) {
      if (i == n - 1) {
        // 终点总是保留；它离上一个保留点太近时去掉那个点（起点除外）
        if (keep.length > 1 && d2(keep.last, i) < min2) keep.removeLast();
        keep.add(i);
      } else if (d2(keep.last, i) >= min2) {
        keep.add(i);
      }
    }
    final m = keep.length;
    final x = Float64List(m), y = Float64List(m), r = Float64List(m), lf = Float64List(m);
    for (var k = 0; k < m; k++) {
      final i = keep[k];
      x[k] = frame.toPixelX(pts.x(i));
      y[k] = frame.toPixelY(pts.y(i));
      final p = pts.pressureAt(i);
      r[k] = s.radius * _pressureScale(s.pressure, p, size: true) * scale;
      final flow = (s.flow * _pressureScale(s.pressure, p, size: false)).clamp(0.0, 1.0);
      lf[k] = flow >= 1.0 ? _kLogFlowOne : math.max(math.log(1 - flow), _kLogFlowOne);
    }
    return StrokePolyline._(x, y, r, lf);
  }

  /// 压力映射（D10）：`mix(minSize, 1, curve(p))`（大小）或 `curve(p)`（流量）。
  /// 不认识的曲线名按 linear 处理（读到的名字原样保留在数据里）
  static double _pressureScale(PressureMapping m, double p, {required bool size}) {
    final c = p.clamp(0.0, 1.0);
    if (size) return m.size ? m.minSize + (1 - m.minSize) * c : 1.0;
    return m.flow ? c : 1.0;
  }

  /// 按 [kStrokeChunkPoints] 分块：相邻两块共用一个端点（每段只属于一块）
  List<({int start, int end})> chunks() {
    final n = length;
    if (n <= kStrokeChunkPoints) return [(start: 0, end: n)];
    final out = <({int start, int end})>[];
    var s = 0;
    while (s < n - 1) {
      final e = math.min(s + kStrokeChunkPoints, n);
      out.add((start: s, end: e));
      s = e - 1;
    }
    return out;
  }

  /// [start, end) 这些点的外包（含半径和抗锯齿边）
  ui.Rect boundsOf(int start, int end, double pad) {
    var minX = double.infinity, minY = double.infinity;
    var maxX = double.negativeInfinity, maxY = double.negativeInfinity;
    for (var i = start; i < end; i++) {
      final e = r[i] + pad;
      minX = math.min(minX, x[i] - e);
      minY = math.min(minY, y[i] - e);
      maxX = math.max(maxX, x[i] + e);
      maxY = math.max(maxY, y[i] + e);
    }
    return ui.Rect.fromLTRB(minX, minY, maxX, maxY);
  }
}

/// 统一光栅化器（§3.1.7）：局部调整的画笔组件、修饰笔画的覆盖率都走这里。没有 CPU 路径。
///
/// 一笔之内：`c = min(fMax, 1 − (1 − flow)^F)`（见 `dab_coverage.frag`）；flow = 1 时横截面就是
/// 笔尖曲线。笔画之间：paint = srcOver，erase = dstOut；opacity 是这一笔的上限（PS 的不透明度）。
/// 覆盖率存成预乘白色，读 alpha
///
/// 所有图层和 draw 的矩形都向外取整到整像素（[_pixelAligned]）。Impeller（2304FPN6DC，Vulkan）上
/// 带 lighten / screen 这类高级混合的 runtime effect，矩形左上角是小数时整块着色错位：块之间的 max /
/// screen 合成在硬边笔尖处差到 61 / 255；同样的矩形取整后、或改用 srcOver 时都与 Dart 参考一致
/// （≤ 1.5 / 255）。矩形只是带余量的外包，向外取整不改变结果（多出的像素覆盖率为 0）
final class StrokeRasterizer {
  final ShaderRegistry shaders;

  StrokeRasterizer(this.shaders);

  /// 向外取整到整像素
  static ui.Rect _pixelAligned(ui.Rect r) => ui.Rect.fromLTRB(
    r.left.floorToDouble(),
    r.top.floorToDouble(),
    r.right.ceilToDouble(),
    r.bottom.ceilToDouble(),
  );

  /// 在 [canvas] 上按顺序画 [strokes]。画布像素 = [frame] 的像素；画布原有内容被当作已有的覆盖率
  void paintCoverage(ui.Canvas canvas, RasterFrame frame, Iterable<Stroke> strokes) {
    final canvasRect = ui.Rect.fromLTWH(0, 0, frame.width.toDouble(), frame.height.toDouble());
    NamedUniforms? u;
    for (final s in strokes) {
      if (s.points.isEmpty || s.opacity <= 0 || s.flow <= 0) continue;
      final line = StrokePolyline.of(s, frame);
      final rect = _pixelAligned(line.boundsOf(0, line.length, kStrokeAaPx))
          .intersect(canvasRect);
      if (rect.isEmpty || rect.width <= 0 || rect.height <= 0) continue;
      u ??= NamedUniforms.of(shaders, ShaderId.dabCoverage);
      _paintStroke(canvas, u, s, line, rect);
    }
    u?.dispose();
  }

  /// [strokes] 在 [frame] 上的覆盖率图（调用方持有）。
  ///
  /// [base]：同一个 [frame] 上前面那些笔画的覆盖率图，接着往上画。笔画按顺序合成进画布，画布与中间图
  /// 都是 8 位，所以结果与把前面的笔画和 [strokes] 一起从头画相同（跨次渲染的覆盖率缓存靠这一点）
  Future<ui.Image> rasterize(RasterFrame frame, Iterable<Stroke> strokes, {ui.Image? base}) async {
    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder);
    if (base != null) {
      assert(base.width == frame.width && base.height == frame.height);
      canvas.drawImage(base, ui.Offset.zero, ui.Paint()..blendMode = ui.BlendMode.src);
    }
    paintCoverage(canvas, frame, strokes);
    final pic = recorder.endRecording();
    try {
      return await rasterizePass(pic, frame.width, frame.height, heavy: true);
    } finally {
      pic.dispose();
    }
  }

  void _paintStroke(
    ui.Canvas canvas,
    NamedUniforms u,
    Stroke s,
    StrokePolyline line,
    ui.Rect rect,
  ) {
    final op = s.opacity.clamp(0.0, 1.0);
    // 外层：不透明灰度（v, v, v, 1）→ alpha = opacity·v，再按 paint / erase 合成进覆盖率
    canvas.saveLayer(
      rect,
      ui.Paint()
        ..blendMode = s.mode == StrokeMode.erase ? ui.BlendMode.dstOut : ui.BlendMode.srcOver
        ..colorFilter = ui.ColorFilter.matrix(<double>[
          op, 0, 0, 0, 0, //
          op, 0, 0, 0, 0,
          op, 0, 0, 0, 0,
          op, 0, 0, 0, 0,
        ]),
    );
    final black = ui.Paint()..color = const ui.Color(0xFF000000);
    canvas.drawRect(rect, black);
    final chunks = line.chunks();
    _drawChunks(canvas, u, s, line, chunks, rect, accum: false);
    final needsAccum = [for (var i = 0; i < line.length; i++) line.logFlow[i]]
        .any((v) => v > _kLogFlowOne);
    if (needsAccum) {
      // 内层：1 − (1 − flow)^F，各块 screen 合成；restore 时与 fMax 取 min（darken）
      canvas.saveLayer(rect, ui.Paint()..blendMode = ui.BlendMode.darken);
      canvas.drawRect(rect, black);
      _drawChunks(canvas, u, s, line, chunks, rect, accum: true);
      canvas.restore();
    }
    canvas.restore();
  }

  void _drawChunks(
    ui.Canvas canvas,
    NamedUniforms u,
    Stroke s,
    StrokePolyline line,
    List<({int start, int end})> chunks,
    ui.Rect clip,
    {required bool accum}
  ) {
    final paint = ui.Paint()
      ..shader = u.shader
      ..blendMode = accum ? ui.BlendMode.screen : ui.BlendMode.lighten;
    final last = line.length - 1;
    for (final c in chunks) {
      final rect = _pixelAligned(line.boundsOf(c.start, c.end, kStrokeAaPx)).intersect(clip);
      if (rect.isEmpty || rect.width <= 0 || rect.height <= 0) continue;
      final values = <double>[];
      var sameRadius = true;
      for (var i = c.start; i < c.end; i++) {
        values
          ..add(line.x[i])
          ..add(line.y[i])
          ..add(line.r[i])
          ..add(line.logFlow[i]);
        if (line.r[i] != line.r[c.start]) sameRadius = false;
      }
      // 每 4 段一组的外包（与块的外包同样外扩 R + 抗锯齿宽度）：像素在外包之外时 shader 跳过整组
      final groups = <double>[];
      for (var g = c.start; g < c.end - 1; g += _kGroupSegments) {
        final b = line.boundsOf(g, math.min(g + _kGroupSegments + 1, c.end), kStrokeAaPx);
        groups.addAll([b.left, b.top, b.right, b.bottom]);
      }
      u.vec4Array('uPts', values);
      u.vec4Array('uGroups', groups);
      u.vec4('uTip', s.hardness.clamp(0.0, 1.0), kStrokeAaPx, accum ? 1 : 0, 0);
      u.vec4(
        'uInfo',
        (c.end - c.start).toDouble(),
        c.start == 0 ? 1 : 0,
        c.end - 1 == last ? 1 : 0,
        sameRadius ? 1 : 0,
      );
      u.debugExpectAll(shaderUniformNames[ShaderId.dabCoverage]!);
      canvas.drawRect(rect, paint);
    }
  }
}
