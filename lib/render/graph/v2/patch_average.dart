import 'dart:ui' as ui;

import '../../tiles/tile_id.dart';
import 'doc_executor.dart';

/// Returns the mean color, as encoded values in 0–1, of the pixel rectangle [patch] on the output
/// layer [layer] of [req]. Draws only the tiles that [patch] touches. Returns null when any tile is
/// missing.
Future<({double r, double g, double b})?> averageOverTiles(
  DocRenderExecutor executor,
  DocRenderRequest req,
  TileLayer layer,
  TileRect patch,
) async {
  final images = <TileId, ui.Image>{};
  try {
    await executor.renderTiles(req, layer.tilesCovering(patch), (id, image) => images[id] = image);
    var r = 0, g = 0, b = 0, n = 0;
    for (final e in images.entries) {
      final rect = layer.rectOf(e.key), part = patch.intersect(rect);
      if (part.isEmpty || e.value.width != rect.width || e.value.height != rect.height) continue;
      final data = await e.value.toByteData(format: ui.ImageByteFormat.rawRgba);
      if (data == null) return null;
      final px = data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
      for (var y = part.top; y < part.bottom; y++) {
        var o = ((y - rect.top) * rect.width + part.left - rect.left) * 4;
        for (var x = part.left; x < part.right; x++, o += 4) {
          r += px[o];
          g += px[o + 1];
          b += px[o + 2];
          n++;
        }
      }
    }
    final inside = patch.intersect(layer.bounds);
    if (n == 0 || n != inside.width * inside.height) return null;
    return (r: r / (255 * n), g: g / (255 * n), b: b / (255 * n));
  } finally {
    for (final image in images.values) {
      image.dispose();
    }
  }
}
