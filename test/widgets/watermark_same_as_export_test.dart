// Watermark border: what the watermark page shows and what is exported are the same image. The
// photo is as wide as 1000 minus twice the border, so both draw at 1:1 of the reference canvas, and
// the height puts the photo on whole pixels. This allows a comparison pixel by pixel.
import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/models/watermark_config.dart';
import 'package:lightkiln/render/export/export_pixels.dart';
import 'package:lightkiln/render/export/watermark_exporter.dart';
import 'package:lightkiln/render/graph/shader_registry.dart';
import 'package:lightkiln/render/watermark_geometry.dart';
import 'package:lightkiln/state/providers.dart';
import 'package:lightkiln/widgets/preview/watermark_preview.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import '../helpers/render_helpers.dart';
import '../helpers/roboto.dart';

const _border = 40.0, _w = 920, _h = 480;

typedef _Picture = ({Uint8List rgba, int width, int height});

/// The photo: black on the left and white on the right ([halves]), or plain gray.
Uint8List _photo({required bool halves}) {
  final rgba = Uint8List(_w * _h * 4);
  for (var i = 0; i < rgba.length; i += 4) {
    rgba
      ..fillRange(i, i + 3, !halves ? 90 : (i ~/ 4 % _w < _w ~/ 2 ? 0 : 255))
      ..[i + 3] = 255;
  }
  return rgba;
}

