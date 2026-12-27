// All three HSL adjustments are multiplied by the weight smoothstep(0.02, 0.20, s) · smoothstep(0,
// 0.12, chroma):
// - By saturation s: the hue of gray is meaningless and that of low-saturation pixels is noise, so
//   pixels with s ≤ 0.02 do not change.
// - By chroma (maximum minus minimum channel): near white and black, s jumps to 1 for a difference
//   of a level or two, which would give full adjustment and tear neighboring pixels apart.
//
// Pixels with s ≥ 0.20 and chroma ≥ 0.12 get the full adjustment.

import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/models/hsl_bands.dart';
import 'package:lightkiln/render/graph/shader_registry.dart';
import 'package:lightkiln/render/graph/v2/doc_executor.dart';
import 'package:lightkiln/render/graph/v2/doc_purposes.dart';

import '../../helpers/image_metrics.dart';
import '../../helpers/m2_helpers.dart';
import '../../helpers/render_helpers.dart';

const _w = 256, _h = 6;

/// Row 0: gray ramp 0..255. Row 1: warm gray with 1% saturation (s ≈ 0.01, where the weight is 0).
/// Row 2: pure red → dark red. Row 3: red with 50% saturation. Row 4: white → very light blue. Row
/// 5: black → very dark blue.
Uint8List _pixels() {
  final px = Uint8List(_w * _h * 4);
  for (var x = 0; x < _w; x++) {
    void put(int y, int r, int g, int b) {
      final i = (y * _w + x) * 4;
      px[i] = r;
      px[i + 1] = g;
      px[i + 2] = b;
      px[i + 3] = 255;
    }

    put(0, x, x, x);
    final v = 40 + x * 180 ~/ 255;
    put(1, v + 1, v, v);
    put(2, 64 + x * 191 ~/ 255, 0, 0);
    put(3, 128 + x ~/ 4, 64 + x ~/ 8, 64 + x ~/ 8);
    put(4, 255 - 48 * x ~/ 255, 255 - 24 * x ~/ 255, 255);
    put(5, 24 * x ~/ 255, 24 * x ~/ 255, 48 * x ~/ 255);
  }
  return px;
}

Future<ui.Image> _image(Uint8List px) {
  final done = Completer<ui.Image>();
  ui.decodeImageFromPixels(px, _w, _h, ui.PixelFormat.rgba8888, done.complete);
  return done.future;
}

void main() {
  late ShaderRegistry shaders;
  late ui.Image source;
  const info = SourceInfo(_w, _h);

  setUpAll(() async {
    shaders = await loadShaderRegistry();
    source = await _image(_pixels());
  });

  tearDownAll(() => source.dispose());

  Future<Rgba8> render(HslBands hsl) async {
    final r = await DocRenderExecutor(shaders).render(
      DocRenderRequest(
        document: EditDocument(source: info, develop: DevelopParams(hsl: hsl)),
        purpose: DocPurpose.viewport,
        source: CanonicalSource(source, info),
        outputLod: 0,
      ),
    );
    final out = await readback(r.image);
    r.dispose();
    return out;
  }

  int rowMaxDelta(Rgba8 a, Rgba8 b, int y) {
    var m = 0;
    for (var x = 0; x < _w; x++) {
      for (var c = 0; c < 3; c++) {
        final i = (y * _w + x) * 4 + c;
        m = (a.px[i] - b.px[i]).abs() > m ? (a.px[i] - b.px[i]).abs() : m;
      }
    }
    return m;
  }

  test('HSL does not affect gray and pixels with saturation ≤ 0.02', () async {
    final neutral = await render(HslBands.neutral);
    const all = <double>[-100, -100, -100, -100, -100, -100, -100, -100];
    const allUp = <double>[100, 100, 100, 100, 100, 100, 100, 100];
    for (final hsl in [
      const HslBands(lums: all),
      const HslBands(lums: allUp),
      const HslBands(hues: allUp, sats: allUp, lums: all),
      HslBands.neutral.setLum(0, -100),
    ]) {
      final out = await render(hsl);
      expect(rowMaxDelta(out, neutral, 0), 0, reason: 'gray ramp: $hsl');
      expect(rowMaxDelta(out, neutral, 1), 0, reason: 'warm gray with 1% saturation: $hsl');
    }
  });

  test('saturated colors are adjusted as usual (red luminance −100 darkens pure red, +100 brightens it; saturation −100 removes color)', () async {
    final neutral = await render(HslBands.neutral);
    final down = await render(HslBands.neutral.setLum(0, -100));
    final up = await render(HslBands.neutral.setLum(0, 100));
    final desat = await render(HslBands.neutral.setSat(0, -100));
    var darker = 0, brighter = 0;
    for (var x = 0; x < _w; x++) {
      final i = (2 * _w + x) * 4;
      if (down.px[i] < neutral.px[i] - 20) darker++;
      final sum = up.px[i] + up.px[i + 1] + up.px[i + 2];
      if (sum > neutral.px[i] + neutral.px[i + 1] + neutral.px[i + 2] + 20) brighter++;
      final j = (3 * _w + x) * 4;
      expect((desat.px[j] - desat.px[j + 1]).abs(), lessThanOrEqualTo(2), reason: 'should be gray after saturation −100 (x = $x)');
    }
    expect(darker, _w, reason: 'the whole pure red row gets clearly darker');
    expect(brighter, _w, reason: 'the whole pure red row gets clearly brighter');
  });

  /// Largest difference in any channel between neighboring pixels of row [y].
  int largestStep(Rgba8 a, int y) {
    var m = 0;
    for (var x = 1; x < _w; x++) {
      for (var c = 0; c < 3; c++) {
        final i = (y * _w + x) * 4 + c;
        final d = (a.px[i] - a.px[i - 4]).abs();
        if (d > m) m = d;
      }
    }
    return m;
  }

  test('near white and black, the adjustment grows gradually with chroma (blue luminance)', () async {
    for (final (y, lum) in [(4, -60.0), (4, -100.0), (5, 60.0), (5, 100.0)]) {
      final out = await render(HslBands.neutral.setLum(5, lum));
      expect(largestStep(out, y), lessThanOrEqualTo(10), reason: '${y == 4 ? 'white → light blue' : 'black → dark blue'}, blue luminance $lum');
    }
  });

  test('light colors with enough chroma are adjusted as usual (light blue, blue luminance −60)', () async {
    final out = await render(HslBands.neutral.setLum(5, -60));
    const i = (4 * _w + _w - 1) * 4;
    for (final (c, want) in [161, 208, 255].indexed) {
      expect(out.px[i + c], closeTo(want, 1), reason: 'channel $c');
    }
  });
}
