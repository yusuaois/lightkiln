// HDR fusion: no patterns in smooth areas. Alignment, crop and fusion are run through the isolate's
// entry point and compared with the same shots taken without movement.

import 'dart:async';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/services/hdr/hdr_fusion_service.dart';
import 'package:lightkiln/services/hdr/hdr_isolate.dart';
import 'package:lightkiln/services/hdr/image_warper.dart';

import 'helpers/hdr_scenes.dart';

/// Runs the isolate's entry point in this isolate and returns the result it sends. [unaligned] is
/// the number of photos it asks about because they could not be aligned, 0 when it does not ask.
Future<({HdrFusionResult result, int unaligned})> _merge(List<Uint8List> images, int w, int h) async {
  final port = ReceivePort();
  // It replaces the entries of the list with aligned ones. A real isolate gets a copy too.
  unawaited(hdrFuseIsolate(HdrIsolateParams(sendPort: port.sendPort, images: [...images], width: w, height: h)));
  var unaligned = 0;
  await for (final message in port) {
    if (message is HdrUnaligned) {
      unaligned = message.count;
      message.goOn.send(null);
      continue;
    }
    expect(message, isA<HdrFusionResult>());
    return (result: message as HdrFusionResult, unaligned: unaligned);
  }
  throw StateError('no result');
}

typedef _Layer = ({List<double> data, int w, int h});

/// The fusion written straight from its definition: double precision and full images at every
/// level. Meant to be correct, not fast.
Uint8List _plainFuse(List<Uint8List> images, int w, int h) {
  _Layer layer(int w, int h, double Function(int x, int y) at) => (
    data: [
      for (var y = 0; y < h; y++)
        for (var x = 0; x < w; x++) at(x, y),
    ],
    w: w,
    h: h,
  );

  // 5×5 Gaussian kernel, every other pixel. Pixels outside the image do not count.
  _Layer down(_Layer s) => layer((s.w + 1) ~/ 2, (s.h + 1) ~/ 2, (x, y) {
    const tap = [1, 4, 6, 4, 1];
    var sum = 0.0, weight = 0.0;
    for (var yy = math.max(0, 2 * y - 2); yy <= math.min(s.h - 1, 2 * y + 2); yy++) {
      for (var xx = math.max(0, 2 * x - 2); xx <= math.min(s.w - 1, 2 * x + 2); xx++) {
        final k = tap[yy - 2 * y + 2] * tap[xx - 2 * x + 2];
        sum += k * s.data[yy * s.w + xx];
        weight += k;
      }
    }
    return sum / weight;
  });
  // Bilinear enlargement to w×h. Odd indices lie halfway between two pixels.
  _Layer up(_Layer s, int w, int h) => layer(w, h, (x, y) {
    double at(int x, int y) => s.data[math.min(y, s.h - 1) * s.w + math.min(x, s.w - 1)];
    return (at(x ~/ 2, y ~/ 2) + at((x + 1) ~/ 2, y ~/ 2) + at(x ~/ 2, (y + 1) ~/ 2) + at((x + 1) ~/ 2, (y + 1) ~/ 2)) /
        4;
  });
  List<_Layer> gaussian(_Layer s) {
    final out = [s];
    while (out.length < HdrFusionService.levelsFor(w, h)) {
      out.add(down(out.last));
    }
    return out;
  }

  // Weight: contrast × saturation × exposure quality, normalized to a sum of 1 over the photos.
  double weightAt(Uint8List rgba, int x, int y) {
    double luma(int x, int y) {
      final p = (y * w + x) * 4;
      return 0.299 * rgba[p] + 0.587 * rgba[p + 1] + 0.114 * rgba[p + 2];
    }

    final contrast = [
      for (final (dx, dy) in const [(-1, 0), (1, 0), (0, -1), (0, 1)])
        if (x + dx >= 0 && x + dx < w && y + dy >= 0 && y + dy < h) luma(x, y) - luma(x + dx, y + dy),
    ].reduce((a, b) => a + b).abs();
    final rgb = [for (var ch = 0; ch < 3; ch++) rgba[(y * w + x) * 4 + ch] / 255];
    final mean = (rgb[0] + rgb[1] + rgb[2]) / 3;
    final saturation = math.sqrt([for (final v in rgb) (v - mean) * (v - mean)].reduce((a, b) => a + b) / 3);
    final exposed = [for (final v in rgb) math.exp(-math.pow(v - 1 / 2, 2) / 0.08)].reduce((a, b) => a * b);
    return (contrast + 1e-6) * (saturation + 1e-6) * (exposed + 1e-6);
  }

  final weights = [for (final rgba in images) layer(w, h, (x, y) => weightAt(rgba, x, y))];
  for (var i = 0; i < w * h; i++) {
    final sum = [for (final weight in weights) weight.data[i]].reduce((a, b) => a + b);
    for (final weight in weights) {
      weight.data[i] /= sum;
    }
  }
  final weightPyramids = [for (final weight in weights) gaussian(weight)];

  final out = Uint8List(w * h * 4)..fillRange(0, w * h * 4, 255);
  for (var ch = 0; ch < 3; ch++) {
    final pyramids = [for (final rgba in images) gaussian(layer(w, h, (x, y) => rgba[(y * w + x) * 4 + ch] / 255))];
    _Layer? fused;
    for (var l = pyramids.first.length - 1; l >= 0; l--) {
      final (data: _, w: lw, h: lh) = pyramids.first[l];
      final detail = [
        for (final pyramid in pyramids)
          (pyramid[l].data, l + 1 < pyramid.length ? up(pyramid[l + 1], lw, lh).data : null),
      ];
      final below = fused == null ? null : up(fused, lw, lh).data;
      fused = layer(lw, lh, (x, y) {
        final i = y * lw + x;
        var sum = below?[i] ?? 0;
        for (final (n, (data, coarse)) in detail.indexed) {
          sum += weightPyramids[n][l].data[i] * (data[i] - (coarse?[i] ?? 0));
        }
        return sum;
      });
    }
    for (var i = 0; i < w * h; i++) {
      out[i * 4 + ch] = (fused!.data[i].clamp(0, 1) * 255).round();
    }
  }
  return out;
}

