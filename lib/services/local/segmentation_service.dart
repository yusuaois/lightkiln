import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/geometry/geometry_chain.dart';
import '../../core/geometry/vec.dart';
import '../../core/models/crop_params.dart';
import '../../core/models/geometry_adapter.dart';
import '../../core/models/mask_shape.dart';
import '../../render/graph/purpose_table.dart';
import '../../render/graph/render_executor.dart';
import '../../state/providers.dart';
import 'sam_session.dart';

class SegmentationService {
  static Future<bool> compute(
    WidgetRef ref, {
    required String maskId,
    required ui.Offset seed,
    bool invert = false,
    bool negative = false,
  }) async {
    final shaders = ref.read(shaderRegistryProvider).value;
    final image = ref.read(imageNotifierProvider).value;
    if (shaders == null || image == null) return false;
    if (!await SamSession.instance.ensureLoaded()) return false;

    try {
      final params = ref.read(currentParamsNotifierProvider);
      final src = image.uiImage;

      // guide 由渲染图产生（Purpose.samGuide，长边 ≤ 1024）：有像素画笔时截到画笔合成之后
      // （镜头校正后的空间），否则只做 develop（C 中）。所在空间由结果给出
      final rendered = await RenderExecutor.renderOnce(
        shaders,
        RenderRequest(document: params, purpose: Purpose.samGuide, source: src),
      );
      final guideImg = rendered.image;
      final guideSpace = rendered.space;
      final gw = guideImg.width, gh = guideImg.height;
      final bd = await guideImg.toByteData(format: ui.ImageByteFormat.rawRgba);
      guideImg.dispose();
      if (bd == null) return false;
      final guide = bd.buffer.asUint8List();

      final sig = Object.hash(
        identityHashCode(src),
        params.copyWith(locals: const [], crop: CropParams.identity).hashCode,
        gw,
        gh,
      );
      await SamSession.instance.ensureEmbedding(
        guide: guide,
        gw: gw,
        gh: gh,
        signature: sig,
      );
      // 种子点从输出空间经整条几何链的逆变换到 guide 所在的空间
      final srcSeed = params
          .geometryChain(src.width, src.height)
          .mapNorm(
            Vec2.fromOffset(seed),
            from: GeoSpace.output,
            to: guideSpace,
          )
          ?.toOffset();
      if (srcSeed == null) return false;
      final mask = await SamSession.instance.decode(
        srcSeed,
        negative: negative,
      );
      if (mask == null) return false;

      _featherBox(mask, gw, gh, (gw * 0.0015).round().clamp(1, 3));
      if (invert) {
        for (int i = 0; i < mask.length; i++) {
          mask[i] = 1.0 - mask[i];
        }
      }

      final raster = Uint8List(gw * gh);
      for (int i = 0; i < gw * gh; i++) {
        int v = (mask[i] * 255.0).round();
        raster[i] = v < 0 ? 0 : (v > 255 ? 255 : v);
      }
      LocalAdjustmentActions(ref).setBaseRaster(
        maskId,
        raster,
        gw,
        gh,
        guideSpace: guideSpace == GeoSpace.lensCorrected
            ? RasterGuideSpace.lensCorrected
            : RasterGuideSpace.source,
        // 两种 guide 都覆盖整幅图；image.width/height 是全尺寸解码的宽高
        extent: [0, 0, image.width, image.height],
      );
      return true;
    } catch (e, st) {
      debugPrint('[Segmentation] compute failed: $e');
      debugPrint('[Segmentation] $st');
      return false;
    }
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
