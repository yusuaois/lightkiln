// The preview area in pen mode, with the real PreviewZoomView, the real overlay, the real
// DocumentNotifier and synthetic pointer events:
// - Local brush: one finger pans and two fingers zoom without leaving strokes. A pen paints as soon
//   as it touches down, and the mouse paints as usual.
// - A double tap with a finger while zoomed in resets to fit and leaves no dots. With pen mode off
//   it is two dots, and the preview area gets no double tap.
// - Gradient handles: a finger on a handle does not drag it, and a tap on an empty spot does not
//   deselect, since it goes to the preview area. A pen drags the handle and deselects as usual.
// - Retouch tools (clone): a finger tap takes no sample and a drag does not paint. A pen tap
//   samples, and the next contact is a stroke.
// - Palm first: when a pen event arrives after a finger drag or pinch, the transform returns to
//   where it was before the finger, and pan and zoom stop. They resume once all fingers are up and
//   there was no pen event for 300 ms. Nothing of this happens with pen mode off or without a brush
//   tool.
// - When another page is opened with a local adjustment still selected, there is no brush on the
//   picture: the left mouse button and one finger pan, a tap enters full screen, and palms are not
//   handled.

import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:lightkiln/retouch/retouch_overlay.dart';
import 'package:lightkiln/retouch/retouch_tool_state.dart';
import 'package:lightkiln/services/image/source_probe.dart';
import 'package:lightkiln/state/providers.dart';
import 'package:lightkiln/widgets/develop/sections/local/local_mask_overlay.dart';
import 'package:lightkiln/widgets/preview/preview_area.dart';

import '../helpers/temp_dir.dart';

const _grid = SourceInfo(800, 600);

/// The viewport is higher than the picture, which is centered with 50 left above and below. At fit,
/// the screen position (x, y) is the display position (x, y + 50), and C is the display position ×
/// 2.
const _viewport = Size(400, 400);
const _display = Size(400, 300);
const _view = ('view', 'a.jpg', 800.0, 600.0);

const _brushLocal = NodeId('l_brush');
const _gradLocal = NodeId('l_grad');
const _gradComp = NodeId('c_grad');

/// Start of the linear gradient in C: (100, 100) in display coordinates and (100, 150) on screen.
const _gradStart = Vec2(200, 200);
const _gradEnd = Vec2(600, 400);

