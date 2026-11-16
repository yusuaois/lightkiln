// 契约测试：按 tile 渲染时「一个输出 tile 需要输入层的哪一块」是保守的（阶段 6 子步骤 c，纯 Dart）。
//
// geometry_warp 画输出层的一个 tile 时只拿到输入层的一块（WarpGeometry.sampledTexels 给出的像素矩形）。
// 这一块不够大的话，shader 读到的是块的边上复制出来的纹素，结果在 tile 接缝处出错。这里在 512 种几何
// 配置 + 几种极端配置下，逐 tile 用稠密取样核对：shader 会读的每个纹素都在给出的矩形里。
//
// 1. sampledTexels（图像模式：超采样的 2×2 个点、TCA 的 R / B 通道、源图外钳边；覆盖率模式：只有
//    有原像的点）；矩形里有没有原像的点、算不出保守的外包时返回 null（调用方读整层）。
// 2. GeometryChain.canonicalBoundsOf / outputBoundsOf（§3.5.8 的遗留）：包住稠密取样的真实映射。
//
// GPU 上的对应检查是 tile_seam_test 的品红模式（shader 自己报告读到了给它的区域之外）。

import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/geometry/geometry_chain.dart';
import 'package:e4pix/core/geometry/raster_frame.dart';
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/core/models/crop_params.dart';
import 'package:e4pix/core/models/geometry_adapter.dart';
import 'package:e4pix/core/models/lens_correction_params.dart';
import 'package:e4pix/core/models/perspective_params.dart';
import 'package:e4pix/render/tiles/tile_id.dart';

import 'chain_contract_test.dart' show descCrop, lensConfigs, orientCropConfigs, paramsOf, perspectiveConfigs;

// 24MP：tile 是真实的 512 网格
const int _w = 6024, _h = 4016;

/// 极端配置：强桶形（画面里有折叠区）、强透视（远端过采样很多倍）、强透视 + 拉直
const _extreme = <String, (LensCorrectionParams, PerspectiveParams, CropParams)>{
  '强桶形 k1=-0.2': (
    LensCorrectionParams(distortionEnabled: true, distortionK1: -0.2),
    PerspectiveParams(),
    CropParams(),
  ),
  '强枕形 k1=+0.2 + 拉直': (
    LensCorrectionParams(distortionEnabled: true, distortionK1: 0.2),
    PerspectiveParams(),
    CropParams(straighten: 12),
  ),
  '强透视': (
    LensCorrectionParams(),
    PerspectiveParams(topLeftX: 0.35, topRightX: -0.35),
    CropParams(),
  ),
  '强透视 + 桶形 + 90° + 拉直': (
    LensCorrectionParams(distortionEnabled: true, distortionK1: -0.12),
    PerspectiveParams(topLeftX: 0.3, topRightX: -0.3, bottomLeftY: -0.1),
    CropParams(orientation: 1, straighten: -9),
  ),
};

/// 每层抽的 tile：四角、四边的中点、中心，再加几个固定位置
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

