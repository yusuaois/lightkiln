// 蒙版提示的拼法（MaskHintPainter）：细的 tile 先画，粗的 tile、整图裁掉画过的地方，每个像素只由一张图画。造覆盖率全 1 的
// 提示 tile（两个 LOD，互相重叠）和一张整图，按 InteractiveViewer 那样带小数的缩放、平移和 dpr 2.75 画出来：图的范围里每个
// 像素的不透明度都等于只画一层的值（叠两次会加深，漏画是缝），分界两侧的列相同。
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/render/tiles/tile_id.dart';
import 'package:e4pix/widgets/preview/mask_hint_layer.dart';

Future<ui.Image> _solid(int w, int h) async {
  final rec = ui.PictureRecorder();
  Canvas(rec).drawRect(Rect.fromLTWH(0, 0, w.toDouble(), h.toDouble()), Paint()..color = Colors.white);
  return rec.endRecording().toImage(w, h);
}

void main() {
  test('每个像素只画一次：不叠深、没有缝（两个 LOD 的 tile 互相重叠，下面垫整图）', () async {
    const out = Size2i(5000, 3400);
    const display = Size(500, 340);
    final images = <ui.Image>[];
    final tiles = <TileId, ui.Image>{};
    // LOD 0 的两块（左上角），LOD 1 的四块（盖住左半边，与 LOD 0 的重叠）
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
    // 图在屏幕上的范围（物理像素），去掉边上半个像素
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
    expect(bad, 0, reason: '$bad 个像素的不透明度不是 $want（叠深或者有缝），第一个 $first');
  });
}
