// Zoom and pan of the preview area agree with the providers.
//
// Zoom and pan live in the controller of InteractiveViewer, which publishes them as
// `zoomScaleProvider` and `viewportTransformProvider`. Tiles choose their level and what is visible
// from these, and the brush cursor and the committed radius are divided by them. The widget
// (PreviewZoomView) is rebuilt when the image changes, since `_PreviewContent` is keyed by
// `ObjectKey(uiImage)`. The new controller starts at fit. If the providers kept the 3× of the
// previous widget, tiles would draw only the small part of the old viewport, and a stroke would
// have a third of the chosen radius.
//
// Rules:
// - A rebuild within the same picture (same photo and output size) keeps zoom and pan. This covers
//   a new image (PPG → AHD), the color picker, full screen, and entering or leaving the comparison
//   or the watermark preview.
// - A change of the photo or of the output size (committed crop) resets to fit and publishes the
//   new values.
//
// Uses the real widget and real gestures: zooms in with the mouse wheel, which InteractiveViewer
// handles itself, and paints a stroke on the LocalMaskOverlay inside it.

import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/preview_zoom.dart';
import 'package:lightkiln/services/image/source_probe.dart';
import 'package:lightkiln/state/providers.dart';
import 'package:lightkiln/widgets/develop/sections/local/local_mask_overlay.dart';
import 'package:lightkiln/widgets/preview/preview_area.dart';

import '../helpers/temp_dir.dart';

const _grid = SourceInfo(800, 600);

/// The viewport is higher than the picture, which is centered with 50 left above and below, as in
/// the real preview area.
const _viewport = Size(400, 400);
const _display = Size(400, 300);

