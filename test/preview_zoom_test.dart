// Math of the preview zoom: 1:1, upper limit, steps, zooming about a point, changing the preview
// area, alignment to physical pixels.
import 'dart:math' as math;

import 'package:lightkiln/core/geometry/preview_zoom.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

PreviewFrame frame(Size viewport, Size output, double dpr) => PreviewFrame(
  viewport: viewport,
  display: applyBoxFit(BoxFit.contain, output, viewport).destination,
  output: output,
  dpr: dpr,
);

/// The point of the picture (0..1) seen at [p] in the preview area.
Offset seen(PreviewFrame f, Matrix4 m, Offset p) {
  final s = m.getMaxScaleOnAxis();
  final t = m.getTranslation();
  final d = f.display, v = f.viewport;
  return Offset(
    ((p.dx - t.x) / s - (v.width - d.width) / 2) / d.width,
    ((p.dy - t.y) / s - (v.height - d.height) / 2) / d.height,
  );
}

void expectInside(PreviewFrame f, Matrix4 m, {String? reason}) {
  final s = m.getMaxScaleOnAxis();
  final t = m.getTranslation();
  expect(t.x, inInclusiveRange(-(s - 1) * f.viewport.width - 1e-6, 1e-6), reason: reason);
  expect(t.y, inInclusiveRange(-(s - 1) * f.viewport.height - 1e-6, 1e-6), reason: reason);
}

