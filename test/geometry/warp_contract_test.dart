// 契约测试：geometry_warp.frag ≡ GeometryChain（§3.1.3、§3.2.6 5b、§3.5.8）
//
// 1. 调试模式让 shader 输出它算出的 C 坐标（16 位定点，1/128 px），与 Dart 的 toCanonical（牛顿 +
//    二分兜底的精确逆）逐像素比较：64 种方向 / 翻转 / 拉直 / 裁剪组合 × 5 种镜头 × 2 种透视，
//    LOD 0 全部、LOD 1 / 2 抽样；偏差 ≤ 0.01 px，有没有原像（null）一致。牛顿次数
//    （kWarpNewtonIterations）由这一组决定。
// 2. 强桶形（k1 = −0.3）时没有原像的区域：shader 与 Dart 一致地判为无原像；图像模式不透明、
//    径向钳到折叠边；覆盖率模式为 0（2026-11-02 的决定）。
// 3. 图像模式按 FilterQuality.low 双线性采样：坐标编码图读回的位置与 Dart 预测一致（≤ 0.6 px，
//    8 位取整）；源图外按钳边显示。
// 4. 裁剪框只在 L0 取整：LOD k 的偏移 = L0 的整数偏移 / 2^k（§3.5.10）。

import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/geometry/geometry_chain.dart';
import 'package:e4pix/core/geometry/raster_frame.dart';
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/core/models/geometry_adapter.dart';
import 'package:e4pix/core/models/lens_correction_params.dart';
import 'package:e4pix/core/models/perspective_params.dart';
import 'package:e4pix/render/dither.dart';
import 'package:e4pix/render/graph/shader_registry.dart';
import 'package:e4pix/render/graph/v2/warp_pass.dart';

import '../helpers/render_helpers.dart';

const int kW = 240, kH = 160;

const lenses = <String, LensCorrectionParams>{
  '无镜头': LensCorrectionParams(),
  '桶形': LensCorrectionParams(distortionEnabled: true, distortionK1: -0.08),
  '枕形': LensCorrectionParams(distortionEnabled: true, distortionK1: 0.05),
  '胡子形': LensCorrectionParams(
    distortionEnabled: true,
    distortionK1: -0.10,
    distortionK2: 0.12,
    opticalCenterX: 0.47,
    opticalCenterY: 0.53,
  ),
  '桶形 光心偏 缩放 0.93': LensCorrectionParams(
    distortionEnabled: true,
    distortionK1: -0.08,
    opticalCenterX: 0.47,
    opticalCenterY: 0.53,
    distortionScale: 0.93,
  ),
};

const perspectives = <String, PerspectiveParams>{
  '无透视': PerspectiveParams(),
  '梯形': PerspectiveParams(topLeftX: 0.08, topRightX: -0.08),
};

List<OrientGeometry> orients() => [
  for (var q = 0; q < 4; q++)
    for (final fh in [false, true])
      for (final fv in [false, true])
        for (final st in [0.0, 7.5])
          OrientGeometry(quarterTurns: q, flipH: fh, flipV: fv, straighten: st),
];

/// 偏心的小数裁剪框：L0 的整数偏移除以 2^k 之后是小数
const crops = [CropBox.full, CropBox(x: 0.1037, y: 0.0519, width: 0.8, height: 0.85)];

GeometryChain chainOf(LensCorrectionParams l, PerspectiveParams p, OrientGeometry o, CropBox c) =>
    GeometryChain.of(
      const SourceInfo(kW, kH),
      GeometryParams(lens: l.geometry, perspective: p.geometry, orient: o, crop: c),
    );

Future<ui.Image> blankSource() async {
  final px = Uint8List(kW * kH * 4)..fillRange(0, kW * kH * 4, 255);
  return imageFromRgba(px, kW, kH);
}

Future<ui.Image> imageFromRgba(Uint8List px, int w, int h) async {
  final buf = await ui.ImmutableBuffer.fromUint8List(px);
  final desc = ui.ImageDescriptor.raw(buf, width: w, height: h, pixelFormat: ui.PixelFormat.rgba8888);
  final codec = await desc.instantiateCodec();
  final frame = await codec.getNextFrame();
  codec.dispose();
  desc.dispose();
  buf.dispose();
  return frame.image;
}

