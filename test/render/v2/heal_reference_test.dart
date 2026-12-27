// The 2×2 loop of the push step in `heal.frag` (mode 3) against a Dart reference (retouch group of
// the device suite). It averages the premultiplied values of the 2×2 texels of the finer level
// (with an odd side, the last column or row is clamped and read twice). With a mean weight a < 0.5
// / 255 the output is 0, otherwise (c·a', a') with c = rgb / a and a' = min(1, 4a). The other heal
// tests measure properties; some mobile GPU compilers silently miscompile a kind of valid loop,
// which two renders on the same device cannot show.
//
// Bindings follow the push step of `HealToolRuntime.paint`, with the product's own binding for the
// membranes (`HealToolRuntime.bindMembranes`: no filtering, samples at texel centers return exactly
// the texel; bilinear filtering does not on some devices for layers with odd sides). The reference
// follows the shader statement by statement with double, on the finer level **read back** as
// premultiplied bytes. The input has random premultiplied colors with alpha 0, 16, 64, 128, 200 and
// 255, so no mean lies near the threshold of 0.5 / 255.
//
// The GPU converts the output to 8 bits, and some round down up to a fraction of 0.6225, so the
// limit is 0.5 + [_unormSlack] levels from the unrounded reference. A reference that takes only the
// top left texel must be clearly different. Each test prints a line `HEALREF|{json}`.

import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/render/graph/shader_registry.dart';
import 'package:lightkiln/render/graph/v2/named_uniforms.dart';
import 'package:lightkiln/render/graph/v2/passes.dart';
import 'package:lightkiln/retouch/heal_tool.dart';

import '../../helpers/render_helpers.dart';

/// Margin in levels on both sides of a rounding boundary when the GPU converts float output to 8
/// bits, plus a margin for floating-point arithmetic.
const double _unormSlack = 0.13 + 0.02;

Future<ui.Image> _toImage(Uint8List rgba, int w, int h) {
  final done = Completer<ui.Image>();
  ui.decodeImageFromPixels(rgba, w, h, ui.PixelFormat.rgba8888, done.complete);
  return done.future;
}

Future<Uint8List> _bytes(ui.Image image) async {
  final bd = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
  return bd!.buffer.asUint8List();
}

/// Reference for mode 3: pushes the finer level [fine] (premultiplied bytes, [fw]×[fh]) to pixel
/// (x, y) of the next level; four premultiplied channels in 0..1.
///
/// With [onlyFirst] it takes only the top left texel, to check that a loop with too few iterations
/// is detected.
List<double> _push(Uint8List fine, int fw, int fh, int x, int y, {bool onlyFirst = false}) {
  final m = List<double>.filled(4, 0);
  for (var dy = 0; dy < 2; dy++) {
    for (var dx = 0; dx < 2; dx++) {
      final tx = math.min(2 * x + dx, fw - 1), ty = math.min(2 * y + dy, fh - 1);
      final (sx, sy) = onlyFirst ? (math.min(2 * x, fw - 1), math.min(2 * y, fh - 1)) : (tx, ty);
      for (var c = 0; c < 4; c++) {
        m[c] += fine[(sy * fw + sx) * 4 + c] / 255.0;
      }
    }
  }
  for (var c = 0; c < 4; c++) {
    m[c] *= 0.25;
  }
  if (m[3] < 0.5 / 255.0) return const [0, 0, 0, 0];
  final a2 = math.min(1.0, 4.0 * m[3]);
  final inv = 1 / math.max(m[3], 1 / 255.0);
  return [for (var c = 0; c < 3; c++) (m[c] * inv).clamp(0.0, 1.0) * a2, a2];
}

void main() {
  late ShaderRegistry shaders;
  setUpAll(() async => shaders = await loadShaderRegistry());

  /// Random premultiplied colors: rgb ≤ a.
  Uint8List level(int w, int h, int seed) {
    const alphas = [0, 0, 16, 64, 128, 200, 255, 255];
    final r = math.Random(seed);
    final px = Uint8List(w * h * 4);
    for (var i = 0; i < px.length; i += 4) {
      final a = alphas[r.nextInt(alphas.length)];
      for (var c = 0; c < 3; c++) {
        px[i + c] = a == 0 ? 0 : r.nextInt(a + 1);
      }
      px[i + 3] = a;
    }
    return px;
  }

  for (final (fw, fh) in const [(101, 77), (96, 64)]) {
    test('push: finer level $fw×$fh → ${(fw + 1) ~/ 2}×${(fh + 1) ~/ 2}', () async {
      final input = await _toImage(level(fw, fh, fw * 1000 + fh), fw, fh);
      late final Uint8List fine, got;
      final nw = (fw + 1) ~/ 2, nh = (fh + 1) ~/ 2;
      try {
        fine = await _bytes(input);
        final u = NamedUniforms.of(shaders, ShaderId.retouchHeal);
        u.vec4('uOffset', 0, 0, 1, 3);
        u.vec4('uCovFrame', 0, 0, fw.toDouble(), fh.toDouble());
        u.vec4('uSrcLimit', fw.toDouble(), fh.toDouble(), 0, 0);
        u.vec4('uInRect', 0, 0, fw.toDouble(), fh.toDouble());
        u.vec4('uValidRect', 0, 0, fw.toDouble(), fh.toDouble());
        u.vec2('uAux', nw.toDouble(), nh.toDouble());
        u.sampler('uInput', input);
        u.sampler('uCoverage', input);
        HealToolRuntime.bindMembranes(u, input, input);
        u.debugExpectAll(shaderUniformNames[ShaderId.retouchHeal]!);
        final out = await passToImage(u, nw, nh);
        try {
          got = await _bytes(out);
        } finally {
          out.dispose();
        }
      } finally {
        input.dispose();
      }

      var farthest = 0.0, values = 0, offRounded = 0, apart = 0, empty = 0;
      String? first;
      for (var y = 0; y < nh; y++) {
        for (var x = 0; x < nw; x++) {
          final want = _push(fine, fw, fh, x, y);
          final alt = _push(fine, fw, fh, x, y, onlyFirst: true);
          if (want[3] == 0) empty++;
          for (var c = 0; c < 4; c++) {
            final v = want[c] * 255.0;
            final gv = got[(y * nw + x) * 4 + c];
            final d = (gv - v).abs();
            values++;
            if (d > farthest) farthest = d;
            if (gv != (v + 0.5).floor()) offRounded++;
            if (d > 0.5 + _unormSlack) first ??= '($x, $y) channel $c: output $gv, reference ${v.toStringAsFixed(3)}';
            if ((alt[c] - want[c]).abs() * 255.0 > 2) apart++;
          }
        }
      }
      // ignore: avoid_print
      print('HEALREF|${jsonEncode({
        'fine': '$fw×$fh',
        'values': values,
        'emptyPixels': empty,
        'offRounded': offRounded,
        'farthest': double.parse(farthest.toStringAsFixed(4)),
        'onePointApart': apart,
      })}');
      expect(empty, greaterThan(0), reason: 'some pixels must have a mean weight of 0 (the branch that outputs 0)');
      expect(apart, greaterThan(values ~/ 4), reason: 'the reference with one texel should be clearly different, otherwise this cannot detect errors in the loop');
      expect(first, isNull, reason: 'the output is more than ${(0.5 + _unormSlack).toStringAsFixed(2)} levels from the unrounded reference: $first');
    });
  }
}
