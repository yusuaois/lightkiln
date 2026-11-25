import 'dart:ui' as ui;

import '../graph/v2/passes.dart';
import 'tile_id.dart';

/// 把同一层的若干块图拼成 [region]（层的像素矩形）那么大的一张图。
///
/// [parts]：每块图和它在层里的像素矩形（图的尺寸 = 矩形的尺寸）。按 1:1、整数位置、`BlendMode.src`、
/// 最近邻画进去，所以拼出来的每个像素就是那块图的像素（逐字节）；[region] 里没有被任何一块盖住的地方
/// 是透明的。块之间不应重叠（重叠时后面的盖住前面的）。结果由调用方持有，[parts] 的图不在这里释放。
/// [deferred]：不等提交（见 `drawToImage`）
Future<ui.Image> assembleRegion(
  TileRect region,
  Iterable<(ui.Image, TileRect)> parts, {
  bool deferred = false,
}) {
  assert(!region.isEmpty);
  return drawToImage(region.width, region.height, deferred: deferred, (canvas) {
    final paint = ui.Paint()
      ..blendMode = ui.BlendMode.src
      ..filterQuality = ui.FilterQuality.none;
    for (final (image, rect) in parts) {
      assert(image.width == rect.width && image.height == rect.height);
      final c = rect.intersect(region);
      if (c.isEmpty) continue;
      canvas.drawImageRect(
        image,
        c.shift(-rect.left, -rect.top).toRect(),
        c.shift(-region.left, -region.top).toRect(),
        paint,
      );
    }
  });
}

/// [image]（在层里占 [rect]）里 [part] 那一块，单独一张图（逐字节）。[part] 必须在 [rect] 之内
Future<ui.Image> cropRegion(ui.Image image, TileRect rect, TileRect part, {bool deferred = false}) {
  assert(rect.contains(part));
  return assembleRegion(part, [(image, rect)], deferred: deferred);
}
