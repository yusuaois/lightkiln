// How the pressure options get into a stroke (overlays of local adjustments and of the retouch
// tools, with a stand-in for the preview area that only records calls).
//
// - A pen stroke records the options at the pointer down (size, flow, curve, both minima), and
//   every version sent to the preview area while painting has the same mapping. Finger and mouse
//   strokes have none, with a pressure of 1 in the points.
// - With both switches off, pen strokes have none too, but the points keep the raw pressure.
// - After a change of the options new strokes use the new ones, and existing strokes are unchanged.
// - On Windows the pressure of the pen-down event is unreliable. The first point takes the pressure
//   of the first move, no point is sent at the down event, and every version sent is a prefix of
//   the committed stroke. A tap without a move commits one point with pressure 1.
// - Retouch tools: clone uses size and flow, spot heal only the size. On Windows a pen tap also
//   commits one point.
// - Heal uses only the size, like spot heal: neither the stroke nor any version sent while painting
//   has flow. With only flow on it has none.
// - The brush of a history restore works like the local brush: it uses size and flow, also in the
//   first stroke that creates the item. Finger and mouse strokes have none and pressure 1.
//
// Display coordinates × 2 = C coordinates (no geometry).

import 'dart:io';

import 'package:flutter/foundation.dart';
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
import 'package:lightkiln/widgets/develop/sections/local/preset_brush_section.dart';

import 'helpers/fake_viewport.dart';

const _size = Size(400, 300);
const _grid = SourceInfo(800, 600);
const _down = Offset(100, 150);
const _step = Offset(12, 0);
const _localId = NodeId('l_brush');

