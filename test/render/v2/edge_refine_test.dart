// Edge refinement (`EdgeRefine`, a GPU guided filter in three passes), in the mask group of the
// device suite.
//
// The pass group compares every step with the Dart reference in
// `test/helpers/edge_refine_reference.dart`, because some mobile GPU compilers silently miscompile
// a kind of window loop, which two renders on the same device cannot show.
// - Coefficients: within 1–2 codes of the codes computed with double, at rounding boundaries.
// - Mean of the coefficients: equal in every cell to the integer mean of the coefficients **read
//   back**.
// - Apply: at most 0.5 + [_slack] levels from the unrounded value computed in Dart from the mean
//   coefficients read back.
// - Tiles match the whole layer and blocks match no blocks, bit for bit; the largest difference of
//   a step edge across L0 / L1 / L2; end to end against float64; exactly 0 / 255 where the coverage
//   is 0 / 1 in the whole window; coverage layers larger than the canonical layer.
//
// The document group takes the product path, the `EdgeRefine` node enabled by
// `DocGraphBuilder.debugEdgeRefine`: tiles match the whole image, cached matches cold, export
// matches preview, strength 0 and empty coverage, the guide is the retouched image, changing
// parameters does not rasterize coverage again, and a stroke that touches a refined component opens
// no live session.
//
// Each test prints a line `EDGE|{json}`.

import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/geometry_chain.dart';
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:lightkiln/core/registry/registry.dart';
import 'package:lightkiln/render/export/exporter.dart';
import 'package:lightkiln/render/graph/shader_registry.dart';
import 'package:lightkiln/render/graph/v2/doc_executor.dart';
import 'package:lightkiln/render/graph/v2/doc_graph.dart';
import 'package:lightkiln/render/graph/v2/doc_purposes.dart';
import 'package:lightkiln/render/graph/v2/edge_refine.dart';
import 'package:lightkiln/render/tiles/region_assembler.dart';
import 'package:lightkiln/render/tiles/tile_cache.dart';
import 'package:lightkiln/render/tiles/tile_id.dart';

import '../../helpers/doc_v2_samples.dart';
import '../../helpers/edge_refine_reference.dart';
import '../../helpers/live_strokes.dart';
import '../../helpers/render_helpers.dart';

/// How far beyond 0.5 levels the output of the apply step may be from the unrounded reference, as
/// float32 can round values near a boundary the other way.
const double _slack = 0.05;

Future<ui.Image> _toImage(Uint8List rgba, int w, int h) {
  final done = Completer<ui.Image>();
  ui.decodeImageFromPixels(rgba, w, h, ui.PixelFormat.rgba8888, done.complete);
  return done.future;
}

Future<Uint8List> _bytes(ui.Image image) async {
  final bd = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
  return bd!.buffer.asUint8List();
}

void _say(Map<String, Object?> m) {
  // ignore: avoid_print
  print('EDGE|${jsonEncode(m)}');
}

double _r(double v, [int digits = 3]) => double.parse(v.toStringAsFixed(digits));

const _disks = [(250.0, 200.0, 70.0, 0.5), (120.0, 90.0, 40.0, 0.2), (400.0, 372.0, 30.0, 0.6), (30.0, 20.0, 45.0, 0.8)];

/// Bytes of the three steps of one refinement.
final class _Taps {
  final plans = <String, EdgeRefinePlan>{};
  final images = <String, ui.Image>{};
  final bytes = <String, Uint8List>{};

  void take(String pass, EdgeRefinePlan plan, ui.Image image) {
    plans[pass] = plan;
    images[pass]?.dispose();
    images[pass] = image.clone();
  }

  Future<void> read() async {
    for (final e in images.entries) {
      bytes[e.key] = await _bytes(e.value);
      e.value.dispose();
    }
    images.clear();
  }
}

