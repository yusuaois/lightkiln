// 裁剪编辑模式：开着透视（和镜头）时，裁剪框里看到的就是实际裁出的内容
//
// 源图 240×160，R、G 编码像素自身坐标。裁剪编辑模式渲染 cropEditorRenderParams(params)
// （preview_area 实际用的同一个函数），画面经裁剪草稿的几何链（只有方向 / 裁剪）从透视之后的
// 空间映射到 oriented 空间显示，裁剪框画在 oriented 空间里。对最终输出的每个像素：取它在
// oriented 空间的位置（框里的同一点），再看编辑画面在那里显示的源像素，两者必须相同。
// 反例：以前编辑画面去掉了透视，同一检查会大面积不一致。

import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/geometry/geometry_chain.dart';
import 'package:e4pix/core/geometry/raster_frame.dart';
import 'package:e4pix/core/models/adjustment_params.dart';
import 'package:e4pix/core/models/crop_params.dart';
import 'package:e4pix/core/models/geometry_adapter.dart';
import 'package:e4pix/core/models/lens_correction_params.dart';
import 'package:e4pix/core/models/perspective_params.dart';
import 'package:e4pix/render/full_pipeline_renderer.dart';
import 'package:e4pix/widgets/preview/preview_area.dart';

const int kW = 240, kH = 160;

Future<ui.Image> _imageFromRgba(Uint8List rgba, int w, int h) {
  final c = Completer<ui.Image>();
  ui.decodeImageFromPixels(rgba, w, h, ui.PixelFormat.rgba8888, c.complete);
  return c.future;
}

class _Img {
  final int w, h;
  final Uint8List px;
  _Img(this.w, this.h, this.px);

  /// 像素 (i, j) 显示的源像素坐标；透明返回 null
  (int, int)? texel(int i, int j) {
    final o = (j * w + i) * 4;
    if (px[o + 3] != 255) return null;
    return (px[o], px[o + 1]);
  }
}

late ui.FragmentProgram _develop, _mask, _lens, _persp;
late ui.Image _coord;

Future<_Img> _render(AdjustmentParams p) async {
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
  final bd = await img.toByteData(format: ui.ImageByteFormat.rawRgba);
  final r = _Img(img.width, img.height, bd!.buffer.asUint8List());
  img.dispose();
  return r;
}

/// 对照结果：样本数、源像素不同的样本数、源坐标的最大偏差（px）
typedef _Cmp = ({int n, int wrong, double maxErr});

/// 最终输出 [out] 的每个像素 vs 编辑画面 [editor] 在裁剪框里同一点显示的内容
_Cmp _compare(_Img out, _Img editor, CropParams draft) {
  // 与 preview_area 的 _buildCropEdit 相同：裁剪草稿的几何链（只有方向 / 裁剪）
  final chain = GeometryChain.of(SourceInfo(editor.w, editor.h), draft.geometry);
  expect((out.w, out.h), (chain.outputSize.width, chain.outputSize.height));
  final outFrame = RasterFrame.covering(out.w * 1.0, out.h * 1.0, out.w, out.h);
  var n = 0, wrong = 0;
  var maxErr = 0.0;
  for (var j = 0; j < out.h; j += 2) {
    for (var i = 0; i < out.w; i += 2) {
      final t = out.texel(i, j);
      // 避开源图边缘：Canvas 的 high 档在边缘 clamp，镜头 / 透视在图外钳边
      if (t == null || t.$1 < 3 || t.$1 > kW - 4 || t.$2 < 3 || t.$2 > kH - 4) {
        continue;
      }
      // 框里的同一点（oriented）→ 编辑画面的像素
      final q = chain.map(outFrame.centerOf(i, j), from: GeoSpace.output, to: GeoSpace.oriented)!;
      final p = chain.map(q, from: GeoSpace.oriented, to: GeoSpace.perspectiveCorrected)!;
      final e = editor.texel(p.x.floor(), p.y.floor());
      if (e == null) continue;
      n++;
      if (e != t) wrong++;
      maxErr = math.max(
        maxErr,
        math.sqrt(math.pow(e.$1 - t.$1, 2) + math.pow(e.$2 - t.$2, 2)),
      );
    }
  }
  return (n: n, wrong: wrong, maxErr: maxErr);
}

