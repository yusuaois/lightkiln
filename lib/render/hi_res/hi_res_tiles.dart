import 'dart:ui' as ui;

import 'package:flutter/rendering.dart' show Matrix4;

import '../../core/geometry/view_transform.dart';
import '../tiles/tile_id.dart';

/// Geometry of the tile layer, as pure functions: which tiles of the output [layer] are visible and
/// where each one is drawn.
///
/// `fullOutSize` is the L0 output size, and `displaySize` the size of the output fitted with
/// BoxFit.contain, which gives the local coordinates of the tile layer. `viewerMatrix` maps the
/// child of InteractiveViewer to the viewport (`viewportTransformProvider`). [ViewTransform] does
/// the conversions.

/// Returns the visible tiles, nearest to the center of the visible area first. Empty when nothing
/// is visible. An unknown [viewportSize] counts as [displaySize], with the whole image visible.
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
  // Convert L0 output pixels to pixels of this level (1 pixel = 2^lod L0 pixels).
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

/// Returns the position of tile [id] of [layer] in display coordinates. Pixel i of the layer covers
/// `[i·2^lod, (i+1)·2^lod)` in L0. Tiles at the right and bottom can extend slightly beyond the
/// image, because layer sizes round up; the caller clips them to [displaySize].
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
