// Gradient handles: the hit radius is fixed on screen (22 logical pixels for a finger, 10 for mouse
// and pen), whatever the zoom. During a drag the handle is drawn at the pointer without waiting for
// the document, which is throttled to 33 ms. Preset brushes (dodge, burn, sponge, history restore)
// show no handles and cannot grab them, also on a photo that cannot be edited.
import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:lightkiln/services/image/source_probe.dart';
import 'package:lightkiln/state/providers.dart';
import 'package:lightkiln/widgets/develop/sections/local/local_mask_overlay.dart';

import 'helpers/fake_viewport.dart';

const _size = Size(400, 300);
const _grid = SourceInfo(800, 600);
const _localId = NodeId('l_grad');
const _compId = NodeId('c_grad');

/// Ends of the gradient in C. Display coordinates (local to the overlay) are half of that, because
/// the 800×600 source is shown at 400×300 without geometry. The start is at (100, 100).
const _start = Vec2(200, 200), _end = Vec2(600, 200);

/// Center of the 400×300 viewport. The start handle is always here on screen, since the view is
/// panned to keep it centered when zooming.
const _center = Offset(200, 150);

Widget _host(ProviderContainer c, TransformationController tc, LocalMaskOverlay overlay) => UncontrolledProviderScope(
  container: c,
  child: MaterialApp(
    home: Scaffold(
      body: Align(
        alignment: Alignment.topLeft,
        child: SizedBox(
          width: 400,
          height: 300,
          child: InteractiveViewer(
            transformationController: tc,
            maxScale: 8,
            panEnabled: false,
            scaleEnabled: false,
            child: overlay,
          ),
        ),
      ),
    ),
  ),
);

