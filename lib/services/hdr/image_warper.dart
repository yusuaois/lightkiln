import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui';

import 'transform_estimator.dart';

/// A pixel rectangle on the reference photo.
typedef PixelRect = ({int x, int y, int width, int height});

/// Resamples and crops by a matrix.
class ImageWarper {
  ImageWarper._();

  /// A transformed corner this close to a whole pixel counts as being on it.
  static const double _onEdge = 1e-6;

  /// Sample positions this far outside the source use its edge. Larger than [_onEdge], because
  /// mapping a chosen edge back can miss by a little.
  static const double _slack = 1e-3;

  /// Transforms [rgba] to the reference and returns the part in [region].
  ///
  /// [matrix] maps source to reference (3×3, row-major). Bilinear, all 0 outside the source, which
  /// does not happen within [validRegion].
  static Uint8List warp({
    required Uint8List rgba,
    required int width,
    required int height,
    required List<double> matrix,
    required PixelRect region,
  }) {
    final out = Uint8List(region.width * region.height * 4);
    final m = invert(matrix);
    if (m == null) return out;
    final maxX = width - 1, maxY = height - 1;
    for (var y = region.y, i = 0; y < region.y + region.height; y++) {
      for (var x = region.x; x < region.x + region.width; x++, i += 4) {
        final w = m[6] * x + m[7] * y + m[8];
        final sx = (m[0] * x + m[1] * y + m[2]) / w, sy = (m[3] * x + m[4] * y + m[5]) / w;
        if (!(sx >= -_slack && sx <= maxX + _slack && sy >= -_slack && sy <= maxY + _slack)) continue;
        final x0 = sx.toInt(), y0 = sy.toInt();
        final right = x0 < maxX ? 4 : 0, below = y0 < maxY ? width * 4 : 0;
        final fx = sx - x0, fy = sy - y0;
        final a = (1 - fx) * (1 - fy), b = fx * (1 - fy), c = (1 - fx) * fy, d = fx * fy;
        final p = (y0 * width + x0) * 4;
        for (var ch = 0; ch < 4; ch++) {
          final at = p + ch;
          final v = rgba[at] * a + rgba[at + right] * b + rgba[at + below] * c + rgba[at + right + below] * d;
          out[i + ch] = v.round().clamp(0, 255);
        }
      }
    }
    return out;
  }

  /// The rectangle where every transformed photo has pixels, null when there is none.
  ///
  /// Straight edges stay straight, so the corners are enough: the left side is the rightmost of the
  /// two left corners, and so on.
  static PixelRect? validRegion(Iterable<List<double>> matrices, int width, int height) {
    final maxX = width - 1.0, maxY = height - 1.0;
    var left = 0, top = 0, right = width - 1, bottom = height - 1;
    for (final m in matrices) {
      final topLeft = TransformEstimator.apply(m, Offset.zero), topRight = TransformEstimator.apply(m, Offset(maxX, 0));
      final bottomLeft = TransformEstimator.apply(m, Offset(0, maxY));
      final bottomRight = TransformEstimator.apply(m, Offset(maxX, maxY));
      left = math.max(left, (math.max(topLeft.dx, bottomLeft.dx) - _onEdge).ceil());
      top = math.max(top, (math.max(topLeft.dy, topRight.dy) - _onEdge).ceil());
      right = math.min(right, (math.min(topRight.dx, bottomRight.dx) + _onEdge).floor());
      bottom = math.min(bottom, (math.min(bottomLeft.dy, bottomRight.dy) + _onEdge).floor());
    }
    if (right < left || bottom < top) return null;
    return (x: left, y: top, width: right - left + 1, height: bottom - top + 1);
  }

  static Uint8List crop(Uint8List rgba, int width, PixelRect region) {
    final row = region.width * 4;
    final out = Uint8List(row * region.height);
    for (var y = 0; y < region.height; y++) {
      out.setRange(y * row, (y + 1) * row, rgba, ((region.y + y) * width + region.x) * 4);
    }
    return out;
  }

  /// Inverse of a 3×3 matrix, null when singular.
  static List<double>? invert(List<double> m) {
    final [a, b, c, d, e, f, g, h, i] = m;
    final det = a * (e * i - f * h) - b * (d * i - f * g) + c * (d * h - e * g);
    if (det.abs() < 1e-12) return null;
    return [
      for (final v in [
        e * i - f * h, c * h - b * i, b * f - c * e, //
        f * g - d * i, a * i - c * g, c * d - a * f,
        d * h - e * g, b * g - a * h, a * e - b * d,
      ])
        v / det,
    ];
  }
}
