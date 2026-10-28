import 'dart:math' as math;
import 'dart:ui' show Offset, Rect, Size;

import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart' show Matrix4, MatrixUtils;

import 'vec.dart';

/// 输出空间 ↔ 显示 ↔ 屏幕。overlay 的手势、光标、手柄都只从这里取变换
///
/// - 输出：[outputSize] 像素的输出图（L0，或任何按同一比例显示的空间，例如裁剪编辑模式下
///   的 oriented 空间）
/// - 显示（display）：输出图按 `BoxFit.contain` 缩放后的 [displaySize] 逻辑像素，
///   即 `InteractiveViewer` 子树里 overlay 的本地坐标
/// - 屏幕（screen）：`InteractiveViewer` 视口的逻辑像素。子树是占满视口的 `Center`，
///   [viewerMatrix] 是 child → viewport 的变换
@immutable
final class ViewTransform {
  final Size outputSize;
  final Size displaySize;
  final Matrix4? viewerMatrix;
  final Size? viewportSize;

  const ViewTransform({
    required this.outputSize,
    required this.displaySize,
    this.viewerMatrix,
    this.viewportSize,
  });

  double get _sx => displaySize.width / outputSize.width;
  double get _sy => displaySize.height / outputSize.height;

  // ── 输出 ↔ 显示 ──

  Offset outputToDisplay(Vec2 o) => Offset(o.x * _sx, o.y * _sy);

  Vec2 displayToOutput(Offset d) => Vec2(d.dx / _sx, d.dy / _sy);

  /// 输出空间的归一化坐标（相对输出宽、高）→ 显示坐标
  Offset outputNormToDisplay(Offset n) =>
      Offset(n.dx * displaySize.width, n.dy * displaySize.height);

  /// 显示坐标 → 输出空间的归一化坐标
  Offset displayToOutputNorm(Offset d) =>
      Offset(d.dx / displaySize.width, d.dy / displaySize.height);

  /// 输出像素长度 → 显示长度（按 x 轴比例；`BoxFit.contain` 下两轴相同）
  double outputLengthToDisplay(double l) => l * _sx;

  /// 输出 → 显示的 Canvas 矩阵
  Matrix4 outputToDisplayMatrix() =>
      Matrix4.diagonal3Values(_sx, _sy, 1);

  // ── 显示 ↔ 屏幕（视口）──

  Offset get _centerOffset {
    final vp = viewportSize ?? displaySize;
    return Offset(
      (vp.width - displaySize.width) / 2,
      (vp.height - displaySize.height) / 2,
    );
  }

  Offset displayToScreen(Offset d) {
    final child = d + _centerOffset;
    final m = viewerMatrix;
    return m == null ? child : MatrixUtils.transformPoint(m, child);
  }

  /// 视口奇异（缩放为 0）时返回 null
  Offset? screenToDisplay(Offset s) {
    final m = viewerMatrix;
    Offset child = s;
    if (m != null) {
      final inv = Matrix4.tryInvert(m);
      if (inv == null) return null;
      child = MatrixUtils.transformPoint(inv, s);
    }
    return child - _centerOffset;
  }

  Offset outputToScreen(Vec2 o) => displayToScreen(outputToDisplay(o));

  Vec2? screenToOutput(Offset screenLogical) {
    final d = screenToDisplay(screenLogical);
    return d == null ? null : displayToOutput(d);
  }

  /// 只用于绘制已经在输出空间里的东西
  Matrix4 outputToScreenMatrix() {
    final c = _centerOffset;
    final m = (viewerMatrix ?? Matrix4.identity()).clone()
      ..translateByDouble(c.dx, c.dy, 0, 1)
      ..multiply(outputToDisplayMatrix());
    return m;
  }

  /// 视口里可见的那部分输出（输出像素）及其显示位置。没有可见区域时返回 null
  ///
  /// 显示矩形按 [displaySize] 裁到图像范围内；宽或高不足 1 个显示像素视为不可见
  ({Rect output, Rect display})? visibleRegion() {
    final vp = viewportSize ?? displaySize;
    final m = viewerMatrix;
    final inv = m == null ? Matrix4.identity() : Matrix4.tryInvert(m);
    if (inv == null) return null;
    final corners = [
      Offset.zero,
      Offset(vp.width, 0),
      Offset(0, vp.height),
      Offset(vp.width, vp.height),
    ].map((c) => MatrixUtils.transformPoint(inv, c) - _centerOffset).toList();
    final left = corners.map((c) => c.dx).reduce(math.min).clamp(0.0, displaySize.width);
    final top = corners.map((c) => c.dy).reduce(math.min).clamp(0.0, displaySize.height);
    final right = corners.map((c) => c.dx).reduce(math.max).clamp(0.0, displaySize.width);
    final bottom = corners.map((c) => c.dy).reduce(math.max).clamp(0.0, displaySize.height);
    if (right - left < 1 || bottom - top < 1) return null;
    final tl = displayToOutput(Offset(left, top));
    final br = displayToOutput(Offset(right, bottom));
    return (
      output: Rect.fromLTRB(tl.x, tl.y, br.x, br.y),
      display: Rect.fromLTRB(left, top, right, bottom),
    );
  }

  Rect? visibleOutputRect() => visibleRegion()?.output;

  /// 当前缩放下应使用的输出 LOD：取最大的 k，使 2^k 级的分辨率仍不低于屏幕物理像素
  ///
  /// [zoom] 是视口缩放倍数，[dpr] 是设备像素比；[maxLod] 是金字塔最高层
  int displayLod({required double zoom, required double dpr, int maxLod = 30}) {
    final neededW = displaySize.width * zoom * dpr;
    final neededH = displaySize.height * zoom * dpr;
    var k = 0;
    while (k < maxLod &&
        outputSize.width / (1 << (k + 1)) >= neededW &&
        outputSize.height / (1 << (k + 1)) >= neededH) {
      k++;
    }
    return k;
  }
}
