// 蒙版显示（5c 手测 B8：智能选区 / 主体打开「反相」后不是原选区的互补）：
// ① 渲染图：maskView 的覆盖率反相前后逐像素满足 c' = 1 − c（8 位取整，误差 ≤ 1 / 255）；
// ② 提示：红色的透明度 = 0.35 × 覆盖率，连续变化。以前的颜色矩阵按 R 取透明度，而矩阵作用在非预乘
//    颜色上，(c, c, c, c) 解预乘后 R 恒为 1：覆盖率只要 > 0 就是满红，反相后「c < 1」的地方全红，
//    看起来就不是互补（渲染本身一直是对的）。
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/geometry/raster_frame.dart';
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/persistence/asset_store.dart';
import 'package:e4pix/render/graph/shader_registry.dart';
import 'package:e4pix/render/graph/v2/doc_executor.dart';
import 'package:e4pix/render/graph/v2/doc_purposes.dart';
import 'package:e4pix/render/graph/v2/passes.dart';
import 'package:e4pix/widgets/develop/sections/local/mask_tint.dart';

import '../../helpers/doc_v2_samples.dart';
import '../../helpers/render_helpers.dart';

const int kW = 384, kH = 256;

Future<Uint8List> _alpha(ui.Image image) async {
  final bd = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
  final rgba = bd!.buffer.asUint8List();
  return Uint8List.fromList([for (var i = 3; i < rgba.length; i += 4) rgba[i]]);
}

/// 软边的栅格组件（像智能选区 / SAM 的结果）：左右方向的斜坡 + 中间一块实心，覆盖整幅源图
RasterComponent _softRaster(SourceInfo src) {
  const w = 96, h = 64;
  final px = Uint8List(w * h);
  for (var y = 0; y < h; y++) {
    for (var x = 0; x < w; x++) {
      final ramp = (x * 255 / (w - 1)).round();
      final solid = (x - 30).abs() < 10 && (y - 30).abs() < 12;
      px[y * w + x] = solid ? 255 : ramp;
    }
  }
  final a = MaskAsset(px, w, h);
  return RasterComponent(
    id: const NodeId('c_raster'),
    asset: AssetRef(a.id, w, h, px),
    frame: RasterFrame(ui.Rect.fromLTWH(0, 0, src.width.toDouble(), src.height.toDouble()), w, h),
  );
}

void main() {
  late ShaderRegistry shaders;
  late ui.Image image;
  final src = sourceOf(kW, kH);

  setUpAll(() async {
    shaders = await loadShaderRegistry();
    image = await photoLikeSource(kW, kH);
  });
  tearDownAll(() => image.dispose());

  Future<Uint8List> maskOf(EditDocument doc, NodeId local) async {
    final r = await DocRenderExecutor(shaders).render(
      DocRenderRequest(
        document: doc,
        purpose: DocPurpose.maskView,
        maskLocal: local,
        source: CanonicalSource(image, src),
        outputLod: 0,
      ),
    );
    try {
      return await _alpha(r.image);
    } finally {
      r.dispose();
    }
  }

  final cases = <String, List<MaskComponent>>{
    '智能选区 / 主体（软边栅格）': [_softRaster(src)],
    '画笔': [
      BrushComponent(
        id: const NodeId('c_brush'),
        strokes: [strokeOf('s_a', const [Vec2(60, 60), Vec2(300, 180)], radius: 40, hardness: 0.3)],
      ),
    ],
    '栅格 + 线性渐变相交 + 明亮度范围': [
      _softRaster(src),
      const LinearGradientComponent(id: NodeId('c_lin'), op: MaskOp.intersect, start: Vec2(0, 0), end: Vec2(0, 256)),
      const LuminanceRangeComponent(id: NodeId('c_lum'), op: MaskOp.intersect, curve: LumPresetCurve(LumPreset.midtones)),
    ],
  };

  for (final MapEntry(key: name, value: comps) in cases.entries) {
    test('① 反相是逐像素互补：$name', () async {
      final local = localOf('l_a', comps, const {'exposure': 1.0});
      final doc = EditDocument(source: src, locals: [local]);
      final c = await maskOf(doc, local.id);
      final inv = await maskOf(doc.updateLocal(local.id, (l) => l.copyWith(invert: true)), local.id);
      var worst = 0;
      var soft = 0;
      for (var i = 0; i < c.length; i++) {
        worst = (c[i] + inv[i] - 255).abs() > worst ? (c[i] + inv[i] - 255).abs() : worst;
        if (c[i] > 8 && c[i] < 247) soft++;
      }
      expect(worst, lessThanOrEqualTo(1), reason: '$name：c + c\' 偏离 255 最多 $worst');
      expect(soft, greaterThan(c.length ~/ 20), reason: '用例要有足够的软边像素');
    });
  }

  test('② 提示的透明度 = 0.35 × 覆盖率，反相前后两次提示的透明度之和处处相同', () async {
    // 覆盖率 0..255 的斜坡（预乘白色，和 maskView 的输出同一种格式）
    const n = 256;
    final ramp = Uint8List.fromList([for (var i = 0; i < n; i++) i]);
    final inv = Uint8List.fromList([for (var i = 0; i < n; i++) 255 - i]);
    Future<Uint8List> tinted(Uint8List cov, ui.ColorFilter filter) async {
      final mask = await maskToImage(cov, n, 1);
      final out = await drawToImage(n, 1, (c) {
        c.drawImage(mask, ui.Offset.zero, ui.Paint()..colorFilter = filter);
      });
      mask.dispose();
      try {
        return await _alpha(out);
      } finally {
        out.dispose();
      }
    }

    final a = await tinted(ramp, kMaskTintFilter);
    final b = await tinted(inv, kMaskTintFilter);
    for (var i = 0; i < n; i++) {
      expect(a[i], closeTo(kMaskTintOpacity * i, 1.01), reason: '覆盖率 $i/255');
      expect(a[i] + b[i], closeTo(kMaskTintOpacity * 255, 2.01), reason: '覆盖率 $i/255 与反相');
    }

    // 对照：以前按 R 取透明度的矩阵，覆盖率 1/255 就是满红（判据能发现这个缺陷）
    const byRed = ui.ColorFilter.matrix(<double>[
      0, 0, 0, 0, 230, //
      0, 0, 0, 0, 40,
      0, 0, 0, 0, 40,
      kMaskTintOpacity, 0, 0, 0, 0,
    ]);
    final old = await tinted(ramp, byRed);
    expect(old[1], closeTo(kMaskTintOpacity * 255, 1.01));
    expect(old[128], closeTo(kMaskTintOpacity * 255, 1.01));
  });
}
