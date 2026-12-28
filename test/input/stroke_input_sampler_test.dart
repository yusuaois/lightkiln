// StrokeInputSampler turns raw pointer events into the points of a stroke. One point per event in
// O(1), the first at pointer down, with time differences from the events' own timestamps. Only a
// stylus records its normalized pressure, finger and mouse record 1. Points without a preimage are
// dropped. Adding a point does not copy earlier ones (the buffer is reallocated O(log N) times),
// and views handed out never change.

import 'dart:typed_data';
import 'dart:ui' show Rect;

import 'package:flutter/foundation.dart' show TargetPlatform, debugDefaultTargetPlatformOverride;
import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:lightkiln/input/stroke_input_sampler.dart';

import '../helpers/log_lines.dart';

/// Display coordinates × 2 = C, as in the overlay without geometry.
Vec2? _twice(Offset d) => Vec2(d.dx * 2, d.dy * 2);

PointerDownEvent _down(
  Offset at,
  int us, {
  PointerDeviceKind kind = PointerDeviceKind.touch,
  double pressure = 1.0,
  double pressureMin = 1.0,
  double pressureMax = 1.0,
}) => PointerDownEvent(
  pointer: 1,
  position: at,
  kind: kind,
  timeStamp: Duration(microseconds: us),
  pressure: pressure,
  pressureMin: pressureMin,
  pressureMax: pressureMax,
);

PointerMoveEvent _move(
  Offset at,
  int us, {
  PointerDeviceKind kind = PointerDeviceKind.touch,
  double pressure = 1.0,
  double pressureMin = 1.0,
  double pressureMax = 1.0,
}) => PointerMoveEvent(
  pointer: 1,
  position: at,
  kind: kind,
  timeStamp: Duration(microseconds: us),
  pressure: pressure,
  pressureMin: pressureMin,
  pressureMax: pressureMax,
);

