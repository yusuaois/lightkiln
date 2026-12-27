// Color of healed strokes: the membrane, which interpolates the colors around the target into the
// stroke, comes from a push-pull pyramid. Each push step saturates the weights to 1 (a block with
// any known pixel counts as known), so the inside follows the nearby border. With plain averages of
// the weights, the inside of a long stroke would get its color from very coarse levels whose blocks
// span large areas, and turn into a gray haze across regions of different colors.
//
// Test: a dark green diagonal band like a hillside, with light gray like the sky on both sides, and
// a long heal stroke along the band with its source inside the band. Most of the bounding box of
// the stroke is distant light gray. The center of the stroke should be close to the local dark
// green (≤ 12 / 255 per channel) and not be pulled brighter.
import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/raster_frame.dart';
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:lightkiln/core/registry/registry.dart';
import 'package:lightkiln/render/graph/shader_registry.dart';
import 'package:lightkiln/render/graph/v2/doc_executor.dart';
import 'package:lightkiln/render/graph/v2/doc_purposes.dart';
import 'package:lightkiln/render/graph/v2/named_uniforms.dart';
import 'package:lightkiln/render/graph/v2/passes.dart';
import 'package:lightkiln/render/raster/stroke_rasterizer.dart';

import '../../helpers/doc_v2_samples.dart';
import '../../helpers/render_helpers.dart';

const int kW = 512, kH = 512;
const _band = [40, 90, 45], _far = [205, 200, 190];

/// A dark green band along y = x with a half width of 70 px, light gray elsewhere, plus a little
/// deterministic texture (±6) per pixel.
Future<ui.Image> _twoTone() {
  final px = Uint8List(kW * kH * 4);
  for (var y = 0; y < kH; y++) {
    for (var x = 0; x < kW; x++) {
      final base = (x - y).abs() / 1.4142 < 70 ? _band : _far;
      final t = ((x * 7 + y * 13) % 13) - 6;
      final o = (y * kW + x) * 4;
      for (var c = 0; c < 3; c++) {
        px[o + c] = (base[c] + t).clamp(0, 255);
      }
      px[o + 3] = 255;
    }
  }
  final done = Completer<ui.Image>();
  ui.decodeImageFromPixels(px, kW, kH, ui.PixelFormat.rgba8888, done.complete);
  return done.future;
}

