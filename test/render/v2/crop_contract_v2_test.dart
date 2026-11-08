// test/geometry/crop_contract_port_test.dart 里渲染相关用例的 v2 移植版本（§3.2.11，阶段 5b 验收）：
// 同样的问题，改由新管线回答——标注存在规范空间 C，经 DocRenderExecutor（geometry_warp）渲染。
//
//   - 像素画笔：屏幕点击 → ViewTransform → GeometryChain.toCanonical → 修饰笔画（仿制）→ viewport
//     渲染，dab 落在点击处（≤ 1 px），预览的正向映射回到点击处。方向 0–3 × 拉直 {0°, 7.5°}，另有
//     镜头、透视各一组（旧文件只有方向和拉直）；
//   - SAM / 智能选区的种子：屏幕上点到的内容 = 种子在规范 guide（samGuide）上指向的内容；
//   - 选区栅格：半分辨率的 C 栅格组件经 coverage warp 后覆盖输出中同一块内容；
//   - 组合效应：在物体 A 上点一下（假分割器），蒙版覆盖 A，不覆盖对称位置的诱饵 B；
//   - 半像素：180° 下单列栅格在输出里仍是单列、值为 255。
//
// 旧文件的「契约」组已由 chain_contract_test / warp_contract_test 覆盖；「笔画进行中的 overlay」组在
// 新管线里失去对象（overlay 不再渲染内容，阶段 7 由「实时 = 最终」取代）。
//
// 源图用对齐矩阵的 240×160 坐标图（旧文件是 120×80），内容坐标相应 ×2。

import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/geometry/geometry_chain.dart';
import 'package:e4pix/core/geometry/raster_frame.dart';
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/core/geometry/view_transform.dart';
import 'package:e4pix/core/models/lens_correction_params.dart';
import 'package:e4pix/core/models/perspective_params.dart';
import 'package:e4pix/core/registry/registry.dart';
import 'package:e4pix/persistence/asset_store.dart';
import 'package:e4pix/render/graph/shader_registry.dart';
import 'package:e4pix/render/graph/v2/doc_purposes.dart';

import '../../helpers/alignment_v2_helpers.dart';
import '../../helpers/render_helpers.dart';

const _barrel = LensCorrectionParams(distortionEnabled: true, distortionK1: -0.08);
const _keystone = PerspectiveParams(topLeftX: 0.08, topRightX: -0.08);

final class _Geo {
  final String name;
  final DocumentGeometry geometry;
  const _Geo(this.name, this.geometry);

  @override
  String toString() => name;
}

_Geo _orient(
  int q,
  double st, {
  LensCorrectionParams lens = LensCorrectionParams.neutral,
  PerspectiveParams persp = const PerspectiveParams(),
  String tag = '',
}) => _Geo(
  'o=$q${st != 0 ? ' st=$st' : ''}$tag',
  DocumentGeometry(
    lens: lens,
    perspective: persp,
    orient: OrientGeometry(quarterTurns: q, straighten: st),
  ),
);

/// 方向 0–3 × 拉直 {0°, 7.5°}
final _orientConfigs = [
  for (var q = 0; q < 4; q++)
    for (final st in [0.0, 7.5]) _orient(q, st),
];

/// 另加镜头、透视各一组（阶段 2 失败过的方向 1 / 3）
final _extraConfigs = [_orient(1, 7.5, lens: _barrel, tag: ' 桶形'), _orient(3, 7.5, persp: _keystone, tag: ' 梯形')];

const _clicks = [ui.Offset(0.25, 0.30), ui.Offset(0.70, 0.62)];

ViewTransform _viewOf(GeometryChain chain) {
  final out = chain.outputSize;
  return ViewTransform(
    outputSize: ui.Size(out.width * 1.0, out.height * 1.0),
    displaySize: ui.Size(out.width * 2.0, out.height * 2.0),
  );
}

RasterComponent _raster(String id, Uint8List mask, int w, int h, RasterFrame frame) => RasterComponent(
  id: NodeId(id),
  asset: AssetRef(MaskAsset(mask, w, h).id, w, h, mask),
  frame: frame,
  provenance: RasterProvenance(producer: 'test', seeds: const [], guideTap: 'retouched', guideMaxEdge: math.max(w, h)),
);

LocalAdjustment _local(String id, MaskComponent c) =>
    LocalAdjustment(id: NodeId(id), components: [c], effect: ParamsEffect(LocalParamValues(const {'exposure': 1.0})));

