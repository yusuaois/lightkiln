// Outline of the selected stroke (StrokeOutlinePainter): along the outer edge of the stroke, white
// inside and black outside, with a fixed width on screen and nothing inside the stroke. Its shape
// is compared everywhere with the rendered stroke (hardness 1, where the coverage is above one
// half).
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/geometry_chain.dart';
import 'package:lightkiln/core/geometry/raster_frame.dart';
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:lightkiln/render/raster/stroke_rasterizer.dart';
import 'package:lightkiln/widgets/develop/sections/local/stroke_outline.dart';

import 'helpers/render_helpers.dart';

const _w = 480, _h = 320;
const _source = SourceInfo(_w, _h);

/// An RGBA image.
class _Pixels {
  final Uint8List px;
  final int w, h;
  _Pixels(this.px, this.w, this.h);

  int alpha(int x, int y) => px[(y * w + x) * 4 + 3];
  int red(int x, int y) => px[(y * w + x) * 4];

  static Future<_Pixels> of(ui.Image img) async {
    final bd = await img.toByteData(format: ui.ImageByteFormat.rawStraightRgba);
    final p = _Pixels(bd!.buffer.asUint8List(), img.width, img.height);
    img.dispose();
    return p;
  }
}

/// Draws the outline on a canvas whose display size is 1/[zoom] of the output and scales it up by
/// [zoom], so that one pixel is one logical pixel on screen. [margin] is added on all four sides.
Future<_Pixels> _outline(Stroke s, GeometryChain chain, {double zoom = 1, int margin = 0}) {
  final out = chain.outputSize, rec = ui.PictureRecorder();
  final canvas = ui.Canvas(rec)
    ..translate(margin.toDouble(), margin.toDouble())
    ..scale(zoom);
  StrokeOutlinePainter(
    stroke: s,
    chain: chain,
    markScale: 1 / zoom,
  ).paint(canvas, ui.Size(out.width / zoom, out.height / zoom));
  final pic = rec.endRecording();
  final img = pic.toImage(out.width + 2 * margin, out.height + 2 * margin);
  pic.dispose();
  return img.then(_Pixels.of);
}

Stroke _stroke(
  List<Vec2> points, {
  double radius = 20,
  PressureMapping pressure = PressureMapping.none,
  double Function(double t)? force,
}) => Stroke(
  id: const NodeId('s'),
  radius: radius,
  hardness: 1,
  pressure: pressure,
  points: StrokePoints.fromVecs(
    points,
    pressure01: force == null ? null : [for (var i = 0; i < points.length; i++) force(i / (points.length - 1))],
  ),
);

/// A stroke that crosses itself (a horizontal figure eight).
List<Vec2> _loop({double cx = 240, double cy = 160, double rx = 130, double ry = 80, int n = 160}) => [
  for (var i = 0; i < n; i++)
    Vec2(cx + rx * math.sin(i * 2.2 * math.pi / n), cy + ry * math.sin(i * 4.4 * math.pi / n)),
];

/// A polyline with sharp corners and few points.
const _zigzag = [Vec2(60, 60), Vec2(400, 90), Vec2(90, 150), Vec2(420, 260), Vec2(60, 270)];

const _pen = PressureMapping(size: true, minSize: 0.1);
double _ends(double t) => math.sin(math.pi * t);

