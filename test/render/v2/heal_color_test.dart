// Color model of healing: out = M_T + D′ with D = S − M_S, the deviation of the source from the
// membrane of its own surrounding ring, and D′ = luma(D) + clamp(chroma(D), k). That is source
// texture with matched border colors, with the chroma deviation of the source limited to k = 0.03
// so that crossing an object of another color does not bring in large areas of that color.
// - Colored texture is transferred: with a fine red / green texture within k as the source and flat
//   gray-green as the target, the healed stroke has red / green of the same amplitude inside.
// - The chroma shift is limited: with a large bright red area in the source, the chroma inside
//   shifts from the target color by at most k, while the luma difference is transferred.
// - The edge of the stroke is seamless: the surrounding ring is unchanged and pixels near the edge
//   are close to the target.
import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:lightkiln/core/registry/registry.dart';
import 'package:lightkiln/render/graph/shader_registry.dart';
import 'package:lightkiln/render/graph/v2/doc_executor.dart';
import 'package:lightkiln/render/graph/v2/doc_purposes.dart';
import 'package:lightkiln/retouch/heal_tool.dart';

import '../../helpers/doc_v2_samples.dart';
import '../../helpers/render_helpers.dart';

const int kW = 384, kH = 256;
const _target = [110, 130, 100];

/// Flat gray-green (target) in the left half; in the right half [source] gives the color of each
/// pixel.
Future<ui.Image> _image(List<int> Function(int x, int y) source) {
  final px = Uint8List(kW * kH * 4);
  for (var y = 0; y < kH; y++) {
    for (var x = 0; x < kW; x++) {
      final c = x < kW ~/ 2 ? _target : source(x, y);
      final o = (y * kW + x) * 4;
      for (var k = 0; k < 3; k++) {
        px[o + k] = c[k].clamp(0, 255);
      }
      px[o + 3] = 255;
    }
  }
  final done = Completer<ui.Image>();
  ui.decodeImageFromPixels(px, kW, kH, ui.PixelFormat.rgba8888, done.complete);
  return done.future;
}

double _lum(num r, num g, num b) => 0.2126 * r + 0.7152 * g + 0.0722 * b;

void main() {
  late ShaderRegistry shaders;
  setUpAll(() async {
    shaders = await loadShaderRegistry();
  });

  /// Paints a horizontal heal stroke in the middle of the left half, with the source in the right
  /// half (offset +192).
  Future<Uint8List> heal(ui.Image image) async {
    final src = sourceOf(kW, kH);
    final doc = EditDocument(
      source: src,
      retouch: RetouchStack(
        layers: [
          RetouchLayer(
            id: const NodeId('r_main'),
            strokes: [
              RetouchStroke(
                stroke: strokeOf('s_h', const [Vec2(40, 128), Vec2(150, 128)], radius: 30, hardness: 0.7),
                toolId: 'heal',
                toolVersion: 1,
                data: const OffsetToolData(Vec2(192, 0)),
              ),
            ],
          ),
        ],
      ),
    );
    final r = await DocRenderExecutor(shaders).render(
      DocRenderRequest(document: doc, purpose: DocPurpose.viewport, source: CanonicalSource(image, src), outputLod: 0),
    );
    final bd = await r.image.toByteData(format: ui.ImageByteFormat.rawRgba);
    r.dispose();
    return bd!.buffer.asUint8List();
  }

  /// Core of the stroke: ±12 px around the center line, without 20 px at both ends.
  Iterable<int> core() sync* {
    for (var y = 116; y <= 140; y++) {
      for (var x = 60; x <= 130; x++) {
        yield (y * kW + x) * 4;
      }
    }
  }

  test('colored texture is transferred, not only its luma', () async {
    // Vertical stripes alternating red / green, with equal luma and chroma of ±5 (within k = 0.03 ≈
    // 7.6 / 255).
    final image = await _image((x, y) => x.isEven ? [125, 117, 112] : [115, 122, 113]);
    addTearDown(image.dispose);
    final px = await heal(image);
    var sum = 0.0, n = 0;
    for (final i in core()) {
      final rg = px[i] - px[i + 1];
      final rgNext = px[i + 4] - px[i + 5];
      sum += (rg - rgNext).abs();
      n++;
    }
    // R − G of adjacent source columns differs by |8 − (−7)| = 15.
    expect(sum / n, greaterThan(10), reason: 'mean difference of R − G between adjacent columns ${sum / n}');
  });

  test('the chroma shift is at most k, the luma difference is transferred', () async {
    // Gray-green in the right half with a large bright red area in the middle, inside the source
    // window.
    final image = await _image(
      (x, y) => (x - 192 - 95).abs() < 30 && (y - 128).abs() < 18 ? [220, 40, 40] : _target,
    );
    addTearDown(image.dispose);
    final px = await heal(image);
    final tl = _lum(_target[0], _target[1], _target[2]);
    final tc = [for (final v in _target) v - tl];
    var worstChroma = 0.0, lumShift = 0.0;
    for (var y = 120; y <= 136; y++) {
      for (var x = 85; x <= 105; x++) {
        final i = (y * kW + x) * 4;
        final l = _lum(px[i], px[i + 1], px[i + 2]);
        final dc = math.sqrt([
          for (var k = 0; k < 3; k++) math.pow(px[i + k] - l - tc[k], 2),
        ].reduce((a, b) => a + b));
        worstChroma = math.max(worstChroma, dc);
        lumShift = math.max(lumShift, (l - tl).abs());
      }
    }
    expect(worstChroma, lessThanOrEqualTo(kHealChromaLimit * 255 + 3), reason: 'chroma shift $worstChroma');
    // The red area is about 48 darker than gray-green. This luma difference is texture of the
    // source and must be transferred.
    expect(lumShift, greaterThan(25), reason: 'luma difference $lumShift');
  });

  test('the edge of the stroke is seamless: the surrounding ring is unchanged, pixels near the edge are close to the target', () async {
    final image = await _image((x, y) => [(150 + 40 * math.sin(x / 7)).round(), 90, (60 + 30 * math.cos(y / 5)).round()]);
    addTearDown(image.dispose);
    final px = await heal(image);
    var outside = 0, nearEdge = 0.0, n = 0;
    for (var x = 60; x <= 130; x++) {
      for (final y in [128 - 34, 128 + 34]) {
        final i = (y * kW + x) * 4;
        for (var k = 0; k < 3; k++) {
          outside = math.max(outside, (px[i + k] - _target[k]).abs());
        }
      }
      for (final y in [128 - 27, 128 + 27]) {
        final i = (y * kW + x) * 4;
        for (var k = 0; k < 3; k++) {
          nearEdge += (px[i + k] - _target[k]).abs();
          n++;
        }
      }
    }
    expect(outside, lessThanOrEqualTo(1), reason: 'outside the stroke');
    expect(nearEdge / n, lessThan(6), reason: 'mean difference from the target near the edge');
  });
}
