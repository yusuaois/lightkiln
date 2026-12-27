// Contract of GeometryChain:
//
// 1. fwd ∘ inv and inv ∘ fwd of every stage return to the start within 1e-6 px (64 combinations of
//    orientation, flip, straighten and crop × 5 lenses × 2 perspectives), and the Jacobian matches
//    numeric differences.
// 2. The lens inverse does not diverge on mustache distortion and returns null beyond the monotonic
//    range.
// 3. The scale of a distortion only scales once more around the optical center. When it shrinks,
//    the corners of the image stay inside the domain.
// 4. A slight enlargement does not read a finer level.
// 5. The crop is moved to whole pixels, and the output is never larger than before the crop.
//
// warp_contract_test and alignment_matrix_test compare geometry_warp with this chain.

import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/geometry/geometry_chain.dart';
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/core/models/adjustment_params.dart';
import 'package:e4pix/core/models/crop_params.dart';
import 'package:e4pix/core/models/lens_correction_params.dart';
import 'package:e4pix/core/models/perspective_params.dart';
import 'package:e4pix/core/models/geometry_adapter.dart';

// Not square, and coordinates up to 255 fit losslessly in an 8-bit channel.
const int kW = 240;
const int kH = 160;

// ---- Configurations ----

/// 64 combinations: 4 orientations × 4 flips × straighten {0, 7.5°} × crop {full, off-center}. The
/// crop lies on whole pixels for an oriented size of 240×160 and 160×240.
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

/// 5 lenses: none, barrel, pincushion, mustache (poly5), and scaled barrel with an off-center
/// optical axis.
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
  '桶形 光心偏 缩放 0.93': LensCorrectionParams(
    distortionEnabled: true,
    distortionK1: -0.08,
    opticalCenterX: 0.47,
    opticalCenterY: 0.53,
    distortionScale: 0.93,
  ),
};

/// 2 perspectives: none, and a keystone narrower at the top.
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

void main() {
  GeometryChain chainOf(AdjustmentParams p) => p.geometryChain(kW, kH);

  group('往返：每一段 fwd ∘ inv、inv ∘ fwd ≤ 1e-6 px（640 种配置）', () {
    // Points in each space, covering the image and a margin around it.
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
                // Points beyond the lens fold have no inverse and are left out.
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
            // The whole chain.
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
      // GLSL is column-major: src = M · (u, v, 1).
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
      // Move outward along the diagonal.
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

  group('畸变的缩放', () {
    LensStage stageOf(LensGeometry g) =>
        GeometryChain.of(const SourceInfo(kW, kH), GeometryParams(lens: g)).lens;

    test('就是把没有缩放时的结果绕光心再缩放一次', () {
      const plain = LensGeometry(k1: -0.08, k2: 0.03, centerX: 0.47, centerY: 0.53);
      final a = stageOf(plain);
      for (final s in [0.7, 0.93, 1.2]) {
        final b = stageOf(
          LensGeometry(k1: plain.k1, k2: plain.k2, centerX: plain.centerX, centerY: plain.centerY, scale: s),
        );
        expect(b.isIdentity, isFalse);
        for (final p in [const Vec2(3, 5), const Vec2(100, 90), const Vec2(239, 1), a.center]) {
          final want = a.center + (a.fwd(p)! - a.center) * s;
          expect(b.fwd(p)!.distanceTo(want), lessThan(1e-10), reason: '缩放 $s 点 $p');
          expect(b.inv(want)!.distanceTo(p), lessThan(1e-8), reason: '缩放 $s 点 $p');
        }
      }
    });

    test('只有缩放：没有定义域的限制，来回一致，雅可比就是倍数', () {
      final chain = GeometryChain.of(
        const SourceInfo(kW, kH),
        const GeometryParams(lens: LensGeometry(centerX: 0.4, scale: 1.15)),
      );
      expect(chain.params.isIdentity, isFalse);
      expect(chain.resamples, isTrue);
      for (final p in [const Vec2(0, 0), const Vec2(120.5, 80.5), const Vec2(-900, 1400), chain.lens.center]) {
        final o = chain.toOutput(p)!;
        final d = p - chain.lens.center;
        expect(o.distanceTo(chain.lens.center + d * 1.15), lessThan(1e-9));
        expect(chain.toCanonical(o)!.distanceTo(p), lessThan(1e-9));
        final j = chain.jacobian(p)!;
        for (final (got, want) in [(j.a, 1.15), (j.b, 0), (j.c, 0), (j.d, 1.15)]) {
          expect(got, closeTo(want, 1e-12));
        }
      }
    });

    test('缩小的时候画面的角来自更远的地方：仍在定义域里，有原像', () {
      // 1 / 0.8 = 1.25 half diagonals. Without a wider domain it would end at f(1.5) = 1.23.
      final chain = GeometryChain.of(
        const SourceInfo(kW, kH),
        const GeometryParams(lens: LensGeometry(k1: -0.08, scale: 0.8)),
      );
      expect(LensPoly(-0.08, 0, 0, 0, 0, domainRadius: 1.5).fAtMono, lessThan(1 / 0.8));
      for (final q in [const Vec2(0, 0), const Vec2(kW * 1.0, 0), const Vec2(kW * 1.0, kH * 1.0)]) {
        final c = chain.toCanonical(q);
        expect(c, isNotNull, reason: '$q');
        expect(chain.toOutput(c!)!.distanceTo(q), lessThan(1e-6));
      }
    });
  });

  group('读规范空间的哪一层', () {
    GeometryChain chainOf(LensGeometry g) => GeometryChain.of(const SourceInfo(kW, kH), GeometryParams(lens: g));

    test('放大不到四分之一层不加细，再大就细到够用', () {
      // With k1 alone the corners are enlarged most, by √((1 + 3k1)(1 + k1)).
      for (final (k1, finer) in [(0.0, 0), (0.05, 0), (0.09, 0), (0.1, 1), (0.5, 1), (0.8, 2)]) {
        final chain = chainOf(LensGeometry(k1: k1));
        for (final k in [3, 4]) {
          expect(chain.canonicalLodFor(k), k - finer, reason: 'k1 = $k1，输出第 $k 层');
          // Interpolated reads go one level finer still, with 2×2 samples per output pixel.
          expect(chain.warpSourceLodFor(k), chain.resamples ? k - finer - 1 : k, reason: 'k1 = $k1');
        }
        expect(chain.canonicalLodFor(0), 0, reason: '最细到第 0 层');
      }
    });

    test('缩小时够用就读粗的；镜头校正常见的倍数不加细', () {
      for (final (g, finer) in [
        (const LensGeometry(scale: 1.18), 0),
        (const LensGeometry(scale: 1.2), 1),
        (const LensGeometry(scale: 0.97), 0),
        (const LensGeometry(scale: 0.51), 0),
        (const LensGeometry(scale: 0.5), -1),
        // Wide-angle barrel distortion, scaled so that no border shows.
        (const LensGeometry(k1: -0.05, k2: 0.012, scale: 1.04), 0),
      ]) {
        expect(chainOf(g).canonicalLodFor(3), 3 - finer, reason: 'k1 = ${g.k1}，缩放 ${g.scale}');
      }
    });
  });

  // The crop is moved to whole pixels: without straightening, pixel centers map to pixel centers
  // and nothing is interpolated.
  group('裁剪段：平移取整到整像素', () {
    test('宽高大得离谱：输出不比裁剪前大', () {
      for (final v in const [1.5, 1e9, 1e300]) {
        expect(CropStage(CropBox(width: v, height: v), 600, 400).outputSize, const Size2i(600, 400), reason: '$v');
      }
    });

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

  });
}
