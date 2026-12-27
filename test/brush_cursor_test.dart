// The brush tip under perspective and lens correction: the cursor shows the real shape of the tip
// in display coordinates. Its outline must match the bounding box of the dot that a tap leaves
// there (committed to the document, cold render of the mask, output LOD 0) within one output pixel
// on every side. The real local adjustment overlay is used, so the radius in C comes from the brush
// settings, the zoom and the local scale at the pointer, as for the committed stroke.
//
// A plain circle of constant display radius would be off by more than one pixel, which shows that
// these geometries do distort the tip. The cursor is not drawn outside the domain.
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/geometry_chain.dart';
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:lightkiln/widgets/preview/brush_cursor.dart';
import 'package:lightkiln/core/geometry/view_transform.dart';
import 'package:lightkiln/core/models/lens_correction_params.dart';
import 'package:lightkiln/core/models/perspective_params.dart';
import 'package:lightkiln/render/graph/v2/doc_executor.dart';
import 'package:lightkiln/render/graph/v2/doc_purposes.dart';
import 'package:lightkiln/services/image/source_probe.dart';
import 'package:lightkiln/state/providers.dart';
import 'package:lightkiln/widgets/develop/sections/local/local_mask_overlay.dart';

import 'helpers/render_helpers.dart';
import 'helpers/viewport_harness.dart';

const _size = Size(400, 300);
const _grid = SourceInfo(800, 600);
const _localId = NodeId('l_cursor');
const _compId = NodeId('c_cursor');

final _geometries = <String, DocumentGeometry>{
  'perspective': const DocumentGeometry(
    perspective: PerspectiveParams(topLeftX: 0.2, topRightX: -0.2, topLeftY: 0.08, topRightY: 0.08),
  ),
  'lens correction': const DocumentGeometry(
    lens: LensCorrectionParams(enabled: true, distortionEnabled: true, distortionK1: -0.18, distortionK2: 0.03),
  ),
};

