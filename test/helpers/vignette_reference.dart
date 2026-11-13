// 暗角补偿的 Dart 参照（shader 审计 E4：geometry_warp.frag 在线性光里除以 Lensfun 的暗角多项式）
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/geometry/geometry_chain.dart';
import 'package:e4pix/core/models/lens_correction_params.dart';

import 'image_metrics.dart';

/// 输出 LOD [g] 的像素 (x, y) 中心处的暗角多项式 1 + k1 r² + k2 r⁴ + k3 r⁶：r 与 geometry_warp.frag
/// 相同，是镜头校正后空间里到光心的距离 / 半对角线
double vignettePolyAt(WarpGeometry g, LensCorrectionParams lens, int x, int y) {
  final qx = x + 0.5, qy = y + 0.5;
  final m = g.toLensCorrected;
  final w = m[6] * qx + m[7] * qy + m[8];
  final lx = (m[0] * qx + m[1] * qy + m[2]) / w;
  final ly = (m[3] * qx + m[4] * qy + m[5]) / w;
  final dx = lx - g.lensCenter.x, dy = ly - g.lensCenter.y;
  final r2 = (dx * dx + dy * dy) / (g.lensRadius * g.lensRadius);
  return 1 + r2 * (lens.vignettingK1 + r2 * (lens.vignettingK2 + r2 * lens.vignettingK3));
}

double srgbDecode(double v) =>
    v <= 0.04045 ? v / 12.92 : math.pow(math.max((v + 0.055) / 1.055, 0.0), 2.4).toDouble();

double srgbEncode(double c) =>
    c <= 0.0031308 ? c * 12.92 : 1.055 * math.pow(math.max(c, 0.0), 1 / 2.4) - 0.055;

/// 从旧渲染器的输出 [old] 里去掉暗角补偿：旧的暗角是 sRGB 编码值上的除法 clamp(S / p)，之后的
/// 重采样（双线性 / 三次）也在编码值上做，是线性运算，与「乘回 p」可以交换（p 在一个像素的邻域里
/// 几乎不变），所以 old·p 就是旧渲染器关掉暗角的输出。只对暗角之后没有调色的文档成立（develop 中性）。
/// old·p 超过 1 的像素（被钳过）还原不出来，在返回的掩码里标出
(Rgba8, List<bool>) removeEncodedVignette(Rgba8 old, EditDocument doc) {
  final lens = doc.geometry.lens;
  final g = doc.geometry.chainFor(doc.source).warpGeometry(outputLod: 0);
  final out = Uint8List.fromList(old.px);
  final clipped = List<bool>.filled(old.w * old.h, false);
  for (var y = 0; y < old.h; y++) {
    for (var x = 0; x < old.w; x++) {
      final p = math.max(vignettePolyAt(g, lens, x, y), 0.01);
      final i = (y * old.w + x) * 4;
      for (var c = 0; c < 3; c++) {
        final v = old.px[i + c] * p;
        if (v > 254.5 || old.px[i + c] == 255) clipped[y * old.w + x] = true;
        out[i + c] = math.min(v, 255.0).round();
      }
    }
  }
  return (Rgba8(out, old.w, old.h), clipped);
}
