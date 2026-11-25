// 快速涂抹时的笔画（5c 手测 C1：仿制快速涂抹变成一串离散的圆球）：
// ① 最终结果：点很稀（两点相距 20 倍半径）的仿制笔画按折线光栅化，整段都是源的内容（连续）；
// ② 涂抹中的示意（LiveStrokeRaster）：同样是连续的折线，横截面就是笔尖衰减曲线
//    1 − smoothstep(h·r, r, d)，与最终结果相同（以前每个点画一个实心圆）。
import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/core/registry/registry.dart';
import 'package:e4pix/render/graph/shader_registry.dart';
import 'package:e4pix/render/graph/v2/doc_executor.dart';
import 'package:e4pix/render/graph/v2/doc_purposes.dart';
import 'package:e4pix/render/raster/live_stroke_raster.dart';

import '../../helpers/doc_v2_samples.dart';
import '../../helpers/render_helpers.dart';

const int kW = 384, kH = 256;

Future<Uint8List> _rgba(ui.Image image) async {
  final bd = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
  return bd!.buffer.asUint8List();
}

double _smoothstep(double a, double b, double x) {
  final t = ((x - a) / (b - a)).clamp(0.0, 1.0);
  return t * t * (3 - 2 * t);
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

  test('② 涂抹中的示意：连续折线，横截面是笔尖衰减曲线', () async {
    final done = Completer<void>();
    final live = LiveStrokeRaster(onChanged: () {
      if (!done.isCompleted) done.complete();
    });
    addTearDown(live.dispose);
    const r = 10.0, h = 0.5;
    live.update(
      shaders,
      StrokePoints.fromVecs(const [Vec2(20, 40), Vec2(220, 40)]),
      radius: r,
      hardness: h,
      pixelsPerUnit: 1,
    );
    await done.future;
    final img = live.image!, rect = live.rect!;
    expect(img.width, (rect.width).round());
    final px = await _rgba(img);
    int alphaAt(double x, double y) {
      final ix = (x - rect.left).floor(), iy = (y - rect.top).floor();
      return px[(iy * img.width + ix) * 4 + 3];
    }

    // 两个点之间的整段都是满覆盖（不是两个孤立的圆）
    for (var x = 30.0; x <= 210; x += 1) {
      expect(alphaAt(x, 40), 255, reason: 'x = $x');
    }
    // 横截面：像素中心到中线的距离 d，覆盖率 1 − smoothstep(h·r, r, d)（抗锯齿宽度 1 px）
    for (var k = 0; k < 12; k++) {
      final yc = 40 + k + 0.5; // 像素中心
      final d = yc - 40;
      final want = 255 * (1 - _smoothstep(h * r, r, d));
      expect(alphaAt(120, yc), closeTo(want, 0.08 * 255 + 2), reason: 'd = $d');
    }

    // clear 之后旧的结果不再显示；在途的结果到达也丢弃
    live.clear();
    expect(live.image, isNull);
  });
}
