// Scaling for a canonical layer that is not a pyramid level (core/scale_level.frag):
// - At most 1 level from a Dart reference for every pixel, unchanged at the same size, solid colors
//   do not change.
// - Drawing a region from only the input it reads matches those pixels of the whole layer bit for
//   bit, also at the edges.
// - Number of halvings first: down to the coarsest level that is not smaller than the requested
//   size.
import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/render/graph/shader_registry.dart';
import 'package:lightkiln/render/source_pyramid.dart';
import 'package:lightkiln/render/tiles/tile_id.dart';

import '../../helpers/render_helpers.dart';

Future<ui.Image> _image(Uint8List rgba, int w, int h) {
  final c = Completer<ui.Image>();
  ui.decodeImageFromPixels(rgba, w, h, ui.PixelFormat.rgba8888, c.complete);
  return c.future;
}

Future<Uint8List> _pixels(ui.Image image) async =>
    (await image.toByteData(format: ui.ImageByteFormat.rawRgba))!.buffer.asUint8List();

Uint8List _noise(int w, int h, int seed) {
  final rnd = math.Random(seed);
  return Uint8List.fromList([
    for (var i = 0; i < w * h; i++) ...[rnd.nextInt(256), rnd.nextInt(256), rnd.nextInt(256), 255],
  ]);
}

Uint8List _crop(Uint8List rgba, int w, TileRect r) => Uint8List.fromList([
  for (var y = r.top; y < r.bottom; y++) ...rgba.sublist((y * w + r.left) * 4, (y * w + r.right) * 4),
]);

/// Weights the four neighbors of the position of each output pixel center in the input by distance.
Uint8List _reference(Uint8List src, int w, int h, int tw, int th) {
  final out = Uint8List(tw * th * 4);
  int at(int x, int y, int c) => src[(y.clamp(0, h - 1) * w + x.clamp(0, w - 1)) * 4 + c];
  for (var j = 0; j < th; j++) {
    final py = (j + 0.5) * h / th - 0.5, y = py.floor(), fy = py - y;
    for (var i = 0; i < tw; i++) {
      final px = (i + 0.5) * w / tw - 0.5, x = px.floor(), fx = px - x;
      for (var c = 0; c < 4; c++) {
        final top = at(x, y, c) * (1 - fx) + at(x + 1, y, c) * fx;
        final bottom = at(x, y + 1, c) * (1 - fx) + at(x + 1, y + 1, c) * fx;
        out[(j * tw + i) * 4 + c] = (top * (1 - fy) + bottom * fy).round();
      }
    }
  }
  return out;
}

void main() {
  late ShaderRegistry shaders;
  setUpAll(() async => shaders = await loadShaderRegistry());

  TileRect sized(int w, int h) => TileRect(0, 0, w, h);

  test('at most 1 level from the Dart reference; unchanged at the same size; solid colors do not change', () async {
    for (final (w, h, tw, th) in const [(300, 200, 244, 163), (301, 199, 151, 100), (97, 61, 96, 61), (90, 70, 123, 95)]) {
      final px = _noise(w, h, w);
      final src = await _image(px, w, h);
      final img = await scaleLevel(shaders, src, layer: sized(w, h), size: sized(tw, th));
      expect((img.width, img.height), (tw, th));
      final got = await _pixels(img), want = _reference(px, w, h, tw, th);
      var worst = 0;
      for (var i = 0; i < got.length; i++) {
        worst = math.max(worst, (got[i] - want[i]).abs());
      }
      expect(worst, lessThanOrEqualTo(1), reason: '$w×$h → $tw×$th');
      final same = await scaleLevel(shaders, src, layer: sized(w, h), size: sized(w, h));
      expect(await _pixels(same), px);
      for (final i in [src, img, same]) {
        i.dispose();
      }
    }
    final flat = await _image(Uint8List.fromList([for (var i = 0; i < 80 * 60; i++) ...[17, 128, 254, 255]]), 80, 60);
    final out = await scaleLevel(shaders, flat, layer: sized(80, 60), size: sized(53, 41));
    final o = await _pixels(out);
    for (var i = 0; i < o.length; i += 4) {
      expect(o.sublist(i, i + 4), [17, 128, 254, 255]);
    }
    flat.dispose();
    out.dispose();
  });

  test('drawing a region from only the input it reads matches those pixels of the whole layer', () async {
    const w = 700, h = 500, tw = 569, th = 406;
    final px = _noise(w, h, 5);
    final src = await _image(px, w, h);
    final whole = await scaleLevel(shaders, src, layer: sized(w, h), size: sized(tw, th));
    final want = await _pixels(whole);
    for (final out in const [
      TileRect(0, 0, 64, 64),
      TileRect(200, 130, 333, 277),
      TileRect(505, 342, tw, th),
      TileRect(0, 100, tw, 101),
      TileRect(568, 0, tw, th),
    ]) {
      final reads = scaleLevelReads(out, layer: sized(w, h), size: sized(tw, th));
      expect(reads.width, lessThanOrEqualTo((out.width * w / tw).ceil() + 5), reason: '$out');
      final part = await _image(_crop(px, w, reads), reads.width, reads.height);
      final img = await scaleLevel(shaders, part, layer: sized(w, h), size: sized(tw, th), inRect: reads, out: out);
      expect(await _pixels(img), _crop(want, tw, out), reason: '$out');
      part.dispose();
      img.dispose();
    }
    src.dispose();
    whole.dispose();
  });

  test('number of halvings first: the coarsest level that is not smaller than the requested size', () {
    for (final (w, h, tw, th, m) in const [
      (6000, 4000, 6000, 4000, 0),
      (6000, 4000, 4873, 3249, 0),
      (6000, 4000, 3000, 2000, 1),
      (6000, 4000, 2999, 1999, 1),
      (6000, 4000, 1500, 1000, 2),
      (6000, 4000, 640, 427, 3),
      (5999, 3999, 3000, 2000, 1),
      (6000, 4000, 3000, 2001, 0),
      (640, 480, 800, 600, 0),
    ]) {
      expect(pyramidLevelAbove(w, h, tw, th), m, reason: '$w×$h → $tw×$th');
    }
  });
}
