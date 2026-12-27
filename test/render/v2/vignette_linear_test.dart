// Lens vignetting correction works in linear light.
//
// The Lensfun model Cd = Cs·(1 + k1 r² + k2 r⁴ + k3 r⁶) describes linear light. Dividing sRGB
// encoded values instead would apply the gain to a power of about 2.2. Renders a flat gray image
// and compares every pixel with the expected value from linear light in Dart.

import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/geometry_chain.dart';
import 'package:lightkiln/core/models/lens_correction_params.dart';
import 'package:lightkiln/render/graph/shader_registry.dart';
import 'package:lightkiln/render/graph/v2/doc_executor.dart';
import 'package:lightkiln/render/graph/v2/doc_purposes.dart';

import '../../helpers/m2_helpers.dart';
import '../../helpers/render_helpers.dart';
import '../../helpers/vignette_reference.dart';

const _w = 300, _h = 200;

Future<ui.Image> _flat(int v) {
  final px = Uint8List(_w * _h * 4);
  for (var i = 0; i < _w * _h; i++) {
    px[i * 4] = v;
    px[i * 4 + 1] = v;
    px[i * 4 + 2] = v;
    px[i * 4 + 3] = 255;
  }
  final done = Completer<ui.Image>();
  ui.decodeImageFromPixels(px, _w, _h, ui.PixelFormat.rgba8888, done.complete);
  return done.future;
}

void main() {
  late ShaderRegistry shaders;
  setUpAll(() async => shaders = await loadShaderRegistry());

  const info = SourceInfo(_w, _h);

  for (final (k1, k2, src) in [(-0.4, 0.0, 128), (-0.25, -0.1, 60), (0.3, 0.0, 200)]) {
    test('vignetting correction divides by the polynomial in linear light (k1 $k1, k2 $k2, source $src)', () async {
      final image = await _flat(src);
      final lens = LensCorrectionParams(
        enabled: true,
        vignettingEnabled: true,
        vignettingK1: k1,
        vignettingK2: k2,
      );
      final doc = EditDocument(source: info, geometry: DocumentGeometry(lens: lens));
      final r = await DocRenderExecutor(shaders).render(
        DocRenderRequest(
          document: doc,
          purpose: DocPurpose.viewport,
          source: CanonicalSource(image, info),
          outputLod: 0,
        ),
      );
      final out = await readback(r.image);
      r.dispose();
      image.dispose();
      expect((out.w, out.h), (_w, _h));

      final g = doc.geometry.chainFor(info).warpGeometry(outputLod: 0);
      final lin = srgbDecode(src / 255);
      var worst = 0.0, minP = 9.0, maxP = 0.0;
      for (var y = 0; y < _h; y++) {
        for (var x = 0; x < _w; x++) {
          final p = vignettePolyAt(g, lens, x, y);
          minP = p < minP ? p : minP;
          maxP = p > maxP ? p : maxP;
          final want = srgbEncode((lin / p).clamp(0.0, 1.0)) * 255;
          final d = (out.at(x, y, 1) - want).abs();
          if (d > worst) worst = d;
        }
      }
      // The polynomial varies enough between center and corners to tell correction of encoded
      // values apart.
      expect(maxP - minP, greaterThan(0.2));
      expect(worst, lessThanOrEqualTo(1.5), reason: 'largest difference from linear light $worst levels');
    });
  }

  test('distortion with scale: vignetting uses the radius without the scale, so it follows the content when enlarged', () async {
    const src = 128, k1 = -0.4, scale = 1.2;
    final image = await _flat(src);
    const lens = LensCorrectionParams(
      distortionEnabled: true,
      distortionK1: -0.08,
      distortionScale: scale,
      opticalCenterX: 0.45,
      vignettingEnabled: true,
      vignettingK1: k1,
    );
    const doc = EditDocument(source: info, geometry: DocumentGeometry(lens: lens));
    final r = await DocRenderExecutor(shaders).render(
      DocRenderRequest(document: doc, purpose: DocPurpose.viewport, source: CanonicalSource(image, info), outputLod: 0),
    );
    final out = await readback(r.image);
    r.dispose();
    image.dispose();
    final lin = srgbDecode(src / 255);
    var worst = 0.0;
    for (var y = 0; y < _h; y++) {
      for (var x = 0; x < _w; x++) {
        final dx = x + 0.5 - 0.45 * _w, dy = y + 0.5 - 0.5 * _h;
        final rr = math.sqrt(dx * dx + dy * dy) / (0.5 * math.sqrt(_w * _w + _h * _h)) / scale;
        final want = srgbEncode((lin / (1 + k1 * rr * rr)).clamp(0.0, 1.0)) * 255;
        worst = math.max(worst, (out.at(x, y, 1) - want).abs());
      }
    }
    expect(worst, lessThanOrEqualTo(1.5), reason: 'largest difference $worst levels');
  });
}
