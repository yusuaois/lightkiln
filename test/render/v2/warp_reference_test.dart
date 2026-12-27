// Sampling of `geometry_warp.frag` against a reference in Dart: the loop over uTaps points per axis
// (1 or 2) in the footprint of an output pixel, bilinear interpolation of each point on the input
// layer, and their mean. Also runs on devices (alignment group of the device suite).
//
// Other tests measure only positions or compare two renders on the same device. Some mobile GPU
// compilers silently miscompile a kind of valid loop, and a device that is wrong in the same way on
// both paths passes those.
//
// Uses the bindings of the app (`runGeometryWarp`) without dithering. The reference follows the
// shader statement by statement in double, with uniforms rounded to float32. The geometry is
// straighten + perspective without a lens, so the matrix has a third row and a division by w. The
// input has a random value per texel, so a wrong position, point count or weight gives many pixels
// that are off by tens of levels. Every case also computes a reference with the wrong point count
// and checks that it is clearly different.
// - Image mode: the shader quantizes to 8 bits, so the output is within 0.5 + [_eps] levels of the
//   reference before rounding.
// - Coverage mode: the GPU converts the float output to 8 bits, which may not round to nearest
//   exactly, so [_unormSlack] is added.
//
// Each case prints a line `WARPREF|{json}`.

import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/geometry/geometry_chain.dart';
import 'package:lightkiln/core/geometry/raster_frame.dart';
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:lightkiln/render/dither.dart';
import 'package:lightkiln/render/graph/shader_registry.dart';
import 'package:lightkiln/render/graph/v2/doc_executor.dart';
import 'package:lightkiln/render/graph/v2/warp_pass.dart';

import '../../helpers/render_helpers.dart';

/// Slack between float32 arithmetic and the double reference, in levels.
const double _eps = 0.02;

/// Slack around rounding boundaries when the GPU converts float output to 8 bits, in levels.
const double _unormSlack = 0.13;

double _f32(double v) => (Float32List(1)..[0] = v)[0];

Future<ui.Image> _toImage(Uint8List rgba, int w, int h) {
  final done = Completer<ui.Image>();
  ui.decodeImageFromPixels(rgba, w, h, ui.PixelFormat.rgba8888, done.complete);
  return done.future;
}

Future<Uint8List> _bytes(ui.Image image) async {
  final bd = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
  return bd!.buffer.asUint8List();
}

/// Dart version of `geometry_warp.frag` without lens, chromatic aberration and vignetting,
/// statement by statement. The input texture is the whole layer.
final class _WarpRef {
  final List<double> m;
  final double frameLeft, frameTop, scaleX, scaleY, clampW, clampH;
  final int texW, texH;
  final Uint8List tex;

  _WarpRef(WarpGeometry g, RasterFrame layer, this.tex, int srcW, int srcH)
    : m = [for (final v in g.toLensCorrected) _f32(v)],
      frameLeft = _f32(layer.extent.left),
      frameTop = _f32(layer.extent.top),
      scaleX = warpSourceScale(layer).$1,
      scaleY = warpSourceScale(layer).$2,
      clampW = srcW.toDouble(),
      clampH = srcH.toDouble(),
      texW = layer.width,
      texH = layer.height {
    expect(g.lensIdentity, isTrue);
  }

  double _t(int x, int y, int c) => tex[(y * texW + x) * 4 + c] / 255.0;

  /// Bilinear interpolation of channel [c] at C position ([cx], [cy]), like `sampleLayer`.
  double sample(double cx, double cy, int c) {
    final tw = math.max(texW, 1).toDouble(), th = math.max(texH, 1).toDouble();
    final px = ((cx - frameLeft) * scaleX).clamp(0.5, tw - 0.5), py = ((cy - frameTop) * scaleY).clamp(0.5, th - 0.5);
    final ux = px - 0.5, uy = py - 0.5;
    final x0 = ux.floor(), y0 = uy.floor();
    final fx = ux - x0, fy = uy - y0;
    final x1 = math.min(x0 + 1, texW - 1), y1 = math.min(y0 + 1, texH - 1);
    double mix(double a, double b, double t) => a + (b - a) * t;
    return mix(mix(_t(x0, y0, c), _t(x1, y0, c), fx), mix(_t(x0, y1, c), _t(x1, y1, c), fx), fy);
  }

  /// Value of channel [c] of output pixel ([x], [y]) before rounding, in 0..1.
  ///
  /// [taps] is the number of points per axis. With [coverage] it reads alpha and does not clamp to
  /// the source.
  double value(int x, int y, int c, {required int taps, required bool coverage}) {
    final invN = taps == 2 ? 0.5 : 1.0;
    var sum = 0.0;
    for (var a = 0; a < taps; a++) {
      for (var b = 0; b < taps; b++) {
        final px = x + 0.5 + (a + 0.5) * invN - 0.5, py = y + 0.5 + (b + 0.5) * invN - 0.5;
        final w = m[6] * px + m[7] * py + m[8];
        final ws = math.max(w, 1e-6);
        final cx = (m[0] * px + m[1] * py + m[2]) / ws, cy = (m[3] * px + m[4] * py + m[5]) / ws;
        if (coverage) {
          if (w > 0) sum += sample(cx, cy, 3).clamp(0.0, 1.0);
        } else {
          sum += sample(cx.clamp(0.0, clampW), cy.clamp(0.0, clampH), c).clamp(0.0, 1.0);
        }
      }
    }
    return (sum * invN * invN).clamp(0.0, 1.0);
  }
}