Widget _host(ProviderContainer c, Widget overlay) => UncontrolledProviderScope(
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

void main() {
  late ProviderContainer c;
  late Directory dir;
  late FakeViewport vp;
  var clock = 1000;

  setUp(() async {
    SharedPreferences.setMockInitialValues({'sidecar_enabled': false});
    SourceProbe.debugClear();
    SourceProbe.debugOverride = (_) async => _grid;
    dir = Directory.systemTemp.createTempSync('lightkiln_pressure_stroke_');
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

  Future<void> open(WidgetTester tester, {bool local = true}) async {
    await tester.runAsync(() async {
      final path = p.join(dir.path, 'a.jpg');
      File(path).writeAsBytesSync([0, 1, 2, 3]);
      await c.read(shotsNotifierProvider.notifier).addFiles([path]);
    });
    c.read(documentProvider.notifier).applyLoaded(
      EditDocument(
        source: _grid,
        locals: [
          if (local)
            LocalAdjustment(
              id: _localId,
              components: const [BrushComponent(id: NodeId('c_brush'))],
              effect: ParamsEffect(LocalParamValues(const {'exposure': 1})),
            ),
        ],
      ),
    );
    if (local) c.read(selectedLocalIdProvider.notifier).set(_localId);
  }

  Future<void> options(PressureOptions o) async {
    final n = c.read(pressureOptionsProvider.notifier);
    await n.loaded;
    await n.setSize(o.size);
    await n.setFlow(o.flow);
    await n.setGamma(o.gamma);
    await n.setMinSize(o.minSize);
    await n.setMinFlow(o.minFlow);
  }

  List<Stroke> strokes() =>
      c.read(documentProvider).doc!.localById(_localId)!.components.whereType<BrushComponent>().expand((b) => b.strokes).toList();

  /// A stroke: down (with [downPressure]), one move of 12 px per item of [pressures], up. Events
  /// with pressure are dispatched directly.
  Future<void> stroke(
    WidgetTester tester, {
    required int pointer,
    PointerDeviceKind kind = PointerDeviceKind.stylus,
    List<double> pressures = const [0.2, 0.5, 0.8, 0.5, 0.2],
    double downPressure = 0.4,
    Offset at = _down,
  }) async {
    Duration t() => Duration(milliseconds: clock += 4);
    await tester.sendEventToBinding(
      PointerDownEvent(pointer: pointer, kind: kind, position: at, pressure: downPressure, pressureMin: 0, pressureMax: 1, timeStamp: t()),
    );
    await tester.pump();
    for (var i = 0; i < pressures.length; i++) {
      await tester.sendEventToBinding(
        PointerMoveEvent(
          pointer: pointer,
          kind: kind,
          position: at + _step * (i + 1).toDouble(),
          delta: _step,
          pressure: pressures[i],
          pressureMin: 0,
          pressureMax: 1,
          timeStamp: t(),
        ),
      );
      await tester.pump(const Duration(milliseconds: 4));
    }
    await tester.sendEventToBinding(
      PointerUpEvent(pointer: pointer, kind: kind, position: at + _step * pressures.length.toDouble(), timeStamp: t()),
    );
    await tester.pump();
    await tester.pump();
  }

  const both = PressureOptions(size: true, flow: true);
  const bothMap = PressureMapping(size: true, flow: true, curve: 'gamma:0.5', minSize: 0.2, minFlow: 0.1);

  testWidgets('a pen stroke records the options at the pointer down; finger and mouse strokes have none and pressure 1', (tester) async {
    await open(tester);
    await options(both);
    await tester.pumpWidget(_host(c, const LocalMaskOverlay(imageDisplaySize: _size)));
    await tester.pump();

    await stroke(tester, pointer: 3);
    final pen = strokes().single;
    expect(pen.pressure, bothMap);
    expect(pen.points.pressure, [102, 51, 128, 204, 128, 51]);
    final live = vp.strokes.single;
    expect(live.updates, isNotEmpty);
    for (final u in live.updates) {
      expect(u.pressure, bothMap, reason: 'every version sent while painting has the same mapping as the committed stroke');
      expect(u.id, pen.id);
    }
    expect(live.committed!.pressure, bothMap);
    // The flow in the local brush panel is still the upper limit of each stroke.
    expect((pen.flow, pen.opacity), (1.0, c.read(brushSettingsProvider).flow));

    await stroke(tester, pointer: 4, kind: PointerDeviceKind.touch, at: const Offset(100, 60));
    await stroke(tester, pointer: 5, kind: PointerDeviceKind.mouse, at: const Offset(100, 240));
    final all = strokes();
    expect(all.length, 3);
    for (final s in all.skip(1)) {
      expect(s.pressure, PressureMapping.none);
      expect(s.points.pressure.toSet(), {255});
    }
    expect(identical(all[0], pen), isTrue);
  });

  testWidgets('both switches off: a pen stroke has none too, and the points keep the raw pressure', (tester) async {
    await open(tester);
    await options(const PressureOptions(gamma: 2, minSize: 0.6, minFlow: 0.4));
    await tester.pumpWidget(_host(c, const LocalMaskOverlay(imageDisplaySize: _size)));
    await tester.pump();
    await stroke(tester, pointer: 3);
    final s = strokes().single;
    expect(s.pressure, PressureMapping.none);
    expect(s.points.pressure, [102, 51, 128, 204, 128, 51]);
  });

  testWidgets('after a change of the options new strokes use the new ones, and existing strokes are unchanged', (tester) async {
    await open(tester);
    await options(both);
    await tester.pumpWidget(_host(c, const LocalMaskOverlay(imageDisplaySize: _size)));
    await tester.pump();
    await stroke(tester, pointer: 3);
    final first = strokes().single;

    await options(const PressureOptions(size: true, gamma: 2, minSize: 0.5));
    await stroke(tester, pointer: 4, at: const Offset(100, 60));
    final all = strokes();
    expect(all.length, 2);
    expect(identical(all[0], first), isTrue, reason: 'the existing stroke is as it was');
    expect(all[0].pressure, bothMap);
    expect(all[1].pressure, const PressureMapping(size: true, curve: 'gamma:2.0', minSize: 0.5));
  });

  testWidgets('Windows: the first point takes the pressure of the first move and no point is sent at the down event; a tap without a move commits one point with pressure 1', (tester) async {
    await open(tester);
    await options(both);
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    try {
      await tester.pumpWidget(_host(c, const LocalMaskOverlay(imageDisplaySize: _size)));
      await tester.pump();

      // The down pressure of 0.9 is wrong: the engine reports the rotation.
      await stroke(tester, pointer: 3, downPressure: 0.9, pressures: const [0.3, 0.5, 0.7]);
      final s = strokes().single;
      expect(s.points.pressure, [77, 77, 128, 179]);
      expect(s.points[0], Vec2(_down.dx * 2, _down.dy * 2));
      expect(s.pressure, bothMap);
      final live = vp.strokes.single;
      expect(live.updates.map((u) => u.points.length), [2, 3, 4], reason: 'sends no point at the down event and two at the first move');
      for (final u in live.updates) {
        final n = u.points.length;
        expect(u.points.pressure, s.points.pressure.sublist(0, n));
        expect(u.points.xy, s.points.xy.sublist(0, 2 * n));
      }
      expect(vp.log.where((e) => e != 'arm' && e != 'arm:null'), ['start', 'update', 'update', 'update', 'commit']);

      // A tap.
      vp.log.clear();
      await stroke(tester, pointer: 4, downPressure: 0.9, pressures: const [], at: const Offset(200, 60));
      final dot = strokes().last;
      expect(strokes().length, 2);
      expect(dot.points.length, 1);
      expect(dot.points.pressure, [255]);
      expect(dot.points[0], const Vec2(400, 120));
      expect(vp.log.where((e) => e != 'arm' && e != 'arm:null'), ['start', 'update', 'commit']);
      expect(vp.strokes.last.updates.single.points.length, 1);

      // Fingers and the mouse on Windows: the first point is at the down event, as elsewhere.
      await stroke(tester, pointer: 5, kind: PointerDeviceKind.mouse, pressures: const [0.3, 0.3], at: const Offset(100, 240));
      expect(strokes().last.points.length, 3);
      expect(vp.strokes.last.updates.map((u) => u.points.length), [1, 2, 3]);
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });

  testWidgets('retouch tools: clone uses size and flow, spot heal only the size', (tester) async {
    await open(tester, local: false);
    await options(both);
    c.read(retouchToolProvider.notifier).setSource(const Vec2(600, 120));
    final tool = ValueNotifier<RetouchToolKind>(RetouchToolKind.clone);
    addTearDown(tool.dispose);
    await tester.pumpWidget(
      _host(
        c,
        ValueListenableBuilder<RetouchToolKind>(
          valueListenable: tool,
          builder: (_, t, _) => RetouchOverlay(imageDisplaySize: _size, tool: t),
        ),
      ),
    );
    await tester.pump();
    List<RetouchStroke> retouched() => [
      for (final l in c.read(documentProvider).doc!.retouch.layers) ...l.strokes.whereType<RetouchStroke>(),
    ];

    await stroke(tester, pointer: 3);
    expect(retouched().single.toolId, 'clone');
    expect(retouched().single.stroke.pressure, bothMap);
    expect(retouched().single.stroke.points.pressure, [102, 51, 128, 204, 128, 51]);

    tool.value = RetouchToolKind.spotHeal;
    await tester.pump();
    await tester.pump();
    await stroke(tester, pointer: 4, at: const Offset(100, 60));
    final spot = retouched().last;
    expect(spot.toolId, 'spotHeal');
    expect(spot.stroke.pressure, const PressureMapping(size: true, curve: 'gamma:0.5', minSize: 0.2));

    // Retouch strokes painted with a finger record no options.
    tool.value = RetouchToolKind.clone;
    await tester.pump();
    await tester.pump();
    await stroke(tester, pointer: 5, kind: PointerDeviceKind.touch, at: const Offset(100, 240));
    expect(retouched().last.stroke.pressure, PressureMapping.none);
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('a pen tap on Windows (no move): clone commits one point too', (tester) async {
    await open(tester, local: false);
    await options(both);
    c.read(retouchToolProvider.notifier).setSource(const Vec2(600, 120));
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    try {
      await tester.pumpWidget(_host(c, const RetouchOverlay(imageDisplaySize: _size, tool: RetouchToolKind.clone)));
      await tester.pump();
      await stroke(tester, pointer: 3, downPressure: 0.9, pressures: const []);
      final layers = c.read(documentProvider).doc!.retouch.layers;
      final s = (layers.single.strokes.single as RetouchStroke).stroke;
      expect(s.points.length, 1);
      expect(s.points.pressure, [255]);
      expect(s.points[0], Vec2(_down.dx * 2, _down.dy * 2));
      expect(vp.log.where((e) => e != 'arm' && e != 'arm:null'), ['start', 'update', 'commit']);

      await stroke(tester, pointer: 4, downPressure: 0.9, pressures: const [0.3, 0.6], at: const Offset(100, 60));
      final t = (c.read(documentProvider).doc!.retouch.layers.single.strokes.last as RetouchStroke).stroke;
      expect(t.points.pressure, [77, 77, 153]);
      expect(vp.strokes.last.updates.map((u) => u.points.length), [2, 3]);
      await tester.pump(const Duration(seconds: 1));
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });

  testWidgets('heal uses only the size, like spot heal: neither a pen stroke nor any version sent while painting has flow, and with only flow on it has none', (tester) async {
    await open(tester, local: false);
    await options(both);
    c.read(retouchToolProvider.notifier).setSource(const Vec2(600, 120));
    await tester.pumpWidget(_host(c, const RetouchOverlay(imageDisplaySize: _size, tool: RetouchToolKind.heal)));
    await tester.pump();
    List<RetouchStroke> retouched() => [
      for (final l in c.read(documentProvider).doc!.retouch.layers) ...l.strokes.whereType<RetouchStroke>(),
    ];
    const sizeOnly = PressureMapping(size: true, curve: 'gamma:0.5', minSize: 0.2);

    await stroke(tester, pointer: 3);
    final heal = retouched().single;
    expect(heal.toolId, 'heal');
    expect(heal.stroke.pressure, sizeOnly);
    expect(heal.stroke.points.pressure, [102, 51, 128, 204, 128, 51], reason: 'the points keep the raw pressure');
    final live = vp.strokes.single;
    expect(live.updates, isNotEmpty);
    for (final u in live.updates) {
      expect(u.pressure, sizeOnly, reason: 'every version sent while painting has the same mapping as the committed stroke');
    }
    expect(live.committed!.pressure, sizeOnly);

    await options(const PressureOptions(flow: true));
    await stroke(tester, pointer: 4, at: const Offset(100, 60));
    expect(retouched().length, 2);
    expect(retouched().last.toolId, 'heal');
    expect(retouched().last.stroke.pressure, PressureMapping.none);
    expect(identical(retouched().first, heal), isTrue, reason: 'the existing stroke is as it was');
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('brush of a history restore: a pen has pressure, also in the stroke that creates the item; fingers and the mouse do not', (tester) async {
    await open(tester, local: false);
    await options(both);
    c.read(developToolProvider.notifier).set(DevelopTool.historyRestore);
    c.read(historyPanelProvider.notifier).selectBrushSource(0);
    await tester.pumpWidget(
      _host(
        c,
        LocalMaskOverlay(
          imageDisplaySize: _size,
          presetPlacement: (read) => presetStrokePlacement(read, PresetBrush.restore),
          isPresetItem: (l) => isPresetLocal(l, PresetBrush.restore),
        ),
      ),
    );
    await tester.pump();

    await stroke(tester, pointer: 3);
    await stroke(tester, pointer: 4, kind: PointerDeviceKind.touch, at: const Offset(100, 60));
    await stroke(tester, pointer: 5, kind: PointerDeviceKind.mouse, at: const Offset(100, 240));
    final created = c.read(documentProvider).doc!.locals.single;
    expect(created.effect, isA<HistoryRestoreEffect>());
    final [pen, finger, mouse] = (created.components.single as BrushComponent).strokes;
    expect(pen.pressure, bothMap);
    expect(pen.points.pressure, [102, 51, 128, 204, 128, 51]);
    expect(vp.strokes.first.updates.map((u) => u.pressure).toSet(), {bothMap});
    for (final s in [finger, mouse]) {
      expect(s.pressure, PressureMapping.none);
      expect(s.points.pressure.toSet(), {255});
    }
  });
}
