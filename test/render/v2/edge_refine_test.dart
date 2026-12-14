// 边缘感知（`EdgeRefine`，三个 pass 的 GPU 导向滤波）。设备套件的 mask 组。
//
// 「pass」一组每一步单独对 Dart 里的参照（`test/helpers/edge_refine_reference.dart`）：2304FPN6DC 的 GPU 编译器会把
// 一种窗口循环算错、不报错，同一台设备上两次渲染互相比查不出来。
//   ① 系数：对按 double 算的码，差在取整边界附近的 1–2 个码以内；
//   ② 系数的平均：与对**读回的**系数按整数求的平均逐格相同；
//   ③ 应用：对「读回的平均系数」在 Dart 里算的值，离取整之前不超过 0.5 + [_slack] 级；
//   ④ tile ≡ 整层、分块 ≡ 不分块，逐位；⑤ 同一条阶跃边在 L0 / L1 / L2 的最大差；⑥ 对 float64 的端到端参照；
//   ⑦ 窗口里覆盖率处处为 0 / 1 时输出恰好是 0 / 255；⑧ 覆盖率的层比规范层大（层外的像素）。
// 「文档」一组走产品路径（渲染图里的 `EdgeRefine` 节点，用 `DocGraphBuilder.debugEdgeRefine` 打开）：⑨ tile ≡ 整图、
// ⑩ 带缓存 ≡ 冷渲染、⑪ 导出 ≡ 预览，⑫ 强度为 0 / 覆盖率为空，⑬ 导向图是修饰之后的图，⑭ 改参数不重新光栅化覆盖率，
// ⑮ 碰到带精修的组件的一笔不开实时会话；⑯ 关着（产品的默认）时带 refine 的文档 ≡ 去掉 refine 的。
// 每条打印一行 `EDGE|{json}`。

import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/geometry/geometry_chain.dart';
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/core/registry/registry.dart';
import 'package:e4pix/render/export/exporter.dart';
import 'package:e4pix/render/graph/shader_registry.dart';
import 'package:e4pix/render/graph/v2/doc_executor.dart';
import 'package:e4pix/render/graph/v2/doc_graph.dart';
import 'package:e4pix/render/graph/v2/doc_purposes.dart';
import 'package:e4pix/render/graph/v2/edge_refine.dart';
import 'package:e4pix/render/tiles/region_assembler.dart';
import 'package:e4pix/render/tiles/tile_cache.dart';
import 'package:e4pix/render/tiles/tile_id.dart';

