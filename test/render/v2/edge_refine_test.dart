// 边缘感知（`EdgeRefine`，三个 pass 的 GPU 导向滤波）。设备套件的 mask 组。
//
// 「pass」一组每一步单独对 Dart 里的参照（`test/helpers/edge_refine_reference.dart`）：2304FPN6DC 的 GPU 编译器会把
// 一种窗口循环算错、不报错，同一台设备上两次渲染互相比查不出来。
//   ① 系数：对按 double 算的码，差在取整边界附近的 1–2 个码以内；
//   ② 系数的平均：与对**读回的**系数按整数求的平均逐格相同；
//   ③ 应用：对「读回的平均系数」在 Dart 里算的值，离取整之前不超过 0.5 + [_slack] 级；
//   ④ tile ≡ 整层、分块 ≡ 不分块，逐位；⑤ 同一条阶跃边在 L0 / L1 / L2 的最大差；⑥ 对 float64 的端到端参照；
//   ⑦ 窗口里覆盖率处处为 0 / 1 时输出恰好是 0 / 255；⑧ 覆盖率的层比规范层大（层外的像素）。
// 每条打印一行 `EDGE|{json}`。

import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/render/graph/shader_registry.dart';
import 'package:e4pix/render/graph/v2/edge_refine.dart';
import 'package:e4pix/render/tiles/region_assembler.dart';
import 'package:e4pix/render/tiles/tile_id.dart';

import '../../helpers/edge_refine_reference.dart';
import '../../helpers/render_helpers.dart';

/// ③ 的输出离取整之前的参照值最多可以比 0.5 级多出多少（float32 让边界附近的值取到另一边）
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

/// 一次精修留下的三步的字节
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

  /// 层 [w]×[h] 的 [out] 上精修后的 alpha（[guide] / [cov] 是整层 / [covRect]；[crop]：输入只给要读的那一块）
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

    test('①②③ 每一步对参照：系数的码、码的整数平均（逐格相同）、应用', () async {
      final gBytes = refinePhotoLike(w, h, 1), cBytes = refineSoftDisks(whole, _disks);
      final guide = await _toImage(gBytes, w, h), cov = await _toImage(cBytes, w, h);
      for (final f in [1, 2, 4, 8]) {
        for (final tol in [0.02, 0.15, 0.6]) {
          final grid = EdgeRefineGrid(f, kEdgeRefineRadius);
          final params = EdgeRefineParams.of(EdgeRefine(tolerance: tol, edgeStrength: 0.8));
          final ref = EdgeRefineRef(guide: gBytes, width: w, height: h, cov: cBytes, grid: grid, params: params);
          final taps = _Taps();
          final out = await refine(guide: guide, cov: cov, w: w, h: h, out: whole, grid: grid, params: params, taps: taps);

          // ① 系数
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

          // ② 平均：对读回的系数按整数算
          final gotMean = RefineCodes.unpack(plan.mean, taps.bytes['mean']!);
          final wantMean = ref.meanCodes(plan.mean, got);
          var badMean = 0;
          for (var i = 0; i < gotMean.a.length; i++) {
            if (gotMean.a[i] != wantMean.a[i] || gotMean.b[i] != wantMean.b[i]) badMean++;
          }

          // ③ 应用：对读回的平均系数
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
          expect(maxD, lessThanOrEqualTo(2), reason: '① 系数 f = $f，容差 $tol');
          expect(badMean, 0, reason: '② 平均 f = $f，容差 $tol');
          expect(maxDev, lessThanOrEqualTo(0.5 + _slack), reason: '③ 应用 f = $f，容差 $tol');
        }
      }
      guide.dispose();
      cov.dispose();
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('④ tile ≡ 整层、分块 ≡ 不分块（逐位）：64 px 的 tile，输入只给要读的那一块', () async {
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
        // 不对齐格的矩形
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
        expect(bad, 0, reason: 'tile，f = $f');
        expect(badOdd, 0, reason: '不对齐的矩形，f = $f');
        expect(badBlocks, 0, reason: '分块，f = $f');
        expect(maxHalo, lessThanOrEqualTo(5 * f));
      }
      guide.dispose();
      cov.dispose();
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('⑤ 同一条阶跃边在 L0 / L1 / L2：结果缩到同一层之后最大差 < 0.1，贴着底边、右边也成立；精修确实收了边', () async {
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
      // 一个跨着边的圆、一个贴着底边的、一个贴着右边的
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
        expect(maxD / 255, lessThan(0.1), reason: '第 $m 层对 L0');
      }
      // 边的暗的一侧（圆里、离边 6–20 px）覆盖率比原来低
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

    test('⑥ 对 float64 的端到端参照（a、b 不量化）：容差 0.02 时不超过 2 级', () async {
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
        expect(maxD, lessThanOrEqualTo(tol <= 0.02 ? 2.0 : 1.5), reason: '容差 $tol');
      }
      guide.dispose();
      cov.dispose();
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('⑦ 窗口里覆盖率处处为 0 的地方输出恰好是 0，处处为 1 的地方恰好是 255', () async {
      final gBytes = refinePhotoLike(w, h, 3, noise: 6);
      // 左边一大块实心的 1，右边空着；中间一条硬边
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
          // 离那条边 6 个格以外：窗口里全是 1 / 全是 0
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
          expect(notOne, 0, reason: 'f = $f，容差 $tol');
          expect(notZero, 0, reason: 'f = $f，容差 $tol');
        }
      }
      guide.dispose();
      cov.dispose();
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('⑧ 覆盖率的层比规范层大：层外的像素对参照、tile ≡ 整块', () async {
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
        expect(outside, greaterThan(0), reason: '层外的像素也精修');
      }
      guide.dispose();
      cov.dispose();
    }, timeout: const Timeout(Duration(minutes: 20)));
  });
}
