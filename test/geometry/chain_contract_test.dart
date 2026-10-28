// 契约测试：GeometryChain 与真实渲染器（§3.2.4 阶段 3 验收）
//
// 1. 每一段的 fwd ∘ inv、inv ∘ fwd 往返误差 ≤ 1e-6 px（64 种方向 / 翻转 / 拉直 / 裁剪组合
//    × 4 种镜头 × 2 种透视，纯 Dart）；雅可比与数值差分一致；
// 2. 与真实渲染器对照：渲染一张「像素颜色 = 自身坐标」的源图（R = x，G = y），读回后每个
//    输出像素直接给出管线在这里采样的源像素：
//    - lens_correct.frag、perspective.frag 用最近邻采样（S1：现有 pass 不传 filterQuality），
//      判据是「Dart 预测的连续位置离纹素边界 ≥ 0.01 px 时，必须落在 shader 取到的纹素里」，
//      即两者偏差 ≤ 0.01 px；
//    - applyCropTransform（Canvas）在不拉直时把像素中心映射到像素中心，偏差 ≤ 0.01 px；
//      拉直时有插值，≤ 1.5 px；
//    - 整条链对完整管线（FullPipelineRenderer.render，中性 develop 逐位不变）；
// 3. 镜头逆在胡子形畸变上不发散，超出单调区时返回 null。

import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/geometry/geometry_chain.dart';
import 'package:e4pix/core/geometry/raster_frame.dart';
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/core/models/adjustment_params.dart';
import 'package:e4pix/core/models/crop_params.dart';
import 'package:e4pix/core/models/lens_correction_params.dart';
import 'package:e4pix/core/models/perspective_params.dart';
import 'package:e4pix/core/models/geometry_adapter.dart';
import 'package:e4pix/render/crop_transform.dart';
import 'package:e4pix/render/full_pipeline_renderer.dart';

// 非正方形、坐标 ≤ 255 能无损编码进 8-bit 通道
const int kW = 240;
const int kH = 160;

// ── 配置 ──

/// 64 种：方向 4 × 翻转 4 × 拉直 {0, 7.5°} × 裁剪框 {全幅, 偏心}
/// 裁剪框选整数像素友好的值：oriented 240×160 或 160×240 下都落在整像素
List<CropParams> orientCropConfigs() => [
  for (var q = 0; q < 4; q++)
    for (final fh in [false, true])
      for (final fv in [false, true])
        for (final st in [0.0, 7.5])
          for (final box in [false, true])
            CropParams(
              orientation: q,
              flipH: fh,
              flipV: fv,
              straighten: st,
              x: box ? 0.1 : 0.0,
              y: box ? 0.05 : 0.0,
              width: box ? 0.8 : 1.0,
              height: box ? 0.85 : 1.0,
            ),
];

/// 4 种镜头：无、桶形、枕形、胡子形（poly5）
const lensConfigs = <String, LensCorrectionParams>{
  '无镜头': LensCorrectionParams(),
  '桶形 k1=-0.08': LensCorrectionParams(
    distortionEnabled: true,
    distortionK1: -0.08,
  ),
  '枕形 k1=+0.05': LensCorrectionParams(
    distortionEnabled: true,
    distortionK1: 0.05,
  ),
  '胡子形 k1=-0.10 k2=+0.12': LensCorrectionParams(
    distortionEnabled: true,
    distortionK1: -0.10,
    distortionK2: 0.12,
  ),
};

/// 2 种透视：无、梯形（上边内收）
const perspectiveConfigs = <String, PerspectiveParams>{
  '无透视': PerspectiveParams(),
  '梯形': PerspectiveParams(topLeftX: 0.1, topRightX: -0.1),
};

String descCrop(CropParams c) =>
    'o=${c.orientation}'
    '${c.flipH ? ' flipH' : ''}${c.flipV ? ' flipV' : ''}'
    '${c.straighten != 0 ? ' st=${c.straighten}' : ''}'
    '${c.width != 1 ? ' box' : ''}';

