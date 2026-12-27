// How viewKey is wired inside PreviewArea, that is, which key the view state follows.
//
// `preview_zoom_view_test.dart` tests what `PreviewZoomView` does with a given viewKey. This file
// tests what PreviewArea gives it: the state of `imageNotifierProvider` → `_PreviewContent` (keyed
// by `ObjectKey(uiImage)`, so a new uiImage object rebuilds all of it) → the viewKey in
// `_buildCroppedPreview`, made of the photo path, output width and output height →
// `PreviewZoomView`.
//
// With the real PreviewArea, the real document state and real gestures (zoom with the mouse wheel):
// - After zooming in to 3×, the same photo gets a new uiImage object (PPG → AHD, pixels attached):
//   zoom and pan are kept, and both providers agree with the controller.
// - Another photo: resets to fit, and the providers have the new values.
// - A crop is committed (the output size changes without a rebuild of the widget): resets.
//
// Only what does not belong to this wiring is a fake:
// - the image state, a `DecodedImageState` without decoding
// - the main preview render, a `ViewportRenderNotifier` that draws nothing, since only the view
//   transform matters here
// - the shader registry, which is empty
import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/geometry_chain.dart';
import 'package:lightkiln/render/graph/shader_registry.dart';
import 'package:lightkiln/services/image/source_probe.dart';
import 'package:lightkiln/state/providers.dart';
import 'package:lightkiln/widgets/preview/preview_area.dart';

const _grid = SourceInfo(800, 600);

/// The size of the preview area (viewport). An 800×600 picture fits into it as 400×300.
const _viewport = Size(400, 400);

class _Image extends ImageNotifier {
  _Image(this.first);
  final DecodedImageState first;

  @override
  Future<DecodedImageState?> build() async => first;

  void show(DecodedImageState s) => state = AsyncData(s);
}

/// A main preview that draws nothing. Attaching and detaching are called as usual, and the state is
/// always empty.
class _NoRender extends ViewportRenderNotifier {
  @override
  ViewportRenderState build() => const ViewportRenderState();

  @override
  void attachBase() {}

  @override
  void detachBase() {}
}

