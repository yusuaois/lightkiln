// Contract: geometry_warp.frag ≡ GeometryChain.
//
// 1. A debug mode outputs the C coordinates that the shader computes (16-bit fixed point, 1/128
//    px). They are compared pixel by pixel with toCanonical in Dart, the exact inverse (Newton with
//    bisection as a fallback): 64 combinations of orientation, flip, straighten and crop × 5 lenses
//    × 2 perspectives, all at LOD 0 and samples at LOD 1 and 2. They may differ by 0.01 px and must
//    agree on which pixels have a preimage. This test determines the number of Newton steps
//    (kWarpNewtonIterations).
// 2. Where strong barrel distortion (k1 = −0.3) leaves no preimage, shader and Dart agree. An image
//    stays opaque there and is clamped radially to the fold; coverage is 0.
// 3. Images are sampled bilinearly like FilterQuality.low: positions read back from a coordinate
//    image match Dart within 0.6 px (8-bit rounding). Outside the source the edge is shown.
// 4. The crop is rounded only at L0: the offset at LOD k is the whole L0 offset / 2^k.

import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/geometry/geometry_chain.dart';
import 'package:lightkiln/core/geometry/raster_frame.dart';
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:lightkiln/core/models/geometry_adapter.dart';
import 'package:lightkiln/core/models/lens_correction_params.dart';
import 'package:lightkiln/core/models/perspective_params.dart';
import 'package:lightkiln/render/dither.dart';
import 'package:lightkiln/render/graph/shader_registry.dart';
import 'package:lightkiln/render/graph/v2/warp_pass.dart';

import '../helpers/render_helpers.dart';

const int kW = 240, kH = 160;

const lenses = <String, LensCorrectionParams>{
  'no lens': LensCorrectionParams(),
  'barrel': LensCorrectionParams(distortionEnabled: true, distortionK1: -0.08),
  'pincushion': LensCorrectionParams(distortionEnabled: true, distortionK1: 0.05),
  'mustache': LensCorrectionParams(
    distortionEnabled: true,
    distortionK1: -0.10,
    distortionK2: 0.12,
    opticalCenterX: 0.47,
    opticalCenterY: 0.53,
  ),
  'barrel off-center scale 0.93': LensCorrectionParams(
    distortionEnabled: true,
    distortionK1: -0.08,
    opticalCenterX: 0.47,
    opticalCenterY: 0.53,
    distortionScale: 0.93,
  ),
};

const perspectives = <String, PerspectiveParams>{
  'no perspective': PerspectiveParams(),
  'trapezoid': PerspectiveParams(topLeftX: 0.08, topRightX: -0.08),
};

List<OrientGeometry> orients() => [
  for (var q = 0; q < 4; q++)
    for (final fh in [false, true])
      for (final fv in [false, true])
        for (final st in [0.0, 7.5])
          OrientGeometry(quarterTurns: q, flipH: fh, flipV: fv, straighten: st),
];

/// An off-center crop with fractions: the whole L0 offset divided by 2^k is fractional.
const crops = [CropBox.full, CropBox(x: 0.1037, y: 0.0519, width: 0.8, height: 0.85)];

GeometryChain chainOf(LensCorrectionParams l, PerspectiveParams p, OrientGeometry o, CropBox c) =>
    GeometryChain.of(
      const SourceInfo(kW, kH),
      GeometryParams(lens: l.geometry, perspective: p.geometry, orient: o, crop: c),
    );

Future<ui.Image> blankSource() async {
  final px = Uint8List(kW * kH * 4)..fillRange(0, kW * kH * 4, 255);
  return imageFromRgba(px, kW, kH);
}

Future<ui.Image> imageFromRgba(Uint8List px, int w, int h) async {
  final buf = await ui.ImmutableBuffer.fromUint8List(px);
  final desc = ui.ImageDescriptor.raw(buf, width: w, height: h, pixelFormat: ui.PixelFormat.rgba8888);
  final codec = await desc.instantiateCodec();
  final frame = await codec.getNextFrame();
  codec.dispose();
  desc.dispose();
  buf.dispose();
  return frame.image;
}

