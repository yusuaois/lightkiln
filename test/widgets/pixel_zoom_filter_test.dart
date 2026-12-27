// From a zoom of 200% on, L0 tiles, L0 mask tiles and a whole image that is itself L0 use nearest
// neighbor without anti-aliasing. Everything else stays smooth.
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/preview_zoom.dart';
import 'package:lightkiln/render/tiles/tile_id.dart';
import 'package:lightkiln/state/providers.dart';
import 'package:lightkiln/widgets/preview/hi_res_tile_grid_layer.dart';
import 'package:lightkiln/widgets/preview/mask_hint_layer.dart';
import 'package:lightkiln/widgets/preview/viewport_base_layer.dart';

const _output = SourceInfo(1600, 1200);
const _display = Size(400, 300);

class _Source extends HiResSourceNotifier {
  _Source(this.image);
  final ui.Image image;
  @override
  ui.Image? build() => image;
}

class _View extends ViewportRenderNotifier {
  _View(this.initial);
  final ViewportRenderState initial;
  @override
  ViewportRenderState build() => initial;
  @override
  void attachBase() {}
  @override
  void detachBase() {}
}

/// Records only the filter used for each image draw.
class _Canvas implements Canvas {
  final drawn = <(ui.Image, FilterQuality, bool)>[];

  @override
  void drawImageRect(ui.Image image, Rect src, Rect dst, Paint paint) =>
      drawn.add((image, paint.filterQuality, paint.isAntiAlias));

  @override
  void noSuchMethod(Invocation i) {}
}

ui.Image _image(int w, int h) {
  final rec = ui.PictureRecorder();
  Canvas(rec).drawColor(Colors.white, BlendMode.src);
  final pic = rec.endRecording();
  final img = pic.toImageSync(w, h);
  pic.dispose();
  addTearDown(img.dispose);
  return img;
}

