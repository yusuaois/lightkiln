import 'dart:math' as math;
import 'dart:typed_data';

import 'package:lightkiln/core/document/stroke.dart';
import 'package:lightkiln/core/geometry/raster_frame.dart';
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:lightkiln/retouch/retouch_runtime.dart';

/// Frozen copy of an earlier spot heal source search, used as a reference. Do not change the
/// algorithm.
///
/// Searches the sampling offset (C pixels, source = target + offset) on the retouched image below
/// the stroke, where [rgba] covers [frame], and returns null when there is no suitable candidate.
///
/// Score = (mean SSD of the luma detail between the ring around the target and the ring around the
/// candidate + detail energy inside the source stroke in excess of the target's ring) × (1 + 0.02 ·
/// distance / bounding radius). Luma detail is the luma minus a box mean with a radius of about one
/// brush tip.
///
/// The source stroke and the inner half of its ring must not touch the target stroke, judged by the
/// distance to the polyline.
///
/// The search tries all offsets inside a circle of radius `max(8 · bounds, 64 px)` in steps of half
/// a tip radius, then refines by 1 pixel around the five best. On a tie the first candidate met
/// wins.
Vec2? searchSpotHealOffsetHead({
  required Uint8List rgba,
  required RasterFrame frame,
  required Stroke stroke,
}) {
  final w = frame.width, h = frame.height;
  final sx = frame.width / frame.extent.width;
  final sy = frame.height / frame.extent.height;
  final pts = [
    for (var i = 0; i < stroke.points.length; i++)
      Vec2(frame.toPixelX(stroke.points.x(i)), frame.toPixelY(stroke.points.y(i))),
  ];
  if (pts.isEmpty) return null;
  final r = math.max(1.0, stroke.radius * math.sqrt(sx * sy));
  final band = math.max(2.0, 0.5 * r);
  // Halo of heal, the ring that determines the source membrane.
  final halo = healHalo(stroke) * math.sqrt(sx * sy);

  double distToPolyline(double x, double y) {
    final p = Vec2(x, y);
    if (pts.length == 1) return (p - pts[0]).length;
    var best = double.infinity;
    for (var i = 0; i + 1 < pts.length; i++) {
      final a = pts[i], ab = pts[i + 1] - a;
      final l2 = ab.dot(ab);
      final t = l2 == 0 ? 0.0 : ((p - a).dot(ab) / l2).clamp(0.0, 1.0);
      best = math.min(best, (p - (a + ab * t)).length);
    }
    return best;
  }

  var minX = double.infinity, minY = double.infinity;
  var maxX = double.negativeInfinity, maxY = double.negativeInfinity;
  for (final p in pts) {
    minX = math.min(minX, p.x);
    minY = math.min(minY, p.y);
    maxX = math.max(maxX, p.x);
    maxY = math.max(maxY, p.y);
  }
  final pad = r + math.max(band, halo);
  final x0 = math.max(0, (minX - pad).floor()), y0 = math.max(0, (minY - pad).floor());
  final x1 = math.min(w - 1, (maxX + pad).ceil()), y1 = math.min(h - 1, (maxY + pad).ceil());
  // Ring around the target, as pixel indices of the search image.
  final ring = <int>[];
  for (var y = y0; y <= y1; y++) {
    for (var x = x0; x <= x1; x++) {
      final d = distToPolyline(pixelCenter(x), pixelCenter(y));
      if (d > r && d <= r + band) ring.add(y * w + x);
    }
  }
  if (ring.isEmpty) return null;
  // Luma detail: luma minus box mean, from an integral image.
  final k = math.max(1, r.round());
  final lum = Float64List(w * h);
  for (var i = 0; i < w * h; i++) {
    lum[i] = 0.2126 * rgba[i * 4] + 0.7152 * rgba[i * 4 + 1] + 0.0722 * rgba[i * 4 + 2];
  }
  final integral = Float64List((w + 1) * (h + 1));
  for (var y = 0; y < h; y++) {
    var row = 0.0;
    for (var x = 0; x < w; x++) {
      row += lum[y * w + x];
      integral[(y + 1) * (w + 1) + x + 1] = integral[y * (w + 1) + x + 1] + row;
    }
  }
  final detail = Float64List(w * h);
  for (var y = 0; y < h; y++) {
    final ya = math.max(0, y - k), yb = math.min(h, y + k + 1);
    for (var x = 0; x < w; x++) {
      final xa = math.max(0, x - k), xb = math.min(w, x + k + 1);
      final sum = integral[yb * (w + 1) + xb] - integral[ya * (w + 1) + xb] -
          integral[yb * (w + 1) + xa] + integral[ya * (w + 1) + xa];
      detail[y * w + x] = lum[y * w + x] - sum / ((xb - xa) * (yb - ya));
    }
  }
  var ringEnergy = 0.0;
  for (final i in ring) {
    ringEnergy += detail[i] * detail[i];
  }
  ringEnergy /= ring.length;
  final bw = x1 - x0 + 1, bh = y1 - y0 + 1;
  final ext = math.max(bw, bh) / 2;

  // Footprint: a mask of the target stroke (d ≤ r plus half a sampling step), sparse samples of the
  // source stroke with the inner half of the halo (d ≤ r + halo / 2), and sparse samples inside the
  // source stroke (d ≤ r).
  final cstep = math.max(1, (r / 3).round());
  final targetCore = Uint8List(w * h);
  final sourceFoot = <int>[];
  final coreSamples = <int>[];
  for (var y = y0; y <= y1; y++) {
    for (var x = x0; x <= x1; x++) {
      final d = distToPolyline(pixelCenter(x), pixelCenter(y));
      final i = y * w + x;
      if (d <= r + cstep / 2) targetCore[i] = 1;
      final sampled = (x - x0) % cstep == 0 && (y - y0) % cstep == 0;
      if (sampled && d <= r + halo / 2) sourceFoot.add(i);
      if (sampled && d <= r) coreSamples.add(i);
    }
  }
  if (coreSamples.isEmpty) {
    // Tiny stroke that the sampling grid missed: use the pixel of its first point.
    final px = pts.first.x.floor().clamp(0, w - 1), py = pts.first.y.floor().clamp(0, h - 1);
    coreSamples.add(py * w + px);
  }

  double? score(int dx, int dy) {
    // The source area with its ring must lie inside the image and not overlap the target.
    if (x0 + dx < 0 || y0 + dy < 0 || x1 + dx >= w || y1 + dy >= h) return null;
    final shift = dy * w + dx;
    for (final i in sourceFoot) {
      if (targetCore[i + shift] != 0) return null;
    }
    var ssd = 0.0;
    for (final i in ring) {
      final d = detail[i] - detail[i + shift];
      ssd += d * d;
    }
    var energy = 0.0;
    for (final i in coreSamples) {
      energy += detail[i + shift] * detail[i + shift];
    }
    energy /= coreSamples.length;
    // Mean SSD plus excess energy inside, slightly preferring close candidates.
    final dist = math.sqrt((dx * dx + dy * dy).toDouble());
    return (ssd / ring.length + math.max(0.0, energy - ringEnergy)) * (1 + 0.02 * dist / ext);
  }

  final reach = math.max(8 * ext, 64.0).round();
  final step = math.max(1, (r / 2).round());
  final coarse = <(double, int, int)>[];
  for (var dy = -reach; dy <= reach; dy += step) {
    for (var dx = -reach; dx <= reach; dx += step) {
      if (dx * dx + dy * dy > reach * reach) continue;
      final s = score(dx, dy);
      if (s != null) coarse.add((s, dx, dy));
    }
  }
  if (coarse.isEmpty) return null;
  // Stable sort: ties keep the scan order.
  final order = List.generate(coarse.length, (i) => i)
    ..sort((a, b) {
      final c = coarse[a].$1.compareTo(coarse[b].$1);
      return c != 0 ? c : a.compareTo(b);
    });
  var best = coarse[order.first];
  for (final idx in order.take(5)) {
    final (_, cx, cy) = coarse[idx];
    for (var dy = cy - step; dy <= cy + step; dy++) {
      for (var dx = cx - step; dx <= cx + step; dx++) {
        final s = score(dx, dy);
        if (s != null && s < best.$1) best = (s, dx, dy);
      }
    }
  }
  return Vec2(best.$2 / sx, best.$3 / sy);
}