void main() {
  late ShaderRegistry shaders;
  setUpAll(() async => shaders = await loadShaderRegistry());

  /// Alpha after refining [out] of the [w]×[h] layer. [guide] and [cov] cover the whole layer /
  /// [covRect]. With [crop] the input has only the part that is read.
  Future<Uint8List> refine({
    required ui.Image guide,
    required ui.Image cov,
    required int w,
    required int h,
    required TileRect out,
    required EdgeRefineGrid grid,
    required EdgeRefineParams params,
    TileRect? covRect,
    bool crop = false,
    int block = 1 << 20,
    _Taps? taps,
  }) async {
    final layer = TileRect(0, 0, w, h);
    var g = guide, c = cov;
    var gRect = layer, cRect = covRect ?? layer;
    if (crop) {
      final plan = EdgeRefinePlan(out, w, h, grid);
      g = await cropRegion(guide, layer, plan.guide);
      c = await cropRegion(cov, cRect, plan.coverage);
      gRect = plan.guide;
      cRect = plan.coverage;
    }
    try {
      final img = await runEdgeRefine(
        shaders: shaders,
        out: out,
        grid: grid,
        params: params,
        layerWidth: w,
        layerHeight: h,
        guide: g,
        guideRect: gRect,
        coverage: c,
        coverageRect: cRect,
        block: block,
        onPass: taps?.take,
      );
      final px = await _bytes(img);
      img.dispose();
      await taps?.read();
      return Uint8List.fromList([for (var i = 3; i < px.length; i += 4) px[i]]);
    } finally {
      if (crop) {
        g.dispose();
        c.dispose();
      }
    }
  }

  group('pass', () {
    const w = 509, h = 381;
    const whole = TileRect(0, 0, w, h);

    test('every step against the reference: codes of the coefficients, integer mean of the codes (equal in every cell), apply', () async {
      final gBytes = refinePhotoLike(w, h, 1), cBytes = refineSoftDisks(whole, _disks);
      final guide = await _toImage(gBytes, w, h), cov = await _toImage(cBytes, w, h);
      for (final f in [1, 2, 4, 8]) {
        for (final tol in [0.02, 0.15, 0.6]) {
          final grid = EdgeRefineGrid(f, kEdgeRefineRadius);
          final params = EdgeRefineParams.of(EdgeRefine(tolerance: tol, edgeStrength: 0.8));
          final ref = EdgeRefineRef(guide: gBytes, width: w, height: h, cov: cBytes, grid: grid, params: params);
          final taps = _Taps();
          final out = await refine(guide: guide, cov: cov, w: w, h: h, out: whole, grid: grid, params: params, taps: taps);

          // Coefficients.
          final plan = taps.plans['coeff']!;
          expect(plan.coeff, TileRect(0, 0, ref.gw, ref.gh));
          final got = RefineCodes.unpack(plan.coeff, taps.bytes['coeff']!);
          final want = ref.coeffCodes(plan.coeff);
          var maxD = 0, off = 0;
          for (var i = 0; i < got.a.length; i++) {
            final d = math.max((got.a[i] - want.a[i]).abs(), (got.b[i] - want.b[i]).abs());
            if (d > 0) off++;
            maxD = math.max(maxD, d);
          }

          // Mean, computed with integers from the coefficients read back.
          final gotMean = RefineCodes.unpack(plan.mean, taps.bytes['mean']!);
          final wantMean = ref.meanCodes(plan.mean, got);
          var badMean = 0;
          for (var i = 0; i < gotMean.a.length; i++) {
            if (gotMean.a[i] != wantMean.a[i] || gotMean.b[i] != wantMean.b[i]) badMean++;
          }

          // Apply, from the mean coefficients read back.
          final wantOut = ref.apply(whole, gotMean);
          var maxDev = 0.0, differs = 0;
          for (var i = 0; i < out.length; i++) {
            final dev = (out[i] - wantOut[i]).abs();
            maxDev = math.max(maxDev, dev);
            if (out[i] != wantOut[i].round()) differs++;
          }
          _say({
            'test': 'steps', 'f': f, 'tolerance': tol, 'cells': got.a.length,
            'coeffOff': off, 'coeffMaxCodes': maxD, 'meanBad': badMean,
            'applyMaxDev': _r(maxDev), 'applyDiffers': differs,
          });
          expect(maxD, lessThanOrEqualTo(2), reason: 'coefficients f = $f, tolerance $tol');
          expect(badMean, 0, reason: 'mean f = $f, tolerance $tol');
          expect(maxDev, lessThanOrEqualTo(0.5 + _slack), reason: 'apply f = $f, tolerance $tol');
        }
      }
      guide.dispose();
      cov.dispose();
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('tiles match the whole layer and blocks match no blocks, bit for bit: 64 px tiles, input cut to the part that is read', () async {
      final gBytes = refinePhotoLike(w, h, 1), cBytes = refineSoftDisks(whole, _disks);
      final guide = await _toImage(gBytes, w, h), cov = await _toImage(cBytes, w, h);
      final params = EdgeRefineParams.of(const EdgeRefine(tolerance: 0.15, edgeStrength: 1));
      for (final f in [1, 2, 4, 8]) {
        final grid = EdgeRefineGrid(f, kEdgeRefineRadius);
        final all = await refine(guide: guide, cov: cov, w: w, h: h, out: whole, grid: grid, params: params);
        var bad = 0, maxHalo = 0;
        for (var ty = 0; ty < h; ty += 64) {
          for (var tx = 0; tx < w; tx += 64) {
            final out = TileRect(tx, ty, math.min(w, tx + 64), math.min(h, ty + 64));
            final need = EdgeRefinePlan(out, w, h, grid).coverage;
            maxHalo = [maxHalo, out.left - need.left, need.right - out.right, out.top - need.top, need.bottom - out.bottom].reduce(math.max);
            final px = await refine(guide: guide, cov: cov, w: w, h: h, out: out, grid: grid, params: params, crop: true);
            for (var y = 0; y < out.height; y++) {
              for (var x = 0; x < out.width; x++) {
                if (px[y * out.width + x] != all[(out.top + y) * w + out.left + x]) bad++;
              }
            }
          }
        }
        // A rectangle that is not aligned to the grid.
        const odd = TileRect(37, 51, 203, 190);
        final oddPx = await refine(guide: guide, cov: cov, w: w, h: h, out: odd, grid: grid, params: params, crop: true);
        var badOdd = 0;
        for (var y = 0; y < odd.height; y++) {
          for (var x = 0; x < odd.width; x++) {
            if (oddPx[y * odd.width + x] != all[(odd.top + y) * w + odd.left + x]) badOdd++;
          }
        }
        final blocked = await refine(guide: guide, cov: cov, w: w, h: h, out: whole, grid: grid, params: params, block: 128);
        var badBlocks = 0;
        for (var i = 0; i < all.length; i++) {
          if (blocked[i] != all[i]) badBlocks++;
        }
        _say({'test': 'tile', 'f': f, 'haloPx': maxHalo, 'differing': bad, 'oddRect': badOdd, 'blocks': badBlocks});
        expect(bad, 0, reason: 'tiles, f = $f');
        expect(badOdd, 0, reason: 'unaligned rectangle, f = $f');
        expect(badBlocks, 0, reason: 'blocks, f = $f');
        expect(maxHalo, lessThanOrEqualTo(5 * f));
      }
      guide.dispose();
      cov.dispose();
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('the same step edge at L0 / L1 / L2: largest difference < 0.1 after reduction to one level, also at the bottom and right edge; the refinement does pull in the edge', () async {
      const lw0 = 512, lh0 = 384;
      final rnd = math.Random(4);
      final g0 = Uint8List(lw0 * lh0 * 4);
      for (var y = 0; y < lh0; y++) {
        for (var x = 0; x < lw0; x++) {
          final v = (x < 250 ? 60 : 190) + rnd.nextInt(5) - 2;
          final i = (y * lw0 + x) * 4;
          g0[i] = g0[i + 1] = g0[i + 2] = v;
          g0[i + 3] = 255;
        }
      }
      // A disk across the edge, one at the bottom and one at the right.
      const d = [(270.0, 180.0, 70.0, 0.5), (250.0, 370.0, 50.0, 0.4), (500.0, 120.0, 40.0, 0.4)];
      final params = EdgeRefineParams.of(const EdgeRefine(tolerance: 0.15, edgeStrength: 1));
      final results = <int, Uint8List>{};
      var gb = g0;
      var lw = lw0, lh = lh0;
      for (var m = 0; m <= 2; m++) {
        if (m > 0) {
          gb = refineHalve(gb, lw, lh);
          lw = (lw + 1) ~/ 2;
          lh = (lh + 1) ~/ 2;
        }
        final layer = TileRect(0, 0, lw, lh);
        final cb = refineSoftDisks(layer, d, scale: 1 / (1 << m));
        final guide = await _toImage(gb, lw, lh), cov = await _toImage(cb, lw, lh);
        results[m] = await refine(guide: guide, cov: cov, w: lw, h: lh, out: layer, grid: edgeRefineGridFor(m), params: params);
        guide.dispose();
        cov.dispose();
      }
      Uint8List halveA(Uint8List a, int w, int h) {
        final w2 = (w + 1) ~/ 2, h2 = (h + 1) ~/ 2;
        final out = Uint8List(w2 * h2);
        for (var y = 0; y < h2; y++) {
          for (var x = 0; x < w2; x++) {
            var s = 0, n = 0;
            for (final (dx, dy) in const [(0, 0), (1, 0), (0, 1), (1, 1)]) {
              if (2 * x + dx < w && 2 * y + dy < h) {
                s += a[(2 * y + dy) * w + 2 * x + dx];
                n++;
              }
            }
            out[y * w2 + x] = (s / n).round();
          }
        }
        return out;
      }

      var down = results[0]!;
      var dw = lw0, dh = lh0;
      for (var m = 1; m <= 2; m++) {
        down = halveA(down, dw, dh);
        dw = (dw + 1) ~/ 2;
        dh = (dh + 1) ~/ 2;
        final cur = results[m]!;
        var maxD = 0, edgeMax = 0;
        for (var i = 0; i < dw * dh; i++) {
          final dd = (cur[i] - down[i]).abs();
          if (dd > maxD) maxD = dd;
          final nearEdge = i ~/ dw >= dh - (40 >> m) || i % dw >= dw - (40 >> m);
          if (nearEdge && dd > edgeMax) edgeMax = dd;
        }
        _say({'test': 'lod', 'level': m, 'cellPx': edgeRefineGridFor(m).cell, 'maxDiff': _r(maxD / 255, 4), 'nearBottomRight': _r(edgeMax / 255, 4)});
        expect(maxD / 255, lessThan(0.1), reason: 'level $m against L0');
      }
      // On the dark side of the edge (inside the disk, 6–20 px from the edge) the coverage is lower
      // than before.
      final cov0 = refineSoftDisks(const TileRect(0, 0, lw0, lh0), d);
      var before = 0.0, after = 0.0, n = 0;
      for (var y = 150; y < 210; y++) {
        for (var x = 230; x < 244; x++) {
          before += cov0[(y * lw0 + x) * 4 + 3];
          after += results[0]![y * lw0 + x];
          n++;
        }
      }
      _say({'test': 'lod', 'darkSideBefore': _r(before / n / 255), 'darkSideAfter': _r(after / n / 255)});
      expect(after, lessThan(before * 0.9));
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('end to end against float64 (a, b not quantized): at most 2 levels with tolerance 0.02', () async {
      final gBytes = refinePhotoLike(w, h, 2), cBytes = refineSoftDisks(whole, _disks);
      final guide = await _toImage(gBytes, w, h), cov = await _toImage(cBytes, w, h);
      const grid = EdgeRefineGrid(4, kEdgeRefineRadius);
      for (final tol in [0.02, 0.05, 0.15, 0.6]) {
        final params = EdgeRefineParams.of(EdgeRefine(tolerance: tol, edgeStrength: 1));
        final px = await refine(guide: guide, cov: cov, w: w, h: h, out: whole, grid: grid, params: params);
        final ref = EdgeRefineRef(guide: gBytes, width: w, height: h, cov: cBytes, grid: grid, params: params).float64();
        var maxD = 0.0, sum = 0.0;
        for (var i = 0; i < w * h; i++) {
          final dd = (px[i] - ref[i]).abs();
          maxD = math.max(maxD, dd);
          sum += dd;
        }
        _say({'test': 'float64', 'tolerance': tol, 'amax': _r(params.amax), 'bScale': params.bScale, 'maxLevels': _r(maxD, 2), 'meanLevels': _r(sum / (w * h))});
        expect(maxD, lessThanOrEqualTo(tol <= 0.02 ? 2.0 : 1.5), reason: 'tolerance $tol');
      }
      guide.dispose();
      cov.dispose();
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('exactly 0 where the coverage is 0 in the whole window, exactly 255 where it is 1', () async {
      final gBytes = refinePhotoLike(w, h, 3, noise: 6);
      // A large solid area of 1 on the left, nothing on the right, a hard edge between them.
      final cBytes = Uint8List(w * h * 4);
      for (var y = 0; y < h; y++) {
        for (var x = 0; x < 200; x++) {
          final i = (y * w + x) * 4;
          cBytes[i] = cBytes[i + 1] = cBytes[i + 2] = cBytes[i + 3] = 255;
        }
      }
      final guide = await _toImage(gBytes, w, h), cov = await _toImage(cBytes, w, h);
      for (final f in [1, 2, 4, 8]) {
        for (final tol in [0.02, 0.05, 0.15]) {
          final grid = EdgeRefineGrid(f, kEdgeRefineRadius);
          final params = EdgeRefineParams.of(EdgeRefine(tolerance: tol, edgeStrength: 1));
          final px = await refine(guide: guide, cov: cov, w: w, h: h, out: whole, grid: grid, params: params);
          // More than 6 cells from the edge, the window is all 1 or all 0.
          final reach = 6 * f;
          var notOne = 0, notZero = 0, changed = 0;
          for (var y = 0; y < h; y++) {
            for (var x = 0; x < w; x++) {
              final v = px[y * w + x];
              if (x < 200 - reach && v != 255) notOne++;
              if (x >= 200 + reach && v != 0) notZero++;
              if (v != cBytes[(y * w + x) * 4 + 3]) changed++;
            }
          }
          _say({'test': 'flat', 'f': f, 'tolerance': tol, 'notOne': notOne, 'notZero': notZero, 'changedNearEdge': changed});
          expect(notOne, 0, reason: 'f = $f, tolerance $tol');
          expect(notZero, 0, reason: 'f = $f, tolerance $tol');
        }
      }
      guide.dispose();
      cov.dispose();
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('coverage layer larger than the canonical layer: pixels outside match the reference, tiles match the whole block', () async {
      const covRect = TileRect(-70, -45, w + 60, h + 90);
      final gBytes = refinePhotoLike(w, h, 5);
      final cBytes = refineSoftDisks(covRect, const [(-10.0, 60.0, 80.0, 0.4), (480.0, 400.0, 90.0, 0.5), (250.0, 190.0, 60.0, 0.3)]);
      final guide = await _toImage(gBytes, w, h), cov = await _toImage(cBytes, covRect.width, covRect.height);
      final params = EdgeRefineParams.of(const EdgeRefine(tolerance: 0.15, edgeStrength: 0.7));
      for (final f in [1, 4, 8]) {
        final grid = EdgeRefineGrid(f, kEdgeRefineRadius);
        final ref = EdgeRefineRef(guide: gBytes, width: w, height: h, cov: cBytes, covRect: covRect, grid: grid, params: params);
        final taps = _Taps();
        final all = await refine(guide: guide, cov: cov, w: w, h: h, out: covRect, covRect: covRect, grid: grid, params: params, taps: taps);
        final mean = RefineCodes.unpack(taps.plans['mean']!.mean, taps.bytes['mean']!);
        final want = ref.apply(covRect, mean);
        var maxDev = 0.0, outside = 0;
        for (var i = 0; i < all.length; i++) {
          maxDev = math.max(maxDev, (all[i] - want[i]).abs());
          final x = covRect.left + i % covRect.width, y = covRect.top + i ~/ covRect.width;
          if ((x < 0 || y < 0 || x >= w || y >= h) && all[i] != cBytes[4 * i + 3]) outside++;
        }
        var bad = 0;
        for (final out in const [TileRect(-70, -45, -6, 19), TileRect(-20, 300, 44, 364), TileRect(480, 420, 544, 471), TileRect(445, -45, 569, 19)]) {
          final px = await refine(guide: guide, cov: cov, w: w, h: h, out: out, covRect: covRect, grid: grid, params: params, crop: true);
          for (var y = 0; y < out.height; y++) {
            for (var x = 0; x < out.width; x++) {
              if (px[y * out.width + x] != all[(out.top - covRect.top + y) * covRect.width + out.left - covRect.left + x]) bad++;
            }
          }
        }
        _say({'test': 'outside', 'f': f, 'applyMaxDev': _r(maxDev), 'changedOutsideLayer': outside, 'tilesDiffering': bad});
        expect(maxDev, lessThanOrEqualTo(0.5 + _slack), reason: 'f = $f');
        expect(bad, 0, reason: 'f = $f');
        expect(outside, greaterThan(0), reason: 'pixels outside the layer are refined too');
      }
      guide.dispose();
      cov.dispose();
    }, timeout: const Timeout(Duration(minutes: 20)));
  });

  group('document', () {
    const kW = 640, kH = 480;
    const cx = kW / 2, cy = kH / 2;
    const local = NodeId('l_ref');
    final info = sourceOf(kW, kH);
    late ui.Image image;
    late CanonicalSource source;

    setUpAll(() async {
      image = await photoLikeSource(kW, kH);
      source = CanonicalSource(image, info);
    });
    tearDownAll(() => image.dispose());
    setUp(() {
      TileLayer.debugTileEdge = 128;
      TileLayer.debugSingleTileMaxEdge = 64;
      // Edge refinement is off in the app; these tests turn it on. Each test has its own executor
      // and cache.
      DocGraphBuilder.debugEdgeRefine = true;
    });
    tearDown(() {
      TileLayer.debugTileEdge = null;
      TileLayer.debugSingleTileMaxEdge = null;
      Exporter.debugBlockEdge = null;
      DocGraphBuilder.debugEdgeRefine = false;
    });

    const refine = EdgeRefine(tolerance: 0.15, edgeStrength: 0.8);
    BrushComponent brush({EdgeRefine? refine = refine, bool more = false}) => BrushComponent(
      id: const NodeId('c_ref'),
      strokes: [
        strokeOf('s1', const [Vec2(cx - 200, cy - 40), Vec2(cx - 30, cy - 80), Vec2(cx + 150, cy - 20)], radius: 42, hardness: 0.5),
        strokeOf('s2', const [Vec2(cx - 80, cy + 20), Vec2(cx - 80, cy - 70)], radius: 12, mode: StrokeMode.erase),
        if (more) strokeOf('s3', const [Vec2(cx + 40, cy + 100), Vec2(cx + 200, cy + 130)], radius: 28, hardness: 0.8),
      ],
      refine: refine,
    );
    final plain = BrushComponent(
      id: const NodeId('c_plain'),
      strokes: [strokeOf('p1', const [Vec2(cx - 250, cy + 150), Vec2(cx - 120, cy + 170)], radius: 30, hardness: 0.7)],
    );
    EditDocument docOf(
      List<MaskComponent> comps, {
      DocumentGeometry geometry = DocumentGeometry.identity,
      RetouchStack retouch = RetouchStack.empty,
      DevelopParams develop = const DevelopParams(exposure: 0.2),
      List<LocalAdjustment> others = const [],
    }) => EditDocument(
      source: info,
      develop: develop,
      geometry: geometry,
      retouch: retouch,
      locals: [localOf(local.value, comps, {'exposure': 1.0, 'saturation': -40}), ...others],
    );
    RetouchStack cloneAt(Vec2 a, Vec2 b, {Vec2 offset = const Vec2(150, 110), double radius = 20}) => RetouchStack(
      layers: [
        RetouchLayer(
          id: const NodeId('r_one'),
          strokes: [
            RetouchStroke(
              stroke: strokeOf('s_clone', [a, b], radius: radius, hardness: 0.7),
              toolId: 'clone',
              toolVersion: 1,
              data: OffsetToolData(offset),
            ),
          ],
        ),
      ],
    );
    final cloneOnBrush = cloneAt(const Vec2(cx + 60, cy - 60), const Vec2(cx + 110, cy - 30));
    const geo = DocumentGeometry(
      orient: OrientGeometry(quarterTurns: 1, straighten: 3),
      crop: CropBox(x: 0.1037, y: 0.0731, width: 0.8, height: 0.82),
    );
    Map<String, EditDocument> docs() => {
      'one component': docOf([brush()]),
      'combination': docOf(
        [
          brush(),
          plain,
          const LinearGradientComponent(id: NodeId('c_lin'), op: MaskOp.subtract, start: Vec2(cx, kH * 0.9), end: Vec2(cx, kH * 0.6)),
        ],
        others: [
          localOf('l_two', [
            BrushComponent(
              id: const NodeId('c_two'),
              strokes: [strokeOf('t1', const [Vec2(cx + 100, cy + 60), Vec2(cx + 230, cy + 150)], radius: 36, hardness: 0.3)],
              refine: const EdgeRefine(tolerance: 0.05, edgeStrength: 1),
            ),
          ], {'exposure': -0.8}),
        ],
      ),
      'geometry': docOf([brush(), plain], geometry: geo),
      'retouch and denoise': docOf([brush()], retouch: cloneOnBrush, develop: const DevelopParams(exposure: 0.2, denoiseLuma: 40, sharpenAmount: 40)),
    };

    DocRenderRequest req(EditDocument d, DocPurpose purpose, int lod) => DocRenderRequest(
      document: d,
      purpose: purpose,
      maskLocal: purpose == DocPurpose.maskView ? local : null,
      source: source,
      outputLod: lod,
    );

    Future<(Uint8List, int)> whole(EditDocument d, DocPurpose purpose, int lod, {DocRenderExecutor? ex}) async {
      final r = await (ex ?? DocRenderExecutor(shaders)).render(req(d, purpose, lod));
      try {
        return (await _bytes(r.image), r.image.width);
      } finally {
        r.dispose();
      }
    }

    Future<Map<TileId, Uint8List>> tiles(DocRenderExecutor ex, EditDocument d, DocPurpose purpose, int lod) async {
      final layer = DocRenderExecutor.outputLayer(d, purpose, lod);
      final images = <TileId, ui.Image>{};
      try {
        await ex.renderTiles(req(d, purpose, lod), layer.tiles, (id, img) => images[id] = img);
        return {for (final e in images.entries) e.key: await _bytes(e.value)};
      } finally {
        for (final img in images.values) {
          img.dispose();
        }
      }
    }

    test('tiles match the whole image (viewport and mask view, L0 and L1)', () async {
      for (final e in docs().entries) {
        for (final lod in [0, 1]) {
          for (final purpose in [DocPurpose.viewport, DocPurpose.maskView]) {
            final layer = DocRenderExecutor.outputLayer(e.value, purpose, lod);
            expect(layer.isSingle, isFalse);
            final (wb, ww) = await whole(e.value, purpose, lod);
            final t = await tiles(DocRenderExecutor(shaders), e.value, purpose, lod);
            expect(t.length, layer.tiles.length);
            var differing = 0;
            String? first;
            for (final te in t.entries) {
              final rect = layer.rectOf(te.key);
              for (var y = 0; y < rect.height; y++) {
                for (var x = 0; x < rect.width; x++) {
                  final a = ((rect.top + y) * ww + rect.left + x) * 4, b = (y * rect.width + x) * 4;
                  if (wb[a] != te.value[b] || wb[a + 1] != te.value[b + 1] || wb[a + 2] != te.value[b + 2] || wb[a + 3] != te.value[b + 3]) {
                    differing++;
                    first ??= '${te.key} at (${rect.left + x}, ${rect.top + y}) in the layer';
                  }
                }
              }
            }
            expect(differing, 0, reason: '${e.key} L$lod ${purpose.name}: $differing pixels differ, first at $first');
          }
        }
      }
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('cached matches cold: render again, change tolerance, change strength, add a stroke, change the guide by retouch, change back', () async {
      final ex = DocRenderExecutor(shaders, cache: TileCache());
      final steps = <(String, EditDocument)>[
        ('first', docOf([brush(), plain])),
        ('again', docOf([brush(), plain])),
        ('change tolerance', docOf([brush(refine: const EdgeRefine(tolerance: 0.4, edgeStrength: 0.8)), plain])),
        ('change strength', docOf([brush(refine: const EdgeRefine(tolerance: 0.4, edgeStrength: 0.3)), plain])),
        ('turn off', docOf([brush(refine: null), plain])),
        ('add a stroke', docOf([brush(more: true), plain])),
        ('retouch changes the guide', docOf([brush(more: true), plain], retouch: cloneOnBrush)),
        ('revert', docOf([brush(), plain])),
      ];
      for (final lod in [0, 1]) {
        for (final (step, d) in steps) {
          for (final purpose in [DocPurpose.viewport, DocPurpose.maskView]) {
            final warm = await tiles(ex, d, purpose, lod);
            final cold = await tiles(DocRenderExecutor(shaders), d, purpose, lod);
            expect(warm.keys.toSet(), cold.keys.toSet());
            for (final id in cold.keys) {
              expect(warm[id], cold[id], reason: 'L$lod $step ${purpose.name}: cached $id differs from the cold render');
            }
          }
        }
      }
      // Same for the whole image, the path of the base in the fit view.
      for (final (step, d) in steps) {
        final (warm, _) = await whole(d, DocPurpose.viewport, 1, ex: ex);
        final (cold, _) = await whole(d, DocPurpose.viewport, 1);
        expect(warm, cold, reason: 'whole image $step: cached differs from the cold render');
      }
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('export matches preview (export blocks against the whole preview, L0 and L1)', () async {
      for (final e in docs().entries) {
        for (final lod in [0, 1]) {
          Exporter.debugBlockEdge = 200 >> lod;
          final (vb, vw) = await whole(e.value, DocPurpose.viewport, lod);
          final out = await Exporter.renderPixels(shaders: shaders, document: e.value, source: source, debugOutputLod: lod);
          try {
            expect(out.pixels.width, vw);
            final eb = out.pixels.bytes;
            var differing = 0;
            for (var i = 0; i < vb.length; i++) {
              if (vb[i] != eb[i]) differing++;
            }
            expect(differing, 0, reason: '${e.key} L$lod: export and preview differ in $differing bytes');
          } finally {
            out.pixels.dispose();
          }
        }
      }
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('refinement does change the mask; strength 0 matches no refinement; a component with only erase strokes (empty coverage) matches no component', () async {
      final (on, _) = await whole(docOf([brush(), plain]), DocPurpose.maskView, 0);
      final (off, _) = await whole(docOf([brush(refine: null), plain]), DocPurpose.maskView, 0);
      final (zero, _) = await whole(docOf([brush(refine: const EdgeRefine(tolerance: 0.15, edgeStrength: 0)), plain]), DocPurpose.maskView, 0);
      var changed = 0;
      for (var i = 0; i < on.length; i++) {
        if (on[i] != off[i]) changed++;
      }
      _say({'test': 'doc', 'maskBytesChangedByRefine': changed});
      expect(changed, greaterThan(2000));
      expect(zero, off);

      final empty = BrushComponent(
        id: const NodeId('c_empty'),
        strokes: [strokeOf('e1', const [Vec2(cx, cy), Vec2(cx + 80, cy + 40)], radius: 40, mode: StrokeMode.erase)],
        refine: refine,
      );
      for (final purpose in [DocPurpose.viewport, DocPurpose.maskView]) {
        final (a, _) = await whole(docOf([plain, empty]), purpose, 0);
        final (b, _) = await whole(docOf([plain]), purpose, 0);
        expect(a, b, reason: '${purpose.name}: a refined component with empty coverage should not change the picture');
      }
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('the guide is the retouched image: a clone stroke changes the refined result only within 5 cells of it, and coverage of components elsewhere is not computed again', () async {
      // One clone stroke lies across the edge of the brush. The other is at the bottom left: its
      // tile, grown by the support, has no brush strokes, and neither has any tile that reads it.
      final near = docOf([brush()], retouch: cloneOnBrush);
      final far = docOf(
        [brush()],
        retouch: cloneAt(const Vec2(30, kH - 20), const Vec2(60, kH - 15), offset: const Vec2(100, -150), radius: 10),
      );
      final base = docOf([brush()]);
      final (m0, w) = await whole(base, DocPurpose.maskView, 0);
      final (m1, _) = await whole(near, DocPurpose.maskView, 0);
      final (m2, _) = await whole(far, DocPurpose.maskView, 0);
      // Range written by the clone: bounds of the stroke grown by its radius and the antialiased
      // edge, plus the support of the refinement (at most 5.5 cells at L0).
      const reach = 20 + 2 + 44;
      final box = TileRect((cx + 60).floor() - reach, (cy - 60).floor() - reach, (cx + 110).ceil() + reach, (cy - 30).ceil() + reach);
      var inside = 0, outside = 0;
      for (var i = 0; i < m0.length; i += 4) {
        if (m0[i + 3] == m1[i + 3] && m0[i] == m1[i]) continue;
        final x = (i ~/ 4) % w, y = (i ~/ 4) ~/ w;
        if (x >= box.left && x < box.right && y >= box.top && y < box.bottom) {
          inside++;
        } else {
          outside++;
        }
      }
      _say({'test': 'guide', 'changedInside': inside, 'changedOutside': outside});
      expect(inside, greaterThan(0), reason: 'the guide changed, so the refined result should change');
      expect(outside, 0, reason: 'nothing should change more than 5 cells away from the retouched area');
      expect(m2, m0, reason: 'a clone far from the brush must not change the mask');

      // With the cache, adding that clone stroke refines only the tiles again whose guide it
      // touches.
      final ex = DocRenderExecutor(shaders, cache: TileCache());
      await tiles(ex, base, DocPurpose.viewport, 0);
      final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 0);
      final before = Map.of(ex.debugNodeRuns);
      final drawn = ex.debugStrokesDrawn;
      await tiles(ex, far, DocPurpose.viewport, 0);
      expect((ex.debugNodeRuns[DocNodeKind.coverageWarp] ?? 0) - (before[DocNodeKind.coverageWarp] ?? 0), 0, reason: "distant clone: the component's coverage must not be recomputed");
      await tiles(ex, near, DocPurpose.viewport, 0);
      final rewarped = (ex.debugNodeRuns[DocNodeKind.coverageWarp] ?? 0) - (before[DocNodeKind.coverageWarp] ?? 0);
      final refined = (ex.debugNodeRuns[DocNodeKind.edgeRefine] ?? 0) - (before[DocNodeKind.edgeRefine] ?? 0);
      _say({'test': 'guide', 'tiles': layer.tiles.length, 'rewarped': rewarped, 'refineRuns': refined});
      expect(rewarped, inInclusiveRange(1, layer.tiles.length - 1));
      expect(refined, greaterThan(0));
      expect(ex.debugStrokesDrawn, drawn, reason: 'a changed guide should not rasterize coverage again');
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('changing refinement parameters does not rasterize coverage again and only reruns the refinement and warp', () async {
      final ex = DocRenderExecutor(shaders, cache: TileCache());
      final a = docOf([brush(), plain]);
      await tiles(ex, a, DocPurpose.viewport, 0);
      for (final r in const [EdgeRefine(tolerance: 0.3, edgeStrength: 0.8), EdgeRefine(tolerance: 0.3, edgeStrength: 0.5)]) {
        final before = Map.of(ex.debugNodeRuns);
        final drawn = ex.debugStrokesDrawn;
        final d = docOf([brush(refine: r), plain]);
        final warm = await tiles(ex, d, DocPurpose.viewport, 0);
        int delta(DocNodeKind k) => (ex.debugNodeRuns[k] ?? 0) - (before[k] ?? 0);
        expect(ex.debugStrokesDrawn, drawn, reason: '$r: strokes should not be drawn again');
        expect(ex.debugCoverageRegionsDrawn, 0);
        expect(delta(DocNodeKind.edgeRefine), greaterThan(0));
        expect(delta(DocNodeKind.geometryWarp), 0, reason: 'the warped image should hit the cache');
        final cold = await tiles(DocRenderExecutor(shaders), d, DocPurpose.viewport, 0);
        for (final id in cold.keys) {
          expect(warm[id], cold[id], reason: '$r: $id');
        }
      }
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('live session: none when painting in a refined component, or for a retouch stroke while the document has a refined component; others open one as usual', () async {
      final ex = DocRenderExecutor(shaders, cache: TileCache());
      final both = docOf([brush(), plain], retouch: cloneOnBrush);
      final layer = DocRenderExecutor.outputLayer(both, DocPurpose.viewport, 0);
      final targets = [LiveTarget(layer.bounds)];
      final intoRefined = placeInto(local, const NodeId('c_ref')).apply;
      final intoPlain = placeInto(local, const NodeId('c_plain')).apply;
      final clone = placeClone(const Vec2(60, 40)).apply;

      expect(DocRenderExecutor.liveUnsupported(both, intoRefined), isNotNull);
      expect(DocRenderExecutor.liveUnsupported(both, clone), isNotNull);
      expect(DocRenderExecutor.liveUnsupported(both, intoPlain), isNull);
      for (final apply in [intoRefined, clone]) {
        await expectLater(
          ex.beginLive(req(both, DocPurpose.viewport, 0), apply: apply, targets: targets),
          throwsUnsupportedError,
        );
      }
      expect(DocRenderExecutor.debugLiveSessions, 0);

      // A refinement with strength 0 stays out of the graph, so a session opens as usual. So does
      // one for a retouch stroke without refined components.
      final zero = docOf([brush(refine: const EdgeRefine(tolerance: 0.15, edgeStrength: 0)), plain], retouch: cloneOnBrush);
      expect(DocRenderExecutor.liveUnsupported(zero, intoRefined), isNull);
      expect(DocRenderExecutor.liveUnsupported(zero, clone), isNull);
      final none = docOf([brush(refine: null), plain], retouch: cloneOnBrush);
      expect(DocRenderExecutor.liveUnsupported(none, clone), isNull);

      final session = await ex.beginLive(req(both, DocPurpose.viewport, 0), apply: intoPlain, targets: targets);
      expect(session.affects, isTrue);
      session.cancel();
      expect(DocRenderExecutor.debugLiveSessions, 0);
    }, timeout: const Timeout(Duration(minutes: 20)));
  });
}
