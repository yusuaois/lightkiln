// Frozen copy of an earlier `searchSpotHealOffset` (lib/retouch/spot_heal_search.dart), kept as the
// reference for scoring on several workers: the chosen offset and the five best coarse candidates
// (position, raw bits of the score, order) must match it bit for bit
// (test/retouch/spot_heal_parallel_test.dart).
//
// It differs from the original in three ways: package imports, the suffix `At6da6d55` on the two
// public functions, and the parameter [onCoarseTop], which receives the five best coarse candidates
// (score, dx, dy). Do not change the algorithm here.

import 'dart:math' as math;
import 'dart:typed_data';

import 'package:lightkiln/core/document/stroke.dart';
import 'package:lightkiln/core/geometry/raster_frame.dart';
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:lightkiln/render/tiles/tile_id.dart';
import 'package:lightkiln/retouch/retouch_runtime.dart';

/// Searches the source of a spot heal on the retouched image below the stroke and returns the
/// sampling offset in C pixels (source = target + offset), or null when there is no suitable
/// candidate.
///
/// [rgba] holds the pixels of [window] within the search [frame], or of the whole frame when
/// [window] is null. The search reads only the area around the stroke ([spotHealSearchWindow]), and
/// [window] must contain it. Offset and scores do not depend on where the window starts, because
/// the luma detail is computed with integer sums.
///
/// Score = (mean SSD of the luma detail between the ring around the target and the ring around the
/// candidate + detail energy inside the source stroke in excess of the target's ring) × (1 + 0.02 ·
/// distance / bounding radius).
/// - Luma detail is the luma minus a box mean with a radius of about one brush tip. The membrane
///   matches colors at the border (M_T − M_S in `heal.frag`), so a color gradient of the background
///   must not influence the choice, while lines and textures must line up.
/// - The energy term rejects sources whose ring matches but whose inside has strong texture, such
///   as twigs or leaves. Healing would copy that texture into a smooth area.
///
/// The source stroke and the inner half of its ring (half the heal halo, which mostly determines
/// the source membrane M_S) must not touch the target stroke, judged by the distance to the
/// polyline. Judging by bounding boxes would push the source of a long diagonal stroke far away. A
/// ring that covers the blemish would bring it back inverted through S + M_T − M_S. Requiring the
/// whole halo to be clear would often exclude the parallel position right next to the stroke, and
/// the outer half has little influence on the membrane.
///
/// The search has two stages: all offsets inside a circle of radius `max(8 · bounds, 64 px)` in
/// steps of half a tip radius, so that periodic textures such as grids can line up, then a
/// refinement by 1 pixel around the five best. It is deterministic; on a tie the first candidate
/// met wins. The result is written into the document (`SpotHealData.offset`) and rendering does not
/// search again.
///
/// A candidate is abandoned once its score can no longer make the top five (or beat the best, when
/// refining). The SSD only grows and the other terms are not negative, so this does not change the
/// result.
Vec2? searchSpotHealOffsetAt6da6d55({
  required Uint8List rgba,
  required RasterFrame frame,
  required Stroke stroke,
  TileRect? window,
  void Function(List<(double, int, int)> top)? onCoarseTop,
}) {
  final g = _SpotGeometry.of(frame, stroke);
  if (g == null) return null;
  final w = frame.width, h = frame.height;
  final win = window ?? TileRect(0, 0, w, h);
  final ww = win.width, wh = win.height, wl = win.left, wt = win.top;
  assert(rgba.length == ww * wh * 4, '${rgba.length ~/ 4} pixels, but [window] is $ww×$wh');
  assert(win.contains(g.window), '[window] $win does not contain the area the search reads, ${g.window}');
  final x0 = g.x0, y0 = g.y0, x1 = g.x1, y1 = g.y1;
  final r = g.r, band = g.band, halo = g.halo;

  // Distance to the polyline for every pixel of the bounding box.
  final bw = x1 - x0 + 1, bh = y1 - y0 + 1;
  final dist = Float64List(bw * bh);
  for (var y = y0; y <= y1; y++) {
    for (var x = x0; x <= x1; x++) {
      dist[(y - y0) * bw + (x - x0)] = g.distToPolyline(pixelCenter(x), pixelCenter(y));
    }
  }
  // Ring around the target, as pixel indices of this window.
  final ringList = <int>[];
  for (var y = y0; y <= y1; y++) {
    for (var x = x0; x <= x1; x++) {
      final d = dist[(y - y0) * bw + (x - x0)];
      if (d > r && d <= r + band) ringList.add((y - wt) * ww + (x - wl));
    }
  }
  if (ringList.isEmpty) return null;
  final ring = Int32List.fromList(ringList);

  // Luma detail: luma minus box mean, from an integral image. Luma is an integer in units of
  // 1/10000 (2126 R + 7152 G + 722 B), so sums are exact and the detail of a pixel depends only on
  // the pixels in its box. Boxes are cut at the frame's edge. On window edges inside the frame,
  // boxes within k pixels are cut by [window] too, but the search never reads those pixels (see
  // [spotHealSearchWindow]).
  final k = g.k;
  final lum = Float64List(ww * wh);
  for (var i = 0; i < ww * wh; i++) {
    lum[i] = (2126 * rgba[i * 4] + 7152 * rgba[i * 4 + 1] + 722 * rgba[i * 4 + 2]).toDouble();
  }
  final iw = ww + 1;
  final integral = Float64List(iw * (wh + 1));
  for (var y = 0; y < wh; y++) {
    var row = 0.0;
    for (var x = 0; x < ww; x++) {
      row += lum[y * ww + x];
      integral[(y + 1) * iw + x + 1] = integral[y * iw + x + 1] + row;
    }
  }
  final detail = Float64List(ww * wh);
  for (var y = 0; y < wh; y++) {
    final ya = math.max(0, y - k), yb = math.min(wh, y + k + 1);
    for (var x = 0; x < ww; x++) {
      final xa = math.max(0, x - k), xb = math.min(ww, x + k + 1);
      final sum = integral[yb * iw + xb] - integral[ya * iw + xb] - integral[yb * iw + xa] + integral[ya * iw + xa];
      final area = (xb - xa) * (yb - ya);
      detail[y * ww + x] = (lum[y * ww + x] * area - sum) / (10000.0 * area);
    }
  }
  final ringN = ring.length;
  var ringEnergy = 0.0;
  for (var j = 0; j < ringN; j++) {
    final d = detail[ring[j]];
    ringEnergy += d * d;
  }
  ringEnergy /= ringN;
  final ext = math.max(bw, bh) / 2;

  // Footprints: a bitmap of the target stroke (d ≤ r, with half a sampling step of slack), sparse
  // samples of the source stroke with the inner half of its halo (d ≤ r + halo / 2), and sparse
  // samples inside the source stroke (d ≤ r).
  final cstep = math.max(1, (r / 3).round());
  final targetCore = Uint8List(ww * wh);
  final footList = <int>[];
  final coreList = <int>[];
  for (var y = y0; y <= y1; y++) {
    for (var x = x0; x <= x1; x++) {
      final d = dist[(y - y0) * bw + (x - x0)];
      final i = (y - wt) * ww + (x - wl);
      if (d <= r + cstep / 2) targetCore[i] = 1;
      final sampled = (x - x0) % cstep == 0 && (y - y0) % cstep == 0;
      if (sampled && d <= r + halo / 2) footList.add(i);
      if (sampled && d <= r) coreList.add(i);
    }
  }
  if (coreList.isEmpty) {
    // A tiny stroke may contain no sample: use the pixel of its first point.
    final px = g.firstX.floor().clamp(0, w - 1), py = g.firstY.floor().clamp(0, h - 1);
    coreList.add((py - wt) * ww + (px - wl));
  }
  final foot = Int32List.fromList(footList);
  final core = Int32List.fromList(coreList);
  final coreN = core.length;

  // Score of candidate (dx, dy). Null when it is invalid (leaves the image, touches the target) or
  // when the score cannot be below [limit].
  double? score(int dx, int dy, double limit) {
    // The source area including its ring must lie inside the image and must not overlap the target.
    if (x0 + dx < 0 || y0 + dy < 0 || x1 + dx >= w || y1 + dy >= h) return null;
    final shift = dy * ww + dx;
    for (var j = 0; j < foot.length; j++) {
      if (targetCore[foot[j] + shift] != 0) return null;
    }
    // Mean SSD plus excess energy inside, with a slight preference for nearby sources.
    final far = math.sqrt((dx * dx + dy * dy).toDouble());
    final near = 1 + 0.02 * far / ext;
    var ssd = 0.0;
    for (var j = 0; j < ringN; j++) {
      final i = ring[j];
      final d = detail[i] - detail[i + shift];
      ssd += d * d;
      if ((j & 63) == 63 && ssd / ringN * near >= limit) return null;
    }
    var energy = 0.0;
    for (var j = 0; j < coreN; j++) {
      final d = detail[core[j] + shift];
      energy += d * d;
    }
    energy /= coreN;
    return (ssd / ringN + math.max(0.0, energy - ringEnergy)) * near;
  }

  // Coarse search: keep the five best, ordered by (score, order met).
  final reach = g.reach, step = g.step;
  final top = <(double, int, int)>[];
  for (var dy = -reach; dy <= reach; dy += step) {
    for (var dx = -reach; dx <= reach; dx += step) {
      if (dx * dx + dy * dy > reach * reach) continue;
      final full = top.length == 5;
      final s = score(dx, dy, full ? top.last.$1 : double.infinity);
      // A tie with the fifth goes after it.
      if (s == null || (full && s >= top.last.$1)) continue;
      var at = top.length;
      while (at > 0 && top[at - 1].$1 > s) {
        at--;
      }
      top.insert(at, (s, dx, dy));
      if (top.length > 5) top.removeLast();
    }
  }
  onCoarseTop?.call(List.of(top));
  if (top.isEmpty) return null;
  var best = top.first;
  for (final (_, cx, cy) in top) {
    for (var dy = cy - step; dy <= cy + step; dy++) {
      for (var dx = cx - step; dx <= cx + step; dx++) {
        final s = score(dx, dy, best.$1);
        if (s != null && s < best.$1) best = (s, dx, dy);
      }
    }
  }
  return Vec2(best.$2 / g.sx, best.$3 / g.sy);
}

