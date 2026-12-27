// Crop editing with perspective and lens correction: the crop box shows exactly what the crop
// outputs.
//
// The 240×160 source encodes each pixel's own coordinates in R and G. The editor renders with
// DocPurpose.cropEditor, as preview_area does: without orientation and crop, in the space after
// perspective. The geometry chain of the crop draft (orientation and crop only) maps that picture
// to oriented space, where the crop box is drawn. For every pixel of the final output
// (DocPurpose.viewport) the test takes the same point in oriented space and compares the source
// pixel the editor shows there.
//
// The geometry resamples once, bilinearly, so R and G stay continuous source coordinates. The
// tolerance is 1.5 px without straighten (the lookup rounds to whole editor pixels, and both sides
// round their values) and 2.5 px with it, which adds a diagonal of the editor's pixel grid. In the
// counterexample the editor drops the perspective and the deviation is tens of pixels.

import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/geometry_chain.dart';
import 'package:lightkiln/core/geometry/raster_frame.dart';
import 'package:lightkiln/core/models/crop_params.dart';
import 'package:lightkiln/core/models/geometry_adapter.dart';
import 'package:lightkiln/core/models/lens_correction_params.dart';
import 'package:lightkiln/core/models/perspective_params.dart';
import 'package:lightkiln/render/graph/shader_registry.dart';
import 'package:lightkiln/render/graph/v2/doc_executor.dart';
import 'package:lightkiln/render/graph/v2/doc_purposes.dart';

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

  /// Source pixel coordinates shown at pixel (i, j).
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

/// Number of samples and largest deviation of the source coordinates in px.
typedef _Cmp = ({int n, double maxErr});

/// Compares every pixel of the final output [out] with what [editor] shows at the same point of the
/// crop box.
_Cmp _compare(_Img out, _Img editor, CropParams draft) {
  // Geometry chain of the crop draft (orientation and crop only), as in the crop editing of
  // preview_area.
  final chain = GeometryChain.of(SourceInfo(editor.w, editor.h), draft.geometry);
  expect((out.w, out.h), (chain.outputSize.width, chain.outputSize.height));
  final outFrame = RasterFrame.covering(out.w * 1.0, out.h * 1.0, out.w, out.h);
  var n = 0;
  var maxErr = 0.0;
  for (var j = 0; j < out.h; j += 2) {
    for (var i = 0; i < out.w; i += 2) {
      final t = out.texel(i, j);
      // Stay away from the source edge, where lens and perspective clamp.
      if (t.$1 < 3 || t.$1 > kW - 4 || t.$2 < 3 || t.$2 > kH - 4) continue;
      // Same point of the box (oriented) → pixel of the editor picture.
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
    'no lens': LensCorrectionParams(),
    'barrel': LensCorrectionParams(distortionEnabled: true, distortionK1: -0.08),
  };
  final perspectives = {
    'vertical +30': PerspectiveParams.fromKeystone(vertical: 30),
    'horizontal −20 vertical +15': PerspectiveParams.fromKeystone(horizontal: -20, vertical: 15),
  };
  const crops = [
    CropParams(x: 0.1, y: 0.05, width: 0.8, height: 0.85),
    CropParams(orientation: 1, flipH: true, x: 0.1013, y: 0.0571, width: 0.7744, height: 0.8129),
    CropParams(orientation: 2, flipV: true, x: 0.2, y: 0.1, width: 0.6, height: 0.7),
    CropParams(orientation: 3, straighten: 5, x: 0.15, y: 0.1, width: 0.7, height: 0.75),
  ];

  test('with perspective, the crop box shows what the crop outputs (16 configurations)', () async {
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
            bad.add('$tag: ${c.n} samples, largest deviation ${c.maxErr.toStringAsFixed(2)} (limit $limit)');
          }
        }
      }
    }
    // ignore: avoid_print
    print('largest deviation of the source coordinates: ${seen.join('; ')}');
    expect(bad, isEmpty, reason: bad.join('\n'));
  });

  test('counterexample: the check fails when the editor drops the perspective', () async {
    for (final persp in perspectives.values) {
      for (final crop in crops.where((c) => c.straighten == 0)) {
        final doc = _doc(perspective: persp, crop: crop);
        final out = await _render(doc);
        final old = await _render(
          _doc(perspective: PerspectiveParams.identity, crop: CropParams.identity),
          purpose: DocPurpose.cropEditor,
        );
        final c = _compare(out, old, crop);
        expect(c.maxErr, greaterThan(10), reason: 'o=${crop.orientation}: largest deviation ${c.maxErr}');
      }
    }
  });
}
