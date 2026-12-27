// Mask view, inverted and not:
// - Graph: the maskView coverage satisfies c' = 1 − c for every pixel (8-bit rounding, error ≤ 1 /
//   255).
// - Hint: the opacity of the red overlay is 0.35 × coverage and changes continuously. The color
//   matrix has to take it from alpha: matrices work on colors that are not premultiplied, where R
//   of (c, c, c, c) is always 1, so any coverage > 0 would show as full red and an inverted mask
//   would not look complementary.
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/raster_frame.dart';
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:lightkiln/persistence/asset_store.dart';
import 'package:lightkiln/render/graph/shader_registry.dart';
import 'package:lightkiln/render/graph/v2/doc_executor.dart';
import 'package:lightkiln/render/graph/v2/doc_purposes.dart';
import 'package:lightkiln/render/graph/v2/passes.dart';
import 'package:lightkiln/widgets/develop/sections/local/mask_tint.dart';

import '../../helpers/doc_v2_samples.dart';
import '../../helpers/render_helpers.dart';

const int kW = 384, kH = 256;

Future<Uint8List> _alpha(ui.Image image) async {
  final bd = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
  final rgba = bd!.buffer.asUint8List();
  return Uint8List.fromList([for (var i = 3; i < rgba.length; i += 4) rgba[i]]);
}

/// A raster component with soft edges, like the result of a smart region or SAM: horizontal ramps
/// around a solid middle, covering the whole source.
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
    'smart region / subject (raster with soft edges)': [_softRaster(src)],
    'brush': [
      BrushComponent(
        id: const NodeId('c_brush'),
        strokes: [strokeOf('s_a', const [Vec2(60, 60), Vec2(300, 180)], radius: 40, hardness: 0.3)],
      ),
    ],
    'raster + linear gradient that intersects + luminance range': [
      _softRaster(src),
      const LinearGradientComponent(id: NodeId('c_lin'), op: MaskOp.intersect, start: Vec2(0, 0), end: Vec2(0, 256)),
      const LuminanceRangeComponent(id: NodeId('c_lum'), op: MaskOp.intersect, curve: LumPresetCurve(LumPreset.midtones)),
    ],
  };

  for (final MapEntry(key: name, value: comps) in cases.entries) {
    test('invert is complementary for every pixel: $name', () async {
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
      expect(worst, lessThanOrEqualTo(1), reason: "$name: c + c' differs from 255 by at most $worst");
      expect(soft, greaterThan(c.length ~/ 20), reason: 'there should be enough soft pixels');
    });
  }

  test('hint opacity = 0.35 × coverage, and the opacities of the hint and the inverted hint add up to the same value everywhere', () async {
    // Ramp of coverage 0..255 in premultiplied white, the format of maskView output.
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
      expect(a[i], closeTo(kMaskTintOpacity * i, 1.01), reason: 'coverage $i/255');
      expect(a[i] + b[i], closeTo(kMaskTintOpacity * 255, 2.01), reason: 'coverage $i/255 and inverted');
    }

    // For comparison: a matrix that takes the opacity from R shows full red from a coverage of
    // 1/255, which the check must detect.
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