void main() {
  late ShaderRegistry shaders;
  late CoordImages images;

  setUpAll(() async {
    shaders = await loadShaderRegistry();
    images = await CoordImages.create();
  });

  tearDownAll(() => images.dispose());

  Future<Uint8List> rgba(EditDocument doc, DocPurpose p, {NodeId? mask}) async {
    final r = await renderAlign(shaders, images.coarse, doc, p, mask: mask);
    try {
      return await readRgba(r.image);
    } finally {
      r.dispose();
    }
  }

  /// 每个输出像素显示的 C 坐标（亚像素解码）
  Future<Vec2 Function(int x, int y)> shownOf(EditDocument doc, int w) async {
    final at = await renderShown(shaders, images, doc);
    return (x, y) => at(y * w + x);
  }

  group('像素画笔：屏幕 → ViewTransform → toCanonical → 修饰笔画 → viewport', () {
    for (final g in [..._orientConfigs, ..._extraConfigs]) {
      test('松手后 dab 落在点击处（$g）', () async {
        final chain = GeometryChain.of(kAlignSource, g.geometry.params);
        final view = _viewOf(chain);
        final out = chain.outputSize;
        final plain = EditDocument(source: kAlignSource, geometry: g.geometry);
        final before = await rgba(plain, DocPurpose.viewport);
        final bad = <String>[];
        for (final click in _clicks) {
          final screen = view.outputNormToDisplay(click);
          final c = chain.toCanonical(view.displayToOutput(screen))!;
          // 预览：落笔点的正向映射回到点击处
          final preview = view.outputToDisplay(chain.toOutput(c)!);
          // 仿制：取样偏移指向图像中心，源与目标都在坐标图的线性区里，差值 = 偏移 × 覆盖率
          final off = (const Vec2(kAlignW / 2, kAlignH / 2) - c) * 0.4;
          final doc = plain.copyWith(
            retouch: RetouchStack(
              layers: [
                RetouchLayer(
                  id: const NodeId('r'),
                  strokes: [
                    RetouchStroke(
                      stroke: Stroke(
                        id: const NodeId('s'),
                        radius: 3,
                        hardness: 0.9,
                        points: StrokePoints.fromVecs([c]),
                      ),
                      toolId: 'clone',
                      toolVersion: 1,
                      data: OffsetToolData(off),
                    ),
                  ],
                ),
              ],
            ),
          );
          final after = await rgba(doc, DocPurpose.viewport);
          var sx = 0.0, sy = 0.0, sw = 0.0;
          for (var y = 0; y < out.height; y++) {
            for (var x = 0; x < out.width; x++) {
              final i = (y * out.width + x) * 4;
              final d = ((after[i] - before[i]).abs() + (after[i + 1] - before[i + 1]).abs()).toDouble();
              sx += d * (x + 0.5);
              sy += d * (y + 0.5);
              sw += d;
            }
          }
          final want = view.displayToOutput(screen);
          final landed = sw == 0 ? null : Vec2(sx / sw, sy / sw);
          final err = landed == null ? double.infinity : landed.distanceTo(want);
          if (err > 1.0 || (preview - screen).distance > 1e-6) {
            bad.add('点击 $screen（输出 $want）→ 预览 $preview，dab 落在 $landed，误差 $err');
          }
        }
        expect(bad, isEmpty, reason: bad.join('\n'));
      });
    }
  });

  group('SAM / 智能选区', () {
    for (final g in [..._orientConfigs, ..._extraConfigs]) {
      test('种子：屏幕上点到的内容 = 种子在规范 guide 上指向的内容（$g）', () async {
        final chain = GeometryChain.of(kAlignSource, g.geometry.params);
        final view = _viewOf(chain);
        final out = chain.outputSize;
        final doc = EditDocument(source: kAlignSource, geometry: g.geometry);
        final shown = await shownOf(doc, out.width);
        final gr = await renderAlign(shaders, images.coarse, doc, DocPurpose.samGuide);
        final guideFrame = gr.canonicalFrame!;
        final guide = await readRgba(gr.image);
        gr.dispose();
        final bad = <String>[];
        for (final click in _clicks) {
          // 点在输出像素中心：显示的内容就是这个像素解码出的坐标
          final o = view.displayToOutput(view.outputNormToDisplay(click));
          final ox = o.x.floor(), oy = o.y.floor();
          final center = Vec2(ox + 0.5, oy + 0.5);
          final seed = chain.toCanonical(center)!;
          final displayed = shown(ox, oy);
          final (gx, gy) = guideFrame.pixelAt(seed)!;
          final atSeed = decode(guide, gy * guideFrame.width + gx);
          final want = Vec2(pixelCenter(seed.x.floor()), pixelCenter(seed.y.floor()));
          if (displayed.distanceTo(seed) > 0.25 || atSeed != want) {
            bad.add('输出像素 ($ox, $oy) 显示 $displayed，种子 $seed，guide 上是 $atSeed');
          }
        }
        expect(bad, isEmpty, reason: bad.join('\n'));
      });

      test('选区栅格经 coverage warp 后覆盖输出中同一块内容（$g）', () async {
        final chain = GeometryChain.of(kAlignSource, g.geometry.params);
        final out = chain.outputSize;
        // 半分辨率的 C 栅格：C 像素 [20, 80)×[16, 60)
        const bw = kAlignW ~/ 2, bh = kAlignH ~/ 2;
        bool inSel(double x, double y) => x >= 20 && x < 80 && y >= 16 && y < 60;
        final frame = RasterFrame.covering(kAlignW * 1.0, kAlignH * 1.0, bw, bh);
        final mask = Uint8List(bw * bh);
        for (var y = 0; y < bh; y++) {
          for (var x = 0; x < bw; x++) {
            final p = frame.centerOf(x, y);
            if (inSel(p.x, p.y)) mask[y * bw + x] = 255;
          }
        }
        final plain = EditDocument(source: kAlignSource, geometry: g.geometry);
        final doc = plain.copyWith(locals: [_local('l', _raster('c', mask, bw, bh, frame))]);
        final cov = await rgba(doc, DocPurpose.maskView, mask: const NodeId('l'));
        final shown = await shownOf(plain, out.width);
        var agree = 0, total = 0;
        for (var y = 0; y < out.height; y++) {
          for (var x = 0; x < out.width; x++) {
            if (chain.toCanonical(Vec2(x + 0.5, y + 0.5)) == null) continue;
            final m = robust(inSel, shown(x, y));
            if (m == null) continue;
            total++;
            if ((cov[(y * out.width + x) * 4 + 3] > 127) == m) agree++;
          }
        }
        expect(total, greaterThan(100));
        expect(agree / total, greaterThanOrEqualTo(0.99), reason: '一致率 $agree/$total');
      });
    }
  });

  group('组合效应：种子 + 假分割器，点 A 得到 A，不是对称位置的 B', () {
    for (var q = 0; q < 4; q++) {
      final g = _orient(q, 0);
      test('点击物体 A 后蒙版覆盖的是 A（$g）', () async {
        final chain = GeometryChain.of(kAlignSource, g.geometry.params);
        final view = _viewOf(chain);
        final out = chain.outputSize;
        final plain = EditDocument(source: kAlignSource, geometry: g.geometry);
        // 用户在屏幕上点 A 的竖条中部
        final screen = view.outputToDisplay(chain.toOutput(const Vec2(47.5, 60.5))!);
        final seed = chain.toCanonical(view.displayToOutput(screen))!;
        final seedOn = inA(seed.x, seed.y) ? 'A' : (inB(seed.x, seed.y) ? 'B' : '背景');
        final sam = await fakeSegment(shaders, images.coarse, plain, DocPurpose.samGuide, seed, 'c_sam');
        final cov = await rgba(
          plain.copyWith(locals: [_local('l', sam)]),
          DocPurpose.maskView,
          mask: const NodeId('l'),
        );
        final shown = await shownOf(plain, out.width);
        var aCovered = 0, aTotal = 0, outsideMasked = 0;
        for (var y = 0; y < out.height; y++) {
          for (var x = 0; x < out.width; x++) {
            final s = shown(x, y);
            final m = cov[(y * out.width + x) * 4 + 3] > 127;
            final a = robust(inA, s);
            if (a == true) {
              aTotal++;
              if (m) aCovered++;
            } else if (a == false && m) {
              outsideMasked++;
            }
          }
        }
        expect(
          seedOn == 'A' && aTotal > 100 && aCovered == aTotal && outsideMasked == 0,
          isTrue,
          reason: '种子落在 $seedOn；A 内覆盖 $aCovered/$aTotal；A 外误覆盖 $outsideMasked',
        );
      });
    }
  });

  group('选区栅格的像素中心约定', () {
    test('180° 旋转下单列栅格仍是单列、值为 255', () async {
      const g = DocumentGeometry(orient: OrientGeometry(quarterTurns: 2));
      final mask = Uint8List(kAlignW * kAlignH);
      for (var y = 0; y < kAlignH; y++) {
        mask[y * kAlignW + 40] = 255;
      }
      final frame = RasterFrame.covering(kAlignW * 1.0, kAlignH * 1.0, kAlignW, kAlignH);
      final doc = EditDocument(
        source: kAlignSource,
        geometry: g,
        locals: [_local('l', _raster('c', mask, kAlignW, kAlignH, frame))],
      );
      final cov = await rgba(doc, DocPurpose.maskView, mask: const NodeId('l'));
      const y = kAlignH ~/ 2;
      // C 列 40 → 输出列 240 − 1 − 40 = 199
      final row = [for (var x = 197; x <= 201; x++) cov[(y * kAlignW + x) * 4 + 3]];
      // 每个值允许差 ±1 / 255：GPU 双线性采样的定点子纹素精度——取样点正好在纹素中心、浮点坐标有
      // 极小的负误差时，邻居分到 1/256 的权重（2304FPN6DC 上是 [0, 1, 254, 0, 0]）。真正的半像素
      // 错误会把这一列分成两半（约 128 / 127），仍然通不过
      const want = [0, 0, 255, 0, 0];
      for (var i = 0; i < want.length; i++) {
        expect((row[i] - want[i]).abs(), lessThanOrEqualTo(1), reason: '输出列 197..201 的覆盖率：$row');
      }
    });
  });
}