/// The pixels of [frame] that [searchSpotHealOffset] reads when it searches the source of [stroke],
/// or null when the stroke has no points.
///
/// It is the bounding box of the stroke and its ring, grown on every side by the search radius, one
/// refinement step and the box radius of the luma detail, and clipped to the frame.
TileRect? spotHealSearchWindowAt6da6d55(RasterFrame frame, Stroke stroke) => _SpotGeometry.of(frame, stroke)?.window;

/// Quantities of one search fixed by the frame and the stroke, in pixels of the search image.
class _SpotGeometry {
  final double sx, sy;

  /// Vertices of the polyline, and the direction and squared length of its segments.
  final Float64List px, py;
  final double r, band, halo;

  /// Bounding box of the stroke and its ring, inclusive, clipped to the frame.
  final int x0, y0, x1, y1;
  final int k, reach, step;
  final TileRect window;

  _SpotGeometry._(
    this.sx,
    this.sy,
    this.px,
    this.py,
    this.r,
    this.band,
    this.halo,
    this.x0,
    this.y0,
    this.x1,
    this.y1,
    this.k,
    this.reach,
    this.step,
    this.window,
  );

  double get firstX => px[0];
  double get firstY => py[0];

  static _SpotGeometry? of(RasterFrame frame, Stroke stroke) {
    final w = frame.width, h = frame.height;
    final sx = frame.width / frame.extent.width;
    final sy = frame.height / frame.extent.height;
    final n = stroke.points.length;
    if (n == 0) return null;
    final px = Float64List(n), py = Float64List(n);
    var minX = double.infinity, minY = double.infinity;
    var maxX = double.negativeInfinity, maxY = double.negativeInfinity;
    for (var i = 0; i < n; i++) {
      final x = px[i] = frame.toPixelX(stroke.points.x(i));
      final y = py[i] = frame.toPixelY(stroke.points.y(i));
      minX = math.min(minX, x);
      minY = math.min(minY, y);
      maxX = math.max(maxX, x);
      maxY = math.max(maxY, y);
    }
    final r = math.max(1.0, stroke.radius * math.sqrt(sx * sy));
    final band = math.max(2.0, 0.5 * r);
    // Heal halo: the ring from which the source membrane is computed.
    final halo = healHalo(stroke) * math.sqrt(sx * sy);
    final pad = r + math.max(band, halo);
    final x0 = math.max(0, (minX - pad).floor()), y0 = math.max(0, (minY - pad).floor());
    final x1 = math.min(w - 1, (maxX + pad).ceil()), y1 = math.min(h - 1, (maxY + pad).ceil());
    final k = math.max(1, r.round());
    final ext = math.max(x1 - x0 + 1, y1 - y0 + 1) / 2;
    final reach = math.max(8 * ext, 64.0).round();
    final step = math.max(1, (r / 2).round());
    final m = reach + step + k;
    final window = TileRect(
      math.max(0, x0 - m),
      math.max(0, y0 - m),
      math.min(w, x1 + m + 1),
      math.min(h, y1 + m + 1),
    );
    return _SpotGeometry._(sx, sy, px, py, r, band, halo, x0, y0, x1, y1, k, reach, step, window);
  }

  /// Distance from the pixel center (x, y) to the polyline. Same arithmetic as the version written
  /// with [Vec2], without allocations.
  double distToPolyline(double x, double y) {
    final n = px.length;
    if (n == 1) {
      final ux = x - px[0], uy = y - py[0];
      return math.sqrt(ux * ux + uy * uy);
    }
    var best = double.infinity;
    for (var i = 0; i + 1 < n; i++) {
      final ax = px[i], ay = py[i];
      final abx = px[i + 1] - ax, aby = py[i + 1] - ay;
      final l2 = abx * abx + aby * aby;
      final t = l2 == 0 ? 0.0 : (((x - ax) * abx + (y - ay) * aby) / l2).clamp(0.0, 1.0);
      final ux = x - (ax + abx * t), uy = y - (ay + aby * t);
      best = math.min(best, math.sqrt(ux * ux + uy * uy));
    }
    return best;
  }
}
