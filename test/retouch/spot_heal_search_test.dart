// Automatic source choice of the spot heal brush.
//
// - A long slanted stroke takes a source close by, at a parallel position. Its bounding box is
//   large, so requiring disjoint boxes would allow only distant sources.
// - The source together with the inner half of the ring around it (which the heal uses to solve the
//   membrane M_S of the source) does not cover the target stroke. Otherwise S + M_T − M_S would
//   bring the blemish back inverted, most visibly for a faint spot in an even sky.
// - A source whose inside has much stronger texture than the ring of the target gets a penalty. A
//   place with a similar ring but a twig inside is not chosen.
// - The choice is deterministic: the same input always gives the same offset.
import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/raster_frame.dart';
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:lightkiln/core/registry/registry.dart';
import 'package:lightkiln/retouch/retouch_runtime.dart';
import 'package:lightkiln/render/graph/v2/doc_executor.dart';
import 'package:lightkiln/render/graph/v2/doc_purposes.dart';
import 'package:lightkiln/retouch/spot_heal_search.dart';

import '../helpers/doc_v2_samples.dart';
import '../helpers/render_helpers.dart';

/// RGBA of [w]×[h] with the gray level given by [f].
Uint8List _gray(int w, int h, double Function(int x, int y) f) {
  final px = Uint8List(w * h * 4);
  for (var y = 0; y < h; y++) {
    for (var x = 0; x < w; x++) {
      final v = f(x, y).round().clamp(0, 255);
      final o = (y * w + x) * 4;
      px[o] = v;
      px[o + 1] = v;
      px[o + 2] = v;
      px[o + 3] = 255;
    }
  }
  return px;
}

/// Deterministic fine noise (±a).
double _noise(int x, int y, double a) {
  final h = math.sin(x * 12.9898 + y * 78.233) * 43758.5453;
  return (h - h.floorToDouble() - 0.5) * 2 * a;
}

/// Distance from a point to a polyline.
double _dist(Vec2 p, List<Vec2> line) {
  if (line.length == 1) return (p - line.first).length;
  var best = double.infinity;
  for (var i = 0; i + 1 < line.length; i++) {
    final a = line[i], ab = line[i + 1] - a;
    final l2 = ab.dot(ab);
    final t = l2 == 0 ? 0.0 : ((p - a).dot(ab) / l2).clamp(0.0, 1.0);
    best = math.min(best, (p - (a + ab * t)).length);
  }
  return best;
}

/// Smallest distance between the polyline shifted by [o] and the original, sampled point by point.
double _gap(List<Vec2> line, Vec2 o) {
  var best = double.infinity;
  for (var i = 0; i + 1 < line.length; i++) {
    for (var k = 0; k <= 20; k++) {
      final p = line[i] + (line[i + 1] - line[i]) * (k / 20);
      best = math.min(best, _dist(p + o, line));
    }
  }
  if (line.length == 1) best = o.length;
  return best;
}

