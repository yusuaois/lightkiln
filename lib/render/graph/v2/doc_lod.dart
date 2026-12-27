import 'dart:math' as math;

import '../../../core/document/document.dart';
import '../../gpu_limits.dart';
import '../../source_pyramid.dart';
import 'doc_purposes.dart';

/// 整图渲染（阶段 6 的 tile 之前）的输出 LOD：最粗、但长边仍不超过 [maxEdge] 的那一层的
/// 下一层，即 `k = ⌈log2(长边 / maxEdge)⌉`，输出长边 ∈ (maxEdge / 2, maxEdge]。
///
/// LOD 只有 2 的幂（§3.1.9），按「不超过」取：像素数不超过旧管线在同一 maxEdge 下的整图预览。
/// 长边按用途实际渲染的那份文档算（裁剪编辑去掉了裁剪框，对比原图没有几何）
int wholeImageLod(EditDocument doc, DocPurpose purpose, int maxEdge) {
  final shown = purpose.spec.document(doc);
  final size = shown.chain.outputSize;
  final edge = math.max(size.width, size.height);
  var k = finestWholeLod(shown);
  while (maxEdge > 0 && k < 16 && edge / (1 << k) > maxEdge) {
    k++;
  }
  return k;
}

/// 整图渲染 [doc] 最细能画到哪一层：它一次读整张规范层，那张图不能超过最大纹理边长（宽照片的纹理是两倍宽）。
/// 再细的层只能按 tile 画
int finestWholeLod(EditDocument doc) {
  final src = doc.source;
  var k = 0;
  while (k < 16) {
    final s = pyramidLevelSize(src.width, src.height, doc.chain.warpSourceLodFor(k));
    if (GpuLimits.fits(src.wide ? 2 * s.width : s.width, s.height)) break;
    k++;
  }
  return k;
}
