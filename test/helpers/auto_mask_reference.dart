// Dart reference for the coverage of a stroke with a color gate (dab_coverage_gated.frag): float64,
// pixel by pixel and chunk by chunk as the shader defines it, quantized where the shader writes 8
// bits (fRun and aRun after every chunk). With [gated] false the gate is always 1, which gives
// dab_coverage.frag.
//
// The polyline and its chunks come from the product's [StrokePolyline] (points too close together
// are merged, 32 points per chunk) and the reference colors from [strokeRefColors]. The tip curve,
// the deposit integral, the gate and the compositing of chunks are written again here.
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:lightkiln/core/document/stroke.dart';
import 'package:lightkiln/core/geometry/raster_frame.dart';
import 'package:lightkiln/render/raster/stroke_rasterizer.dart';

/// Result at one pixel: fRun and aRun (k / 255) up to the last chunk evaluated, and the alpha drawn
/// into an empty canvas (0..1, opacity · c).
typedef AutoMaskRefValue = ({double fRun, double aRun, double alpha});

final class AutoMaskReference {
  final StrokePolyline line;
  final double hardness, opacity, tolerance;
  final bool gated;

  /// Reference color of every original point of the stroke, 3 bytes each.
  final Uint8List refs;

  /// A block of the canonical layer (RGBA8) that starts at [guideLeft], [guideTop] and is
  /// [guideWidth] wide. [layer] is the extent of the canonical layer on the canvas (left, top,
  /// right, bottom).
  final Uint8List guide;
  final int guideLeft, guideTop, guideWidth;
  final (int, int, int, int) layer;

  static const double aa = kStrokeAaPx;

  AutoMaskReference(
    Stroke stroke,
    RasterFrame frame, {
    required this.tolerance,
    required this.refs,
    required this.guide,
    required this.guideLeft,
    required this.guideTop,
    required this.guideWidth,
    required this.layer,
    this.gated = true,
  }) : line = StrokePolyline.of(stroke, frame),
       hardness = stroke.hardness.clamp(0.0, 1.0),
       opacity = stroke.opacity.clamp(0.0, 1.0);

  static double q8(double v) => (v.clamp(0.0, 1.0) * 255 + 0.5).floorToDouble() / 255;

  (double, double) _edges(double radius) {
    final r = math.max(radius, 1e-4);
    final w = (1 - hardness) * r;
    final e = math.max(0.0, aa - w) * 0.5;
    return (math.max(r - w - e, 0.0), r + e);
  }

  static double _tipF(double d, (double, double) io) {
    if (d <= io.$1) return 1;
    if (d >= io.$2) return 0;
    final t = ((d - io.$1) / (io.$2 - io.$1)).clamp(0.0, 1.0);
    return 1 - t * t * (3 - 2 * t);
  }

  double _area(double radius) => math.max(radius, 0.0) * (1 + hardness);

  double _tipValue(double d, double radius) {
    final area = _area(radius);
    if (area < aa) return _tipF(d, (0, aa)) * area / aa;
    return _tipF(d, _edges(radius));
  }

  static double _ring(double lo, double hi, double h, (double, double) io) {
    if (hi <= lo) return 0;
    final mid = 0.5 * (lo + hi), hw = 0.5 * (hi - lo), h2 = h * h;
    double f(double u) => _tipF(math.sqrt(h2 + u * u), io);
    return (0.3478548451 * f(mid - hw * 0.8611363116) +
            0.6521451549 * f(mid - hw * 0.3399810436) +
            0.6521451549 * f(mid + hw * 0.3399810436) +
            0.3478548451 * f(mid + hw * 0.8611363116)) *
        hw;
  }

  /// ∫ f(d(p, ·)) ds over the segment a→b.
  static double _segment(double px, double py, double ax, double ay, double bx, double by, (double, double) io) {
    final abx = bx - ax, aby = by - ay;
    final len = math.sqrt(abx * abx + aby * aby);
    if (len < 1e-6) return 0;
    final dx = abx / len, dy = aby / len;
    final apx = px - ax, apy = py - ay;
    final s0 = apx * dx + apy * dy;
    final h = (apx * dy - apy * dx).abs();
    if (h >= io.$2) return 0;
    final u0 = -s0, u1 = len - s0;
    final aOut = math.sqrt(math.max(io.$2 * io.$2 - h * h, 0.0));
    if (h < io.$1) {
      final aIn = math.sqrt(math.max(io.$1 * io.$1 - h * h, 0.0));
      final core = math.max(0.0, math.min(u1, aIn) - math.max(u0, -aIn));
      return core + _ring(math.max(u0, -aOut), math.min(u1, -aIn), h, io) + _ring(math.max(u0, aIn), math.min(u1, aOut), h, io);
    }
    return _ring(math.max(u0, -aOut), math.min(u1, aOut), h, io);
  }

  /// Color of canvas pixel (x, y) in the canonical layer. Outside the layer the edge texel is used.
  (double, double, double) pixelColor(int x, int y) {
    final cx = x.clamp(layer.$1, layer.$3 - 1), cy = y.clamp(layer.$2, layer.$4 - 1);
    final o = ((cy - guideTop) * guideWidth + (cx - guideLeft)) * 4;
    return (guide[o].toDouble(), guide[o + 1].toDouble(), guide[o + 2].toDouble());
  }

  (double, double, double) _ref(int i) {
    final o = line.index[i] * 3;
    return (refs[o].toDouble(), refs[o + 1].toDouble(), refs[o + 2].toDouble());
  }

