// Which part of the input layer an output tile needs must be answered conservatively.
//
// To draw one tile, geometry_warp gets only the rectangle given by WarpGeometry.sampledTexels. If
// that were too small, the shader would read clamped texels and leave a seam. Dense samples in
// tiles of 512 geometries and a few extreme ones check that every texel the shader reads is inside:
//
// 1. sampledTexels. Image: the 2×2 supersamples, the R and B samples of TCA, clamping outside the
//    source. Coverage: only points with a preimage. Null when nothing in the tile has a preimage or
//    no conservative bound exists, and the caller then reads the whole layer.
// 2. GeometryChain.canonicalBoundsOf and outputBoundsOf contain the real mapping of dense samples.
//
// tile_seam_test does the same on the GPU: its magenta mode makes the shader report reads outside
// the given rectangle.

import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/geometry/geometry_chain.dart';
import 'package:lightkiln/core/geometry/raster_frame.dart';
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:lightkiln/core/models/crop_params.dart';
import 'package:lightkiln/core/models/geometry_adapter.dart';
import 'package:lightkiln/core/models/lens_correction_params.dart';
import 'package:lightkiln/core/models/perspective_params.dart';
import 'package:lightkiln/render/tiles/tile_id.dart';

import 'chain_contract_test.dart' show descCrop, lensConfigs, orientCropConfigs, paramsOf, perspectiveConfigs;

// 24 MP, with the real 512 grid of tiles.
const int _w = 6024, _h = 4016;

/// Extreme cases: strong barrel (a fold inside the picture), strong perspective (the far end is
/// minified many times), strong perspective with straightening.
const _extreme = <String, (LensCorrectionParams, PerspectiveParams, CropParams)>{
  'strong barrel k1=-0.2': (
    LensCorrectionParams(distortionEnabled: true, distortionK1: -0.2),
    PerspectiveParams(),
    CropParams(),
  ),
  'strong pincushion k1=+0.2, straightened': (
    LensCorrectionParams(distortionEnabled: true, distortionK1: 0.2),
    PerspectiveParams(),
    CropParams(straighten: 12),
  ),
  'strong perspective': (
    LensCorrectionParams(),
    PerspectiveParams(topLeftX: 0.35, topRightX: -0.35),
    CropParams(),
  ),
  'strong perspective, barrel, 90°, straightened': (
    LensCorrectionParams(distortionEnabled: true, distortionK1: -0.12),
    PerspectiveParams(topLeftX: 0.3, topRightX: -0.3, bottomLeftY: -0.1),
    CropParams(orientation: 1, straighten: -9),
  ),
};

/// Tiles to check in a layer: the corners, the middle of each side, the center and a few fixed
/// ones.
List<TileId> _sampleTiles(TileLayer layer) {
  final all = layer.tiles;
  if (all.length <= 12) return all;
  final xs = all.map((t) => t.ix).toSet().toList()..sort();
  final ys = all.map((t) => t.iy).toSet().toList()..sort();
  final px = {xs.first, xs[xs.length ~/ 2], xs.last, xs[xs.length ~/ 3]};
  final py = {ys.first, ys[ys.length ~/ 2], ys.last, ys[(2 * ys.length) ~/ 3]};
  return [
    for (final t in all)
      if (px.contains(t.ix) && py.contains(t.iy)) t,
  ];
}

/// Dense sampling positions in a tile, in output LOD pixels: every [stride] pixels, the four edges
/// included, with the 2×2 supersamples (±0.25) and the center of each pixel.
Iterable<Vec2> _positions(TileRect r, int stride) sync* {
  final xs = <int>{for (var x = r.left; x < r.right; x += stride) x, r.right - 1};
  final ys = <int>{for (var y = r.top; y < r.bottom; y += stride) y, r.bottom - 1};
  for (final y in ys) {
    for (final x in xs) {
      for (final (dx, dy) in const [(0.5, 0.5), (0.25, 0.25), (0.75, 0.25), (0.25, 0.75), (0.75, 0.75)]) {
        yield Vec2(x + dx, y + dy);
      }
    }
  }
}