void main() {
  late ProviderContainer c;
  late Directory dir;

  setUp(() async {
    SharedPreferences.setMockInitialValues({'sidecar_enabled': false});
    SourceProbe.debugClear();
    SourceProbe.debugOverride = (_) async => _grid;
    dir = Directory.systemTemp.createTempSync('lightkiln_handle_');
    c = ProviderContainer(
      overrides: [
        activeSourceInfoProvider.overrideWith((ref) => ref.watch(activeShotPathProvider) == null ? null : _grid),
        viewportRenderProvider.overrideWith(FakeViewport.new),
      ],
    );
    c.listen(documentProvider, (_, _) {});
    c.listen(debouncedDocumentProvider, (_, _) {});
    addTearDown(() {
      SourceProbe.debugOverride = null;
      try {
        dir.deleteSync(recursive: true);
      } on FileSystemException catch (_) {}
    });
  });

  Future<void> open(
    WidgetTester tester,
    double zoom, {
    LocalMaskOverlay overlay = const LocalMaskOverlay(imageDisplaySize: _size),
    SourceInfo source = _grid,
  }) async {
    await tester.runAsync(() async {
      final path = p.join(dir.path, 'a.jpg');
      File(path).writeAsBytesSync([0, 1, 2, 3]);
      await c.read(shotsNotifierProvider.notifier).addFiles([path]);
    });
    c.read(documentProvider.notifier).applyLoaded(
      EditDocument(
        source: source,
        locals: [
          LocalAdjustment(
            id: _localId,
            components: const [LinearGradientComponent(id: _compId, start: _start, end: _end)],
            effect: ParamsEffect(LocalParamValues(const {'exposure': 1})),
          ),
        ],
      ),
    );
    c.read(selectedLocalIdProvider.notifier).set(_localId);
    c.read(zoomScaleProvider.notifier).set(zoom);
    c.read(debouncedDocumentProvider);
    // The start handle, at (100, 100) in the overlay, lands on the center of the viewport after
    // zooming.
    final tc = TransformationController(
      Matrix4.diagonal3Values(zoom, zoom, 1)..setTranslationRaw(_center.dx - 100 * zoom, _center.dy - 100 * zoom, 0),
    );
    addTearDown(tc.dispose);
    await tester.pumpWidget(_host(c, tc, overlay));
    await tester.pump();
  }

  Offset viewOrigin(WidgetTester tester) => tester.getTopLeft(find.byType(InteractiveViewer));

  LinearGradientComponent docComponent() =>
      c.read(documentProvider).doc!.localById(_localId)!.componentById(_compId)! as LinearGradientComponent;

  LocalMaskOverlayPainter painter(WidgetTester tester) =>
      tester
              .widget<CustomPaint>(find.descendant(of: find.byType(LocalMaskOverlay), matching: find.byType(CustomPaint)))
              .painter!
          as LocalMaskOverlayPainter;

  /// Presses [d] logical screen pixels to the left of the start handle, on the extension of the
  /// gradient and not on its line, and drags down. Returns whether the start moved, then puts it
  /// back.
  Future<bool> hits(WidgetTester tester, double d, PointerDeviceKind kind) async {
    final g = await tester.startGesture(viewOrigin(tester) + _center - Offset(d, 0), kind: kind);
    await tester.pump();
    for (var i = 0; i < 4; i++) {
      await g.moveBy(const Offset(0, 10));
      await tester.pump(const Duration(milliseconds: 20));
    }
    await g.up();
    await tester.pump(const Duration(milliseconds: 100));
    final moved = docComponent().start != _start;
    c.read(documentProvider.notifier).apply(
      (doc) => doc.updateLocal(
        _localId,
        (l) => l.updateComponent(_compId, (_) => const LinearGradientComponent(id: _compId, start: _start, end: _end)),
      ),
      labelKeys: const ['local'],
    );
    await tester.pump(const Duration(milliseconds: 400));
    return moved;
  }

  for (final (kind, r) in [
    (PointerDeviceKind.touch, LocalMaskOverlay.kHandleHitTouch),
    (PointerDeviceKind.mouse, LocalMaskOverlay.kHandleHitPointer),
    (PointerDeviceKind.stylus, LocalMaskOverlay.kHandleHitPointer),
  ]) {
    for (final zoom in const [1.0, 8.0]) {
      testWidgets('the hit radius on screen is $r logical pixels (${kind.name}, zoom $zoom)', (tester) async {
        await open(tester, zoom);
        expect(await hits(tester, r - 2, kind), isTrue, reason: '${r - 2} px from the handle on screen should hit');
        expect(await hits(tester, r + 2, kind), isFalse, reason: '${r + 2} px from the handle on screen should not hit');
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 400));
      });
    }
  }

  testWidgets('a tap on empty space, farther from the handle than the hit radius, deselects', (tester) async {
    await open(tester, 1.0);
    expect(c.read(selectedLocalIdProvider), _localId);
    final g = await tester.startGesture(
      viewOrigin(tester) + _center - const Offset(LocalMaskOverlay.kHandleHitTouch + 20, 0),
      kind: PointerDeviceKind.touch,
    );
    await tester.pump();
    await g.up();
    await tester.pump(const Duration(milliseconds: 400));
    expect(c.read(selectedLocalIdProvider), isNull, reason: 'a tap on empty space should deselect');
    expect(docComponent().start, _start, reason: 'the handle has not moved');
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 400));
  });

  group('the item gets a brush while its handle is being dragged: this drag finishes as usual, and only then does the picture become a canvas', () {
    const brush = BrushComponent(id: NodeId('c_brush'));

    /// Drags down by 30 from the start handle, runs [then], drags another 30 and releases.
    Future<void> dragAcross(WidgetTester tester, {VoidCallback? then}) async {
      final g = await tester.startGesture(viewOrigin(tester) + _center, kind: PointerDeviceKind.mouse);
      for (var i = 0; i < 6; i++) {
        await g.moveBy(const Offset(0, 10));
        await tester.pump(const Duration(milliseconds: 20));
        expect(c.read(isUserDraggingSliderProvider), isTrue);
        if (i == 2) then?.call();
      }
      await g.up();
      await tester.pump(const Duration(milliseconds: 400));
      expect(c.read(isUserDraggingSliderProvider), isFalse);
      // 60 on screen = 120 in C.
      expect(docComponent().start, _start + const Vec2(0, 120));
      expect(FakeViewport.of(c).log, isNot(contains('start')));

      final stroke = await tester.startGesture(viewOrigin(tester) + const Offset(300, 250), kind: PointerDeviceKind.mouse);
      await tester.pump();
      expect(FakeViewport.of(c).log, contains('start'));
      await stroke.cancel();
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 400));
    }

    testWidgets('added by another finger', (tester) async {
      await open(tester, 1.0);
      await dragAcross(
        tester,
        then: () => c.read(documentProvider.notifier).apply(
          (doc) => doc.updateLocal(_localId, (l) => l.addComponent(brush)),
          labelKeys: const ['local'],
        ),
      );
    });

    testWidgets('already there, but selected only during the drag', (tester) async {
      await open(tester, 1.0);
      c.read(documentProvider.notifier).applyLoaded(
        c.read(documentProvider).doc!.updateLocal(_localId, (l) => l.addComponent(brush)),
      );
      c.read(selectedLocalIdProvider.notifier).set(null);
      await tester.pump(const Duration(milliseconds: 100));
      await dragAcross(tester);
      expect(c.read(selectedLocalIdProvider), _localId);
    });
  });

  testWidgets('a preset brush shows no handles', (tester) async {
    await open(tester, 1.0);
    expect(painter(tester).locals, hasLength(1));
    await open(tester, 1.0, overlay: LocalMaskOverlay(imageDisplaySize: _size, presetPlacement: (_) => null));
    expect(painter(tester).locals, isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 400));
  });

  testWidgets('a preset brush grabs no handle on a photo that cannot be edited', (tester) async {
    // Edits made for another size of the photo are read-only, and the overlay is no canvas then.
    await open(
      tester,
      1.0,
      overlay: LocalMaskOverlay(imageDisplaySize: _size, presetPlacement: (_) => null),
      source: const SourceInfo(804, 600),
    );
    expect(c.read(documentProvider).readOnly, isTrue);
    c.read(selectedLocalIdProvider.notifier).set(null);
    await tester.pump();

    final g = await tester.startGesture(viewOrigin(tester) + _center, kind: PointerDeviceKind.mouse);
    await tester.pump();
    await g.moveBy(const Offset(0, 10));
    await tester.pump(const Duration(milliseconds: 20));
    expect(c.read(isUserDraggingSliderProvider), isFalse);
    await g.up();
    await tester.pump(const Duration(milliseconds: 400));
    expect(c.read(selectedLocalIdProvider), isNull);
    expect(c.read(selectedComponentIdProvider), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 400));
  });

  for (final zoom in const [1.0, 8.0]) {
    testWidgets('during a drag the handle is drawn at the pointer without waiting for the throttled document (zoom $zoom)', (tester) async {
      await open(tester, zoom);
      final o = viewOrigin(tester);
      var pos = o + _center;
      final g = await tester.startGesture(pos, kind: PointerDeviceKind.touch);
      await tester.pump();
      // Exceed the drag threshold first to start the drag.
      pos += const Offset(0, 30);
      await g.moveTo(pos);
      await tester.pump(const Duration(milliseconds: 50));
      var stale = 0;
      for (var i = 0; i < 5; i++) {
        pos += const Offset(3, 7);
        await g.moveTo(pos);
        // No time passes, so the throttled document has usually not arrived, yet the handle is
        // already at the pointer.
        await tester.pump();
        final shown = painter(tester).locals.single.componentById(_compId)! as LinearGradientComponent;
        // Screen → overlay: subtract the pan of the viewport and divide by the zoom. Overlay → C:
        // multiply by 2.
        final local = Offset(
          (pos.dx - o.dx - (_center.dx - 100 * zoom)) / zoom,
          (pos.dy - o.dy - (_center.dy - 100 * zoom)) / zoom,
        );
        expect(shown.start.x, closeTo(local.dx * 2, 1e-6), reason: 'move ${i + 1}: the handle is not at the pointer');
        expect(shown.start.y, closeTo(local.dy * 2, 1e-6), reason: 'move ${i + 1}: the handle is not at the pointer');
        final throttled = c.read(debouncedDocumentProvider)!.localById(_localId)!.componentById(_compId)!;
        if (!identical(throttled, shown)) stale++;
      }
      expect(stale, greaterThan(0), reason: 'this test is about the moments when the throttled document has not arrived');
      await g.up();
      await tester.pump(const Duration(milliseconds: 200));
      final fin = painter(tester).locals.single.componentById(_compId)! as LinearGradientComponent;
      expect(fin.start, docComponent().start, reason: 'after the release the handle is where the document says');
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 400));
    });
  }
}
