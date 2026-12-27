// A drag belongs to one photo and to one transaction. When the photo changes or an undo happens
// while a slider or a curve point is being dragged, the rest of the drag is not written elsewhere
// and adds no history steps. Uses the real widgets, real gestures and the real DocumentNotifier.
import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/models/rgb_curves.dart';
import 'package:lightkiln/core/models/tone_curve.dart';
import 'package:lightkiln/render/graph/gpu_pacer.dart';
import 'package:lightkiln/services/image/source_probe.dart';
import 'package:lightkiln/state/providers.dart';
import 'package:lightkiln/widgets/develop/sections/light/curve_gesture_utils.dart';
import 'package:lightkiln/widgets/develop/sections/light/curve_overlay.dart';
import 'package:lightkiln/widgets/develop/sections/light/curve_section.dart';
import 'package:lightkiln/widgets/develop/tracked_slider.dart';

import '../helpers/develop_harness.dart';

const _grid = SourceInfo(600, 400);

/// Four points, the third at (0.6, 0.6).
const _four = ToneCurve([Offset2(0, 0), Offset2(0.3, 0.3), Offset2(0.6, 0.6), Offset2(1, 1)]);

void main() {
  late Directory dir;
  late ProviderContainer c;

  setUp(() {
    SharedPreferences.setMockInitialValues({'sidecar_enabled': false});
    SourceProbe.debugClear();
    SourceProbe.debugOverride = (_) async => _grid;
    dir = Directory.systemTemp.createTempSync('lightkiln_drag_ownership_');
    c = ProviderContainer(
      overrides: [
        activeSourceInfoProvider.overrideWith((ref) => ref.watch(activeShotPathProvider) == null ? null : _grid),
      ],
    );
    c.listen(documentProvider, (_, _) {});
    addTearDown(() {
      SourceProbe.debugOverride = null;
      try {
        dir.deleteSync(recursive: true);
      } on FileSystemException catch (_) {}
    });
  });

  DocumentNotifier docs() => c.read(documentProvider.notifier);
  DocumentState st() => c.read(documentProvider);
  RgbCurves curves() => st().doc!.develop.curves;
  bool interacting() => c.read(renderSchedulerProvider).interacting;
  EditDocument docOf(String path) => c.read(shotsNotifierProvider.notifier).shotByPath(path)!.document!;
  void select(String path) => c.read(selectShotProvider)(c.read(shotsNotifierProvider.notifier).shotByPath(path)!);
  EditDocument Function(EditDocument) setCurves(RgbCurves v) =>
      (d) => d.copyWith(develop: d.develop.copyWith(curves: v));

  /// Imports two photos and stays on a. b was changed once, and both keep their history.
  Future<(String, String)> open(WidgetTester tester) async {
    final a = p.join(dir.path, 'a.jpg'), b = p.join(dir.path, 'b.jpg');
    await tester.runAsync(() async {
      await c.read(preserveHistoryProvider.notifier).set(true);
      File(a).writeAsBytesSync([0, 1, 2, 3]);
      File(b).writeAsBytesSync([0, 1, 2, 3]);
      await c.read(shotsNotifierProvider.notifier).addFiles([a, b]);
    });
    select(b);
    docs().apply((d) => d.copyWith(develop: d.develop.copyWith(exposure: -0.5)));
    select(a);
    return (a, b);
  }

  Future<void> show(WidgetTester tester, Widget child) => tester.pumpWidget(
    UncontrolledProviderScope(
      container: c,
      child: MaterialApp(
        home: Scaffold(
          body: Center(child: SizedBox(width: 400, height: 400, child: child)),
        ),
      ),
    ),
  );

  testWidgets('slider: press, change the photo, keep moving, release: the new photo is unchanged and the previous one has one step', (tester) async {
    final (a, b) = await open(tester);
    final docB = docOf(b);
    await show(
      tester,
      Consumer(
        builder: (_, ref, _) => TrackedSlider(
          value: ref.watch(documentProvider.select((s) => s.doc!.develop.exposure)),
          min: -1,
          onChanged: (v) => docs().edit((d) => d.copyWith(develop: d.develop.copyWith(exposure: v))),
        ),
      ),
    );
    final g = await tester.startGesture(tester.getCenter(find.byType(Slider)), kind: PointerDeviceKind.mouse);
    for (var i = 0; i < 4; i++) {
      await g.moveBy(const Offset(15, 0));
      await tester.pump(const Duration(milliseconds: 16));
    }
    final last = st().doc!.develop.exposure;
    expect(last, greaterThan(0));
    select(b);
    for (var i = 0; i < 4; i++) {
      await g.moveBy(const Offset(15, 0));
      await tester.pump(const Duration(milliseconds: 16));
    }
    await g.up();
    await tester.pump();
    expect(identical(st().doc, docB), isTrue);
    expect(st().history, hasLength(2));
    expect(docOf(a).develop.exposure, last);
    select(a);
    expect(st().history, hasLength(2));
    await tester.pump(const Duration(milliseconds: 100));
  });

  for (final (name, overlay) in const [('panel', false), ('overlay', true)]) {
    group('curve ($name)', () {
      /// Lays it out and returns the position of the curve grid on screen.
      Future<Rect> pumpCurve(WidgetTester tester) async {
        final Widget child;
        if (overlay) {
          c.listen(activeOverlayProvider, (_, _) {});
          c.read(activeOverlayProvider.notifier).open(const CurveActiveOverlay());
          child = Consumer(
            builder: (_, ref, _) =>
                ref.watch(activeOverlayProvider) is CurveActiveOverlay ? const CurveOverlay() : const SizedBox.shrink(),
          );
        } else {
          child = const CurveSection();
        }
        await show(tester, child);
        final canvas = find.byWidgetPredicate((w) => w is CustomPaint && w.painter is CurvePainter);
        final box = tester.getRect(canvas);
        // The canvas of the overlay is 6 larger on each side, and that of the panel only 12 higher.
        return overlay ? box.deflate(6) : Rect.fromLTWH(box.left, box.top, box.width, box.height - 12);
      }

      /// Presses at ([x], [y]) of the curve and moves a little until it is recognized as a drag.
      Future<TestGesture> press(WidgetTester tester, Rect grid, double x, double y) async {
        final g = await tester.startGesture(
          grid.topLeft + toScreen(Offset2(x, y), grid.size),
          kind: PointerDeviceKind.mouse,
        );
        await g.moveBy(const Offset(0, -3));
        await tester.pump(const Duration(milliseconds: 40));
        return g;
      }

      Future<void> move(WidgetTester tester, TestGesture g, {int times = 4}) async {
        for (var i = 0; i < times; i++) {
          await g.moveBy(const Offset(0, -4));
          await tester.pump(const Duration(milliseconds: 40));
        }
      }

      /// Releases, waits for the timers of the throttle to run out, and removes the widgets.
      Future<void> release(WidgetTester tester, TestGesture g) async {
        await g.up();
        await tester.pump(const Duration(milliseconds: 100));
        expect(tester.takeException(), isNull);
        expect(interacting(), isFalse);
        expect(st().inTransaction, isFalse);
        await show(tester, const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 1));
      }

      testWidgets('photo changed during the drag: the new photo is unchanged and the previous one has one step', (tester) async {
        final (a, b) = await open(tester);
        final docB = docOf(b);
        docs().apply(setCurves(const RgbCurves(master: _four)));
        final grid = await pumpCurve(tester);
        final g = await press(tester, grid, 0.6, 0.6);
        await move(tester, g);
        expect(interacting(), isTrue);
        final last = curves();
        expect(last, isNot(const RgbCurves(master: _four)));
        // One more move is waiting in the throttle.
        await g.moveBy(const Offset(0, -4));
        select(b);
        await tester.pump(const Duration(milliseconds: 40));
        await move(tester, g);
        await release(tester, g);
        expect(identical(st().doc, docB), isTrue);
        expect(st().history, hasLength(2));
        select(a);
        expect(curves(), last);
        expect(st().history, hasLength(3), reason: 'opened, four points placed, and this one');
      });

      testWidgets('undo during the drag, then more dragging: no more history, and the curve stays as it was after the undo', (tester) async {
        await open(tester);
        docs().apply(setCurves(const RgbCurves(master: _four)));
        final grid = await pumpCurve(tester);
        final g = await press(tester, grid, 0.6, 0.6);
        await move(tester, g);
        docs().undo();
        expect(curves(), const RgbCurves(master: _four));
        final history = st().history.length;
        await tester.pump();
        await move(tester, g);
        // One more step back leaves only the first and the last point.
        docs().undo();
        expect(curves(), RgbCurves.identity);
        await tester.pump();
        await move(tester, g);
        await release(tester, g);
        expect(curves(), RgbCurves.identity);
        expect(st().history, hasLength(history));
      });

      testWidgets('undo back to only two points while dragging the third one: nothing is thrown', (tester) async {
        await open(tester);
        docs().apply(setCurves(const RgbCurves(master: _four)));
        final grid = await pumpCurve(tester);
        final g = await press(tester, grid, 0.6, 0.6);
        docs().jumpTo(0);
        final history = st().history.length;
        await tester.pump();
        await move(tester, g);
        await release(tester, g);
        expect(curves(), RgbCurves.identity);
        expect(st().history, hasLength(history));
      });

      testWidgets('change to a photo without a curve while dragging the third point: nothing is thrown and that photo is unchanged', (tester) async {
        final (_, b) = await open(tester);
        final docB = docOf(b);
        docs().apply(setCurves(const RgbCurves(master: _four)));
        final grid = await pumpCurve(tester);
        final g = await press(tester, grid, 0.6, 0.6);
        await move(tester, g, times: 2);
        select(b);
        await tester.pump();
        await move(tester, g);
        await release(tester, g);
        expect(identical(st().doc, docB), isTrue);
        expect(st().history, hasLength(2));
      });

      testWidgets('channel changed during the drag: the new channel is unchanged and the old one has one step', (tester) async {
        await open(tester);
        docs().apply(setCurves(const RgbCurves(master: _four, red: _four)));
        final grid = await pumpCurve(tester);
        final history = st().history.length;
        final g = await press(tester, grid, 0.6, 0.6);
        await move(tester, g);
        if (overlay) {
          c.read(activeOverlayProvider.notifier).setChannel(1);
        } else {
          await tester.tap(find.text('R'), pointer: 9);
        }
        await tester.pump();
        await move(tester, g);
        await release(tester, g);
        expect(curves().master, isNot(_four));
        expect(curves().red, _four);
        expect(st().history, hasLength(history + 1));
      });

      testWidgets('drag that hits no point: enters no transaction and does not count as an interaction', (tester) async {
        await open(tester);
        final grid = await pumpCurve(tester);
        final g = await press(tester, grid, 0.5, 0.9);
        await move(tester, g);
        expect(st().inTransaction, isFalse);
        expect(interacting(), isFalse);
        final history = st().history.length;
        await release(tester, g);
        expect(st().history, hasLength(history));
      });

      testWidgets('unmounted during the drag: commits once and no longer counts as an interaction', (tester) async {
        await open(tester);
        docs().apply(setCurves(const RgbCurves(master: _four)));
        final grid = await pumpCurve(tester);
        final history = st().history.length;
        final g = await press(tester, grid, 0.6, 0.6);
        await move(tester, g);
        expect(interacting(), isTrue);
        if (overlay) {
          c.read(activeOverlayProvider.notifier).close();
        } else {
          await show(tester, const SizedBox.shrink());
        }
        await tester.pump();
        await tester.pump();
        expect(interacting(), isFalse);
        expect(st().inTransaction, isFalse);
        expect(st().history, hasLength(history + 1));
        await release(tester, g);
        expect(st().history, hasLength(history + 1));
      });
    });
  }

  group('keys do nothing during a drag', () {
    const ctrl = LogicalKeyboardKey.controlLeft;

    Future<bool> key(WidgetTester tester, LogicalKeyboardKey k, {bool withCtrl = false}) async {
      if (withCtrl) await tester.sendKeyDownEvent(ctrl);
      final handled = await tester.sendKeyDownEvent(k);
      await tester.sendKeyUpEvent(k);
      if (withCtrl) await tester.sendKeyUpEvent(ctrl);
      await tester.pump();
      return handled;
    }

    /// The keys for undo, zoom and changing the photo count as handled, and nothing changes.
    Future<void> expectIgnored(DevelopHarness h) async {
      final before = h.c.read(documentProvider), zoom = h.transform.clone();
      expect(await key(h.tester, LogicalKeyboardKey.keyZ, withCtrl: true), isTrue);
      await key(h.tester, LogicalKeyboardKey.digit1, withCtrl: true);
      expect(h.transform, zoom);
      expect(await key(h.tester, LogicalKeyboardKey.arrowDown), isTrue);
      expect(await key(h.tester, LogicalKeyboardKey.arrowUp), isTrue);
      expect(h.c.read(activeShotPathProvider), h.a);
      final now = h.c.read(documentProvider);
      expect((now.path, now.index, now.inTransaction), (before.path, before.index, before.inTransaction));
    }

    /// Everything works again after the release.
    Future<void> expectWorking(DevelopHarness h) async {
      final index = h.c.read(documentProvider).index;
      await key(h.tester, LogicalKeyboardKey.keyZ, withCtrl: true);
      expect(h.c.read(documentProvider).index, index - 1);
      final zoom = h.transform.clone();
      await key(h.tester, LogicalKeyboardKey.digit1, withCtrl: true);
      expect(h.transform, isNot(zoom));
      await key(h.tester, LogicalKeyboardKey.arrowDown);
      expect(h.c.read(activeShotPathProvider), h.b);
    }

    testWidgets('dragging the curve: the GPU backlog limit is the same as without a drag', (tester) async {
      final h = await DevelopHarness.pump(tester);
      h.c.read(documentProvider.notifier).apply(setCurves(const RgbCurves(master: _four)));
      await tester.tap(find.byIcon(Icons.show_chart));
      await h.settle();
      final canvas = find.byWidgetPredicate((w) => w is CustomPaint && w.painter is CurvePainter);
      final box = tester.getRect(canvas);
      final grid = Rect.fromLTWH(box.left, box.top, box.width, box.height - 12);
      final backlog = GpuPacer.backlogMs;
      final g = await tester.startGesture(
        grid.topLeft + toScreen(const Offset2(0.6, 0.6), grid.size),
        kind: PointerDeviceKind.mouse,
      );
      for (var i = 0; i < 4; i++) {
        await g.moveBy(const Offset(0, -4));
        await tester.pump(const Duration(milliseconds: 40));
      }
      expect(GpuPacer.backlogMs, backlog);
      await expectIgnored(h);
      await g.up();
      await tester.pump(const Duration(milliseconds: 100));
      expect(GpuPacer.backlogMs, backlog);
      await expectWorking(h);
      await h.finish();
      // The panel puts the histogram back when it is unmounted, which takes a moment.
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 1));
    });

    testWidgets('dragging a slider', (tester) async {
      final h = await DevelopHarness.pump(tester);
      final g = await tester.startGesture(tester.getCenter(find.byType(Slider).first), kind: PointerDeviceKind.mouse);
      for (var i = 0; i < 4; i++) {
        await g.moveBy(const Offset(8, 0));
        await tester.pump(const Duration(milliseconds: 40));
      }
      await expectIgnored(h);
      await g.up();
      await tester.pump(const Duration(milliseconds: 100));
      await expectWorking(h);
      await h.finish();
    });
  });
}
