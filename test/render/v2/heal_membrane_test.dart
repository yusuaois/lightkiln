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
import 'package:e4pix/core/geometry/raster_frame.dart';
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/core/registry/registry.dart';
import 'package:e4pix/render/graph/shader_registry.dart';
import 'package:e4pix/render/graph/v2/doc_executor.dart';
import 'package:e4pix/render/graph/v2/doc_purposes.dart';
import 'package:e4pix/render/graph/v2/named_uniforms.dart';
import 'package:e4pix/render/graph/v2/passes.dart';
import 'package:e4pix/render/raster/stroke_rasterizer.dart';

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

  // 审计 Q10「膜存成 8 位预乘值，低权重时颜色精度下降」：§3.5.16 起推的每一步把权重饱和到 min(1, 4w)，
  // 边界层的权重只有 0 / 1（覆盖率 > 0 就是 0），所以推出来的每一层权重也只有 0 / 1——金字塔里没有低权重的
  // 预乘值，颜色是满精度存的（子步骤 d 据此没有改存储格式）。用软笔尖（覆盖率有大量中间值）核对。
  // 2304FPN6DC（Impeller）上推出来的层里有 254：推的 pass 用 FilterQuality.low 在纹素中心取样，坐标换算的末位误差
  // 让双线性混进约 1/256 的邻居。这不影响颜色精度，审计说的是 0.25–0.75 的低权重，所以判据是「没有 (0, 250) 的权重」
  test('Q10：推出来的每一层没有低权重（只有 0 或接近 255）', () async {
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
    expect(partial, greaterThan(500), reason: '软笔尖的覆盖率要有中间值');

    var level = await passToImage(bind(0, cov, 0, 0), w, h);
    var depth = 0;
    while (true) {
      final bd = (await level.toByteData(format: ui.ImageByteFormat.rawRgba))!.buffer.asUint8List();
      final low = {for (var i = 3; i < bd.length; i += 4) if (bd[i] > 0 && bd[i] < 250) bd[i]};
      expect(low, isEmpty, reason: '第 $depth 层（${level.width}×${level.height}）的权重');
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