void main() {
  late ProviderContainer c;
  late Directory dir;

  setUp(() async {
    SharedPreferences.setMockInitialValues({'sidecar_enabled': false});
    SourceProbe.debugClear();
    SourceProbe.debugOverride = (_) async => _grid;
    dir = Directory.systemTemp.createTempSync('lightkiln_brush_cursor_');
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

  LocalMaskOverlayPainter painterOf(WidgetTester tester) =>
      tester
              .widget<CustomPaint>(
                find.descendant(of: find.byType(LocalMaskOverlay), matching: find.byType(CustomPaint)).last,
              )
              .painter!
          as LocalMaskOverlayPainter;

  /// Bounding box, in output pixels, of the pixels where the mask of the local adjustment in [d] is
  /// not 0 at output LOD 0. Pixel (i, j) covers [i, i+1).
  Future<Rect?> dotBounds(WidgetTester tester, EditDocument d) async => (await tester.runAsync<Rect?>(() async {
    final shaders = await loadShaderRegistry();
    final rec = ui.PictureRecorder();
    Canvas(rec).drawRect(const Rect.fromLTWH(0, 0, 800, 600), Paint()..color = const Color(0xFF808080));
    final src = await rec.endRecording().toImage(800, 600);
    final r = await DocRenderExecutor(shaders).render(
      DocRenderRequest(
        document: d,
        purpose: DocPurpose.maskView,
        maskLocal: _localId,
        source: CanonicalSource(src, d.source),
        outputLod: 0,
      ),
    );
    try {
      final w = r.image.width, h = r.image.height;
      final px = await pixelsOf(r.image);
      var l = w, t = h, rt = -1, b = -1;
      for (var y = 0; y < h; y++) {
        for (var x = 0; x < w; x++) {
          if (px[(y * w + x) * 4 + 3] == 0) continue;
          l = math.min(l, x);
          t = math.min(t, y);
          rt = math.max(rt, x);
          b = math.max(b, y);
        }
      }
      return rt < 0 ? null : Rect.fromLTRB(l.toDouble(), t.toDouble(), rt + 1.0, b + 1.0);
    } finally {
      r.dispose();
      src.dispose();
    }
  }));

  for (final e in _geometries.entries) {
    testWidgets('the cursor outline is within 1 px of the dot a tap leaves (${e.key})', (tester) async {
      final doc = EditDocument(
        source: _grid,
        geometry: e.value,
        locals: [
          LocalAdjustment(
            id: _localId,
            components: const [BrushComponent(id: _compId)],
            effect: ParamsEffect(LocalParamValues(const {'exposure': 1})),
          ),
        ],
      );
      await open(tester, doc);
      c.read(selectedLocalIdProvider.notifier).set(_localId);
      c.read(maskOverlayVisibleProvider.notifier).set(false);
      c.read(brushSettingsProvider.notifier)
        ..setRadius(0.06)
        ..setHardness(0.7);
      await tester.pumpWidget(host(const LocalMaskOverlay(imageDisplaySize: _size)));
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: const Offset(10, 10));
      addTearDown(mouse.removePointer);

      // Near two corners, where the geometry distorts most, and near the center.
      for (final at in const [Offset(70, 60), Offset(330, 230), Offset(200, 150)]) {
        await mouse.moveTo(at + const Offset(1, 0));
        await mouse.moveTo(at);
        await tester.pump();
        final painter = painterOf(tester);
        final tip = painter.tip;
        expect(tip, isNotNull, reason: '${e.key} $at: the cursor should have a tip');
        final view = painter.view;
        Rect toOut(Rect r) {
          final a = view.displayToOutput(r.topLeft), b = view.displayToOutput(r.bottomRight);
          return Rect.fromLTRB(a.x, a.y, b.x, b.y);
        }

        final cursor = toOut(tip!.bounds);
        // For comparison: a circle of radius paintRadius around the pointer, in display
        // coordinates.
        final circle = toOut(Rect.fromCircle(center: at, radius: painter.paintRadius));

        // A tap here commits a stroke that is one dot.
        final before = c.read(documentProvider).doc!;
        await mouse.down(at);
        await tester.pump();
        await mouse.up();
        await tester.pump();
        final after = c.read(documentProvider).doc!;
        final comp = after.localById(_localId)!.componentById(_compId) as BrushComponent;
        expect(comp.strokes.length, (before.localById(_localId)!.componentById(_compId) as BrushComponent).strokes.length + 1);
        final dot = await dotBounds(tester, after.updateLocal(
          _localId,
          (l) => l.updateComponent(_compId, (_) => comp.copyWith(strokes: [comp.strokes.last])),
        ));
        expect(dot, isNotNull, reason: '${e.key} $at: the dot was not painted');
        double worst(Rect a, Rect b) => [
          (a.left - b.left).abs(),
          (a.top - b.top).abs(),
          (a.right - b.right).abs(),
          (a.bottom - b.bottom).abs(),
        ].reduce(math.max);
        final err = worst(cursor, dot!), old = worst(circle, dot);
        debugPrint('${e.key} $at: dot $dot, cursor $cursor (off by ${err.toStringAsFixed(2)}), plain circle $circle (off by ${old.toStringAsFixed(2)})');
        expect(err, lessThanOrEqualTo(1.0), reason: '${e.key} $at: cursor outline $cursor and dot $dot differ by $err px');
        if (at != const Offset(200, 150)) {
          expect(old, greaterThan(1.0), reason: '${e.key} $at: the tip should not be a circle here (a plain circle is off by only $old px)');
        }
      }
      // Let the debounced work after the commit finish, such as saving the sidecar.
      await tester.pump(const Duration(seconds: 1));
    });
  }

  test('no tip when the center has no image; only the arcs that have one when part of the circle does not', () {
    final chain = const EditDocument(
      source: _grid,
      geometry: DocumentGeometry(
        perspective: PerspectiveParams(topLeftX: 0.45, topRightX: -0.45, topLeftY: 0.3, topRightY: 0.3),
      ),
    ).chain;
    final view = ViewTransform(displaySize: _size, outputSize: chain.sizeOf(GeoSpace.output));
    Vec2? none, edge;
    for (var y = -6000.0; y <= 6000 && (none == null || edge == null); y += 50) {
      for (var x = -6000.0; x <= 6000 && (none == null || edge == null); x += 50) {
        final c0 = Vec2(x, y);
        if (chain.toOutput(c0) == null) {
          none ??= c0;
        } else if (edge == null && chain.toOutput(Vec2(x, y - 50)) == null) {
          edge = c0;
        }
      }
    }
    expect(none, isNotNull, reason: 'no point of C without an image found for this geometry');
    expect(BrushTip.of(chain, view, none!, 40, 0.7), isNull, reason: 'the center has no image: nothing drawn');
    if (edge != null) {
      final tip = BrushTip.of(chain, view, edge, 80, 0.7);
      expect(tip, isNotNull, reason: 'the center has an image: the arcs that have one are drawn');
      expect(tip!.outer, isNotNull);
    }
  });
}