void main() {
  final dpr = ui.PlatformDispatcher.instance.views.first.devicePixelRatio;
  final oneToOne = _output.width / (_display.width * dpr);
  const t0 = TileId(TileSpace.output, 0, 0, 0), t1 = TileId(TileSpace.output, 1, 0, 0);
  const t0b = TileId(TileSpace.output, 0, 1, 0);
  const smooth = FilterQuality.medium, nearest = FilterQuality.none;

  // An output of 1600×1200 is split into several tiles.
  setUp(() {
    TileLayer.debugTileEdge = 400;
    TileLayer.debugSingleTileMaxEdge = 512;
  });
  tearDown(() {
    TileLayer.debugTileEdge = null;
    TileLayer.debugSingleTileMaxEdge = null;
  });

  ProviderContainer container(ViewportRenderState state, {SourceInfo source = _output}) {
    final c = ProviderContainer(
      overrides: [
        hiResSourceProvider.overrideWith(() => _Source(_image(16, 12))),
        viewportRenderProvider.overrideWith(() => _View(state)),
        renderDocumentProvider.overrideWith((ref) => EditDocument(source: source)),
      ],
    );
    addTearDown(c.dispose);
    c.read(hiResDisplaySizeProvider.notifier).set(_display);
    return c;
  }

  Future<void> pump(WidgetTester tester, ProviderContainer c, Widget layer) => tester.pumpWidget(
    UncontrolledProviderScope(
      container: c,
      child: MaterialApp(
        home: Align(
          alignment: Alignment.topLeft,
          child: SizedBox.fromSize(size: _display, child: layer),
        ),
      ),
    ),
  );

  /// Runs the current painter once and returns the filter and anti-aliasing used for each image.
  Map<ui.Image, (FilterQuality, bool)> paints(WidgetTester tester, Type layer) {
    final canvas = _Canvas();
    tester
        .widget<CustomPaint>(find.descendant(of: find.byType(layer), matching: find.byType(CustomPaint)))
        .painter!
        .paint(canvas, _display);
    return {for (final (i, q, aa) in canvas.drawn) i: (q, aa)};
  }

  test('the threshold is 200%, and it changes only when crossed', () {
    final c = container(const ViewportRenderState());
    var changes = 0;
    c.listen(pixelZoomProvider, (_, _) => changes++);
    final zoom = c.read(zoomScaleProvider.notifier);
    zoom.set(oneToOne * 1.99);
    expect(c.read(pixelZoomProvider), isFalse);
    zoom.set(oneToOne * 2);
    expect(c.read(pixelZoomProvider), isTrue);
    for (var i = 0; i < 50; i++) {
      zoom.set(oneToOne * (2 + i * 0.1));
      c.read(pixelZoomProvider);
    }
    zoom.set(oneToOne * 1.5);
    expect(c.read(pixelZoomProvider), isFalse);
    expect(changes, 2);
  });

  testWidgets('image tiles: all smooth at 199%; at 200% only L0 (and the live L0) changes', (tester) async {
    final a = _image(4, 4), b = _image(4, 4), live = _image(4, 4);
    final c = container(ViewportRenderState(tiles: {t0: a, t1: b}, liveTiles: {t0b: live}));
    c.read(zoomScaleProvider.notifier).set(oneToOne * 1.99);
    await pump(tester, c, const HiResTileGridLayer(displaySize: _display));
    expect(paints(tester, HiResTileGridLayer), {a: (smooth, true), b: (smooth, true), live: (smooth, true)});
    c.read(zoomScaleProvider.notifier).set(oneToOne * 2);
    await tester.pump();
    expect(paints(tester, HiResTileGridLayer), {a: (nearest, false), b: (smooth, true), live: (nearest, false)});
  });

  testWidgets('whole image: changes only when it is itself L0; a value set by the measuring hook takes precedence', (tester) async {
    final small = _image(800, 600), full = _image(1600, 1200);
    for (final (img, at200) in [(small, smooth), (full, nearest)]) {
      final c = container(ViewportRenderState(base: img));
      c.read(zoomScaleProvider.notifier).set(oneToOne * 1.99);
      await tester.pumpWidget(const SizedBox());
      await pump(tester, c, const ViewportBaseLayer());
      FilterQuality now() => tester.widget<RawImage>(find.byType(RawImage)).filterQuality;
      expect(now(), smooth);
      c.read(zoomScaleProvider.notifier).set(oneToOne * 2);
      await tester.pump();
      expect(now(), at200);
      expect(tester.widget<RawImage>(find.byType(RawImage)).isAntiAlias, isFalse);
    }
    ViewportBaseLayer.debugFilterQuality = FilterQuality.low;
    addTearDown(() => ViewportBaseLayer.debugFilterQuality = null);
    final c = container(ViewportRenderState(base: full));
    c.read(zoomScaleProvider.notifier).set(oneToOne * 2);
    await tester.pumpWidget(const SizedBox());
    await pump(tester, c, const ViewportBaseLayer());
    expect(tester.widget<RawImage>(find.byType(RawImage)).filterQuality, FilterQuality.low);
  });

  testWidgets('small image that is already at 300% when fit: smooth at fit, nearest neighbor one zoom step in, and smooth again back at fit', (tester) async {
    final w = (_display.width * dpr / 3).round(), h = (w * 0.75).round();
    final c = container(ViewportRenderState(base: _image(w, h)), source: SourceInfo(w, h));
    final frame = PreviewFrame(
      viewport: _display,
      display: _display,
      output: Size(w.toDouble(), h.toDouble()),
      dpr: dpr,
    );
    expect(frame.ratioOf(1), closeTo(3, 0.01));
    await pump(tester, c, const ViewportBaseLayer());
    FilterQuality now() => tester.widget<RawImage>(find.byType(RawImage)).filterQuality;
    expect(now(), smooth);
    for (final (zoom, want) in [(kFitZoomTolerance, smooth), (frame.stepUp(1), nearest), (1.0, smooth)]) {
      c.read(zoomScaleProvider.notifier).set(zoom);
      await tester.pump();
      expect(now(), want, reason: '$zoom');
    }
  });

  testWidgets('mask hint: L0 tiles and a whole L0 image change, coarser ones do not, and none is anti-aliased', (tester) async {
    const low = FilterQuality.low;
    final a = _image(4, 4), b = _image(4, 4), small = _image(800, 600), full = _image(1600, 1200);
    for (final (base, at200) in [(small, low), (full, nearest)]) {
      final c = container(
        ViewportRenderState(maskLocal: const NodeId('l'), maskBase: base, maskTiles: {t0: a, t1: b}),
      );
      c.read(zoomScaleProvider.notifier).set(oneToOne * 1.99);
      await tester.pumpWidget(const SizedBox());
      await pump(tester, c, const MaskHintLayer(displaySize: _display));
      expect(paints(tester, MaskHintLayer), {a: (low, false), b: (low, false), base: (low, false)});
      c.read(zoomScaleProvider.notifier).set(oneToOne * 2);
      await tester.pump();
      expect(paints(tester, MaskHintLayer), {a: (nearest, false), b: (low, false), base: (at200, false)});
    }
  });
}