Future<Uint8List> readRgba(ui.Image img) async {
  final bd = await img.toByteData(format: ui.ImageByteFormat.rawRgba);
  return bd!.buffer.asUint8List();
}

const _srcFrame = RasterFrame(ui.Rect.fromLTWH(0, 0, kW * 1.0, kH * 1.0), kW, kH);

/// C coordinates computed by the shader, one per output LOD pixel. Null has no preimage.
Future<(int, int, List<Vec2?>)> gpuCanonical(
  ShaderRegistry shaders,
  GeometryChain chain,
  ui.Image source,
  int lod,
) async {
  final xs = await runGeometryWarp(
    shaders: shaders,
    chain: chain,
    outputLod: lod,
    input: source,
    inputLayer: _srcFrame,
    mode: WarpMode.debugX,
  );
  final ys = await runGeometryWarp(
    shaders: shaders,
    chain: chain,
    outputLod: lod,
    input: source,
    inputLayer: _srcFrame,
    mode: WarpMode.debugY,
  );
  final w = xs.width, h = xs.height;
  final a = await readRgba(xs), b = await readRgba(ys);
  xs.dispose();
  ys.dispose();
  final out = <Vec2?>[];
  for (var i = 0; i < w * h; i++) {
    final x = decodeWarpDebug(a[i * 4], a[i * 4 + 1], a[i * 4 + 2], a[i * 4 + 3]);
    final y = decodeWarpDebug(b[i * 4], b[i * 4 + 1], b[i * 4 + 2], b[i * 4 + 3]);
    out.add(x == null || y == null ? null : Vec2(x, y));
  }
  return (w, h, out);
}

/// Radius in lens-corrected space computed in Dart, without the scale of the distortion. Compared
/// with the fold (fAtMono of the polynomial) to see how close a point is to it.
double rOutOf(GeometryChain chain, Vec2 o) {
  final x = chain.map(o, from: GeoSpace.output, to: GeoSpace.lensCorrected);
  if (x == null) return double.nan;
  return (x - chain.lens.center).length / chain.lens.radius / chain.lens.scale;
}

