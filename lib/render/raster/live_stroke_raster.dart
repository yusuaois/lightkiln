import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';

import '../../core/document/node_id.dart';
import '../../core/document/stroke.dart';
import '../../core/geometry/raster_frame.dart';
import '../graph/shader_registry.dart';
import 'stroke_rasterizer.dart';

/// 涂抹中的这一笔在 overlay（显示坐标）里的覆盖率，给笔迹示意用（5c 手测 B6 / C1）。
///
/// 走统一光栅化器（[StrokeRasterizer]）：输入点按折线连接，笔尖衰减曲线与松手后的最终结果相同，所以
/// 快速涂抹时也是连续的（以前每个点画一个圆，点稀时是一串离散的圆球），柔边也与最终一致（以前是
/// 实心的带子）。几何是相似变换时位置、宽度与最终结果一致；透视、镜头下是近似（显示坐标里的等宽笔画）。
///
/// 点变了就重画整笔：同一时间只有一次在画，画完再看有没有更新的点，所以示意最多落后一次光栅化。
/// 画好之前（第一次）调用方用硬边折线代替（[fallbackPath]）。阶段 7 的实时增量光栅化取代这里（7b、7c）。
///
/// 点由调用方的 `StrokeInputSampler` 给（阶段 7a）：[update] 拿到的是它的视图，这里不拷贝
class LiveStrokeRaster {
  /// 新的覆盖率图画好了（调用方重绘）
  final VoidCallback onChanged;

  LiveStrokeRaster({required this.onChanged});

  /// 最近画好的覆盖率图（预乘白色，读 alpha），覆盖显示坐标里的 [rect]
  ui.Image? get image => _image;
  ui.Rect? get rect => _rect;

  ui.Image? _image;
  ui.Rect? _rect;
  StrokeRasterizer? _raster;
  _Request? _next;
  bool _busy = false;
  bool _disposed = false;

  /// 每次 [clear] 加一：清掉之前发出的光栅化结果到达时丢弃
  int _gen = 0;

  /// 显示坐标里最长边的像素上限（放大很多时限制工作量）
  static const maxEdgePx = 2048;

  /// 用 [points]（显示坐标）重画这一笔。[radius] 是显示坐标里的半径；[pixelsPerUnit] 是一个显示
  /// 单位对应几个屏幕像素（缩放 × 设备像素比），覆盖率图按它取分辨率。
  ///
  /// [points] 不拷贝：交进来之后它的内容不能再变（`StrokeInputSampler` 的视图满足这一条）。[pointBounds] 是这些点
  /// 的外包（不含半径；采样器逐点维护着），不给时这里遍历一遍
  void update(
    ShaderRegistry shaders,
    StrokePoints points, {
    ui.Rect? pointBounds,
    required double radius,
    required double hardness,
    double opacity = 1.0,
    required double pixelsPerUnit,
  }) {
    if (_disposed || points.isEmpty || radius <= 0) return;
    if (_raster?.shaders != shaders) _raster = StrokeRasterizer(shaders);
    _next = _Request(points, pointBounds ?? points.pointBounds!, radius, hardness, opacity, pixelsPerUnit, _gen);
    if (!_busy) _drain();
  }

  /// 这一笔结束、示意不再需要
  void clear() {
    _gen++;
    _next = null;
    _image?.dispose();
    _image = null;
    _rect = null;
  }

  void dispose() {
    _disposed = true;
    clear();
  }

  Future<void> _drain() async {
    _busy = true;
    try {
      while (!_disposed && _next != null) {
        final req = _next!;
        _next = null;
        final (img, rect) = await _rasterize(req);
        if (_disposed || req.gen != _gen) {
          img?.dispose();
          continue;
        }
        if (img == null) continue;
        _image?.dispose();
        _image = img;
        _rect = rect;
        onChanged();
      }
    } catch (e) {
      debugPrint('[LiveStrokeRaster] $e');
    } finally {
      _busy = false;
    }
  }

  Future<(ui.Image?, ui.Rect)> _rasterize(_Request r) async {
    final rect = boundsOf(r.pointBounds, r.radius);
    var ppu = math.max(r.pixelsPerUnit, 1e-3);
    final longest = math.max(rect.width, rect.height) * ppu;
    if (longest > maxEdgePx) ppu *= maxEdgePx / longest;
    final w = math.max(1, (rect.width * ppu).ceil());
    final h = math.max(1, (rect.height * ppu).ceil());
    final frame = RasterFrame(ui.Rect.fromLTWH(rect.left, rect.top, w / ppu, h / ppu), w, h);
    final stroke = Stroke(
      id: const NodeId('s_live'),
      radius: r.radius,
      hardness: r.hardness,
      opacity: r.opacity,
      points: r.points,
    );
    final img = await _raster!.rasterize(frame, [stroke]);
    return (img, frame.extent);
  }

  /// 一笔（显示坐标）的外包：点的外包 [pointBounds] 加上半径和 2 个单位的余量
  static ui.Rect boundsOf(ui.Rect pointBounds, double radius) {
    final pad = radius + 2;
    return ui.Rect.fromLTRB(pointBounds.left - pad, pointBounds.top - pad, pointBounds.right + pad, pointBounds.bottom + pad);
  }

  /// 光栅化结果到达之前的代替：按折线连接的硬边笔画（与最终结果一样连续）
  static ui.Path fallbackPath(List<ui.Offset> points) {
    final path = ui.Path()..moveTo(points.first.dx, points.first.dy);
    if (points.length == 1) {
      // 单点：零长度的线段配圆头就是一个圆
      path.lineTo(points.first.dx, points.first.dy);
    } else {
      for (final q in points.skip(1)) {
        path.lineTo(q.dx, q.dy);
      }
    }
    return path;
  }

  /// [fallbackPath] 用的画笔：白色、圆头、宽度 = 直径
  static ui.Paint fallbackPaint(double radius) => ui.Paint()
    ..style = ui.PaintingStyle.stroke
    ..strokeCap = ui.StrokeCap.round
    ..strokeJoin = ui.StrokeJoin.round
    ..strokeWidth = 2 * radius
    ..color = const ui.Color(0xFFFFFFFF);
}

final class _Request {
  final StrokePoints points;
  final ui.Rect pointBounds;
  final double radius, hardness, opacity, pixelsPerUnit;
  final int gen;
  const _Request(this.points, this.pointBounds, this.radius, this.hardness, this.opacity, this.pixelsPerUnit, this.gen);
}
