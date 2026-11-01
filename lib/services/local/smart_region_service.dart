import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../core/geometry/geometry_chain.dart';
import '../../core/geometry/raster_frame.dart';
import '../../core/geometry/vec.dart';
import '../../core/models/geometry_adapter.dart';
import '../../core/models/mask_shape.dart';
import '../../render/brush/brush_rasterizer.dart';
import '../../render/graph/purpose_table.dart';
import '../../render/graph/render_executor.dart';
import '../../state/providers.dart';

class SmartRegionService {
  /// 从种子点（裁剪后输出归一化坐标）按颜色连通生长 + 导向滤波收边，写回基底
  static Future<void> compute(
    WidgetRef ref, {
    required String maskId,
    required ui.Offset seed,
  }) async {
    final shaders = ref.read(shaderRegistryProvider).value;
    final image = ref.read(imageNotifierProvider).value;
    if (shaders == null || image == null) return;

    final params = ref.read(currentParamsNotifierProvider);
    final brush = ref.read(brushSettingsProvider);
    final tol = brush.wandTolerance.clamp(0.01, 1.0);
    final invert = brush.wandInvert;

    try {
      // guide 由渲染图产生（Purpose.smartRegionGuide，长边 ≤ 1280）：有像素画笔时截到画笔
      // 合成之后（镜头校正后的空间），否则只做 develop（C 中）。所在空间由结果给出
      final src = image.uiImage;
      final rendered = await RenderExecutor.renderOnce(
        shaders,
        RenderRequest(
          document: params,
          purpose: Purpose.smartRegionGuide,
          source: src,
        ),
      );
      final guideImg = rendered.image;
      final guideSpace = rendered.space;

      final gw = guideImg.width;
      final gh = guideImg.height;
      final bd = await guideImg.toByteData(format: ui.ImageByteFormat.rawRgba);
      guideImg.dispose();
      if (bd == null) return;
      final guide = bd.buffer.asUint8List();

      // 3) flood fill（种子点经整条几何链的逆变换到 guide 所在的空间）
      final srcSeed = params
          .geometryChain(src.width, src.height)
          .mapNorm(
            Vec2.fromOffset(seed),
            from: GeoSpace.output,
            to: guideSpace,
          )
          ?.toOffset();
      if (srcSeed == null) return;
      final mask = _floodFill(guide, gw, gh, srcSeed, tol);

      // 4) 导向滤波收边
      final r = (gw * 0.006).round().clamp(2, 32);
      refineMaskEdges(mask, guide, gw, gh, r, 0.0025);

      // 5) 反选
      if (invert) {
        for (int i = 0; i < mask.length; i++) {
          mask[i] = 1.0 - mask[i];
        }
      }

      // 6) 转单通道并写回
      final raster = Uint8List(gw * gh);
      for (int i = 0; i < gw * gh; i++) {
        int v = (mask[i] * 255.0).round();
        if (v < 0) v = 0;
        if (v > 255) v = 255;
        raster[i] = v;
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
    } catch (e, st) {
      debugPrint('[SmartRegion] compute failed: $e');
      debugPrint('[SmartRegion] $st');
    }
  }

  static Float32List _floodFill(
    Uint8List guide,
    int w,
    int h,
    ui.Offset seedNorm,
    double tol,
  ) {
    final out = Float32List(w * h);
    // 包含种子点的像素（以前用 round，有一半情况取到右 / 下边的邻居）
    final u = RasterFrame.covering(1, 1, w, h).toPixel(Vec2.fromOffset(seedNorm));
    final sx = u.x.floor().clamp(0, w - 1);
    final sy = u.y.floor().clamp(0, h - 1);
    final si = sy * w + sx;
    final sr = guide[si * 4].toDouble();
    final sg = guide[si * 4 + 1].toDouble();
    final sb = guide[si * 4 + 2].toDouble();

    final grad = _sobelMag(guide, w, h);
    // 边缘屏障：梯度超过即不跨越
    final gradThr = 0.07 + tol * 0.35;

    double dseed(int b) {
      final dr = (guide[b * 4] - sr) / 255.0;
      final dg = (guide[b * 4 + 1] - sg) / 255.0;
      final db = (guide[b * 4 + 2] - sb) / 255.0;
      return math.sqrt(dr * dr + dg * dg + db * db) / 1.7320508;
    }

    final visited = Uint8List(w * h);
    final stack = <int>[];
    visited[si] = 1;
    out[si] = 1.0;
    stack.add(si);

    while (stack.isNotEmpty) {
      final a = stack.removeLast();
      final ax = a % w, ay = a ~/ w;
      for (int ny = ay - 1; ny <= ay + 1; ny++) {
        if (ny < 0 || ny >= h) continue;
        for (int nx = ax - 1; nx <= ax + 1; nx++) {
          if (nx < 0 || nx >= w) continue;
          final b = ny * w + nx;
          if (visited[b] == 1) continue;
          if (dseed(b) > tol) continue; // 与种子色相近
          if (grad[b] > gradThr) continue; // 不跨越强边缘
          visited[b] = 1;
          out[b] = 1.0;
          stack.add(b);
        }
      }
    }
    return out;
  }

  // 亮度 Sobel 梯度幅值（0..~1），用作边缘屏障
  static Float32List _sobelMag(Uint8List guide, int w, int h) {
    final lum = Float32List(w * h);
    for (int i = 0; i < w * h; i++) {
      final o = i * 4;
      lum[i] =
          (0.299 * guide[o] + 0.587 * guide[o + 1] + 0.114 * guide[o + 2]) /
          255.0;
    }
    final mag = Float32List(w * h);
    for (int y = 0; y < h; y++) {
      final ym = y > 0 ? y - 1 : 0;
      final yp = y < h - 1 ? y + 1 : h - 1;
      for (int x = 0; x < w; x++) {
        final xm = x > 0 ? x - 1 : 0;
        final xp = x < w - 1 ? x + 1 : w - 1;
        final tl = lum[ym * w + xm],
            tc = lum[ym * w + x],
            tr = lum[ym * w + xp];
        final ml = lum[y * w + xm], mr = lum[y * w + xp];
        final bl = lum[yp * w + xm],
            bc = lum[yp * w + x],
            br = lum[yp * w + xp];
        final gx = (tr + 2 * mr + br) - (tl + 2 * ml + bl);
        final gy = (bl + 2 * bc + br) - (tl + 2 * tc + tr);
        mag[y * w + x] = math.sqrt(gx * gx + gy * gy) / 4.0;
      }
    }
    return mag;
  }
}
