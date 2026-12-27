// A quick touch stroke, where the finger moves within 100 ms after landing. The tap recognizer
// calls onTapDown only after a 100 ms press timeout, so when the drag recognizer wins before that,
// onTapDown never comes. The overlay has to start the stroke anyway.
//
// Uses real controls, gesture recognition and DocumentNotifier with synthetic touches, on the local
// brush (LocalMaskOverlay), a preset brush (dodge) and a retouch tool (clone). The stroke is
// committed and starts where the finger landed (in C), also when it rests for 150 ms before moving.
// A tap is a stroke too. Clone samples on a tap (onTapUp), and a drag does not sample before it
// paints.

import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:lightkiln/core/registry/registry.dart';
import 'package:lightkiln/retouch/retouch_overlay.dart';
import 'package:lightkiln/retouch/retouch_tool_state.dart';
import 'package:lightkiln/services/image/source_probe.dart';
import 'package:lightkiln/state/providers.dart';
import 'package:lightkiln/widgets/develop/sections/local/local_mask_overlay.dart';
import 'package:lightkiln/widgets/develop/sections/local/preset_brush_section.dart';

import 'helpers/temp_dir.dart';

/// Display size of the overlay, in the proportions of the source: display coordinates × 2 = C
/// without geometry.
const _size = Size(400, 300);
const _grid = SourceInfo(800, 600);

/// Where the finger lands, in overlay coordinates.
const _down = Offset(100, 150);

/// 10 moves of 12 px each. The drag threshold for touch is 36 px (kPanSlop), so the drag wins at
/// the third move.
const _step = Offset(12, 0);
const _moves = 10;

Future<void> _touchStroke(WidgetTester tester, {int holdMs = 0}) async {
  final g = await tester.startGesture(_down, kind: PointerDeviceKind.touch);
  if (holdMs > 0) await tester.pump(Duration(milliseconds: holdMs));
  for (var i = 0; i < _moves; i++) {
    await g.moveBy(_step);
    await tester.pump(const Duration(milliseconds: 8));
  }
  await g.up();
  await tester.pump();
}

Future<void> _tap(WidgetTester tester, Offset at) async {
  final g = await tester.startGesture(at, kind: PointerDeviceKind.touch);
  await g.up();
  await tester.pump();
}