void main() {
  setUpAll(() async {
    _develop = await ui.FragmentProgram.fromAsset('assets/shaders/develop.frag');
    _mask = await ui.FragmentProgram.fromAsset('assets/shaders/develop_mask.frag');
    _lens = await ui.FragmentProgram.fromAsset('assets/shaders/lens_correct.frag');
    _persp = await ui.FragmentProgram.fromAsset('assets/shaders/perspective.frag');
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

  const lenses = {
    '无镜头': LensCorrectionParams(),
    '桶形': LensCorrectionParams(distortionEnabled: true, distortionK1: -0.08),
  };
  final perspectives = {
    '垂直 +30': PerspectiveParams.fromKeystone(vertical: 30),
    '水平 −20 垂直 +15': PerspectiveParams.fromKeystone(horizontal: -20, vertical: 15),
  };
  const crops = [
    CropParams(x: 0.1, y: 0.05, width: 0.8, height: 0.85),
    CropParams(orientation: 1, flipH: true, x: 0.1013, y: 0.0571, width: 0.7744, height: 0.8129),
    CropParams(orientation: 2, flipV: true, x: 0.2, y: 0.1, width: 0.6, height: 0.7),
    CropParams(orientation: 3, straighten: 5, x: 0.15, y: 0.1, width: 0.7, height: 0.75),
  ];

  test('开着透视：裁剪框里看到的 = 实际裁出的（16 种配置）', () async {
    final bad = <String>[];
    for (final lens in lenses.entries) {
      for (final persp in perspectives.entries) {
        for (final crop in crops) {
          final params = AdjustmentParams(
            lensCorrection: lens.value,
            perspective: persp.value,
            crop: crop,
          );
          final out = await _render(params);
          final editor = await _render(cropEditorRenderParams(params));
          final c = _compare(out, editor, crop);
          final tag = '${lens.key} ${persp.key} o=${crop.orientation}'
              '${crop.straighten != 0 ? ' st=${crop.straighten}' : ''}';
          // 不拉直：像素中心对像素中心，源像素必须相同。拉直时 Canvas 在透视结果上插值，
          // 而透视结果来自最近邻的镜头 / 透视 pass，相邻像素的源坐标会跳格：与契约测试相同，
          // ≤ 1.5 px + 每个上游最近邻 pass 0.75 px（少了透视时偏差是几十个像素）
          final passes = (lens.value.distortionEnabled ? 1 : 0) + 1;
          final ok = crop.straighten == 0
              ? c.wrong == 0
              : c.maxErr <= 1.5 + 0.75 * passes;
          if (c.n < 1500 || !ok) {
            bad.add('$tag：样本 ${c.n}，不同 ${c.wrong}，最大偏差 ${c.maxErr.toStringAsFixed(2)}');
          }
        }
      }
    }
    expect(bad, isEmpty, reason: bad.join('\n'));
  });

  test('反例：编辑画面去掉透视（以前的做法）时，这个检查会失败', () async {
    for (final persp in perspectives.values) {
      for (final crop in crops.where((c) => c.straighten == 0)) {
        final params = AdjustmentParams(perspective: persp, crop: crop);
        final out = await _render(params);
        final old = await _render(
          params.copyWith(crop: CropParams.identity, perspective: PerspectiveParams.identity),
        );
        final c = _compare(out, old, crop);
        expect(c.wrong / c.n, greaterThan(0.3), reason: 'o=${crop.orientation}：不同 ${c.wrong} / ${c.n}');
      }
    }
  });
}
