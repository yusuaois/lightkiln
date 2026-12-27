// The tile grid, the spatial index of strokes and the visible tiles of the hi-res preview, in pure
// Dart.

import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart' show Matrix4;
import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:lightkiln/render/hi_res/hi_res_tiles.dart';
import 'package:lightkiln/render/tiles/stroke_index.dart';
import 'package:lightkiln/render/tiles/tile_id.dart';

import '../helpers/damage.dart';

Stroke _stroke(int i, List<Vec2> pts, double radius) =>
    Stroke(id: NodeId('s$i'), radius: radius, points: StrokePoints.fromVecs(pts));

void main() {
  group('TileLayer', () {
    test('a layer up to 2048² is one tile, and a larger side splits it into 512 px tiles', () {
      final single = TileLayer.output(const Size2i(2048, 1365), 0);
      expect(single.isSingle, isTrue);
      expect(single.tiles, [const TileId(TileSpace.output, 0, 0, 0)]);
      expect(single.rectOf(single.tiles.single), const TileRect(0, 0, 2048, 1365));

      final multi = TileLayer.output(const Size2i(6024, 4016), 1); // 3012×2008
      expect(multi.bounds, const TileRect(0, 0, 3012, 2008));
      expect(multi.isSingle, isFalse);
      expect(multi.tiles.length, 6 * 4);
      expect(multi.rectOf(const TileId(TileSpace.output, 1, 5, 3)), const TileRect(2560, 1536, 3012, 2008));
    });

    test('the size of the output layer is rounded up, as in warpGeometry', () {
      expect(TileLayer.output(const Size2i(1001, 999), 2).bounds, const TileRect(0, 0, 251, 250));
      expect(TileLayer.output(const Size2i(3, 3), 5).bounds, const TileRect(0, 0, 1, 1));
    });

    test('tiles cover the layer without overlap, and tilesCovering returns the intersecting ones', () {
      const layer = TileLayer(TileSpace.canonical, 0, TileRect(-700, -300, 2600, 1900));
      var area = 0;
      final seen = <TileId>{};
      for (final t in layer.tiles) {
        final r = layer.rectOf(t);
        expect(r.isEmpty, isFalse);
        expect(layer.bounds.contains(r), isTrue);
        expect(seen.add(t), isTrue);
        area += r.area;
        for (final o in seen) {
          if (o != t) expect(layer.rectOf(o).overlaps(r), isFalse);
        }
      }
      expect(area, layer.bounds.area);
      // Negative coordinates: tile (-2, -1) covers [-1024, -512) × [-512, 0), clipped to the layer.
      expect(layer.rectOf(const TileId(TileSpace.canonical, 0, -2, -1)), const TileRect(-700, -300, -512, 0));
      expect(layer.tilesCovering(const TileRect(-10, -10, 10, 10)).toSet(), {
        const TileId(TileSpace.canonical, 0, -1, -1),
        const TileId(TileSpace.canonical, 0, 0, -1),
        const TileId(TileSpace.canonical, 0, -1, 0),
        const TileId(TileSpace.canonical, 0, 0, 0),
      });
      expect(layer.tilesCovering(const TileRect(512, 0, 1024, 512)), [const TileId(TileSpace.canonical, 0, 1, 0)]);
      expect(layer.tilesCovering(const TileRect(5000, 5000, 6000, 6000)), isEmpty);
    });

    test('TileRect.enclosing rounds outward', () {
      expect(TileRect.enclosing(const ui.Rect.fromLTRB(-0.2, 1.0, 3.01, 4.999)), const TileRect(-1, 1, 4, 5));
    });
  });

  group('StrokeIndex', () {
    test('queries match a bounds test of every stroke (random strokes) and keep document order', () {
      final rnd = math.Random(7);
      final strokes = [
        for (var i = 0; i < 400; i++)
          _stroke(i, [
            for (var j = 0, x = rnd.nextDouble() * 6000 - 500, y = rnd.nextDouble() * 4000 - 500;
                j < 2 + rnd.nextInt(20);
                j++, x += rnd.nextDouble() * 200 - 100, y += rnd.nextDouble() * 200 - 100)
              Vec2(x, y),
          ], 5 + rnd.nextDouble() * 150),
      ];
      final index = StrokeIndex(strokes);
      for (var q = 0; q < 200; q++) {
        final l = rnd.nextDouble() * 6500 - 700, t = rnd.nextDouble() * 4500 - 700;
        final rect = ui.Rect.fromLTWH(l, t, 20 + rnd.nextDouble() * 900, 20 + rnd.nextDouble() * 900);
        final expected = [
          for (var i = 0; i < strokes.length; i++)
            if (strokes[i].bounds!.left <= rect.right &&
                strokes[i].bounds!.right >= rect.left &&
                strokes[i].bounds!.top <= rect.bottom &&
                strokes[i].bounds!.bottom >= rect.top)
              i,
        ];
        expect(index.queryIndices(rect), expected);
      }
      expect(index.query(const ui.Rect.fromLTWH(-9000, -9000, 10, 10)), isEmpty);
    });

    test('strokes without points are not indexed', () {
      final index = StrokeIndex([
        Stroke(id: const NodeId('empty'), radius: 10, points: StrokePoints.fromVecs(const [])),
        _stroke(1, const [Vec2(10, 10)], 5),
      ]);
      expect(index.queryIndices(const ui.Rect.fromLTWH(0, 0, 100, 100)), [1]);
    });

    test('strokes with absurd radii or coordinates are not entered cell by cell and are still found', () async {
      final hits = await inTime(const Duration(seconds: 5), () {
        final index = StrokeIndex([
          _stroke(0, const [Vec2(100, 100)], 1e9),
          _stroke(1, const [Vec2(10, 10)], 5),
          _stroke(2, const [Vec2(0, 0), Vec2(1e30, 10)], 5),
          _stroke(3, const [Vec2(1e30, 1e30)], 1e300),
          _stroke(4, const [Vec2(20, 20), Vec2(30000, 20000)], 5),
        ]);
        return [
          index.queryIndices(const ui.Rect.fromLTWH(0, 0, 100, 100)),
          index.queryIndices(const ui.Rect.fromLTWH(5000, 5000, 100, 100)),
          index.queryIndices(const ui.Rect.fromLTRB(-1e300, -1e300, 1e300, 1e300)),
        ];
      });
      expect(hits, [
        [0, 1, 2, 3, 4],
        [0, 3, 4],
        [0, 1, 2, 3, 4],
      ]);
    });

    test('of: builds once per owner and stroke list, and again when the strokes change', () {
      final strokes = [_stroke(1, const [Vec2(10, 10), Vec2(300, 40)], 5)];
      final owner = Object();
      final a = StrokeIndex.of(owner, strokes);
      expect(identical(StrokeIndex.of(owner, strokes), a), isTrue);
      expect(identical(StrokeIndex.of(Object(), strokes), a), isFalse, reason: 'memoized per owner');
      final more = [...strokes, _stroke(2, const [Vec2(2000, 2000)], 8)];
      final b = StrokeIndex.of(owner, more);
      expect(identical(b, a), isFalse);
      expect(b.queryIndices(const ui.Rect.fromLTWH(1900, 1900, 200, 200)), [1]);
      // The bounds are memoized on the points: asking again returns the same value.
      expect(strokes.first.bounds, const ui.Rect.fromLTRB(5, 5, 305, 45));
      expect(strokes.first.points.pointBounds, strokes.first.points.pointBounds);
    });
  });

  group('hi-res: tiles visible in the viewport', () {
    // Output 4096×3072 (8×6 tiles at L0), displayed at 400×300 in a 400×300 viewport.
    const full = ui.Size(4096, 3072), display = ui.Size(400, 300);
    final layer = TileLayer.output(const Size2i(4096, 3072), 0);
    List<TileId> at(Matrix4? m, {ui.Size? viewport = display}) => visibleTiles(
      layer: layer,
      fullOutSize: full,
      displaySize: display,
      viewportSize: viewport,
      viewerMatrix: m,
    );
    Matrix4 zoomAt(double s, ui.Offset topLeft) => Matrix4.identity()
      ..translateByDouble(-topLeft.dx * s, -topLeft.dy * s, 0, 1)
      ..scaleByDouble(s, s, 1, 1);

    test('no zoom: all are visible', () {
      expect(at(null).toSet(), layer.tiles.toSet());
      expect(at(Matrix4.identity()).length, 48);
    });

    test('4× zoom at the top left corner: [0, 1024) × [0, 768) is visible → 2×2 tiles', () {
      expect(at(zoomAt(4, ui.Offset.zero)).toSet(), {
        for (final (x, y) in [(0, 0), (1, 0), (0, 1), (1, 1)]) TileId(TileSpace.output, 0, x, y),
      });
    });

    test('pan: the visible area follows, without an extra tile when it ends exactly on a grid line', () {
      // Display coordinates (100, 150), size 100×75 → output [1024, 2048) × [1536, 2304).
      final t = at(zoomAt(4, const ui.Offset(100, 150))).toSet();
      expect(t, {
        for (final x in [2, 3])
          for (final y in [3, 4]) TileId(TileSpace.output, 0, x, y),
      });
    });

    test('sorted by distance from the center of the visible area, nearest first', () {
      final t = at(zoomAt(2, const ui.Offset(100, 75))); // visible output [1024, 3072) × [768, 2304)
      final c = const ui.Offset(2048, 1536);
      double d(TileId id) => (layer.rectOf(id).toRect().center - c).distance;
      for (var i = 1; i < t.length; i++) {
        expect(d(t[i]), greaterThanOrEqualTo(d(t[i - 1])));
      }
      expect(t.length, 4 * 4); // columns 2..5, rows 1..4
    });

    test('no tile is visible when the picture is panned out of view or the viewport is singular', () {
      expect(at(Matrix4.identity()..translateByDouble(-5000, -5000, 0, 1)), isEmpty);
      expect(at(Matrix4.zero()), isEmpty);
    });

    test('40× zoom with only one edge showing: 10 logical pixels show that row of tiles, less than 1 shows none', () {
      const s = 40.0, mid = 150.0 * s;
      // Top left corner of the picture on screen, in logical pixels, for a 400×300 viewport. In the
      // other direction the view stays in the middle of the picture.
      Matrix4 at0(double x, double y) => zoomAt(s, ui.Offset(-x / s, -y / s));
      final edges = <String, (Matrix4 Function(double show), bool Function(TileId))>{
        'left edge': ((v) => at0(400 - v, -mid), (id) => id.ix == 0),
        'right edge': ((v) => at0(v - 400 * s, -mid), (id) => id.ix == 7),
        'top edge': ((v) => at0(-mid, 300 - v), (id) => id.iy == 0),
        'bottom edge': ((v) => at0(-mid, v - 300 * s), (id) => id.iy == 5),
      };
      for (final MapEntry(key: name, value: (m, onEdge)) in edges.entries) {
        final t = at(m(10));
        expect(t, isNotEmpty, reason: name);
        expect(t.every(onEdge), isTrue, reason: '$name: $t');
        expect(at(m(0.9)), isEmpty, reason: name);
      }
    });

    test('one level coarser: the same visible area needs fewer tiles, and display positions scale by 2^lod', () {
      final l1 = TileLayer.output(const Size2i(4096, 3072), 1); // 2048×1536: a single tile
      expect(l1.isSingle, isTrue);
      expect(
        visibleTiles(layer: l1, fullOutSize: full, displaySize: display, viewerMatrix: zoomAt(4, ui.Offset.zero)),
        [const TileId(TileSpace.output, 1, 0, 0)],
      );
      expect(
        tileDisplayRect(layer: l1, id: l1.tiles.single, fullOutSize: full, displaySize: display),
        const ui.Rect.fromLTWH(0, 0, 400, 300),
      );
      expect(
        tileDisplayRect(
          layer: layer,
          id: const TileId(TileSpace.output, 0, 2, 3),
          fullOutSize: full,
          displaySize: display,
        ),
        const ui.Rect.fromLTRB(100, 150, 150, 200),
      );
    });
  });
}
