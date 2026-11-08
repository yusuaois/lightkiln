import 'dart:math' as math;
import 'dart:ui' as ui;

import '../../../core/document/document.dart';
import '../../../core/models/adjustment_params.dart';
import '../purpose_table.dart';
import '../render_executor.dart';
import '../shader_registry.dart';
import 'doc_executor.dart';
import 'doc_purposes.dart';
import 'passes.dart';

/// 调试工具（§3.2.6 5b）：同一张图分别用旧管线和新管线渲染，给出两张结果和放大的差异图。
///
/// 阶段 5b 只有测试（迁移视觉对比 M2）在用；5c 接入时由 `lib/widgets/debug/pipeline_diff_overlay.dart`
/// 叠加显示。差异图在 GPU 上算（`BlendMode.difference` + 放大的颜色矩阵），主 isolate 不做逐像素运算
class PipelineDiff {
  /// 旧管线（[AdjustmentParams]，viewport，工作尺寸 = 源图 >> LOD）
  final ui.Image oldImage;

  /// 新管线（[EditDocument]，viewport，输出 LOD）
  final ui.Image newImage;

  /// 两者公共区域的 |Δ|×[gain]（不透明）
  final ui.Image diff;

  const PipelineDiff(this.oldImage, this.newImage, this.diff);

  void dispose() {
    oldImage.dispose();
    newImage.dispose();
    diff.dispose();
  }
}

Future<PipelineDiff> renderPipelineDiff({
  required ShaderRegistry shaders,
  required AdjustmentParams oldParams,
  required EditDocument document,
  required CanonicalSource source,
  int outputLod = 0,
  double gain = 4,
}) async {
  final old = await RenderExecutor.renderOnce(
    shaders,
    RenderRequest(
      document: oldParams,
      purpose: Purpose.viewport,
      source: source.image,
      lod: RenderLod.level(outputLod),
    ),
  );
  final neu = await DocRenderExecutor(shaders).render(
    DocRenderRequest(
      document: document,
      purpose: DocPurpose.viewport,
      source: source,
      outputLod: outputLod,
    ),
  );
  final a = old.image, b = neu.image;
  final w = math.min(a.width, b.width), h = math.min(a.height, b.height);
  final diff = await drawToImage(w, h, (c) {
    final r = ui.Rect.fromLTWH(0, 0, w.toDouble(), h.toDouble());
    c.drawRect(r, ui.Paint()..color = const ui.Color(0xFF000000));
    c.saveLayer(
      r,
      ui.Paint()
        ..colorFilter = ui.ColorFilter.matrix(<double>[
          gain, 0, 0, 0, 0, //
          0, gain, 0, 0, 0,
          0, 0, gain, 0, 0,
          0, 0, 0, 1, 0,
        ]),
    );
    c.drawImage(a, ui.Offset.zero, ui.Paint());
    c.drawImage(b, ui.Offset.zero, ui.Paint()..blendMode = ui.BlendMode.difference);
    c.restore();
  });
  return PipelineDiff(a, b, diff);
}
