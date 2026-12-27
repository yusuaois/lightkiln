import 'dart:ui' as ui;

import '../graph/v2/passes.dart';
import 'tile_id.dart';

/// Assembles images of the same layer into one of the size of [region], a pixel rectangle of the
/// layer. The result is a wide image if the parts are ([isWide]). The caller owns it; [parts] are
/// not disposed.
///
/// [parts] holds each image with its pixel rectangle in the layer. They are drawn 1:1 at integer
/// positions with `BlendMode.src` and nearest neighbor, so every pixel is copied exactly. Uncovered
/// parts of [region] are transparent. Parts should not overlap; later ones cover earlier ones. With
/// [deferred], does not wait until the pass is submitted (see `drawToImage`).
Future<ui.Image> assembleRegion(
  TileRect region,
  Iterable<(ui.Image, TileRect)> parts, {
  bool deferred = false,
}) {
  assert(!region.isEmpty);
  final wide = parts.any((p) => isWide(p.$1, p.$2.width));
  // Texels per pixel; texels are copied 1:1.
  final sx = wide ? 2 : 1;
  ui.Rect texels(TileRect r) => TileRect(r.left * sx, r.top, r.right * sx, r.bottom).toRect();
  return drawToImage(region.width * sx, region.height, deferred: deferred, (canvas) {
    final paint = ui.Paint()
      ..blendMode = ui.BlendMode.src
      ..filterQuality = ui.FilterQuality.none;
    for (final (image, rect) in parts) {
      assert(image.width == rect.width * sx && image.height == rect.height);
      final c = rect.intersect(region);
      if (c.isEmpty) continue;
      canvas.drawImageRect(
        image,
        texels(c.shift(-rect.left, -rect.top)),
        texels(c.shift(-region.left, -region.top)),
        paint,
      );
    }
  });
}

/// Returns [part] of [image], which covers [rect] of the layer, as an exact copy. [part] must lie
/// inside [rect].
Future<ui.Image> cropRegion(ui.Image image, TileRect rect, TileRect part, {bool deferred = false}) {
  assert(rect.contains(part));
  return assembleRegion(part, [(image, rect)], deferred: deferred);
}
