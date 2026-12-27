// The zoom readout at the bottom left: appears only when zoomed in, a tap on it returns to fit, and
// a double tap does nothing else.
import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/state/providers.dart';
import 'package:lightkiln/widgets/preview/zoom_readout.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/develop_harness.dart';

void main() {
  final icon = find.byIcon(Icons.fit_screen_outlined);
  const fit = LogicalKeyboardKey.digit0, one = LogicalKeyboardKey.digit1, plus = LogicalKeyboardKey.equal;

  Future<void> ctrl(WidgetTester tester, LogicalKeyboardKey key) async {
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyDownEvent(key);
    await tester.sendKeyUpEvent(key);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump();
  }

  /// The develop screen at 1:1 with the local brush in hand.
  Future<DevelopHarness> withBrush(WidgetTester tester) async {
    final h = await DevelopHarness.pump(tester);
    h.c.read(developToolProvider.notifier).set(DevelopTool.local);
    h.c.read(documentProvider.notifier).apply(
      (d) => d.copyWith(
        locals: [
          LocalAdjustment(
            id: const NodeId('l'),
            components: const [BrushComponent(id: NodeId('c'))],
            effect: ParamsEffect(LocalParamValues(const {'exposure': 1})),
          ),
        ],
      ),
    );
    h.c.read(selectedLocalIdProvider.notifier).set(const NodeId('l'));
    h.c.read(selectedComponentIdProvider.notifier).set(const NodeId('c'));
    await h.settle();
    await ctrl(tester, one);
    await h.settle();
    return h;
  }

  testWidgets('not there at fit; when zoomed in, a percentage relative to 1:1; gone after zooming out', (tester) async {
    final h = await DevelopHarness.pump(tester);
    expect(find.byType(ZoomReadout), findsOneWidget);
    expect(icon, findsNothing);
    expect(tester.getSize(find.byType(ZoomReadout)), Size.zero);
    await ctrl(tester, one);
    expect(find.text('100%'), findsOneWidget);
    await ctrl(tester, plus);
    expect(find.text('150%'), findsOneWidget);
    // The visible part is 8 from the left and the bottom. The tap area is 48 high and touches the
    // corner.
    final block = tester.getRect(find.ancestor(of: icon, matching: find.byType(DecoratedBox)).first);
    expect(block.left - h.rect.left, closeTo(8, 1e-6));
    expect(h.rect.bottom - block.bottom, closeTo(8, 1e-6));
    final touch = tester.getRect(find.byType(ZoomReadout));
    expect(touch.height, 48);
    expect(touch.bottomLeft, h.rect.bottomLeft);
    await ctrl(tester, fit);
    expect(icon, findsNothing);
    await h.settle();
  });

  testWidgets('tap: returns to fit at once, and the readout stays a moment before it goes away', (tester) async {
    final h = await DevelopHarness.pump(tester);
    await ctrl(tester, one);
    final at = tester.getCenter(icon);
    await tester.tapAt(at, kind: PointerDeviceKind.mouse);
    await tester.pump();
    expect(h.transform, Matrix4.identity());
    expect(h.c.read(viewportTransformProvider), Matrix4.identity());
    expect(tester.getCenter(icon), at);
    await tester.pump(ZoomReadout.kLinger - const Duration(milliseconds: 20));
    expect(icon, findsOneWidget);
    await tester.pump(const Duration(milliseconds: 30));
    expect(icon, findsNothing);
    await h.settle();
    expect(h.c.read(fullscreenPreviewProvider), isFalse);
  });

  testWidgets('zoomed in again while it stays: shown as usual, and a tap afterwards resets as usual', (tester) async {
    final h = await DevelopHarness.pump(tester);
    await ctrl(tester, one);
    await tester.tapAt(tester.getCenter(icon));
    await tester.pump();
    await ctrl(tester, plus);
    await ctrl(tester, one);
    expect(find.text('100%'), findsOneWidget);
    await tester.pump(ZoomReadout.kLinger);
    expect(find.text('100%'), findsOneWidget);
    await tester.tapAt(tester.getCenter(icon));
    await tester.pump();
    expect(h.transform, Matrix4.identity());
    await h.settle();
  });

  for (final kind in [PointerDeviceKind.mouse, PointerDeviceKind.touch]) {
    testWidgets('double tap ($kind): the second tap neither enters full screen nor paints; in full screen it does not leave it either', (tester) async {
      Future<void> twice(DevelopHarness h) async {
        final at = tester.getCenter(icon);
        await tester.tapAt(at, kind: kind);
        await tester.pump(const Duration(milliseconds: 100));
        await tester.tapAt(at, kind: kind);
        await h.settle();
        expect(h.transform, Matrix4.identity());
        expect(icon, findsNothing);
      }

      final h = await withBrush(tester);
      final before = h.c.read(documentProvider).doc!;
      await twice(h);
      expect(identical(h.c.read(documentProvider).doc, before), isTrue, reason: 'no strokes');
      h.c.read(developToolProvider.notifier).set(DevelopTool.light);
      await ctrl(tester, one);
      await twice(h);
      expect(h.c.read(fullscreenPreviewProvider), isFalse);
      h.c.read(fullscreenPreviewProvider.notifier).set(true);
      await h.settle();
      await ctrl(tester, one);
      await twice(h);
      expect(h.c.read(fullscreenPreviewProvider), isTrue);
      await h.finish();
    });
  }

  testWidgets('pen mode with a brush in hand: a finger touch right after the pen was used does not count, and does after a pause; a pen tap always counts', (tester) async {
    final h = await withBrush(tester);
    await h.c.read(stylusModeProvider.notifier).set(true);
    await h.settle();
    final m = h.transform.clone();
    final pen = await tester.createGesture(kind: PointerDeviceKind.stylus, pointer: 90);
    addTearDown(pen.removePointer);
    await pen.addPointer(location: h.rect.center);
    await pen.moveBy(const Offset(4, 0));
    await tester.pump();
    await tester.tapAt(tester.getCenter(icon));
    await tester.pump();
    expect(h.transform, m, reason: 'the pen has just moved');
    // The palm is down first, and then the pen comes.
    await tester.pump(const Duration(milliseconds: 400));
    final palm = await tester.startGesture(tester.getCenter(icon), pointer: 91);
    await pen.moveBy(const Offset(4, 0));
    await tester.pump(const Duration(milliseconds: 20));
    await palm.up();
    await tester.pump();
    expect(h.transform, m, reason: 'the pen came while it was down');
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tapAt(tester.getCenter(icon));
    await tester.pump();
    expect(h.transform, Matrix4.identity());
    await h.settle();
    await ctrl(tester, one);
    await pen.moveTo(tester.getCenter(icon));
    await tester.pump();
    await tester.tapAt(tester.getCenter(icon), kind: PointerDeviceKind.stylus);
    await tester.pump();
    expect(h.transform, Matrix4.identity());
    await h.finish();
  });

  testWidgets('not there while cropping', (tester) async {
    final h = await DevelopHarness.pump(tester);
    await ctrl(tester, one);
    expect(icon, findsOneWidget);
    h.c.read(cropEditModeProvider.notifier).set(true);
    await h.settle();
    expect(find.byType(ZoomReadout), findsNothing);
    h.c.read(cropEditModeProvider.notifier).set(false);
    await h.settle();
  });

  testWidgets('during a pinch zoom it is rebuilt with the number and the preview area is not; during a pan it is not rebuilt', (tester) async {
    final h = await DevelopHarness.pump(tester);
    await ctrl(tester, one);
    await h.settle();
    final built = <Type>{};
    debugOnRebuildDirtyWidget = (e, _) => built.add(e.widget.runtimeType);
    addTearDown(() => debugOnRebuildDirtyWidget = null);
    final a = await tester.startGesture(h.rect.center - const Offset(60, 0), pointer: 7);
    final b = await tester.startGesture(h.rect.center + const Offset(60, 0), pointer: 8);
    Future<void> spread(double d) async {
      await a.moveBy(Offset(-d, 0));
      await b.moveBy(Offset(d, 0));
      await tester.pump(const Duration(milliseconds: 16));
    }

    await spread(30);
    await spread(10);
    built.clear();
    final from = h.zoom;
    for (var i = 0; i < 4; i++) {
      await spread(10);
    }
    expect(h.zoom, greaterThan(from * 1.1));
    expect(built, contains(ZoomReadout));
    expect(built.map((t) => '$t'), isNot(anyOf(contains('PreviewZoomView'), contains('PreviewArea'))));
    await a.up();
    await b.up();
    await h.settle();
    final g = await tester.startGesture(h.rect.center, kind: PointerDeviceKind.mouse);
    final t = h.transform.clone();
    for (var i = 0; i < 5; i++) {
      await g.moveBy(const Offset(-12, -8));
      await tester.pump(const Duration(milliseconds: 16));
      if (i == 0) built.clear();
    }
    expect(h.transform, isNot(t));
    expect(built, isNot(contains(ZoomReadout)));
    await g.up();
    await h.settle();
    debugOnRebuildDirtyWidget = null;
  });
}
