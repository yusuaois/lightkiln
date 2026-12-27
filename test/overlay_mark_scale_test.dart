// Marks on the overlays keep their size on screen at any zoom. Both overlays are inside the
// InteractiveViewer, so a fixed length in a painter would be scaled with the picture.
//
// Everything is drawn at zoom 1 and 8, with the canvas scaled as InteractiveViewer does, and
// measured in screen pixels:
// - Retouch tools: arm length and line width of the sample cross, line width of the source ring and
//   of the cursor ring.
// - Local adjustments: line width of the cursor ring, arm length and line width of the crosshair,
//   dots and line of the gradient handles.
// - The radius of a ring stands for the brush size and is also constant on screen.
//
// The zoom comes from zoomScaleProvider through the real controls. Drawn pixels are measured, not
// the fields of the painter.

import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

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

/// Display size of the overlay, in the proportions of the source: display coordinates × 2 = C
/// without geometry.
const _size = Size(400, 300);
const _grid = SourceInfo(800, 600);

/// Half the side of the captured area, in screen pixels.
const _half = 60;

/// Radius of the cursor ring on screen: brush size 0.075 × display width 400.
const _ringRadius = 30.0;
const _brushRadius = 0.075;

/// A square of the screen as RGBA with sides of 2 × [_half], centered on the mark to measure.
class _Shot {
  final Uint8List px;
  const _Shot(this.px);

  static const _n = 2 * _half;

  double _a(int x, int y) => px[(y * _n + x) * 4 + 3] / 255;

  /// Sum of the opacity in row [y] for x ∈ [x0, x1). For a vertical line this is about its width ×
  /// its opacity, however the antialiasing spreads it.
  double rowSum(int y, int x0, int x1) {
    var s = 0.0;
    for (var x = x0; x < x1; x++) {
      s += _a(x, y);
    }
    return s;
  }

  /// Sum of the opacity in column [x] for y ∈ [y0, y1).
  double colSum(int x, int y0, int y1) {
    var s = 0.0;
    for (var y = y0; y < y1; y++) {
      s += _a(x, y);
    }
    return s;
  }

  /// Number of consecutive pixels with an opacity above 0.25 in row [y], from the center to the
  /// right, at most [limit].
  int runRight(int y, {int limit = 25}) {
    var n = 0;
    while (n < limit && _a(_half + n, y) > 0.25) {
      n++;
    }
    return n;
  }
}

/// Draws [painter] scaled by [zoom] as inside an InteractiveViewer and captures the screen around
/// [center] (overlay coordinates).
Future<_Shot> _shoot(WidgetTester tester, CustomPainter painter, double zoom, Offset center) async {
  final rec = ui.PictureRecorder();
  final canvas = Canvas(rec);
  canvas.translate(_half - center.dx * zoom, _half - center.dy * zoom);
  canvas.scale(zoom);
  painter.paint(canvas, _size);
  final pic = rec.endRecording();
  late Uint8List px;
  await tester.runAsync(() async {
    final img = await pic.toImage(2 * _half, 2 * _half);
    final bd = await img.toByteData(format: ui.ImageByteFormat.rawRgba);
    px = bd!.buffer.asUint8List();
    img.dispose();
  });
  pic.dispose();
  return _Shot(px);
}