AdjustmentParams paramsOf({
  LensCorrectionParams lens = const LensCorrectionParams(),
  PerspectiveParams persp = const PerspectiveParams(),
  CropParams crop = const CropParams(),
}) => AdjustmentParams(lensCorrection: lens, perspective: persp, crop: crop);

// ── 渲染 ──

Future<ui.Image> _imageFromRgba(Uint8List rgba, int w, int h) {
  final c = Completer<ui.Image>();
  ui.decodeImageFromPixels(rgba, w, h, ui.PixelFormat.rgba8888, c.complete);
  return c.future;
}

Future<Uint8List> _readRgba(ui.Image img) async {
  final bd = await img.toByteData(format: ui.ImageByteFormat.rawRgba);
  return bd!.buffer.asUint8List();
}

class Rendered {
  final int w, h;
  final Uint8List px;
  Rendered(this.w, this.h, this.px);

  /// 输出像素 (i, j) 采样到的源纹素；透明像素返回 null
  (int, int)? texel(int i, int j) {
    final o = (j * w + i) * 4;
    if (px[o + 3] != 255) return null;
    return (px[o], px[o + 1]);
  }
}

late ui.FragmentProgram _develop, _mask, _lens, _persp;
late ui.Image _coord;

Future<Rendered> renderPipeline(AdjustmentParams p) async {
  final res = await FullPipelineRenderer.render(
    developProgram: _develop,
    maskProgram: _mask,
    lensCorrectProgram: _lens,
    perspectiveProgram: _persp,
    sourceImage: _coord,
    params: p,
    targetWidth: kW,
    targetHeight: kH,
    strict: true,
  );
  res.developOutput?.dispose();
  final img = res.finalImage;
  final r = Rendered(img.width, img.height, await _readRgba(img));
  img.dispose();
  return r;
}

Future<Rendered> renderCrop(CropParams c) async {
  final img = await applyCropTransform(_coord, c);
  final r = Rendered(img.width, img.height, await _readRgba(img));
  img.dispose();
  return r;
}

// ── 判据 ──

const double kDelta = 0.01;

/// 最近邻判据：p 离纹素边界 ≥ [kDelta] 时，floor(p) 必须等于 shader 取到的纹素
///
/// 返回 (检查的样本数, 违例描述)
(int, List<String>) nearestViolations(
  Rendered r,
  Vec2? Function(Vec2 outputPx) predict,
) {
  var checked = 0;
  final bad = <String>[];
  final frame = RasterFrame.covering(r.w.toDouble(), r.h.toDouble(), r.w, r.h);
  for (var j = 0; j < r.h; j++) {
    for (var i = 0; i < r.w; i++) {
      final t = r.texel(i, j);
      if (t == null) continue;
      final p = predict(frame.centerOf(i, j));
      if (p == null) continue;
      // shader 把超出 [0, 1] 的 uv 钳到边缘，这些像素不参与对照
      if (p.x < 0 || p.y < 0 || p.x >= kW || p.y >= kH) continue;
      final fx = p.x - p.x.floor(), fy = p.y - p.y.floor();
      if (fx < kDelta || fx > 1 - kDelta || fy < kDelta || fy > 1 - kDelta) {
        continue;
      }
      checked++;
      if (p.x.floor() != t.$1 || p.y.floor() != t.$2) {
        bad.add('输出 ($i,$j)：Dart $p，shader 取纹素 $t');
      }
    }
  }
  return (checked, bad);
}

