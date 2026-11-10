// 修复的颜色衔接（5c 手测 C4：修复 / 污点修复是模糊的灰色涂抹）。
//
// 修复里「目标周围一圈的颜色向笔画内部插值」（膜）用推拉金字塔求。以前推的每一步用覆盖权重的平均，
// 长笔画内部的像素在很粗的层级才有权重，而那一层的块覆盖了很大一片：内部颜色几乎都是大范围的平均，
// 跨过不同颜色的区域时成了发灰的雾。推的每一步把权重饱和到 1 以后（块里有已知像素就算已知），内部
// 颜色跟着附近的边界走。
//
// 判据：深绿色的斜带（像山坡）两边是浅灰（像天空），一笔斜着沿色带走的长修复笔画，源取在色带里。
// 笔画的外包框大部分是远处的浅灰；笔画中心的结果应当接近本地的深绿（各通道 ≤ 12 / 255），
// 不是被外包框里大片浅灰拉亮的颜色（以前的结果就是截图里那样发灰发亮）。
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

import '../../helpers/doc_v2_samples.dart';
import '../../helpers/render_helpers.dart';

const int kW = 512, kH = 512;
const _band = [40, 90, 45], _far = [205, 200, 190];

/// 沿 y = x 半宽 70 px 的深绿带，其余浅灰；每个像素加一点确定性的纹理（±6）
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
    test('$tool：斜的长笔画，内部跟着本地的边界颜色（不是外包框里大范围的平均）', () async {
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
                  // 源沿着色带挪一段（仍在深绿带里；横穿色带时源会把浅灰带过来，那是对的）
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
      // 笔画中线上（两端各留 60 px）：平均颜色接近本地的深绿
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
        expect(mean[c], closeTo(_band[c].toDouble(), 12), reason: '通道 $c：$mean');
      }
    });
  }
}
