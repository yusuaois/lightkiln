// The loop in `develop.frag` for grain at output LOD k ≥ 1 (develop group of the device suite): an
// output pixel is the mean of n×n points in its L0 footprint, with n = min(2^k, 4). Some mobile GPU
// compilers silently miscompile a kind of valid loop, and two renders on the same device can then
// be wrong in the same way.
//
// Grain is noise from a sin hash that differs between devices, so Dart cannot compute the same
// values. The test checks the number, positions and weights of the points instead: with k = 1 or 2
// they are exactly the centers of the L0 pixels in the footprint, so LOD k = the mean over the
// footprint of the L0 result on the same device, which does not use the loop. It takes the product
// path (the executor) with a flat gray source, only grain, dither off and cells large enough for a
// box-average correction of 1. Each L0 pixel is rounded by at most 0.5 levels and the mean is
// rounded again, so the limit is 1 + [_eps] levels. A reference that takes only the top left L0
// pixel of the footprint must be clearly different.
//
// Each test prints a line `GRAINREF|{json}`.
//
// Between two tone zones, the grain keeps its clumps and its strength: pixels next to each other have
// similar noise, also in a photo whose own noise moves the tone a little from pixel to pixel.
//
// The last group: photos with saturation −100 have R = G = B with and without grain, and the
// grain is as strong as the luma of the grain without desaturation.

import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/models/grain_params.dart';
import 'package:lightkiln/render/dither.dart';
import 'package:lightkiln/render/graph/shader_registry.dart';
import 'package:lightkiln/render/graph/v2/doc_executor.dart';
import 'package:lightkiln/render/graph/v2/doc_purposes.dart';

import '../../helpers/render_helpers.dart';

/// Margin for floating-point arithmetic, in levels.
const double _eps = 0.05;

Future<ui.Image> _toImage(Uint8List rgba, int w, int h) {
  final done = Completer<ui.Image>();
  ui.decodeImageFromPixels(rgba, w, h, ui.PixelFormat.rgba8888, done.complete);
  return done.future;
}

Future<Uint8List> _bytes(ui.Image image) async {
  final bd = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
  return bd!.buffer.asUint8List();
}