void main() {
  const phone = Size(1080 / 2.75, 1600 / 2.75);

  test('1:1 and the upper limit: photos 6000 and 9504 wide on an upright phone, three scale factors on Windows, a small image', () {
    // Phone: the picture is 1080 physical pixels wide.
    final p24 = frame(phone, const Size(6000, 4000), 2.75);
    expect(p24.oneToOne, closeTo(6000 / 1080, 1e-9));
    expect(p24.maxZoom, closeTo(8 * 6000 / 1080, 1e-9));
    final p61 = frame(phone, const Size(9504, 6336), 2.75);
    expect(p61.oneToOne, closeTo(8.8, 1e-9));
    expect(p61.maxZoom, closeTo(70.4, 1e-9));
    expect(p61.ratioOf(p61.maxZoom), closeTo(8, 1e-9));

    for (final dpr in [1.0, 1.25, 1.5]) {
      final f = frame(Size(1500 / dpr, 1000 / dpr), const Size(6000, 4000), dpr);
      expect(f.oneToOne, closeTo(4, 1e-9), reason: '$dpr');
      expect(f.maxZoom, closeTo(32, 1e-9), reason: '$dpr');
    }

    // A small image 800 wide in a preview area 1600 wide: 1:1 is smaller than fit, and the limit is
    // still 8 times fit.
    final small = frame(const Size(1600, 1200), const Size(800, 600), 1);
    expect(small.oneToOne, 0.5);
    expect(small.maxZoom, 8);
    expect(small.ratioOf(8), 16);

    // Unknown output size.
    const none = PreviewFrame(viewport: Size(400, 400), display: Size(400, 300), dpr: 3);
    expect(none.oneToOne, isNull);
    expect(none.maxZoom, 8);
    expect(none.ratioOf(2), isNull);
    expect(none.isWholeRatio(2), isFalse);
  });

  test('zooming in and out step by step stops at every step, with fit and the upper limit at the ends', () {
    // Fit is 25 %.
    final f = frame(const Size(1500, 1000), const Size(6000, 4000), 1);
    List<int> walk(double from, double Function(double) next) {
      final out = <int>[];
      for (var z = from; ;) {
        final n = next(z);
        if (n == z) return out;
        out.add((f.ratioOf(n)! * 100).round());
        z = n;
      }
    }

    expect(walk(1, f.stepUp), [33, 50, 67, 100, 150, 200, 300, 400, 600, 800]);
    expect(walk(f.maxZoom, f.stepDown), [600, 400, 300, 200, 150, 100, 67, 50, 33, 25]);
    // Between two steps: goes to the nearest one above or below.
    expect(f.ratioOf(f.stepUp(4 * 1.2)), closeTo(1.5, 1e-9));
    expect(f.ratioOf(f.stepDown(4 * 1.2)), closeTo(1, 1e-9));
    // Exactly at a step, within rounding: it does not stay where it is.
    expect(f.ratioOf(f.stepUp(4 * (1 - 1e-9))), closeTo(1.5, 1e-9));

    // Fit is between two steps (40 %): down goes to fit, and up starts at 50 %.
    final g = frame(const Size(2400, 1600), const Size(6000, 4000), 1);
    expect(g.ratioOf(g.stepUp(1)), closeTo(0.5, 1e-9));
    expect(g.stepDown(g.oneToOne! * 0.5), 1);

    // Small image: above 800 % every step doubles, up to the limit.
    final small = frame(const Size(1600, 1200), const Size(400, 300), 1); // Fit is 400 %, the limit 3200 %.
    expect(small.ratioOf(small.stepUp(1)), 6);
    expect(small.ratioOf(small.stepUp(2)), 16);
    expect(small.ratioOf(small.stepUp(4)), 32);
    expect(small.stepUp(8), 8);
  });

  test('toggle: fit ↔ 1:1; for a small image fit ↔ twice fit', () {
    final f = frame(const Size(1500, 1000), const Size(6000, 4000), 1);
    expect(f.toggled(1), 4);
    expect(f.toggled(4), 1);
    expect(f.toggled(1.5), 1);
    final small = frame(const Size(1600, 1200), const Size(800, 600), 1);
    expect(small.toggled(1), 2);
    expect(small.toggled(2), 1);
  });

  test('threshold for showing pixels: reached at 200 %, not slightly below', () {
    final f = frame(const Size(1097.6, 731.7), const Size(6000, 4000), 1.25);
    expect(isPixelZoom(f.ratioOf(f.oneToOne! * 2)!), isTrue);
    expect(isPixelZoom(f.ratioOf(f.oneToOne! * 1.99)!), isFalse);
  });

  test('zooming about the pointer: that point stays where it is on screen, and is moved inside the bounds near an edge', () {
    final f = frame(const Size(1500, 1100), const Size(6000, 4000), 1);
    var m = Matrix4.identity();
    const at = Offset(1000, 400);
    final p = seen(f, m, at);
    for (final z in [4.0, 8.0, 32.0, 6.0]) {
      m = f.zoomTo(m, z, at);
      expect(m.getMaxScaleOnAxis(), closeTo(z, 1e-9));
      expect((seen(f, m, at) - p).distance, lessThan(1e-9), reason: '$z');
      expectInside(f, m);
    }
    // One step out from a corner: nothing shows beyond the right and bottom edges.
    m = f.zoomTo(f.zoomTo(Matrix4.identity(), 8, const Offset(1500, 1100)), 2, const Offset(0, 0));
    expectInside(f, m);
    expect(f.zoomTo(m, 0.3, at), Matrix4.identity());
    expect(f.zoomTo(m, 1000, at).getMaxScaleOnAxis(), closeTo(32, 1e-9));
  });

  test('nearest position on the photo: unchanged on the photo, the nearest edge or corner on the black bars', () {
    // Upright photo: 500×1000, centered, with 500 on either side.
    final f = frame(const Size(1500, 1000), const Size(3000, 6000), 1);
    final fit = Matrix4.identity();
    for (final p in const [Offset(500, 0), Offset(613.7, 401.3), Offset(1000, 1000)]) {
      expect(f.nearestOnPicture(fit, p), p);
    }
    expect(f.nearestOnPicture(fit, const Offset(120, 333.3)), const Offset(500, 333.3));
    expect(f.nearestOnPicture(fit, const Offset(1490, 333.3)), const Offset(1000, 333.3));
    // 4× zoom, moved to the bottom right: the top left corner of the photo is at (700, 300).
    final m = Matrix4.identity()
      ..translateByDouble(700 - 4 * 500.0, 300, 0, 1)
      ..scaleByDouble(4, 4, 1, 1);
    expect(f.nearestOnPicture(m, const Offset(750, 500)), const Offset(750, 500));
    expect(f.nearestOnPicture(m, const Offset(10, 500)), const Offset(700, 500));
    expect(f.nearestOnPicture(m, const Offset(10, 20)), const Offset(700, 300));
  });

  test('alignment: the origin of the picture is at whole physical pixels, moves by less than one, and stays inside the bounds', () {
    final rnd = math.Random(5);
    for (final dpr in [1.0, 1.25, 1.5, 2.75, 3.0]) {
      final f = frame(const Size(411.3, 702.7), const Size(6000, 4000), dpr);
      for (final origin in [Offset.zero, const Offset(0.4, 56.3), const Offset(217.2, 31.9)]) {
        for (var i = 0; i < 50; i++) {
          final at = Offset(rnd.nextDouble() * 411.3, rnd.nextDouble() * 702.7);
          // Go to the four corners too.
          final focal = i < 4 ? Offset(i.isEven ? 0 : 411.3, i < 2 ? 0 : 702.7) : at;
          final m = f.zoomTo(Matrix4.identity(), f.oneToOne! * (1 + i % 3), focal);
          final a = f.align(m, origin);
          final o = f.originOnScreen(a, origin);
          expect(o.dx, closeTo(o.dx.roundToDouble(), 1e-6));
          expect(o.dy, closeTo(o.dy.roundToDouble(), 1e-6));
          expect((a.getTranslation().x - m.getTranslation().x).abs() * dpr, lessThan(1 + 1e-6));
          expect((a.getTranslation().y - m.getTranslation().y).abs() * dpr, lessThan(1 + 1e-6));
          expectInside(f, a);
        }
      }
    }
    // The panning range is less than one physical pixel: no change.
    final f = frame(const Size(400, 300), const Size(401, 300.75), 1);
    final m = f.zoomTo(Matrix4.identity(), 1.0015, const Offset(123, 200));
    expect(f.align(m, const Offset(0.3, 0.3)), m);
  });

  test('detecting whole multiples', () {
    final f = frame(phone, const Size(6000, 4000), 2.75);
    final one = f.oneToOne!;
    expect(f.isWholeRatio(one), isTrue);
    expect(f.isWholeRatio(one * 8 * (1 + 1e-9)), isTrue);
    expect(f.isWholeRatio(one * 2.35), isFalse);
    expect(f.isWholeRatio(one / 3), isFalse);
    expect(f.isWholeRatio(1), isFalse);
  });

  group('changing to another preview area', () {
    const out = Size(6000, 4000);

    test('1:1 through full screen, rotation and a display with another scale factor: still 1:1, with the same point in the center', () {
      final a = frame(const Size(1100, 760), out, 1.25);
      final m = a.zoomTo(Matrix4.identity(), a.oneToOne!, const Offset(700, 300));
      final at = seen(a, m, a.viewport.center(Offset.zero));
      for (final b in [
        frame(const Size(1536, 864), out, 1.25),
        frame(const Size(500, 900), out, 1.25),
        frame(const Size(1375, 950), out, 1),
      ]) {
        final r = b.refit(m, a);
        expect(b.ratioOf(r.getMaxScaleOnAxis()), closeTo(1, 1e-9));
        expect((seen(b, r, b.viewport.center(Offset.zero)) - at).distance, lessThan(1e-9));
        expectInside(b, r);
        final back = a.refit(r, b);
        expect(back.getTranslation().x, closeTo(m.getTranslation().x, 1e-6));
        expect(back.getTranslation().y, closeTo(m.getTranslation().y, 1e-6));
      }
    });

    test('smaller than fit becomes fit, above the new limit becomes the limit, and not zoomed stays fit', () {
      final a = frame(const Size(600, 400), out, 1);
      final b = frame(const Size(1800, 1200), out, 1);
      expect(b.refit(a.zoomTo(Matrix4.identity(), 2, Offset.zero), a), Matrix4.identity());
      expect(b.refit(Matrix4.identity(), a), Matrix4.identity());
      // The limit of a small image is 8 times fit: after the preview area shrinks, the old size
      // exceeds the new limit.
      const icon = Size(400, 300);
      final c = frame(const Size(1600, 1200), icon, 1), d = frame(const Size(400, 300), icon, 1);
      final r = d.refit(c.zoomTo(Matrix4.identity(), 8, const Offset(1500, 100)), c);
      expect(r.getMaxScaleOnAxis(), closeTo(8, 1e-9));
      expectInside(d, r);
    });

    test('no change: every number stays the same', () {
      final a = frame(const Size(1100, 760), out, 1.25);
      final m = a.zoomTo(Matrix4.identity(), 3.7, const Offset(123.4, 55.5));
      expect(a.refit(m, frame(const Size(1100, 760), out, 1.25)), m);
    });

    test('50 changes one by one and back: the same scale, with the center within one physical pixel', () {
      final a = frame(const Size(1100, 760), out, 1.25);
      final m = a.zoomTo(Matrix4.identity(), a.oneToOne! * 2, const Offset(700, 300));
      var cur = m, at = a;
      for (var i = 1; i <= 100; i++) {
        final k = i <= 50 ? i : 100 - i;
        final next = frame(Size(1100 - k * 9.0, 760 - k * 5.0), out, 1.25);
        cur = next.refit(cur, at);
        at = next;
      }
      expect(cur.getMaxScaleOnAxis(), closeTo(m.getMaxScaleOnAxis(), 1e-9));
      expect((cur.getTranslation().x - m.getTranslation().x).abs() * 1.25, lessThan(1));
      expect((cur.getTranslation().y - m.getTranslation().y).abs() * 1.25, lessThan(1));
    });
  });
}
