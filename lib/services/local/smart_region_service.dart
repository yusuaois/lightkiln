import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../core/document/document.dart';
import '../../core/geometry/vec.dart';
import 'guided_filter.dart';
import '../../render/graph/v2/doc_purposes.dart';
import '../../state/providers.dart';
import '../debug/task_log.dart';
import 'canonical_guide.dart';

class SmartRegionService {
  /// Smart select: grows a region of similar color from a seed (normalized output space), aligns it
  /// to edges with the guided filter, and writes it as raster component of local adjustment
  /// [localId].
  ///
  /// The guide is [DocPurpose.smartRegionGuide] (`retouched`, canonical space, long edge ≤ 1280).
  /// Returns false when the seed is outside the domain of the geometry or the photo changed
  /// meanwhile. Writes only to the photo that was current at the start: synced photos have local
  /// adjustments with the same ids.
  static Future<bool> compute(
    WidgetRef ref, {
    required NodeId localId,
    required ui.Offset seed,
  }) async {
    final DocumentState(:path, :doc) = ref.read(documentProvider);
    if (doc == null) return false;
    final brush = ref.read(brushSettingsProvider);
    final tol = brush.wandTolerance.clamp(0.01, 1.0);
    final invert = brush.wandInvert;
    final log = TaskLog('[SmartRegion]', 'tolerance ${tol.toStringAsFixed(2)}')..stage('render');

    try {
      final guide = await CanonicalGuide.render(
        ref,
        doc,
        DocPurpose.smartRegionGuide,
      );
      if (guide == null) {
        log.failed('there is no picture yet');
        return false;
      }
      final px = CanonicalGuide.seedToGuide(doc, guide.frame, seed);
      if (px == null) {
        log.failed('the point is outside of the photo');
        return false;
      }
      log.stage('select');
      final gw = guide.width, gh = guide.height;
      final mask = _floodFill(guide.rgba, gw, gh, px, tol);

      final r = (gw * 0.006).round().clamp(2, 32);
      refineMaskEdges(mask, guide.rgba, gw, gh, r, 0.0025);

      if (invert) {
        for (int i = 0; i < mask.length; i++) {
          mask[i] = 1.0 - mask[i];
        }
      }
      final c = guide.toCanonical(px);
      if (ref.read(documentProvider).path != path) {
        log.cancelled();
        return false;
      }
      LocalAdjustmentActions(ref).setRaster(
        localId,
        guide.toRaster(
          mask,
          provenance: RasterProvenance(
            producer: 'smartRegion',
            seeds: [(c.x, c.y, 1)],
            guideTap: 'retouched',
            guideMaxEdge: 1280,
          ),
        ),
      );
      log.detail = '${gw}x$gh';
      log.done();
      return true;
    } catch (e, st) {
      log.failed(e, st);
      return false;
    }
  }

  static Float32List _floodFill(
    Uint8List guide,
    int w,
    int h,
    Vec2 u,
    double tol,
  ) {
    final out = Float32List(w * h);
    // The pixel that contains the seed: floor of the continuous guide coordinates.
    final sx = u.x.floor().clamp(0, w - 1);
    final sy = u.y.floor().clamp(0, h - 1);
    final si = sy * w + sx;
    final sr = guide[si * 4].toDouble();
    final sg = guide[si * 4 + 1].toDouble();
    final sb = guide[si * 4 + 2].toDouble();

    final grad = _sobelMag(guide, w, h);
    // Edge barrier: do not cross a larger gradient.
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
          if (dseed(b) > tol) continue; // close to the seed color
          if (grad[b] > gradThr) continue; // do not cross a strong edge
          visited[b] = 1;
          out[b] = 1.0;
          stack.add(b);
        }
      }
    }
    return out;
  }

  // Sobel gradient magnitude of the luminance (0–~1), used as edge barrier.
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