void main() {
  late ShaderRegistry shaders;
  late ui.Image flat;
  // The reference height for grain is the height of the source: at size 4 a cell is 4 × 1.6 × 192 /
  // 1000 ≈ 1.23 L0 pixels.
  const w = 256, h = 192, gray = 128;
  const info = SourceInfo(w, h);
  const doc = EditDocument(source: info, develop: DevelopParams(grain: GrainParams(amount: 50, size: 4)));

  setUpAll(() async {
    shaders = await loadShaderRegistry();
    final px = Uint8List(w * h * 4);
    for (var i = 0; i < px.length; i += 4) {
      px[i] = px[i + 1] = px[i + 2] = gray;
      px[i + 3] = 255;
    }
    flat = await _toImage(px, w, h);
  });
  tearDownAll(() => flat.dispose());
  setUp(() => debugDisableDither = true);
  tearDown(() => debugDisableDither = debugDitherLastPass = false);

  Future<Uint8List> renderAt(int lod) async {
    final r = await DocRenderExecutor(shaders).render(
      DocRenderRequest(document: doc, purpose: DocPurpose.viewport, source: CanonicalSource(flat, info), outputLod: lod),
    );
    try {
      expect((r.image.width, r.image.height), (w >> lod, h >> lod));
      return await _bytes(r.image);
    } finally {
      r.dispose();
    }
  }

  for (final k in [1, 2]) {
    test('LOD $k (${k == 1 ? 2 : 4} points per axis) matches the mean over the footprint of the L0 result on the same device', () async {
      final l0 = await renderAt(0);
      final lk = await renderAt(k);
      final s = 1 << k, kw = w >> k, kh = h >> k;
      var grained = 0;
      for (var i = 0; i < l0.length; i += 4) {
        if (l0[i + 1] != gray) grained++;
      }
      expect(grained, greaterThan(w * h ~/ 2), reason: 'more than half of the pixels at L0 should have grain');

      var farthest = 0.0, values = 0, clipped = 0, apart = 0;
      String? first;
      for (var y = 0; y < kh; y++) {
        for (var x = 0; x < kw; x++) {
          for (var c = 0; c < 3; c++) {
            var sum = 0, edge = false;
            for (var dy = 0; dy < s; dy++) {
              for (var dx = 0; dx < s; dx++) {
                final v = l0[((y * s + dy) * w + x * s + dx) * 4 + c];
                if (v == 0 || v == 255) edge = true;
                sum += v;
              }
            }
            if (edge) {
              clipped++;
              continue;
            }
            values++;
            final mean = sum / (s * s);
            final got = lk[(y * kw + x) * 4 + c];
            final d = (got - mean).abs();
            if (d > farthest) farthest = d;
            if (d > 1 + _eps) first ??= '($x, $y) channel $c: output $got, mean of the L0 footprint ${mean.toStringAsFixed(3)}';
            if ((l0[((y * s) * w + x * s) * 4 + c] - mean).abs() > 2) apart++;
          }
        }
      }
      // ignore: avoid_print
      print('GRAINREF|${jsonEncode({
        'lod': k,
        'values': values,
        'clipped': clipped,
        'farthest': double.parse(farthest.toStringAsFixed(4)),
        'onePointApart': apart,
      })}');
      expect(clipped, lessThan(values ~/ 100));
      expect(apart, greaterThan(values ~/ 4), reason: 'the reference with one point should be clearly different, otherwise this cannot detect errors in the loop');
      expect(first, isNull, reason: 'LOD $k differs from the mean of the L0 footprint by more than ${(1 + _eps).toStringAsFixed(2)} levels: $first');
    });
  }

  // Tones in the three zones, in the two transitions (85 and 170 are the middle), and at their ends.
  const tones = [42, 78, 85, 92, 128, 163, 170, 177, 213];
  for (final (name, sizes, tolerance) in [
    ('sizes 1.5, 1 and 0.6', const GrainParams(shadowSize: 1.5, highlightSize: 0.6), 0.15),
    ('one size', const GrainParams(shadowSize: 1, highlightSize: 1), 0.02),
    ('nearly one size', const GrainParams(shadowSize: 1.02, highlightSize: 0.98), 0.1),
  ]) {
    test('$name: the clumps stay whole and equally strong at every tone, also between two tone zones', () async {
      // Every other pixel is a level lighter. Cells are 10 × 1.6 × 512 / 1000 ≈ 8 pixels.
      const w = 128, h = 512;
      const info = SourceInfo(w, h);
      final strength = <int, double>{}, rough = <int, double>{};
      for (final tone in tones) {
        final px = Uint8List(w * h * 4);
        for (var i = 0; i < w * h; i++) {
          px.fillRange(i * 4, i * 4 + 3, tone + (i + i ~/ w) % 2);
          px[i * 4 + 3] = 255;
        }
        final photo = await _toImage(px, w, h);
        final r = await DocRenderExecutor(shaders).render(
          DocRenderRequest(
            document: EditDocument(
              source: info,
              develop: DevelopParams(
                grain: sizes.copyWith(amount: 50, size: 10, shadowStrength: 1, highlightStrength: 1),
              ),
            ),
            purpose: DocPurpose.viewport,
            source: CanonicalSource(photo, info),
            outputLod: 0,
          ),
        );
        final out = await _bytes(r.image);
        r.dispose();
        photo.dispose();
        var sum = 0.0, change = 0.0;
        double noise(int i) => (out[i * 4 + 1] - px[i * 4 + 1]).toDouble();
        for (var y = 0; y < h; y++) {
          for (var x = 1; x < w; x++) {
            final i = y * w + x;
            sum += noise(i) * noise(i);
            change += (noise(i) - noise(i - 1)) * (noise(i) - noise(i - 1));
          }
        }
        strength[tone] = math.sqrt(sum / ((w - 1) * h));
        rough[tone] = math.sqrt(change / sum);
      }
      String show(Map<int, double> m) => m.entries.map((e) => '${e.key}: ${e.value.toStringAsFixed(3)}').join(', ');
      // ignore: avoid_print
      print('GRAINREF|${jsonEncode({'sizes': name, 'strength': show(strength), 'rough': show(rough)})}');
      // Independent values would give √2.
      expect(rough.values, everyElement(lessThan(0.6)), reason: show(rough));
      expect(strength.values, everyElement(closeTo(strength[128]!, strength[128]! * tolerance)), reason: show(strength));
    });
  }

  group('saturation −100:', () {
    // Six horizontal bands of 32 rows, luma 0–255 from left to right: gray, very light warm gray
    // (channels differ by 1–3 levels), red, green, blue, orange.
    late ui.Image bands;
    const grain = GrainParams(amount: 50, size: 4);

    setUpAll(() async {
      final px = Uint8List(w * h * 4);
      for (var y = 0; y < h; y++) {
        for (var x = 0; x < w; x++) {
          final d = 1 + x % 3;
          final (r, g, b) = switch (y ~/ 32) {
            0 => (x, x, x),
            1 => (x, x < d ? 0 : x - d ~/ 2, x < d ? 0 : x - d),
            2 => (x, 0, 0),
            3 => (0, x, 0),
            4 => (0, 0, x),
            _ => (x, x ~/ 2, 0),
          };
          final i = (y * w + x) * 4;
          px[i] = r;
          px[i + 1] = g;
          px[i + 2] = b;
          px[i + 3] = 255;
        }
      }
      bands = await _toImage(px, w, h);
    });
    tearDownAll(() => bands.dispose());

    Future<Uint8List> render({required double saturation, GrainParams grain = GrainParams.neutral, int lod = 0}) async {
      final r = await DocRenderExecutor(shaders).render(
        DocRenderRequest(
          document: EditDocument(source: info, develop: DevelopParams(saturation: saturation, grain: grain)),
          purpose: DocPurpose.viewport,
          source: CanonicalSource(bands, info),
          outputLod: lod,
        ),
      );
      try {
        return await _bytes(r.image);
      } finally {
        r.dispose();
      }
    }

    for (final withGrain in [true, false]) {
      for (final dither in [true, false]) {
        test('${withGrain ? 'with grain' : 'without grain'}, dither ${dither ? 'on' : 'off'}: every pixel has R = G = B', () async {
          debugDisableDither = !dither;
          // Develop does not dither when no local adjustment follows. Make it dither, as it would
          // before one.
          debugDitherLastPass = dither;
          for (final lod in [0, 1, 2]) {
            final out = await render(saturation: -100, grain: withGrain ? grain : GrainParams.neutral, lod: lod);
            var tinted = 0;
            for (var i = 0; i < out.length; i += 4) {
              if (out[i] != out[i + 1] || out[i + 1] != out[i + 2]) tinted++;
            }
            expect(tinted, 0, reason: 'LOD $lod: pixels out of ${out.length ~/ 4} whose channels differ');
          }
        });
      }
    }

    test('the grain is as strong as its luma without desaturation', () async {
      final color = await render(saturation: 0, grain: grain);
      final mono = await render(saturation: -100, grain: grain);
      final plain = await render(saturation: -100);

      var tinted = 0, grained = 0, compared = 0, farthest = 0.0;
      for (var i = 0; i < mono.length; i += 4) {
        if (mono[i] != plain[i]) grained++;
        if (i >= w * 32 * 4) continue; // Only the gray band below.
        final (r, g, b) = (color[i], color[i + 1], color[i + 2]);
        if (r != g) tinted++;
        if ([r, g, b].any((v) => v == 0 || v == 255)) continue;
        compared++;
        final d = (mono[i] - (0.2126 * r + 0.7152 * g + 0.0722 * b)).abs();
        if (d > farthest) farthest = d;
      }
      // ignore: avoid_print
      print('GRAINREF|${jsonEncode({
        'tinted': tinted,
        'grained': grained,
        'compared': compared,
        'farthest': double.parse(farthest.toStringAsFixed(4)),
      })}');
      expect(tinted, greaterThan(w * 32 ~/ 4), reason: 'without desaturation, grain on gray should be colored');
      expect(grained, greaterThan(w * h ~/ 2), reason: 'after full desaturation there should still be grain');
      expect(compared, greaterThan(w * 32 ~/ 2));
      expect(farthest, lessThanOrEqualTo(1 + _eps));
    });
  });
}
