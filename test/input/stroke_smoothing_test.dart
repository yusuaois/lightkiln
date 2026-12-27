// Brush smoothing (StrokeSmoother with StrokeInputSampler): one point per event, only ever added at
// the end. The tip follows the pointer over time with a maximum lag, the pressure follows the tip,
// and the release adds a point at the pointer. Without a filter every point is that of the event.

import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show TargetPlatform, debugDefaultTargetPlatformOverride;
import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/input/stroke_input_sampler.dart';
import 'package:e4pix/input/stroke_smoother.dart';

Vec2? _same(Offset d) => Vec2(d.dx, d.dy);

/// Display positions with x in [200, 260) have no preimage.
Vec2? _gap(Offset d) => d.dx >= 200 && d.dx < 260 ? null : Vec2(d.dx * 2, d.dy * 2);

const _pen = PointerDeviceKind.stylus;

PointerEvent _event(bool down, Offset at, num ms, {PointerDeviceKind kind = _pen, double pressure = 0.5}) {
  final t = Duration(microseconds: (ms * 1000).round());
  return down
      ? PointerDownEvent(position: at, kind: kind, timeStamp: t, pressure: pressure, pressureMin: 0, pressureMax: 1)
      : PointerMoveEvent(position: at, kind: kind, timeStamp: t, pressure: pressure, pressureMin: 0, pressureMax: 1);
}

/// Pointer down and a series of moves, [stepMs] apart.
List<PointerEvent> _path(List<Offset> at, {num stepMs = 8, PointerDeviceKind kind = _pen, double pressure = 0.5}) => [
  for (var i = 0; i < at.length; i++) _event(i == 0, at[i], i * stepMs, kind: kind, pressure: pressure),
];

StrokeInputSampler _sampler(double strength, {double zoom = 1, Vec2? Function(Offset) toC = _same}) =>
    StrokeInputSampler(toCanonical: toC, smoother: StrokeSmoother.of(strength, zoom));

Uint8List _bytes(StrokePoints p) => Uint8List.fromList([
  ...p.xy.buffer.asUint8List(p.xy.offsetInBytes, p.xy.lengthInBytes),
  ...p.pressure,
  ...p.dt.buffer.asUint8List(p.dt.offsetInBytes, p.dt.lengthInBytes),
]);

/// A random series of events from a pen or finger. Times may repeat, go back or leave long gaps,
/// and positions may have no preimage or be NaN.
List<PointerEvent> _randomEvents(math.Random rng) {
  final kind = rng.nextInt(3) == 0 ? PointerDeviceKind.touch : _pen;
  var at = Offset(100 + rng.nextDouble() * 200, 100 + rng.nextDouble() * 100);
  var ms = 1000.0;
  return [
    for (var i = 0, n = 1 + rng.nextInt(90); i < n; i++)
      () {
        if (i > 0) {
          at += Offset(rng.nextDouble() * 24 - 12, rng.nextDouble() * 24 - 12);
          ms += const [0.0, 4.1, 8.3, 8.3, 16.6, -5.0, 400.0][rng.nextInt(7)];
        }
        final bad = rng.nextInt(15) == 0;
        return _event(i == 0, bad ? const Offset(double.nan, 1) : at, ms, kind: kind, pressure: rng.nextDouble());
      }(),
  ];
}

/// The points expected without smoothing, computed independently from the rules and finished like a
/// release.
({Float32List xy, Uint8List pressure, Uint16List dt}) _plain(
  List<PointerEvent> events,
  Vec2? Function(Offset) toC, {
  required bool windows,
}) {
  Vec2? at(PointerEvent e) => e.position.dx.isNaN ? null : toC(e.position);
  double pressure(PointerEvent e) => e.kind == _pen ? e.pressure : 1;
  final kept = <({Vec2 c, double p, Duration t})>[];
  PointerEvent? held;
  for (final e in events) {
    if (windows && e is PointerDownEvent && e.kind == _pen) {
      if (at(e) != null) held = e;
      continue;
    }
    if (held != null) kept.add((c: at(held)!, p: pressure(e), t: held.timeStamp));
    held = null;
    final c = at(e);
    if (c != null) kept.add((c: c, p: pressure(e), t: e.timeStamp));
  }
  if (held != null) kept.add((c: at(held)!, p: 1, t: held.timeStamp));
  final ms = [for (final k in kept) ((k.t - kept.first.t).inMicroseconds / 1000).round()];
  return (
    xy: Float32List.fromList([
      for (final k in kept) ...[k.c.x, k.c.y],
    ]),
    pressure: Uint8List.fromList([for (final k in kept) (k.p * 255).round()]),
    dt: Uint16List.fromList([
      for (var i = 0; i < ms.length; i++) i == 0 ? 0 : math.max(0, ms[i] - ms.take(i).fold(0, math.max)),
    ]),
  );
}