void main() {
  late ShaderRegistry shaders;
  late ui.Image blank;

  setUpAll(() async {
    shaders = await loadShaderRegistry();
    blank = await blankSource();
  });

  tearDownAll(() => blank.dispose());

  Future<(double, int, int)> compare(GeometryChain chain, int lod, {int stride = 1}) async {
    final (w, h, gpu) = await gpuCanonical(shaders, chain, blank, lod);
    final g = chain.warpGeometry(outputLod: lod);
    expect((w, h), (g.outputSize.width, g.outputSize.height));
    final s = g.lodScale;
    var maxErr = 0.0, compared = 0, nullMismatch = 0;
    for (var j = 0; j < h; j += stride) {
      for (var i = 0; i < w; i += stride) {
        final o = Vec2((i + 0.5) * s, (j + 0.5) * s);
        final want = chain.toCanonical(o);
        final got = gpu[j * w + i];
        if ((want == null) != (got == null)) {
          // Exactly on the fold or horizon, float32 and double may disagree.
          final r = rOutOf(chain, o);
          final edge = !chain.lens.isIdentity && (r - chain.lens.poly.fAtMono).abs() < 1e-4;
          if (!edge) nullMismatch++;
          continue;
        }
        if (want == null) continue;
        maxErr = math.max(maxErr, (want - got!).length);
        compared++;
      }
    }
    return (maxErr, compared, nullMismatch);
  }

  group('C coordinates of the shader ≡ GeometryChain.toCanonical', () {
    for (final le in lenses.entries) {
      for (final pe in perspectives.entries) {
        test('${le.key} × ${pe.key}: 64 orientations, flips and straighten angles × 2 crops, LOD 0', () async {
          var worst = 0.0;
          for (final o in orients()) {
            for (final c in crops) {
              final chain = chainOf(le.value, pe.value, o, c);
              final (err, n, bad) = await compare(chain, 0, stride: 2);
              expect(bad, 0, reason: '$o $c: $bad points disagree with Dart on having a preimage');
              expect(n, greaterThan(0));
              worst = math.max(worst, err);
            }
          }
          expect(worst, lessThanOrEqualTo(0.01), reason: 'largest deviation $worst px');
        }, timeout: const Timeout(Duration(minutes: 5)));
      }
    }

    test('LOD 1 and 2, including a fractional crop', () async {
      var worst = 0.0;
      for (final le in lenses.values) {
        for (final pe in perspectives.values) {
          for (final o in [
            const OrientGeometry(),
            const OrientGeometry(quarterTurns: 1, flipH: true, straighten: 7.5),
            const OrientGeometry(quarterTurns: 3, flipV: true),
          ]) {
            for (final c in crops) {
              for (final lod in [1, 2]) {
                final (err, _, bad) = await compare(chainOf(le, pe, o, c), lod);
                expect(bad, 0);
                worst = math.max(worst, err);
              }
            }
          }
        }
      }
      expect(worst, lessThanOrEqualTo(0.01), reason: 'largest deviation $worst px');
    }, timeout: const Timeout(Duration(minutes: 5)));

    test('scale without distortion: the shader solves nothing, the scale is in the matrix', () async {
      const lens = LensCorrectionParams(distortionEnabled: true, distortionScale: 1.15, opticalCenterX: 0.44);
      var worst = 0.0;
      for (final pe in perspectives.values) {
        for (final o in [
          const OrientGeometry(),
          const OrientGeometry(quarterTurns: 1, flipH: true, straighten: 7.5),
          const OrientGeometry(quarterTurns: 2, flipV: true),
        ]) {
          for (final c in crops) {
            final chain = chainOf(lens, pe, o, c);
            expect(chain.warpGeometry(outputLod: 0).lensIdentity, isTrue);
            for (final lod in [0, 1]) {
              final (err, n, bad) = await compare(chain, lod);
              expect((bad, n > 0), (0, true));
              worst = math.max(worst, err);
            }
          }
        }
      }
      expect(worst, lessThanOrEqualTo(0.01), reason: 'largest deviation $worst px');
    });

    test('Newton steps of the lens inverse, same algorithm as the shader (WarpGeometry.canonicalOf), at 240×160, 24 MP and 61 MP', () {
      // Near the fold f′ → 0 and the inverse is ill-conditioned, so a deviation in C means nothing
      // there and the residual in output space is used instead. Points with f′(ρ) ≥ 0.05 may
      // deviate by 0.01 px in C. Every point with a preimage may have an output residual of 0.01
      // px.
      const configs = <String, LensGeometry>{
        'k1 = −0.3': LensGeometry(k1: -0.3),
        'k1 = −0.2': LensGeometry(k1: -0.2),
        'k1 = −0.15': LensGeometry(k1: -0.15),
        'k1 = −0.08': LensGeometry(k1: -0.08),
        'k1 = +0.05': LensGeometry(k1: 0.05),
        'k1 = +0.2': LensGeometry(k1: 0.2),
        'mustache, off-center': LensGeometry(k1: -0.10, k2: 0.12, centerX: 0.47, centerY: 0.53),
        'k1 = −0.08, scale 0.8': LensGeometry(k1: -0.08, scale: 0.8),
        'k1 = −0.2, scale 1.2': LensGeometry(k1: -0.2, scale: 1.2),
      };
      for (final e in configs.entries) {
        for (final (w, h) in [(240, 160), (6000, 4000), (9504, 6336)]) {
          final chain = GeometryChain.of(SourceInfo(w, h), GeometryParams(lens: e.value));
          final g = chain.warpGeometry(outputLod: 0);
          final poly = chain.lens.poly;
          var wellC = 0.0, resid = 0.0;
          final step = math.max(1, w ~/ 120);
          for (var j = 0; j < h; j += step) {
            for (var i = 0; i < w; i += step) {
              final q = Vec2(i + 0.5, j + 0.5);
              final want = chain.toCanonical(q);
              final got = g.canonicalOf(q);
              if (want == null || got == null) {
                final r = rOutOf(chain, q);
                if ((r - poly.fAtMono).abs() > 1e-6) {
                  expect(got == null, want == null, reason: '${e.key} ${w}x$h $q');
                }
                continue;
              }
              resid = math.max(resid, (chain.toOutput(got)! - q).length);
              final rho = (want - chain.lens.center).length / chain.lens.radius;
              if (poly.df(rho) >= 0.05) wellC = math.max(wellC, (want - got).length);
            }
          }
          expect(wellC, lessThanOrEqualTo(0.01), reason: '${e.key} ${w}x$h: off by $wellC px in C');
          expect(resid, lessThanOrEqualTo(0.01), reason: '${e.key} ${w}x$h: output residual $resid px');
        }
      }
    });
  });

  group('area without a preimage (strong barrel, k1 = −0.3)', () {
    for (final scale in [1.0, 0.85]) {
      final chain = chainOf(
        LensCorrectionParams(distortionEnabled: true, distortionK1: -0.3, distortionScale: scale),
        const PerspectiveParams(),
        const OrientGeometry(),
        CropBox.full,
      );

      test('scale $scale: shader and Dart agree on the area, the image is opaque and clamped radially to the fold, coverage is 0', () async {
        final (_, _, bad) = await compare(chain, 0);
        expect(bad, 0);
        // Positions are encoded as pixel values (1 level = 1 px) and read back to check where the
        // image is sampled. The dither would add ±1 level, so it is off.
        debugDisableDither = true;
        addTearDown(() => debugDisableDither = false);

        // Coordinate image: R = x, G = y (pixel index), B = 255.
        final px = Uint8List(kW * kH * 4);
        for (var y = 0; y < kH; y++) {
          for (var x = 0; x < kW; x++) {
            final i = (y * kW + x) * 4;
            px[i] = x;
            px[i + 1] = y;
            px[i + 2] = 255;
            px[i + 3] = 255;
          }
        }
        final coord = await imageFromRgba(px, kW, kH);
        final img = await runGeometryWarp(
          shaders: shaders,
          chain: chain,
          outputLod: 0,
          input: coord,
          inputLayer: _srcFrame,
        );
        final cov = await runGeometryWarp(
          shaders: shaders,
          chain: chain,
          outputLod: 0,
          input: blank,
          inputLayer: _srcFrame,
          mode: WarpMode.coverage,
        );
        final a = await readRgba(img), c = await readRgba(cov);
        img.dispose();
        cov.dispose();
        coord.dispose();

        final lens = chain.lens;
        var noPreimage = 0, worst = 0.0;
        for (var j = 0; j < kH; j++) {
          for (var i = 0; i < kW; i++) {
            final q = Vec2(i + 0.5, j + 0.5);
            final k = (j * kW + i) * 4;
            expect(a[k + 3], 255, reason: 'an image is opaque everywhere');
            if (chain.toCanonical(q) != null) {
              expect(c[k + 3], 255, reason: 'where there is a preimage, coverage is the 1 of the white source');
              continue;
            }
            final r = rOutOf(chain, q);
            if ((r - lens.poly.fAtMono).abs() < 1e-3) continue;
            noPreimage++;
            expect(c[k + 3], 0, reason: 'where there is none, coverage is 0');
            // Clamp radially to the fold: the point at rMono in the same direction, then clamp to
            // the source.
            final d = q - lens.center;
            final cl = lens.center + d * (lens.poly.rMono / (d.length / lens.radius));
            final ex = cl.x.clamp(0.0, kW.toDouble()), ey = cl.y.clamp(0.0, kH.toDouble());
            // The value is the pixel index, which bilinear sampling turns into about position −
            // 0.5, clamped to [0, W−1].
            final wantR = (ex - 0.5).clamp(0.0, kW - 1.0), wantG = (ey - 0.5).clamp(0.0, kH - 1.0);
            worst = math.max(worst, math.max((a[k] - wantR).abs(), (a[k + 1] - wantG).abs()));
          }
        }
        expect(noPreimage, greaterThan(1000), reason: 'k1 = −0.3 should leave a large area without a preimage at 240×160');
        expect(worst, lessThanOrEqualTo(0.6), reason: 'the radial clamp is off by $worst px');
      });
    }
  });

  group('image mode: sampling and clamping', () {
    test('bilinear sampling positions match Dart, and the edge is shown outside the source', () async {
      // Positions are encoded as pixel values (1 level = 1 px), so the dither is off as in the
      // group above.
      debugDisableDither = true;
      addTearDown(() => debugDisableDither = false);
      final px = Uint8List(kW * kH * 4);
      for (var y = 0; y < kH; y++) {
        for (var x = 0; x < kW; x++) {
          final i = (y * kW + x) * 4;
          px[i] = x;
          px[i + 1] = y;
          px[i + 2] = 0;
          px[i + 3] = 255;
        }
      }
      final coord = await imageFromRgba(px, kW, kH);
      for (final le in lenses.values) {
        for (final pe in perspectives.values) {
          final chain = chainOf(le, pe, const OrientGeometry(quarterTurns: 1, straighten: 7.5), crops[1]);
          final img = await runGeometryWarp(
            shaders: shaders,
            chain: chain,
            outputLod: 0,
            input: coord,
            inputLayer: _srcFrame,
          );
          final a = await readRgba(img);
          final w = img.width, h = img.height;
          img.dispose();
          var worst = 0.0;
          for (var j = 0; j < h; j++) {
            for (var i = 0; i < w; i++) {
              final c = chain.toCanonical(Vec2(i + 0.5, j + 0.5));
              if (c == null) continue;
              final ex = c.x.clamp(0.0, kW.toDouble()), ey = c.y.clamp(0.0, kH.toDouble());
              final wantR = (ex - 0.5).clamp(0.0, kW - 1.0), wantG = (ey - 0.5).clamp(0.0, kH - 1.0);
              final k = (j * w + i) * 4;
              worst = math.max(worst, math.max((a[k] - wantR).abs(), (a[k + 1] - wantG).abs()));
            }
          }
          expect(worst, lessThanOrEqualTo(0.6), reason: '$le $pe: $worst');
        }
      }
      coord.dispose();
    });
  });

  group('the crop is rounded only at L0', () {
    test('the offset at LOD k is the whole L0 offset / 2^k, and at L0 without straightening pixel centers land on pixel centers', () {
      for (final o in [const OrientGeometry(), const OrientGeometry(quarterTurns: 1, flipH: true)]) {
        final chain = chainOf(const LensCorrectionParams(), const PerspectiveParams(), o, crops[1]);
        final off = chain.crop.offset;
        expect(off.x, off.x.roundToDouble());
        expect(off.y, off.y.roundToDouble());
        for (final lod in [0, 1, 2, 3]) {
          final g = chain.warpGeometry(outputLod: lod);
          final s = g.lodScale;
          // The LOD pixel center (i + 0.5) · 2^k maps to (i + 0.5) · 2^k + the whole offset in
          // oriented space.
          for (final q in [const Vec2(0.5, 0.5), const Vec2(7.5, 3.5)]) {
            final c = g.canonicalOf(q)!;
            final viaChain = chain.toCanonical(Vec2(q.x * s, q.y * s))!;
            expect((c - viaChain).length, lessThan(1e-9));
          }
          if (lod == 0) {
            final c = g.canonicalOf(const Vec2(10.5, 20.5))!;
            expect(c.x - 0.5, closeTo((c.x - 0.5).roundToDouble(), 1e-9));
            expect(c.y - 0.5, closeTo((c.y - 0.5).roundToDouble(), 1e-9));
          }
        }
      }
    });
  });
}
