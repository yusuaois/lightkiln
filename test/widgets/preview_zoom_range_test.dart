// Zoom in the real develop screen. The upper limit is relative to 1:1. When the preview area
// changes, the size of the picture on screen and the point in its center stay. At integer multiples
// of 1:1 it aligns to physical pixels.
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/preview_zoom.dart';
import 'package:lightkiln/retouch/retouch_tool_state.dart';
import 'package:lightkiln/state/providers.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/develop_harness.dart';

void main() {
  final dpr = ui.PlatformDispatcher.instance.views.first.devicePixelRatio;

  PreviewFrame frame(DevelopHarness h) => PreviewFrame(
    viewport: h.rect.size,
    display: h.c.read(hiResDisplaySizeProvider)!,
    output: Size(h.source.width.toDouble(), h.source.height.toDouble()),
    dpr: dpr,
  );
  double ratio(DevelopHarness h) => frame(h).ratioOf(h.zoom)!;

  /// How far the physical coordinates of the picture origin are from integers.
  double offGrid(DevelopHarness h) {
    final o = frame(h).originOnScreen(h.transform, h.rect.topLeft);
    return math.max((o.dx - o.dx.roundToDouble()).abs(), (o.dy - o.dy.roundToDouble()).abs());
  }

  /// The point of the picture seen in the center of the preview area, in output pixels.
  Offset center(DevelopHarness h) {
    final f = frame(h), m = h.transform, s = h.zoom;
    final t = m.getTranslation();
    final v = f.viewport, d = f.display;
    return Offset(
      ((v.width / 2 - t.x) / s - (v.width - d.width) / 2) / d.width * f.output!.width,
      ((v.height / 2 - t.y) / s - (v.height - d.height) / 2) / d.height * f.output!.height,
    );
  }

  /// The transform on screen and the one in the providers are the same.
  void expectPublished(DevelopHarness h) {
    expect(h.c.read(viewportTransformProvider), h.transform);
    expect(h.c.read(zoomScaleProvider), h.zoom);
  }

  /// Writes the controller directly, as the performance scripts do.
  void put(DevelopHarness h, double r, {Offset pan = Offset.zero}) {
    final f = frame(h);
    final m = f.zoomTo(Matrix4.identity(), f.oneToOne! * r, f.viewport.center(pan));
    h.tester.widget<InteractiveViewer>(find.byType(InteractiveViewer)).transformationController!.value = m;
  }

  Future<void> wheel(DevelopHarness h, Offset at, double factor) async {
    final mouse = TestPointer(7, PointerDeviceKind.mouse);
    await h.tester.sendEventToBinding(mouse.hover(at));
    await h.tester.sendEventToBinding(mouse.scroll(Offset(0, -200 * math.log(factor))));
    await h.tester.pump();
  }

  /// Flings: moves by [step] per frame of 16 ms and releases.
  Future<TestGesture> flick(DevelopHarness h, {Offset step = const Offset(-23.3, -11.7), bool up = true}) async {
    final g = await h.tester.startGesture(h.rect.center, kind: PointerDeviceKind.mouse);
    for (var i = 1; i <= 6; i++) {
      await g.moveBy(step, timeStamp: Duration(milliseconds: 16 * i));
      await h.tester.pump(const Duration(milliseconds: 16));
    }
    if (up) await g.up(timeStamp: const Duration(milliseconds: 100));
    return g;
  }

  testWidgets('the upper limit is 800%', (tester) async {
    final h = await DevelopHarness.pump(tester);
    await wheel(h, h.rect.center, 1000);
    expect(ratio(h), closeTo(8, 1e-9));
    expectPublished(h);
    await h.settle();
  });

  for (final (tool, kind) in [
    (DevelopTool.spotRemove, RetouchToolKind.clone),
    (DevelopTool.healing, RetouchToolKind.heal),
  ]) {
    testWidgets('painting with ${kind.name} at 800%: the brush radius is the size on screen divided by the zoom', (tester) async {
      final h = await DevelopHarness.pump(tester);
      h.c.read(developToolProvider.notifier).set(tool);
      put(h, 8);
      await h.settle();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
      await tester.tapAt(h.rect.center + const Offset(90, 60), kind: PointerDeviceKind.mouse);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
      await h.settle();
      final g = await tester.startGesture(h.rect.center, kind: PointerDeviceKind.mouse);
      for (var i = 0; i < 6; i++) {
        await g.moveBy(const Offset(12, 5));
        await tester.pump(const Duration(milliseconds: 16));
      }
      await g.up();
      await h.settle();
      final stroke = (h.c.read(documentProvider).doc!.retouch.layers.single.strokes.single as RetouchStroke).stroke;
      final onScreen = h.c.read(retouchToolProvider).brushOf(kind).radius * frame(h).display.width;
      final pixel = frame(h).display.width * h.zoom / h.source.width;
      expect(stroke.radius * pixel, closeTo(onScreen, 1e-6));
      expect(pixel * dpr, closeTo(8, 1e-9), reason: 'one pixel of the photo covers 8 physical pixels');
      await h.finish();
    });
  }

  testWidgets('the upper limit of a small image is 8 times fit', (tester) async {
    final h = await DevelopHarness.pump(tester, source: const SourceInfo(800, 600));
    await wheel(h, h.rect.center, 1000);
    expect(h.zoom, closeTo(8, 1e-9));
    await h.settle();
  });

  testWidgets('1:1 into full screen and back: still 1:1 with the same point in the center, aligned to physical pixels; the same as before after leaving', (tester) async {
    final h = await DevelopHarness.pump(tester);
    put(h, 1, pan: const Offset(210, 95));
    await h.settle();
    final before = h.transform.clone(), at = center(h);
    h.c.read(fullscreenPreviewProvider.notifier).set(true);
    await h.settle();
    expect(h.rect.size, const Size(1400, 900));
    expect(ratio(h), closeTo(1, 1e-9));
    expect((center(h) - at).distance, lessThan(1), reason: 'rounding moves it by less than one physical pixel');
    expect(offGrid(h), lessThan(1e-6));
    expectPublished(h);
    h.c.read(fullscreenPreviewProvider.notifier).set(false);
    await h.settle();
    expect(ratio(h), closeTo(1, 1e-9));
    expect(offGrid(h), lessThan(1e-6));
    expect((h.transform.getTranslation() - before.getTranslation()).length * dpr, lessThan(1.5));
    expectPublished(h);
  });

  testWidgets('window resized in 50 steps and back: the same widget, the same zoom, and the center within one physical pixel', (tester) async {
    final h = await DevelopHarness.pump(tester);
    put(h, 1, pan: const Offset(150, -40));
    await tester.pump();
    final z = h.zoom, at = center(h);
    for (var i = 1; i <= 100; i++) {
      final k = i <= 50 ? i : 100 - i;
      tester.view.physicalSize = Size(1400 - k * 7.0, 900 - k * 4.0) * tester.view.devicePixelRatio;
      await tester.pump(const Duration(milliseconds: 16));
      expect(ratio(h), closeTo(1, 1e-9), reason: 'step $i');
      expectPublished(h);
    }
    await h.settle();
    expect(h.zoom, closeTo(z, 1e-9));
    expect((center(h) - at).distance, lessThan(1.5), reason: 'at 1:1 one output pixel is exactly one physical pixel');
    expect(offGrid(h), lessThan(1e-6));
  });

  testWidgets('preview area so large that fit exceeds the previous size: fit; smaller again: still the original size', (tester) async {
    final h = await DevelopHarness.pump(tester, size: const Size(1000, 700), source: const SourceInfo(3000, 2000));
    put(h, 1);
    await h.settle();
    final before = h.zoom;
    expect(before, greaterThan(1.05));
    tester.view.physicalSize = const Size(2400, 1700) * tester.view.devicePixelRatio;
    await h.settle();
    expect(h.transform, Matrix4.identity());
    tester.view.physicalSize = const Size(1000, 700) * tester.view.devicePixelRatio;
    await h.settle();
    expect(h.zoom, closeTo(before, 1e-9));
  });

  for (final r in [1.0, 2.0]) {
    testWidgets('fling at ${r * 100}%: aligned once it stops, within one physical pixel of the position without rounding, and not rounded before', (tester) async {
      final h = await DevelopHarness.pump(tester);
      put(h, r);
      await flick(h);
      final released = h.transform.clone();
      await tester.pump(const Duration(milliseconds: 16));
      await tester.pump(const Duration(milliseconds: 32));
      expect((h.transform.getTranslation() - released.getTranslation()).length, greaterThan(5), reason: 'has a fling');
      // Where the fling is in each frame. The last change is the rounding.
      final path = <Matrix4>[h.transform.clone()];
      for (var i = 0; i < 80; i++) {
        await tester.pump(const Duration(milliseconds: 16));
        if (h.transform != path.last) path.add(h.transform.clone());
      }
      expect(path.length, greaterThan(5));
      final last = path[path.length - 2].getTranslation(), end = path.last.getTranslation();
      expect(offGrid(h), lessThan(1e-6), reason: '$r');
      expect((end - last).length * dpr, lessThan(math.sqrt2), reason: '$r');
      expect(ratio(h), closeTo(r, 1e-9));
      expectPublished(h);
      await h.settle();
    });
  }

  testWidgets('fling at 235%: stays where it stops', (tester) async {
    final h = await DevelopHarness.pump(tester);
    put(h, 2.35);
    await flick(h);
    final path = <Matrix4>[h.transform.clone()];
    for (var i = 0; i < 80; i++) {
      await tester.pump(const Duration(milliseconds: 16));
      if (h.transform != path.last) path.add(h.transform.clone());
    }
    final a = path[path.length - 2].getTranslation(), b = path.last.getTranslation();
    final c = path[path.length - 3].getTranslation();
    expect((b - a).length, lessThanOrEqualTo((a - c).length + 1e-9), reason: 'the last step is still the deceleration, without another move');
    expect(offGrid(h), greaterThan(1e-3));
    await h.settle();
  });

  testWidgets('pressed again during the fling: not rounded while pressed, only after the release once it stops', (tester) async {
    final h = await DevelopHarness.pump(tester);
    put(h, 1);
    await flick(h);
    await tester.pump(const Duration(milliseconds: 48));
    final g = await tester.startGesture(h.rect.center, kind: PointerDeviceKind.mouse);
    await g.moveBy(const Offset(7.3, 4.1));
    await tester.pump(const Duration(milliseconds: 16));
    await g.moveBy(const Offset(7.3, 4.1));
    await tester.pump(const Duration(milliseconds: 16));
    final held = h.transform.clone();
    for (var i = 0; i < 40; i++) {
      await tester.pump(const Duration(milliseconds: 16));
      expect(h.transform, held);
    }
    await g.up();
    await h.settle();
    expect(offGrid(h), lessThan(1e-6));
    expect((h.transform.getTranslation() - held.getTranslation()).length * dpr, lessThan(math.sqrt2));
  });

  testWidgets('controller written directly: not rounded', (tester) async {
    final h = await DevelopHarness.pump(tester);
    put(h, 1, pan: const Offset(33.37, 12.21));
    final m = h.transform.clone();
    await h.settle();
    expect(h.transform, m);
  });
}
