// PNG encoder for exports, whose whole image is in a CPU buffer.
// - The engine decodes the same pixels: opaque images are written as RGB, images with alpha as
//   RGBA, compared premultiplied.
// - File structure: signature, IHDR, sRGB, IDAT…, IEND, with a correct CRC for each chunk
//   (package:image can decode it too).
// - Sizes: 1×1, widths that are not a multiple of 4, more rows than one strip, output larger than
//   one IDAT chunk.
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:archive/archive.dart' show getCrc32;
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img_pkg;

import 'package:lightkiln/render/export/png_encoder.dart';

Uint8List _pixels(int w, int h, {required bool opaque, int seed = 5, bool noise = false}) {
  final rnd = math.Random(seed);
  final px = Uint8List(w * h * 4);
  for (var y = 0; y < h; y++) {
    for (var x = 0; x < w; x++) {
      final o = (y * w + x) * 4;
      final a = opaque ? 255 : (x * 255 ~/ math.max(1, w - 1));
      // Premultiplied: colors do not exceed alpha.
      for (var c = 0; c < 3; c++) {
        final v = noise ? rnd.nextInt(256) : (x * (c + 3) + y * (5 - c) + rnd.nextInt(6)) & 255;
        px[o + c] = v * a ~/ 255;
      }
      px[o + 3] = a;
    }
  }
  return px;
}

/// Parses the chunks of a PNG into (type, data) and checks their CRCs.
List<(String, Uint8List)> _chunks(Uint8List png) {
  expect(png.sublist(0, 8), [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]);
  final bd = ByteData.sublistView(png);
  final out = <(String, Uint8List)>[];
  var pos = 8;
  while (pos < png.length) {
    final n = bd.getUint32(pos);
    final type = String.fromCharCodes(png.sublist(pos + 4, pos + 8));
    final data = png.sublist(pos + 8, pos + 8 + n);
    expect(bd.getUint32(pos + 8 + n), getCrc32(png.sublist(pos + 4, pos + 8 + n)), reason: 'CRC of $type');
    out.add((type, data));
    pos += 12 + n;
  }
  expect(pos, png.length);
  return out;
}

Future<Uint8List> _engineDecode(Uint8List png, int w, int h) async {
  final codec = await ui.instantiateImageCodec(png);
  final image = (await codec.getNextFrame()).image;
  try {
    expect((image.width, image.height), (w, h));
    return (await image.toByteData(format: ui.ImageByteFormat.rawRgba))!.buffer.asUint8List();
  } finally {
    image.dispose();
    codec.dispose();
  }
}

void main() {
  test('opaque: written as RGB and decoded by the engine byte for byte', () async {
    for (final (w, h) in [(1, 1), (3, 2), (17, 5), (250, 70), (64, 129)]) {
      final px = _pixels(w, h, opaque: true);
      final png = encodePng(px, w, h);
      final chunks = _chunks(png);
      expect(chunks.first.$1, 'IHDR');
      final ihdr = ByteData.sublistView(chunks.first.$2);
      expect([ihdr.getUint32(0), ihdr.getUint32(4)], [w, h]);
      expect(chunks.first.$2.sublist(8), [8, 2, 0, 0, 0], reason: '8 bits, RGB, not interlaced');
      expect(chunks[1].$1, 'sRGB');
      expect(chunks[1].$2, [0]);
      expect(chunks.last.$1, 'IEND');
      expect(chunks.skip(2).take(chunks.length - 3).every((c) => c.$1 == 'IDAT'), isTrue);
      expect(await _engineDecode(png, w, h), px, reason: '$w×$h');
      final viaPkg = img_pkg.decodePng(png)!;
      expect((viaPkg.width, viaPkg.height, viaPkg.numChannels), (w, h, 3));
    }
  });

  test('with alpha: written as straight RGBA, off by at most 1 level per channel after decoding to premultiplied', () async {
    const w = 200, h = 40;
    final px = _pixels(w, h, opaque: false);
    final png = encodePng(px, w, h);
    expect(_chunks(png).first.$2.sublist(8), [8, 6, 0, 0, 0]);
    final back = await _engineDecode(png, w, h);
    var maxDiff = 0;
    for (var i = 0; i < px.length; i++) {
      maxDiff = math.max(maxDiff, (px[i] - back[i]).abs());
      if (i % 4 == 3) expect(back[i], px[i], reason: 'alpha must be unchanged');
    }
    expect(maxDiff, lessThanOrEqualTo(1));
  });

  test('incompressible content: output larger than one IDAT chunk decodes at every level', () async {
    const w = 700, h = 600;
    final px = _pixels(w, h, opaque: true, noise: true);
    for (final level in [1, 4, 9]) {
      final png = encodePng(px, w, h, level: level);
      if (level == 4) {
        expect(_chunks(png).where((c) => c.$1 == 'IDAT').length, greaterThan(1));
      }
      expect(await _engineDecode(png, w, h), px, reason: 'level $level');
    }
  });

  test('throws when the size does not match the number of pixels', () {
    expect(() => encodePng(Uint8List(15), 2, 2), throwsArgumentError);
  });
}