/// Mean difference over the three color channels, in levels.
double _difference(Uint8List a, Uint8List b) {
  expect(a.length, b.length);
  var sum = 0;
  for (var i = 0; i < a.length; i++) {
    sum += (a[i] - b[i]).abs();
  }
  return sum / (a.length * 3 / 4);
}

void main() {
  test('levels: halved until the short side is under 16', () {
    for (final (w, h, levels) in [
      (6048, 4032, 10),
      (9504, 6336, 10),
      (1600, 1200, 8),
      (1200, 800, 7),
      (20000, 300, 6),
      (64, 48, 3),
      (16, 9, 1),
      (7, 5, 1),
    ]) {
      expect(HdrFusionService.levelsFor(w, h), levels, reason: '$w×$h');
      expect(HdrFusionService.levelsFor(h, w), levels, reason: '$h×$w');
    }
  });

  test('matches the fusion written from the definition', () {
    // Odd and even sizes with different numbers of levels.
    for (final (w, h) in [(64, 48), (97, 61), (130, 33), (17, 90), (9, 7), (5, 40)]) {
      final images = [
        for (final gain in [1.0, 0.45, 2.2]) tinted(texture(w, h, gain: gain)),
      ];
      final fused = HdrFusionService.fuse(images, w, h), plain = _plainFuse(images, w, h);
      var off = 0;
      for (var i = 0; i < plain.length; i++) {
        // Single precision rounds: a value halfway between two levels may differ by one.
        expect(fused[i], closeTo(plain[i], 1), reason: '$w×$h, $i');
        if (fused[i] != plain[i]) off++;
      }
      expect(off, lessThanOrEqualTo(2), reason: '$w×$h');
    }
  });

  test('a smooth sky stays smooth after the fusion', () {
    const w = 1600, h = 1200;
    final fused = HdrFusionService.fuse(
      [
        for (final stops in [-3.0, 0.0, 3.0]) sky(w, h, stops),
      ],
      w,
      h,
    );
    expect(ripple(fused, w, h), lessThan(8));
  });

  group('whole path', () {
    const w = 1200, h = 800;
    const gains = [1.0, 0.45, 2.2];

    test('handheld shots: nearly the same as without movement, and no dark borders', () async {
      // The edges of the crop for these two turns fall halfway between pixels, so an error of 0.1
      // or 0.2 px does not change the crop by a row.
      final turns = [identity3, cameraTurn(w, h, 24, 0.38, -0.3, 0.4), cameraTurn(w, h, 24, -0.5, 0.28, -0.6)];
      final (:result, :unaligned) = await _merge(
        [for (final (i, turn) in turns.indexed) tinted(texture(w, h, toScene: inverse(turn), gain: gains[i]))],
        w,
        h,
      );
      expect(unaligned, 0);
      final region = ImageWarper.validRegion([for (final turn in turns.skip(1)) inverse(turn)], w, h)!;
      expect(region, (x: 17, y: 9, width: 1173, height: 779));
      expect((result.width, result.height), (region.width, region.height));

      // The reference is the first photo. Expected: the shots without movement, cropped to the same
      // area and fused.
      final expected = HdrFusionService.fuse(
        [for (final gain in gains) ImageWarper.crop(tinted(texture(w, h, gain: gain)), w, region)],
        region.width,
        region.height,
      );
      expect(_difference(result.rgba, expected), lessThan(1));

      double meanOf(int x0, int y0, int x1, int y1) {
        var sum = 0;
        for (var y = y0; y < y1; y++) {
          for (var x = x0; x < x1; x++) {
            sum += result.rgba[(y * result.width + x) * 4 + 1];
          }
        }
        return sum / ((x1 - x0) * (y1 - y0));
      }

      // Mean brightness of the outermost row and of one a little farther in: no border may be dark.
      final (rw, rh) = (result.width, result.height);
      for (final (edge, inside) in [
        ((0, 0, rw, 1), (0, 3, rw, 9)),
        ((0, rh - 1, rw, rh), (0, rh - 9, rw, rh - 3)),
        ((0, 0, 1, rh), (3, 0, 9, rh)),
        ((rw - 1, 0, rw, rh), (rw - 9, 0, rw - 3, rh)),
      ]) {
        expect(
          meanOf(edge.$1, edge.$2, edge.$3, edge.$4),
          closeTo(meanOf(inside.$1, inside.$2, inside.$3, inside.$4), 6),
        );
      }
    });

    test('shots from a tripod with a little noise are not resampled or cropped, byte-identical to a direct fusion', () async {
      final random = math.Random(3);
      final images = [
        for (final gain in gains)
          tinted(
            Uint8List.fromList([for (final v in texture(w, h, gain: gain)) (v + random.nextInt(3) - 1).clamp(0, 255)]),
          ),
      ];
      final (:result, :unaligned) = await _merge(images, w, h);
      expect((result.width, result.height, unaligned), (w, h, 0));
      expect(result.rgba, HdrFusionService.fuse(images, w, h));
    });

    test('a photo that does not match: asks first, and going on fuses it as it is', () async {
      final images = [
        tinted(texture(320, 240)),
        tinted(texture(320, 240, toScene: translation(5000, 9000), gain: 0.45)),
        tinted(texture(320, 240, gain: 2.2)),
      ];
      final (:result, :unaligned) = await _merge(images, 320, 240);
      expect((result.width, result.height, unaligned), (320, 240, 1));
      expect(result.rgba, HdrFusionService.fuse(images, 320, 240));
    });
  });
}