void main() {
  const w = 600, h = 600;
  final frame = RasterFrame.covering(w.toDouble(), h.toDouble(), w, h);

  test('a long slanted stroke takes a source close by, and the source with its ring does not cover the target stroke', () {
    // A gentle gradient with even fine noise: the statistics are the same everywhere, so the best
    // source is close by.
    final rgba = _gray(w, h, (x, y) => 120 + 0.05 * y + _noise(x, y, 6));
    final line = const [Vec2(120, 120), Vec2(480, 480)];
    final s = strokeOf('s', line, radius: 12, hardness: 0.6);
    final o = searchSpotHealOffset(rgba: rgba, frame: frame, stroke: s)!;
    // Disjoint bounding boxes would need |dx| or |dy| ≥ about 390 px.
    expect(o.length, lessThan(8 * s.radius), reason: 'offset $o');
    expect(_gap(line, o), greaterThanOrEqualTo(2 * s.radius + 0.5 * healHalo(s) - 2), reason: 'offset $o');
  });

  test('faint spot in an even sky: the source with its ring does not cover the spot', () {
    const spot = Vec2(300, 300);
    final rgba = _gray(w, h, (x, y) {
      final d = (Vec2(x.toDouble(), y.toDouble()) - spot).length;
      return 170 + 0.03 * x + _noise(x, y, 1.5) - (d < 6 ? 8 : 0);
    });
    final s = strokeOf('s', const [spot], radius: 10, hardness: 0.6);
    final o = searchSpotHealOffset(rgba: rgba, frame: frame, stroke: s)!;
    expect(o.length, greaterThanOrEqualTo(2 * s.radius + 0.5 * healHalo(s) - 2), reason: 'offset $o');
  });

  test('faint spot in an even sky: no inverted ghost in the render', () async {
    // Sky: a gentle gradient. Spot: 10 darker than its surroundings, radius 7. One spot heal click
    // on it with radius 12.
    const sw = 320, sh = 240;
    const spot = Vec2(160, 120);
    double sky(int x, int y) => 150 + 0.1 * x + 0.05 * y;
    final rgba = _gray(sw, sh, (x, y) {
      final d = (Vec2(x + 0.5, y + 0.5) - spot).length;
      return sky(x, y) - (d < 7 ? 10 : 0);
    });
    final done = Completer<ui.Image>();
    ui.decodeImageFromPixels(rgba, sw, sh, ui.PixelFormat.rgba8888, done.complete);
    final image = await done.future;
    addTearDown(image.dispose);
    final src = sourceOf(sw, sh);
    final doc = EditDocument(
      source: src,
      retouch: RetouchStack(
        layers: [
          RetouchLayer(
            id: const NodeId('r_main'),
            strokes: [
              RetouchStroke(
                stroke: strokeOf('s_spot', const [spot], radius: 12, hardness: 0.6),
                toolId: 'spotHeal',
                toolVersion: 1,
                data: SpotHealData.pending,
              ),
            ],
          ),
        ],
      ),
    );
    final shaders = await loadShaderRegistry();
    // A stroke without a source is skipped when rendering, so find the source first. In the app
    // SpotHealResolver does this and writes it back to the document.
    final res = await DocRenderExecutor(shaders).resolvePendingSpotHeals(doc, CanonicalSource(image, src));
    expect(res.notFound, isEmpty);
    final r = await DocRenderExecutor(shaders).render(
      DocRenderRequest(
        document: res.document,
        purpose: DocPurpose.viewport,
        source: CanonicalSource(image, src),
        outputLod: 0,
      ),
    );
    final bd = await r.image.toByteData(format: ui.ImageByteFormat.rawRgba);
    r.dispose();
    final px = bd!.buffer.asUint8List();
    var worst = 0.0;
    for (var y = 100; y < 140; y++) {
      for (var x = 140; x < 180; x++) {
        worst = math.max(worst, (px[(y * sw + x) * 4] - sky(x, y)).abs());
      }
    }
    // The spot, which differed by 10, is gone, without a brighter inverted ghost.
    expect(worst, lessThanOrEqualTo(3), reason: 'the healed area differs from the sky by at most $worst');
  });

  test('a place with a similar ring but a twig inside is not chosen', () {
    // Rough texture everywhere except for a smooth horizontal band to the right of the target, like
    // a strip of sky. The place in the band closest to the target has a dark twig shorter than the
    // stroke: there the ring is smooth, like that of the target, but the inside has the twig.
    const at = Vec2(300, 300);
    const r = 12.0;
    final branchX = at.x + 36;
    final rgba = _gray(w, h, (x, y) {
      final smooth = x >= 270 && (y - at.y).abs() <= 30;
      final inBranch = (x - branchX).abs() < 2 && (y - at.y).abs() < r * 0.8;
      return 180 + _noise(x, y, smooth ? 1 : 10) - (inBranch ? 90 : 0);
    });
    final s = strokeOf('s', const [at], radius: r, hardness: 0.6);
    final o = searchSpotHealOffset(rgba: rgba, frame: frame, stroke: s)!;
    // The core of the source stroke (radius r) must not contain the twig.
    final src = at + o;
    final hits = (src.x - branchX).abs() < r + 2 && (src.y - at.y).abs() < r + r * 0.8;
    expect(hits, isFalse, reason: 'source $src covers the twig');
  });

  test('deterministic: the same input always gives the same offset', () {
    final rgba = _gray(w, h, (x, y) => 100 + 40 * math.sin(x / 9) * math.cos(y / 13) + _noise(x, y, 4));
    final s = strokeOf('s', const [Vec2(200, 250), Vec2(260, 330), Vec2(330, 360)], radius: 14, hardness: 0.6);
    final a = searchSpotHealOffset(rgba: rgba, frame: frame, stroke: s);
    final b = searchSpotHealOffset(rgba: Uint8List.fromList(rgba), frame: frame, stroke: s);
    expect(a, isNotNull);
    expect(a, b);
  });
}