void main() {
  late ShaderRegistry shaders;

  setUpAll(() async {
    shaders = await loadShaderRegistry();
  });

  for (final tool in ['heal', 'spotHeal']) {
    test('$tool: a long diagonal stroke follows the local border colors inside, not the average over its bounding box', () async {
      final image = await _twoTone();
      addTearDown(image.dispose);
      final src = sourceOf(kW, kH);
      final doc = EditDocument(
        source: src,
        retouch: RetouchStack(
          layers: [
            RetouchLayer(
              id: const NodeId('r_main'),
              strokes: [
                RetouchStroke(
                  stroke: strokeOf('s_long', [for (var t = 90.0; t <= 422; t += 8) Vec2(t, t)], radius: 24, hardness: 0.8),
                  toolId: tool,
                  toolVersion: 1,
                  // The source is shifted along the band and stays in the dark green. A source
                  // across the band would correctly bring in light gray.
                  data: tool == 'heal' ? const OffsetToolData(Vec2(60, 60)) : const SpotHealData(offset: Vec2(60, 60)),
                ),
              ],
            ),
          ],
        ),
      );
      final r = await DocRenderExecutor(shaders).render(
        DocRenderRequest(document: doc, purpose: DocPurpose.viewport, source: CanonicalSource(image, src), outputLod: 0),
      );
      final bd = await r.image.toByteData(format: ui.ImageByteFormat.rawRgba);
      r.dispose();
      final px = bd!.buffer.asUint8List();
      // On the center line of the stroke (without 60 px at both ends) the mean color is close to
      // the local dark green.
      final m = [0.0, 0.0, 0.0];
      var n = 0;
      for (var t = 150; t <= 362; t++) {
        for (var k = -2; k <= 2; k++) {
          final x = t + k, y = t - k;
          for (var c = 0; c < 3; c++) {
            m[c] += px[(y * kW + x) * 4 + c];
          }
          n++;
        }
      }
      final mean = [for (final v in m) v / n];
      for (var c = 0; c < 3; c++) {
        expect(mean[c], closeTo(_band[c].toDouble(), 12), reason: 'channel $c: $mean');
      }
    });
  }

  // The membrane is stored as 8-bit premultiplied values, which would lose color precision at low
  // weights. Each push step saturates the weight to min(1, 4w) and the border level has only
  // weights 0 / 1 (0 wherever coverage > 0), so all pushed levels have only weights 0 / 1 and
  // colors keep full precision. Checked with a soft brush, whose coverage has many intermediate
  // values.
  //
  // On some devices (Impeller) the pushed levels contain 254: the push pass samples texel centers
  // with FilterQuality.low, and rounding in the coordinates mixes in about 1/256 of a neighbor.
  // That does not affect color precision, so the test only forbids weights in (0, 250).
  test('no pushed level has low weights (only 0 or close to 255)', () async {
    const w = 160, h = 120;
    final image = await photoLikeSource(w, h);
    addTearDown(image.dispose);
    const frame = RasterFrame(ui.Rect.fromLTWH(0, 0, w * 1.0, h * 1.0), w, h);
    final cov = await StrokeRasterizer(shaders).rasterize(frame, [
      strokeOf('soft', [const Vec2(30, 40), const Vec2(90, 70), const Vec2(130, 60)], radius: 22, hardness: 0.1),
    ]);
    addTearDown(cov.dispose);

    NamedUniforms bind(double mode, ui.Image membrane, double ax, double ay) {
      final u = NamedUniforms.of(shaders, ShaderId.retouchHeal);
      u.vec4('uOffset', 0, 0, 1, mode);
      u.vec4('uCovFrame', 0, 0, w * 1.0, h * 1.0);
      if (mode == 3) {
        u.vec4('uSrcLimit', membrane.width.toDouble(), membrane.height.toDouble(), 0, 0);
      } else {
        u.vec4('uSrcLimit', 0, 0, w * 1.0, h * 1.0);
      }
      u.vec4('uInRect', 0, 0, w * 1.0, h * 1.0);
      u.vec4('uValidRect', 0, 0, w * 1.0, h * 1.0);
      u.vec2('uAux', ax, ay);
      u.sampler('uInput', image);
      u.sampler('uCoverage', cov);
      u.sampler('uMembrane', membrane, filterQuality: ui.FilterQuality.low);
      u.sampler('uSourceMembrane', membrane, filterQuality: ui.FilterQuality.low);
      u.debugExpectAll(shaderUniformNames[ShaderId.retouchHeal]!);
      return u;
    }

    final covBytes = (await cov.toByteData(format: ui.ImageByteFormat.rawRgba))!.buffer.asUint8List();
    final partial = [for (var i = 3; i < covBytes.length; i += 4) covBytes[i]].where((a) => a > 0 && a < 255).length;
    expect(partial, greaterThan(500), reason: 'the coverage of a soft brush must have intermediate values');

    var level = await passToImage(bind(0, cov, 0, 0), w, h);
    var depth = 0;
    while (true) {
      final bd = (await level.toByteData(format: ui.ImageByteFormat.rawRgba))!.buffer.asUint8List();
      final low = {for (var i = 3; i < bd.length; i += 4) if (bd[i] > 0 && bd[i] < 250) bd[i]};
      expect(low, isEmpty, reason: 'weights of level $depth (${level.width}×${level.height})');
      if (level.width <= 2 && level.height <= 2) break;
      final nw = (level.width + 1) ~/ 2, nh = (level.height + 1) ~/ 2;
      final next = await passToImage(bind(3, level, nw.toDouble(), nh.toDouble()), nw, nh);
      level.dispose();
      level = next;
      depth++;
    }
    level.dispose();
    expect(depth, greaterThan(4));
  });
}