void main() {
  group('滤波', () {
    // Time in milliseconds, pointer, pressure.
    const events = [
      (0, Offset(100, 100), 0.2),
      (8, Offset(102, 100), 0.3),
      (16, Offset(106, 101), 0.4),
      (24, Offset(112, 103), 0.5),
      (24, Offset(113, 103), 0.5),
      (40, Offset(140, 110), 0.6),
      (140, Offset(142, 111), 0.6),
      (148, Offset(130, 120), 0.4),
      (1148, Offset(130, 120), 0.4),
      (1156, Offset(130.5, 120), 0.9),
    ];
    // Tip x, y, pressure.
    const half = [
      (100.0000, 100.0000, 0.2000),
      (100.1039, 100.0000, 0.2052),
      (100.4101, 100.0519, 0.2153),
      (101.0120, 100.2050, 0.2301),
      (101.0120, 100.2050, 0.2301),
      (125.4521, 106.3451, 0.4620),
      (133.5040, 108.6101, 0.5291),
      (133.3220, 109.2017, 0.5224),
      (130.0042, 119.9863, 0.4002),
      (130.0300, 119.9870, 0.7825),
    ];
    const full = [
      (100.0000, 100.0000, 0.2000),
      (100.0526, 100.0000, 0.2026),
      (100.2091, 100.0263, 0.2078),
      (100.5194, 100.1046, 0.2155),
      (100.5194, 100.1046, 0.2155),
      (125.4501, 106.3532, 0.4583),
      (130.1414, 107.6704, 0.4985),
      (130.1377, 107.9949, 0.4959),
      (130.0049, 119.5717, 0.4034),
      (130.0179, 119.5830, 0.5835),
    ];

    for (final (name, strength, zoom, want) in [('0.5、缩放 1', 0.5, 1.0, half), ('1、缩放 2', 1.0, 2.0, full)]) {
      test('参照表：强度 $name', () {
        final f = StrokeSmoother(strength: strength, zoom: zoom);
        final s = _sampler(strength, zoom: zoom);
        expect(f.maxLag, 15);
        for (var i = 0; i < events.length; i++) {
          final (ms, at, q) = events[i];
          final (x, y, p) = want[i];
          i == 0 ? f.start(at, Duration(milliseconds: ms), q) : f.follow(at, Duration(milliseconds: ms), q);
          expect(f.tip.dx, closeTo(x, 0.001), reason: '第 $i 个 x');
          expect(f.tip.dy, closeTo(y, 0.001), reason: '第 $i 个 y');
          expect(f.tipPressure, closeTo(p, 0.001), reason: '第 $i 个压力');
          expect(s.add(_event(i == 0, at, ms, pressure: q)), isTrue);
          expect(s.last.x, closeTo(x, 0.001));
          expect(s.last.y, closeTo(y, 0.001));
          expect(s.points.pressure.last, closeTo(p * 255, 0.8));
        }
      });
    }

    test('强度 0 没有滤波', () {
      expect(StrokeSmoother.of(0, 1), isNull);
      expect(StrokeSmoother.of(0.01, 1), isNotNull);
    });
  });

  group('不平滑：每个点就是事件自己的', () {
    for (final windows in [false, true]) {
      test('随机的事件，逐字节 ≡ 按规则另写的一遍${windows ? '（Windows 的落点）' : ''}', () {
        debugDefaultTargetPlatformOverride = windows ? TargetPlatform.windows : TargetPlatform.android;
        addTearDown(() => debugDefaultTargetPlatformOverride = null);
        for (var seed = 0; seed < 200; seed++) {
          final events = _randomEvents(math.Random(seed));
          final s = _sampler(0, toC: _gap);
          events.forEach(s.add);
          s.finish(events.last.timeStamp + const Duration(milliseconds: 5));
          final want = _plain(events, _gap, windows: windows);
          expect(s.points.xy, want.xy, reason: '种子 $seed');
          expect(s.points.pressure, want.pressure, reason: '种子 $seed');
          expect(s.points.dt, want.dt, reason: '种子 $seed');
        }
      });
    }

    test('finish 只补留着的落点', () {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final s = _sampler(0)..add(_event(true, const Offset(3, 4), 10));
      expect(s.finish(const Duration(milliseconds: 90)), isTrue);
      expect(s.finish(const Duration(milliseconds: 90)), isFalse);
      expect(s.points.xy, [3, 4]);
      expect(s.points.pressure, [255]);
      final moved = _sampler(0)..add(_event(true, const Offset(3, 4), 10));
      moved.add(_event(false, const Offset(90, 4), 11));
      expect(moved.finish(const Duration(milliseconds: 90)), isFalse);
      expect(moved.length, 2);
    });
  });

  group('平滑', () {
    test('交出去的点以后不变：每个事件之后的视图都是最终那一份的前缀；同样的事件，点一样', () {
      for (var seed = 0; seed < 120; seed++) {
        final rng = math.Random(seed);
        final events = _randomEvents(rng);
        final strength = const [0.05, 0.5, 1.0][seed % 3], zoom = const [0.4, 1.0, 4.0][seed ~/ 3 % 3];
        final s = _sampler(strength, zoom: zoom, toC: _gap), again = _sampler(strength, zoom: zoom, toC: _gap);
        final views = <(StrokePoints, StrokePoints, Uint8List, Uint8List)>[];
        void keep() => views.add((s.points, s.displayPoints, _bytes(s.points), _bytes(s.displayPoints)));
        for (final e in events) {
          s.add(e);
          keep();
        }
        final up = events.last.timeStamp + const Duration(milliseconds: 5);
        s.finish(up);
        keep();
        for (final (points, display, a, b) in views) {
          expect(_bytes(points), a, reason: '种子 $seed：视图变了');
          expect(_bytes(display), b, reason: '种子 $seed：视图变了');
          final n = points.length;
          expect(points.xy, s.points.xy.sublist(0, 2 * n));
          expect(points.pressure, s.points.pressure.sublist(0, n));
          expect(points.dt, s.points.dt.sublist(0, n));
          expect(display.xy, s.displayPoints.xy.sublist(0, 2 * n));
        }
        events.forEach(again.add);
        again.finish(up);
        expect(_bytes(again.points), _bytes(s.points));
      }
    });

    /// An arc on screen with a little jitter.
    List<Offset> arc(int n) => [
      for (var i = 0; i < n; i++)
        Offset(300 + 200 * math.cos(i * 0.12) + (i.isEven ? 0.7 : -0.7), 300 + 200 * math.sin(i * 0.12)),
    ];

    test('都有原像时一个事件一个点；离当时的指针不超过上限', () {
      for (final strength in [0.1, 0.5, 1.0]) {
        for (final zoom in [0.5, 1.0, 4.0]) {
          final s = _sampler(strength, zoom: zoom);
          final at = arc(120);
          for (final (i, e) in _path(at).indexed) {
            expect(s.add(e), isTrue);
            expect((s.displayOffsets.last - at[i]).distance, lessThanOrEqualTo(30 * strength / zoom + 0.001));
          }
          expect(s.length, at.length);
        }
      }
    });

    test('屏幕上同一条轨迹，缩放 1 和 4 画出来一样', () {
      final screen = arc(120);
      final one = _sampler(0.5), four = _sampler(0.5, zoom: 4);
      _path(screen).forEach(one.add);
      _path([for (final p in screen) p / 4]).forEach(four.add);
      expect(four.length, one.length);
      for (var i = 0; i < one.length; i++) {
        expect((four.displayOffsets[i] * 4 - one.displayOffsets[i]).distance, lessThan(0.001), reason: '第 $i 个点');
      }
      expect(four.points.pressure, one.points.pressure);
    });

    test('时间戳全相同：笔尖正好落后上限那么远', () {
      final s = _sampler(0.5);
      final events = _path([for (var i = 0; i < 20; i++) Offset(100 + 7.0 * i, 100 + 3.0 * i)], stepMs: 0);
      for (final (i, e) in events.indexed) {
        s.add(e);
        if (i > 1) expect((s.displayOffsets.last - e.position).distance, closeTo(15, 0.001), reason: '第 $i 个点');
      }
    });

    test('时间倒退的事件按没有过时间算；它后面那个从到过的最晚时刻算起', () {
      const at = [Offset(100, 100), Offset(103, 100), Offset(106, 101), Offset(108, 103), Offset(111, 104), Offset(113, 104)];
      List<Offset> tips(List<int> ms) {
        final f = StrokeSmoother(strength: 0.5, zoom: 1)..start(at[0], Duration(milliseconds: ms[0]), 1);
        return [
          for (var i = 1; i < at.length; i++)
            () {
              f.follow(at[i], Duration(milliseconds: ms[i]), 1);
              return f.tip;
            }(),
        ];
      }

      const back = [0, 8, 16, 24, 19, 32];
      expect(tips(back), tips(const [0, 8, 16, 24, 24, 32]));

      final s = _sampler(0.5);
      for (final (i, p) in at.indexed) {
        s.add(_event(i == 0, p, back[i]));
      }
      expect(s.toStrokePoints().dt, [0, 8, 8, 8, 0, 8]);
    });

    test('点一下、位置不动：压力和不平滑时一样', () {
      final s = _sampler(1), plain = _sampler(0);
      for (final (i, q) in const [0.03, 0.1, 0.22, 0.35, 0.35, 0.3, 0.12, 0.0].indexed) {
        final e = _event(i == 0, const Offset(50, 60), i * 8, pressure: q);
        s.add(e);
        plain.add(e);
      }
      s.finish(const Duration(milliseconds: 70));
      expect(s.points.pressure, plain.points.pressure);
      expect(s.points.xy, plain.points.xy);
    });

    test('手指、鼠标的压力全是 1', () {
      for (final kind in [PointerDeviceKind.touch, PointerDeviceKind.mouse]) {
        final s = _sampler(0.7);
        _path(arc(60), kind: kind, pressure: 0.001).forEach(s.add);
        s.finish(const Duration(seconds: 1));
        expect(s.length, 61);
        expect(s.points.pressure, everyElement(255));
      }
    });

    test('没有原像：第一个有原像的事件原样成为第一个点；中间出去一段，两份一起丢，回来接着走', () {
      // Comes in from an area without a preimage.
      final s = _sampler(0.5, toC: _gap);
      _path([const Offset(240, 10), const Offset(250, 10)]).forEach(s.add);
      expect(s.isEmpty, isTrue);
      s.add(_event(false, const Offset(264, 11), 16, pressure: 0.3));
      expect(s.displayOffsets, [const Offset(264, 11)]);
      expect(s.points.xy, [528, 22]);
      expect(s.points.pressure, [(0.3 * 255).round()]);
      expect(s.points.dt, [0]);

      // Passes through: while only the pointer is in the area without a preimage, points are kept.
      // Once the tip is in it, they are dropped.
      final through = _sampler(0.5, toC: _gap);
      final free = _sampler(0.5);
      final events = _path([for (var i = 0; i < 40; i++) Offset(150 + 5.0 * i, 20)]);
      for (final e in events) {
        free.add(e);
        expect(through.add(e), _gap(free.displayOffsets.last) != null);
        expect(through.points.length, through.displayPoints.length);
      }
      expect(through.length, lessThan(events.length));
      expect(through.displayOffsets, [
        for (final p in free.displayOffsets)
          if (_gap(p) != null) p,
      ]);
      expect(through.displayOffsets.where((p) => p.dx > 188 && p.dx < 200), isNotEmpty);
    });

    test('NaN 的事件不进滤波：后面的点和没有它时一样', () {
      final events = _path(arc(20));
      final s = _sampler(0.5), clean = _sampler(0.5);
      for (final (i, e) in events.indexed) {
        clean.add(e);
        s.add(e);
        if (i.isOdd) expect(s.add(_event(false, const Offset(double.nan, 0), i * 8 + 3)), isFalse);
      }
      expect(_bytes(s.points), _bytes(clean.points));
    });

    group('抬起', () {
      const up = Duration(milliseconds: 100);

      test('没动过的不加点', () {
        final s = _sampler(1)..add(_event(true, const Offset(50, 60), 0));
        expect(s.finish(up), isFalse);
        expect(s.length, 1);
      });

      test('动过的加一个：在最后一个事件的位置，压力是它的，时间算到抬起；再调、再来事件都不多出点', () {
        final s = _sampler(0.5)
          ..add(_event(true, const Offset(50, 60), 0, pressure: 0.2))
          ..add(_event(false, const Offset(58, 60), 8, pressure: 0.4))
          ..add(_event(false, const Offset(70, 65), 16, pressure: 0.8));
        expect(s.displayOffsets.last, isNot(const Offset(70, 65)));
        expect(s.finish(up), isTrue);
        expect(s.length, 4);
        expect(s.displayOffsets.last, const Offset(70, 65));
        expect(s.last, const Vec2(70, 65));
        expect(s.points.pressure.last, (0.8 * 255).round());
        expect(s.points.dt, [0, 8, 8, 84]);
        expect(s.finish(up), isFalse);
        expect(s.add(_event(false, const Offset(90, 65), 108)), isFalse);
        expect(s.finish(up), isFalse);
        expect(s.length, 4);
      });

      test('最后一个事件没有原像时不加；是 NaN 时按上一个有效的', () {
        final out = _sampler(0.5, toC: _gap);
        _path([const Offset(190, 10), const Offset(196, 10), const Offset(204, 10)]).forEach(out.add);
        expect(out.length, 3);
        expect(out.finish(up), isFalse);
        expect(out.length, 3);

        final nan = _sampler(0.5);
        _path([const Offset(50, 60), const Offset(70, 65), const Offset(double.nan, 65)]).forEach(nan.add);
        expect(nan.finish(up), isTrue);
        expect(nan.displayOffsets.last, const Offset(70, 65));
        expect(nan.length, 3);
      });

      test('没有一个留下的点时什么都不加', () {
        final s = _sampler(0.5, toC: _gap)..add(_event(true, const Offset(240, 10), 0));
        expect(s.finish(up), isFalse);
        expect(s.isEmpty, isTrue);
      });
    });

    test('Windows 的落点：下一个事件到时补成第一个点，滤波从它开始；只有落点时是一个点、压力 1', () {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final s = _sampler(0.5);
      expect(s.add(_event(true, const Offset(50, 60), 0, pressure: 0.99)), isFalse);
      expect(s.isEmpty, isTrue);
      s.add(_event(false, const Offset(58, 60), 8, pressure: 0.4));
      final f = StrokeSmoother(strength: 0.5, zoom: 1)
        ..start(const Offset(50, 60), Duration.zero, 0.4)
        ..follow(const Offset(58, 60), const Duration(milliseconds: 8), 0.4);
      expect(s.length, 2);
      expect(s.displayOffsets.first, const Offset(50, 60));
      expect((s.displayOffsets.last - f.tip).distance, lessThan(0.001));
      expect(s.points.pressure, [102, 102]);

      final tap = _sampler(0.5)..add(_event(true, const Offset(50, 60), 0, pressure: 0.99));
      expect(tap.finish(const Duration(milliseconds: 40)), isTrue);
      expect(tap.finish(const Duration(milliseconds: 40)), isFalse);
      expect(tap.length, 1);
      expect(tap.points.pressure, [255]);
      expect(tap.points.dt, [0]);

      // Pointer down without a preimage: starts at the next event that has one.
      final outside = _sampler(0.5, toC: _gap)
        ..add(_event(true, const Offset(255, 60), 0, pressure: 0.99))
        ..add(_event(false, const Offset(262, 60), 8, pressure: 0.4));
      expect(outside.displayOffsets, [const Offset(262, 60)]);
      expect(outside.points.pressure, [102]);
    });
  });
}