void main() {
  late ProviderContainer c;
  late Directory dir;
  late _Image images;
  final made = <ui.Image>[];

  setUp(() async {
    SharedPreferences.setMockInitialValues({'sidecar_enabled': false});
    SourceProbe.debugClear();
    SourceProbe.debugOverride = (_) async => _grid;
    dir = Directory.systemTemp.createTempSync('lightkiln_preview_area_');
    addTearDown(() {
      SourceProbe.debugOverride = null;
      for (final i in made) {
        i.dispose();
      }
      made.clear();
      try {
        dir.deleteSync(recursive: true);
      } on FileSystemException catch (_) {}
    });
  });

  Future<ui.Image> newImage(WidgetTester tester) async {
    late ui.Image image;
    await tester.runAsync(() async {
      final done = Completer<ui.Image>();
      ui.decodeImageFromPixels(Uint8List(8 * 6 * 4), 8, 6, ui.PixelFormat.rgba8888, done.complete);
      image = await done.future;
    });
    made.add(image);
    return image;
  }

  DecodedImageState decoded(String path, ui.Image image, {bool preliminary = false}) => DecodedImageState(
    path: path,
    uiImage: image,
    width: _grid.width,
    height: _grid.height,
    bitsPerChannel: 8,
    decodeTime: Duration.zero,
    convertTime: Duration.zero,
    isPreliminary: preliminary,
  );

  /// Imports two images, selects the first, lays out PreviewArea and shows the first.
  Future<(String, String)> start(WidgetTester tester) async {
    final a = p.join(dir.path, 'a.jpg'), b = p.join(dir.path, 'b.jpg');
    final first = await newImage(tester);
    c = ProviderContainer(
      overrides: [
        activeSourceInfoProvider.overrideWith((ref) => ref.watch(activeShotPathProvider) == null ? null : _grid),
        imageNotifierProvider.overrideWith(() => images = _Image(decoded(a, first, preliminary: true))),
        viewportRenderProvider.overrideWith(_NoRender.new),
        shaderRegistryProvider.overrideWith((ref) async => ShaderRegistry.of(const {})),
      ],
    );
    addTearDown(c.dispose);
    c.listen(documentProvider, (_, _) {});
    await tester.runAsync(() async {
      File(a).writeAsBytesSync([0, 1, 2, 3]);
      File(b).writeAsBytesSync([0, 1, 2, 3]);
      await c.read(shotsNotifierProvider.notifier).addFiles([a, b]);
    });
    final shots = c.read(shotsNotifierProvider.notifier);
    c.read(selectShotProvider)(shots.shotByPath(a)!);
    c.read(documentProvider.notifier).applyLoaded(const EditDocument(source: _grid));
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: c,
        child: MaterialApp(
          home: Scaffold(
            body: Align(
              alignment: Alignment.topLeft,
              child: SizedBox.fromSize(size: _viewport, child: const PreviewArea()),
            ),
          ),
        ),
      ),
    );
    await settle(tester);
    expect(find.byType(PreviewZoomView), findsOneWidget, reason: 'PreviewArea shows the main preview');
    return (a, b);
  }

  Matrix4 controller(WidgetTester tester) =>
      tester.widget<InteractiveViewer>(find.byType(InteractiveViewer)).transformationController!.value;
  Object viewKey(WidgetTester tester) => tester.widget<PreviewZoomView>(find.byType(PreviewZoomView)).viewKey;
  Object zoomViewState(WidgetTester tester) => tester.state(find.byType(PreviewZoomView));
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

  testWidgets('zoomed in 3×, then a new uiImage for the same photo (PPG → AHD, pixels attached): zoom and pan are kept; another photo: resets', (tester) async {
    final (a, b) = await start(tester);
    expect(controller(tester), Matrix4.identity());

    await zoomAt(tester, const Offset(300, 120), 3);
    final zoomed = controller(tester).clone();
    expect(zoomed.getMaxScaleOnAxis(), closeTo(3, 1e-6));
    expect(zoomed.getTranslation().x, lessThan(-100), reason: 'the zoom center is not the top left corner, so there is a pan');
    expectConsistent(tester, 'after zooming in');

    // The same photo with a new uiImage object: the key of _PreviewContent changes, and
    // PreviewZoomView is rebuilt.
    final before = zoomViewState(tester);
    images.show(decoded(a, await newImage(tester)));
    await settle(tester);
    expect(identical(zoomViewState(tester), before), isFalse, reason: 'the widget was rebuilt (new controller)');
    expect(controller(tester), zoomed, reason: 'new image of the same photo: zoom and pan are kept exactly');
    expectConsistent(tester, 'after a new image of the same photo');
    expect(viewKey(tester), ('view', a, 800.0, 600.0), reason: 'still the same picture');

    // Another change (AHD after the pixels were attached): still kept.
    images.show(decoded(a, await newImage(tester)));
    await settle(tester);
    expect(controller(tester), zoomed);
    expectConsistent(tester, 'after the second new image');

    // Another photo.
    c.read(selectShotProvider)(c.read(shotsNotifierProvider.notifier).shotByPath(b)!);
    c.read(documentProvider.notifier).applyLoaded(const EditDocument(source: _grid));
    images.show(decoded(b, await newImage(tester)));
    await settle(tester);
    expect(controller(tester), Matrix4.identity(), reason: 'another photo: fit');
    expect(zoom(), 1.0);
    expect(published(), Matrix4.identity());
    expectConsistent(tester, 'after changing the photo');
    expect(viewKey(tester), ('view', b, 800.0, 600.0));

    // Back to the first photo. That is a change of the photo too, so the earlier 3× does not come
    // back.
    c.read(selectShotProvider)(c.read(shotsNotifierProvider.notifier).shotByPath(a)!);
    images.show(decoded(a, await newImage(tester)));
    await settle(tester);
    expect(controller(tester), Matrix4.identity());
    expectConsistent(tester, 'after returning to the first photo');
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('zoomed in 3×, then a crop is committed (the output size changes without a rebuild): resets and publishes; a new image of the same photo later does not bring back 3×', (tester) async {
    final (a, _) = await start(tester);
    await zoomAt(tester, const Offset(300, 120), 3);
    expect(zoom(), closeTo(3, 1e-6));
    final before = zoomViewState(tester);

    // Committing a crop changes the crop frame of the document, which is what commitCrop writes.
    // The output goes from 800×600 to 400×600.
    c.read(documentProvider.notifier).apply(
      (d) => d.copyWith(geometry: d.geometry.copyWith(crop: const CropBox(x: 0.25, y: 0, width: 0.5, height: 1))),
    );
    await settle(tester);
    expect(identical(zoomViewState(tester), before), isTrue, reason: 'same uiImage: the widget was not rebuilt, only viewKey changed');
    expect(controller(tester), Matrix4.identity(), reason: 'the output size changed: fit');
    expect(zoom(), 1.0);
    expectConsistent(tester, 'after committing the crop');
    expect(viewKey(tester), ('view', a, 400.0, 600.0));

    // Zooms in on the cropped picture and then changes the image (AHD). What is kept is the
    // transform from after the crop.
    await zoomAt(tester, const Offset(200, 200), 2);
    final zoomed = controller(tester).clone();
    expect(zoomed.getMaxScaleOnAxis(), closeTo(2, 1e-6));
    images.show(decoded(a, await newImage(tester)));
    await settle(tester);
    expect(controller(tester), zoomed);
    expectConsistent(tester, 'new image after the crop');

    // Undoing the crop returns to the previous output size, which is another picture too.
    c.read(documentProvider.notifier).undo();
    await settle(tester);
    expect(controller(tester), Matrix4.identity(), reason: 'crop undone: the output size returns, which is another picture too');
    expectConsistent(tester, 'after undoing the crop');
    expect(viewKey(tester), ('view', a, 800.0, 600.0));
    await tester.pump(const Duration(seconds: 1));
  });
}

/// Runs the pumps after a rebuild: provider updates, the publishing that PreviewZoomView delays by
/// one frame, and the size that PreviewArea sets in a microtask.
Future<void> settle(WidgetTester tester) async {
  for (var i = 0; i < 4; i++) {
    await tester.pump(const Duration(milliseconds: 40));
  }
}
