import 'dart:ui' as ui;

import 'package:flutter/rendering.dart' show Matrix4;

import '../../core/geometry/view_transform.dart';
import '../tiles/tile_id.dart';

/// 超清层的几何（纯函数，可单测）：视口里看得见输出层 [layer] 的哪些 tile、每个 tile 画在哪里。
///
/// 坐标系：`fullOutSize` 是 L0 的输出尺寸；`displaySize` 是输出图按 BoxFit.contain 缩放后的显示尺寸
/// （tile 层的本地坐标）；`viewerMatrix` 是 InteractiveViewer 的 child → viewport 变换
/// （`viewportTransformProvider`）。换算都由 [ViewTransform] 完成

/// 视口里可见的 tile，按离可见区域中心由近到远（先渲染画面中间的）。没有可见区域时为空。
/// [viewportSize] 不知道时按 [displaySize]（整张图都在视口里）
List<TileId> visibleTiles({
  required TileLayer layer,
  required ui.Size fullOutSize,
  required ui.Size displaySize,
  ui.Size? viewportSize,
  Matrix4? viewerMatrix,
}) {
  final visible = ViewTransform(
    outputSize: fullOutSize,
    displaySize: displaySize,
    viewerMatrix: viewerMatrix,
    viewportSize: viewportSize,
  ).visibleOutputRect();
  if (visible == null) return const [];
  // L0 输出像素 → 这一层的像素（1 个 LOD 像素 = 2^lod 个 L0 像素）
  final s = (1 << layer.lod).toDouble();
  final rect = TileRect.enclosing(
    ui.Rect.fromLTRB(visible.left / s, visible.top / s, visible.right / s, visible.bottom / s),
  );
  final center = ui.Offset((rect.left + rect.right) / 2, (rect.top + rect.bottom) / 2);
  double distance(TileId t) {
    final r = layer.rectOf(t);
    return (ui.Offset((r.left + r.right) / 2, (r.top + r.bottom) / 2) - center).distanceSquared;
  }

  return layer.tilesCovering(rect)..sort((a, b) => distance(a).compareTo(distance(b)));
}

/// tile [id]（属于 [layer]）在显示坐标里的位置：层的像素 i 覆盖 L0 的 `[i·2^lod, (i+1)·2^lod)`。
/// 最右 / 最下的 tile 可以略微伸出图像（层的尺寸向上取整），调用方按 [displaySize] 裁掉
ui.Rect tileDisplayRect({
  required TileLayer layer,
  required TileId id,
  required ui.Size fullOutSize,
  required ui.Size displaySize,
}) {
  final r = layer.rectOf(id);
  final sx = (1 << layer.lod) * displaySize.width / fullOutSize.width;
  final sy = (1 << layer.lod) * displaySize.height / fullOutSize.height;
  return ui.Rect.fromLTRB(r.left * sx, r.top * sy, r.right * sx, r.bottom * sy);
}
