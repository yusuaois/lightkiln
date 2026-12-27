import 'dart:math' as math;
import 'dart:typed_data';

import '../../core/constants/hdr_constants.dart';

/// Mertens exposure fusion, which needs no camera response curve.
///
/// Weight = contrast × saturation × well-exposedness, blended with Laplacian pyramids per RGB
/// channel. One float image of a large photo takes over 100 MB, so photos are added one at a time
/// and intermediate results are kept for a row or two only.
class HdrFusionService {
  HdrFusionService._();

  /// Lower limit of the weights, to avoid dividing by zero.
  static const double _weightEpsilon = 1e-6;

  /// Sigma of the Gaussian for well-exposedness.
  static const double _exposureSigma = 0.2;
  static const double _exposureSigmaSq2 = _exposureSigma * _exposureSigma * 2;

  /// Progress when the weights are done and when the three channels are blended.
  static const double _weighed = 0.4, _blended = 0.9;

  /// Tables for 8-bit values: → 0–1, → well-exposedness.
  static final Float64List _unit = Float64List.fromList([for (var v = 0; v < 256; v++) v / 255.0]);
  static final Float64List _wellExposed = Float64List.fromList([
    for (final v in _unit) math.exp(-((v - 0.5) * (v - 0.5)) / _exposureSigmaSq2),
  ]);

  /// Number of pyramid levels: halved until the short edge is below 16.
  ///
  /// With fewer levels the coarsest one still has detail, each photo wins in other places, and
  /// smooth skies get smoke-like patches.
  static int levelsFor(int w, int h) {
    var levels = 1;
    for (var side = math.min(w, h); side >= 16; side = (side + 1) ~/ 2) {
      levels++;
    }
    return levels;
  }

  /// Fuses RGBA [images] of equal size [w]×[h] and returns RGBA pixels. [onProgress] gets 0.0–1.0.
  static Uint8List fuse(List<Uint8List> images, int w, int h, {void Function(double)? onProgress}) {
    final n = images.length;
    if (n == 0) throw ArgumentError('No images');
    if (n == 1) return images[0];

    final pixelCount = w * h;
    // Size of each level.
    final sizes = [(w, h)];
    for (var l = levelsFor(w, h); l > 1; l--) {
      final (lw, lh) = sizes.last;
      sizes.add(((lw + 1) ~/ 2, (lh + 1) ~/ 2));
    }

    // Weights of each photo. The three channels share their Gaussian pyramids.
    final weights = <Float32List>[];
    for (int i = 0; i < n; i++) {
      weights.add(_computeWeight(images[i], w, h));
      onProgress?.call(_weighed * (i + 1) / n);
    }
    _normalizeWeights(weights, pixelCount);
    final weightPyramids = [for (final weight in weights) _gaussianPyramid(weight, sizes)];

    final result = Uint8List(pixelCount * 4);
    for (int ch = 0; ch < 3; ch++) {
      final blended = [for (final (lw, lh) in sizes) Float32List(lw * lh)];
      for (final (i, image) in images.indexed) {
        final data = Float32List(pixelCount);
        for (int p = 0, at = ch; p < pixelCount; p++, at += 4) {
          data[p] = _unit[image[at]];
        }
        _addWeighted(data, weightPyramids[i], sizes, blended);
        onProgress?.call(_weighed + (_blended - _weighed) * (ch * n + i + 1) / (3 * n));
      }
      final fused = _reconstruct(blended, sizes);
      for (int p = 0, at = ch; p < pixelCount; p++, at += 4) {
        final v = fused[p];
        result[at] = v <= 0 ? 0 : (v >= 1 ? 255 : (v * 255).round());
      }
    }

    for (int at = 3; at < result.length; at += 4) {
      result[at] = 255;
    }

    onProgress?.call(1.0);
    return result;
  }

  /// Weight = contrast × saturation × well-exposedness.
  ///
  /// Contrast is the Laplacian of the luminance, over neighbors inside the image only.
  static Float32List _computeWeight(Uint8List rgba, int w, int h) {
    final weight = Float32List(w * h);
    // Luminance of the previous, current and next row, used in turn.
    var above = Float64List(w), here = Float64List(w), below = Float64List(w);
    _luma(rgba, w, 0, here);
    // Round each factor to single precision before multiplying.
    final factors = Float32List(3);
    for (int y = 0; y < h; y++) {
      if (y < h - 1) _luma(rgba, w, y + 1, below);
      for (int x = 0, i = y * w, p = i * 4; x < w; x++, i++, p += 4) {
        double lap = 0;
        int count = 0;
        if (x > 0) {
          lap -= here[x - 1];
          count++;
        }
        if (x < w - 1) {
          lap -= here[x + 1];
          count++;
        }
        if (y > 0) {
          lap -= above[x];
          count++;
        }
        if (y < h - 1) {
          lap -= below[x];
          count++;
        }
        lap += count * here[x];
        factors[0] = lap.abs() + _weightEpsilon;

        final r = _unit[rgba[p]], g = _unit[rgba[p + 1]], b = _unit[rgba[p + 2]];
        final mean = (r + g + b) / 3.0;
        final variance = (r - mean) * (r - mean) + (g - mean) * (g - mean) + (b - mean) * (b - mean);
        factors[1] = math.sqrt(variance / 3.0) + _weightEpsilon;

        factors[2] = _wellExposed[rgba[p]] * _wellExposed[rgba[p + 1]] * _wellExposed[rgba[p + 2]] + _weightEpsilon;
        weight[i] = factors[0] * factors[1] * factors[2];
      }
      final spare = above;
      above = here;
      here = below;
      below = spare;
    }
    return weight;
  }