const _tilted = PerspectiveGeometry([Vec2(0.18, 0.1), Vec2(0.9, 0), Vec2(1, 1), Vec2(0, 0.85)]);
const _barrel = LensGeometry(k1: -0.12, k2: 0.02);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('horizontal line: from the outer edge outward first 1.2 of white and then 1.3 of black, nothing inside the stroke or farther out; the width stays the same when zoomed in', () async {
    final s = _stroke(const [Vec2(100, 160), Vec2(380, 160)]);
    final chain = GeometryChain.of(_source, GeometryParams.identity);
    for (final zoom in [0.5, 1.0, 4.0]) {
      final p = await _outline(s, chain, zoom: zoom);
      // The top edge is at y = 140, the bottom edge at y = 180.
      for (final (edge, out) in [(140, -1), (180, 1)]) {
        double sum(bool Function(int x, int y) where, int Function(int x, int y) of) {
          var t = 0.0;
          for (var d = -8; d < 8; d++) {
            final y = out > 0 ? edge + d : edge - 1 - d;
            if (where(240, y)) t += of(240, y) / 255;
          }
          return t;
        }

        final white = sum((x, y) => p.red(x, y) > 128, p.alpha);
        final all = sum((_, _) => true, (x, y) => p.red(x, y) > 128 ? p.alpha(x, y) : (p.alpha(x, y) / 0.54).round());
        expect(white, closeTo(1.2, 0.45), reason: 'zoom $zoom');
        expect(all, closeTo(2.5, 0.45), reason: 'zoom $zoom');
        for (var d = 1; d < 20; d++) {
          expect(p.alpha(240, out > 0 ? edge - 1 - d : edge + d), 0, reason: 'inside the stroke, zoom $zoom');
        }
        expect(p.alpha(240, edge + out * 5), 0);
      }
    }
  });

  test('drawn only on the photo: the part that sticks out is not drawn', () async {
    final chain = GeometryChain.of(_source, GeometryParams.identity);
    final p = await _outline(_stroke(const [Vec2(-40, 100), Vec2(240, 335)], radius: 40), chain, margin: 60);
    var inside = 0;
    for (var y = 0; y < p.h; y++) {
      for (var x = 0; x < p.w; x++) {
        if (x >= 60 && y >= 60 && x < 60 + _w && y < 60 + _h) {
          if (p.alpha(x, y) > 0) inside++;
        } else {
          expect(p.alpha(x, y), 0, reason: '($x, $y)');
        }
      }
    }
    expect(inside, greaterThan(500));
  });

  test('stroke entirely outside the photo, or without points: nothing is drawn', () async {
    final chain = GeometryChain.of(_source, GeometryParams.identity);
    for (final s in [
      _stroke(const [Vec2(-300, -300), Vec2(-200, -300)]),
      _stroke(const []),
    ]) {
      expect((await _outline(s, chain)).px.every((v) => v == 0), isTrue);
    }
  });

  test('not repainted while stroke, geometry and zoom are the same', () {
    final s = _stroke(const [Vec2(100, 160), Vec2(380, 160)]);
    final chain = GeometryChain.of(_source, GeometryParams.identity);
    final old = StrokeOutlinePainter(stroke: s, chain: chain);
    final turned = GeometryChain.of(_source, const GeometryParams(orient: OrientGeometry(quarterTurns: 1)));
    expect(StrokeOutlinePainter(stroke: s, chain: chain).shouldRepaint(old), isFalse);
    expect(StrokeOutlinePainter(stroke: s.copyWith(radius: 30), chain: chain).shouldRepaint(old), isTrue);
    expect(StrokeOutlinePainter(stroke: s, chain: turned).shouldRepaint(old), isTrue);
    expect(StrokeOutlinePainter(stroke: s, chain: chain, markScale: 0.5).shouldRepaint(old), isTrue);
  });

  group('within 1.5 pixels of the rendered edge everywhere', () {
    late StrokeRasterizer raster;
    setUpAll(() async => raster = StrokeRasterizer(await loadShaderRegistry()));

    /// The rendered stroke mapped to the output by the geometry: whether (x, y) is covered, or null
    /// outside the photo.
    final canonical = <Stroke, _Pixels>{};
    Future<bool? Function(double x, double y)> rendered(Stroke s, GeometryChain chain) async {
      const k = 4;
      final c = canonical[s] ??= await _Pixels.of(
        await raster.rasterize(RasterFrame(ui.Rect.fromLTWH(0, 0, _w.toDouble(), _h.toDouble()), _w * k, _h * k), [s]),
      );
      return (x, y) {
        final at = chain.toCanonical(Vec2(x, y));
        if (at == null || at.x < 0 || at.y < 0 || at.x >= _w || at.y >= _h) return null;
        return c.alpha((at.x * k).floor(), (at.y * k).floor()) > 127;
      };
    }

    final warps = <String, GeometryParams>{
      'no geometry': GeometryParams.identity,
      'perspective': const GeometryParams(perspective: _tilted),
      'lens correction': const GeometryParams(lens: _barrel),
      'keystone, lens correction, straighten, 90° turn, flip, crop': const GeometryParams(
        lens: _barrel,
        perspective: _tilted,
        orient: OrientGeometry(quarterTurns: 1, straighten: 5, flipH: true),
        crop: CropBox(x: 0.1, y: 0.05, width: 0.8, height: 0.9),
      ),
      // A strip at the top is beyond the horizon.
      'keystone with a part that has no image': const GeometryParams(
        perspective: PerspectiveGeometry([Vec2(0.4, 0.3), Vec2(0.6, 0.3), Vec2(1, 1), Vec2(0, 1)]),
      ),
    };
    final strokes = <String, Stroke>{
      'crossing itself': _stroke(_loop()),
      'very thick': _stroke(_loop(ry: 60), radius: 70),
      'polyline with few points': _stroke(_zigzag, radius: 14),
      'pressure controls the size': _stroke(_loop(), radius: 26, pressure: _pen, force: _ends),
      'straight, with pressure controlling the size': _stroke(
        [for (var i = 0; i <= 40; i++) Vec2(80 + 8.0 * i, 170)],
        radius: 28,
        pressure: _pen,
        force: _ends,
      ),
      'suddenly thicker, then suddenly thinner': _stroke(
        [for (var i = 0; i <= 50; i++) Vec2(90 + 6.0 * i, 200 - 2.0 * i)],
        radius: 36,
        pressure: _pen,
        force: (t) => t > 0.3 && t < 0.7 ? 1 : 0,
      ),
      'one click': _stroke(const [Vec2(250, 170)], radius: 45),
      'vertically across': _stroke([for (var i = 0; i <= 60; i++) Vec2(235 + 8 * math.sin(i / 5), 8 + 5.0 * i)], radius: 12),
    };
    for (final MapEntry(key: warp, value: g) in warps.entries) {
      for (final MapEntry(key: name, value: s) in strokes.entries) {
        test('$warp, $name', () async {
          final chain = GeometryChain.of(_source, g);
          final p = await _outline(s, chain), covered = await rendered(s, chain);
          final w = p.w, h = p.h;
          final ring = [for (var i = 0; i < w * h; i++) p.px[i * 4 + 3] > 64];
          final center = [for (var i = 0; i < w * h; i++) covered(i % w + 0.5, i ~/ w + 0.5)];
          // Take 9 positions in a pixel: some covered, some not, some outside the photo.
          final parts = <int, Set<bool?>>{};
          Set<bool?> inside(int i) => parts[i] ??= {
            for (var j = 0; j < 9; j++) covered(i % w + (j % 3 + 0.5) / 3, i ~/ w + (j ~/ 3 + 0.5) / 3),
          };
          // Whether [test] holds for a pixel within [r] of (x, y).
          bool near(int x, int y, double r, bool Function(int i) test) {
            for (var dy = -r.ceil(); dy <= r.ceil(); dy++) {
              for (var dx = -r.ceil(); dx <= r.ceil(); dx++) {
                final u = x + dx, v = y + dy;
                if (dx * dx + dy * dy > r * r || u < 0 || v < 0 || u >= w || v >= h) continue;
                if (test(v * w + u)) return true;
              }
            }
            return false;
          }

          var edges = 0;
          for (var y = 4; y < h - 4; y++) {
            for (var x = 4; x < w - 4; x++) {
              final i = y * w + x;
              final edge = (center[i] != center[i - 1] || center[i] != center[i - w]) && inside(i).length > 1;
              if (!ring[i] && !edge || near(x, y, 5, (i) => center[i] == null)) continue;
              if (ring[i]) {
                expect(near(x, y, 1.5, (i) => inside(i).contains(false)), isTrue, reason: '($x, $y) has a line inside the stroke');
                expect(near(x, y, 2.5 + 1.5, (i) => inside(i).contains(true)), isTrue, reason: '($x, $y) has a line too far from the stroke');
              }
              if (edge) {
                edges++;
                expect(near(x, y, 1.5, (i) => ring[i]), isTrue, reason: '($x, $y) is an edge of the stroke without a line');
              }
            }
          }
          expect(edges, greaterThan(100));
        });
      }
    }
  });
}
