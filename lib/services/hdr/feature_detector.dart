import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui';

import '../../core/constants/hdr_constants.dart';
import 'gray_level.dart';

/// A pixel of a reduced level.
typedef PixelAt = ({int x, int y});

/// Matched points: item i of `src` belongs to item i of `dst`.
typedef PointPairs = ({List<Offset> src, List<Offset> dst});

/// Finds corners and matches blocks.
class FeatureDetector {
  FeatureDetector._();

  static const double _harrisK = 0.04;
  static const int _harrisRadius = 2;
  static const double _harrisSigma = 1.5;
  static const int _nmsRadius = 3;

  /// Summed variance below which a block is flat and cannot be matched.
  static const double _flat = 1e-9;

  /// Harris corners, strongest first, ties by position. Picked per cell with a quota.
  static List<PixelAt> detectCorners(GrayLevel level) {
    final gray = level.data, w = level.width, h = level.height;
    final response = _harris(gray, w, h);
    final max = response.fold(0.0, math.max);
    if (max <= 0) return [];

    final least = max * kCornerMinRatio;
    final candidates = [
      for (var i = 0; i < response.length; i++)
        if (response[i] > least) i,
    ];
    candidates.sort((a, b) {
      final byResponse = response[b].compareTo(response[a]);
      return byResponse != 0 ? byResponse : a.compareTo(b);
    });

    final cellsX = w >= h ? kCornerCellsLong : kCornerCellsShort;
    final cellsY = w >= h ? kCornerCellsShort : kCornerCellsLong;
    final taken = Int32List(cellsX * cellsY);
    final suppressed = Uint8List(w * h);
    final out = <PixelAt>[];
    for (final i in candidates) {
      final x = i % w, y = i ~/ w;
      final cell = y * cellsY ~/ h * cellsX + x * cellsX ~/ w;
      if (suppressed[i] != 0 || taken[cell] >= kCornersPerCell) continue;
      taken[cell]++;
      out.add((x: x, y: y));
      if (out.length >= kMaxCorners) break;
      final from = math.max(0, x - _nmsRadius), to = math.min(w, x + _nmsRadius + 1);
      for (var yy = math.max(0, y - _nmsRadius); yy < math.min(h, y + _nmsRadius + 1); yy++) {
        suppressed.fillRange(yy * w + from, yy * w + to, 1);
      }
    }
    return out;
  }

  /// Harris response with 3×3 Sobel gradients and a 5×5 Gaussian window. 0 where the window leaves
  /// the image.
  static Float32List _harris(Float32List gray, int w, int h) {
    final ix = Float32List(w * h), iy = Float32List(w * h);
    for (var y = 1; y < h - 1; y++) {
      for (var x = 1, i = y * w + 1; x < w - 1; x++, i++) {
        final tl = gray[i - w - 1], tc = gray[i - w], tr = gray[i - w + 1];
        final ml = gray[i - 1], mr = gray[i + 1];
        final bl = gray[i + w - 1], bc = gray[i + w], br = gray[i + w + 1];
        ix[i] = (tr + 2 * mr + br) - (tl + 2 * ml + bl);
        iy[i] = (bl + 2 * bc + br) - (tl + 2 * tc + tr);
      }
    }

    const r = _harrisRadius;
    final kernel = [for (var d = -r; d <= r; d++) math.exp(-d * d / (2 * _harrisSigma * _harrisSigma))];
    final sum = kernel.reduce((a, b) => a + b);
    final weights = [
      for (final a in kernel)
        for (final b in kernel) a * b / (sum * sum),
    ];
    final response = Float32List(w * h);
    for (var y = r; y < h - r; y++) {
      for (var x = r; x < w - r; x++) {
        var xx = 0.0, yy = 0.0, xy = 0.0;
        for (var dy = -r, k = 0; dy <= r; dy++) {
          for (var i = (y + dy) * w + x - r, end = i + 2 * r; i <= end; i++, k++) {
            final gx = ix[i], gy = iy[i], weight = weights[k];
            xx += gx * gx * weight;
            yy += gy * gy * weight;
            xy += gx * gy * weight;
          }
        }
        final trace = xx + yy;
        response[y * w + x] = xx * yy - xy * xy - _harrisK * trace * trace;
      }
    }
    return response;
  }

