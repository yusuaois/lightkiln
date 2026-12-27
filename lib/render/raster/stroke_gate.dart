import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';

import '../../core/document/stroke.dart';
import '../../core/geometry/raster_frame.dart';

/// 参照色取规范层的哪一层：长边不超过它的最细的金字塔层
const kAutoMaskRefMaxEdge = 1024;

/// 容差的下限（上限是 1）
const kAutoMaskMinTolerance = 0.01;

/// 源图 [width] × [height] 的参照色取第几层（第 m 层是 `ceil(w / 2^m) × ceil(h / 2^m)`）
int autoMaskRefLevel(int width, int height) {
  var m = 0;
  while (math.max((width + (1 << m) - 1) >> m, (height + (1 << m) - 1) >> m) > kAutoMaskRefMaxEdge) {
    m++;
  }
  return m;
}

/// 一笔每个点的参照色：点落在 [level] 的哪个纹素就取哪个（最近邻，钳到层内）。
///
/// [rgba] 是那一层的 RGBA8（sRGB 编码值），[level] 是它的 frame（extent 用笔画的坐标，即规范空间）。
/// 结果每点 3 个字节（R、G、B），按点的顺序。只看笔画的点和这一层，与渲染的 LOD、tile 无关。
/// [head]：前面几个点已经有的结果，照拷
Uint8List strokeRefColors(StrokePoints points, RasterFrame level, Uint8List rgba, {Uint8List? head}) {
  assert(rgba.length == level.width * level.height * 4);
  final n = points.length;
  final out = Uint8List(n * 3);
  if (head != null) out.setAll(0, head);
  for (var i = (head?.length ?? 0) ~/ 3; i < n; i++) {
    final tx = level.toPixelX(points.x(i)).floor().clamp(0, level.width - 1);
    final ty = level.toPixelY(points.y(i)).floor().clamp(0, level.height - 1);
    final o = (ty * level.width + tx) * 4;
    out[3 * i] = rgba[o];
    out[3 * i + 1] = rgba[o + 1];
    out[3 * i + 2] = rgba[o + 2];
  }
  return out;
}

/// 带颜色门的光栅化要的东西（自动蒙版；一次调用里的笔画共用）
@immutable
final class StrokeGate {
  /// 规范层里 [guideRect] 那一块：与覆盖率同一个像素网格，RGBA8（sRGB 编码值），不透明
  final ui.Image guide;

  /// [guide] 在覆盖率 frame 的像素网格上的位置（整数）。要盖住 [neededFor] 画的矩形
  final ui.Rect guideRect;

  /// 规范层在覆盖率 frame 的像素网格上的范围（整数）。覆盖率的层可以比它大：层外的像素取边上的纹素
  final ui.Rect layerRect;

  /// 容差（钳到 [kAutoMaskMinTolerance]..1）
  final double tolerance;

  /// 一笔的参照色（[strokeRefColors]）
  final Uint8List Function(Stroke stroke) refsOf;

  const StrokeGate({
    required this.guide,
    required this.guideRect,
    required this.layerRect,
    required this.tolerance,
    required this.refsOf,
  });

  /// 画 [canvas]（覆盖率 frame 的像素网格上的整数矩形）时要读规范层的哪一块：[canvas] 的每个像素钳到 [layerRect] 之后
  /// 落到的那些纹素
  ui.Rect neededFor(ui.Rect canvas) => ui.Rect.fromLTRB(
    canvas.left.clamp(layerRect.left, layerRect.right - 1),
    canvas.top.clamp(layerRect.top, layerRect.bottom - 1),
    canvas.right.clamp(layerRect.left + 1, layerRect.right),
    canvas.bottom.clamp(layerRect.top + 1, layerRect.bottom),
  );
}
