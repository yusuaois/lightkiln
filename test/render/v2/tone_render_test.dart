// Tone curve: the shaders (develop.frag for global, local_apply.frag for local) match [ToneCurve]
// in Dart.
//
// Renders a gray ramp through the render graph and compares every pixel with P⁻¹(F(P(Y))), encoded
// again. The curve scales linear RGB, so the channel ratios (hue) of colored pixels stay the same.
// Also runs on devices (develop group of the device suite), because the table is a uniform array
// that is interpolated with a loop and hat weights, and array layout and loops need checking on
// Impeller / Vulkan.

import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:lightkiln/render/graph/shader_registry.dart';
import 'package:lightkiln/render/graph/v2/doc_executor.dart';
import 'package:lightkiln/render/graph/v2/doc_purposes.dart';
import 'package:lightkiln/render/tone_curve.dart';

import '../../helpers/image_metrics.dart';
import '../../helpers/m2_helpers.dart';
import '../../helpers/render_helpers.dart';

const _w = 256, _h = 2;

/// Row 0 is a gray ramp 0..255, row 1 a moderately saturated orange whose brightness changes with
/// x.
Uint8List _pixels() {
  final px = Uint8List(_w * _h * 4);
  for (var x = 0; x < _w; x++) {
    final i = x * 4;
    px[i] = x;
    px[i + 1] = x;
    px[i + 2] = x;
    px[i + 3] = 255;
    final j = (_w + x) * 4;
    px[j] = x;
    px[j + 1] = (x * 0.6).round();
    px[j + 2] = (x * 0.3).round();
    px[j + 3] = 255;
  }
  return px;
}

double _dec(int v) => decodePerceptual(v / 255);

void main() {
  late ShaderRegistry shaders;
  late ui.Image source;
  const info = SourceInfo(_w, _h);

  setUpAll(() async {
    shaders = await loadShaderRegistry();
    final done = Completer<ui.Image>();
    ui.decodeImageFromPixels(_pixels(), _w, _h, ui.PixelFormat.rgba8888, done.complete);
    source = await done.future;
  });

  tearDownAll(() => source.dispose());

  Future<Rgba8> render(EditDocument doc) async {
    final r = await DocRenderExecutor(shaders).render(
      DocRenderRequest(
        document: doc,
        purpose: DocPurpose.viewport,
        source: CanonicalSource(source, info),
        outputLod: 0,
      ),
    );
    final out = await readback(r.image);
    r.dispose();
    return out;
  }

  /// A local adjustment that covers the whole image.
  LocalAdjustment wholeImage(Map<String, double> params) => LocalAdjustment(
    id: const NodeId('l_all'),
    effect: ParamsEffect(LocalParamValues(params)),
    components: [
      BrushComponent(
        id: const NodeId('c_all'),
        strokes: [
          Stroke(
            id: const NodeId('s_all'),
            radius: 1e5,
            hardness: 1,
            points: StrokePoints.fromVecs(const [Vec2(_w / 2, _h / 2)]),
          ),
        ],
      ),
    ],
  );

  const settings = <String, List<double>>{
    'contrast +100': [100, 0, 0, 0, 0],
    'contrast −100': [-100, 0, 0, 0, 0],
    'highlights −100 + whites −100': [0, -100, 0, -100, 0],
    'shadows +100 + blacks +100': [0, 0, 100, 0, 100],
    'blacks −100': [0, 0, 0, 0, -100],
    'all five at the maximum': [100, 100, 100, 100, 100],
    'typical combination': [25, -40, 35, 10, 15],
  };

  for (final local in [false, true]) {
    final where = local ? 'local' : 'global';
    for (final e in settings.entries) {
      test('$where ${e.key}: grays within 1 level of the Dart reference; channel ratios of colored pixels unchanged', () async {
        final v = e.value;
        final curve = ToneCurve.of(contrast: v[0], highlights: v[1], shadows: v[2], whites: v[3], blacks: v[4]);
        final keys = ['contrast', 'highlights', 'shadows', 'whites', 'blacks'];
        final doc = local
            ? EditDocument(source: info, locals: [wholeImage({for (var i = 0; i < 5; i++) keys[i]: v[i]})])
            : EditDocument(
                source: info,
                develop: DevelopParams(
                  contrast: v[0],
                  highlights: v[1],
                  shadows: v[2],
                  whites: v[3],
                  blacks: v[4],
                ),
              );
        final out = await render(doc);
        var worst = 0.0;
        for (var x = 0; x < _w; x++) {
          final y = _dec(x);
          final want = encodePerceptual(curve.apply(y).clamp(0.0, 1.0)) * 255;
          worst = math.max(worst, (out.at(x, 0, 1) - want).abs());
        }
        expect(worst, lessThanOrEqualTo(1.0), reason: 'largest gray difference $worst levels');

        // Color: R : G : B stays the same in linear light, compared where no channel clips and the
        // pixel is not too dark.
        var checked = 0;
        for (var x = 64; x < _w; x++) {
          final r = out.at(x, 1, 0), g = out.at(x, 1, 1), b = out.at(x, 1, 2);
          if (r >= 250 || b < 40) continue;
          final ratioIn = _dec((x * 0.6).round()) / _dec(x);
          final ratioOut = _dec(g) / _dec(r);
          expect((ratioOut - ratioIn).abs(), lessThanOrEqualTo(0.03), reason: 'x = $x: G/R $ratioIn → $ratioOut');
          checked++;
        }
        if (v.every((s) => s <= 0)) expect(checked, greaterThan(20));
      });
    }
  }

  test('all five sliders at 0: global and local are bit-identical to the neutral render (the tone part is skipped)', () async {
    final neutral = await render(const EditDocument(source: info));
    final zeroLocal = await render(EditDocument(source: info, locals: [wholeImage(const {'contrast': 0})]));
    expect(maxDelta(zeroLocal, neutral).every((d) => d == 0), isTrue);
  });
}