void main() {
  late Directory dir;
  // The app asks only once where its folder is, so all tests share one.
  setUpAll(() {
    dir = Directory.systemTemp.createTempSync('lightkiln_watermark_');
    final folder = Directory(p.join(dir.path, 'Lightkiln', 'custom_watermarks'))..createSync(recursive: true);
    // Custom background image: 400×100 with four vertical stripes in red, green, blue and white.
    final stripes = img.Image(width: 400, height: 100);
    for (final px in stripes) {
      final (r, g, b) = const [(255, 0, 0), (0, 255, 0), (0, 0, 255), (255, 255, 255)][px.x ~/ 100];
      px.setRgb(r, g, b);
    }
    File(p.join(folder.path, 'stripes.png')).writeAsBytesSync(img.encodePng(stripes));
    // Three times the size of the canvas, with alternating black and white rows.
    final lines = img.Image(width: 3000, height: 1680);
    for (final px in lines) {
      if (px.y.isOdd) px.setRgb(255, 255, 255);
    }
    File(p.join(folder.path, 'lines.bmp')).writeAsBytesSync(img.encodeBmp(lines));
  });
  tearDownAll(() => dir.deleteSync(recursive: true));
  setUp(() => SharedPreferences.setMockInitialValues({}));

  Future<_Picture> shown(WidgetTester tester, WatermarkConfig config, Uint8List photo, Locale? locale) async {
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (_) async => dir.path,
    );
    tester.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(1000, 1000);
    addTearDown(tester.view.reset);
    late ShaderRegistry shaders;
    late ui.Image image;
    await tester.runAsync(() async {
      shaders = await loadShaderRegistry();
      final done = Completer<ui.Image>();
      ui.decodeImageFromPixels(photo, _w, _h, ui.PixelFormat.rgba8888, done.complete);
      image = await done.future;
    });
    addTearDown(image.dispose);
    final c = ProviderContainer(overrides: [shaderRegistryProvider.overrideWith((ref) async => shaders)]);
    addTearDown(c.dispose);
    c.read(watermarkConfigProvider.notifier).set(config);
    final key = GlobalKey();
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: c,
        child: MaterialApp(
          home: Center(
            child: Builder(
              builder: (context) => Localizations.override(
                context: context,
                locale: locale,
                child: RepaintBoundary(
                  key: key,
                  child: WatermarkPreview(
                    state: DecodedImageState(
                      path: 'a.jpg',
                      uiImage: image,
                      width: _w,
                      height: _h,
                      bitsPerChannel: 8,
                      decodeTime: Duration.zero,
                      convertTime: Duration.zero,
                    ),
                    params: const EditDocument(source: SourceInfo(_w, _h)),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    // Waits until photo, background and logo are all drawn.
    for (var i = 0; i < 25; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump(const Duration(milliseconds: 50));
    }
    final picture = await tester.runAsync(() async {
      final image = await (key.currentContext!.findRenderObject()! as RenderRepaintBoundary).toImage();
      final rgba = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
      final picture = (rgba: rgba!.buffer.asUint8List(), width: image.width, height: image.height);
      image.dispose();
      return picture;
    });
    await tester.pumpWidget(const SizedBox());
    return picture!;
  }

  Future<_Picture> exported(WidgetTester tester, WatermarkConfig config, Uint8List photo) async =>
      (await tester.runAsync(() async {
        final px = ExportPixels.copyOf(photo, _w, _h);
        final out = await WatermarkExporter.composite(image: px, config: config, metadata: null);
        final picture = (rgba: Uint8List.fromList(out.bytes), width: out.width, height: out.height);
        px.dispose();
        out.dispose();
        return picture;
      }))!;

  /// Preview and export differ by at most 3 levels in each pixel. For a [halves] photo, the inside
  /// of the photo is not compared, because the two scale it down differently. [locale] is the
  /// language of the UI. Returns the preview.
  Future<_Picture> expectSame(
    WidgetTester tester,
    WatermarkConfig config, {
    bool halves = false,
    Locale? locale,
  }) async {
    final photo = _photo(halves: halves);
    final a = await shown(tester, config, photo, locale);
    final b = await exported(tester, config.copyWith(locale: locale), photo);
    expect((b.width, b.height), (a.width, a.height));
    final inside = WatermarkExporter.debugLayout(width: _w, height: _h, config: config, metadata: null).image.toRect();
    var n = 0, most = 0;
    for (var y = 0; y < a.height; y++) {
      for (var x = 0; x < a.width; x++) {
        if (halves && inside.contains(Offset(x + 0.5, y + 0.5))) continue;
        final i = (y * a.width + x) * 4;
        var d = 0;
        for (var c = i; c < i + 4; c++) {
          d = math.max(d, (a.rgba[c] - b.rgba[c]).abs());
        }
        if (d > 3) n++;
        most = math.max(most, d);
      }
    }
    expect(n, 0, reason: '$n pixels differ, by at most $most levels');
    return a;
  }

  const plain = WatermarkConfig(
    enabled: true,
    borderWidth: _border,
    shadowIntensity: 0,
    cornerRadius: 0,
    showExif: false,
  );

  group('background', () {
    // On a canvas higher than the photo, the background image is cropped on the left and right.
    for (final ratio in [CanvasAspectRatio.auto, CanvasAspectRatio.square]) {
      final config = plain.copyWith(canvasAspectRatio: ratio);
      testWidgets('blurred original: ${ratio.name}', (tester) => expectSame(tester, config, halves: true));
      testWidgets('custom image, fills without stretching: ${ratio.name}', (tester) async {
        final picture = await expectSame(
          tester,
          config.copyWith(backgroundType: BackgroundType.image, customBackgroundPath: 'stripes.png'),
        );
        expect(picture.rgba.sublist(0, 3), [0, 255, 0], reason: 'the red stripe is cropped away');
      });
    }

    testWidgets(
      'custom image much larger than the canvas',
      (tester) => expectSame(
        tester,
        plain.copyWith(backgroundType: BackgroundType.image, customBackgroundPath: 'lines.bmp'),
      ),
    );

    testWidgets(
      'custom image not chosen yet',
      (tester) => expectSame(tester, plain.copyWith(backgroundType: BackgroundType.image)),
    );
  });

  group('logo and text', () {
    final config = plain.copyWith(
      backgroundType: BackgroundType.solidColor,
      showExif: true,
      exifMode: ExifMode.custom,
      customExifText: 'Lightkiln 50mm f/1.8',
      logoSize: 1,
    );
    testWidgets('scaled down many times', (tester) => expectSame(tester, config.copyWith(logoBrand: 'leica')));
    // 13 times as wide as high, and the info area is only as wide as the photo.
    final wide = config.copyWith(logoBrand: 'hasselblad');
    testWidgets('wider than the info area', (tester) => expectSame(tester, wide.copyWith(imageScale: 0.5)));
    testWidgets(
      'wider than the info area, on top of the photo',
      (tester) => expectSame(tester, wide.copyWith(infoPlacement: InfoPlacement.overlayTopLeft)),
    );
    testWidgets('above the photo: does not overlap the photo, and only the border remains below it', (tester) async {
      final above = config.copyWith(infoPlacement: InfoPlacement.above);
      await expectSame(tester, above);
      final g = WatermarkGeometry.compute(imageAspectRatio: _w / _h, config: above, hasLogo: false, showExif: true);
      expect(g.infoRect.bottom, lessThanOrEqualTo(g.imageRect.top));
      expect(g.canvasSize.height - g.imageRect.bottom, _border);
    });
    testWidgets('glyphs follow the language of the UI', (tester) async {
      if (!await loadRoboto(tester)) return;
      // In Romanian, the mark below Ş is a comma.
      final text = config.copyWith(customExifText: 'ŞŞŞŞ', fontFamily: 'Roboto', fontSize: 40);
      final pictures = [
        for (final language in ['en', 'ro']) await expectSame(tester, text, locale: Locale(language)),
      ];
      expect(pictures.last.rgba, isNot(pictures.first.rgba), reason: 'with equal glyphs in both languages the test would show nothing');
    });
  });
}