  /// Luminance of row [y], 0–255.
  static void _luma(Uint8List rgba, int w, int y, Float64List out) {
    for (int x = 0, p = y * w * 4; x < w; x++, p += 4) {
      out[x] = kLumaR * rgba[p] + kLumaG * rgba[p + 1] + kLumaB * rgba[p + 2];
    }
  }

  /// Scales the weights of each pixel to a sum of 1.
  static void _normalizeWeights(List<Float32List> weights, int pixelCount) {
    for (int i = 0; i < pixelCount; i++) {
      double sum = 0;
      for (final w in weights) {
        sum += w[i];
      }
      if (sum > 0) {
        for (final w in weights) {
          w[i] = w[i] / sum;
        }
      }
    }
  }

  /// Gaussian pyramid. The first level is [data] itself.
  static List<Float32List> _gaussianPyramid(Float32List data, List<(int, int)> sizes) {
    final pyramid = [data];
    for (int l = 0; l < sizes.length - 1; l++) {
      pyramid.add(_downsample(pyramid.last, sizes[l]));
    }
    return pyramid;
  }

  /// Adds the Laplacian pyramid of [data] times the weights to [blended], level by level.
  static void _addWeighted(
    Float32List data,
    List<Float32List> weights,
    List<(int, int)> sizes,
    List<Float32List> blended,
  ) {
    var current = data;
    for (int l = 0; l < sizes.length; l++) {
      final weight = weights[l], sum = blended[l];
      if (l == sizes.length - 1) {
        for (int i = 0; i < sum.length; i++) {
          sum[i] += current[i] * weight[i];
        }
        return;
      }
      final (w, h) = sizes[l];
      final down = _downsample(current, sizes[l]);
      final row = Float32List(w);
      for (int y = 0; y < h; y++) {
        _upsampleRow(down, sizes[l + 1], y, row);
        for (int x = 0, i = y * w; x < w; x++, i++) {
          row[x] = current[i] - row[x];
          sum[i] += row[x] * weight[i];
        }
      }
      current = down;
    }
  }

  /// Rebuilds the image from a Laplacian pyramid, in place of its finest level.
  static Float32List _reconstruct(List<Float32List> pyramid, List<(int, int)> sizes) {
    for (int l = sizes.length - 2; l >= 0; l--) {
      final (w, h) = sizes[l];
      final layer = pyramid[l];
      final row = Float32List(w);
      for (int y = 0; y < h; y++) {
        _upsampleRow(pyramid[l + 1], sizes[l + 1], y, row);
        for (int x = 0, i = y * w; x < w; x++, i++) {
          layer[i] += row[x];
        }
      }
    }
    return pyramid.first;
  }

  /// Downsamples with a 5×5 Gaussian ([1, 4, 6, 4, 1] in both directions), normalized by the
  /// weights inside the image. Smoother than averaging 2×2, with less aliasing after the
  /// reconstruction.
  static Float32List _downsample(Float32List src, (int, int) size) {
    final (w, h) = size;
    final nw = (w + 1) ~/ 2, nh = (h + 1) ~/ 2;
    final result = Float32List(nw * nh);
    // Five horizontally reduced rows, used in turn: a result row needs its own source row and two
    // on each side.
    final rows = [for (int i = 0; i < 5; i++) Float64List(nw)];
    final sum = Float64List(nw), across = Float64List(nw);
    for (int x = 0; x < nw; x++) {
      for (int d = -2; d <= 2; d++) {
        if (x * 2 + d >= 0 && x * 2 + d < w) across[x] += _tap5[d + 2];
      }
    }
    int ready = 0;
    for (int y = 0; y < nh; y++) {
      sum.fillRange(0, nw, 0);
      double down = 0;
      for (int d = -2; d <= 2; d++) {
        final from = y * 2 + d;
        if (from < 0 || from >= h) continue;
        for (; ready <= from; ready++) {
          _downsampleRow(src, ready * w, w, rows[ready % 5]);
        }
        final row = rows[from % 5];
        final k = _tap5[d + 2];
        down += k;
        for (int x = 0; x < nw; x++) {
          sum[x] += row[x] * k;
        }
      }
      for (int x = 0, i = y * nw; x < nw; x++, i++) {
        result[i] = sum[x] / (across[x] * down);
      }
    }
    return result;
  }

  static const List<double> _tap5 = [1, 4, 6, 4, 1];

  /// Reduces the row at [start] to half its width, not normalized.
  static void _downsampleRow(Float32List src, int start, int w, Float64List out) {
    for (int x = 0; x < out.length; x++) {
      final at = x * 2, p = start + at;
      if (at >= 2 && at + 2 < w) {
        out[x] = src[p - 2] + 4 * src[p - 1] + 6 * src[p] + 4 * src[p + 1] + src[p + 2];
        continue;
      }
      double sum = 0;
      for (int d = -2; d <= 2; d++) {
        if (at + d >= 0 && at + d < w) sum += src[p + d] * _tap5[d + 2];
      }
      out[x] = sum;
    }
  }

  /// Row [y] of the bilinear upsampling. Even positions fall on source pixels, odd ones halfway
  /// between two.
  static void _upsampleRow(Float32List src, (int, int) size, int y, Float32List out) {
    final (srcW, srcH) = size;
    final a = (y >> 1) * srcW, last = srcW - 1;
    final b = y.isEven ? a : math.min((y >> 1) + 1, srcH - 1) * srcW;
    for (int x = 0; x < out.length; x++) {
      final x0 = x >> 1, x1 = x.isEven || x0 == last ? x0 : x0 + 1;
      out[x] = (src[a + x0] + src[a + x1] + src[b + x0] + src[b + x1]) / 4;
    }
  }
}