import '../../helpers/doc_v2_samples.dart';
import '../../helpers/edge_refine_reference.dart';
import '../../helpers/live_strokes.dart';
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

  group('文档', () {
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
      // ⑨–⑮ 测打开之后的那一面（产品里关着）；每条用例的执行器和缓存都是新的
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
      '一个组件': docOf([brush()]),
      '组合': docOf(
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
      '几何': docOf([brush(), plain], geometry: geo),
      '修饰和降噪': docOf([brush()], retouch: cloneOnBrush, develop: const DevelopParams(exposure: 0.2, denoiseLuma: 40, sharpenAmount: 40)),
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

    test('⑨ tile ≡ 整图（出效果、蒙版显示；L0、L1）', () async {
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
                    first ??= '${te.key} 层里 (${rect.left + x}, ${rect.top + y})';
                  }
                }
              }
            }
            expect(differing, 0, reason: '${e.key} L$lod ${purpose.name}：$differing 个像素不同，第一处 $first');
          }
        }
      }
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('⑩ 带缓存 ≡ 冷渲染：再渲染一次、改容差、改强度、加一笔、修饰改了导向图、改回去', () async {
      final ex = DocRenderExecutor(shaders, cache: TileCache());
      final steps = <(String, EditDocument)>[
        ('第一次', docOf([brush(), plain])),
        ('再一次', docOf([brush(), plain])),
        ('改容差', docOf([brush(refine: const EdgeRefine(tolerance: 0.4, edgeStrength: 0.8)), plain])),
        ('改强度', docOf([brush(refine: const EdgeRefine(tolerance: 0.4, edgeStrength: 0.3)), plain])),
        ('关掉', docOf([brush(refine: null), plain])),
        ('加一笔', docOf([brush(more: true), plain])),
        ('修饰改了导向图', docOf([brush(more: true), plain], retouch: cloneOnBrush)),
        ('改回去', docOf([brush(), plain])),
      ];
      for (final lod in [0, 1]) {
        for (final (step, d) in steps) {
          for (final purpose in [DocPurpose.viewport, DocPurpose.maskView]) {
            final warm = await tiles(ex, d, purpose, lod);
            final cold = await tiles(DocRenderExecutor(shaders), d, purpose, lod);
            expect(warm.keys.toSet(), cold.keys.toSet());
            for (final id in cold.keys) {
              expect(warm[id], cold[id], reason: 'L$lod $step ${purpose.name}：$id 带缓存与冷渲染不同');
            }
          }
        }
      }
      // 整图（适应窗口的基层那条路）同样
      for (final (step, d) in steps) {
        final (warm, _) = await whole(d, DocPurpose.viewport, 1, ex: ex);
        final (cold, _) = await whole(d, DocPurpose.viewport, 1);
        expect(warm, cold, reason: '整图 $step：带缓存与冷渲染不同');
      }
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('⑪ 导出 ≡ 预览（逐块导出对整图预览；L0、L1）', () async {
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
            expect(differing, 0, reason: '${e.key} L$lod：导出与预览有 $differing 个字节不同');
          } finally {
            out.pixels.dispose();
          }
        }
      }
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('⑫ 精修确实改了蒙版；强度为 0 ≡ 不精修；只有擦除的组件（覆盖率为空）≡ 没有这个组件', () async {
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
        expect(a, b, reason: '${purpose.name}：覆盖率为空的带精修的组件不该改变画面');
      }
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('⑬ 导向图是修饰之后的图：一笔仿制只让它外 5 格以内的精修结果变，别处的组件覆盖率不重算', () async {
      // 仿制的一笔压在画笔的边上；另一笔在左下角：它所在的 tile 外扩支撑范围之后没有笔画，读得到它的 tile 也没有
      final near = docOf([brush()], retouch: cloneOnBrush);
      final far = docOf(
        [brush()],
        retouch: cloneAt(const Vec2(30, kH - 20), const Vec2(60, kH - 15), offset: const Vec2(100, -150), radius: 10),
      );
      final base = docOf([brush()]);
      final (m0, w) = await whole(base, DocPurpose.maskView, 0);
      final (m1, _) = await whole(near, DocPurpose.maskView, 0);
      final (m2, _) = await whole(far, DocPurpose.maskView, 0);
      // 仿制写的范围：笔画的外包外扩半径和抗锯齿边；再加精修的支撑范围（L0 上至多 5.5 个格）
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
      expect(inside, greaterThan(0), reason: '导向图变了，精修的结果应当跟着变');
      expect(outside, 0, reason: '修饰改到的地方外 5 格以外不该变');
      expect(m2, m0, reason: '离画笔很远的一笔仿制不该改变蒙版');

      // 带缓存：加那一笔仿制之后，只有导向图那一块碰到它的 tile 重新精修
      final ex = DocRenderExecutor(shaders, cache: TileCache());
      await tiles(ex, base, DocPurpose.viewport, 0);
      final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 0);
      final before = Map.of(ex.debugNodeRuns);
      final drawn = ex.debugStrokesDrawn;
      await tiles(ex, far, DocPurpose.viewport, 0);
      expect((ex.debugNodeRuns[DocNodeKind.coverageWarp] ?? 0) - (before[DocNodeKind.coverageWarp] ?? 0), 0, reason: '远处的仿制：组件覆盖率不该重算');
      await tiles(ex, near, DocPurpose.viewport, 0);
      final rewarped = (ex.debugNodeRuns[DocNodeKind.coverageWarp] ?? 0) - (before[DocNodeKind.coverageWarp] ?? 0);
      final refined = (ex.debugNodeRuns[DocNodeKind.edgeRefine] ?? 0) - (before[DocNodeKind.edgeRefine] ?? 0);
      _say({'test': 'guide', 'tiles': layer.tiles.length, 'rewarped': rewarped, 'refineRuns': refined});
      expect(rewarped, inInclusiveRange(1, layer.tiles.length - 1));
      expect(refined, greaterThan(0));
      expect(ex.debugStrokesDrawn, drawn, reason: '导向图变了不该重新光栅化覆盖率');
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('⑭ 改精修的参数不重新光栅化覆盖率，只重跑精修和 warp', () async {
      final ex = DocRenderExecutor(shaders, cache: TileCache());
      final a = docOf([brush(), plain]);
      await tiles(ex, a, DocPurpose.viewport, 0);
      for (final r in const [EdgeRefine(tolerance: 0.3, edgeStrength: 0.8), EdgeRefine(tolerance: 0.3, edgeStrength: 0.5)]) {
        final before = Map.of(ex.debugNodeRuns);
        final drawn = ex.debugStrokesDrawn;
        final d = docOf([brush(refine: r), plain]);
        final warm = await tiles(ex, d, DocPurpose.viewport, 0);
        int delta(DocNodeKind k) => (ex.debugNodeRuns[k] ?? 0) - (before[k] ?? 0);
        expect(ex.debugStrokesDrawn, drawn, reason: '$r：不该重画笔画');
        expect(ex.debugCoverageRegionsDrawn, 0);
        expect(delta(DocNodeKind.edgeRefine), greaterThan(0));
        expect(delta(DocNodeKind.geometryWarp), 0, reason: '图像的 warp 结果应当命中');
        final cold = await tiles(DocRenderExecutor(shaders), d, DocPurpose.viewport, 0);
        for (final id in cold.keys) {
          expect(warm[id], cold[id], reason: '$r：$id');
        }
      }
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('⑮ 实时会话：画进带精修的组件、文档里有带精修的组件时的修饰笔画不开会话；别的照常', () async {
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

      // 强度为 0 的精修不进渲染图：照常开会话；没有带精修的组件时修饰笔画照常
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

    test('⑯ 关着（产品的默认）：带 refine 的文档 ≡ 去掉 refine 的同一份（tile、整图、导出；L0、L1），覆盖率和蒙版的键相同', () async {
      DocGraphBuilder.debugEdgeRefine = false;
      EditDocument strip(EditDocument d) => d.copyWith(
        locals: [
          for (final l in d.locals)
            l.isPlaceholder
                ? l
                : l.copyWith(components: [for (final c in l.components) c is BrushComponent ? c.withRefine(null) : c]),
        ],
      );
      final cases = <(String, EditDocument, NodeId)>[
        for (final e in docs().entries) (e.key, e.value, local),
        ('样例文档', sampleDocs(kW, kH)['refine']!, const NodeId('l_refine')),
      ];
      DocRenderRequest reqOf(EditDocument d, DocPurpose purpose, int lod, NodeId mask) => DocRenderRequest(
        document: d,
        purpose: purpose,
        maskLocal: purpose == DocPurpose.maskView ? mask : null,
        source: source,
        outputLod: lod,
      );
      // 输出空间的覆盖率（`covO:`）和蒙版的内容（`mask:`）的键
      Map<String, int> coverageKeys(EditDocument d, DocPurpose purpose, int lod, NodeId mask) => {
        for (final e in DocRenderExecutor(shaders).debugKeys(reqOf(d, purpose, lod, mask)).entries)
          if (e.key.startsWith('covO:') || e.key.startsWith('mask:')) e.key: e.value,
      };
      // 整图，然后这一层的每个 tile
      Future<List<Uint8List>> renders(EditDocument d, DocPurpose purpose, int lod, NodeId mask) async {
        final ex = DocRenderExecutor(shaders);
        final r = reqOf(d, purpose, lod, mask);
        final res = await ex.render(r);
        final out = [await _bytes(res.image)];
        res.dispose();
        final layer = DocRenderExecutor.outputLayer(d, purpose, lod);
        final images = <TileId, ui.Image>{};
        try {
          await ex.renderTiles(r, layer.tiles, (id, img) => images[id] = img);
          for (final id in layer.tiles) {
            out.add(await _bytes(images[id]!));
          }
        } finally {
          for (final img in images.values) {
            img.dispose();
          }
        }
        expect(ex.debugNodeRuns[DocNodeKind.edgeRefine] ?? 0, 0);
        return out;
      }

      int differing(Uint8List a, Uint8List b) {
        expect(a.length, b.length);
        var n = 0;
        for (var i = 0; i < a.length; i++) {
          if (a[i] != b[i]) n++;
        }
        return n;
      }

      for (final (name, d, mask) in cases) {
        expect([for (final l in d.locals) for (final c in l.components) if (c is BrushComponent && c.refine != null) c], isNotEmpty);
        final stripped = strip(d);
        for (final lod in [0, 1]) {
          for (final purpose in [DocPurpose.viewport, DocPurpose.maskView]) {
            final where = '$name L$lod ${purpose.name}';
            final keys = coverageKeys(d, purpose, lod, mask);
            expect(keys.keys.where((k) => k.startsWith('covO:')), isNotEmpty, reason: where);
            expect(keys, coverageKeys(stripped, purpose, lod, mask), reason: '$where：覆盖率或蒙版的键不同');
            final x = await renders(d, purpose, lod, mask), y = await renders(stripped, purpose, lod, mask);
            expect(x.length, y.length);
            for (var i = 0; i < x.length; i++) {
              expect(differing(x[i], y[i]), 0, reason: '$where：${i == 0 ? '整图' : '第 $i 个 tile'}的字节不同');
            }
          }
          Exporter.debugBlockEdge = 200 >> lod;
          final ea = await Exporter.renderPixels(shaders: shaders, document: d, source: source, debugOutputLod: lod);
          try {
            final eb = await Exporter.renderPixels(shaders: shaders, document: stripped, source: source, debugOutputLod: lod);
            try {
              expect(differing(ea.pixels.bytes, eb.pixels.bytes), 0, reason: '$name L$lod：导出的字节不同');
            } finally {
              eb.pixels.dispose();
            }
          } finally {
            ea.pixels.dispose();
          }
        }
      }
    }, timeout: const Timeout(Duration(minutes: 20)));
  });
}