  double _gate((double, double, double) pc, (double, double, double) ref) {
    if (!gated) return 1;
    final dr = pc.$1 - ref.$1, dg = pc.$2 - ref.$2, db = pc.$3 - ref.$3;
    final t = math.sqrt(dr * dr + dg * dg + db * db) / (255 * math.sqrt(3)) / tolerance.clamp(0.01, 1.0);
    if (t <= 0) return 1;
    if (t >= 1) return 0;
    return 1 - t * t * (3 - 2 * t);
  }

  static (double, double, double) _mid((double, double, double) a, (double, double, double) b) =>
      ((a.$1 + b.$1) * 0.5, (a.$2 + b.$2) * 0.5, (a.$3 + b.$3) * 0.5);

  /// Value at pixel (x, y) after evaluating [chunks] in order (indices of [StrokePolyline.chunkAt];
  /// all of them when null).
  ///
  /// [from] is the (fRun, aRun) reached by earlier groups.
  AutoMaskRefValue at(int x, int y, {Iterable<int>? chunks, (double, double) from = (0, 0)}) {
    final px = x + 0.5, py = y + 0.5;
    final last = line.length - 1;
    final accum = line.needsAccum;
    final pc = gated ? pixelColor(x, y) : (0.0, 0.0, 0.0);
    var fRun = from.$1, aRun = from.$2;
    for (final ci in chunks ?? [for (var i = 0; i < line.chunkCount; i++) i]) {
      final (:start, :end) = line.chunkAt(ci);
      final count = end - start;
      final isStart = start == 0 ? 1.0 : 0.0, isEnd = end - 1 == last ? 1.0 : 0.0;
      var fMax = 0.0, logT = 0.0, thinT = 0.0, thinK = 0.0;
      if (count == 1) {
        final r = line.r[start], area = _area(r);
        final d = math.sqrt((px - line.x[start]) * (px - line.x[start]) + (py - line.y[start]) * (py - line.y[start]));
        if (area < aa) {
          final f = _tipF(d, (0, aa));
          fMax = f * area / aa;
          thinT = line.logFlow[start] * f * (isStart + isEnd) * 0.5;
          thinK = thinT * area / aa;
        } else {
          final f = _tipF(d, _edges(r));
          fMax = f;
          logT = line.logFlow[start] * f * (isStart + isEnd) * 0.5;
        }
        final g0 = _gate(pc, _ref(start));
        fMax *= g0;
        logT *= g0;
        thinT *= g0;
        thinK *= g0;
      } else {
        var sameRadius = true;
        for (var i = start; i < end; i++) {
          if (line.r[i] != line.r[start]) sameRadius = false;
        }
        for (var i = start; i < end - 1; i++) {
          final ax = line.x[i], ay = line.y[i], bx = line.x[i + 1], by = line.y[i + 1];
          // Pixels this segment cannot reach: tip value and deposit are both exactly 0.
          final reach = math.max(line.r[i], line.r[i + 1]) + aa;
          if (px < math.min(ax, bx) - reach || px > math.max(ax, bx) + reach || py < math.min(ay, by) - reach || py > math.max(ay, by) + reach) {
            continue;
          }
          final gs = _gate(pc, _mid(_ref(i), _ref(i + 1)));
          if (accum) {
            final r = 0.5 * (line.r[i] + line.r[i + 1]), area = _area(r);
            final lf = 0.5 * (line.logFlow[i] + line.logFlow[i + 1]);
            if (area < aa) {
              final v = lf * _segment(px, py, ax, ay, bx, by, (0, aa)) * (2 * (1 + hardness)) / aa * gs;
              thinT += v;
              thinK += v * area / aa;
            } else {
              logT += lf * _segment(px, py, ax, ay, bx, by, _edges(r)) / math.max(0.5 * r, 1e-3) * gs;
            }
          }
          final abx = bx - ax, aby = by - ay, l2 = abx * abx + aby * aby;
          final t = l2 > 1e-12 ? (((px - ax) * abx + (py - ay) * aby) / l2).clamp(0.0, 1.0) : 0.0;
          final dx = px - (ax + abx * t), dy = py - (ay + aby * t);
          final d = math.sqrt(dx * dx + dy * dy);
          fMax = math.max(fMax, _tipValue(d, sameRadius ? line.r[start] : line.r[i] + (line.r[i + 1] - line.r[i]) * t) * gs);
        }
        if (accum) {
          double cap(int i, double on, double g) {
            final d = math.sqrt((px - line.x[i]) * (px - line.x[i]) + (py - line.y[i]) * (py - line.y[i]));
            final area = _area(line.r[i]);
            if (area < aa) {
              final v = on * line.logFlow[i] * 0.5 * _tipF(d, (0, aa)) * g;
              thinT += v;
              thinK += v * area / aa;
              return 0;
            }
            return on * line.logFlow[i] * 0.5 * _tipF(d, _edges(line.r[i])) * g;
          }

          logT += cap(start, isStart, _gate(pc, _ref(start)));
          logT += cap(last, isEnd, _gate(pc, _ref(last)));
        }
      }
      fRun = q8(math.max(fRun, fMax.clamp(0.0, 1.0)));
      if (accum) {
        final a = (1 - math.exp(math.min(logT, 0.0))).clamp(0.0, 1.0);
        var prev = aRun;
        if (thinT < 0) {
          final a2 = (1 - math.exp(thinT)).clamp(0.0, 1.0);
          final k2 = (thinK / thinT).clamp(0.0, 1.0);
          prev = prev + a2 * math.max(k2 - prev, 0.0);
        }
        aRun = q8(a + prev - a * prev);
      }
    }
    final c = accum ? math.min(fRun, aRun) : fRun;
    return (fRun: fRun, aRun: aRun, alpha: (opacity * c).clamp(0.0, 1.0));
  }
}
