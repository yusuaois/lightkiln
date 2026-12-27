// Brush input of the two overlays, with real controls, gesture recognition and DocumentNotifier and
// synthetic pointer events. The overlay is inside an InteractiveViewer as in the preview area: the
// outer layer pans and zooms, and one finger does not pan while a brush is active.
//
// - The first point of a committed stroke is where the pointer landed, and there is one point per
//   event with the time difference of that event. A finger records a pressure of 1, a pen its
//   normalized raw pressure, and the pressure mapping is none.
// - A second finger after the confirmation does not commit half a stroke: it goes on and is
//   complete on release, and the outer layer stays still. Before the confirmation the stroke is
//   dropped and the outer layer zooms.
// - A pointer canceled by the system commits nothing.
// - An overlay that is unmounted midway commits a confirmed stroke with the points it has and drops
//   an unconfirmed one.
// - A pen draws on down without a threshold. Sampling of retouch tools follows the same rules.
// - Clone: a stroke that starts outside the geometry domain begins at its first point inside, and
//   so does its trace. A trace kept after the release goes away with its stroke, for example by an
//   undo.
// - Leaving the app commits the stroke with the points it has, also after a cancel. Later moves of
//   that pointer do not continue it.
//
// local_mask_live_stroke_test.dart covers the picture while painting with the local brush.

import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/geometry_chain.dart';
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:lightkiln/core/geometry/view_transform.dart';
import 'package:lightkiln/core/models/lens_correction_params.dart';
import 'package:lightkiln/core/registry/registry.dart';
import 'package:lightkiln/input/stroke_gestures.dart' show StrokeOwnership;
import 'package:lightkiln/retouch/retouch_overlay.dart';
import 'package:lightkiln/retouch/retouch_tool_state.dart';
import 'package:lightkiln/services/image/source_probe.dart';
import 'package:lightkiln/state/providers.dart';
import 'package:lightkiln/widgets/develop/sections/local/local_mask_overlay.dart';

import 'helpers/temp_dir.dart';

/// Display size of the overlay, in the proportions of the source: display coordinates × 2 = C
/// without geometry.
const _size = Size(400, 300);
const _grid = SourceInfo(800, 600);

const _down = Offset(100, 150);

/// 5 px per move. The drag threshold for touch is 36 without device settings, so the stroke is
/// confirmed at the 8th move (a path of 40).
const _step = Offset(5, 0);

class _ViewerLog {
  int starts = 0;
  double scale = 1;
}