void main() {
  late ProviderContainer c;
  late Directory dir;

  setUp(() async {
    SharedPreferences.setMockInitialValues({'sidecar_enabled': false});
    SourceProbe.debugClear();
    SourceProbe.debugOverride = (_) async => _grid;
    dir = Directory.systemTemp.createTempSync('lightkiln_mark_scale_');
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

  Future<void> open(WidgetTester tester, EditDocument doc) async {
    await tester.runAsync(() async {
      final path = p.join(dir.path, 'a.jpg');
      File(path).writeAsBytesSync([0, 1, 2, 3]);
      await c.read(shotsNotifierProvider.notifier).addFiles([path]);
    });
    c.read(documentProvider.notifier).applyLoaded(doc);
  }

  Widget host(Widget overlay) => UncontrolledProviderScope(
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

  CustomPainter painterOf(WidgetTester tester, Type overlay) => tester
      .widget<CustomPaint>(find.descendant(of: find.byType(overlay), matching: find.byType(CustomPaint)).last)
      .painter!;

  /// Checks that a quantity measured at both zooms is the same on screen and close to [expected].
  void expectSame(String what, double at1, double at8, double expected, {double tol = 0.3}) {
    expect(at1, closeTo(expected, tol), reason: '$what: at zoom 1');
    expect(at8, closeTo(at1, tol), reason: '$what: at zoom 8 it should be the same on screen as at zoom 1 (zoom 1: $at1, zoom 8: $at8)');
  }

  testWidgets('retouch tools: sample cross, source ring and cursor ring keep their size on screen at any zoom', (tester) async {
    await open(tester, const EditDocument(source: _grid));
    c.read(retouchToolProvider.notifier)
      ..setBrush(RetouchToolKind.clone, const RetouchBrush(radius: _brushRadius))
      // Sample point at C (500, 380) = display (250, 190).
      ..setSource(const Vec2(500, 380));
    await tester.pumpWidget(host(const RetouchOverlay(imageDisplaySize: _size, tool: RetouchToolKind.clone)));
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: const Offset(10, 10));
    addTearDown(mouse.removePointer);
    const cursor = Offset(100, 90), source = Offset(250, 190);

    final shots = <double, ({_Shot cursor, _Shot source})>{};
    for (final zoom in [1.0, 8.0]) {
      c.read(zoomScaleProvider.notifier).set(zoom);
      await mouse.moveTo(cursor);
      await tester.pump();
      final painter = painterOf(tester, RetouchOverlay);
      shots[zoom] = (
        cursor: await _shoot(tester, painter, zoom, cursor),
        source: await _shoot(tester, painter, zoom, source),
      );
    }
    final a = shots[1.0]!, b = shots[8.0]!;
    const r = _ringRadius;
    // Cursor ring: white 1.2 wide with a translucent black line of 0.6 on top, crossed horizontally
    // on its right side.
    double ring(_Shot s) => s.rowSum(_half, _half + r.toInt() - 8, _half + r.toInt() + 8);
    expectSame('line width of the cursor ring', ring(a.cursor), ring(b.cursor), 1.2);
    // Source ring: white at 70% × 1.
    expectSame('line width of the source ring', ring(a.source), ring(b.source), 0.7);
    // Sample cross: arm length 8, line width 1.5, measured vertically 4 px from the center.
    expectSame('line width of the sample cross', a.source.colSum(_half + 4, _half - 10, _half + 10), b.source.colSum(_half + 4, _half - 10, _half + 10), 1.5);
    expect(a.source.runRight(_half), inInclusiveRange(7, 9), reason: 'arm length of the sample cross at zoom 1');
    expect(b.source.runRight(_half), a.source.runRight(_half), reason: 'arm length of the sample cross at zoom 8 should be the same on screen as at zoom 1');
    // The radius of a ring (brush size) is constant on screen: both rings are 30 px from the
    // center, and nothing is drawn at 20 px.
    for (final s in [a.cursor, b.cursor, a.source, b.source]) {
      expect(s.rowSum(_half, _half + 12, _half + 20), closeTo(0, 0.05), reason: 'empty inside the ring');
      expect(s.rowSum(_half, _half + r.toInt() - 3, _half + r.toInt() + 3), greaterThan(0.4), reason: 'the ring is at radius 30 px');
    }
  });

  testWidgets('local adjustments: cursor ring, crosshair and gradient handles keep their size on screen at any zoom', (tester) async {
    const localId = NodeId('l_marks');
    // Linear gradient from C (200, 200) to (600, 200) = display (100, 100) to (300, 100), plus a
    // brush component, so that the cursor is a brush ring.
    await open(
      tester,
      EditDocument(
        source: _grid,
        locals: [
          LocalAdjustment(
            id: localId,
            components: const [
              BrushComponent(id: NodeId('c_brush')),
              LinearGradientComponent(id: NodeId('c_lin'), start: Vec2(200, 200), end: Vec2(600, 200)),
            ],
            effect: ParamsEffect(LocalParamValues(const {'exposure': 1})),
          ),
        ],
      ),
    );
    c.read(selectedLocalIdProvider.notifier).set(localId);
    c.read(maskOverlayVisibleProvider.notifier).set(false);
    final brush = c.read(brushSettingsProvider.notifier)..setRadius(_brushRadius);
    await tester.pumpWidget(host(const LocalMaskOverlay(imageDisplaySize: _size)));
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: const Offset(10, 10));
    addTearDown(mouse.removePointer);
    const cursor = Offset(200, 220), handle = Offset(100, 100), mid = Offset(200, 100);

    final shots = <double, ({_Shot ring, _Shot cross, _Shot handle, _Shot line})>{};
    for (final zoom in [1.0, 8.0]) {
      c.read(zoomScaleProvider.notifier).set(zoom);
      brush.setMode(BrushMode.paint);
      await mouse.moveTo(cursor + const Offset(1, 0));
      await mouse.moveTo(cursor);
      await tester.pump();
      final ringPainter = painterOf(tester, LocalMaskOverlay);
      final ring = await _shoot(tester, ringPainter, zoom, cursor);
      final handleShot = await _shoot(tester, ringPainter, zoom, handle);
      final line = await _shoot(tester, ringPainter, zoom, mid);
      brush.setMode(BrushMode.wand);
      await mouse.moveTo(cursor + const Offset(1, 0));
      await mouse.moveTo(cursor);
      await tester.pump();
      final cross = await _shoot(tester, painterOf(tester, LocalMaskOverlay), zoom, cursor);
      shots[zoom] = (ring: ring, cross: cross, handle: handleShot, line: line);
    }
    final a = shots[1.0]!, b = shots[8.0]!;
    const r = _ringRadius;
    double ring(_Shot s) => s.rowSum(_half, _half + r.toInt() - 8, _half + r.toInt() + 8);
    expectSame('line width of the cursor ring', ring(a.ring), ring(b.ring), 1.2);
    expect(a.ring.rowSum(_half, _half + 12, _half + 20), closeTo(0, 0.05));
    expect(b.ring.rowSum(_half, _half + 12, _half + 20), closeTo(0, 0.05), reason: 'the ring radius is constant on screen');
    // Crosshair: arm length kCrosshairArm, white line of 1.2 on a black border of 2.5 (54%), so 1.2
    // + 1.3 × 0.54 ≈ 1.9. Measured vertically 7 px from the center.
    double arm(_Shot s) => s.colSum(_half + 7, _half - 10, _half + 10);
    expectSame('line width of the crosshair', arm(a.cross), arm(b.cross), 1.9, tol: 0.4);
    expect(a.cross.runRight(_half), inInclusiveRange(kCrosshairArm.toInt() - 1, kCrosshairArm.toInt() + 2));
    expect(b.cross.runRight(_half), a.cross.runRight(_half), reason: 'arm length of the crosshair at zoom 8 should be the same on screen as at zoom 1');
    // Gradient handle: the dot has a radius of 7 when selected, measured upward to avoid the line.
    // The line is 2 wide, measured vertically at its middle.
    double dot(_Shot s) => s.colSum(_half, _half - 20, _half);
    expectSame("radius of the gradient handle's dot", dot(a.handle), dot(b.handle), 7, tol: 0.6);
    double line(_Shot s) => s.colSum(_half, _half - 10, _half + 10);
    expectSame('width of the gradient line', line(a.line), line(b.line), 2);
  });

  // The smallest brush is 0.1% of the display width, one or two pixels on screen, and the pen or
  // finger hides its ring. The ring keeps its real size and gets four ticks outside to mark the
  // place. They do not touch the ring and keep their size at any zoom. From kBrushRingTickBelow on
  // there are none.
  testWidgets('with smoothing, the line from cursor to tip and the dot at the tip keep their size on screen at any zoom', (tester) async {
    const localId = NodeId('l_leash');
    await open(
      tester,
      EditDocument(
        source: _grid,
        locals: [
          LocalAdjustment(
            id: localId,
            components: const [BrushComponent(id: NodeId('c_brush'))],
            effect: ParamsEffect(LocalParamValues(const {'exposure': 1})),
          ),
        ],
      ),
    );
    c.read(selectedLocalIdProvider.notifier).set(localId);
    c.read(maskOverlayVisibleProvider.notifier).set(false);
    // Hardness 1: no inner ring.
    c.read(brushSettingsProvider.notifier)
      ..setRadius(_brushRadius)
      ..setHardness(1);
    c.read(retouchToolProvider.notifier)
      ..setSource(const Vec2(100, 100))
      ..setBrush(RetouchToolKind.clone, const RetouchBrush(radius: _brushRadius, hardness: 1));
    await c.read(strokeSmoothingProvider.notifier).loaded;
    await c.read(strokeSmoothingProvider.notifier).set(1);
    const cursor = Offset(200, 220);
    // The tip lags by 20 px on screen. Equal timestamps keep it still.
    Future<_Shot> shot(Widget overlay, double zoom) async {
      c.read(zoomScaleProvider.notifier).set(zoom);
      await tester.pumpWidget(host(overlay));
      final g = await tester.startGesture(cursor - Offset(20 / zoom, 0), kind: PointerDeviceKind.stylus);
      await g.moveTo(cursor);
      await tester.pump();
      final s = await _shoot(tester, painterOf(tester, overlay.runtimeType), zoom, cursor);
      await g.up();
      await tester.pump();
      return s;
    }

    for (final overlay in const [
      LocalMaskOverlay(imageDisplaySize: _size),
      RetouchOverlay(imageDisplaySize: _size, tool: RetouchToolKind.clone),
    ]) {
      final a = await shot(overlay, 1), b = await shot(overlay, 8);
      // White line 1.2 with 1.3 of black border visible (54%). The dot has a diameter of 4 and a
      // black rim up to 5.4.
      expectSame('line width', a.colSum(_half - 10, _half - 8, _half + 8), b.colSum(_half - 10, _half - 8, _half + 8), 1.9);
      expectSame('dot', a.colSum(_half - 20, _half - 8, _half + 8), b.colSum(_half - 20, _half - 8, _half + 8), 4.75, tol: 0.4);
    }
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('local brush: a very small cursor ring has four ticks outside and still shows the real size of the brush', (tester) async {
    const localId = NodeId('l_small');
    await open(
      tester,
      EditDocument(
        source: _grid,
        locals: [
          LocalAdjustment(
            id: localId,
            components: const [BrushComponent(id: NodeId('c_brush'))],
            effect: ParamsEffect(LocalParamValues(const {'exposure': 1})),
          ),
        ],
      ),
    );
    c.read(selectedLocalIdProvider.notifier).set(localId);
    c.read(maskOverlayVisibleProvider.notifier).set(false);
    final brush = c.read(brushSettingsProvider.notifier)..setMode(BrushMode.paint);
    await tester.pumpWidget(host(const LocalMaskOverlay(imageDisplaySize: _size)));
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: const Offset(10, 10));
    addTearDown(mouse.removePointer);
    const cursor = Offset(200, 220);

    Future<_Shot> shot(double radius, double zoom) async {
      c.read(zoomScaleProvider.notifier).set(zoom);
      brush.setRadius(radius);
      await mouse.moveTo(cursor + const Offset(1, 0));
      await mouse.moveTo(cursor);
      await tester.pump();
      return _shoot(tester, painterOf(tester, LocalMaskOverlay), zoom, cursor);
    }

    // Ring radius on screen = size × display width 400: 0.005 → 2 px. The ticks run from 2 + 3 = 5
    // px to 10 px.
    const gap = kBrushRingTickGap, len = kBrushRingTickLength;
    for (final (radius, r) in [(0.005, 2.0), (0.0025, 1.0)]) {
      final a = await shot(radius, 1), b = await shot(radius, 8);
      final from = (r + gap).round(), to = (r + gap + len).round();
      for (final (name, s) in [('zoom 1', a), ('zoom 8', b)]) {
        final why = 'radius $r px, $name';
        // All four ticks are there, measured to the right, left, bottom and top: a white line on a
        // black border of 54%, with an opacity of about 0.8 on the line.
        expect(s.rowSum(_half, _half + from, _half + to), closeTo(len * 0.82, 0.8), reason: '$why: right tick');
        expect(s.rowSum(_half, _half - to, _half - from), closeTo(len * 0.82, 0.8), reason: '$why: left tick');
        expect(s.colSum(_half, _half + from, _half + to), closeTo(len * 0.82, 0.8), reason: '$why: bottom tick');
        expect(s.colSum(_half, _half - to, _half - from), closeTo(len * 0.82, 0.8), reason: '$why: top tick');
        // Nothing outside the ticks, and a gap between ticks and ring, so that the ticks are not
        // taken for the brush size.
        expect(s.rowSum(_half, _half + to + 1, _half + to + 12), closeTo(0, 0.05), reason: '$why: outside the ticks');
        expect(s.rowSum(_half, _half + from - 2, _half + from - 1), closeTo(0, 0.05), reason: '$why: between ticks and ring');
        // The ring still has its real size: crossed horizontally, the line of 1.2 shows only near
        // radius r.
        expect(s.rowSum(_half, _half, _half + from - 2), greaterThan(0.5), reason: '$why: ring');
      }
      // Line width of the ticks, measured vertically at r + gap + 2 px from the center (white 1.2 +
      // black border 1.3 × 0.54 ≈ 1.9): the same at both zooms.
      double width(_Shot s) => s.colSum(_half + from + 2, _half - 10, _half + 10);
      expectSame('line width of the ticks (radius $r px)', width(a), width(b), 1.9, tol: 0.4);
    }

    // A ring of 5 px on screen (at least kBrushRingTickBelow) has no ticks.
    expect(kBrushRingTickBelow, 4);
    for (final zoom in [1.0, 8.0]) {
      final s = await shot(0.0125, zoom);
      expect(s.rowSum(_half, _half + 3, _half + 7), greaterThan(0.5), reason: 'zoom $zoom: the ring is at 5 px');
      expect(s.rowSum(_half, _half + 7, _half + 20), closeTo(0, 0.05), reason: 'zoom $zoom: no ticks outside the ring');
      expect(s.colSum(_half, _half + 7, _half + 20), closeTo(0, 0.05), reason: 'zoom $zoom: no ticks outside the ring');
    }
    // The brush still points at this item. 100 ms after a zoom change the preview area prepares its
    // live session again, which does nothing without an image. Let that timer run out.
    await tester.pump(const Duration(milliseconds: 150));
  });

  testWidgets('local brush set to erase: a minus sign in the middle of the ring, or outside at the lower right when it does not fit, with the same size on screen at any zoom', (tester) async {
    const localId = NodeId('l_minus');
    await open(
      tester,
      EditDocument(
        source: _grid,
        locals: [
          LocalAdjustment(
            id: localId,
            components: const [BrushComponent(id: NodeId('c_brush'))],
            effect: ParamsEffect(LocalParamValues(const {'exposure': 1})),
          ),
        ],
      ),
    );
    c.read(selectedLocalIdProvider.notifier).set(localId);
    c.read(maskOverlayVisibleProvider.notifier).set(false);
    final brush = c.read(brushSettingsProvider.notifier)..setHardness(1);
    await tester.pumpWidget(host(const LocalMaskOverlay(imageDisplaySize: _size)));
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: const Offset(10, 10));
    addTearDown(mouse.removePointer);
    const cursor = Offset(200, 220);

    Future<_Shot> shot(double radius, double zoom, {required bool erase}) async {
      c.read(zoomScaleProvider.notifier).set(zoom);
      brush
        ..setRadius(radius)
        ..setErase(erase);
      await mouse.moveTo(cursor + const Offset(1, 0));
      await mouse.moveTo(cursor);
      await tester.pump();
      return _shoot(tester, painterOf(tester, LocalMaskOverlay), zoom, cursor);
    }

    // Half length 4, white line of 1.2 on a black border of 2.5 (54%): vertically 1.2 + 1.3 × 0.54
    // ≈ 1.9, horizontally an opacity of about 0.8 on the line.
    const arm = kBrushMinusArm;
    final shots = [for (final zoom in [1.0, 8.0]) await shot(_brushRadius, zoom, erase: true)];
    double long(_Shot s, int dx, int dy) => s.rowSum(_half + dy, _half + dx - 10, _half + dx + 10);
    double thick(_Shot s, int dx, int dy) => s.colSum(_half + dx + 2, _half + dy - 8, _half + dy + 8);
    expectSame('length of the minus sign', long(shots[0], 0, 0), long(shots[1], 0, 0), 2 * arm * 0.82, tol: 0.9);
    expectSame('thickness of the minus sign', thick(shots[0], 0, 0), thick(shots[1], 0, 0), 1.9, tol: 0.4);
    expect(shots[0].colSum(_half + arm.toInt() + 2, _half - 10, _half + 10), closeTo(0, 0.05), reason: 'no longer than that');
    for (final zoom in [1.0, 8.0]) {
      final s = await shot(_brushRadius, zoom, erase: false);
      expect(long(s, 0, 0), closeTo(0, 0.05), reason: 'not erasing: no minus sign');
    }

    // Ring radius of 2 and 5 px: the minus sign is not in the middle but at the lower right,
    // touching neither the ring nor the ticks.
    for (final r in [2.0, 5.0]) {
      final at = (r * 0.7071 + arm + 3).round();
      final small = [for (final zoom in [1.0, 8.0]) await shot(r / 400, zoom, erase: true)];
      final plain = await shot(r / 400, 1, erase: false);
      for (final s in small) {
        expect(thick(s, at, at), closeTo(1.9, 0.5), reason: 'radius $r px: lower right');
        expect(s.colSum(_half, _half - 1, _half + 1), closeTo(plain.colSum(_half, _half - 1, _half + 1), 0.1));
        expect(s.rowSum(_half, _half, _half + 12), closeTo(plain.rowSum(_half, _half, _half + 12), 0.4), reason: 'the right side is unchanged');
      }
      expect(thick(plain, at, at), closeTo(0, 0.05));
    }
    await tester.pump(const Duration(milliseconds: 150));
  });
}
