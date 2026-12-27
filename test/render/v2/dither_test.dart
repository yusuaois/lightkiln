// Dither of the 8-bit quantization (`lib/render/dither.dart`, `quantize8` in the shaders). Also
// runs on devices (dither group of the device suite):
//   flutter run test/device/render_v2_device_suite.dart -d <android device>
//   --dart-define=SUITE=dither
//
// - Unchanged pixels stay: documents that only crop or rotate by 90° are bit-identical with and
//   without dither, and when develop changes only some pixels (HSL on red) the others do not change
//   by a bit.
// - 2×2 downsampling, where the true value is the mean of four texels: values on a level do not
//   move, others take one of the two adjacent levels, the upper one with a share close to the
//   fraction. Dither is uncorrelated between neighboring pixels and shared by the three channels,
//   so grays stay gray.
// - Develop on flat patches with exposure: with a local adjustment after it, the output is
//   dithered. Each patch has only two adjacent levels, its mean is close to the true value, and
//   every pixel is within 1 level of the undithered one. Without one, develop is the last pass and
//   does not dither.
// - Banding: smooth gradient + low noise → denoise → +2 EV. Without dither the means of 16×16
//   blocks form steps; with it they follow the smooth trend and the long runs of equal values
//   disappear.
// - Bit for bit: tiles and whole image (two tile sizes), two renders of one document, cached and
//   cold, blocks of the export and the viewport on the same level.
// - The switches are part of the keys, so results with and without dither never share a cache
//   entry.
import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/geometry_chain.dart';
import 'package:lightkiln/core/geometry/raster_frame.dart';
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:lightkiln/core/models/hsl_bands.dart';
import 'package:lightkiln/render/dither.dart';
import 'package:lightkiln/render/export/exporter.dart';
import 'package:lightkiln/render/graph/v2/doc_graph.dart';
import 'package:lightkiln/render/graph/shader_registry.dart';
import 'package:lightkiln/render/graph/v2/doc_executor.dart';
import 'package:lightkiln/render/graph/v2/doc_purposes.dart';
import 'package:lightkiln/render/graph/v2/warp_pass.dart';
import 'package:lightkiln/render/source_pyramid.dart';
import 'package:lightkiln/render/tiles/tile_cache.dart';
import 'package:lightkiln/render/tiles/tile_id.dart';

import '../../helpers/doc_v2_samples.dart';
import '../../helpers/render_helpers.dart';

Future<Uint8List> _bytes(ui.Image image) async {
  final bd = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
  return bd!.buffer.asUint8List();
}

Future<ui.Image> _image(Uint8List rgba, int w, int h) {
  final done = Completer<ui.Image>();
  ui.decodeImageFromPixels(rgba, w, h, ui.PixelFormat.rgba8888, done.complete);
  return done.future;
}

double _srgbToLinear(double c) => c <= 0.04045 ? c / 12.92 : math.pow((c + 0.055) / 1.055, 2.4).toDouble();
double _linearToSrgb(double c) => c <= 0.0031308 ? c * 12.92 : 1.055 * math.pow(c, 1 / 2.4) - 0.055;

/// Correlation coefficient.
double _corr(List<double> a, List<double> b) {
  final n = a.length;
  var ma = 0.0, mb = 0.0;
  for (var i = 0; i < n; i++) {
    ma += a[i];
    mb += b[i];
  }
  ma /= n;
  mb /= n;
  var sab = 0.0, saa = 0.0, sbb = 0.0;
  for (var i = 0; i < n; i++) {
    sab += (a[i] - ma) * (b[i] - mb);
    saa += (a[i] - ma) * (a[i] - ma);
    sbb += (b[i] - mb) * (b[i] - mb);
  }
  return sab / math.sqrt(math.max(saa * sbb, 1e-12));
}