void main() {
  late ShaderRegistry shaders;
  setUpAll(() async => shaders = await loadShaderRegistry());
  tearDown(() => debugDisableDither = false);

  const w = 151, h = 111;
  const info = SourceInfo(w, h);
  final chain = GeometryChain.of(
    info,
    const GeometryParams(
      perspective: PerspectiveGeometry([Vec2(0.03, 0.02), Vec2(0.98, 0.0), Vec2(1.0, 0.97), Vec2(0.0, 1.0)]),
      orient: OrientGeometry(straighten: 7),
    ),
  );

  /// Random texels of [layer]: opaque random colors for an image, random premultiplied white for a
  /// coverage.
  Uint8List texels(RasterFrame layer, {required bool coverage, required int seed}) {
    final r = math.Random(seed);
    final px = Uint8List(layer.width * layer.height * 4);
    for (var i = 0; i < px.length; i += 4) {
      if (coverage) {
        final a = r.nextInt(256);
        px[i] = px[i + 1] = px[i + 2] = px[i + 3] = a;
      } else {
        px[i] = r.nextInt(256);
        px[i + 1] = r.nextInt(256);
        px[i + 2] = r.nextInt(256);
        px[i + 3] = 255;
      }
    }
    return px;
  }

  final cases = [
    (name: 'image, 1 point per axis, level 0 → output L0', lod: 0, level: 0, supersample: false, mode: WarpMode.image),
    (name: 'image, 2 points per axis, level 0 → output L1', lod: 1, level: 0, supersample: true, mode: WarpMode.image),
    (name: 'image, 2 points per axis, level 1 (uSrcScale = 0.5) → output L1', lod: 1, level: 1, supersample: true, mode: WarpMode.image),
    (name: 'coverage, 2 points per axis, level 0 → output L0', lod: 0, level: 0, supersample: true, mode: WarpMode.coverage),
    (name: 'coverage, 1 point per axis, level 1 → output L1', lod: 1, level: 1, supersample: false, mode: WarpMode.coverage),
  ];
  for (final (i, c) in cases.indexed) {
    test(c.name, () async {
      debugDisableDither = true;
      final coverage = c.mode == WarpMode.coverage;
      final layer = DocRenderExecutor.levelFrame(info, c.level);
      final input = await _toImage(texels(layer, coverage: coverage, seed: 20261214 + i), layer.width, layer.height);
      late final Uint8List got;
      late final Uint8List tex;
      try {
        tex = await _bytes(input);
        final out = await runGeometryWarp(
          shaders: shaders,
          chain: chain,
          outputLod: c.lod,
          input: input,
          inputLayer: layer,
          mode: c.mode,
          supersample: c.supersample,
        );
        try {
          got = await _bytes(out);
          final g = chain.warpGeometry(outputLod: c.lod);
          expect((out.width, out.height), (g.outputSize.width, g.outputSize.height));
        } finally {
          out.dispose();
        }
      } finally {
        input.dispose();
      }
      final g = chain.warpGeometry(outputLod: c.lod);
      final ref = _WarpRef(g, layer, tex, w, h);
      final ow = g.outputSize.width, oh = g.outputSize.height;
      final taps = c.supersample ? 2 : 1;
      final channels = coverage ? const [3] : const [0, 1, 2];
      final limit = 0.5 + _eps + (coverage ? _unormSlack : 0);
      var farthest = 0.0, offRounded = 0, values = 0, wrongTapsApart = 0;
      String? first;
      for (var y = 0; y < oh; y++) {
        for (var x = 0; x < ow; x++) {
          for (final ch in channels) {
            final v = ref.value(x, y, ch, taps: taps, coverage: coverage) * 255.0;
            final gv = got[(y * ow + x) * 4 + ch];
            final d = (gv - v).abs();
            values++;
            if (d > farthest) farthest = d;
            if (gv != (v + 0.5).floor()) offRounded++;
            if (d > limit) first ??= '($x, $y) channel $ch: output $gv, reference ${v.toStringAsFixed(3)}';
            final alt = ref.value(x, y, ch, taps: 3 - taps, coverage: coverage) * 255.0;
            if ((alt - v).abs() > 2) wrongTapsApart++;
          }
        }
      }
      // ignore: avoid_print
      print('WARPREF|${jsonEncode({
        'case': c.name,
        'values': values,
        'offRounded': offRounded,
        'farthest': double.parse(farthest.toStringAsFixed(4)),
        'wrongTapsApart': wrongTapsApart,
      })}');
      expect(wrongTapsApart, greaterThan(values ~/ 4), reason: 'a reference with ${3 - taps} points should be clearly different, or this case cannot detect a wrong loop');
      expect(first, isNull, reason: 'the output is more than ${limit.toStringAsFixed(2)} levels away from the reference before rounding: $first');
    });
  }
}
