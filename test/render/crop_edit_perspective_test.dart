// 裁剪编辑模式：开着透视（和镜头）时，裁剪框里看到的就是实际裁出的内容（新管线）
//
// 源图 240×160，R、G 编码像素自身坐标。裁剪编辑模式按 DocPurpose.cropEditor 渲染（preview_area
// 实际用的同一个用途：去掉方向和裁剪框，输出在透视之后的空间），画面经裁剪草稿的几何链（只有
// 方向 / 裁剪）映射到 oriented 空间显示，裁剪框画在 oriented 空间里。对最终输出（DocPurpose.viewport）
// 的每个像素：取它在 oriented 空间的位置（框里的同一点），再看编辑画面在那里显示的源像素，两者应当
// 是同一个位置。
//
// 新管线的几何一次双线性（geometry_warp），坐标图插值后 R、G 就是连续的源坐标（取整），所以按源坐标
// 的偏差判：不拉直时 ≤ 1.5 px（编辑画面按像素取整查找，最多差半个像素再加两边各自的取整），拉直时
// 再加上编辑画面像素格本身的一个对角（≤ 2.5 px）。反例：编辑画面去掉透视（以前的做法）时偏差是
// 几十个像素。旧管线版本（逐位相同）随旧管线删除（§3.5.17）。

import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/geometry/geometry_chain.dart';
import 'package:e4pix/core/geometry/raster_frame.dart';
import 'package:e4pix/core/models/crop_params.dart';
import 'package:e4pix/core/models/geometry_adapter.dart';
import 'package:e4pix/core/models/lens_correction_params.dart';
import 'package:e4pix/core/models/perspective_params.dart';
import 'package:e4pix/render/graph/shader_registry.dart';
import 'package:e4pix/render/graph/v2/doc_executor.dart';
import 'package:e4pix/render/graph/v2/doc_purposes.dart';

import '../helpers/doc_v2_samples.dart';
import '../helpers/render_helpers.dart';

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

  /// 像素 (i, j) 显示的源像素坐标
  (int, int) texel(int i, int j) {
    final o = (j * w + i) * 4;
    return (px[o], px[o + 1]);
  }
}

late ShaderRegistry _shaders;
late ui.Image _coord;
final _src = sourceOf(kW, kH);

Future<_Img> _render(EditDocument doc, {DocPurpose purpose = DocPurpose.viewport}) async {
  final r = await DocRenderExecutor(_shaders).render(
    DocRenderRequest(document: doc, purpose: purpose, source: CanonicalSource(_coord, _src), outputLod: 0),
  );
  final bd = await r.image.toByteData(format: ui.ImageByteFormat.rawRgba);
  final out = _Img(r.image.width, r.image.height, bd!.buffer.asUint8List());
  r.dispose();
  return out;
}

EditDocument _doc({LensCorrectionParams lens = const LensCorrectionParams(), required PerspectiveParams perspective, required CropParams crop}) =>
    EditDocument(
      source: _src,
      geometry: DocumentGeometry(
        lens: lens,
        perspective: perspective,
        orient: crop.orientGeometry,
        crop: crop.cropBox,
      ),
    );

/// 对照结果：样本数、源坐标的最大偏差（px）
typedef _Cmp = ({int n, double maxErr});

/// 最终输出 [out] 的每个像素 vs 编辑画面 [editor] 在裁剪框里同一点显示的内容
_Cmp _compare(_Img out, _Img editor, CropParams draft) {
  // 与 preview_area 的裁剪编辑相同：裁剪草稿的几何链（只有方向 / 裁剪）
  final chain = GeometryChain.of(SourceInfo(editor.w, editor.h), draft.geometry);
  expect((out.w, out.h), (chain.outputSize.width, chain.outputSize.height));
  final outFrame = RasterFrame.covering(out.w * 1.0, out.h * 1.0, out.w, out.h);
  var n = 0;
  var maxErr = 0.0;
  for (var j = 0; j < out.h; j += 2) {
    for (var i = 0; i < out.w; i += 2) {
      final t = out.texel(i, j);
      // 避开源图边缘：镜头 / 透视在图外钳边
      if (t.$1 < 3 || t.$1 > kW - 4 || t.$2 < 3 || t.$2 > kH - 4) continue;
      // 框里的同一点（oriented）→ 编辑画面的像素
      final q = chain.map(outFrame.centerOf(i, j), from: GeoSpace.output, to: GeoSpace.oriented)!;
      final p = chain.map(q, from: GeoSpace.oriented, to: GeoSpace.perspectiveCorrected)!;
      final ex = p.x.floor(), ey = p.y.floor();
      if (ex < 0 || ey < 0 || ex >= editor.w || ey >= editor.h) continue;
      final e = editor.texel(ex, ey);
      n++;
      maxErr = math.max(maxErr, math.sqrt(math.pow(e.$1 - t.$1, 2) + math.pow(e.$2 - t.$2, 2)));
    }
  }
  return (n: n, maxErr: maxErr);
}

void main() {
  setUpAll(() async {
    _shaders = await loadShaderRegistry();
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
    final seen = <String>[];
    for (final lens in lenses.entries) {
      for (final persp in perspectives.entries) {
        for (final crop in crops) {
          final doc = _doc(lens: lens.value, perspective: persp.value, crop: crop);
          final out = await _render(doc);
          final editor = await _render(doc, purpose: DocPurpose.cropEditor);
          final c = _compare(out, editor, crop);
          final tag = '${lens.key} ${persp.key} o=${crop.orientation}'
              '${crop.straighten != 0 ? ' st=${crop.straighten}' : ''}';
          final limit = crop.straighten == 0 ? 1.5 : 2.5;
          seen.add('$tag ${c.maxErr.toStringAsFixed(2)}');
          if (c.n < 1500 || c.maxErr > limit) {
            bad.add('$tag：样本 ${c.n}，最大偏差 ${c.maxErr.toStringAsFixed(2)}（上限 $limit）');
          }
        }
      }
    }
    // ignore: avoid_print
    print('源坐标最大偏差：${seen.join('；')}');
    expect(bad, isEmpty, reason: bad.join('\n'));
  });

  test('反例：编辑画面去掉透视（以前的做法）时，这个检查会失败', () async {
    for (final persp in perspectives.values) {
      for (final crop in crops.where((c) => c.straighten == 0)) {
        final doc = _doc(perspective: persp, crop: crop);
        final out = await _render(doc);
        final old = await _render(
          _doc(perspective: PerspectiveParams.identity, crop: CropParams.identity),
          purpose: DocPurpose.cropEditor,
        );
        final c = _compare(out, old, crop);
        expect(c.maxErr, greaterThan(10), reason: 'o=${crop.orientation}：最大偏差 ${c.maxErr}');
      }
    }
  });
}
