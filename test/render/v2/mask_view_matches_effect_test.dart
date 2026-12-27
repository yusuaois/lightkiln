// The mask view matches the real effect: maskView in the graph is the coverage that the local
// adjustment uses. From local_apply, out = mix(in, adjust(in), c), so three renders give the real
// coverage c = (out − base) / (full − base), which is compared with maskView pixel by pixel. For a
// brush ∩ luminance range, small coverage in bright areas has to show as faint, with a continuous
// transition to 0.
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:lightkiln/render/graph/shader_registry.dart';
import 'package:lightkiln/render/graph/v2/doc_executor.dart';
import 'package:lightkiln/render/graph/v2/doc_purposes.dart';

import '../../helpers/doc_v2_samples.dart';
import '../../helpers/render_helpers.dart';

const int kW = 384, kH = 256;

Future<Uint8List> _rgba(ui.Image image) async {
  final bd = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
  return bd!.buffer.asUint8List();
}

void main() {
  late ShaderRegistry shaders;
  late ui.Image image;
  final src = sourceOf(kW, kH);

  setUpAll(() async {
    shaders = await loadShaderRegistry();
    image = await photoLikeSource(kW, kH);
  });
  tearDownAll(() => image.dispose());

  Future<Uint8List> render(EditDocument doc, {DocPurpose purpose = DocPurpose.viewport, NodeId? mask}) async {
    final r = await DocRenderExecutor(shaders).render(
      DocRenderRequest(
        document: doc,
        purpose: purpose,
        maskLocal: mask,
        source: CanonicalSource(image, src),
        outputLod: 0,
      ),
    );
    try {
      return await _rgba(r.image);
    } finally {
      r.dispose();
    }
  }

  for (final range in LumPreset.values) {
    test('dodge / burn mask (brush ∩ ${range.name}): maskView equals the coverage of the effect', () async {
      const effect = {'exposure': 1.5};
      // The components of the dodge preset: soft brush (add) ∩ luminance range (intersect).
      final brush = BrushComponent(
        id: const NodeId('c_brush'),
        strokes: [
          strokeOf('s_a', const [Vec2(30, 60), Vec2(350, 70), Vec2(200, 200)], radius: 60, hardness: 0.4),
        ],
      );
      final lum = LuminanceRangeComponent(
        id: const NodeId('c_lum'),
        op: MaskOp.intersect,
        curve: LumPresetCurve(range),
      );
      final local = localOf('l_dodge', [brush, lum], effect);
      final doc = EditDocument(source: src, locals: [local]);
      // Full coverage: the same effect with a linear gradient that is 1 in the whole image.
      final full = EditDocument(
        source: src,
        locals: [
          localOf('l_dodge', const [
            LinearGradientComponent(id: NodeId('c_all'), start: Vec2(0, -2000), end: Vec2(0, -1000)),
          ], effect),
        ],
      );
      final base = await render(EditDocument(source: src));
      final out = await render(doc);
      final all = await render(full);
      final view = await render(doc, purpose: DocPurpose.maskView, mask: local.id);

      var n = 0, worst = 0.0, partial = 0;
      for (var i = 0; i < kW * kH; i++) {
        // Compute it from the channel that changes most (denominator ≥ 40 / 255, so 8-bit rounding
        // adds an error of at most 1 / 40).
        var best = 0, ch = 0;
        for (var k = 0; k < 3; k++) {
          final d = (all[i * 4 + k] - base[i * 4 + k]).abs();
          if (d > best) {
            best = d;
            ch = k;
          }
        }
        if (best < 40) continue;
        final implied = (out[i * 4 + ch] - base[i * 4 + ch]) / (all[i * 4 + ch] - base[i * 4 + ch]);
        final shown = view[i * 4 + 3] / 255;
        final e = (implied - shown).abs();
        if (e > worst) worst = e;
        if (shown > 0.02 && shown < 0.98) partial++;
        n++;
      }
      expect(n, greaterThan(kW * kH ~/ 2));
      expect(partial, greaterThan(n ~/ 20), reason: 'there should be enough pixels in transitions');
      expect(worst, lessThanOrEqualTo(0.04), reason: '${range.name}: maskView differs from the real coverage by at most $worst');
    });
  }
}
