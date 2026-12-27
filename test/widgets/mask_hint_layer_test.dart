// How the mask hint is composed (MaskHintPainter). Finer tiles are drawn first, and coarser tiles
// and the whole image leave out what is drawn already, so that one image alone draws each pixel.
// The test makes hint tiles with a coverage of 1 everywhere, in two overlapping LODs, and a whole
// image, and draws them with a fractional zoom, pan and a DPR of 2.75 as InteractiveViewer does.
// The opacity of every pixel inside the image must equal that of a single layer (drawing twice
// darkens it, and a missing pixel is a seam), and the columns on both sides of a boundary are
// equal.
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:lightkiln/render/tiles/tile_id.dart';
import 'package:lightkiln/widgets/preview/mask_hint_layer.dart';

Future<ui.Image> _solid(int w, int h) async {
  final rec = ui.PictureRecorder();
  Canvas(rec).drawRect(Rect.fromLTWH(0, 0, w.toDouble(), h.toDouble()), Paint()..color = Colors.white);
  return rec.endRecording().toImage(w, h);
}

void main() {
  test('every pixel is drawn once: not darkened and without seams (overlapping tiles of two LODs over the whole image)', () async {
    const out = Size2i(5000, 3400);
    const display = Size(500, 340);
    final images = <ui.Image>[];
    final tiles = <TileId, ui.Image>{};
    // Three blocks of LOD 0 at the top left, and LOD 1 tiles that cover the left half and overlap
    // them.
    for (final (lod, ids) in [
      (0, [(0, 0), (1, 0), (2, 0)]),
      (1, [(0, 0), (1, 0), (0, 1), (1, 1)]),
    ]) {
      final layer = TileLayer.output(out, lod);
      for (final (x, y) in ids) {
        final id = TileId(TileSpace.output, lod, x, y);
        final r = layer.rectOf(id);
        final img = await _solid(r.right - r.left, r.bottom - r.top);
        images.add(img);
        tiles[id] = img;
      }
    }
    final base = await _solid(1024, 696);
    images.add(base);
    final painter = MaskHintPainter(base: base, tiles: tiles, outputSize: out, displaySize: display);
    const dpr = 2.75, zoom = 1.37, pan = Offset(-13.3, -7.7);
    final w = (display.width * dpr).ceil(), h = (display.height * dpr).ceil();
    final rec = ui.PictureRecorder();
    final canvas = Canvas(rec)
      ..scale(dpr)
      ..translate(pan.dx, pan.dy)
      ..scale(zoom);
    painter.paint(canvas, display);
    final img = await rec.endRecording().toImage(w, h);
    final bd = (await img.toByteData(format: ui.ImageByteFormat.rawRgba))!;
    img.dispose();
    for (final i in images) {
      i.dispose();
    }
    // The area of the image on screen in physical pixels, without the half pixel at the edge.
    final x0 = (pan.dx * dpr).ceil().clamp(0, w), y0 = (pan.dy * dpr).ceil().clamp(0, h);
    final x1 = ((pan.dx + display.width * zoom) * dpr).floor().clamp(0, w);
    final y1 = ((pan.dy + display.height * zoom) * dpr).floor().clamp(0, h);
    int a(int x, int y) => bd.getUint8((y * w + x) * 4 + 3);
    final want = a((x0 + x1) ~/ 2, (y0 + y1) ~/ 2);
    expect(want, greaterThan(0));
    var bad = 0;
    String? first;
    for (var y = y0 + 1; y < y1 - 1; y++) {
      for (var x = x0 + 1; x < x1 - 1; x++) {
        if ((a(x, y) - want).abs() > 1) {
          bad++;
          first ??= '($x, $y) = ${a(x, y)}';
        }
      }
    }
    expect(bad, 0, reason: 'the opacity of $bad pixels is not $want (drawn twice or a seam), the first at $first');
  });
}