Future<Uint8List> readRgba(ui.Image img) async {
  final bd = await img.toByteData(format: ui.ImageByteFormat.rawRgba);
  return bd!.buffer.asUint8List();
}

const _srcFrame = RasterFrame(ui.Rect.fromLTWH(0, 0, kW * 1.0, kH * 1.0), kW, kH);

/// shader 算出的 C 坐标（null = 没有原像），按输出 LOD 像素排列
Future<(int, int, List<Vec2?>)> gpuCanonical(
  ShaderRegistry shaders,
  GeometryChain chain,
  ui.Image source,
  int lod,
) async {
  final xs = await runGeometryWarp(
    shaders: shaders,
    chain: chain,
    outputLod: lod,
    input: source,
    inputLayer: _srcFrame,
    mode: WarpMode.debugX,
  );
  final ys = await runGeometryWarp(
    shaders: shaders,
    chain: chain,
    outputLod: lod,
    input: source,
    inputLayer: _srcFrame,
    mode: WarpMode.debugY,
  );
  final w = xs.width, h = xs.height;
  final a = await readRgba(xs), b = await readRgba(ys);
  xs.dispose();
  ys.dispose();
  final out = <Vec2?>[];
  for (var i = 0; i < w * h; i++) {
    final x = decodeWarpDebug(a[i * 4], a[i * 4 + 1], a[i * 4 + 2], a[i * 4 + 3]);
    final y = decodeWarpDebug(b[i * 4], b[i * 4 + 1], b[i * 4 + 2], b[i * 4 + 3]);
    out.add(x == null || y == null ? null : Vec2(x, y));
  }
  return (w, h, out);
}

/// Dart 的 lensCorrected 空间半径，除掉畸变的缩放：和折叠边（多项式的 fAtMono）比，看点离它多近
double rOutOf(GeometryChain chain, Vec2 o) {
  final x = chain.map(o, from: GeoSpace.output, to: GeoSpace.lensCorrected);
  if (x == null) return double.nan;
  return (x - chain.lens.center).length / chain.lens.radius / chain.lens.scale;
}