void main() {
  late ShaderRegistry shaders;

  setUpAll(() async {
    shaders = await loadShaderRegistry();
  });
  tearDown(() {
    debugDisableDither = false;
    TileLayer.debugTileEdge = null;
    TileLayer.debugSingleTileMaxEdge = null;
  });

  DocRenderRequest request(EditDocument doc, CanonicalSource source, {int lod = 0, DocPurpose purpose = DocPurpose.viewport}) =>
      DocRenderRequest(document: doc, purpose: purpose, source: source, outputLod: lod);

  /// Renders the whole layer, without dither when [dither] is false.
  Future<(Uint8List, int, int)> whole(
    EditDocument doc,
    CanonicalSource source, {
    int lod = 0,
    bool dither = true,
    DocRenderExecutor? executor,
  }) async {
    debugDisableDither = !dither;
    try {
      final r = await (executor ?? DocRenderExecutor(shaders)).render(request(doc, source, lod: lod));
      try {
        return (await _bytes(r.image), r.image.width, r.image.height);
      } finally {
        r.dispose();
      }
    } finally {
      debugDisableDither = false;
    }
  }

  test('unchanged pixels stay: documents that only crop or rotate by 90° are bit-identical, and develop on red does not touch gray pixels', () async {
    const w = 384, h = 256;
    final image = await photoLikeSource(w, h, sensorNoise: 3);
    addTearDown(image.dispose);
    final source = CanonicalSource(image, sourceOf(w, h));
    final neutral = sampleDocs(w, h)['neutral']!;
    final docs = {
      'no develop': neutral,
      'rotate 90° + integer crop': neutral.copyWith(
        geometry: const DocumentGeometry(
          orient: OrientGeometry(quarterTurns: 1),
          crop: CropBox(x: 0.125, y: 0.25, width: 0.5, height: 0.5),
        ),
      ),
      'flip': neutral.copyWith(geometry: const DocumentGeometry(orient: OrientGeometry(flipH: true))),
    };
    final src = await _bytes(image);
    for (final e in docs.entries) {
      final on = await whole(e.value, source);
      final off = await whole(e.value, source, dither: false);
      expect(on.$1, off.$1, reason: e.key);
      if (e.key == 'no develop') expect(on.$1, src, reason: 'a document without develop is the source');
    }

    // Develop is not neutral, so the pass runs, but it leaves gray pixels alone. They must come out
    // unchanged: the float error of sRGB → linear → sRGB must not let dither push them to the next
    // level (quantize8Near).
    const gw = 256, gh = 64;
    final gray = Uint8List(gw * gh * 4);
    for (var y = 0; y < gh; y++) {
      for (var x = 0; x < gw; x++) {
        final o = (y * gw + x) * 4;
        // Upper half: gray ramp 0..255. Lower half: reds, which HSL changes.
        if (y < gh ~/ 2) {
          gray[o] = gray[o + 1] = gray[o + 2] = x;
        } else {
          gray[o] = 200;
          gray[o + 1] = 40 + x ~/ 8;
          gray[o + 2] = 40;
        }
        gray[o + 3] = 255;
      }
    }
    final grayImage = await _image(gray, gw, gh);
    addTearDown(grayImage.dispose);
    final hsl = sampleDocs(gw, gh)['neutral']!.copyWith(
      develop: const DevelopParams(hsl: HslBands(lums: [-60, 0, 0, 0, 0, 0, 0, 0])),
    );
    final out = (await whole(hsl, CanonicalSource(grayImage, sourceOf(gw, gh)))).$1;
    var changedRed = 0;
    for (var y = 0; y < gh; y++) {
      for (var x = 0; x < gw; x++) {
        final o = (y * gw + x) * 4;
        if (y < gh ~/ 2) {
          expect(out.sublist(o, o + 4), gray.sublist(o, o + 4), reason: 'gray $x was changed');
        } else if (out[o] != gray[o]) {
          changedRed++;
        }
      }
    }
    expect(changedRed, greaterThan(gw * gh ~/ 4), reason: 'HSL should change the reds, otherwise the comparison above measures nothing');
  });

  // An unedited document runs only the warp, because neutral develop is skipped. The warp dithers
  // in image mode, so a pixel stays the same only when its sample point lies exactly on a texel
  // center. That depends on `(c − origin) * scale` in geometry_warp.frag, where the scale (layer
  // pixels ÷ side of the layer in C) is 1 without geometry.
  //
  // The scale is computed in Dart (`warpSourceScale`, `uSrcScale`). A GPU that divides as a·rcp(b)
  // gets a quotient one ulp off 1 for some sizes, such as 6048, 4024 and 7952. A few thousand
  // pixels in, positions are then off by some 1/10000 px, which at a high-contrast edge exceeds the
  // 1/64 level left by the dither and flips pixels by ±1.
  //
  // The host's software rasterizer divides exactly, so only a device (dither group of the device
  // suite) can reveal this in the render tests; the host relies on the first test.
  group('an unedited document is bit-identical to the source at these layer widths (tiles at 1:1 and export)', () {
    test('the scale is computed in Dart: exactly 2^-m for level m of the source, where a·rcp(b) is not at these widths', () {
      double f32(double v) => (Float32List(1)..[0] = v)[0];
      for (final w in const [6048, 4024, 7952]) {
        // Float32 model of the GPU: correctly rounded reciprocal, then multiplied.
        expect(f32(w * f32(1 / w)), isNot(1.0), reason: '$w: w·(1 / w) is not 1 at this width');
        for (final (sw, sh) in [(w, 520), (520, w), (w + 1, 521), (w - 1, 519)]) {
          final info = sourceOf(sw, sh);
          for (var m = 0; m <= 4; m++) {
            final (sx, sy) = warpSourceScale(DocRenderExecutor.levelFrame(info, m));
            expect(sx, 1 / (1 << m), reason: 'of $sw × $sh, level $m, x');
            expect(sy, 1 / (1 << m), reason: 'of $sw × $sh, level $m, y');
          }
        }
      }
      // A layer that is not a source level (the frame of a coverage): the correctly rounded
      // quotient of two float32 numbers.
      const cov = RasterFrame(ui.Rect.fromLTWH(-37.5, 12.25, 6048.5, 4024.75), 1513, 1007);
      final (cx, cy) = warpSourceScale(cov);
      expect(cx, f32(f32(1513) / f32(6048.5)));
      expect(cy, f32(f32(1007) / f32(4024.75)));
    });

    /// Black and white checkerboard: every pixel differs by 255 from its four neighbors.
    Future<ui.Image> checker(int w, int h) {
      final px = Uint8List(w * h * 4);
      for (var y = 0; y < h; y++) {
        for (var x = 0; x < w; x++) {
          final v = ((x ^ y) & 1) == 0 ? 0 : 255;
          final i = (y * w + x) * 4;
          px[i] = v;
          px[i + 1] = v;
          px[i + 2] = v;
          px[i + 3] = 255;
        }
      }
      final c = Completer<ui.Image>();
      ui.decodeImageFromPixels(px, w, h, ui.PixelFormat.rgba8888, c.complete);
      return c.future;
    }

    // Three widths affected by a·rcp(b), each once as width and once as height. The other side of
    // 520 gives two rows of tiles without much memory.
    for (final (w, h) in const [(6048, 520), (4024, 520), (7952, 520), (520, 6048), (520, 4024), (520, 7952)]) {
      test('$w × $h', () async {
        final image = await checker(w, h);
        addTearDown(image.dispose);
        final src = await _bytes(image);
        final info = sourceOf(w, h);
        final source = CanonicalSource(image, info);
        final doc = EditDocument(source: info);
        // An unedited document runs only the warp pass.
        final manifest = DocRenderExecutor.plan(doc, DocPurpose.viewport, outputLod: 0);
        expect(manifest.nodes.map((n) => n.kind), contains(DocNodeKind.geometryWarp));

        // Tiles at 1:1, as seen when zoomed in that far.
        final layer = DocRenderExecutor.outputLayer(doc, DocPurpose.viewport, 0);
        final tiles = <TileId, ui.Image>{};
        final ex = DocRenderExecutor(shaders);
        await ex.renderTiles(request(doc, source), layer.tiles, (id, img) => tiles[id] = img);
        expect(ex.debugRunsOf(DocNodeKind.geometryWarp), tiles.length, reason: 'every tile runs the warp once and is not skipped as an identity');
        var bad = 0;
        (int, int, int, int)? first;
        for (final e in tiles.entries) {
          final r = layer.rectOf(e.key);
          final t = await _bytes(e.value);
          e.value.dispose();
          for (var y = 0; y < r.height; y++) {
            for (var x = 0; x < r.width; x++) {
              final a = ((r.top + y) * w + r.left + x) * 4, b = (y * r.width + x) * 4;
              if (src[a] != t[b] || src[a + 1] != t[b + 1] || src[a + 2] != t[b + 2]) {
                bad++;
                first ??= (r.left + x, r.top + y, src[a], t[b]);
              }
            }
          }
        }
        expect(bad, 0, reason: '$bad pixels of the 1:1 tiles differ from the source; first: $first (x, y, source, render)');

        // Export, block by block.
        final out = await Exporter.renderPixels(shaders: shaders, document: doc, source: source);
        try {
          final px = out.pixels.bytes;
          var diff = 0;
          for (var i = 0; i < src.length; i += 4) {
            if (src[i] != px[i] || src[i + 1] != px[i + 1] || src[i + 2] != px[i + 2]) diff++;
          }
          expect(diff, 0, reason: '$diff pixels of the export differ from the source');
        } finally {
          out.pixels.dispose();
        }
      });
    }
  });

  test('downsampling: values on a level stay, others take one of the two adjacent levels, the upper one with a share close to the fraction; dither is uncorrelated', () async {
    const w = 512, h = 384;
    final rnd = math.Random(11);
    final px = Uint8List(w * h * 4);
    for (var i = 0; i < w * h; i++) {
      // Narrow range of values, so that means of four have every possible fraction.
      for (var c = 0; c < 3; c++) {
        px[i * 4 + c] = 100 + rnd.nextInt(6);
      }
      px[i * 4 + 3] = 255;
    }
    final image = await _image(px, w, h);
    addTearDown(image.dispose);
    final half = await pyramidDown(shaders, image);
    addTearDown(half.dispose);
    final out = await _bytes(half);
    const hw = w ~/ 2, hh = h ~/ 2;
    // Counts per fraction (0, ¼, ½, ¾).
    final total = List.filled(4, 0), up = List.filled(4, 0);
    final decisions = [for (var c = 0; c < 3; c++) Float64List(hw * hh)];
    final isHalf = Uint8List(hw * hh * 3);
    for (var y = 0; y < hh; y++) {
      for (var x = 0; x < hw; x++) {
        for (var c = 0; c < 3; c++) {
          var sum = 0;
          for (final (dx, dy) in const [(0, 0), (1, 0), (0, 1), (1, 1)]) {
            sum += px[((2 * y + dy) * w + 2 * x + dx) * 4 + c];
          }
          final lo = sum ~/ 4, frac = sum % 4;
          final q = out[(y * hw + x) * 4 + c];
          expect(q == lo || (frac != 0 && q == lo + 1), isTrue, reason: '($x, $y) channel $c: mean ${sum / 4}, got $q');
          total[frac]++;
          if (q == lo + 1) up[frac]++;
          decisions[c][y * hw + x] = (q - lo).toDouble();
          if (frac == 2) isHalf[(y * hw + x) * 3 + c] = 1;
        }
      }
    }
    expect(up[0], 0, reason: 'values exactly on a level do not move');
    // Uniform dither of ±(0.5 − 1/64) level: the upper level has the probability (f − 1/64) / (1 −
    // 1/32).
    for (var f = 1; f < 4; f++) {
      final p = up[f] / total[f], want = (f / 4 - 1 / 64) / (1 - 1 / 32);
      expect(total[f], greaterThan(20000));
      expect(p, closeTo(want, 0.012), reason: 'fraction ${f / 4}: ${up[f]} / ${total[f]}');
    }
    // Pixels with the fraction ½ round in the direction of the dither's sign. This must be
    // uncorrelated between neighboring pixels.
    List<double> pick(int c, int dx, int dy, {required bool shifted, int c2 = -1}) {
      final outv = <double>[];
      final cc = c2 < 0 ? c : c2;
      for (var y = 0; y < hh - dy; y++) {
        for (var x = 0; x < hw - dx; x++) {
          final a = y * hw + x, b = (y + dy) * hw + x + dx;
          if (isHalf[a * 3 + c] == 0 || isHalf[b * 3 + cc] == 0) continue;
          outv.add(shifted ? decisions[cc][b] : decisions[c][a]);
        }
      }
      return outv;
    }

    for (final (dx, dy) in const [(1, 0), (0, 1), (1, 1), (2, 0), (0, 2)]) {
      final r = _corr(pick(0, dx, dy, shifted: false), pick(0, dx, dy, shifted: true));
      expect(r.abs(), lessThan(0.05), reason: 'correlation between neighboring pixels ($dx, $dy): $r');
    }
    // The three channels share one dither value: two channels with the same fraction round in the
    // same direction.
    final a = pick(0, 0, 0, shifted: false, c2: 1), b = pick(0, 0, 0, shifted: true, c2: 1);
    expect(a.length, greaterThan(2000));
    expect(a, b, reason: 'R and G of one pixel, both with the fraction ½, should round in the same direction');

    // Without dither: round half up.
    debugDisableDither = true;
    final plain = await pyramidDown(shaders, image);
    addTearDown(plain.dispose);
    final pb = await _bytes(plain);
    var maxDiff = 0;
    for (var i = 0; i < pb.length; i++) {
      maxDiff = math.max(maxDiff, (pb[i] - out[i]).abs());
    }
    expect(maxDiff, 1, reason: 'every pixel is within 1 level of plain rounding');
  });

  test('develop: flat patches with exposure have only two adjacent levels, a mean close to the true value and are within 1 level of the undithered result; the last pass does not dither', () async {
    const cell = 64, nx = 6, ny = 4, w = cell * nx, h = cell * ny;
    final rnd = math.Random(5);
    final colors = [
      for (var i = 0; i < nx * ny; i++) [20 + rnd.nextInt(150), 20 + rnd.nextInt(150), 20 + rnd.nextInt(150)],
    ];
    final px = Uint8List(w * h * 4);
    for (var y = 0; y < h; y++) {
      for (var x = 0; x < w; x++) {
        final col = colors[(y ~/ cell) * nx + x ~/ cell];
        final o = (y * w + x) * 4;
        px[o] = col[0];
        px[o + 1] = col[1];
        px[o + 2] = col[2];
        px[o + 3] = 255;
      }
    }
    final image = await _image(px, w, h);
    addTearDown(image.dispose);
    final source = CanonicalSource(image, sourceOf(w, h));
    // An active local adjustment whose coverage is 0 in the whole picture (the gradient lies 4000
    // px to the right). It changes no pixel and only makes sure that develop is not the last pass.
    final far = localOf('l_far', [
      const LinearGradientComponent(id: NodeId('c_far'), start: Vec2(w + 4000.0, 0), end: Vec2(w + 5000.0, 0)),
    ], {'exposure': 0.5});
    for (final ev in [0.37, -0.8, 1.6]) {
      final last = sampleDocs(w, h)['neutral']!.copyWith(develop: DevelopParams(exposure: ev));
      expect((await whole(last, source)).$1, (await whole(last, source, dither: false)).$1,
          reason: 'exposure $ev: develop does not dither when it is the last pass');
      final doc = last.copyWith(locals: [far]);
      final on = (await whole(doc, source)).$1;
      final off = (await whole(doc, source, dither: false)).$1;
      expect(off, (await whole(last, source, dither: false)).$1, reason: 'that local adjustment changes no pixel');
      var maxDiff = 0;
      for (var i = 0; i < on.length; i++) {
        maxDiff = math.max(maxDiff, (on[i] - off[i]).abs());
      }
      expect(maxDiff, 1, reason: 'exposure $ev: every pixel is within 1 level of plain rounding');
      var worst = 0.0;
      for (var b = 0; b < nx * ny; b++) {
        for (var c = 0; c < 3; c++) {
          // True value: sRGB → linear → times 2^EV → clamp → encode. The other develop steps are
          // neutral.
          final t = 255 * _linearToSrgb((_srgbToLinear(colors[b][c] / 255) * math.pow(2, ev)).clamp(0.0, 1.0));
          var sum = 0, lo = 255, hi = 0;
          for (var y = 0; y < cell; y++) {
            for (var x = 0; x < cell; x++) {
              final v = on[(((b ~/ nx) * cell + y) * w + (b % nx) * cell + x) * 4 + c];
              sum += v;
              lo = math.min(lo, v);
              hi = math.max(hi, v);
            }
          }
          expect(hi - lo, lessThanOrEqualTo(1), reason: 'exposure $ev patch $b channel $c: $lo..$hi');
          expect(lo, greaterThanOrEqualTo((t - 0.02).floor()));
          expect(hi, lessThanOrEqualTo((t + 0.02).ceil()));
          final mean = sum / (cell * cell);
          worst = math.max(worst, (mean - t).abs());
        }
      }
      // Mean of 4096 pixels: sampling error ≤ 0.008 level, bias from the margin of the dither ≤
      // 0.016 level.
      expect(worst, lessThan(0.06), reason: 'exposure $ev: patch means differ from the true value by up to $worst levels');
    }
  });

  group('banding: smooth gradient + low noise → denoise → +2 EV', () {
    const w = 1024, h = 128;

    /// Sky-like gradient that changes by 12 levels over 1024 px (about 85 px per level), with
    /// independent noise of standard deviation 0.7 levels per channel.
    Future<ui.Image> sky() {
      final rnd = math.Random(21);
      double gauss() {
        var t = 0.0;
        for (var i = 0; i < 12; i++) {
          t += rnd.nextDouble();
        }
        return t - 6;
      }

      final px = Uint8List(w * h * 4);
      for (var y = 0; y < h; y++) {
        for (var x = 0; x < w; x++) {
          final g = 30 + 12.0 * x / w + 1.5 * y / h;
          final o = (y * w + x) * 4;
          px[o] = (g - 8 + 0.7 * gauss()).round().clamp(0, 255);
          px[o + 1] = (g + 0.7 * gauss()).round().clamp(0, 255);
          px[o + 2] = (g + 14 + 0.7 * gauss()).round().clamp(0, 255);
          px[o + 3] = 255;
        }
      }
      return _image(px, w, h);
    }

    /// Measures the green channel: the RMS residual of 16×16 block means from their quadratic trend
    /// (fitted per row of blocks), the largest difference between neighboring block means (the
    /// height of a step; a smooth gradient has only its slope), and the longest run of equal values
    /// in the middle row.
    ({double rms, double step, int run}) banding(Uint8List bytes) {
      const b = 16;
      final bw = w ~/ b, bh = h ~/ b;
      var sq = 0.0, n = 0, step = 0.0;
      for (var by = 0; by < bh; by++) {
        final m = Float64List(bw);
        for (var bx = 0; bx < bw; bx++) {
          var s = 0;
          for (var y = 0; y < b; y++) {
            for (var x = 0; x < b; x++) {
              s += bytes[((by * b + y) * w + bx * b + x) * 4 + 1];
            }
          }
          m[bx] = s / (b * b);
        }
        // Quadratic least squares, with x normalized to [−1, 1].
        var s0 = 0.0, s1 = 0.0, s2 = 0.0, s3 = 0.0, s4 = 0.0, t0 = 0.0, t1 = 0.0, t2 = 0.0;
        for (var i = 0; i < bw; i++) {
          final x = 2 * i / (bw - 1) - 1;
          s0 += 1;
          s1 += x;
          s2 += x * x;
          s3 += x * x * x;
          s4 += x * x * x * x;
          t0 += m[i];
          t1 += m[i] * x;
          t2 += m[i] * x * x;
        }
        // Solve the 3×3 normal equations with Cramer's rule.
        double det(double a, double b, double c, double d, double e, double f, double g, double h, double i) =>
            a * (e * i - f * h) - b * (d * i - f * g) + c * (d * h - e * g);
        final d0 = det(s0, s1, s2, s1, s2, s3, s2, s3, s4);
        final c0 = det(t0, s1, s2, t1, s2, s3, t2, s3, s4) / d0;
        final c1 = det(s0, t0, s2, s1, t1, s3, s2, t2, s4) / d0;
        final c2 = det(s0, s1, t0, s1, s2, t1, s2, s3, t2) / d0;
        // Drop 2 blocks at both ends, where denoise clamps at the image edge.
        for (var i = 2; i < bw - 2; i++) {
          final x = 2 * i / (bw - 1) - 1;
          final r = m[i] - (c0 + c1 * x + c2 * x * x);
          sq += r * r;
          n++;
          if (i + 1 < bw - 2) step = math.max(step, (m[i + 1] - m[i]).abs());
        }
      }
      var run = 1, best = 1;
      const row = h ~/ 2;
      for (var x = 1; x < w; x++) {
        final same = bytes[(row * w + x) * 4 + 1] == bytes[(row * w + x - 1) * 4 + 1];
        run = same ? run + 1 : 1;
        best = math.max(best, run);
      }
      return (rms: math.sqrt(sq / n), step: step, run: best);
    }

    test('steps without dither, a smooth trend with it', () async {
      final image = await sky();
      addTearDown(image.dispose);
      final source = CanonicalSource(image, sourceOf(w, h));
      final doc = sampleDocs(w, h)['neutral']!.copyWith(
        develop: const DevelopParams(denoiseLuma: 100, denoiseColor: 100, exposure: 2),
      );
      final on = banding((await whole(doc, source)).$1);
      final off = banding((await whole(doc, source, dither: false)).$1);
      // For comparison, dither every pass, including develop, which as the last pass normally
      // rounds.
      debugDitherLastPass = true;
      addTearDown(() => debugDitherLastPass = false);
      final every = banding((await whole(doc, source)).$1);
      debugDitherLastPass = false;
      String f(({double rms, double step, int run}) s) =>
          'residual ${s.rms.toStringAsFixed(3)} levels, largest step ${s.step.toStringAsFixed(2)} levels, longest run ${s.run} px';
      // ignore: avoid_print
      print('banding: without dither ${f(off)}; with dither ${f(on)}; every pass dithered ${f(every)}');
      expect(off.rms, greaterThan(0.3), reason: 'there should be steps without dither, otherwise this measures nothing');
      expect(off.step, greaterThan(1.0));
      expect(off.run, greaterThan(24));
      // No steps left: neighboring block means differ by the slope (0.33 levels per block here)
      // plus some ripple, and long runs of equal values are broken up.
      expect(on.step, lessThan(off.step * 0.6));
      expect(on.run, lessThan(off.run ~/ 2));
      // The last quantization rounds and leaves a gentle ripple below half a level, smaller than
      // the steps. It is absent when every pass dithers.
      expect(on.rms, lessThan(off.rms * 0.75));
      expect(every.rms, lessThan(off.rms * 0.5));
    });
  });

  group('bit for bit', () {
    const w = 640, h = 448;
    late ui.Image image;
    late CanonicalSource source;
    late EditDocument doc;

    setUpAll(() async {
      image = await photoLikeSource(w, h, sensorNoise: 2);
      source = CanonicalSource(image, sourceOf(w, h));
      final cx = w / 2, cy = h / 2;
      // Every dithered pass occurs: denoise, geometry with interpolation, develop and two local
      // adjustments.
      doc = sampleDocs(w, h)['neutral']!.copyWith(
        develop: const DevelopParams(denoiseLuma: 70, denoiseColor: 50, exposure: 1.2, contrast: 15),
        geometry: const DocumentGeometry(
          orient: OrientGeometry(straighten: 2.5),
          crop: CropBox(x: 0.05, y: 0.06, width: 0.9, height: 0.88),
        ),
        locals: [
          localOf('l_a', [
            LinearGradientComponent(id: const NodeId('c_a'), start: Vec2(cx, h * 0.1), end: Vec2(cx + 30, h * 0.7)),
          ], {'exposure': 0.9}),
          localOf('l_b', [
            BrushComponent(
              id: const NodeId('c_b'),
              strokes: [
                strokeOf('s1', [Vec2(cx - 180, cy - 40), Vec2(cx + 150, cy + 60)], radius: 60, hardness: 0.3),
              ],
            ),
          ], {'exposure': -0.7, 'saturation': 30}),
        ],
      );
    });
    tearDownAll(() => image.dispose());

    Future<Map<TileId, Uint8List>> tiles(DocRenderExecutor ex, EditDocument d, {DocPurpose purpose = DocPurpose.viewport}) async {
      final layer = DocRenderExecutor.outputLayer(d, purpose, 0);
      final images = <TileId, ui.Image>{};
      try {
        await ex.renderTiles(request(d, source, purpose: purpose), layer.tiles, (id, img) => images[id] = img);
        return {for (final e in images.entries) e.key: await _bytes(e.value)};
      } finally {
        for (final img in images.values) {
          img.dispose();
        }
      }
    }

    int differing((Uint8List, int, int) whole, TileLayer layer, Map<TileId, Uint8List> t) {
      final (wb, ww, _) = whole;
      var n = 0;
      for (final e in t.entries) {
        final r = layer.rectOf(e.key);
        for (var y = 0; y < r.height; y++) {
          for (var x = 0; x < r.width; x++) {
            final a = ((r.top + y) * ww + r.left + x) * 4, b = (y * r.width + x) * 4;
            for (var c = 0; c < 4; c++) {
              if (wb[a + c] != e.value[b + c]) {
                n++;
                break;
              }
            }
          }
        }
      }
      return n;
    }

    test('tiles match the whole image (two tile sizes), two renders are equal, and dither has an effect', () async {
      final first = await whole(doc, source);
      final second = await whole(doc, source);
      expect(second.$1, first.$1, reason: 'two renders of the same document');
      final off = await whole(doc, source, dither: false);
      var changed = 0;
      for (var i = 0; i < first.$1.length; i++) {
        if (first.$1[i] != off.$1[i]) changed++;
      }
      expect(changed, greaterThan(first.$1.length ~/ 20), reason: 'with and without dither should differ, otherwise the comparisons below do not cover it');
      for (final edge in [96, 160]) {
        TileLayer.debugTileEdge = edge;
        TileLayer.debugSingleTileMaxEdge = edge;
        final layer = DocRenderExecutor.outputLayer(doc, DocPurpose.viewport, 0);
        expect(layer.tiles.length, greaterThan(6));
        final t = await tiles(DocRenderExecutor(shaders), doc);
        expect(differing(first, layer, t), 0, reason: 'tile edge $edge');
      }
    });

    test('cached matches cold: tiles drawn from the cache after changing the exposure and back are bit-identical to cold ones', () async {
      TileLayer.debugTileEdge = 128;
      TileLayer.debugSingleTileMaxEdge = 128;
      final cache = TileCache(budgetBytes: 256 << 20);
      addTearDown(cache.clear);
      final ex = DocRenderExecutor(shaders, cache: cache);
      final layer = DocRenderExecutor.outputLayer(doc, DocPurpose.viewport, 0);
      await tiles(ex, doc);
      final other = doc.copyWith(develop: doc.develop.copyWith(exposure: 0.3));
      final warm = await tiles(ex, other); // warp results and masks come from the cache
      final cold = await whole(other, source);
      expect(differing(cold, layer, warm), 0);
      final back = await tiles(ex, doc);
      expect(differing(await whole(doc, source), layer, back), 0);
    });

    test('blocks of the export match the tiles of the viewport on the same level', () async {
      TileLayer.debugTileEdge = 128;
      TileLayer.debugSingleTileMaxEdge = 128;
      final layer = DocRenderExecutor.outputLayer(doc, DocPurpose.viewport, 0);
      final view = await whole(doc, source);
      final ex = DocRenderExecutor(shaders);
      final rects = [
        const TileRect(0, 0, 200, 150),
        TileRect(200, 0, layer.bounds.width, 150),
        TileRect(0, 150, layer.bounds.width, layer.bounds.height),
      ];
      final out = <TileRect, Uint8List>{};
      await ex.renderRegions(
        DocRenderRequest(document: doc, purpose: DocPurpose.export, source: source),
        [rects.sublist(0, 2), rects.sublist(2)],
        (rect, img) async => out[rect] = await _bytes(img),
      );
      expect(out.length, rects.length);
      for (final r in rects) {
        final block = out[r]!;
        for (var y = 0; y < r.height; y++) {
          for (var x = 0; x < r.width; x++) {
            final a = ((r.top + y) * view.$2 + r.left + x) * 4, b = (y * r.width + x) * 4;
            for (var c = 0; c < 4; c++) {
              if (view.$1[a + c] != block[b + c]) {
                fail('block $r at ($x, $y): viewport ${view.$1.sublist(a, a + 4)}, export ${block.sublist(b, b + 4)}');
              }
            }
          }
        }
      }
    });
  });

  test('history restore in the chain of local adjustments: develop dithers before it, it dithers when another one follows and not when it is last, and the salt follows the index in the chain', () async {
    const w = 256, h = 192;
    final image = await photoLikeSource(w, h);
    addTearDown(image.dispose);
    final source = CanonicalSource(image, sourceOf(w, h));
    const snapId = NodeId('h_d');
    // Components whose mask is 0 everywhere (the gradient lies to the right of the picture) or 1
    // everywhere (to the left).
    LinearGradientComponent zero(String id) =>
        LinearGradientComponent(id: NodeId(id), start: const Vec2(w + 4000.0, 0), end: const Vec2(w + 5000.0, 0));
    LinearGradientComponent one(String id) =>
        LinearGradientComponent(id: NodeId(id), start: const Vec2(-600, 0), end: const Vec2(-300, 0));
    LocalAdjustment far(String id) => localOf(id, [zero('c_$id')], {'exposure': 0.5});
    LocalAdjustment restore(String id, MaskComponent c, {double amount = 1}) =>
        LocalAdjustment(id: NodeId(id), amount: amount, components: [c], effect: const HistoryRestoreEffect(snapId));
    EditDocument doc(List<LocalAdjustment> locals) => EditDocument(
      source: sourceOf(w, h),
      develop: const DevelopParams(exposure: 0.37),
      locals: locals,
      snapshots: {
        snapId: HistorySnapshot(
          label: 'd',
          at: DateTime.utc(2026, 2, 1),
          fromRevision: 1,
          develop: const DevelopParams(exposure: 1.1, saturation: 30),
        ),
      },
    );

    // Dithered output of develop: a parametric local adjustment that changes no pixel follows.
    final developed = (await whole(doc([far('l_f')]), source)).$1;
    expect(developed, isNot((await whole(doc(const []), source)).$1), reason: 'develop dithers when it is not the last pass');
    expect((await whole(doc([restore('l_h', zero('c_z'))]), source)).$1, developed, reason: 'develop also dithers when the chain has only a history restore');

    final sub = doc(const []).snapshotDocumentWithLocals(snapId)!;
    final r = await DocRenderExecutor(shaders).render(request(sub, source, purpose: DocPurpose.historyRestoreSource));
    final snap = await _bytes(r.image);
    r.dispose();

    /// Largest distance in levels from the unrounded mix(develop output, snapshot, 0.3).
    double worst(Uint8List out) {
      var m = 0.0;
      for (var i = 0; i < out.length; i += 4) {
        for (var c = 0; c < 3; c++) {
          m = math.max(m, (out[i + c] - (0.7 * developed[i + c] + 0.3 * snap[i + c])).abs());
        }
      }
      return m;
    }

    final last = (await whole(doc([restore('l_h', one('c_o'), amount: 0.3)]), source)).$1;
    expect(worst(last), lessThanOrEqualTo(0.5 + 0.13), reason: 'the last pass does not dither: plain rounding');
    final mid = (await whole(doc([restore('l_h', one('c_o'), amount: 0.3), far('l_f')]), source)).$1;
    expect(worst(mid), inExclusiveRange(0.5 + 0.13, 1.0), reason: 'another local adjustment follows: dithered');
    final second = (await whole(doc([far('l_f0'), restore('l_h', one('c_o'), amount: 0.3), far('l_f')]), source)).$1;
    expect(worst(second), inExclusiveRange(0.5 + 0.13, 1.0));
    expect(second, isNot(mid), reason: 'as the second in the chain it uses another salt');

    // The index of a parametric local adjustment after it counts it too: bit-identical to having a
    // parametric one in its place.
    final everywhere = localOf('l_p', [one('c_p')], {'exposure': 0.5});
    final afterRestore = (await whole(doc([restore('l_h', zero('c_z')), everywhere, far('l_f')]), source)).$1;
    final afterParams = (await whole(doc([far('l_f0'), everywhere, far('l_f')]), source)).$1;
    expect(afterRestore, afterParams);
  });

  test('the switches are part of the keys: they differ with and without dither', () async {
    const w = 384, h = 256;
    final image = await photoLikeSource(w, h);
    addTearDown(image.dispose);
    final doc = sampleDocs(w, h)['develop']!;
    final ex = DocRenderExecutor(shaders);
    Map<String, int> keys(CanonicalSource s) => ex.debugKeys(request(doc, s));
    final source = CanonicalSource(image, sourceOf(w, h));
    final on = keys(source);
    debugDisableDither = true;
    final off = keys(source);
    debugDisableDither = false;
    expect(on.keys, off.keys);
    for (final k in on.keys) {
      expect(on[k], isNot(off[k]), reason: k);
    }
    expect(keys(source), on);
  });
}
