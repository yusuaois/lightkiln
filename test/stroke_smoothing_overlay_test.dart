// Brush smoothing in both brush overlays (with a stand-in for the preview area that only records
// calls), its setting and its slider.
//
// Every version sent to the preview area while painting is a prefix of the committed stroke. The
// release catches up to the pointer, and that version is sent before the commit. The strength is
// read once at the pointer down. Strokes given up or canceled are not committed. After an unmount
// or a tool change the stroke is committed as far as it was painted. Leaving the app catches up
// too. The offset of clone is fixed by the pointer down. When the tip lags behind, a line connects
// it to the cursor, and the sample point of clone follows the tip.
//
// Document without geometry: display coordinates × 2 = C coordinates.

import 'dart:io';

import 'package:flutter/foundation.dart' show debugDefaultTargetPlatformOverride;
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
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
import 'package:lightkiln/retouch/retouch_overlay.dart';
import 'package:lightkiln/retouch/retouch_section.dart';
import 'package:lightkiln/retouch/retouch_tool_state.dart';
import 'package:lightkiln/services/image/source_probe.dart';
import 'package:lightkiln/state/providers.dart';
import 'package:lightkiln/widgets/develop/sections/local/history_restore_section.dart';
import 'package:lightkiln/widgets/develop/sections/local/local_controls.dart';
import 'package:lightkiln/widgets/develop/sections/local/local_mask_overlay.dart';
import 'package:lightkiln/widgets/develop/sections/local/local_section.dart';
import 'package:lightkiln/widgets/develop/sections/local/preset_brush_section.dart';
import 'package:lightkiln/widgets/develop/sections/shared.dart';
import 'package:lightkiln/widgets/preview/brush_cursor.dart';

import 'helpers/fake_viewport.dart';
import 'helpers/roboto.dart';
import 'helpers/translations.dart';

const _size = Size(400, 300);
const _grid = SourceInfo(800, 600);
const _localId = NodeId('l_brush');
const _key = 'strokeSmoothing';

/// Where the stroke is painted.
enum _Brush { local, restore, clone, spotHeal }

