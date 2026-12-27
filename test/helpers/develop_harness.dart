// Puts the real develop page (DevelopScreen) into a test. Images are not decoded and the main
// preview is not drawn; everything else is real (document, photo list, shortcuts, focus, gestures
// on the preview area).
import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/theme/app_theme.dart';
import 'package:lightkiln/native/raw_bridge.dart';
import 'package:lightkiln/render/graph/shader_registry.dart';
import 'package:lightkiln/render/thumbnail_renderer.dart';
import 'package:lightkiln/screens/develop_screen.dart';
import 'package:lightkiln/services/image/source_probe.dart';
import 'package:lightkiln/state/providers.dart';
import 'package:lightkiln/widgets/app/window_frame.dart';
import 'package:lightkiln/widgets/preview/crop_overlay.dart';
import 'package:lightkiln/widgets/preview/preview_area.dart';

/// The photo in the crop editor. [CropOverlay] itself fills the preview area.
final cropPhoto = find.descendant(of: find.byType(CropOverlay), matching: find.byType(CustomPaint));

class _Image extends ImageNotifier {
  _Image(this.first);
  final DecodedImageState first;

  @override
  Future<DecodedImageState?> build() async => first;

  void show(DecodedImageState s) => state = AsyncData(s);
}

class _NoRender extends ViewportRenderNotifier {
  @override
  ViewportRenderState build() => const ViewportRenderState();

  @override
  void attachBase() {}

  @override
  void detachBase() {}
}

/// Never connects to a camera. The real one still reads its own state when the container is
/// disposed.
class _NoCamera extends CameraNotifier {
  @override
  CameraState build() => const CameraState();
}

/// Does not listen for image or shader changes. The real one still reads its own state when the
/// container is disposed.
class _Thumbnails extends ThumbnailRenderer {
  @override
  ThumbnailRenderState build() => const ThumbnailRenderState();
}

class DevelopHarness {
  DevelopHarness._(this.tester, this.source, this.c, this.a, this.b);

  final WidgetTester tester;
  final SourceInfo source;
  final ProviderContainer c;

  /// The two photos in the list. [a] is the open one.
  final String a, b;

  /// Pumps the develop page. The app draws the title bar when a `FakeWindow` is set up before.
  ///
  /// [size] is the logical window size, [source] the size of the photo, [metadata] its camera data,
  /// [viewport] the stand-in for the main preview, [shaders] what the color picker renders with (without them it reads
  /// nothing), [overrides] the additional provider overrides, and [home] the page with the develop page in it.
  static Future<DevelopHarness> pump(
    WidgetTester tester, {
    Size size = const Size(1400, 900),
    // Multiplier of the system font size. Pass the real one when using real fonts.
    double textScale = 0.5,
    SourceInfo source = const SourceInfo(6000, 4000),
    RawMetadata? metadata,
    Map<String, Object> prefs = const {},
    ViewportRenderNotifier Function() viewport = _NoRender.new,
    ShaderRegistry? shaders,
    List<Override> overrides = const [],
    Widget home = const DevelopScreen(),
  }) async {
    SharedPreferences.setMockInitialValues({'sidecar_enabled': false, ...prefs});
    // The update check at startup asks for the current version.
    PackageInfo.setMockInitialValues(
      appName: 'Lightkiln',
      packageName: 'lightkiln',
      version: '3.0.0',
      buildNumber: '1',
      buildSignature: '',
    );
    // Opening the lens page reads the lens database and asks where it is stored. Nothing answers on
    // the host, so the page would wait forever.
    const paths = MethodChannel('plugins.flutter.io/path_provider');
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(paths, (_) => Completer<Object?>().future);
    addTearDown(() => messenger.setMockMethodCallHandler(paths, null));
    SourceProbe.debugClear();
    SourceProbe.debugOverride = (_) async => source;
    tester.view.physicalSize = size * tester.view.devicePixelRatio;
    addTearDown(tester.view.resetPhysicalSize);
    final dir = Directory.systemTemp.createTempSync('lightkiln_develop_');
    final a = p.join(dir.path, 'a.jpg'), b = p.join(dir.path, 'b.jpg');
    late ui.Image image;
    await tester.runAsync(() async {
      final done = Completer<ui.Image>();
      ui.decodeImageFromPixels(Uint8List(8 * 6 * 4), 8, 6, ui.PixelFormat.rgba8888, done.complete);
      image = await done.future;
    });
    addTearDown(() {
      SourceProbe.debugOverride = null;
      image.dispose();
      try {
        dir.deleteSync(recursive: true);
      } on FileSystemException catch (_) {}
    });
    final c = ProviderContainer(
      overrides: [
        activeSourceInfoProvider.overrideWith((ref) => ref.watch(activeShotPathProvider) == null ? null : source),
        imageNotifierProvider.overrideWith(
          () => _Image(
            DecodedImageState(
              path: a,
              uiImage: image,
              width: source.width,
              height: source.height,
              bitsPerChannel: 8,
              metadata: metadata,
              decodeTime: Duration.zero,
              convertTime: Duration.zero,
            ),
          ),
        ),
        viewportRenderProvider.overrideWith(viewport),
        cameraNotifierProvider.overrideWith(_NoCamera.new),
        thumbnailRendererProvider.overrideWith(_Thumbnails.new),
        shaderRegistryProvider.overrideWith((ref) async => shaders ?? ShaderRegistry.of(const {})),
        ...overrides,
      ],
    );
    addTearDown(c.dispose);
    c.listen(documentProvider, (_, _) {});
    await tester.runAsync(() => c.read(windowFrameProvider.notifier).loaded);
    await tester.runAsync(() async {
      File(a).writeAsBytesSync([0, 1, 2, 3]);
      File(b).writeAsBytesSync([0, 1, 2, 3]);
      await c.read(shotsNotifierProvider.notifier).addFiles([a, b]);
    });
    c.read(selectShotProvider)(c.read(shotsNotifierProvider.notifier).shotByPath(a)!);
    c.read(documentProvider.notifier).applyLoaded(EditDocument(source: source));
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: c,
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: appTheme(customColorScheme(0xFF888888)),
          navigatorObservers: [WindowFrame.observer],
          // Every glyph of the test font is a square, much wider than a real one. Shrink the text
          // so that the panels fit.
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(textScale)),
            child: WindowFrame(child: child!),
          ),
          home: home,
        ),
      ),
    );
    final h = DevelopHarness._(tester, source, c, a, b);
    await h.settle();
    return h;
  }

  /// Lets the scheduler's grace period pass on the real clock, then runs the timers of the fake
  /// clock.
  Future<void> settle() async {
    for (var i = 0; i < 12; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    sleep(const Duration(milliseconds: 60));
    await tester.pump(const Duration(milliseconds: 60));
  }

  /// Alternates between the real clock, on which files are read and decoded, and the fake clock, on
  /// which frames run, until [done].
  Future<void> until(bool Function() done) async {
    for (var i = 0; i < 300 && !done(); i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump(const Duration(milliseconds: 20));
    }
    expect(done(), isTrue);
  }

  /// Call last in a test that painted: the main preview does not render, so a trace kept after
  /// release goes away only when its deadline passes.
  Future<void> finish() async {
    await tester.pump(const Duration(seconds: 30));
    await settle();
  }

  Finder get view => find.byType(PreviewZoomView);
  Rect get rect => tester.getRect(find.byType(PreviewArea));
  Matrix4 get transform =>
      tester.widget<InteractiveViewer>(find.byType(InteractiveViewer)).transformationController!.value;
  double get zoom => transform.getMaxScaleOnAxis();
}
