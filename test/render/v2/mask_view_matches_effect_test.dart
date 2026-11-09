// 蒙版显示与实际作用一致（5c 手测 D1：减淡的红色蒙版在天空里有空洞，实际效果却盖住了空洞）。
//
// 原因在显示：蒙版提示以前按覆盖率 > 0 阈值化（见 mask_view_tint_test.dart），「画笔 ∩ 明亮度范围」
// 在亮处的覆盖率很小但不为 0 的地方显示成满红，恰好为 0 的地方（阴影曲线 lum > 0.75）成了空洞，
// 而实际效果在这两种地方都很弱、连续过渡。渲染图里显示用的 maskView 就是局部调整实际用的覆盖率：
// 这里按 local_apply 的 out = mix(in, adjust(in), c) 从三次渲染反推出实际覆盖率
// c = (out − base) / (full − base)，与 maskView 逐像素比较。
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/geometry/vec.dart';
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
    test('减淡 / 加深的蒙版（画笔 ∩ ${range.name}）：maskView = 实际作用的覆盖率', () async {
      const effect = {'exposure': 1.5};
      // 与减淡预设相同的组件：软画笔（加）∩ 明亮度范围（交）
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
      // 全覆盖：同样的效果，线性渐变在整幅图上都是 1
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
        // 用变化最大的通道反推（分母 ≥ 40 / 255：8 位取整的误差 ≤ 1 / 40）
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
      expect(partial, greaterThan(n ~/ 20), reason: '用例要有足够多的过渡像素');
      expect(worst, lessThanOrEqualTo(0.04), reason: '${range.name}：maskView 与实际覆盖率最多差 $worst');
    });
  }
}