void main() {
  group('overlay', () {
    late ProviderContainer c;
    late Directory dir;
    late FakeViewport vp;
    var clock = 1000;

    setUp(() async {
      SharedPreferences.setMockInitialValues({'sidecar_enabled': false});
      SourceProbe.debugClear();
      SourceProbe.debugOverride = (_) async => _grid;
      dir = Directory.systemTemp.createTempSync('lightkiln_smoothing_');
      c = ProviderContainer(
        overrides: [
          activeSourceInfoProvider.overrideWith((ref) => ref.watch(activeShotPathProvider) == null ? null : _grid),
          viewportRenderProvider.overrideWith(FakeViewport.new),
        ],
      );
      c.listen(documentProvider, (_, _) {});
      c.read(brushSettingsProvider.notifier).setRadius(0.03);
      vp = FakeViewport.of(c)..docNow = () => c.read(documentProvider).doc;
      addTearDown(() {
        SourceProbe.debugOverride = null;
        try {
          dir.deleteSync(recursive: true);
        } on FileSystemException catch (_) {}
      });
    });

    EditDocument doc() => c.read(documentProvider).doc!;

    /// All strokes in the document in painting order (only one kind is painted).
    List<Stroke> strokes() => [
      for (final l in doc().locals)
        for (final b in l.components.whereType<BrushComponent>()) ...b.strokes,
      for (final s in doc().retouchStrokes) s.stroke,
    ];

    Future<void> strength(double v) async {
      final n = c.read(strokeSmoothingProvider.notifier);
      await n.loaded;
      await n.set(v);
    }

    Widget host(Widget overlay) => UncontrolledProviderScope(
      container: c,
      child: MaterialApp(
        home: Scaffold(
          body: Align(
            alignment: Alignment.topLeft,
            child: SizedBox(
              width: 400,
              height: 300,
              child: InteractiveViewer(maxScale: 8, panEnabled: false, child: overlay),
            ),
          ),
        ),
      ),
    );

    Future<void> open(WidgetTester tester, _Brush brush, {DocumentGeometry? geometry}) async {
      await tester.runAsync(() async {
        final path = p.join(dir.path, 'a.jpg');
        File(path).writeAsBytesSync([0, 1, 2, 3]);
        await c.read(shotsNotifierProvider.notifier).addFiles([path]);
      });
      c.read(documentProvider.notifier).applyLoaded(
        EditDocument(
          source: _grid,
          geometry: geometry ?? const DocumentGeometry(),
          locals: [
            if (brush == _Brush.local)
              LocalAdjustment(
                id: _localId,
                components: const [BrushComponent(id: NodeId('c_brush'))],
                effect: ParamsEffect(LocalParamValues(const {'exposure': 1})),
              ),
          ],
        ),
      );
      switch (brush) {
        case _Brush.local:
          c.read(selectedLocalIdProvider.notifier).set(_localId);
        case _Brush.restore:
          c.read(developToolProvider.notifier).set(DevelopTool.historyRestore);
          c.read(historyPanelProvider.notifier).selectBrushSource(0);
        case _Brush.clone:
          c.read(retouchToolProvider.notifier).setSource(const Vec2(600, 120));
        case _Brush.spotHeal:
      }
      await tester.pumpWidget(
        host(switch (brush) {
          _Brush.local => const LocalMaskOverlay(imageDisplaySize: _size),
          _Brush.restore => LocalMaskOverlay(
            imageDisplaySize: _size,
            presetPlacement: (read) => presetStrokePlacement(read, PresetBrush.restore),
            isPresetItem: (l) => isPresetLocal(l, PresetBrush.restore),
          ),
          _Brush.clone => const RetouchOverlay(imageDisplaySize: _size, tool: RetouchToolKind.clone),
          _Brush.spotHeal => const RetouchOverlay(imageDisplaySize: _size, tool: RetouchToolKind.spotHeal),
        }),
      );
      await tester.pump();
    }

    const down = Offset(100, 150);

    /// The cursor in the painter: position, circle, line to the tip, sample point.
    ({Offset? cursor, BrushTip? tip, Offset? leash, Offset? source, BrushTip? sourceTip}) cursorOf(WidgetTester tester) {
      for (final w in tester.widgetList<CustomPaint>(find.byType(CustomPaint))) {
        switch (w.painter) {
          case final LocalMaskOverlayPainter p:
            return (cursor: p.cursor, tip: p.tip, leash: p.leash, source: null, sourceTip: null);
          case final RetouchOverlayPainter p:
            return (cursor: p.cursor, tip: p.tip, leash: p.leash, source: p.source, sourceTip: p.sourceTip);
        }
      }
      fail('no painter draws a cursor');
    }

    /// Goes down, then moves to the next position of [path] every [stepMs] milliseconds, without a
    /// release. Returns the last position.
    Future<Offset> drag(
      WidgetTester tester,
      List<Offset> path, {
      int pointer = 3,
      PointerDeviceKind kind = PointerDeviceKind.stylus,
      int stepMs = 8,
    }) async {
      for (final (i, at) in path.indexed) {
        final t = Duration(milliseconds: clock += stepMs);
        await tester.sendEventToBinding(
          i == 0
              ? PointerDownEvent(
                  pointer: pointer, kind: kind, position: at, pressure: 0.5, pressureMin: 0, pressureMax: 1, timeStamp: t)
              : PointerMoveEvent(
                  pointer: pointer,
                  kind: kind,
                  position: at,
                  delta: at - path[i - 1],
                  pressure: 0.5,
                  pressureMin: 0,
                  pressureMax: 1,
                  timeStamp: t,
                ),
        );
        await tester.pump(const Duration(milliseconds: 8));
      }
      return path.last;
    }

    Future<void> up(WidgetTester tester, Offset at, {int pointer = 3, PointerDeviceKind kind = PointerDeviceKind.stylus}) async {
      await tester.sendEventToBinding(
        PointerUpEvent(pointer: pointer, kind: kind, position: at, timeStamp: Duration(milliseconds: clock += 8)),
      );
      await tester.pump();
      await tester.pump();
    }

    /// [n] events from [from], each moving by [step].
    List<Offset> line(int n, {Offset from = down, Offset step = const Offset(12, 4)}) => [
      for (var i = 0; i < n; i++) from + step * i.toDouble(),
    ];

    void expectAt(Vec2 got, Offset display) {
      expect(got.x, closeTo(display.dx * 2, 0.001));
      expect(got.y, closeTo(display.dy * 2, 0.001));
    }

    for (final brush in _Brush.values) {
      testWidgets('strength 50 (${brush.name}): every version sent is a prefix of the committed stroke; the release catches up to the pointer, sent to the preview area before the commit', (tester) async {
        await open(tester, brush);
        await strength(0.5);
        final path = line(8);
        final end = await drag(tester, path);
        final live = vp.strokes.single;
        expect(live.updates, hasLength(8));
        expect(live.updates.last.points, hasLength(8));
        // 12.6 px and 8 ms per step: the tip lags behind by less than 15 px.
        final tip = live.displays.last!.last;
        expect((tip - end).distance, inExclusiveRange(8, 15.001));
        vp.log.clear();
        await up(tester, end);
        final s = strokes().single;
        expect(s.points, hasLength(9));
        expectAt(s.points[0], down);
        expectAt(s.points[8], end);
        expect(s.points.dt.last, 8);
        expect(vp.log.where((e) => !e.startsWith('arm')), ['update', 'commit']);
        expect(live.updates, hasLength(9));
        for (final (i, u) in live.updates.indexed) {
          final n = u.points.length;
          expect(n, i + 1);
          expect(u.points.xy, s.points.xy.sublist(0, 2 * n));
          expect(u.points.pressure, s.points.pressure.sublist(0, n));
          expect(live.displays[i], hasLength(n));
        }
        expect(live.displays.last!.last, end);
        expect(live.committed!.points.xy, s.points.xy);
        await tester.pump(const Duration(seconds: 1));
      });
    }

    testWidgets('the first stroke after startup uses the stored strength', (tester) async {
      SharedPreferences.setMockInitialValues({'sidecar_enabled': false, 'stroke_smoothing': 0.5});
      await tester.runAsync(() => loadSettings(c));
      await open(tester, _Brush.local);
      const mouse = PointerDeviceKind.mouse;
      final end = await drag(tester, line(8), kind: mouse);
      await up(tester, end, kind: mouse);
      expect(strokes().single.points, hasLength(9));
      await tester.pump(const Duration(seconds: 1));
    });

    testWidgets('for the same positions, painted more slowly, the tip is closer to the pointer', (tester) async {
      await open(tester, _Brush.local);
      await strength(0.5);
      // The path is short, so neither stroke reaches the limit of the lag.
      final path = line(8, step: const Offset(2, 0));
      Future<double> lag(int stepMs) async {
        final end = await drag(tester, path, stepMs: stepMs);
        final d = (vp.strokes.last.displays.last!.last - end).distance;
        await up(tester, end);
        return d;
      }

      final fast = await lag(8), slow = await lag(40);
      expect(fast, inExclusiveRange(9, 13));
      expect(slow, inExclusiveRange(4, 7));
      await tester.pump(const Duration(seconds: 1));
    });

    testWidgets('the strength changes in the middle of a stroke: this stroke is unaffected, the next one uses it', (tester) async {
      await open(tester, _Brush.local);
      await strength(0.5);
      final path = line(10);
      await drag(tester, path);
      await up(tester, path.last);
      final whole = strokes().single;

      await drag(tester, path.sublist(0, 5));
      await strength(0);
      // Finish the stroke.
      for (final at in path.sublist(5)) {
        await tester.sendEventToBinding(
          PointerMoveEvent(
            pointer: 3,
            kind: PointerDeviceKind.stylus,
            position: at,
            delta: const Offset(12, 4),
            pressure: 0.5,
            pressureMin: 0,
            pressureMax: 1,
            timeStamp: Duration(milliseconds: clock += 8),
          ),
        );
        await tester.pump(const Duration(milliseconds: 8));
      }
      await up(tester, path.last);
      expect(strokes()[1].points.xy, whole.points.xy);

      await drag(tester, path);
      await up(tester, path.last);
      final off = strokes()[2];
      expect(off.points, hasLength(10));
      for (final (i, at) in path.indexed) {
        expectAt(off.points[i], at);
      }
      await tester.pump(const Duration(seconds: 1));
    });

    testWidgets('zoomed in 4×: the lag is measured in screen distance', (tester) async {
      await open(tester, _Brush.local);
      await strength(0.5);
      c.read(zoomScaleProvider.notifier).set(4);
      await tester.pump();
      // Steps of 20 in local coordinates, far above the limit, so the tip lags by exactly 15 ÷ 4.
      final end = await drag(tester, line(6, step: const Offset(20, 0)));
      final tip = vp.strokes.single.displays.last!.last;
      expect((tip - end).distance, closeTo(15 / 4, 0.001));
      await up(tester, end);
      await tester.pump(const Duration(seconds: 1));
    });

    for (final brush in [_Brush.local, _Brush.clone]) {
      testWidgets('second finger before confirmation, or pointer canceled (${brush.name}): not committed', (tester) async {
        await open(tester, brush);
        await strength(0.5);
        const touch = PointerDeviceKind.touch;
        await drag(tester, line(3, step: const Offset(2, 0)), kind: touch);
        await drag(tester, const [Offset(250, 200)], pointer: 4, kind: touch);
        expect(vp.log, contains('cancel'));
        await up(tester, const Offset(250, 200), pointer: 4, kind: touch);
        await up(tester, down, kind: touch);
        expect(strokes(), isEmpty);

        vp.log.clear();
        await drag(tester, line(6), pointer: 5);
        await tester.sendEventToBinding(
          PointerCancelEvent(pointer: 5, kind: PointerDeviceKind.stylus, timeStamp: Duration(milliseconds: clock += 8)),
        );
        await tester.pump(const Duration(milliseconds: 200));
        expect(vp.log, contains('cancel'));
        expect(strokes(), isEmpty);
        await tester.pump(const Duration(seconds: 1));
      });

      testWidgets('unmounted in the middle of a stroke (${brush.name}): committed as far as painted, without catching up', (tester) async {
        await open(tester, brush);
        await strength(0.5);
        await drag(tester, line(6));
        final shown = vp.strokes.single.updates.last;
        await tester.pumpWidget(host(const SizedBox.expand()));
        await tester.pump();
        expect(strokes().single.points.xy, shown.points.xy);
        await tester.pump(const Duration(seconds: 1));
      });

      testWidgets('leaving the app in the middle of a stroke (${brush.name}): committed, catching up to the last event', (tester) async {
        addTearDown(() => tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed));
        await open(tester, brush);
        await strength(0.5);
        final end = await drag(tester, line(6));
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
        await tester.pump();
        final s = strokes().single;
        expect(s.points, hasLength(7));
        expectAt(s.points[6], end);
        await tester.pump(const Duration(seconds: 1));
      });
    }

    testWidgets('retouch tool changed in the middle of a stroke: committed as far as painted, without catching up', (tester) async {
      await open(tester, _Brush.clone);
      await strength(0.5);
      await drag(tester, line(6));
      final shown = vp.strokes.single.updates.last;
      await tester.pumpWidget(host(const RetouchOverlay(imageDisplaySize: _size, tool: RetouchToolKind.spotHeal)));
      await tester.pump();
      expect(doc().retouchStrokes.single.toolId, 'clone');
      expect(strokes().single.points.xy, shown.points.xy);
      await tester.pump(const Duration(seconds: 1));
    });

    testWidgets('the offset of clone is fixed by the pointer down, as without smoothing', (tester) async {
      await open(tester, _Brush.clone);
      await strength(0.5);
      final path = line(6);
      await drag(tester, path);
      await up(tester, path.last);
      expect((doc().retouchStrokes.single.data as OffsetToolData).offset, const Vec2(600 - 200, 120 - 300));
      expect(c.read(retouchToolProvider).alignedOffset, const Vec2(600 - 200, 120 - 300));
      await tester.pump(const Duration(seconds: 1));
    });

    testWidgets('pointer down in a corner without a preimage, then dragged in: starts at the first event with a preimage', (tester) async {
      const geometry = DocumentGeometry(lens: LensCorrectionParams(distortionEnabled: true, distortionK1: -0.3));
      await open(tester, _Brush.clone, geometry: geometry);
      await strength(0.5);
      final chain = doc().chain;
      final view = ViewTransform(outputSize: chain.sizeOf(GeoSpace.output), displaySize: _size);
      Vec2? toC(Offset d) => chain.toCanonical(view.displayToOutput(d));
      final path = line(24, from: const Offset(2, 2), step: const Offset(6, 4.5));
      expect(toC(path.first), isNull);
      await drag(tester, path);
      await up(tester, path.last);
      final first = path.firstWhere((d) => toC(d) != null);
      final live = vp.strokes.single;
      expect(live.displays.first, [first]);
      final s = doc().retouchStrokes.single;
      final c0 = toC(first)!;
      expect(s.stroke.points[0].x, closeTo(c0.x, 0.001));
      expect(s.stroke.points[0].y, closeTo(c0.y, 0.001));
      final o = (s.data as OffsetToolData).offset;
      expect(o.x, closeTo(600 - c0.x, 0.001));
      expect(o.y, closeTo(120 - c0.y, 0.001));
      expect(live.displays.last!.last, path.last);
      await tester.pump(const Duration(seconds: 1));
    });

    for (final brush in [_Brush.local, _Brush.clone]) {
      testWidgets('line between cursor and tip (${brush.name}): only when the lag exceeds 2 screen pixels, from the circle center to the last point; none after the release or after giving up', (tester) async {
        await open(tester, brush);
        // None without smoothing.
        final path = line(6);
        await drag(tester, path);
        expect(cursorOf(tester).tip, isNotNull);
        expect(cursorOf(tester).leash, isNull);
        await up(tester, path.last);

        await strength(0.5);
        for (final kind in [PointerDeviceKind.stylus, PointerDeviceKind.touch]) {
          await drag(tester, path, kind: kind);
          final at = cursorOf(tester);
          expect(at.cursor, path.last);
          expect(at.tip!.at, path.last);
          expect(at.leash, vp.strokes.last.displays.last!.last);
          expect(at.leash, isNot(path.last));
          await up(tester, path.last, kind: kind);
          expect(cursorOf(tester).leash, isNull);
        }

        // Equal timestamps: the tip stays, so the lag is as far as the pointer moves.
        for (final zoom in [1.0, 4.0]) {
          c.read(zoomScaleProvider.notifier).set(zoom);
          await tester.pump();
          for (final (away, shown) in [(1.9, false), (2.1, true)]) {
            final to = down + Offset(away / zoom, 0);
            await drag(tester, [down, to], stepMs: 0);
            expect(cursorOf(tester).leash, shown ? down : null, reason: 'zoom $zoom, lag $away');
            await up(tester, to);
          }
        }
        c.read(zoomScaleProvider.notifier).set(1);
        await tester.pump();

        // Given up before confirmation.
        const touch = PointerDeviceKind.touch;
        await drag(tester, [down, down + const Offset(6, 0)], stepMs: 0, kind: touch);
        expect(cursorOf(tester).leash, down);
        await drag(tester, const [Offset(250, 200)], pointer: 4, kind: touch);
        expect(cursorOf(tester).leash, isNull);
        await up(tester, const Offset(250, 200), pointer: 4, kind: touch);
        await up(tester, down, kind: touch);
        await tester.pump(const Duration(seconds: 1));
      });

      testWidgets('no line while the pointer down on Windows is held back and there are no points (${brush.name})', (tester) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.windows;
        try {
          await open(tester, brush);
          await strength(0.5);
          await drag(tester, const [down]);
          expect(cursorOf(tester).tip, isNotNull);
          expect(cursorOf(tester).leash, isNull);
          await up(tester, down);
          expect(strokes().single.points, hasLength(1));
          await tester.pump(const Duration(seconds: 1));
        } finally {
          debugDefaultTargetPlatformOverride = null;
        }
      });

      testWidgets('the cursor moves to a place without a preimage (${brush.name}): neither circle nor line is drawn', (tester) async {
        const geometry = DocumentGeometry(lens: LensCorrectionParams(distortionEnabled: true, distortionK1: -0.3));
        await open(tester, brush, geometry: geometry);
        await strength(0.5);
        final path = line(24, from: const Offset(2, 2), step: const Offset(6, 4.5)).reversed.toList();
        await drag(tester, path.sublist(0, 10));
        expect(cursorOf(tester).leash, isNotNull);
        await up(tester, path[9]);
        await drag(tester, path);
        expect(cursorOf(tester).cursor, path.last);
        expect(cursorOf(tester).tip, isNull);
        expect(cursorOf(tester).leash, isNull);
        await up(tester, path.last);
        await tester.pump(const Duration(seconds: 1));
      });
    }

    testWidgets('while painting with clone the sample point is at tip + offset, without smoothing at cursor + offset', (tester) async {
      await open(tester, _Brush.clone);
      // Sample point (600, 120), pointer down (200, 300) in C: the offset is half of that in
      // display coordinates.
      const offset = Offset(200, -90);
      void expectSource(Offset want) {
        final at = cursorOf(tester);
        expect((at.source! - want).distance, lessThan(0.001));
        expect((at.sourceTip!.at - want).distance, lessThan(0.001));
      }

      final path = line(6);
      await drag(tester, path);
      expectSource(path.last + offset);
      await up(tester, path.last);
      await strength(0.5);
      await drag(tester, path);
      final leash = cursorOf(tester).leash!;
      expect((leash - path.last).distance, greaterThan(8));
      expectSource(leash + offset);
      await up(tester, path.last);
      await tester.pump(const Duration(seconds: 1));
    });

    testWidgets('while painting with clone the pointer moves to a place without a preimage: the circle at the sample point keeps its shape under lens correction', (tester) async {
      const geometry = DocumentGeometry(lens: LensCorrectionParams(distortionEnabled: true, distortionK1: -0.3));
      await open(tester, _Brush.clone, geometry: geometry);
      c.read(retouchToolProvider.notifier).setSource(const Vec2(560, 420));
      await strength(0.5);
      final path = line(24, from: const Offset(2, 2), step: const Offset(6, 4.5)).reversed.toList();
      await drag(tester, path);
      final at = cursorOf(tester);
      expect(at.tip, isNull, reason: 'no preimage at the cursor');
      expect(at.source, isNotNull);
      expect(at.sourceTip!.outer, isNotNull);
      await up(tester, path.last);
      await tester.pump(const Duration(seconds: 1));
    });
  });

  group('settings', () {
    Future<double> loaded(ProviderContainer c) async {
      await c.read(strokeSmoothingProvider.notifier).loaded;
      return c.read(strokeSmoothingProvider);
    }

    ProviderContainer fresh() {
      final c = ProviderContainer();
      addTearDown(c.dispose);
      return c;
    }

    test('default 0; stored and read back the same; rounded to 0.01; out of range is clamped, and non-finite counts as 0', () async {
      SharedPreferences.setMockInitialValues({});
      final c = fresh();
      expect(await loaded(c), 0);
      final n = c.read(strokeSmoothingProvider.notifier);
      await n.set(0.4567);
      expect(c.read(strokeSmoothingProvider), 0.46);
      expect((await SharedPreferences.getInstance()).getDouble('stroke_smoothing'), 0.46);
      expect(await loaded(fresh()), 0.46);
      await n.set(3);
      expect(c.read(strokeSmoothingProvider), 1);
      await n.set(-1);
      expect(c.read(strokeSmoothingProvider), 0);
      await n.set(0.5);
      await n.set(double.nan);
      expect(c.read(strokeSmoothingProvider), 0);

      for (final (bad, want) in [(double.nan, 0.0), (double.infinity, 0.0), (-2.0, 0.0), (7.0, 1.0), (0.333, 0.33)]) {
        SharedPreferences.setMockInitialValues({'stroke_smoothing': bad});
        expect(await loaded(fresh()), want, reason: '$bad');
      }
    });

    test('a change made before it is read is not overwritten by the old value', () async {
      SharedPreferences.setMockInitialValues({'stroke_smoothing': 0.8});
      final c = fresh();
      final n = c.read(strokeSmoothingProvider.notifier);
      final saving = n.set(0.2);
      await n.loaded;
      await saving;
      expect(c.read(strokeSmoothingProvider), 0.2);
    });
  });

  group('slider', () {
    Widget panel(ProviderContainer c, Widget child, {double width = 400}) => UncontrolledProviderScope(
      container: c,
      child: MaterialApp(
        home: Scaffold(
          body: Align(
            alignment: Alignment.topLeft,
            child: SizedBox(width: width, child: SingleChildScrollView(child: child)),
          ),
        ),
      ),
    );

    testWidgets('the panels of the local brush and of all four retouch tools have it and change the same value, also when no pen was ever used', (tester) async {
      SharedPreferences.setMockInitialValues({});
      final c = ProviderContainer();
      addTearDown(c.dispose);
      await tester.pumpWidget(panel(c, const BrushStrokeSettings()));
      await tester.pump();
      final mini = find.widgetWithText(MiniSlider, _key);
      expect(mini, findsOneWidget);
      expect(tester.getTopLeft(mini).dy, greaterThan(tester.getTopLeft(find.widgetWithText(MiniSlider, 'localBrushFlow')).dy));
      expect(tester.widget<MiniSlider>(mini).value, 0);
      tester.widget<MiniSlider>(mini).onChanged!(0.5);
      await tester.pump();
      expect(c.read(strokeSmoothingProvider), 0.5);
      expect(find.descendant(of: mini, matching: find.text('50')), findsOneWidget);

      for (final tool in RetouchToolKind.values) {
        await tester.pumpWidget(panel(c, RetouchSection(tool: tool)));
        await tester.pump();
        final tile = find.widgetWithText(DevelopSliderTile, _key);
        expect(tile, findsOneWidget, reason: tool.name);
        final w = tester.widget<DevelopSliderTile>(tile);
        expect((w.min, w.max, w.suffix, w.resetValue), (0, 100, '%', 0));
        expect(w.value, closeTo(c.read(strokeSmoothingProvider) * 100, 1e-9));
        double top(String label) => tester.getTopLeft(find.text(label)).dy;
        final hardness = tester.widgetList<DevelopSliderTile>(find.byType(DevelopSliderTile)).toList();
        expect(top(_key), greaterThan(top(hardness[1].label)), reason: 'below the hardness');
        expect(hardness.last.label, _key);
        final next = 10.0 * (tool.index + 1);
        w.onChanged(next);
        await tester.pump();
        expect(c.read(strokeSmoothingProvider), closeTo(next / 100, 1e-9));
      }
      await tester.pump(const Duration(seconds: 1));
    });

    testWidgets('the local adjustment, dodge / burn, sponge and history restore pages all have it and change the same value', (tester) async {
      SharedPreferences.setMockInitialValues({});
      final c = ProviderContainer();
      addTearDown(c.dispose);
      c.listen(documentProvider, (_, _) {});
      final local = LocalAdjustment(
        id: _localId,
        components: const [BrushComponent(id: NodeId('c_brush'))],
        effect: ParamsEffect(LocalParamValues(const {'exposure': 1})),
      );
      c.read(documentProvider.notifier).applyLoaded(EditDocument(source: _grid, locals: [local]));
      c.read(selectedComponentIdProvider.notifier).set(const NodeId('c_brush'));
      for (final (i, page) in [
        LocalMaskControls(local: local),
        const PresetBrushSection(sponge: false),
        const PresetBrushSection(sponge: true),
        const HistoryRestoreSection(),
      ].indexed) {
        await tester.pumpWidget(panel(c, page));
        await tester.pump();
        final mini = find.widgetWithText(MiniSlider, _key);
        expect(mini, findsOneWidget, reason: 'page $i');
        expect(tester.widget<MiniSlider>(mini).value, c.read(strokeSmoothingProvider));
        tester.widget<MiniSlider>(mini).onChanged!(0.2 * (i + 1));
        await tester.pump();
        expect(c.read(strokeSmoothingProvider), closeTo(0.2 * (i + 1), 1e-9));
      }
      await tester.pump(const Duration(seconds: 1));
    });

    for (final scale in [1.0, 1.15, 1.3]) {
      testWidgets('English, width of an upright phone, system font size $scale×: every label and value in the brush settings fits on one line', (tester) async {
        if (!await loadRoboto(tester)) return;
        tester.platformDispatcher.textScaleFactorTestValue = scale;
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
        SharedPreferences.setMockInitialValues({'stroke_smoothing': 1.0});
        loadTranslations('en-US');
        final c = ProviderContainer();
        addTearDown(c.dispose);
        await tester.pumpWidget(panel(c, const BrushStrokeSettings(), width: 320));
        await tester.pump();
        for (final text in ['Mode', 'Size', 'Hardness', 'Flow', 'Smoothing', '100']) {
          for (final e in find.text(text).evaluate()) {
            final p = e.renderObject! as RenderParagraph;
            final line = TextPainter(text: p.text, textDirection: TextDirection.ltr, textScaler: p.textScaler)..layout();
            expect(p.size.height, line.height, reason: text);
            line.dispose();
          }
          expect(find.text(text), findsWidgets);
        }
        expect(tester.takeException(), isNull);
        if (scale == 1) {
          final row = find.widgetWithText(MiniSlider, 'Smoothing');
          double left(Finder f) => tester.getTopLeft(f).dx;
          expect(left(find.descendant(of: row, matching: find.byType(Slider))) - left(find.text('Smoothing')), 64);
        }
        await tester.pump(const Duration(seconds: 1));
      });
    }

    testWidgets('English, width of an upright phone: the label is as high as "Hardness"', (tester) async {
      if (!await loadRoboto(tester)) return;
      SharedPreferences.setMockInitialValues({});
      loadTranslations('en-US');
      final c = ProviderContainer();
      addTearDown(c.dispose);
      for (final child in [const BrushStrokeSettings(), const RetouchSection(tool: RetouchToolKind.clone)]) {
        await tester.pumpWidget(panel(c, child, width: 320));
        await tester.pump();
        expect(tester.getSize(find.text('Smoothing')).height, tester.getSize(find.text('Hardness')).height);
        expect(tester.takeException(), isNull);
      }
      await tester.pump(const Duration(seconds: 1));
    });
  });
}