const _localId = NodeId('l_brush');
const _viewA = ('view', 'a.jpg', 800.0, 600.0);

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
    dir = Directory.systemTemp.createTempSync('lightkiln_zoom_view_');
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
      try {
        dir.deleteSync(recursive: true);
      } on FileSystemException catch (_) {}
    });
  });

  Future<void> open(WidgetTester tester) async {
    await tester.runAsync(() async {
      final path = p.join(dir.path, 'a.jpg');
      File(path).writeAsBytesSync([0, 1, 2, 3]);
      await c.read(shotsNotifierProvider.notifier).addFiles([path]);
    });
    c.read(documentProvider.notifier).applyLoaded(
      EditDocument(
        source: _grid,
        locals: [
          LocalAdjustment(
            id: _localId,
            components: const [BrushComponent(id: NodeId('c_brush'))],
            effect: ParamsEffect(LocalParamValues(const {'exposure': 1})),
          ),
        ],
      ),
    );
    c.read(developToolProvider.notifier).set(DevelopTool.local);
    c.read(selectedLocalIdProvider.notifier).set(_localId);
  }

  /// A change of [imageKey] rebuilds the whole widget. In the real preview area this is
  /// `ObjectKey(uiImage)` or a move to another place in the tree.
  Widget host({
    required Object imageKey,
    required Object viewKey,
    Size viewport = _viewport,
    Size display = _display,
  }) => UncontrolledProviderScope(
    container: c,
    child: MaterialApp(
      home: Scaffold(
        body: Align(
          alignment: Alignment.topLeft,
          child: SizedBox.fromSize(
            size: viewport,
            child: KeyedSubtree(
              key: ValueKey(imageKey),
              child: PreviewZoomView(
                onTapNoZoom: () {},
                viewKey: viewKey,
                displaySize: display,
                child: Center(
                  child: SizedBox.fromSize(
                    size: display,
                    child: LocalMaskOverlay(imageDisplaySize: display),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    ),
  );

  Matrix4 controller(WidgetTester tester) =>
      tester.widget<InteractiveViewer>(find.byType(InteractiveViewer)).transformationController!.value;
  double zoom() => c.read(zoomScaleProvider);
  Matrix4 published() => c.read(viewportTransformProvider);

  /// The transform on screen and the one in the providers are the same.
  void expectConsistent(WidgetTester tester, String where) {
    final m = controller(tester);
    expect(published(), m, reason: '$where: viewportTransformProvider differs from the controller');
    expect(zoom(), closeTo(m.getMaxScaleOnAxis(), 1e-9), reason: '$where: zoomScaleProvider differs from the controller');
  }

  /// Zooms by [factor] with the mouse wheel at [at] (viewport coordinates).
  Future<void> zoomAt(WidgetTester tester, Offset at, double factor) async {
    final pointer = TestPointer(7, PointerDeviceKind.mouse);
    await tester.sendEventToBinding(pointer.hover(at));
    await tester.sendEventToBinding(pointer.scroll(Offset(0, -200 * math.log(factor))));
    await tester.pump();
  }

  /// Paints a stroke and returns the committed radius in C pixels.
  Future<double> strokeRadius(WidgetTester tester) async {
    BrushComponent brush() =>
        c.read(documentProvider).doc!.localById(_localId)!.components.single as BrushComponent;
    final before = brush().strokes.length;
    final g = await tester.startGesture(const Offset(100, 200), kind: PointerDeviceKind.touch);
    for (var i = 0; i < 10; i++) {
      await g.moveBy(const Offset(12, 0));
      await tester.pump(const Duration(milliseconds: 8));
    }
    await g.up();
    await tester.pump();
    expect(brush().strokes, hasLength(before + 1));
    return brush().strokes.last.radius;
  }

  /// The point of the picture seen in the center of the viewport (0..1, relative to the displayed
  /// picture).
  Offset centerOnImage(Matrix4 m, Size viewport, Size display) {
    final s = m.getMaxScaleOnAxis(), t = m.getTranslation();
    double axis(double t0, double v, double d) => ((v / 2 - t0) / s - (v - d) / 2) / d;
    return Offset(axis(t.x, viewport.width, display.width), axis(t.y, viewport.height, display.height));
  }

  // The default brush size is 3% of the output width.
  const selected = 0.03 * 800;

  testWithDir('another photo after zooming in to 3×: the screen is at fit, both providers reset, and a stroke has the chosen size', (tester) async {
    await open(tester);
    await tester.pumpWidget(host(imageKey: 'A', viewKey: _viewA));
    await tester.pump();
    await zoomAt(tester, const Offset(120, 180), 3);
    expect(zoom(), closeTo(3, 1e-6));
    expectConsistent(tester, 'after zooming in');
    expect(await strokeRadius(tester), closeTo(selected / 3, 1e-6), reason: 'a stroke painted at 3× has the same size on screen');

    // Another photo: a new uiImage object, so the widget is rebuilt.
    await tester.pumpWidget(host(imageKey: 'B', viewKey: ('view', 'b.jpg', 800.0, 600.0)));
    await tester.pump();
    expect(controller(tester), Matrix4.identity(), reason: 'another photo: fit');
    expectConsistent(tester, 'after changing the photo');
    expect(zoom(), 1.0);
    expect(await strokeRadius(tester), closeTo(selected, 1e-6), reason: 'the committed radius equals the chosen size');
    await tester.pump(const Duration(seconds: 1));
  });

  testWithDir('new uiImage for the same photo (PPG → AHD), or the widget moves in the tree (color picker, full screen): zoom and pan are kept', (tester) async {
    await open(tester);
    await tester.pumpWidget(host(imageKey: 'A-ppg', viewKey: _viewA));
    await tester.pump();
    await zoomAt(tester, const Offset(300, 120), 3);
    final before = controller(tester).clone();
    expect(before.getMaxScaleOnAxis(), closeTo(3, 1e-6));
    expect(before.getTranslation().x, lessThan(-100), reason: 'the zoom center is not the top left corner, so there is a pan');

    await tester.pumpWidget(host(imageKey: 'A-ahd', viewKey: _viewA));
    await tester.pump();
    expect(controller(tester), before, reason: 'same picture: zoom and pan are kept exactly');
    expectConsistent(tester, 'after a rebuild with the same photo');
    expect(await strokeRadius(tester), closeTo(selected / 3, 1e-6));
    await tester.pump(const Duration(seconds: 1));
  });

  testWithDir('widget rebuilt while panning with the middle button: the release causes no error, and the next press pans as usual', (tester) async {
    await open(tester);
    await tester.pumpWidget(host(imageKey: 'A-ppg', viewKey: _viewA));
    await tester.pump();
    await zoomAt(tester, const Offset(200, 200), 3);

    /// Holds the middle button and drags to the left without releasing. The picture has followed.
    Future<TestGesture> pan() async {
      final before = controller(tester).getTranslation().x;
      final g = await tester.startGesture(
        const Offset(200, 200),
        kind: PointerDeviceKind.mouse,
        buttons: kMiddleMouseButton,
      );
      for (var i = 0; i < 5; i++) {
        await g.moveBy(const Offset(-12, 0));
        await tester.pump(const Duration(milliseconds: 16));
      }
      expect(controller(tester).getTranslation().x, lessThan(before - 40));
      return g;
    }

    final held = await pan();
    await tester.pumpWidget(host(imageKey: 'A-ahd', viewKey: _viewA));
    await tester.pump();
    await held.up();
    await tester.pump();
    expect(tester.takeException(), isNull);
    await (await pan()).up();
    await tester.pump(const Duration(seconds: 1));
    expectConsistent(tester, 'another pan after the rebuild');
  });

  testWithDir('output size changed without a rebuild (committed crop): resets and publishes', (tester) async {
    await open(tester);
    await tester.pumpWidget(host(imageKey: 'A', viewKey: _viewA));
    await tester.pump();
    await zoomAt(tester, const Offset(300, 120), 3);
    expect(zoom(), closeTo(3, 1e-6));

    const cropped = Size(300, 300);
    await tester.pumpWidget(
      host(imageKey: 'A', viewKey: ('view', 'a.jpg', 600.0, 600.0), display: cropped),
    );
    await tester.pump();
    expect(controller(tester), Matrix4.identity());
    expectConsistent(tester, 'after the output size changed');
    expect(zoom(), 1.0);

    // Back to the original output size (crop undone) is another picture too, so the earlier 3× does
    // not come back.
    await tester.pumpWidget(host(imageKey: 'A', viewKey: _viewA));
    await tester.pump();
    expect(controller(tester), Matrix4.identity());
    expectConsistent(tester, 'after undoing the crop');
    await tester.pump(const Duration(seconds: 1));
  });

  testWithDir('viewport size changed (into full screen and back): the picture keeps its size on screen, the same point stays in the center of the viewport, and it stays in bounds', (tester) async {
    tester.view.physicalSize = const Size(1200, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await open(tester);
    await tester.pumpWidget(host(imageKey: 'small', viewKey: _viewA));
    await tester.pump();
    await zoomAt(tester, const Offset(290, 240), 3);
    final small = controller(tester).clone();
    final at = centerOnImage(small, _viewport, _display);

    // Full screen: viewport 800×700, picture 800×600.
    const bigViewport = Size(800, 700), bigDisplay = Size(800, 600);
    await tester.pumpWidget(
      host(imageKey: 'fullscreen', viewKey: _viewA, viewport: bigViewport, display: bigDisplay),
    );
    await tester.pump();
    final big = controller(tester);
    expect(big.getMaxScaleOnAxis(), closeTo(1.5, 1e-6), reason: 'the picture at fit is twice as large, so the zoom is half of what it was');
    final atBig = centerOnImage(big, bigViewport, bigDisplay);
    expect(atBig.dx, closeTo(at.dx, 1e-6));
    expect(atBig.dy, closeTo(at.dy, 1e-6));
    expectConsistent(tester, 'after entering full screen');

    // Leave full screen.
    await tester.pumpWidget(host(imageKey: 'small again', viewKey: _viewA));
    await tester.pump();
    final back = controller(tester);
    expect(back.getMaxScaleOnAxis(), closeTo(3, 1e-6));
    expect(back.getTranslation().x, closeTo(small.getTranslation().x, 1e-6));
    expect(back.getTranslation().y, closeTo(small.getTranslation().y, 1e-6));
    expectConsistent(tester, 'after leaving full screen');
    await tester.pump(const Duration(seconds: 1));
  });

  test('another viewport: the pan stays in bounds (the zoomed content covers the viewport)', () {
    PreviewFrame frame(Size viewport, Size display) => PreviewFrame(viewport: viewport, display: display, dpr: 3);
    final from = frame(_viewport, _display);
    // Panned to the bottom right corner in the small viewport.
    const s = 4.0;
    final m = Matrix4.identity()
      ..translateByDouble(-(s - 1) * 400, -(s - 1) * 400, 0, 1)
      ..scaleByDouble(s, s, 1, 1);
    for (final (viewport, display) in [
      (const Size(900, 500), const Size(666, 500)),
      (const Size(300, 700), const Size(300, 225)),
      (const Size(400, 400), const Size(400, 300)),
    ]) {
      final r = frame(viewport, display).refit(m, from);
      final z = r.getMaxScaleOnAxis();
      expect(z * display.width, closeTo(s * _display.width, 1e-9), reason: 'the picture keeps its size on screen');
      final t = r.getTranslation();
      expect(t.x, inInclusiveRange(-(z - 1) * viewport.width - 1e-9, 0), reason: '$viewport');
      expect(t.y, inInclusiveRange(-(z - 1) * viewport.height - 1e-9, 0), reason: '$viewport');
    }
    // Not zoomed in: simply fit.
    expect(
      frame(const Size(900, 500), const Size(666, 500)).refit(Matrix4.identity(), from),
      Matrix4.identity(),
    );
  });
}
