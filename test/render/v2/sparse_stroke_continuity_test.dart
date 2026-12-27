// Fast strokes with sparse points: a clone stroke whose points are 20 radii apart is rasterized as
// a polyline, so the source shows continuously along it and not as separate dots.
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:lightkiln/core/registry/registry.dart';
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

  setUpAll(() async {
    shaders = await loadShaderRegistry();
  });

  test('final result: a clone stroke with sparse points is continuous', () async {
    final image = await photoLikeSource(kW, kH);
    addTearDown(image.dispose);
    final src = sourceOf(kW, kH);
    const y = 80.0, dy = 100.0;
    final doc = EditDocument(
      source: src,
      retouch: RetouchStack(
        layers: [
          RetouchLayer(
            id: const NodeId('r_main'),
            strokes: [
              RetouchStroke(
                // Two points 260 px apart with radius 12, as between pointer events of a fast
                // stroke.
                stroke: strokeOf('s_fast', const [Vec2(60, y), Vec2(320, y)], radius: 12, hardness: 0.8),
                toolId: 'clone',
                toolVersion: 1,
                data: const OffsetToolData(Vec2(0, dy)),
              ),
            ],
          ),
        ],
      ),
    );
    final r = await DocRenderExecutor(shaders).render(
      DocRenderRequest(document: doc, purpose: DocPurpose.viewport, source: CanonicalSource(image, src), outputLod: 0),
    );
    final out = await _rgba(r.image);
    final input = await _rgba(image);
    r.dispose();
    var worst = 0;
    for (var x = 62; x <= 318; x++) {
      final i = (y.toInt() * kW + x) * 4, j = ((y + dy).toInt() * kW + x) * 4;
      for (var ch = 0; ch < 3; ch++) {
        final d = (out[i + ch] - input[j + ch]).abs();
        if (d > worst) worst = d;
      }
    }
    expect(worst, lessThanOrEqualTo(2), reason: 'every point on the center line should show the source');
  });
}
