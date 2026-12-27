// Scenes for the HDR alignment and fusion tests: computed textures and skies. The view after the
// camera has turned is computed directly too, without resampling.

import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui';

import 'package:lightkiln/services/hdr/image_warper.dart';
import 'package:lightkiln/services/hdr/transform_estimator.dart';

const identity3 = [1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0];

List<double> translation(double x, double y) => [1, 0, x, 0, 1, y, 0, 0, 1];

/// Zooms by [k] about the image center.
List<double> zoomed(double k, int w, int h) {
  final x = (w - 1) / 2, y = (h - 1) / 2;
  return [k, 0, x - k * x, 0, k, y - k * y, 0, 0, 1];
}

/// Maps the reference view to a camera turned by [pan], [tilt] and [roll] degrees. [focal] is the
/// equivalent focal length in millimeters.
List<double> cameraTurn(int w, int h, double focal, double pan, double tilt, double roll) {
  final [a, b, c] = [
    for (final v in [pan, tilt, roll]) v * math.pi / 180,
  ];
  final k = focal / 36 * math.max(w, h), cx = (w - 1) / 2, cy = (h - 1) / 2;
  final toRay = [1 / k, 0.0, -cx / k, 0.0, 1 / k, -cy / k, 0.0, 0.0, 1.0];
  final toPixel = [k, 0.0, cx, 0.0, k, cy, 0.0, 0.0, 1.0];
  final ry = [math.cos(a), 0.0, math.sin(a), 0.0, 1.0, 0.0, -math.sin(a), 0.0, math.cos(a)];
  final rx = [1.0, 0.0, 0.0, 0.0, math.cos(b), -math.sin(b), 0.0, math.sin(b), math.cos(b)];
  final rz = [math.cos(c), -math.sin(c), 0.0, math.sin(c), math.cos(c), 0.0, 0.0, 0.0, 1.0];
  final m = [toPixel, rz, rx, ry, toRay].reduce(TransformEstimator.multiply);
  return [for (final v in m) v / m[8]];
}

List<double> inverse(List<double> m) {
  final out = ImageWarper.invert(m)!;
  return [for (final v in out) v / out[8]];
}

/// Pseudorandom value at an integer lattice point, 0–1.
double lattice(int x, int y, int seed) {
  var h = (x * 374761393 + y * 668265263 + seed * 1442695041) & 0xffffffff;
  h = ((h ^ (h >> 13)) * 1274126177) & 0xffffffff;
  return ((h ^ (h >> 16)) & 0xffff) / 65535;
}

/// Noise that interpolates smoothly between lattice points, 0–1.
double noise(double x, double y, int seed) {
  final xi = x.floor(), yi = y.floor();
  final fx = x - xi, fy = y - yi;
  final u = fx * fx * (3 - 2 * fx), v = fy * fy * (3 - 2 * fy);
  final top = lattice(xi, yi, seed) * (1 - u) + lattice(xi + 1, yi, seed) * u;
  final bottom = lattice(xi, yi + 1, seed) * (1 - u) + lattice(xi + 1, yi + 1, seed) * u;
  return top * (1 - v) + bottom * v;
}

/// Texture in 0–255. [toScene] maps pixels to scene coordinates, where the luminance is evaluated
/// and multiplied by [gain] (exposure).
Uint8List texture(int w, int h, {List<double> toScene = identity3, double gain = 1}) {
  final out = Uint8List(w * h);
  for (var y = 0, i = 0; y < h; y++) {
    for (var x = 0; x < w; x++, i++) {
      final p = TransformEstimator.apply(toScene, Offset(x.toDouble(), y.toDouble()));
      final v =
          0.5 * noise(p.dx / 37, p.dy / 37, 1) +
          0.3 * noise(p.dx / 13, p.dy / 13, 2) +
          0.2 * noise(p.dx / 6, p.dy / 6, 3);
      out[i] = (math.pow((v * gain).clamp(0.0, 1.0), 0.7) * 255).round();
    }
  }
  return out;
}

/// Gray to opaque RGBA.
Uint8List grayRgba(Uint8List gray) {
  final out = Uint8List(gray.length * 4);
  for (var i = 0; i < gray.length; i++) {
    out.setAll(i * 4, [gray[i], gray[i], gray[i], 255]);
  }
  return out;
}

/// Gray to RGBA with different channels. The fusion weights by saturation, which is zero without
/// color.
Uint8List tinted(Uint8List gray) {
  final out = Uint8List(gray.length * 4);
  for (var i = 0; i < gray.length; i++) {
    final v = gray[i];
    out.setAll(i * 4, [v, (v * 0.9 + 10).floor(), (v * 0.7 + 30).floor(), 255]);
  }
  return out;
}

/// Smooth sky, exposed [stops] stops brighter.
Uint8List sky(int w, int h, double stops) {
  final out = Uint8List(w * h * 4);
  for (var y = 0, i = 0; y < h; y++) {
    for (var x = 0; x < w; x++, i += 4) {
      final base = 0.86 + 0.08 * y / (h - 1) + 0.03 * math.sin(9 * x / (w - 1));
      final v = math.pow(math.min(math.pow(base, 2.2) * math.pow(2, stops), 1), 1 / 2.2) * 255;
      out.setAll(i, [(v * 0.97).round(), v.round(), math.min(v * 1.03, 255).round(), 255]);
    }
  }
  return out;
}

/// Largest ripple on an image that should be smooth, in units of the green channel: averages 8×8
/// blocks into a small image, subtracts its 15×15 mean, and ignores 12 cells along the border.
double ripple(Uint8List rgba, int width, int height) {
  final w = width ~/ 8, h = height ~/ 8;
  final small = Float64List(w * h);
  for (var y = 0; y < h * 8; y++) {
    for (var x = 0; x < w * 8; x++) {
      small[y ~/ 8 * w + x ~/ 8] += rgba[(y * width + x) * 4 + 1] / 64;
    }
  }
  var worst = 0.0;
  for (var y = 12; y < h - 12; y++) {
    for (var x = 12; x < w - 12; x++) {
      var sum = 0.0;
      for (var dy = -7; dy <= 7; dy++) {
        for (var dx = -7; dx <= 7; dx++) {
          sum += small[(y + dy) * w + x + dx];
        }
      }
      worst = math.max(worst, (small[y * w + x] - sum / 225).abs());
    }
  }
  return worst;
}

/// Largest distance in pixels between [matrix] and [truth] at the four corners and the center.
double cornerError(List<double> matrix, List<double> truth, int w, int h) {
  final x = w - 1.0, y = h - 1.0;
  return [
    for (final p in [Offset.zero, Offset(x, 0), Offset(0, y), Offset(x, y), Offset(x / 2, y / 2)])
      (TransformEstimator.apply(matrix, p) - TransformEstimator.apply(truth, p)).distance,
  ].reduce(math.max);
}