Widget _host(ProviderContainer c, Widget overlay) => UncontrolledProviderScope(
  container: c,
  child: MaterialApp(
    home: Scaffold(
      body: Align(
        alignment: Alignment.topLeft,
        child: SizedBox.fromSize(size: _size, child: overlay),
      ),
    ),
  ),
);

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
    dir = Directory.systemTemp.createTempSync('lightkiln_fast_touch_');
    c = ProviderContainer(
      overrides: [
        activeSourceInfoProvider.overrideWith(
          (ref) => ref.watch(activeShotPathProvider) == null ? null : _grid,
        ),
      ],
    );
    c.listen(documentProvider, (_, _) {});
    // The expectations below are written for a brush size of 0.03.
    c.read(brushSettingsProvider.notifier).setRadius(0.03);
    addTearDown(() {
      SourceProbe.debugOverride = null;
      // Best effort: the image state may still be trying to decode this fake photo in the
      // background, with the file open.
      try {
        dir.deleteSync(recursive: true);
      } on FileSystemException catch (_) {}
    });
  });

  /// Opens a photo with fake content and loads [doc].
  Future<void> open(WidgetTester tester, EditDocument doc) async {
    await tester.runAsync(() async {
      final path = p.join(dir.path, 'a.jpg');
      File(path).writeAsBytesSync([0, 1, 2, 3]);
      await c.read(shotsNotifierProvider.notifier).addFiles([path]);
    });
    c.read(documentProvider.notifier).applyLoaded(doc);
  }

  EditDocument doc() => c.read(documentProvider).doc!;

  /// Checks that the points of a stroke (in C) start where the finger landed.
  void expectStartsAtDown(Stroke s) {
    final first = s.points[0];
    expect(first.x, closeTo(_down.dx * 2, 1e-3));
    expect(first.y, closeTo(_down.dy * 2, 1e-3));
    expect(s.points.length, greaterThan(3));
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

    List<Stroke> strokes() =>
        (doc().localById(localId)!.components.single as BrushComponent).strokes;

    for (final hold in [0, 150]) {
      testWithDir('moving ${hold == 0 ? 'at once' : 'after $hold ms'}: the stroke starts where the finger landed', (tester) async {
        await open(tester, base);
        c.read(selectedLocalIdProvider.notifier).set(localId);
        await tester.pumpWidget(_host(c, const LocalMaskOverlay(imageDisplaySize: _size)));
        await _touchStroke(tester, holdMs: hold);
        expect(strokes(), hasLength(1));
        expectStartsAtDown(strokes().single);
        // Radius: 3% of the output width, divided by a zoom of 1, converted to C.
        expect(strokes().single.radius, closeTo(0.03 * 800, 1e-6));
        await tester.pump(const Duration(seconds: 1));
      });
    }

    testWithDir('a tap is a stroke with one point', (tester) async {
      await open(tester, base);
      c.read(selectedLocalIdProvider.notifier).set(localId);
      await tester.pumpWidget(_host(c, const LocalMaskOverlay(imageDisplaySize: _size)));
      await _tap(tester, _down);
      await tester.pump(const Duration(milliseconds: 300));
      expect(strokes(), hasLength(1));
      expect(strokes().single.points.length, 1);
      await tester.pump(const Duration(seconds: 1));
    });
  });

  testWithDir('dodge: the first stroke creates a dodge adjustment in one undo step, and the second goes into the same item', (tester) async {
    await open(tester, const EditDocument(source: _grid));
    await tester.pumpWidget(
      _host(
        c,
        Consumer(
          builder: (context, ref, _) => LocalMaskOverlay(
            imageDisplaySize: _size,
            presetPlacement: (read) => presetStrokePlacement(read, PresetBrush.dodge),
          ),
        ),
      ),
    );
    final before = c.read(documentProvider).history.length;
    await _touchStroke(tester);
    final l = doc().locals.single;
    expect(l.presetId, BrushToolPreset.dodgeId);
    expect(l.paramValues!.valueOf('exposure'), greaterThan(0));
    expect(l.components.whereType<LuminanceRangeComponent>(), hasLength(1));
    final brush = l.components.whereType<BrushComponent>().single;
    expectStartsAtDown(brush.strokes.single);
    expect(c.read(documentProvider).history.length, before + 1, reason: 'creating it and adding the first stroke is one edit');

    await _touchStroke(tester, holdMs: 150);
    expect(doc().locals, hasLength(1));
    expect(doc().locals.single.components.whereType<BrushComponent>().single.strokes, hasLength(2));
    await tester.pump(const Duration(seconds: 1));
  });

  group('clone', () {
    testWithDir('a tap samples (onTapUp), then a quick drag paints a stroke whose offset is source − first point', (tester) async {
      await open(tester, const EditDocument(source: _grid));
      await tester.pumpWidget(
        _host(c, const RetouchOverlay(imageDisplaySize: _size, tool: RetouchToolKind.clone)),
      );
      // Without a source point, a tap samples and does not paint.
      await _tap(tester, const Offset(300, 60));
      expect(c.read(retouchToolProvider).source, const Vec2(600, 120));
      expect(doc().retouchStrokes, isEmpty);

      await _touchStroke(tester);
      final s = doc().retouchStrokes.single;
      expect(s.toolId, 'clone');
      expectStartsAtDown(s.stroke);
      expect((s.data as OffsetToolData).offset, const Vec2(600 - 200, 120 - 300));
      await tester.pump(const Duration(seconds: 1));
    });

    testWithDir('with the sample button on, a drag only samples (where the finger landed) and does not paint', (tester) async {
      await open(tester, const EditDocument(source: _grid));
      await tester.pumpWidget(
        _host(c, const RetouchOverlay(imageDisplaySize: _size, tool: RetouchToolKind.clone)),
      );
      c.read(retouchToolProvider.notifier).setSource(const Vec2(10, 10));
      c.read(retouchToolProvider.notifier).toggleSampling();
      await _touchStroke(tester);
      expect(doc().retouchStrokes, isEmpty);
      expect(c.read(retouchToolProvider).source, Vec2(_down.dx * 2, _down.dy * 2));
      expect(c.read(retouchToolProvider).sampling, isFalse);
      await tester.pump(const Duration(seconds: 1));
    });
  });
}
