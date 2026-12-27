// Hit testing of strokes (`strokesAt`, `strokesAtOutput`, `cycleStrokeHit`): compares the distance
// to the polyline with the radius there. Strokes that cover the point come first, the latest first;
// strokes that are only near come after them, the nearest first. Tapping the same place again moves
// on to the next stroke.
import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/geometry_chain.dart';
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:lightkiln/render/tiles/stroke_hit.dart';

Stroke _stroke(
  String id,
  List<Vec2> pts, {
  double radius = 10,
  StrokeMode mode = StrokeMode.paint,
  PressureMapping pressure = PressureMapping.none,
  List<double>? pressure01,
}) => Stroke(
  id: NodeId(id),
  mode: mode,
  radius: radius,
  pressure: pressure,
  points: StrokePoints.fromVecs(pts, pressure01: pressure01),
);

BrushComponent _brush(String id, List<Stroke> strokes, {bool enabled = true}) =>
    BrushComponent(id: NodeId(id), strokes: strokes, enabled: enabled);

LocalAdjustment _local(List<MaskComponent> components) => LocalAdjustment(
  id: const NodeId('l_a'),
  components: components,
  effect: ParamsEffect(LocalParamValues(const {})),
);

List<String> _ids(List<StrokeHit> hits) => [for (final h in hits) h.stroke.id.value];