void main() {
  late ProviderContainer c;
  late Directory dir;

  /// Deletes the temp folder at the end of the test, still inside the fake clock zone (see
  /// [deleteTempDirIn]).
  void testWithDir(String description, WidgetTesterCallback body) => testWidgets(description, (tester) async {
    await body(tester);
    await deleteTempDirIn(tester, dir);
  });
  late int previewTaps;

  setUp(() async {
    SharedPreferences.setMockInitialValues({'sidecar_enabled': false});
    SourceProbe.debugClear();
    SourceProbe.debugOverride = (_) async => _grid;
    dir = Directory.systemTemp.createTempSync('lightkiln_stylus_preview_');
    previewTaps = 0;
    c = ProviderContainer(
      overrides: [
        activeSourceInfoProvider.overrideWith((ref) => ref.watch(activeShotPathProvider) == null ? null : _grid),
      ],
    );
    c.listen(documentProvider, (_, _) {});
    c.read(brushSettingsProvider.notifier).setRadius(0.03);
    addTearDown(() {
      SourceProbe.debugOverride = null;
      try {
        dir.deleteSync(recursive: true);
      } on FileSystemException catch (_) {}
    });
  });

  Future<void> open(WidgetTester tester, {required bool stylus}) async {
    await tester.runAsync(() async {
      final path = p.join(dir.path, 'a.jpg');
      File(path).writeAsBytesSync([0, 1, 2, 3]);
      await c.read(shotsNotifierProvider.notifier).addFiles([path]);
      await c.read(stylusModeProvider.notifier).set(stylus);
    });
    c.read(documentProvider.notifier).applyLoaded(
      EditDocument(
        source: _grid,
        locals: [
          LocalAdjustment(
            id: _brushLocal,
            components: const [BrushComponent(id: NodeId('c_brush'))],
            effect: ParamsEffect(LocalParamValues(const {'exposure': 1})),
          ),
          LocalAdjustment(
            id: _gradLocal,
            components: const [LinearGradientComponent(id: _gradComp, start: _gradStart, end: _gradEnd)],
            effect: ParamsEffect(LocalParamValues(const {'exposure': 1})),
          ),
        ],
      ),
    );
  }

  EditDocument doc() => c.read(documentProvider).doc!;
  List<Stroke> strokes() => (doc().localById(_brushLocal)!.components.single as BrushComponent).strokes;
  LinearGradientComponent grad() => doc().localById(_gradLocal)!.componentById(_gradComp)! as LinearGradientComponent;

  Widget host(Widget overlay) => UncontrolledProviderScope(
    container: c,
    child: MaterialApp(
      home: Scaffold(
        body: Align(
          alignment: Alignment.topLeft,
          child: SizedBox.fromSize(
            size: _viewport,
            child: PreviewZoomView(
              onTapNoZoom: () => previewTaps++,
              viewKey: _view,
              displaySize: _display,
              child: Center(child: SizedBox.fromSize(size: _display, child: overlay)),
            ),
          ),
        ),
      ),
    ),
  );

  Matrix4 controller(WidgetTester tester) =>
      tester.widget<InteractiveViewer>(find.byType(InteractiveViewer)).transformationController!.value;
  double zoom() => c.read(zoomScaleProvider);

  /// Zooms by [factor] with the mouse wheel at [at] (viewport coordinates).
  Future<void> zoomAt(WidgetTester tester, Offset at, double factor) async {
    final pointer = TestPointer(77, PointerDeviceKind.mouse);
    await tester.sendEventToBinding(pointer.hover(at));
    await tester.sendEventToBinding(pointer.scroll(Offset(0, -200 * math.log(factor))));
    await tester.pump();
    await tester.sendEventToBinding(pointer.removePointer());
  }

  Future<void> drag(WidgetTester tester, Offset from, Offset by, PointerDeviceKind kind, int pointer) async {
    final g = await tester.startGesture(from, kind: kind, pointer: pointer);
    await tester.pump();
    for (var i = 0; i < 10; i++) {
      await g.moveBy(by / 10);
      await tester.pump(const Duration(milliseconds: 8));
    }
    await g.up();
    await tester.pump();
  }

  Future<void> tapAt(WidgetTester tester, Offset at, PointerDeviceKind kind, int pointer) async {
    final g = await tester.startGesture(at, kind: kind, pointer: pointer);
    await tester.pump(const Duration(milliseconds: 30));
    await g.up();
    await tester.pump();
  }

  Future<void> doubleTap(WidgetTester tester, Offset at) async {
    await tapAt(tester, at, PointerDeviceKind.touch, 41);
    await tester.pump(const Duration(milliseconds: 60));
    await tapAt(tester, at + const Offset(2, 0), PointerDeviceKind.touch, 42);
    await tester.pump(const Duration(milliseconds: 500));
  }

  testWithDir('local brush in pen mode: one finger pans and two fingers zoom without leaving strokes; a pen paints as soon as it touches down; the mouse paints as usual', (tester) async {
    await open(tester, stylus: true);
    c.read(developToolProvider.notifier).set(DevelopTool.local);
    c.read(selectedLocalIdProvider.notifier).set(_brushLocal);
    await tester.pumpWidget(host(const LocalMaskOverlay(imageDisplaySize: _display)));
    await tester.pump();
    await zoomAt(tester, const Offset(200, 200), 2);
    expect(zoom(), closeTo(2, 1e-6));
    final before = controller(tester).getTranslation();
    await drag(tester, const Offset(200, 200), const Offset(-60, -40), PointerDeviceKind.touch, 1);
    final after = controller(tester).getTranslation();
    // The outer view follows only past the drag threshold, so the pan is shorter than the finger
    // movement by that start.
    expect(after.x, lessThan(before.x - 30), reason: 'one-finger pan');
    expect(after.y, lessThan(before.y - 20));
    expect(strokes(), isEmpty, reason: 'a finger does not draw');

    final a = await tester.startGesture(const Offset(150, 200), kind: PointerDeviceKind.touch, pointer: 2);
    final b = await tester.startGesture(const Offset(250, 200), kind: PointerDeviceKind.touch, pointer: 3);
    await tester.pump();
    for (var i = 0; i < 10; i++) {
      await a.moveBy(const Offset(-5, 0));
      await b.moveBy(const Offset(5, 0));
      await tester.pump(const Duration(milliseconds: 8));
    }
    await a.up();
    await b.up();
    await tester.pump();
    expect(zoom(), greaterThan(2.5), reason: 'two-finger zoom');
    expect(strokes(), isEmpty);

    await drag(tester, const Offset(150, 220), const Offset(50, 0), PointerDeviceKind.stylus, 4);
    expect(strokes(), hasLength(1), reason: 'the pen paints as soon as it touches down');
    expect(strokes().single.points.length, 11, reason: 'one point per event, starting at the pointer down');
    await drag(tester, const Offset(150, 260), const Offset(50, 0), PointerDeviceKind.mouse, 5);
    expect(strokes(), hasLength(2), reason: 'the mouse paints as usual');
    await tester.pump(const Duration(seconds: 1));
  });

  testWithDir('pen mode with a brush tool, double tap with a finger while zoomed in: resets to fit and leaves no dots', (tester) async {
    await open(tester, stylus: true);
    c.read(developToolProvider.notifier).set(DevelopTool.local);
    c.read(selectedLocalIdProvider.notifier).set(_brushLocal);
    await tester.pumpWidget(host(const LocalMaskOverlay(imageDisplaySize: _display)));
    await tester.pump();
    await zoomAt(tester, const Offset(120, 180), 3);
    expect(zoom(), closeTo(3, 1e-6));
    await doubleTap(tester, const Offset(200, 200));
    expect(controller(tester), Matrix4.identity());
    expect(zoom(), 1.0);
    expect(strokes(), isEmpty, reason: 'no point left behind');
    await tester.pump(const Duration(seconds: 1));
  });

  testWithDir('for comparison, pen mode off: a double tap with a finger while zoomed in is two dots (the preview area gets no double tap)', (tester) async {
    await open(tester, stylus: false);
    c.read(developToolProvider.notifier).set(DevelopTool.local);
    c.read(selectedLocalIdProvider.notifier).set(_brushLocal);
    await tester.pumpWidget(host(const LocalMaskOverlay(imageDisplaySize: _display)));
    await tester.pump();
    await zoomAt(tester, const Offset(120, 180), 3);
    await doubleTap(tester, const Offset(200, 200));
    expect(zoom(), closeTo(3, 1e-6));
    expect(strokes(), hasLength(2));
    await tester.pump(const Duration(seconds: 1));
  });

  testWithDir('gradient handles in pen mode: a finger does not drag the handle, and its tap on an empty spot does not deselect; a pen does both as usual', (tester) async {
    await open(tester, stylus: true);
    c.read(developToolProvider.notifier).set(DevelopTool.local);
    c.read(selectedLocalIdProvider.notifier).set(_gradLocal);
    await tester.pumpWidget(host(const LocalMaskOverlay(imageDisplaySize: _display)));
    await tester.pump();
    // A finger presses on the start handle, (100, 150) on screen, and drags.
    await drag(tester, const Offset(100, 150), const Offset(40, 0), PointerDeviceKind.touch, 1);
    await tester.pump(const Duration(milliseconds: 100));
    expect(grad().start, _gradStart, reason: 'a finger does not touch the handle');
    expect(c.read(isUserDraggingSliderProvider), isFalse);
    // A finger taps an empty spot: it does not deselect, nor enter full screen while a brush tool
    // is active.
    await tapAt(tester, const Offset(350, 330), PointerDeviceKind.touch, 2);
    await tester.pump(const Duration(milliseconds: 400));
    expect(c.read(selectedLocalIdProvider), _gradLocal);
    expect(previewTaps, 0);

    // The pen works as usual.
    await drag(tester, const Offset(100, 150), const Offset(40, 0), PointerDeviceKind.stylus, 3);
    await tester.pump(const Duration(milliseconds: 100));
    expect(grad().start.x, closeTo(_gradStart.x + 80, 1e-6), reason: 'the pen drags the handle: +40 in display coordinates is +80 in C');
    expect(grad().start.y, closeTo(_gradStart.y, 1e-6));
    await tapAt(tester, const Offset(350, 330), PointerDeviceKind.stylus, 4);
    await tester.pump(const Duration(milliseconds: 400));
    expect(c.read(selectedLocalIdProvider), isNull, reason: 'a pen tap on an empty spot deselects');
    expect(previewTaps, 0);
    await tester.pump(const Duration(seconds: 1));
  });

  testWithDir('clone in pen mode: a finger tap takes no sample and a drag does not paint; a pen tap samples, and the next contact is a stroke', (tester) async {
    await open(tester, stylus: true);
    c.read(developToolProvider.notifier).set(DevelopTool.spotRemove);
    await tester.pumpWidget(host(const RetouchOverlay(imageDisplaySize: _display, tool: RetouchToolKind.clone)));
    await tester.pump();
    await tapAt(tester, const Offset(300, 110), PointerDeviceKind.touch, 1);
    await tester.pump(const Duration(milliseconds: 400));
    expect(c.read(retouchToolProvider).source, isNull, reason: 'a finger takes no sample');
    expect(previewTaps, 0, reason: 'a finger tap does not enter full screen while a brush tool is active');
    await drag(tester, const Offset(100, 200), const Offset(50, 0), PointerDeviceKind.touch, 2);
    expect(doc().retouchStrokes, isEmpty);

    await tapAt(tester, const Offset(300, 110), PointerDeviceKind.stylus, 3);
    expect(c.read(retouchToolProvider).source, const Vec2(600, 120), reason: 'a pen tap samples (C = display × 2)');
    await drag(tester, const Offset(100, 200), const Offset(50, 0), PointerDeviceKind.stylus, 4);
    expect(doc().retouchStrokes, hasLength(1));
    expect(previewTaps, 0);
    await tester.pump(const Duration(seconds: 1));
  });

  InteractiveViewer viewer(WidgetTester tester) => tester.widget<InteractiveViewer>(find.byType(InteractiveViewer));

  /// The pen hovers at [at] with one hover event.
  Future<TestGesture> hoverPen(WidgetTester tester, Offset at, {int pointer = 60}) async {
    final pen = await tester.createGesture(kind: PointerDeviceKind.stylus, pointer: pointer);
    await pen.addPointer(location: at);
    await pen.moveTo(at + const Offset(1, 0));
    await tester.pump();
    return pen;
  }

  testWithDir('palm first: a pen event returns the transform to before the palm and stops pan and zoom; they resume after the palm is lifted and no pen event came for 300 ms', (tester) async {
    await open(tester, stylus: true);
    c.read(developToolProvider.notifier).set(DevelopTool.local);
    c.read(selectedLocalIdProvider.notifier).set(_brushLocal);
    await tester.pumpWidget(host(const LocalMaskOverlay(imageDisplaySize: _display)));
    await tester.pump();
    await zoomAt(tester, const Offset(200, 200), 2);
    final before = controller(tester).clone();
    // The palm touches down and pans the picture.
    final palm = await tester.startGesture(const Offset(200, 200), kind: PointerDeviceKind.touch, pointer: 1);
    await tester.pump();
    for (var i = 0; i < 10; i++) {
      await palm.moveBy(const Offset(-6, -4));
      await tester.pump(const Duration(milliseconds: 8));
    }
    expect(controller(tester), isNot(before), reason: 'the palm panned the picture');
    // The pen hovers: the transform returns and everything stops.
    final pen = await hoverPen(tester, const Offset(300, 300));
    expect(controller(tester), before, reason: 'returns to before the palm');
    expect(zoom(), closeTo(2, 1e-9));
    expect(viewer(tester).panEnabled, isFalse);
    expect(viewer(tester).scaleEnabled, isFalse);
    for (var i = 0; i < 5; i++) {
      await palm.moveBy(const Offset(-6, -4));
      await tester.pump(const Duration(milliseconds: 8));
    }
    expect(controller(tester), before, reason: 'more movement of the palm does not pan');
    await palm.up();
    await tester.pump(const Duration(milliseconds: 200));
    expect(viewer(tester).panEnabled, isFalse, reason: 'the palm is lifted, but the last pen event was less than 300 ms ago');
    // Another pen event: the 300 ms start over.
    await pen.moveTo(const Offset(305, 300));
    await tester.pump(const Duration(milliseconds: 250));
    expect(viewer(tester).panEnabled, isFalse);
    await tester.pump(const Duration(milliseconds: 60));
    expect(viewer(tester).panEnabled, isTrue, reason: 'palm lifted and no pen event for 300 ms: resumes');
    expect(viewer(tester).scaleEnabled, isTrue);
    // Afterwards a finger pans as usual.
    await drag(tester, const Offset(200, 200), const Offset(-40, -30), PointerDeviceKind.touch, 2);
    expect(controller(tester), isNot(before));
    expect(strokes(), isEmpty, reason: 'neither palm nor finger painted');
    await pen.removePointer();
    await tester.pump(const Duration(seconds: 1));
  });

  testWithDir('two-point palm that zooms, and a pen that touches down at once: the zoom returns and the pen paints a stroke as usual; stays stopped while the palm is down', (tester) async {
    await open(tester, stylus: true);
    c.read(developToolProvider.notifier).set(DevelopTool.local);
    c.read(selectedLocalIdProvider.notifier).set(_brushLocal);
    await tester.pumpWidget(host(const LocalMaskOverlay(imageDisplaySize: _display)));
    await tester.pump();
    final a = await tester.startGesture(const Offset(150, 200), kind: PointerDeviceKind.touch, pointer: 1);
    final b = await tester.startGesture(const Offset(250, 200), kind: PointerDeviceKind.touch, pointer: 2);
    await tester.pump();
    for (var i = 0; i < 10; i++) {
      await a.moveBy(const Offset(-5, 0));
      await b.moveBy(const Offset(5, 0));
      await tester.pump(const Duration(milliseconds: 8));
    }
    expect(zoom(), greaterThan(1.3), reason: 'the palm zoomed the picture');
    await drag(tester, const Offset(120, 220), const Offset(40, 0), PointerDeviceKind.stylus, 3);
    expect(controller(tester), Matrix4.identity(), reason: 'returns to before the two points');
    expect(strokes(), hasLength(1), reason: 'the pen paints as usual');
    // The palm stays down: it does not resume even after a long time.
    await tester.pump(const Duration(seconds: 1));
    expect(viewer(tester).scaleEnabled, isFalse);
    await a.up();
    await b.up();
    await tester.pump(const Duration(milliseconds: 310));
    expect(viewer(tester).scaleEnabled, isTrue);
    await tester.pump(const Duration(seconds: 1));
  });

  testWithDir('palms are not handled with pen mode off or without a brush tool', (tester) async {
    // Pen mode off with the local brush: the pen hovers after a two-finger zoom, and the zoom
    // stays.
    await open(tester, stylus: false);
    c.read(developToolProvider.notifier).set(DevelopTool.local);
    c.read(selectedLocalIdProvider.notifier).set(_brushLocal);
    await tester.pumpWidget(host(const LocalMaskOverlay(imageDisplaySize: _display)));
    await tester.pump();
    final a = await tester.startGesture(const Offset(150, 200), kind: PointerDeviceKind.touch, pointer: 1);
    final b = await tester.startGesture(const Offset(250, 200), kind: PointerDeviceKind.touch, pointer: 2);
    await tester.pump();
    for (var i = 0; i < 10; i++) {
      await a.moveBy(const Offset(-5, 0));
      await b.moveBy(const Offset(5, 0));
      await tester.pump(const Duration(milliseconds: 8));
    }
    final zoomed = controller(tester).clone();
    final pen = await hoverPen(tester, const Offset(300, 300));
    expect(controller(tester), zoomed);
    expect(viewer(tester).scaleEnabled, isTrue);
    await a.up();
    await b.up();
    await pen.removePointer();
    await tester.pump(const Duration(seconds: 1));

    // Pen mode on without a brush tool (no local adjustment selected): the pen hovers after a
    // one-finger pan, and the pan stays.
    await c.read(stylusModeProvider.notifier).set(true);
    c.read(selectedLocalIdProvider.notifier).set(null);
    await tester.pumpWidget(host(const SizedBox.expand()));
    await tester.pump();
    final f = await tester.startGesture(const Offset(200, 200), kind: PointerDeviceKind.touch, pointer: 5);
    await tester.pump();
    for (var i = 0; i < 10; i++) {
      await f.moveBy(const Offset(-6, -4));
      await tester.pump(const Duration(milliseconds: 8));
    }
    final panned = controller(tester).clone();
    final pen2 = await hoverPen(tester, const Offset(300, 300), pointer: 61);
    expect(controller(tester), panned);
    expect(viewer(tester).panEnabled, isTrue);
    await f.up();
    await pen2.removePointer();
    await tester.pump(const Duration(seconds: 1));
  });

  testWithDir('pen mode with a brush tool at fit: a finger tap does not enter full screen, nor does a palm that touches down first and is lifted after the pen hovers', (tester) async {
    await open(tester, stylus: true);
    c.read(developToolProvider.notifier).set(DevelopTool.local);
    c.read(selectedLocalIdProvider.notifier).set(_brushLocal);
    await tester.pumpWidget(host(const LocalMaskOverlay(imageDisplaySize: _display)));
    await tester.pump();
    expect(zoom(), 1.0);
    await tapAt(tester, const Offset(200, 200), PointerDeviceKind.touch, 1);
    await tester.pump(const Duration(milliseconds: 500));
    expect(previewTaps, 0, reason: 'a finger tap does not enter full screen');
    expect(strokes(), isEmpty, reason: 'a finger does not draw');

    // The palm touches down first, the pen hovers, and the palm is lifted before the pen touches
    // down (a light touch).
    final palm = await tester.startGesture(const Offset(220, 220), kind: PointerDeviceKind.touch, pointer: 2);
    await tester.pump(const Duration(milliseconds: 20));
    final pen = await hoverPen(tester, const Offset(300, 300));
    await palm.up();
    await tester.pump(const Duration(milliseconds: 500));
    expect(previewTaps, 0, reason: 'a light touch of the palm does not enter full screen');
    expect(strokes(), isEmpty);
    expect(controller(tester), Matrix4.identity());
    await pen.removePointer();

    // A pen tap is still a dot.
    await tapAt(tester, const Offset(240, 240), PointerDeviceKind.stylus, 3);
    await tester.pump(const Duration(milliseconds: 500));
    expect(previewTaps, 0);
    expect(strokes(), hasLength(1));
    await tester.pump(const Duration(seconds: 1));
  });

  testWithDir('for comparison: a finger tap enters full screen without a brush tool; with pen mode off and a brush tool, a tap is a dot', (tester) async {
    await open(tester, stylus: true);
    await tester.pumpWidget(host(const SizedBox.expand()));
    await tester.pump();
    await tapAt(tester, const Offset(200, 200), PointerDeviceKind.touch, 1);
    await tester.pump(const Duration(milliseconds: 500));
    expect(previewTaps, 1, reason: 'no brush tool: enters full screen');

    await c.read(stylusModeProvider.notifier).set(false);
    c.read(developToolProvider.notifier).set(DevelopTool.local);
    c.read(selectedLocalIdProvider.notifier).set(_brushLocal);
    await tester.pumpWidget(host(const LocalMaskOverlay(imageDisplaySize: _display)));
    await tester.pump();
    await tapAt(tester, const Offset(200, 200), PointerDeviceKind.touch, 2);
    await tester.pump(const Duration(milliseconds: 500));
    expect(previewTaps, 1, reason: 'pen mode off: a tap paints a dot');
    expect(strokes(), hasLength(1));
    await tester.pump(const Duration(seconds: 1));
  });

  group('another page opened after selecting a local adjustment (still selected, no brush on the picture)', () {
    Future<void> at(WidgetTester tester, DevelopTool page, Widget overlay, {required bool stylus}) async {
      await open(tester, stylus: stylus);
      c.read(developToolProvider.notifier).set(page);
      c.read(selectedLocalIdProvider.notifier).set(_brushLocal);
      await tester.pumpWidget(host(overlay));
      await tester.pump();
    }

    for (final stylus in [false, true]) {
      testWithDir('light page, zoomed in, pen mode ${stylus ? 'on' : 'off'}: the left mouse button and one finger both drag the picture', (tester) async {
        await at(tester, DevelopTool.light, const SizedBox.expand(), stylus: stylus);
        await zoomAt(tester, const Offset(200, 200), 2);
        for (final kind in [PointerDeviceKind.mouse, PointerDeviceKind.touch]) {
          final before = controller(tester).getTranslation();
          await drag(tester, const Offset(200, 200), const Offset(-60, -40), kind, 1);
          final after = controller(tester).getTranslation();
          expect(after.x, lessThan(before.x - 30), reason: '$kind');
          expect(after.y, lessThan(before.y - 20), reason: '$kind');
          await tester.pump(const Duration(seconds: 1));
        }
        expect(c.read(selectedLocalIdProvider), _brushLocal, reason: 'still selected');
        expect(strokes(), isEmpty);
      });
    }

    testWithDir('light page, pen mode on, at fit: a finger tap enters full screen', (tester) async {
      await at(tester, DevelopTool.light, const SizedBox.expand(), stylus: true);
      await tapAt(tester, const Offset(200, 200), PointerDeviceKind.touch, 1);
      await tester.pump(const Duration(milliseconds: 500));
      expect(previewTaps, 1);
      await tester.pump(const Duration(seconds: 1));
    });

    testWithDir('light page, pen mode on: palm handling is not registered (the pen hovers after a one-finger pan, and the pan stays)', (tester) async {
      await at(tester, DevelopTool.light, const SizedBox.expand(), stylus: true);
      await zoomAt(tester, const Offset(200, 200), 2);
      final before = controller(tester).clone();
      final f = await tester.startGesture(const Offset(200, 200), kind: PointerDeviceKind.touch, pointer: 5);
      await tester.pump();
      for (var i = 0; i < 10; i++) {
        await f.moveBy(const Offset(-6, -4));
        await tester.pump(const Duration(milliseconds: 8));
      }
      final panned = controller(tester).clone();
      expect(panned, isNot(before));
      final pen = await hoverPen(tester, const Offset(300, 300));
      expect(controller(tester), panned);
      expect(viewer(tester).panEnabled, isTrue);
      await f.up();
      await pen.removePointer();
      await tester.pump(const Duration(seconds: 1));
    });

    testWithDir('pages that paint do not pan: local adjustments, dodge / burn, sponge, history restore, retouch tools; the local adjustments page without a selection and crop editing do', (tester) async {
      await at(tester, DevelopTool.local, const SizedBox.expand(), stylus: false);
      for (final page in DevelopTool.values) {
        c.read(developToolProvider.notifier).set(page);
        await tester.pump();
        final paints = page == DevelopTool.local ||
            page == DevelopTool.dodgeBurn ||
            page == DevelopTool.sponge ||
            page == DevelopTool.historyRestore ||
            RetouchToolKind.ofTool(page) != null;
        expect(viewer(tester).panEnabled, !paints, reason: page.name);
      }
      c.read(developToolProvider.notifier).set(DevelopTool.local);
      c.read(selectedLocalIdProvider.notifier).set(null);
      await tester.pump();
      expect(viewer(tester).panEnabled, isTrue, reason: 'nothing selected');
      c.read(selectedLocalIdProvider.notifier).set(_brushLocal);
      await tester.pump();
      expect(viewer(tester).panEnabled, isFalse);
      c.read(cropEditModeProvider.notifier).set(true);
      await tester.pump();
      expect(viewer(tester).panEnabled, isTrue, reason: 'no brush on the picture while cropping');
      await tester.pump(const Duration(seconds: 1));
    });
  });
}