void main() {
  test('N events give N points, the first at pointer down, and dt comes from the timestamps (rounded cumulatively, without drift)', () {
    final s = StrokeInputSampler(toCanonical: _twice);
    // One event every 8.3 ms (120 Hz), starting at 1 000 000 µs.
    const n = 50;
    s.add(_down(const Offset(100, 150), 1000000));
    for (var i = 1; i < n; i++) {
      s.add(_move(Offset(100.0 + 3 * i, 150.0 + i), 1000000 + (i * 8333.3).round()));
    }
    expect(s.length, n);
    final pts = s.points;
    expect(pts.length, n);
    expect(pts[0], const Vec2(200, 300), reason: 'the first point is where the pointer landed');
    expect(pts[n - 1], const Vec2(2 * (100.0 + 3 * (n - 1)), 2 * (150.0 + n - 1)));
    expect(pts.dt[0], 0);
    for (var i = 1; i < n; i++) {
      expect(pts.dt[i], anyOf(8, 9), reason: 'point $i');
      // The time since the first point stays within 0.5 ms of the timestamps. Rounding each step
      // separately would be off by more than ten milliseconds after 49 points.
      expect((pts.timeMs(i) - i * 8.3333).abs(), lessThanOrEqualTo(0.51));
    }
    expect(s.dropped, 0);
    expect(s.first, const Vec2(200, 300));
    expect(s.last, pts[n - 1]);
    expect(s[3], pts[3]);
  });

  test('equal or decreasing timestamps give a dt of 0, and a long gap is clamped to 65535', () {
    final s = StrokeInputSampler(toCanonical: _twice);
    s.add(_down(const Offset(1, 1), 5000));
    s.add(_move(const Offset(2, 1), 5000)); // Equal.
    s.add(_move(const Offset(3, 1), 4000)); // Decreasing.
    s.add(_move(const Offset(4, 1), 9000)); // 4 ms after the first.
    s.add(_move(const Offset(5, 1), 9000 + 100 * 1000 * 1000)); // 100 seconds later.
    s.add(_move(const Offset(6, 1), 9000 + 100 * 1000 * 1000 + 7000));
    expect(s.points.dt, [0, 0, 0, 4, 65535, 7]);
  });

  test('finger and mouse always record a pressure of 1, since their values are unusable; a stylus is normalized to the range of the device', () {
    // Some tablets always report 0.001 for a finger, and a mouse reports 0.
    final finger = StrokeInputSampler(toCanonical: _twice)
      ..add(_down(Offset.zero, 0, pressure: 0.001, pressureMin: 0, pressureMax: 1))
      ..add(_move(const Offset(1, 0), 8000, pressure: 0.001, pressureMin: 0, pressureMax: 1));
    expect(finger.points.pressure, [255, 255]);
    final mouse = StrokeInputSampler(toCanonical: _twice)
      ..add(_down(Offset.zero, 0, kind: PointerDeviceKind.mouse, pressure: 0, pressureMin: 0, pressureMax: 1024))
      ..add(
        _move(const Offset(1, 0), 4000, kind: PointerDeviceKind.mouse, pressure: 0, pressureMin: 0, pressureMax: 1024),
      );
    expect(mouse.points.pressure, [255, 255]);

    for (final kind in [PointerDeviceKind.stylus, PointerDeviceKind.invertedStylus]) {
      final pen = StrokeInputSampler(toCanonical: _twice)
        ..add(_down(Offset.zero, 0, kind: kind, pressure: 0.0, pressureMin: 0, pressureMax: 1))
        ..add(_move(const Offset(1, 0), 4000, kind: kind, pressure: 0.25, pressureMin: 0, pressureMax: 1))
        ..add(_move(const Offset(2, 0), 8000, kind: kind, pressure: 0.93, pressureMin: 0, pressureMax: 1))
        // Windows: 0..1024.
        ..add(_move(const Offset(3, 0), 12000, kind: kind, pressure: 512, pressureMin: 0, pressureMax: 1024))
        // A range that does not start at 0.
        ..add(_move(const Offset(4, 0), 16000, kind: kind, pressure: 0.65, pressureMin: 0.2, pressureMax: 0.8))
        // Out of range: clamped.
        ..add(_move(const Offset(5, 0), 20000, kind: kind, pressure: 1.7, pressureMin: 0, pressureMax: 1))
        ..add(_move(const Offset(6, 0), 24000, kind: kind, pressure: -0.2, pressureMin: 0, pressureMax: 1))
        // No range reported (min = max): treated as no pressure.
        ..add(_move(const Offset(7, 0), 28000, kind: kind, pressure: 0.3, pressureMin: 1, pressureMax: 1));
      expect(pen.points.pressure, [0, 64, 237, 128, 191, 255, 0, 255], reason: '$kind');
    }
    expect(StrokeInputSampler.pressureOf(_down(Offset.zero, 0, pressure: 0.4, pressureMin: 0, pressureMax: 1)), 1.0);
  });

  test('iOS reports 1 of about 4.17 for an average press, which becomes about half', () {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    double pressure(double value, [PointerDeviceKind kind = PointerDeviceKind.stylus]) => StrokeInputSampler.pressureOf(
      _move(Offset.zero, 0, kind: kind, pressure: value, pressureMin: 0, pressureMax: 25 / 6),
    );
    expect(pressure(1), closeTo(0.49, 0.001));
    expect([pressure(0), pressure(25 / 6), pressure(5)], [0, 1, 1]);
    expect(pressure(0.2, PointerDeviceKind.touch), 1);
  });

  test('the pressure of the first pen stroke of a run is logged, not of fingers, dots and later strokes', () async {
    StrokeInputSampler.debugPenLogged = false;
    void stroke(PointerDeviceKind kind, int points) {
      final sampler = StrokeInputSampler(toCanonical: _twice)
        ..add(_down(Offset.zero, 0, kind: kind, pressure: 102.4, pressureMin: 0, pressureMax: 1024));
      for (var i = 1; i < points; i++) {
        sampler.add(
          _move(Offset(i * 1.0, 0), i * 8000, kind: kind, pressure: 102.4 * i, pressureMin: 0, pressureMax: 1024),
        );
      }
      sampler.finish(const Duration(seconds: 1));
    }

    final lines = await logLines(() {
      stroke(PointerDeviceKind.touch, 9);
      stroke(PointerDeviceKind.stylus, 2);
      stroke(PointerDeviceKind.stylus, 9);
      stroke(PointerDeviceKind.stylus, 9);
    });
    expect(lines, ['[Pen] first stroke: 9 points in 64 ms, pressure 0.10 to 0.80, the pen reports 0.0 to 1024.0']);
  });

  test('points without a preimage are dropped, and their time counts toward the dt of the next point', () {
    // Display positions with x in [10, 20) have no preimage.
    final s = StrokeInputSampler(toCanonical: (d) => d.dx >= 10 && d.dx < 20 ? null : _twice(d));
    s.add(_down(const Offset(0, 0), 0));
    s.add(_move(const Offset(5, 0), 8000));
    s.add(_move(const Offset(12, 0), 16000)); // Dropped.
    s.add(_move(const Offset(18, 0), 24000)); // Dropped.
    s.add(_move(const Offset(25, 0), 32000));
    expect(s.length, 3);
    expect(s.dropped, 2);
    expect(s.points.dt, [0, 8, 24]);
    expect([for (final p in s.points.points) p.x], [0, 10, 50]);
    // The display coordinates contain only the kept points too, with the same indices.
    expect(s.displayOffsets, const [Offset(0, 0), Offset(5, 0), Offset(25, 0)]);
    expect(s.displayPoints.length, 3);
    expect(s.displayBounds, const Rect.fromLTRB(0, 0, 25, 0));

    // Pointer down without a preimage: the stroke starts at the first point that has one, with a dt
    // of 0.
    final t = StrokeInputSampler(toCanonical: (d) => d.dx < 10 ? null : _twice(d));
    expect(t.add(_down(const Offset(3, 0), 1000)), isFalse);
    expect(t.isEmpty, isTrue);
    expect(t.displayBounds, isNull);
    expect(t.add(_move(const Offset(11, 0), 9000)), isTrue);
    t.add(_move(const Offset(12, 0), 17000));
    expect(t.points.dt, [0, 8]);

    // Coordinates that are not finite are dropped.
    final u = StrokeInputSampler(toCanonical: (d) => const Vec2(double.nan, 0));
    expect(u.add(_down(const Offset(1, 1), 0)), isFalse);
    expect(u.isEmpty, isTrue);
  });

  test('adding points does not copy earlier ones: O(log N) reallocations, and views handed out never change', () {
    final s = StrokeInputSampler(toCanonical: _twice, initialCapacity: 4);
    const n = 10000;
    s.add(_down(const Offset(0, 0), 0));
    StrokePoints? early;
    List<Offset>? earlyOffsets;
    Float32List? earlyXy;
    for (var i = 1; i < n; i++) {
      s.add(_move(Offset(i.toDouble(), i * 0.5), i * 4000));
      if (i == 99) {
        early = s.points;
        earlyOffsets = s.displayOffsets;
        earlyXy = Float32List.fromList(early.xy);
      }
    }
    expect(s.length, n);
    // 4 → 8 → … → 16384: 12 times.
    expect(s.debugReallocations, 12);
    // The view handed out at 100 points has the same length and content after 9900 more points and
    // 5 reallocations.
    expect(early!.length, 100);
    expect(early.xy, earlyXy);
    expect(earlyOffsets!.length, 100);
    expect(earlyOffsets.last, const Offset(99, 49.5));
    expect(() => earlyOffsets![0] = Offset.zero, throwsUnsupportedError);
    // The view is not a copy: under it lies the whole buffer of the sampler, with room for 16384
    // points, not exactly n.
    expect(s.points.xy.lengthInBytes, n * 8);
    expect(s.points.xy.buffer.lengthInBytes, 16384 * 8);
    expect(s.displayPoints.xy.buffer.lengthInBytes, 16384 * 8);
  });

  test('the copy for the document has the exact size and is byte-identical to StrokePoints.fromVecs', () {
    final s = StrokeInputSampler(toCanonical: (d) => Vec2(d.dx * 1.37 + 0.123456789, d.dy * 0.73 - 4.2));
    final vecs = <Vec2>[], pressure = <double>[], dts = <int>[];
    for (var i = 0; i < 37; i++) {
      final at = Offset(10.0 + i * 2.5, 20.0 + i * i * 0.1);
      final p = (i % 11) / 10;
      final e = i == 0
          ? _down(at, 0, kind: PointerDeviceKind.stylus, pressure: p, pressureMin: 0, pressureMax: 1)
          : _move(at, i * 4000, kind: PointerDeviceKind.stylus, pressure: p, pressureMin: 0, pressureMax: 1);
      s.add(e);
      vecs.add(Vec2(at.dx * 1.37 + 0.123456789, at.dy * 0.73 - 4.2));
      pressure.add(p);
      dts.add(i == 0 ? 0 : 4);
    }
    final out = s.toStrokePoints();
    final want = StrokePoints.fromVecs(vecs, pressure01: pressure, dtMs: dts);
    expect(out.xy, want.xy);
    expect(out.pressure, want.pressure);
    expect(out.dt, want.dt);
    // Exact size, while the buffer has room for 64 points.
    expect(out.xy.buffer.lengthInBytes, 37 * 8);
    expect(out.pressure.buffer.lengthInBytes, 37);
    // It is a copy, so later points do not affect it.
    s.add(_move(const Offset(500, 500), 200000));
    expect(out.length, 37);
    expect(s.length, 38);
    // The bounding box, used for stroke bounds and the spatial index, equals the one computed point
    // by point.
    expect(out.pointBounds, want.pointBounds);
    // It can go into a stroke. Without a pressure mapping the rasterizer ignores pressure, so it
    // paints the same as points without any.
    final stroke = Stroke(id: const NodeId('s_t'), radius: 10, points: out);
    expect(stroke.pressure, PressureMapping.none);
  });
  group('on Windows the pressure of the pen-down event is unreliable, so the first point takes that of the next event', () {
    PointerEvent pen(bool down, Offset at, int us, double pressure) => down
        ? _down(at, us, kind: PointerDeviceKind.stylus, pressure: pressure, pressureMin: 0, pressureMax: 1)
        : _move(at, us, kind: PointerDeviceKind.stylus, pressure: pressure, pressureMin: 0, pressureMax: 1);

    test('the down point is held back; the first move adds it (position and time of the down event, pressure of the move), then the move itself', () {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      try {
        final s = StrokeInputSampler(toCanonical: _twice);
        // The down event says 0.9: the engine passes the rotation there, not the pressure.
        expect(s.add(pen(true, const Offset(10, 20), 1000, 0.9)), isFalse);
        expect((s.length, s.isEmpty, s.hasHeld), (0, true, true));
        expect(s.points.length, 0);
        expect(s.add(pen(false, const Offset(13, 20), 5000, 0.4)), isTrue);
        expect((s.length, s.hasHeld), (2, false));
        final two = s.points;
        expect(two.pressure, [102, 102]);
        expect([two[0], two[1]], [const Vec2(20, 40), const Vec2(26, 40)]);
        expect(two.dt, [0, 4]);
        expect(s.displayOffsets, [const Offset(10, 20), const Offset(13, 20)]);
        s.add(pen(false, const Offset(16, 21), 9000, 0.6));
        expect(s.points.pressure, [102, 102, 153]);
        // Views handed out never change.
        expect(two.length, 2);
        expect(two.pressure, [102, 102]);
        expect(s.toStrokePoints().pressure, [102, 102, 153]);
        expect(s.takeHeld(), isFalse);
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    });

    test('a tap without a move: takeHeld adds the point with a pressure of 1', () {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      try {
        final s = StrokeInputSampler(toCanonical: _twice)..add(pen(true, const Offset(10, 20), 1000, 0));
        expect(s.length, 0);
        expect(s.takeHeld(), isTrue);
        expect((s.length, s.hasHeld), (1, false));
        expect(s.points.pressure, [255]);
        expect(s.first, const Vec2(20, 40));
        expect(s.takeHeld(), isFalse);
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    });

    test('a down point without a preimage is dropped, not held; the first move with one is the first point, with its own pressure', () {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      try {
        final s = StrokeInputSampler(toCanonical: (d) => d.dx < 0 ? null : _twice(d));
        s.add(pen(true, const Offset(-5, 20), 1000, 0.9));
        expect((s.length, s.hasHeld, s.dropped), (0, false, 1));
        s.add(pen(false, const Offset(3, 20), 5000, 0.4));
        expect(s.points.pressure, [102]);
        expect(s.points.dt, [0]);
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    });

    test('only on Windows and only for a pen: elsewhere the down point is added at once with its own pressure, and finger and mouse on Windows still record 1', () {
      for (final platform in [TargetPlatform.android, TargetPlatform.macOS, TargetPlatform.linux, TargetPlatform.iOS]) {
        debugDefaultTargetPlatformOverride = platform;
        try {
          final s = StrokeInputSampler(toCanonical: _twice)..add(pen(true, const Offset(10, 20), 1000, 0.2));
          expect((s.length, s.hasHeld), (1, false), reason: '$platform');
          expect(s.points.pressure, [platform == TargetPlatform.iOS ? 114 : 51]);
        } finally {
          debugDefaultTargetPlatformOverride = null;
        }
      }
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      try {
        for (final kind in [PointerDeviceKind.touch, PointerDeviceKind.mouse]) {
          final s = StrokeInputSampler(toCanonical: _twice)
            ..add(_down(const Offset(10, 20), 1000, kind: kind, pressure: 0.3, pressureMin: 0, pressureMax: 1))
            ..add(_move(const Offset(13, 20), 5000, kind: kind, pressure: 0.3, pressureMin: 0, pressureMax: 1));
          expect((s.length, s.hasHeld), (2, false), reason: kind.name);
          expect(s.points.pressure, [255, 255]);
        }
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    });
  });
}