  /// Matches the block around each of [points] in [src] to [ref].
  ///
  /// Takes the largest normalized cross-correlation (NCC) within [searchRadius] of [predicted],
  /// refined by a parabola through three points. Drops matches below [minNcc] and those at the edge
  /// of the window, which are not peaks.
  static PointPairs matchPatches({
    required GrayLevel src,
    required GrayLevel ref,
    required List<PixelAt> points,
    required List<PixelAt> predicted,
    required int searchRadius,
    required int patchRadius,
    required double minNcc,
  }) {
    final r = patchRadius, w = src.width, h = src.height, side = 2 * r + 1;
    final pairs = (src: <Offset>[], dst: <Offset>[]);
    final patch = Float64List(side * side);
    final window = 2 * searchRadius + 1;
    final scores = Float64List(window * window);

    for (var n = 0; n < points.length; n++) {
      final (:x, :y) = points[n];
      if (x < r || x >= w - r || y < r || y >= h - r) continue;
      final variance = _centerPatch(src.data, w, x, y, r, patch);
      if (variance < _flat) continue;

      final left = math.max(r, predicted[n].x - searchRadius);
      final right = math.min(ref.width - r - 1, predicted[n].x + searchRadius);
      final top = math.max(r, predicted[n].y - searchRadius);
      final bottom = math.min(ref.height - r - 1, predicted[n].y + searchRadius);
      // A peak needs at least 3×3 positions.
      final columns = right - left + 1, rows = bottom - top + 1;
      if (columns < 3 || rows < 3) continue;

      var best = 0;
      for (var row = 0, i = 0; row < rows; row++) {
        for (var column = 0; column < columns; column++, i++) {
          scores[i] = _ncc(patch, variance, ref.data, ref.width, left + column, top + row, r);
          if (scores[i] > scores[best]) best = i;
        }
      }
      final column = best % columns, row = best ~/ columns, score = scores[best];
      if (score <= minNcc) continue;
      if (column == 0 || column == columns - 1 || row == 0 || row == rows - 1) continue;
      pairs.src.add(Offset(x.toDouble(), y.toDouble()));
      pairs.dst.add(
        Offset(
          left + column + _peak(scores[best - 1], score, scores[best + 1]),
          top + row + _peak(scores[best - columns], score, scores[best + columns]),
        ),
      );
    }
    return pairs;
  }

  /// Writes the block around ([x], [y]) minus its mean to [out] and returns the sum of squares.
  static double _centerPatch(Float32List gray, int w, int x, int y, int r, Float64List out) {
    var sum = 0.0;
    for (var dy = -r, k = 0; dy <= r; dy++) {
      for (var i = (y + dy) * w + x - r, end = i + 2 * r; i <= end; i++, k++) {
        sum += out[k] = gray[i];
      }
    }
    final mean = sum / out.length;
    var squares = 0.0;
    for (var k = 0; k < out.length; k++) {
      final d = out[k] -= mean;
      squares += d * d;
    }
    return squares;
  }

  /// NCC of [patch] (mean removed, sum of squares [variance]) with the block of [gray] around ([x],
  /// [y]). 0 for a flat block.
  static double _ncc(Float64List patch, double variance, Float32List gray, int w, int x, int y, int r) {
    var sum = 0.0, squares = 0.0, dot = 0.0;
    for (var dy = -r, k = 0; dy <= r; dy++) {
      for (var i = (y + dy) * w + x - r, end = i + 2 * r; i <= end; i++, k++) {
        final v = gray[i];
        sum += v;
        squares += v * v;
        dot += patch[k] * v;
      }
    }
    final other = squares - sum * sum / patch.length;
    return other < _flat ? 0 : dot / math.sqrt(variance * other);
  }

  /// Offset of the vertex of a parabola through three points from the middle one.
  static double _peak(double before, double at, double after) {
    final curve = before - 2 * at + after;
    return curve == 0 ? 0 : ((before - after) / (2 * curve)).clamp(-1 / 2, 1 / 2);
  }
}