class _Stats {
  int tiles = 0, regions = 0, whole = 0, points = 0;
  double areaRatio = 0;
}

void main() {
  /// Checks one chain at every LOD on the selected tiles and adds to [st].
  void check(String what, GeometryChain chain, _Stats st, {double caRed = 1, double caBlue = 1, int stride = 37}) {
    final src = ui.Rect.fromLTWH(0, 0, _w.toDouble(), _h.toDouble());
    for (final k in [0, 2]) {
      final g = chain.warpGeometry(outputLod: k);
      final layer = TileLayer.output(chain.outputSize, k);
      final m = chain.warpSourceLodFor(k);
      final s = 1 << m;
      final level = RasterFrame.covering(_w.toDouble(), _h.toDouble(), (_w + s - 1) ~/ s, (_h + s - 1) ~/ s);
      for (final t in _sampleTiles(layer)) {
        final r = layer.rectOf(t);
        st.tiles++;
        for (final image in [true, false]) {
          final region = g.sampledTexels(
            r.toRect(),
            level,
            clampTo: image ? src : null,
            caRed: image ? caRed : 1,
            caBlue: image ? caBlue : 1,
          );
          if (region == null) {
            st.whole++;
            continue;
          }
          st.regions++;
          st.areaRatio += region.width * region.height / (level.width * level.height);
          expect(region.left, greaterThanOrEqualTo(0));
          expect(region.top, greaterThanOrEqualTo(0));
          expect(region.right, lessThanOrEqualTo(level.width));
          expect(region.bottom, lessThanOrEqualTo(level.height));
          for (final q in _positions(r, stride)) {
            final sm = g.shaderSample(q);
            // Coverage: points without a preimage are not sampled.
            if (!image && !sm.valid) continue;
            st.points++;
            final cs = <Vec2>[sm.c];
            if (image && caRed != 1) cs.add(g.lensCenter + (sm.c - g.lensCenter) * caRed);
            if (image && caBlue != 1) cs.add(g.lensCenter + (sm.c - g.lensCenter) * caBlue);
            for (var c in cs) {
              if (image) c = Vec2(c.x.clamp(0.0, _w.toDouble()), c.y.clamp(0.0, _h.toDouble()));
              // The shader clamps the layer coordinates to the outer texel centers and reads
              // floor(u) and floor(u) + 1, clamped to the last texel.
              final ux = level.sampleIndexX(c.x).clamp(0.0, level.width - 1.0);
              final uy = level.sampleIndexY(c.y).clamp(0.0, level.height - 1.0);
              final i0 = ux.floor(), j0 = uy.floor();
              final i1 = math.min(i0 + 1, level.width - 1), j1 = math.min(j0 + 1, level.height - 1);
              final ok = i0 >= region.left && i1 < region.right && j0 >= region.top && j1 < region.bottom;
              if (!ok) {
                fail('$what, LOD $k, $t (${image ? 'image' : 'coverage'}): position $q reads texels ($i0..$i1, $j0..$j1),'
                    ' outside the given region $region');
              }
            }
          }
        }
      }
    }
  }

  group('sampledTexels contains every texel the shader reads', () {
    final crops = orientCropConfigs();
    for (final lens in lensConfigs.entries) {
      for (final persp in perspectiveConfigs.entries) {
        test('${lens.key} × ${persp.key} × 64 orientations and crops, LOD 0 and 2', () {
          final st = _Stats();
          for (final crop in crops) {
            final chain = paramsOf(lens: lens.value, persp: persp.value, crop: crop).geometryChain(_w, _h);
            check('${lens.key} × ${persp.key} × ${descCrop(crop)}', chain, st, caRed: 1.0006, caBlue: 0.9995);
          }
          // ignore: avoid_print
          print('${lens.key} × ${persp.key}: ${st.tiles} tiles, ${st.regions} regions (on average '
              ' ${(100 * st.areaRatio / math.max(1, st.regions)).toStringAsFixed(2)}% of the layer), ${st.whole} read the whole layer,'
              ' ${st.points} samples');
          expect(st.regions, greaterThan(st.whole), reason: 'most tiles should have a region');
        });
      }
    }

    for (final e in _extreme.entries) {
      test('extreme: ${e.key}', () {
        final st = _Stats();
        final (lens, persp, crop) = e.value;
        final chain = paramsOf(lens: lens, persp: persp, crop: crop).geometryChain(_w, _h);
        check(e.key, chain, st, caRed: 1.002, caBlue: 0.998, stride: 13);
        // ignore: avoid_print
        print('${e.key}: ${st.tiles} tiles, ${st.regions} regions, ${st.whole} read the whole layer');
      });
    }

    test('orientation and crop only (no interpolation): the region is the preimage of the tile with at most one extra pixel around it', () {
      final chain = paramsOf(crop: const CropParams(orientation: 1, flipH: true)).geometryChain(_w, _h);
      final g = chain.warpGeometry(outputLod: 0);
      final level = RasterFrame.covering(_w.toDouble(), _h.toDouble(), _w, _h);
      final layer = TileLayer.output(chain.outputSize, 0);
      final r = layer.rectOf(layer.tiles[layer.tiles.length ~/ 2 + 3]);
      final region = g.sampledTexels(r.toRect(), level)!;
      expect(region.width, lessThanOrEqualTo(r.height + 6));
      expect(region.height, lessThanOrEqualTo(r.width + 6));
    });
  });

  group('canonicalBoundsOf and outputBoundsOf contain the real mapping', () {
    final crops = orientCropConfigs();
    for (final lens in lensConfigs.entries) {
      for (final persp in perspectiveConfigs.entries) {
        test('${lens.key} × ${persp.key}', () {
          for (final crop in crops) {
            final chain = paramsOf(lens: lens.value, persp: persp.value, crop: crop).geometryChain(_w, _h);
            final what = '${lens.key} × ${persp.key} × ${descCrop(crop)}';
            // Output tile → C.
            final layer = TileLayer.output(chain.outputSize, 0);
            for (final t in _sampleTiles(layer)) {
              final r = layer.rectOf(t).toRect();
              final b = chain.canonicalBoundsOf(r);
              for (var j = 0; j <= 40; j++) {
                for (var i = 0; i <= 40; i++) {
                  final c = chain.toCanonical(Vec2(r.left + r.width * i / 40, r.top + r.height * j / 40));
                  if (c == null) continue;
                  expect(b, isNotNull, reason: '$what $t: a point has a preimage but the bounds are null');
                  expect(
                    b!.inflate(1e-6).contains(c.toOffset()),
                    isTrue,
                    reason: '$what $t: $c is outside canonicalBoundsOf = $b',
                  );
                }
              }
            }
            // Tile in C → output.
            const canon = TileLayer(TileSpace.canonical, 0, TileRect(0, 0, _w, _h));
            for (final t in _sampleTiles(canon)) {
              final r = canon.rectOf(t).toRect();
              final b = chain.outputBoundsOf(r);
              for (var j = 0; j <= 40; j++) {
                for (var i = 0; i <= 40; i++) {
                  final o = chain.toOutput(Vec2(r.left + r.width * i / 40, r.top + r.height * j / 40));
                  if (o == null) continue;
                  expect(b, isNotNull, reason: '$what $t: a point can be mapped but the bounds are null');
                  expect(
                    b!.inflate(1e-6).contains(o.toOffset()),
                    isTrue,
                    reason: '$what $t: $o is outside outputBoundsOf = $b',
                  );
                }
              }
            }
          }
        });
      }
    }
  });
}
