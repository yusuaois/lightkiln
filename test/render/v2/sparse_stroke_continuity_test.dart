// 快速涂抹时的笔画（5c 手测 C1：仿制快速涂抹变成一串离散的圆球）：点很稀（两点相距 20 倍半径）的仿制笔画按折线
// 光栅化，整段都是源的内容（连续）。
// （原来在 live_stroke_raster_test.dart 里，与涂抹中的示意 LiveStrokeRaster 放在一起；示意删了之后挪到这里，用例不变。）
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/core/registry/registry.dart';
import 'package:e4pix/render/graph/shader_registry.dart';
import 'package:e4pix/render/graph/v2/doc_executor.dart';
import 'package:e4pix/render/graph/v2/doc_purposes.dart';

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

  test('① 最终结果：点很稀的仿制笔画是连续的', () async {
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
                // 两个点相距 260 px、半径 12：快速涂抹时指针事件之间就有这么远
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
    expect(worst, lessThanOrEqualTo(2), reason: '笔画中线上每一点都应当是源的内容');
  });
}