void main() {
  late ShaderRegistry shaders;
  late ui.Image blank;

  setUpAll(() async {
    shaders = await loadShaderRegistry();
    blank = await blankSource();
  });

  tearDownAll(() => blank.dispose());

  Future<(double, int, int)> compare(GeometryChain chain, int lod, {int stride = 1}) async {
    final (w, h, gpu) = await gpuCanonical(shaders, chain, blank, lod);
    final g = chain.warpGeometry(outputLod: lod);
    expect((w, h), (g.outputSize.width, g.outputSize.height));
    final s = g.lodScale;
    var maxErr = 0.0, compared = 0, nullMismatch = 0;
    for (var j = 0; j < h; j += stride) {
      for (var i = 0; i < w; i += stride) {
        final o = Vec2((i + 0.5) * s, (j + 0.5) * s);
        final want = chain.toCanonical(o);
        final got = gpu[j * w + i];
        if ((want == null) != (got == null)) {
          // 恰好落在折叠边 / 地平线上的点：float32 与 double 可能判得不同
          final r = rOutOf(chain, o);
          final edge = !chain.lens.isIdentity && (r - chain.lens.poly.fAtMono).abs() < 1e-4;
          if (!edge) nullMismatch++;
          continue;
        }
        if (want == null) continue;
        maxErr = math.max(maxErr, (want - got!).length);
        compared++;
      }
    }
    return (maxErr, compared, nullMismatch);
  }

  group('shader 的 C 坐标 ≡ GeometryChain.toCanonical', () {
    for (final le in lenses.entries) {
      for (final pe in perspectives.entries) {
        test('${le.key} × ${pe.key}：64 种方向 / 翻转 / 拉直 × 2 种裁剪框，LOD 0', () async {
          var worst = 0.0;
          for (final o in orients()) {
            for (final c in crops) {
              final chain = chainOf(le.value, pe.value, o, c);
              final (err, n, bad) = await compare(chain, 0, stride: 2);
              expect(bad, 0, reason: '$o $c：有没有原像与 Dart 不一致的点 $bad 个');
              expect(n, greaterThan(0));
              worst = math.max(worst, err);
            }
          }
          expect(worst, lessThanOrEqualTo(0.01), reason: '最大偏差 $worst px');
        }, timeout: const Timeout(Duration(minutes: 5)));
      }
    }

    test('LOD 1 / 2（含小数裁剪框）', () async {
      var worst = 0.0;
      for (final le in lenses.values) {
        for (final pe in perspectives.values) {
          for (final o in [
            const OrientGeometry(),
            const OrientGeometry(quarterTurns: 1, flipH: true, straighten: 7.5),
            const OrientGeometry(quarterTurns: 3, flipV: true),
          ]) {
            for (final c in crops) {
              for (final lod in [1, 2]) {
                final (err, _, bad) = await compare(chainOf(le, pe, o, c), lod);
                expect(bad, 0);
                worst = math.max(worst, err);
              }
            }
          }
        }
      }
      expect(worst, lessThanOrEqualTo(0.01), reason: '最大偏差 $worst px');
    }, timeout: const Timeout(Duration(minutes: 5)));

    test('只有缩放、没有畸变：shader 不解方程，缩放全在矩阵里', () async {
      const lens = LensCorrectionParams(distortionEnabled: true, distortionScale: 1.15, opticalCenterX: 0.44);
      var worst = 0.0;
      for (final pe in perspectives.values) {
        for (final o in [
          const OrientGeometry(),
          const OrientGeometry(quarterTurns: 1, flipH: true, straighten: 7.5),
          const OrientGeometry(quarterTurns: 2, flipV: true),
        ]) {
          for (final c in crops) {
            final chain = chainOf(lens, pe, o, c);
            expect(chain.warpGeometry(outputLod: 0).lensIdentity, isTrue);
            for (final lod in [0, 1]) {
              final (err, n, bad) = await compare(chain, lod);
              expect((bad, n > 0), (0, true));
              worst = math.max(worst, err);
            }
          }
        }
      }
      expect(worst, lessThanOrEqualTo(0.01), reason: '最大偏差 $worst px');
    });

    test('镜头逆的牛顿次数：与 shader 同一算法（WarpGeometry.canonicalOf）在 240×160 / 24MP / 61MP 上', () {
      // 折叠边附近 f′ → 0，逆变换病态：C 里的偏差在那里没有意义，改用输出空间的残差。
      // 判据：条件良好（f′(ρ) ≥ 0.05）的点 C 偏差 ≤ 0.01 px；所有有原像的点输出残差 ≤ 0.01 px
      const configs = <String, LensGeometry>{
        'k1 = −0.3': LensGeometry(k1: -0.3),
        'k1 = −0.2': LensGeometry(k1: -0.2),
        'k1 = −0.15': LensGeometry(k1: -0.15),
        'k1 = −0.08': LensGeometry(k1: -0.08),
        'k1 = +0.05': LensGeometry(k1: 0.05),
        'k1 = +0.2': LensGeometry(k1: 0.2),
        '胡子形 + 光心偏移': LensGeometry(k1: -0.10, k2: 0.12, centerX: 0.47, centerY: 0.53),
        'k1 = −0.08，缩放 0.8': LensGeometry(k1: -0.08, scale: 0.8),
        'k1 = −0.2，缩放 1.2': LensGeometry(k1: -0.2, scale: 1.2),
      };
      for (final e in configs.entries) {
        for (final (w, h) in [(240, 160), (6000, 4000), (9504, 6336)]) {
          final chain = GeometryChain.of(SourceInfo(w, h), GeometryParams(lens: e.value));
          final g = chain.warpGeometry(outputLod: 0);
          final poly = chain.lens.poly;
          var wellC = 0.0, resid = 0.0;
          final step = math.max(1, w ~/ 120);
          for (var j = 0; j < h; j += step) {
            for (var i = 0; i < w; i += step) {
              final q = Vec2(i + 0.5, j + 0.5);
              final want = chain.toCanonical(q);
              final got = g.canonicalOf(q);
              if (want == null || got == null) {
                final r = rOutOf(chain, q);
                if ((r - poly.fAtMono).abs() > 1e-6) {
                  expect(got == null, want == null, reason: '${e.key} ${w}x$h $q');
                }
                continue;
              }
              resid = math.max(resid, (chain.toOutput(got)! - q).length);
              final rho = (want - chain.lens.center).length / chain.lens.radius;
              if (poly.df(rho) >= 0.05) wellC = math.max(wellC, (want - got).length);
            }
          }
          expect(wellC, lessThanOrEqualTo(0.01), reason: '${e.key} ${w}x$h：C 偏差 $wellC px');
          expect(resid, lessThanOrEqualTo(0.01), reason: '${e.key} ${w}x$h：输出残差 $resid px');
        }
      }
    });
  });

  group('没有原像的区域（强桶形 k1 = −0.3）', () {
    for (final scale in [1.0, 0.85]) {
      final chain = chainOf(
        LensCorrectionParams(distortionEnabled: true, distortionK1: -0.3, distortionScale: scale),
        const PerspectiveParams(),
        const OrientGeometry(),
        CropBox.full,
      );

      test('缩放 $scale：shader 与 Dart 一致地判为没有原像；图像不透明且径向钳到折叠边；覆盖率为 0', () async {
        final (_, _, bad) = await compare(chain, 0);
        expect(bad, 0);
        // 下面把位置编码进像素值（1 级 = 1 px）再读回来，查的是取样的位置：图像模式量化时的抖动（阶段 6 子步骤 i，
        // 随机取整，±1 级）不是要查的东西，关着量
        debugDisableDither = true;
        addTearDown(() => debugDisableDither = false);

        // 坐标编码源图：R = x，G = y（像素索引），B = 255
        final px = Uint8List(kW * kH * 4);
        for (var y = 0; y < kH; y++) {
          for (var x = 0; x < kW; x++) {
            final i = (y * kW + x) * 4;
            px[i] = x;
            px[i + 1] = y;
            px[i + 2] = 255;
            px[i + 3] = 255;
          }
        }
        final coord = await imageFromRgba(px, kW, kH);
        final img = await runGeometryWarp(
          shaders: shaders,
          chain: chain,
          outputLod: 0,
          input: coord,
          inputLayer: _srcFrame,
        );
        final cov = await runGeometryWarp(
          shaders: shaders,
          chain: chain,
          outputLod: 0,
          input: blank,
          inputLayer: _srcFrame,
          mode: WarpMode.coverage,
        );
        final a = await readRgba(img), c = await readRgba(cov);
        img.dispose();
        cov.dispose();
        coord.dispose();

        final lens = chain.lens;
        var noPreimage = 0, worst = 0.0;
        for (var j = 0; j < kH; j++) {
          for (var i = 0; i < kW; i++) {
            final q = Vec2(i + 0.5, j + 0.5);
            final k = (j * kW + i) * 4;
            expect(a[k + 3], 255, reason: '图像模式处处不透明');
            if (chain.toCanonical(q) != null) {
              expect(c[k + 3], 255, reason: '有原像的地方覆盖率 = 白色源的 1');
              continue;
            }
            final r = rOutOf(chain, q);
            if ((r - lens.poly.fAtMono).abs() < 1e-3) continue;
            noPreimage++;
            expect(c[k + 3], 0, reason: '没有原像的地方覆盖率为 0');
            // 径向钳到折叠边：取 rMono 处同方向的点，再钳到源图内
            final d = q - lens.center;
            final cl = lens.center + d * (lens.poly.rMono / (d.length / lens.radius));
            final ex = cl.x.clamp(0.0, kW.toDouble()), ey = cl.y.clamp(0.0, kH.toDouble());
            // 坐标编码值 = 像素索引，双线性下 ≈ 位置 − 0.5（钳到 [0, W−1]）
            final wantR = (ex - 0.5).clamp(0.0, kW - 1.0), wantG = (ey - 0.5).clamp(0.0, kH - 1.0);
            worst = math.max(worst, math.max((a[k] - wantR).abs(), (a[k + 1] - wantG).abs()));
          }
        }
        expect(noPreimage, greaterThan(1000), reason: '240×160 下 k1 = −0.3 应当有大片无原像区域');
        expect(worst, lessThanOrEqualTo(0.6), reason: '径向钳边的位置偏差 $worst px');
      });
    }
  });

  group('图像模式的采样与钳边', () {
    test('双线性取样的位置与 Dart 一致；源图外钳边', () async {
      // 位置编码进像素值（1 级 = 1 px）：关着量化的抖动量（见上一组）
      debugDisableDither = true;
      addTearDown(() => debugDisableDither = false);
      final px = Uint8List(kW * kH * 4);
      for (var y = 0; y < kH; y++) {
        for (var x = 0; x < kW; x++) {
          final i = (y * kW + x) * 4;
          px[i] = x;
          px[i + 1] = y;
          px[i + 2] = 0;
          px[i + 3] = 255;
        }
      }
      final coord = await imageFromRgba(px, kW, kH);
      for (final le in lenses.values) {
        for (final pe in perspectives.values) {
          final chain = chainOf(le, pe, const OrientGeometry(quarterTurns: 1, straighten: 7.5), crops[1]);
          final img = await runGeometryWarp(
            shaders: shaders,
            chain: chain,
            outputLod: 0,
            input: coord,
            inputLayer: _srcFrame,
          );
          final a = await readRgba(img);
          final w = img.width, h = img.height;
          img.dispose();
          var worst = 0.0;
          for (var j = 0; j < h; j++) {
            for (var i = 0; i < w; i++) {
              final c = chain.toCanonical(Vec2(i + 0.5, j + 0.5));
              if (c == null) continue;
              final ex = c.x.clamp(0.0, kW.toDouble()), ey = c.y.clamp(0.0, kH.toDouble());
              final wantR = (ex - 0.5).clamp(0.0, kW - 1.0), wantG = (ey - 0.5).clamp(0.0, kH - 1.0);
              final k = (j * w + i) * 4;
              worst = math.max(worst, math.max((a[k] - wantR).abs(), (a[k + 1] - wantG).abs()));
            }
          }
          expect(worst, lessThanOrEqualTo(0.6), reason: '$le $pe：$worst');
        }
      }
      coord.dispose();
    });
  });

  group('裁剪框只在 L0 取整', () {
    test('LOD k 的平移 = L0 的整数偏移 / 2^k；L0 不拉直时像素中心落在像素中心', () {
      for (final o in [const OrientGeometry(), const OrientGeometry(quarterTurns: 1, flipH: true)]) {
        final chain = chainOf(const LensCorrectionParams(), const PerspectiveParams(), o, crops[1]);
        final off = chain.crop.offset;
        expect(off.x, off.x.roundToDouble());
        expect(off.y, off.y.roundToDouble());
        for (final lod in [0, 1, 2, 3]) {
          final g = chain.warpGeometry(outputLod: lod);
          final s = g.lodScale;
          // LOD 像素中心 (i + 0.5)·2^k 映射到 oriented 空间里 (i + 0.5)·2^k + 整数偏移
          for (final q in [const Vec2(0.5, 0.5), const Vec2(7.5, 3.5)]) {
            final c = g.canonicalOf(q)!;
            final viaChain = chain.toCanonical(Vec2(q.x * s, q.y * s))!;
            expect((c - viaChain).length, lessThan(1e-9));
          }
          if (lod == 0) {
            final c = g.canonicalOf(const Vec2(10.5, 20.5))!;
            expect(c.x - 0.5, closeTo((c.x - 0.5).roundToDouble(), 1e-9));
            expect(c.y - 0.5, closeTo((c.y - 0.5).roundToDouble(), 1e-9));
          }
        }
      }
    });
  });
}