void main() {
  setUpAll(() async {
    _develop = await ui.FragmentProgram.fromAsset('assets/shaders/develop.frag');
    _mask = await ui.FragmentProgram.fromAsset(
      'assets/shaders/develop_mask.frag',
    );
    _lens = await ui.FragmentProgram.fromAsset(
      'assets/shaders/lens_correct.frag',
    );
    _persp = await ui.FragmentProgram.fromAsset(
      'assets/shaders/perspective.frag',
    );
    final px = Uint8List(kW * kH * 4);
    for (var y = 0; y < kH; y++) {
      for (var x = 0; x < kW; x++) {
        final o = (y * kW + x) * 4;
        px[o] = x;
        px[o + 1] = y;
        px[o + 3] = 255;
      }
    }
    _coord = await _imageFromRgba(px, kW, kH);
  });

  tearDownAll(() => _coord.dispose());

  GeometryChain chainOf(AdjustmentParams p) => p.geometryChain(kW, kH);

  group('往返：每一段 fwd ∘ inv、inv ∘ fwd ≤ 1e-6 px（512 种配置）', () {
    // 每个空间里取一组点：覆盖图内和图外一圈
    List<Vec2> samples(ui.Size s) => [
      for (var i = 0; i <= 12; i++)
        for (var j = 0; j <= 12; j++)
          Vec2(s.width * (-0.1 + 1.2 * i / 12), s.height * (-0.1 + 1.2 * j / 12)),
    ];

    for (final lens in lensConfigs.entries) {
      for (final persp in perspectiveConfigs.entries) {
        test('${lens.key} × ${persp.key} × 64 种方向 / 裁剪', () {
          final bad = <String>[];
          var checked = 0;
          for (final crop in orientCropConfigs()) {
            final chain = chainOf(
              paramsOf(lens: lens.value, persp: persp.value, crop: crop),
            );
            for (final (si, st) in chain.stages.indexed) {
              final from = GeoSpace.values[si], to = GeoSpace.values[si + 1];
              for (final p in samples(chain.sizeOf(from))) {
                // 镜头折叠区以外的点不可逆，不参与
                if (st is LensStage) {
                  final r = (p - st.center).length / st.radius;
                  if (r > st.poly.rMono) continue;
                }
                final q = st.fwd(p);
                if (q == null) continue;
                final back = st.inv(q);
                checked++;
                if (back == null || back.distanceTo(p) > 1e-6) {
                  bad.add('${descCrop(crop)} 段 $si：$p → $q → $back');
                }
              }
              for (final q in samples(chain.sizeOf(to))) {
                final p = st.inv(q);
                if (p == null) continue;
                final again = st.fwd(p);
                checked++;
                if (again == null || again.distanceTo(q) > 1e-6) {
                  bad.add('${descCrop(crop)} 段 $si 逆：$q → $p → $again');
                }
              }
            }
            // 整条链
            for (final o in samples(chain.sizeOf(GeoSpace.output))) {
              final c = chain.toCanonical(o);
              if (c == null) continue;
              final again = chain.toOutput(c);
              checked++;
              if (again == null || again.distanceTo(o) > 1e-6) {
                bad.add('${descCrop(crop)} 链：$o → $c → $again');
              }
            }
          }
          expect(checked, greaterThan(64 * 1000));
          expect(bad, isEmpty, reason: bad.take(10).join('\n'));
        });
      }
    }
  });

  test('雅可比与数值差分一致', () {
    final bad = <String>[];
    final rnd = math.Random(7);
    for (final lens in lensConfigs.values) {
      for (final persp in perspectiveConfigs.values) {
        for (final crop in orientCropConfigs()) {
          final chain = chainOf(paramsOf(lens: lens, persp: persp, crop: crop));
          for (var k = 0; k < 4; k++) {
            final p = Vec2(rnd.nextDouble() * kW, rnd.nextDouble() * kH);
            final j = chain.jacobian(p)!;
            const h = 1e-4;
            final ox = (chain.toOutput(p + const Vec2(h, 0))! -
                    chain.toOutput(p - const Vec2(h, 0))!) *
                (1 / (2 * h));
            final oy = (chain.toOutput(p + const Vec2(0, h))! -
                    chain.toOutput(p - const Vec2(0, h))!) *
                (1 / (2 * h));
            final err = [
              (j.a - ox.x).abs(),
              (j.c - ox.y).abs(),
              (j.b - oy.x).abs(),
              (j.d - oy.y).abs(),
            ].reduce(math.max);
            if (err > 1e-5) bad.add('${descCrop(crop)} $p：$j vs ($ox, $oy)');
          }
        }
      }
    }
    expect(bad, isEmpty, reason: bad.take(5).join('\n'));
  });

  group('透视段', () {
    test('输出四角精确映射到输入四边形（非仿射四角，h6 / h7 ≠ 0）', () {
      const quads = [
        [Vec2(0.1, 0), Vec2(0.9, 0), Vec2(1, 1), Vec2(0, 1)],
        [Vec2(0.05, 0.02), Vec2(0.97, 0.06), Vec2(0.92, 1.0), Vec2(0.0, 0.95)],
        [Vec2(0, 0.12), Vec2(1, 0), Vec2(1, 1), Vec2(0, 0.88)],
      ];
      for (final quad in quads) {
        final chain = GeometryChain.of(
          const SourceInfo(kW, kH),
          GeometryParams(perspective: PerspectiveGeometry(quad)),
        );
        const corners = [Vec2(0, 0), Vec2(kW * 1.0, 0), Vec2(kW * 1.0, kH * 1.0), Vec2(0, kH * 1.0)];
        for (var i = 0; i < 4; i++) {
          final got = chain.perspective.inv(corners[i])!;
          final want = Vec2(quad[i].x * kW, quad[i].y * kH);
          expect(got.distanceTo(want), lessThan(1e-9), reason: '$quad 角 $i：$got vs $want');
        }
      }
    });

    test('shader 矩阵与 Dart 逆变换同源', () {
      final chain = chainOf(paramsOf(persp: perspectiveConfigs['梯形']!));
      final m = chain.perspectiveShaderMatrix();
      // GLSL 列主序：src = M · (u, v, 1)
      const uv = Vec2(0.3, 0.7);
      final x = m[0] * uv.x + m[3] * uv.y + m[6];
      final y = m[1] * uv.x + m[4] * uv.y + m[7];
      final z = m[2] * uv.x + m[5] * uv.y + m[8];
      final dart = chain.perspective.inv(Vec2(uv.x * kW, uv.y * kH))!;
      expect(x / z * kW, closeTo(dart.x, 1e-3));
      expect(y / z * kH, closeTo(dart.y, 1e-3));
    });
  });

  group('镜头逆：胡子形不发散，超出单调区返回 null', () {
    test('rOut ∈ [0, f(rMono)] 时收敛到 f(ρ) = rOut', () {
      for (final k in [
        (-0.10, 0.12, 0.0),
        (-0.30, 0.0, 0.0),
        (0.15, -0.2, 0.05),
        (-0.5, 0.4, -0.1),
      ]) {
        final poly = LensPoly(k.$1, k.$2, k.$3, 0, 0, domainRadius: 1.5);
        for (var i = 0; i <= 200; i++) {
          final rOut = poly.fAtMono * i / 200;
          final rho = poly.invertRadial(rOut);
          expect(rho, isNotNull);
          expect(rho!, inInclusiveRange(0, poly.rMono));
          expect(poly.f(rho), closeTo(rOut, 1e-12), reason: 'k=$k rOut=$rOut');
        }
        expect(poly.invertRadial(poly.fAtMono * 1.001 + 1e-9), isNull);
      }
    });

    test('强桶形：折叠区外的输出点 toCanonical 返回 null，区内往返', () {
      final chain = chainOf(
        paramsOf(
          lens: const LensCorrectionParams(
            distortionEnabled: true,
            distortionK1: -0.3,
          ),
        ),
      );
      final poly = chain.lens.poly;
      expect(poly.rMono, lessThan(1.5 * 1.0), reason: '应在定义域内出现折叠');
      // 沿对角线往外走
      final o = chain.lens.center;
      final dir = const Vec2(kW / 2, kH / 2) * (1 / const Vec2(kW / 2, kH / 2).length);
      var sawNull = false;
      for (var i = 0; i <= 100; i++) {
        final rOut = 1.2 * i / 100;
        final q = o + dir * (rOut * chain.lens.radius);
        final c = chain.toCanonical(q);
        if (rOut > poly.fAtMono) {
          expect(c, isNull, reason: 'rOut=$rOut 超出 f(rMono)=${poly.fAtMono}');
          sawNull = true;
        } else {
          expect(c, isNotNull);
          expect(chain.toOutput(c!)!.distanceTo(q), lessThan(1e-6));
        }
      }
      expect(sawNull, isTrue);
    });
  });

  group('对照真实渲染器', () {
    test('镜头段 ≡ lens_correct.frag（最近邻，偏差 ≤ 0.01 px）', () async {
      final configs = {
        ...lensConfigs,
        '桶形 + 光心偏移': const LensCorrectionParams(
          distortionEnabled: true,
          distortionK1: -0.08,
          opticalCenterX: 0.45,
          opticalCenterY: 0.55,
        ),
      };
      for (final e in configs.entries) {
        final p = paramsOf(lens: e.value);
        final chain = chainOf(p);
        final r = await renderPipeline(p);
        final (n, bad) = nearestViolations(
          r,
          (o) => chain.map(o, from: GeoSpace.output, to: GeoSpace.canonical),
        );
        expect(n, greaterThan(kW * kH * 0.8), reason: e.key);
        expect(bad, isEmpty, reason: '${e.key}：${bad.length} 个违例\n${bad.take(5).join('\n')}');
      }
    });

    test('透视段 ≡ perspective.frag（最近邻，偏差 ≤ 0.01 px）', () async {
      final configs = {
        ...perspectiveConfigs,
        '旧滑块的按轴缩放形状': const PerspectiveParams(
          topLeftX: -0.2,
          topRightX: 0.2,
          bottomLeftX: -0.2,
          bottomRightX: 0.2,
          topLeftY: -0.1,
          topRightY: -0.1,
          bottomLeftY: 0.1,
          bottomRightY: 0.1,
        ),
        '任意四角': const PerspectiveParams(
          topLeftX: 0.05,
          topLeftY: 0.02,
          topRightX: -0.03,
          topRightY: 0.06,
          bottomRightX: -0.08,
          bottomLeftY: -0.05,
        ),
      };
      for (final e in configs.entries) {
        final p = paramsOf(persp: e.value);
        final chain = chainOf(p);
        final r = await renderPipeline(p);
        final (n, bad) = nearestViolations(r, chain.toCanonical);
        expect(n, greaterThan(kW * kH * 0.3), reason: e.key);
        expect(bad, isEmpty, reason: '${e.key}：${bad.length} 个违例\n${bad.take(5).join('\n')}');
      }
    });

    test('方向 / 裁剪段 ≡ applyCropTransform（64 种；不拉直 ≤ 0.01 px，拉直 ≤ 1.5 px）', () async {
      final bad = <String>[];
      for (final crop in orientCropConfigs()) {
        final chain = chainOf(paramsOf(crop: crop));
        final r = await renderCrop(crop);
        expect((r.w, r.h), (chain.outputSize.width, chain.outputSize.height));
        final tol = crop.straighten == 0 ? kDelta : 1.5;
        final frame = RasterFrame.covering(r.w.toDouble(), r.h.toDouble(), r.w, r.h);
        var maxErr = 0.0, n = 0;
        for (var j = 0; j < r.h; j++) {
          for (var i = 0; i < r.w; i++) {
            final t = r.texel(i, j);
            // 避开 FilterQuality.high 在源图边缘 clamp 带来的非线性
            if (t == null || t.$1 < 3 || t.$1 > kW - 4 || t.$2 < 3 || t.$2 > kH - 4) {
              continue;
            }
            final c = chain.toCanonical(frame.centerOf(i, j))!;
            final truth = Vec2(pixelCenter(t.$1), pixelCenter(t.$2));
            maxErr = math.max(maxErr, c.distanceTo(truth));
            n++;
          }
        }
        if (n < 1000 || maxErr > tol) {
          bad.add('${descCrop(crop)}：样本 $n，最大偏差 ${maxErr.toStringAsFixed(4)} px');
        }
      }
      expect(bad, isEmpty, reason: bad.join('\n'));
    });

    // §3.5.6：geometry_warp.frag 统一处理之前，超出原图的区域钳到边缘、保持不透明
    test('超出原图的区域：镜头和透视都钳边、不透明', () async {
      for (final (name, p) in [
        (
          '强桶形',
          paramsOf(
            lens: const LensCorrectionParams(
              distortionEnabled: true,
              distortionK1: -0.3,
            ),
          ),
        ),
        (
          '旧滑块的按轴缩放（四边外扩）',
          paramsOf(
            persp: const PerspectiveParams(
              topLeftX: -0.2,
              topRightX: 0.2,
              bottomLeftX: -0.2,
              bottomRightX: 0.2,
            ),
          ),
        ),
      ]) {
        final chain = chainOf(p);
        final r = await renderPipeline(p);
        final frame = RasterFrame.covering(r.w.toDouble(), r.h.toDouble(), r.w, r.h);
        var outside = 0;
        for (var j = 0; j < r.h; j += 3) {
          for (var i = 0; i < r.w; i += 3) {
            final c = chain.toCanonical(frame.centerOf(i, j));
            final t = r.texel(i, j);
            expect(t, isNotNull, reason: '$name：($i,$j) 不是不透明的');
            if (c == null || (c.x >= 0 && c.y >= 0 && c.x < kW && c.y < kH)) continue;
            outside++;
            // 钳到边缘：取到的纹素在源图边上（具体是哪一个由精度用例负责；强畸变下
            // lens_correct.frag 只迭代 3 次牛顿，折叠区附近与精确逆差几个像素，见阶段 5b）
            final onBorder = t!.$1 == 0 || t.$1 == kW - 1 || t.$2 == 0 || t.$2 == kH - 1;
            expect(onBorder, isTrue, reason: '$name：($i,$j) 映射到 $c，取到 $t');
          }
        }
        expect(outside, greaterThan(50), reason: '$name 应有超出原图的区域');
      }
    });

    // 旧管线里镜头、透视各是一个最近邻 pass：透视读到的是镜头输出的整像素，中间多一次
    // 量化（最多 0.5 px）。所以不拉直时逐 pass 模拟（每次落到像素中心），判据是纹素相同；
    // 拉直时 Canvas 有插值，直接拿连续的整条链比：≤ 1.5 px，外加上游每个最近邻 pass
    // 0.75 px（逐段 0.01 px 的判据由上面三个用例保证）
    test('整条链 ≡ 完整管线（512 种配置，逐 pass 模拟中间量化）', () async {
      final bad = <String>[];
      bool nearEdge(Vec2 p) {
        final fx = p.x - p.x.floor(), fy = p.y - p.y.floor();
        return fx < kDelta || fx > 1 - kDelta || fy < kDelta || fy > 1 - kDelta;
      }

      bool inside(Vec2 p) => p.x >= 0 && p.y >= 0 && p.x < kW && p.y < kH;
      Vec2 snap(Vec2 p) =>
          Vec2(pixelCenter(p.x.floor()), pixelCenter(p.y.floor()));

      for (final lens in lensConfigs.entries) {
        for (final persp in perspectiveConfigs.entries) {
          for (final crop in orientCropConfigs()) {
            final p = paramsOf(lens: lens.value, persp: persp.value, crop: crop);
            final chain = chainOf(p);
            final r = await renderPipeline(p);
            final tag = '${lens.key} ${persp.key} ${descCrop(crop)}';
            if (r.w != chain.outputSize.width || r.h != chain.outputSize.height) {
              bad.add('$tag：尺寸 ${r.w}×${r.h} vs ${chain.outputSize}');
              continue;
            }
            final frame = RasterFrame.covering(r.w.toDouble(), r.h.toDouble(), r.w, r.h);
            var n = 0, wrong = 0;
            var maxErr = 0.0;
            String? first;
            for (var j = 0; j < r.h; j += 2) {
              for (var i = 0; i < r.w; i += 2) {
                final t = r.texel(i, j);
                if (t == null || t.$1 < 3 || t.$1 > kW - 4 || t.$2 < 3 || t.$2 > kH - 4) {
                  continue;
                }
                final o = frame.centerOf(i, j);
                if (crop.straighten != 0) {
                  final c = chain.toCanonical(o);
                  if (c == null) continue;
                  maxErr = math.max(
                    maxErr,
                    c.distanceTo(Vec2(pixelCenter(t.$1), pixelCenter(t.$2))),
                  );
                  n++;
                  continue;
                }
                // 不拉直：Canvas 把输出像素中心映射到透视输出的像素中心
                var q = chain.map(o, from: GeoSpace.output, to: GeoSpace.perspectiveCorrected)!;
                if (!chain.perspective.isIdentity) {
                  final l = chain.perspective.inv(q);
                  if (l == null || !inside(l) || nearEdge(l)) continue;
                  q = snap(l);
                }
                if (!chain.lens.isIdentity) {
                  final c = chain.lens.inv(q);
                  if (c == null || !inside(c) || nearEdge(c)) continue;
                  q = c;
                }
                n++;
                if (q.x.floor() != t.$1 || q.y.floor() != t.$2) {
                  wrong++;
                  first ??= '输出 ($i,$j)：预测 $q，管线取纹素 $t';
                }
              }
            }
            if (crop.straighten != 0) {
              // Canvas 插值 1.5 px，外加上游每个最近邻 pass 最多半个像素对角线（≈ 0.75 px）
              final passes = (chain.lens.isIdentity ? 0 : 1) +
                  (chain.perspective.isIdentity ? 0 : 1);
              if (n < 300 || maxErr > 1.5 + 0.75 * passes) {
                bad.add('$tag：样本 $n，最大偏差 ${maxErr.toStringAsFixed(3)} px');
              }
            } else if (n < 300 || wrong > 0) {
              bad.add('$tag：样本 $n，纹素不同 $wrong 个；$first');
            }
          }
        }
      }
      expect(bad, isEmpty, reason: '${bad.length} 个配置不满足\n${bad.take(12).join('\n')}');
    }, timeout: const Timeout(Duration(minutes: 5)));
  });

  // 裁剪框的平移取整到整像素：不拉直时像素中心映射到像素中心，不插值
  group('裁剪段：平移取整到整像素', () {
    test('平移是整数，左 / 上边缘 ≤ 0.5 px，右 / 下边缘 ≤ 1 px，尺寸规则不变', () {
      for (final (wo, ho) in [(240, 160), (160, 240), (6024, 4016), (4016, 6024)]) {
        for (final bx in [0.0, 0.1, 0.1013, 0.2468, 0.4999, 0.73]) {
          for (final bw in [1 - bx, 0.25, 0.2517]) {
            if (bx + bw > 1) continue;
            final b = CropBox(x: bx, y: bx / 2, width: bw, height: bw);
            final k = CropStage(b, wo.toDouble(), ho.toDouble());
            final tag = '$wo×$ho box=($bx, ${bx / 2}, $bw)';
            expect(k.offset.x, k.offset.x.roundToDouble(), reason: tag);
            expect(k.offset.y, k.offset.y.roundToDouble(), reason: tag);
            expect((k.offset.x - bx * wo).abs(), lessThanOrEqualTo(0.5), reason: tag);
            expect((k.offset.y - bx / 2 * ho).abs(), lessThanOrEqualTo(0.5), reason: tag);
            expect(k.outputSize, Size2i((bw * wo).round(), (bw * ho).round()), reason: tag);
            final right = k.offset.x + k.outputSize.width;
            final bottom = k.offset.y + k.outputSize.height;
            expect((right - (bx + bw) * wo).abs(), lessThanOrEqualTo(1), reason: tag);
            expect((bottom - (bx / 2 + bw) * ho).abs(), lessThanOrEqualTo(1), reason: tag);
          }
        }
      }
    });

    // 小数裁剪框（换算成 oriented 像素后不是整数），方向 4 × 翻转 4，不拉直
    List<CropParams> fractionalCrops() => [
      for (var q = 0; q < 4; q++)
        for (final fh in [false, true])
          for (final fv in [false, true])
            CropParams(
              orientation: q,
              flipH: fh,
              flipV: fv,
              x: 0.1013,
              y: 0.0571,
              width: 0.7744,
              height: 0.8129,
            ),
    ];

    test('小数裁剪框 ≡ applyCropTransform（16 种，偏差 ≤ 0.01 px）', () async {
      final bad = <String>[];
      for (final crop in fractionalCrops()) {
        final chain = chainOf(paramsOf(crop: crop));
        final r = await renderCrop(crop);
        expect((r.w, r.h), (chain.outputSize.width, chain.outputSize.height));
        final frame = RasterFrame.covering(r.w.toDouble(), r.h.toDouble(), r.w, r.h);
        var maxErr = 0.0, n = 0;
        for (var j = 0; j < r.h; j++) {
          for (var i = 0; i < r.w; i++) {
            final t = r.texel(i, j);
            if (t == null || t.$1 < 3 || t.$1 > kW - 4 || t.$2 < 3 || t.$2 > kH - 4) {
              continue;
            }
            final c = chain.toCanonical(frame.centerOf(i, j))!;
            maxErr = math.max(maxErr, c.distanceTo(Vec2(pixelCenter(t.$1), pixelCenter(t.$2))));
            n++;
          }
        }
        if (n < 1000 || maxErr > kDelta) {
          bad.add('${descCrop(crop)}：样本 $n，最大偏差 ${maxErr.toStringAsFixed(4)} px');
        }
      }
      expect(bad, isEmpty, reason: bad.join('\n'));
    });

    // 1 px 黑白棋盘格只裁剪：小数偏移的对比度与整数偏移相同（不取整时多一次插值，
    // flutter_tester 上内部像素从 216 / 39 变成 158 / 97）
    test('1 px 棋盘格：小数偏移的对比度与整数偏移相同', () async {
      final px = Uint8List(kW * kH * 4);
      for (var y = 0; y < kH; y++) {
        for (var x = 0; x < kW; x++) {
          final o = (y * kW + x) * 4;
          final v = (x + y).isEven ? 255 : 0;
          px[o] = v;
          px[o + 1] = v;
          px[o + 2] = v;
          px[o + 3] = 255;
        }
      }
      final board = await _imageFromRgba(px, kW, kH);

      /// 内部像素（离边缘 ≥ 3 px）的 (最小值, 最大值, 平均绝对偏差)
      Future<(int, int, double)> contrast(CropParams c) async {
        final img = await applyCropTransform(board, c);
        final p = await _readRgba(img);
        final w = img.width, h = img.height;
        img.dispose();
        var lo = 255, hi = 0, sum = 0, n = 0;
        for (var j = 3; j < h - 3; j++) {
          for (var i = 3; i < w - 3; i++) {
            final v = p[(j * w + i) * 4];
            lo = math.min(lo, v);
            hi = math.max(hi, v);
            sum += v;
            n++;
          }
        }
        final mean = sum / n;
        var dev = 0.0;
        for (var j = 3; j < h - 3; j++) {
          for (var i = 3; i < w - 3; i++) {
            dev += (p[(j * w + i) * 4] - mean).abs();
          }
        }
        return (lo, hi, dev / n);
      }

      try {
        for (final q in [0, 1]) {
          final integer = await contrast(
            CropParams(orientation: q, x: 0.1, y: 0.05, width: 0.8, height: 0.85),
          );
          // oriented 宽高下偏移为 24.4 / 24.6 px 等小数：分别取整到不同的整数
          for (final (x, y) in [(0.1017, 0.0519), (0.1025, 0.0538), (0.3333, 0.1111)]) {
            final frac = await contrast(
              CropParams(orientation: q, x: x, y: y, width: 0.6, height: 0.7),
            );
            expect(frac.$1, integer.$1, reason: 'q=$q x=$x y=$y 最小值');
            expect(frac.$2, integer.$2, reason: 'q=$q x=$x y=$y 最大值');
            expect(frac.$3, closeTo(integer.$3, 0.5), reason: 'q=$q x=$x y=$y 平均偏差');
          }
          // 对比度确实存在（不是整张糊成灰）
          expect(integer.$2 - integer.$1, greaterThan(150), reason: 'q=$q');
        }
      } finally {
        board.dispose();
      }
    });
  });
}
