// Source image of the v1 golden samples: 1200×800, computed with integers only, so all platforms
// get identical bytes.
//
// Do not change this file. The golden samples were rendered from it and would all have to be
// generated again (see README.md). The tests of the current pipeline render the migrated documents
// from the same image and compare them with the samples.
import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

const int kGoldenSrcW = 1200, kGoldenSrcH = 800;

/// Object A, yellow: an off-center L made of a vertical bar and a base.
bool inObjectA(int x, int y) =>
    (x >= 180 && x < 270 && y >= 150 && y < 420) ||
    (x >= 180 && x < 420 && y >= 340 && y < 420);

/// Decoy B, cyan: a disc at the point reflection of A through the center, with a different shape.
bool inDecoyB(int x, int y) {
  final dx = x - (kGoldenSrcW - 1 - 260), dy = y - (kGoldenSrcH - 1 - 320);
  return dx * dx + dy * dy < 90 * 90;
}

/// Object C, magenta: a small square in the top right corner.
bool inCornerC(int x, int y) => x >= 1140 && x < 1190 && y >= 10 && y < 60;

/// Textured area, the source for clone and heal: 6 px checkerboard with diagonal stripes.
bool inTexture(int x, int y) => x >= 600 && x < 800 && y >= 480 && y < 680;

/// Spots: 5 small dark discs, targets for spot heal and the healing brush.
const goldenSpots = [(700, 200), (760, 240), (820, 190), (900, 260), (960, 210)];

bool _inSpot(int x, int y) {
  for (final (sx, sy) in goldenSpots) {
    final dx = x - sx, dy = y - sy;
    if (dx * dx + dy * dy < 36) return true;
  }
  return false;
}

/// RGBA pixels. Hue changes along x and lightness rises along y through shadows, midtones and
/// highlights, with a grid line every 100 px. Objects, texture and spots are drawn on top.
Uint8List goldenSourceRgba() {
  const w = kGoldenSrcW, h = kGoldenSrcH;
  final px = Uint8List(w * h * 4);
  for (var y = 0; y < h; y++) {
    // Lightness 20 to 250, in integers.
    final lum = 20 + y * 230 ~/ (h - 1);
    for (var x = 0; x < w; x++) {
      // Hue: 6 linear segments, 0 to 1535.
      final hue = x * 1536 ~/ w;
      final seg = hue ~/ 256, f = hue % 256;
      final (hr, hg, hb) = switch (seg) {
        0 => (255, f, 0),
        1 => (255 - f, 255, 0),
        2 => (0, 255, f),
        3 => (0, 255 - f, 255),
        4 => (f, 0, 255),
        _ => (255, 0, 255 - f),
      };
      // Saturation of about 45 %: color = lum × (140 + 115 · hue / 255) / 255.
      var r = lum * (140 + hr * 115 ~/ 255) ~/ 255;
      var g = lum * (140 + hg * 115 ~/ 255) ~/ 255;
      var b = lum * (140 + hb * 115 ~/ 255) ~/ 255;
      if (x % 100 < 2 || y % 100 < 2) {
        r = r * 3 ~/ 5;
        g = g * 3 ~/ 5;
        b = b * 3 ~/ 5;
      }
      if (inTexture(x, y)) {
        final checker = ((x ~/ 6) + (y ~/ 6)).isEven;
        final stripe = (x + y) % 16 < 3;
        final v = stripe ? 40 : (checker ? 200 : 120);
        r = v;
        g = v * 9 ~/ 10;
        b = v * 4 ~/ 5;
      }
      if (inObjectA(x, y)) (r, g, b) = (230, 200, 40);
      if (inDecoyB(x, y)) (r, g, b) = (40, 200, 230);
      if (inCornerC(x, y)) (r, g, b) = (220, 40, 200);
      if (_inSpot(x, y)) (r, g, b) = (25, 20, 15);
      final o = (y * w + x) * 4;
      px[o] = r;
      px[o + 1] = g;
      px[o + 2] = b;
      px[o + 3] = 255;
    }
  }
  return px;
}

Future<ui.Image> goldenSourceImage() {
  final c = Completer<ui.Image>();
  ui.decodeImageFromPixels(
    goldenSourceRgba(),
    kGoldenSrcW,
    kGoldenSrcH,
    ui.PixelFormat.rgba8888,
    c.complete,
  );
  return c.future;
}