void main() {
  group('distance to the edge of a stroke', () {
    test('a straight segment: negative inside, 0 on the edge, the distance to the edge outside, and measured from the end point beyond the ends', () {
      final s = _stroke('s', const [Vec2(100, 100), Vec2(200, 100)]);
      expect(strokeGap(s, const Vec2(150, 100)), -10);
      expect(strokeGap(s, const Vec2(150, 110)), closeTo(0, 1e-9));
      expect(strokeGap(s, const Vec2(150, 125)), closeTo(15, 1e-9));
      expect(strokeGap(s, const Vec2(230, 100)), closeTo(20, 1e-9));
      expect(strokeGap(s, const Vec2(60, 130)), closeTo(40, 1e-9));
    });

    test('a stroke with one point is a circle, coincident points do not fail, and without points there is no distance', () {
      expect(strokeGap(_stroke('s', const [Vec2(50, 50)]), const Vec2(53, 54)), closeTo(-5, 1e-9));
      expect(strokeGap(_stroke('s', const [Vec2(50, 50), Vec2(50, 50)]), const Vec2(80, 50)), closeTo(20, 1e-9));
      expect(strokeGap(_stroke('s', const []), const Vec2(0, 0)), isNull);
    });

    test('pressure drives the size: the radius is evaluated per point and is linear in between', () {
      const map = PressureMapping(size: true, minSize: 0.2);
      final s = _stroke(
        's',
        const [Vec2(100, 100), Vec2(200, 100)],
        radius: 20,
        pressure: map,
        pressure01: const [0, 1],
      );
      // Radius 4 at pressure 0, 20 at pressure 1, 12 in the middle.
      expect(strokeGap(s, const Vec2(100, 110)), closeTo(6, 1e-9));
      expect(strokeGap(s, const Vec2(200, 110)), closeTo(-10, 1e-9));
      expect(strokeGap(s, const Vec2(150, 110)), closeTo(-2, 1e-9));
    });
  });

  group('which strokes are hit', () {
    test('a stroke half a pixel thin is hit within the tolerance and missed outside', () {
      final l = _local([
        _brush('c', [_stroke('thin', const [Vec2(100, 100), Vec2(300, 100)], radius: 0.5)]),
      ]);
      expect(_ids(strokesAt(l, const Vec2(200, 104), tolerance: 4)), ['thin']);
      expect(strokesAt(l, const Vec2(200, 104), tolerance: 4).single.covers, isFalse);
      expect(strokesAt(l, const Vec2(200, 105), tolerance: 4), isEmpty);
      expect(strokesAt(l, const Vec2(200, 100.3), tolerance: 4).single.covers, isTrue);
    });

    test('the low-pressure end is missed when the distance exceeds the radius there plus the tolerance, the thick end is hit at the same distance', () {
      const map = PressureMapping(size: true, minSize: 0.2);
      final l = _local([
        _brush('c', [
          _stroke('p', const [Vec2(100, 100), Vec2(300, 100)], radius: 20, pressure: map, pressure01: const [0, 1]),
        ]),
      ]);
      expect(strokesAt(l, const Vec2(100, 109), tolerance: 4), isEmpty);
      expect(_ids(strokesAt(l, const Vec2(100, 107), tolerance: 4)), ['p']);
      expect(_ids(strokesAt(l, const Vec2(300, 109), tolerance: 4)), ['p']);
    });

    test('erase strokes and strokes with one point are hit too', () {
      final l = _local([
        _brush('c', [
          _stroke('paint', const [Vec2(100, 100), Vec2(200, 100)]),
          _stroke('erase', const [Vec2(100, 200), Vec2(200, 200)], mode: StrokeMode.erase),
          _stroke('dot', const [Vec2(400, 300)]),
        ]),
      ]);
      expect(_ids(strokesAt(l, const Vec2(150, 203), tolerance: 4)), ['erase']);
      expect(_ids(strokesAt(l, const Vec2(404, 303), tolerance: 4)), ['dot']);
    });

    test('overlapping strokes: the latest first, later components first; disabled components and other component kinds do not count', () {
      final at = [const Vec2(100, 100), const Vec2(200, 100)];
      final l = _local([
        _brush('c_1', [_stroke('a', at), _stroke('b', at)]),
        const LinearGradientComponent(id: NodeId('c_g'), start: Vec2(0, 0), end: Vec2(300, 300)),
        _brush('c_off', [_stroke('off', at)], enabled: false),
        _brush('c_2', [_stroke('c', at), _stroke('d', at)]),
      ]);
      final hits = strokesAt(l, const Vec2(150, 100), tolerance: 4);
      expect(_ids(hits), ['d', 'c', 'b', 'a']);
      expect(hits.map((h) => h.component.value), ['c_2', 'c_2', 'c_1', 'c_1']);
    });

    test('strokes that cover the point come before strokes that are only near; near ones are sorted by distance, then the latest first', () {
      final l = _local([
        _brush('c', [
          _stroke('under', const [Vec2(100, 100), Vec2(300, 100)], radius: 10),
          _stroke('far', const [Vec2(100, 123), Vec2(300, 123)], radius: 10),
          _stroke('near', const [Vec2(100, 121), Vec2(300, 121)], radius: 10),
          _stroke('alsoFar', const [Vec2(100, 123), Vec2(300, 123)], radius: 10),
        ]),
      ]);
      // The point lies inside `under`, 1 from the edge of `near` and 3 from the edges of `far` and
      // `alsoFar`.
      final hits = strokesAt(l, const Vec2(200, 110), tolerance: 4);
      expect(_ids(hits), ['under', 'near', 'alsoFar', 'far']);
      expect(hits.map((h) => h.covers), [true, false, false, false]);
    });

    test('strokes that all cover the point are not compared by depth: the latest first', () {
      final l = _local([
        _brush('c', [
          _stroke('deep', const [Vec2(100, 100), Vec2(300, 100)], radius: 40),
          _stroke('shallow', const [Vec2(100, 108), Vec2(300, 108)], radius: 10),
        ]),
      ]);
      expect(_ids(strokesAt(l, const Vec2(200, 100), tolerance: 4)), ['shallow', 'deep']);
    });

    test('1000 strokes: computes distances only for those whose bounds touch the point', () {
      final rnd = math.Random(3);
      final strokes = [
        for (var i = 0; i < 1000; i++)
          () {
            final x = rnd.nextDouble() * 5800, y = rnd.nextDouble() * 3800;
            return _stroke('s$i', [Vec2(x, y), Vec2(x + 60, y + 40)], radius: 12);
          }(),
      ];
      final l = _local([_brush('c', strokes)]);
      const at = Vec2(3000, 2000);
      final touching = strokes.where((s) => s.bounds!.inflate(4).contains(const Offset(3000, 2000))).length;
      final before = debugStrokeGapsComputed;
      final hits = strokesAt(l, at, tolerance: 4);
      final computed = debugStrokeGapsComputed - before;
      expect(computed, lessThanOrEqualTo(touching));
      expect(computed, lessThan(30));
      // Same result as testing every stroke.
      final brute = [
        for (final s in strokes)
          if (strokeGap(s, at)! <= 4) s.id.value,
      ];
      expect(_ids(hits).toSet(), brute.toSet());
    });
  });

  group('tapping the same place again', () {
    final at = [const Vec2(100, 100), const Vec2(200, 100)];
    final hits = strokesAt(_local([_brush('c', [_stroke('a', at), _stroke('b', at)])]), const Vec2(150, 100), tolerance: 4);

    test('three taps alternate between two strokes; starts with the first at another place, when the selection is not in the list or when nothing is selected', () {
      expect(_ids(hits), ['b', 'a']);
      final first = cycleStrokeHit(hits, selected: null, sameSpot: true)!;
      expect(first.stroke.id.value, 'b');
      final second = cycleStrokeHit(hits, selected: first.stroke.id, sameSpot: true)!;
      expect(second.stroke.id.value, 'a');
      final third = cycleStrokeHit(hits, selected: second.stroke.id, sameSpot: true)!;
      expect(third.stroke.id.value, 'b');
      expect(cycleStrokeHit(hits, selected: first.stroke.id, sameSpot: false)!.stroke.id.value, 'b');
      expect(cycleStrokeHit(hits, selected: const NodeId('s_other'), sameSpot: true)!.stroke.id.value, 'b');
      expect(cycleStrokeHit(const [], selected: first.stroke.id, sameSpot: true), isNull);
    });
  });

  group('tapping in output space', () {
    const src = SourceInfo(600, 400);

    test('without geometry, points and lengths are those of C', () {
      final chain = GeometryChain.of(src, const GeometryParams());
      final l = _local([
        _brush('c', [_stroke('s', const [Vec2(100, 100), Vec2(300, 100)], radius: 0.5)]),
      ]);
      expect(_ids(strokesAtOutput(chain, l, const Vec2(200, 104), toleranceOut: 4)), ['s']);
      expect(strokesAtOutput(chain, l, const Vec2(200, 105), toleranceOut: 4), isEmpty);
    });

    test('with perspective, the tolerance is converted to C by the local scale at that point', () {
      // The top edge is narrower, so the local scale differs between the upper and lower half.
      final chain = GeometryChain.of(
        src,
        const GeometryParams(
          perspective: PerspectiveGeometry([Vec2(0.25, 0), Vec2(0.75, 0), Vec2(1, 1), Vec2(0, 1)]),
        ),
      );
      for (final out in const [Vec2(300, 60), Vec2(300, 340)]) {
        final c = chain.toCanonical(out)!;
        final scale = chain.similarityAt(c)!.scale;
        expect(scale, isNot(closeTo(1, 0.05)), reason: 'the scale here should differ clearly from 1: $scale');
        // A very thin horizontal line [d] C pixels below the point.
        LocalAdjustment below(double d) => _local([
          _brush('c', [_stroke('s', [Vec2(c.x - 50, c.y + d), Vec2(c.x + 50, c.y + d)], radius: 0.01)]),
        ]);
        final tolC = 6 / scale;
        expect(_ids(strokesAtOutput(chain, below(tolC * 0.9), out, toleranceOut: 6)), ['s'], reason: '$out');
        expect(strokesAtOutput(chain, below(tolC * 1.1 + 0.02), out, toleranceOut: 6), isEmpty, reason: '$out');
      }
    });

    test('nothing is hit where there is no preimage (beyond the fold of a strong barrel distortion)', () {
      final chain = GeometryChain.of(src, const GeometryParams(lens: LensGeometry(k1: -0.3)));
      Vec2? lost;
      for (var i = 0; i <= 200 && lost == null; i++) {
        final o = Vec2(300 + 600 * i / 200, 200 + 400 * i / 200);
        if (chain.toCanonical(o) == null) lost = o;
      }
      expect(lost, isNotNull, reason: 'these parameters should have a fold');
      final everywhere = _local([
        _brush('c', [_stroke('s', const [Vec2(0, 0), Vec2(600, 400)], radius: 5000)]),
      ]);
      expect(strokesAtOutput(chain, everywhere, lost!, toleranceOut: 4), isEmpty);
      expect(_ids(strokesAtOutput(chain, everywhere, const Vec2(300, 200), toleranceOut: 4)), ['s']);
    });
  });
}
