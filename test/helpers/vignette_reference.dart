// Dart reference for the vignetting correction: geometry_warp.frag divides by the Lensfun
// polynomial in linear light.
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/geometry_chain.dart';
import 'package:lightkiln/core/models/lens_correction_params.dart';

import 'image_metrics.dart';

/// The vignetting polynomial 1 + k1 r² + k2 r⁴ + k3 r⁶ at the center of pixel (x, y) of [g]'s
/// output LOD. As in geometry_warp.frag, r is the distance to the optical center in lens-corrected
/// space, in half diagonals.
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

/// Removes the vignetting correction from [old], an output of the old renderer.
///
/// The old renderer divided the sRGB-encoded value, clamp(S / p), and also resampled encoded
/// values. Resampling is linear and p is nearly constant around a pixel, so old·p is its output
/// without the correction. This holds only for documents with neutral develop parameters. Pixels
/// with old·p > 1 were clipped and cannot be recovered; the returned mask marks them.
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