/// tile 里的稠密取样位置（输出 LOD 像素坐标）：每隔 [stride] 个像素（含四条边上的像素），每个像素取
/// 2×2 超采样的 4 个点（±0.25）和像素中心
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
  /// 核对一条链：各 LOD、抽样的 tile。返回统计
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
            // 覆盖率模式：没有原像的点不取样
            if (!image && !sm.valid) continue;
            st.points++;
            final cs = <Vec2>[sm.c];
            if (image && caRed != 1) cs.add(g.lensCenter + (sm.c - g.lensCenter) * caRed);
            if (image && caBlue != 1) cs.add(g.lensCenter + (sm.c - g.lensCenter) * caBlue);
            for (var c in cs) {
              if (image) c = Vec2(c.x.clamp(0.0, _w.toDouble()), c.y.clamp(0.0, _h.toDouble()));
              // shader：层的像素坐标钳到纹素中心之间，读 floor(u) 和 floor(u) + 1（钳到最后一个纹素）
              final ux = level.sampleIndexX(c.x).clamp(0.0, level.width - 1.0);
              final uy = level.sampleIndexY(c.y).clamp(0.0, level.height - 1.0);
              final i0 = ux.floor(), j0 = uy.floor();
              final i1 = math.min(i0 + 1, level.width - 1), j1 = math.min(j0 + 1, level.height - 1);
              final ok = i0 >= region.left && i1 < region.right && j0 >= region.top && j1 < region.bottom;
              if (!ok) {
                fail('$what，LOD $k，$t（${image ? '图像' : '覆盖率'}）：位置 $q 读纹素 ($i0..$i1, $j0..$j1)，'
                    '不在给出的区域 $region 里');
              }
            }
          }
        }
      }
    }
  }

  group('sampledTexels 包住 shader 会读的全部纹素', () {
    final crops = orientCropConfigs();
    for (final lens in lensConfigs.entries) {
      for (final persp in perspectiveConfigs.entries) {
        test('${lens.key} × ${persp.key} × 64 种方向 / 裁剪，LOD 0 / 2', () {
          final st = _Stats();
          for (final crop in crops) {
            final chain = paramsOf(lens: lens.value, persp: persp.value, crop: crop).geometryChain(_w, _h);
            check('${lens.key} × ${persp.key} × ${descCrop(crop)}', chain, st, caRed: 1.0006, caBlue: 0.9995);
          }
          // ignore: avoid_print
          print('${lens.key} × ${persp.key}：${st.tiles} 个 tile，${st.regions} 个区域（平均占层的 '
              '${(100 * st.areaRatio / math.max(1, st.regions)).toStringAsFixed(2)}%），${st.whole} 个读整层，'
              '${st.points} 个取样点');
          expect(st.regions, greaterThan(st.whole), reason: '大多数 tile 应当有区域');
        });
      }
    }

    for (final e in _extreme.entries) {
      test('极端：${e.key}', () {
        final st = _Stats();
        final (lens, persp, crop) = e.value;
        final chain = paramsOf(lens: lens, persp: persp, crop: crop).geometryChain(_w, _h);
        check(e.key, chain, st, caRed: 1.002, caBlue: 0.998, stride: 13);
        // ignore: avoid_print
        print('${e.key}：${st.tiles} 个 tile，${st.regions} 个区域，${st.whole} 个读整层');
      });
    }

    test('只有方向 / 裁剪（不插值）：区域就是 tile 的原像，不多出一圈以上', () {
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

  group('canonicalBoundsOf / outputBoundsOf 包住真实映射（§3.5.8 的遗留）', () {
    final crops = orientCropConfigs();
    for (final lens in lensConfigs.entries) {
      for (final persp in perspectiveConfigs.entries) {
        test('${lens.key} × ${persp.key}', () {
          for (final crop in crops) {
            final chain = paramsOf(lens: lens.value, persp: persp.value, crop: crop).geometryChain(_w, _h);
            final what = '${lens.key} × ${persp.key} × ${descCrop(crop)}';
            // 输出 tile → C
            final layer = TileLayer.output(chain.outputSize, 0);
            for (final t in _sampleTiles(layer)) {
              final r = layer.rectOf(t).toRect();
              final b = chain.canonicalBoundsOf(r);
              for (var j = 0; j <= 40; j++) {
                for (var i = 0; i <= 40; i++) {
                  final c = chain.toCanonical(Vec2(r.left + r.width * i / 40, r.top + r.height * j / 40));
                  if (c == null) continue;
                  expect(b, isNotNull, reason: '$what $t：有原像的点，外包却是 null');
                  expect(
                    b!.inflate(1e-6).contains(c.toOffset()),
                    isTrue,
                    reason: '$what $t：$c 不在 canonicalBoundsOf = $b 里',
                  );
                }
              }
            }
            // C 的 tile → 输出
            const canon = TileLayer(TileSpace.canonical, 0, TileRect(0, 0, _w, _h));
            for (final t in _sampleTiles(canon)) {
              final r = canon.rectOf(t).toRect();
              final b = chain.outputBoundsOf(r);
              for (var j = 0; j <= 40; j++) {
                for (var i = 0; i <= 40; i++) {
                  final o = chain.toOutput(Vec2(r.left + r.width * i / 40, r.top + r.height * j / 40));
                  if (o == null) continue;
                  expect(b, isNotNull, reason: '$what $t：能映射的点，外包却是 null');
                  expect(
                    b!.inflate(1e-6).contains(o.toOffset()),
                    isTrue,
                    reason: '$what $t：$o 不在 outputBoundsOf = $b 里',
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
