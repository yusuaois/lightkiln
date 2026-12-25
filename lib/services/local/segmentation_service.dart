import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/document/document.dart';
import '../../render/graph/v2/doc_purposes.dart';
import '../../state/providers.dart';
import 'canonical_guide.dart';
import 'sam_session.dart';

/// [SegmentationService.compute] 的结果
enum SegmentationResult {
  ok,

  /// 模型没加载（文件缺失、运行库不可用）
  modelUnavailable,

  /// 点在几何定义域外（强桶形折叠区、透视地平线以外）
  seedOutside,

  /// 还没算完就换了照片，结果没有写
  photoChanged,

  /// 其他失败（渲染、推理出错），日志里有原因
  failed,
}

class SegmentationService {
  /// 这一轮 SAM 点击的种子（C 坐标，正 1 / 负 −1），写进栅格组件的 provenance。
  /// 与 [SamSession] 累积的点同步：会话只剩一个点时重新开始
  static final _seeds = <(double, double, int)>[];

  /// 主体分割（SAM）：guide 走 [DocPurpose.samGuide]（`retouched`，C，长边 ≤ 1024），
  /// 结果写成局部调整 [localId] 的栅格组件（§3.1.10）。[seed] 是输出空间的归一化坐标。
  /// 只写给开始时的那张照片：批量同步过的照片，局部调整的 id 一样
  static Future<SegmentationResult> compute(
    WidgetRef ref, {
    required NodeId localId,
    required ui.Offset seed,
    bool invert = false,
    bool negative = false,
  }) async {
    final DocumentState(:path, :doc) = ref.read(documentProvider);
    if (doc == null) return SegmentationResult.failed;
    if (!await SamSession.instance.ensureLoaded()) {
      return SegmentationResult.modelUnavailable;
    }
    try {
      if (ref.read(documentProvider).path != path) return SegmentationResult.photoChanged;
      final guide = await CanonicalGuide.render(ref, doc, DocPurpose.samGuide);
      if (guide == null) return SegmentationResult.failed;
      final px = CanonicalGuide.seedToGuide(doc, guide.frame, seed);
      if (px == null) return SegmentationResult.seedOutside;

      await SamSession.instance.ensureEmbedding(
        guide: guide.rgba,
        gw: guide.width,
        gh: guide.height,
        signature: Object.hash(guide.signature, guide.width, guide.height),
      );
      final mask = await SamSession.instance.decode(
        ui.Offset(px.x / guide.width, px.y / guide.height),
        negative: negative,
      );
      if (mask == null) return SegmentationResult.failed;

      if (SamSession.instance.pointCount <= 1) _seeds.clear();
      final c = guide.toCanonical(px);
      _seeds.add((c.x, c.y, negative ? -1 : 1));

      _featherBox(
        mask,
        guide.width,
        guide.height,
        (guide.width * 0.0015).round().clamp(1, 3),
      );
      if (invert) {
        for (var i = 0; i < mask.length; i++) {
          mask[i] = 1.0 - mask[i];
        }
      }
      final raster = guide.toRaster(
        mask,
        provenance: RasterProvenance(
          producer: 'sam',
          model: 'edge_sam_3x',
          seeds: List.of(_seeds),
          guideTap: 'retouched',
          guideMaxEdge: 1024,
        ),
      );
      return write(ref, path, localId, raster);
    } catch (e, st) {
      debugPrint('[Segmentation] compute failed: $e');
      debugPrint('[Segmentation] $st');
      return SegmentationResult.failed;
    }
  }

  /// 写到 [path] 上；它已经不是当前照片的不写
  @visibleForTesting
  static SegmentationResult write(WidgetRef ref, String? path, NodeId localId, RasterComponent raster) {
    if (ref.read(documentProvider).path != path) return SegmentationResult.photoChanged;
    LocalAdjustmentActions(ref).setRaster(localId, raster);
    return SegmentationResult.ok;
  }

  static void _featherBox(Float32List m, int w, int h, int r) {
    if (r < 1) return;
    final win = 2 * r + 1;
    final tmp = Float32List(w * h);
    for (int y = 0; y < h; y++) {
      final base = y * w;
      double sum = 0;
      for (int k = -r; k <= r; k++) {
        sum += m[base + (k < 0 ? 0 : (k >= w ? w - 1 : k))];
      }
      for (int x = 0; x < w; x++) {
        tmp[base + x] = sum / win;
        final ai = x + r + 1 >= w ? w - 1 : x + r + 1;
        final ri = x - r < 0 ? 0 : x - r;
        sum += m[base + ai] - m[base + ri];
      }
    }
    for (int x = 0; x < w; x++) {
      double sum = 0;
      for (int k = -r; k <= r; k++) {
        sum += tmp[(k < 0 ? 0 : (k >= h ? h - 1 : k)) * w + x];
      }
      for (int y = 0; y < h; y++) {
        m[y * w + x] = sum / win;
        final ai = y + r + 1 >= h ? h - 1 : y + r + 1;
        final ri = y - r < 0 ? 0 : y - r;
        sum += tmp[ai * w + x] - tmp[ri * w + x];
      }
    }
  }
}