void main() {
  late ProviderContainer c;
  late Directory dir;

  /// Deletes the temp folder at the end of the test, still inside the fake clock zone (see
  /// [deleteTempDirIn]).
  void testWithDir(String description, WidgetTesterCallback body) => testWidgets(description, (tester) async {
    await body(tester);
    await deleteTempDirIn(tester, dir);
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({'sidecar_enabled': false});
    SourceProbe.debugClear();
    SourceProbe.debugOverride = (_) async => _grid;
    dir = Directory.systemTemp.createTempSync('lightkiln_stroke_input_');
    c = ProviderContainer(
      overrides: [
        activeSourceInfoProvider.overrideWith((ref) => ref.watch(activeShotPathProvider) == null ? null : _grid),
      ],
    );
    c.listen(documentProvider, (_, _) {});
    // The expectations below are written for a brush size of 0.03.
    c.read(brushSettingsProvider.notifier).setRadius(0.03);
    addTearDown(() {
      SourceProbe.debugOverride = null;
      try {
        dir.deleteSync(recursive: true);
      } on FileSystemException catch (_) {}
    });
  });

  Future<void> open(WidgetTester tester, EditDocument doc) async {
    await tester.runAsync(() async {
      final path = p.join(dir.path, 'a.jpg');
      File(path).writeAsBytesSync([0, 1, 2, 3]);
      await c.read(shotsNotifierProvider.notifier).addFiles([path]);
    });
    c.read(documentProvider.notifier).applyLoaded(doc);
  }

  EditDocument doc() => c.read(documentProvider).doc!;

  /// The overlay inside an InteractiveViewer. While a brush is active, one finger does not pan and
  /// two still zoom. [show] = false removes the overlay.
  Widget host(Widget overlay, _ViewerLog log, {ValueNotifier<bool>? show}) => UncontrolledProviderScope(
    container: c,
    child: MaterialApp(
      home: Scaffold(
        body: Align(
          alignment: Alignment.topLeft,
          child: SizedBox.fromSize(
            size: _size,
            child: InteractiveViewer(
              maxScale: 8,
              panEnabled: false,
              onInteractionStart: (_) => log.starts++,
              onInteractionUpdate: (d) {
                if (d.pointerCount >= 2) log.scale = d.scale;
              },
              child: show == null
                  ? overlay
                  : ValueListenableBuilder<bool>(
                      valueListenable: show,
                      builder: (_, v, _) => v ? overlay : const SizedBox.expand(),
                    ),
            ),
          ),
        ),
      ),
    ),
  );

  /// Pointer down at timestamp t0, then [moves] moves of [_step], 8 ms apart. Does not release.
  Future<TestGesture> begin(
    WidgetTester tester, {
    int moves = 10,
    PointerDeviceKind kind = PointerDeviceKind.touch,
    int pointer = 1,
    Offset step = _step,
    int t0Ms = 1000,
  }) async {
    final g = await tester.createGesture(kind: kind, pointer: pointer);
    await g.down(_down, timeStamp: Duration(milliseconds: t0Ms));
    await tester.pump();
    for (var i = 1; i <= moves; i++) {
      await g.moveBy(step, timeStamp: Duration(milliseconds: t0Ms + 8 * i));
      await tester.pump(const Duration(milliseconds: 8));
    }
    return g;
  }

  /// Checks that the points of the stroke are exactly first point + i × step (C = display × 2),
  /// with none missing at the start.
  void expectEveryEvent(Stroke s, int moves, {Offset step = _step}) {
    expect(s.points.length, moves + 1, reason: 'one point per event (pointer down and every move)');
    for (var i = 0; i <= moves; i++) {
      expect(s.points.x(i), closeTo((_down.dx + step.dx * i) * 2, 1e-3), reason: 'point $i');
      expect(s.points.y(i), closeTo((_down.dy + step.dy * i) * 2, 1e-3), reason: 'point $i');
    }
    expect(s.points.dt[0], 0);
    expect(s.points.dt.sublist(1), everyElement(8), reason: 'dt comes from the timestamps of the events');
    expect(s.pressure, PressureMapping.none);
  }

  group('local brush', () {
    const localId = NodeId('l_brush');
    final base = EditDocument(
      source: _grid,
      locals: [
        LocalAdjustment(
          id: localId,
          components: const [BrushComponent(id: NodeId('c_brush'))],
          effect: ParamsEffect(LocalParamValues(const {'exposure': 1})),
        ),
      ],
    );

    List<Stroke> strokes() => (doc().localById(localId)!.components.single as BrushComponent).strokes;

    Future<_ViewerLog> pumpOverlay(WidgetTester tester, {ValueNotifier<bool>? show}) async {
      await open(tester, base);
      c.read(selectedLocalIdProvider.notifier).set(localId);
      final log = _ViewerLog();
      await tester.pumpWidget(host(const LocalMaskOverlay(imageDisplaySize: _size), log, show: show));
      return log;
    }

    testWithDir('finger: the first point is where it landed, one point per event, dt from the timestamps, a pressure of 1', (tester) async {
      final log = await pumpOverlay(tester);
      final g = await begin(tester);
      await g.up(timeStamp: const Duration(milliseconds: 1100));
      await tester.pump();
      expect(strokes(), hasLength(1));
      expectEveryEvent(strokes().single, 10);
      expect(strokes().single.points.pressure, everyElement(255));
      expect(strokes().single.radius, closeTo(0.03 * 800, 1e-6));
      expect(log.starts, 0, reason: 'the outer layer did not get this pointer');
      await tester.pump(const Duration(seconds: 1));
    });

    testWithDir('released below the drag threshold: still a stroke with all its points', (tester) async {
      await pumpOverlay(tester);
      // 3 × 5 px = 15 px, less than 36.
      final g = await begin(tester, moves: 3);
      expect(strokes(), isEmpty);
      await g.up(timeStamp: const Duration(milliseconds: 1040));
      await tester.pump();
      expect(strokes(), hasLength(1));
      expectEveryEvent(strokes().single, 3);
      await tester.pump(const Duration(seconds: 1));
    });

    testWithDir('leaving the app commits the stroke with the points it has, also after a cancel, and later moves of that pointer do not continue it', (tester) async {
      addTearDown(() => tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed));
      await pumpOverlay(tester);
      final g = await begin(tester, moves: 10);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pump();
      expect(strokes(), hasLength(1));
      expectEveryEvent(strokes().single, 10);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      for (var i = 0; i < 5; i++) {
        await g.moveBy(_step);
        await tester.pump(const Duration(milliseconds: 8));
      }
      await g.up();
      await tester.pump();
      expect(strokes(), hasLength(1), reason: 'after returning, moves and the release of that pointer do not count');
      expectEveryEvent(strokes().single, 10);
      // The cancel comes first, then the app is left.
      final h = await begin(tester, moves: 6, pointer: 5, t0Ms: 3000);
      await h.cancel();
      await tester.pump(const Duration(milliseconds: 40));
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      await tester.pump();
      expect(strokes(), hasLength(2));
      expectEveryEvent(strokes().last, 6);
      await tester.pump(const Duration(seconds: 1));
    });

    testWithDir('pen: draws on down, records the normalized raw pressure, and the pressure mapping is none', (tester) async {
      final log = await pumpOverlay(tester);
      final g = await tester.createGesture(kind: PointerDeviceKind.stylus, pointer: 3);
      await g.down(_down, timeStamp: const Duration(milliseconds: 500));
      await tester.pump();
      final pressures = [0.2, 0.35, 0.5, 0.75, 1.0];
      for (var i = 0; i < pressures.length; i++) {
        // TestGesture has no pressure, so moves with pressure are sent directly, for the same
        // pointer.
        final at = _down + _step * (i + 1).toDouble();
        await tester.sendEventToBinding(
          PointerMoveEvent(
            pointer: 3,
            kind: PointerDeviceKind.stylus,
            position: at,
            delta: _step,
            pressure: pressures[i],
            pressureMin: 0,
            pressureMax: 1,
            timeStamp: Duration(milliseconds: 500 + 4 * (i + 1)),
          ),
        );
        await tester.pump(const Duration(milliseconds: 4));
      }
      await tester.sendEventToBinding(
        PointerUpEvent(
          pointer: 3,
          kind: PointerDeviceKind.stylus,
          position: _down + _step * 5.0,
          timeStamp: const Duration(milliseconds: 530),
        ),
      );
      await tester.pump();
      final s = strokes().single;
      expect(s.points.length, 6);
      expect(s.points[0], Vec2(_down.dx * 2, _down.dy * 2));
      // TestGesture gives the down event a pressure of 1 in the range [1, 1], a device without
      // pressure → 255. Raw pressure follows.
      expect(s.points.pressure, [255, 51, 89, 128, 191, 255]);
      expect(s.points.dt, [0, 4, 4, 4, 4, 4]);
      expect(s.pressure, PressureMapping.none, reason: 'pressure options are off');
      expect(log.starts, 0);
      await tester.pump(const Duration(seconds: 1));
    });

    testWithDir('a second finger after the confirmation: no half stroke is committed, the stroke goes on and is complete on release', (tester) async {
      final log = await pumpOverlay(tester);
      final g = await begin(tester, moves: 10); // A path of 50 > 36: confirmed.
      final g2 = await tester.startGesture(const Offset(300, 200), kind: PointerDeviceKind.touch, pointer: 2);
      await tester.pump();
      expect(strokes(), isEmpty, reason: 'a second finger does not commit half a stroke');
      await g2.moveBy(const Offset(30, 10));
      await tester.pump();
      // The first finger paints 5 more moves.
      for (var i = 11; i <= 15; i++) {
        await g.moveBy(_step, timeStamp: Duration(milliseconds: 1000 + 8 * i));
        await tester.pump(const Duration(milliseconds: 8));
      }
      await g2.up();
      await tester.pump();
      expect(strokes(), isEmpty);
      await g.up(timeStamp: const Duration(milliseconds: 1200));
      await tester.pump();
      expect(strokes(), hasLength(1));
      expectEveryEvent(strokes().single, 15);
      expect(log.starts, 0, reason: 'other fingers do not pan or zoom the picture while painting');
      await tester.pump(const Duration(seconds: 1));
    });

    testWithDir('a second finger before the confirmation: the stroke is dropped, the outer layer zooms, and the document has no stroke', (tester) async {
      final log = await pumpOverlay(tester);
      final before = c.read(documentProvider).history.length;
      final g = await begin(tester, moves: 2); // A path of 10 < 36: unconfirmed.
      final g2 = await tester.startGesture(const Offset(300, 150), kind: PointerDeviceKind.touch, pointer: 2);
      await tester.pump();
      for (var i = 0; i < 15; i++) {
        await g.moveBy(const Offset(-4, 0));
        await g2.moveBy(const Offset(4, 0));
        await tester.pump(const Duration(milliseconds: 8));
      }
      await g.up();
      await g2.up();
      await tester.pump(const Duration(milliseconds: 400));
      expect(strokes(), isEmpty, reason: 'a pinch leaves no stroke');
      expect(c.read(documentProvider).history.length, before);
      expect(log.starts, 1);
      expect(log.scale, greaterThan(1.3));
      await tester.pump(const Duration(seconds: 1));
    });

    testWithDir('a canceled pointer commits nothing', (tester) async {
      await pumpOverlay(tester);
      final g = await begin(tester, moves: 10);
      await g.cancel();
      await tester.pump();
      expect(strokes(), isEmpty);
      // The next stroke works as usual.
      final h = await begin(tester, moves: 10, pointer: 5, t0Ms: 3000);
      await h.up(timeStamp: const Duration(milliseconds: 3100));
      await tester.pump();
      expect(strokes(), hasLength(1));
      expectEveryEvent(strokes().single, 10);
      await tester.pump(const Duration(seconds: 1));
    });

    testWithDir('overlay unmounted midway: a confirmed stroke is committed with the points up to that moment', (tester) async {
      final show = ValueNotifier(true);
      await pumpOverlay(tester, show: show);
      final before = c.read(documentProvider).history.length;
      final g = await begin(tester, moves: 10);
      expect(strokes(), isEmpty);
      // Another finger switches the tool: the overlay is gone while the finger is still down.
      show.value = false;
      await tester.pump();
      await tester.pump();
      expect(strokes(), hasLength(1), reason: 'what has been painted is not lost');
      expectEveryEvent(strokes().single, 10);
      expect(c.read(documentProvider).history.length, before + 1);
      expect(c.read(documentProvider).inTransaction, isFalse);
      // Later moves and the release go nowhere and add no stroke.
      await g.moveBy(_step);
      await g.up();
      await tester.pump();
      expect(strokes(), hasLength(1));
      await tester.pump(const Duration(seconds: 1));
    });

    testWithDir('overlay unmounted before the confirmation: nothing is committed', (tester) async {
      final show = ValueNotifier(true);
      await pumpOverlay(tester, show: show);
      final g = await begin(tester, moves: 2);
      show.value = false;
      await tester.pump();
      await tester.pump();
      expect(strokes(), isEmpty);
      await g.up();
      await tester.pump(const Duration(seconds: 1));
      expect(strokes(), isEmpty);
    });
  });

  group('clone', () {
    Future<_ViewerLog> pumpOverlay(WidgetTester tester, {ValueNotifier<bool>? show, bool withSource = true}) async {
      await open(tester, const EditDocument(source: _grid));
      if (withSource) c.read(retouchToolProvider.notifier).setSource(const Vec2(600, 120));
      final log = _ViewerLog();
      await tester.pumpWidget(
        host(const RetouchOverlay(imageDisplaySize: _size, tool: RetouchToolKind.clone), log, show: show),
      );
      return log;
    }

    // The preview area draws clone strokes in progress. Without shaders there is no live session
    // here, so it draws the trace of the stroke: a polyline through the points of the sampler in
    // display coordinates. The current stroke comes first, then those kept after the release. They
    // stay here because nothing is rendered, so the document on screen never contains them.
    List<LiveTrace> traces() => c.read(viewportRenderProvider).liveTraces;

    testWithDir('the first point is where the pointer landed, one point per event, dt from the timestamps, and the offset is source − first point', (tester) async {
      final log = await pumpOverlay(tester);
      final g = await begin(tester);
      expect(traces().single.points, hasLength(11));
      expect(traces().single.points.first, _down);
      await g.up(timeStamp: const Duration(milliseconds: 1100));
      await tester.pump();
      final s = doc().retouchStrokes.single;
      expect(s.toolId, 'clone');
      expectEveryEvent(s.stroke, 10);
      expect((s.data as OffsetToolData).offset, const Vec2(600 - 200, 120 - 300));
      expect(log.starts, 0);
      await tester.pump(const Duration(seconds: 1));
    });

    testWithDir('a tap is a stroke with one point', (tester) async {
      await pumpOverlay(tester);
      final g = await tester.createGesture(kind: PointerDeviceKind.touch);
      await g.down(_down);
      await tester.pump(const Duration(milliseconds: 30));
      await g.up();
      await tester.pump();
      final s = doc().retouchStrokes.single;
      expect(s.stroke.points.length, 1);
      expect(s.stroke.points[0], Vec2(_down.dx * 2, _down.dy * 2));
      await tester.pump(const Duration(seconds: 1));
    });

    testWithDir('a second finger after the confirmation: the stroke goes on; before it: dropped, and the outer layer zooms', (tester) async {
      final log = await pumpOverlay(tester);
      final g = await begin(tester, moves: 10);
      final g2 = await tester.startGesture(const Offset(300, 200), kind: PointerDeviceKind.touch, pointer: 2);
      await tester.pump();
      expect(doc().retouchStrokes, isEmpty, reason: 'no half stroke is committed');
      for (var i = 11; i <= 14; i++) {
        await g.moveBy(_step, timeStamp: Duration(milliseconds: 1000 + 8 * i));
        await tester.pump(const Duration(milliseconds: 8));
      }
      await g2.up();
      await g.up(timeStamp: const Duration(milliseconds: 1200));
      await tester.pump();
      expectEveryEvent(doc().retouchStrokes.single.stroke, 14);
      expect(log.starts, 0);
      await tester.pump(const Duration(seconds: 1));

      final kept = traces().length;
      final h = await begin(tester, moves: 2, pointer: 5, t0Ms: 5000);
      expect(traces(), hasLength(kept + 1));
      expect(traces().first.points, hasLength(3));
      final h2 = await tester.startGesture(const Offset(300, 150), kind: PointerDeviceKind.touch, pointer: 6);
      await tester.pump();
      expect(traces(), hasLength(kept), reason: 'a stroke that was given up: the preview area removes its trace');
      for (var i = 0; i < 15; i++) {
        await h.moveBy(const Offset(-4, 0));
        await h2.moveBy(const Offset(4, 0));
        await tester.pump(const Duration(milliseconds: 8));
      }
      await h.up();
      await h2.up();
      await tester.pump(const Duration(milliseconds: 400));
      expect(doc().retouchStrokes, hasLength(1), reason: 'a pinch leaves no stroke');
      expect(log.starts, 1);
      expect(log.scale, greaterThan(1.3));
      await tester.pump(const Duration(seconds: 1));
    });

    testWithDir('a canceled pointer commits nothing; unmounted midway, a confirmed stroke is committed', (tester) async {
      final show = ValueNotifier(true);
      await pumpOverlay(tester, show: show);
      final g = await begin(tester, moves: 10);
      await g.cancel();
      await tester.pump();
      await tester.pump(StrokeOwnership.leaveWait); // A canceled stroke is discarded only after this wait, in case the app is being left.
      expect(doc().retouchStrokes, isEmpty);
      expect(traces(), isEmpty);

      final h = await begin(tester, moves: 10, pointer: 5, t0Ms: 3000);
      show.value = false;
      await tester.pump();
      await tester.pump();
      final s = doc().retouchStrokes.single;
      expectEveryEvent(s.stroke, 10);
      expect((s.data as OffsetToolData).offset, const Vec2(600 - 200, 120 - 300));
      await h.up();
      await tester.pump(const Duration(seconds: 1));
      expect(doc().retouchStrokes, hasLength(1));
    });

    testWithDir('sampling follows the same rules: a tap samples where it is released, and a second finger before the confirmation prevents it', (tester) async {
      final log = await pumpOverlay(tester, withSource: false);
      // Without a source point this samples. Pointer down, a small move below the threshold, then a
      // second finger: given up.
      final g = await begin(tester, moves: 2);
      final g2 = await tester.startGesture(const Offset(300, 150), kind: PointerDeviceKind.touch, pointer: 2);
      await tester.pump();
      await g.up();
      await g2.up();
      await tester.pump(const Duration(milliseconds: 400));
      expect(c.read(retouchToolProvider).source, isNull, reason: 'the first touch of a pinch does not sample');
      expect(doc().retouchStrokes, isEmpty);
      expect(log.starts, greaterThanOrEqualTo(0));

      // A tap samples.
      final t = await tester.createGesture(kind: PointerDeviceKind.touch, pointer: 7);
      await t.down(const Offset(300, 60));
      await tester.pump(const Duration(milliseconds: 30));
      await t.up();
      await tester.pump();
      expect(c.read(retouchToolProvider).source, const Vec2(600, 120));
      expect(doc().retouchStrokes, isEmpty);
      await tester.pump(const Duration(seconds: 1));
    });

    testWithDir('leaving the app commits the stroke with the points it has, also after a cancel, and later moves of that pointer do not continue it', (tester) async {
      addTearDown(() => tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed));
      await pumpOverlay(tester);
      final g = await begin(tester, moves: 10);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pump();
      expect(doc().retouchStrokes, hasLength(1));
      expectEveryEvent(doc().retouchStrokes.single.stroke, 10);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      for (var i = 0; i < 5; i++) {
        await g.moveBy(_step);
        await tester.pump(const Duration(milliseconds: 8));
      }
      await g.up();
      await tester.pump();
      expect(doc().retouchStrokes, hasLength(1), reason: 'after returning, moves and the release of that pointer do not count');
      expectEveryEvent(doc().retouchStrokes.single.stroke, 10);
      final h = await begin(tester, moves: 6, pointer: 5, t0Ms: 3000);
      await h.cancel();
      await tester.pump(const Duration(milliseconds: 40));
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      await tester.pump();
      expect(doc().retouchStrokes, hasLength(2));
      expectEveryEvent(doc().retouchStrokes.last.stroke, 6);
      await tester.pump(const Duration(seconds: 1));
    });

    testWithDir('starting outside the geometry domain (an empty corner under strong barrel correction): the trace begins at the first point inside, and a trace kept after the release goes away with its stroke', (tester) async {
      // Under strong barrel correction the four output corners have no preimage. Moves in from the
      // top left corner along the diagonal.
      const geometry = DocumentGeometry(lens: LensCorrectionParams(distortionEnabled: true, distortionK1: -0.3));
      await open(tester, const EditDocument(source: _grid, geometry: geometry));
      c.read(retouchToolProvider.notifier).setSource(const Vec2(560, 380));
      await tester.pumpWidget(
        host(const RetouchOverlay(imageDisplaySize: _size, tool: RetouchToolKind.clone), _ViewerLog()),
      );
      final chain = doc().chain;
      final view = ViewTransform(outputSize: chain.sizeOf(GeoSpace.output), displaySize: _size);
      bool inside(Offset d) => chain.toCanonical(view.displayToOutput(d)) != null;
      const start = Offset(2, 2), step = Offset(6, 4.5);
      expect(inside(start), isFalse);
      final g = await tester.createGesture(kind: PointerDeviceKind.touch);
      await g.down(start, timeStamp: const Duration(milliseconds: 1000));
      await tester.pump();
      expect(traces(), isEmpty, reason: 'no point inside the domain yet, so no trace');
      Offset? first;
      var kept = 0;
      for (var i = 1; i <= 24; i++) {
        final at = start + step * i.toDouble();
        await g.moveBy(step, timeStamp: Duration(milliseconds: 1000 + 8 * i));
        await tester.pump(const Duration(milliseconds: 8));
        if (inside(at)) {
          first ??= at;
          kept++;
          expect(traces().single.points, hasLength(kept));
          expect(traces().single.points.first, first, reason: 'the trace begins at the first point inside');
        } else {
          expect(traces(), isEmpty);
        }
      }
      expect(first, isNotNull);
      await g.up(timeStamp: const Duration(milliseconds: 1300));
      await tester.pump();
      final s = doc().retouchStrokes.single;
      expect(s.stroke.points.length, kept);
      // Nothing is rendered here, so the document on screen never contains the stroke and its trace
      // stays. It is removed when the stroke leaves the document (undo), found by the id of the
      // stroke. With rendering it is removed once the document on screen contains the stroke, see
      // viewport_live_stroke_test.
      expect(traces().single.points.first, first);
      c.read(documentProvider.notifier).undo();
      await tester.pump();
      expect(doc().retouchStrokes, isEmpty);
      expect(traces(), isEmpty, reason: 'the stroke is no longer in the document, so its trace is gone');
      await tester.pump(const Duration(seconds: 1));
    });
  });
}
