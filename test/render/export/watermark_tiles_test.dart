// Compositing of watermark and frame in tiles. Also runs on devices (export group of the device
// suite).
//
// The whole image is in a CPU buffer and the canvas is drawn tile by tile: every tile records the
// same drawing commands under a translated canvas and uploads only the part of the photo it uses.
// - The result depends on the tiles only through rounding. Sampling coordinates differ in the last
//   float bits when a part of the photo is the texture, each tile computes the blurred shadow of a
//   rounded rectangle anew, and text cut by a tile edge differs in the rows next to it. The
//   criterion covers software and GPU backends: at most 2 levels, in fewer than 3% of the pixels.
// - Tile edges never cross a rounded corner, and only tiles that contain a corner clip with a
//   rounded rectangle. Otherwise a curve cut by the canvas edge shifts by a fraction of a pixel in
//   Skia's software rasterizer, and GPU backends choose the clip implementation by the canvas
//   extent; both change antialiased pixels by tens of levels.
// - The photo is placed on whole canvas pixels: at image scale 1.0 the photo area matches the input
//   (the export without a watermark) bit for bit, and at other scales its four straight edges lie
//   on pixel borders, without translucent edges.
// - A canvas larger than the maximum texture size works, and cancellation or failure releases the
//   buffer.
// - Through `Exporter.exportDocument` the output is the composited canvas.

import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart' show BoxShadow, Color, Colors;
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/models/watermark_config.dart';
import 'package:lightkiln/render/export/export_pixels.dart';
import 'package:lightkiln/render/export/exporter.dart';
import 'package:lightkiln/render/export/watermark_exporter.dart';
import 'package:lightkiln/render/gpu_limits.dart';
import 'package:lightkiln/render/graph/shader_registry.dart';
import 'package:lightkiln/render/watermark_geometry.dart';

import '../../helpers/doc_v2_samples.dart';
import '../../helpers/render_helpers.dart';

const _exif = ExifMode.custom;

const _cases = <String, WatermarkConfig>{
  // Skia places letters in steps of a quarter pixel. A letter halfway between two steps goes to either one,
  // depending on the origin of the tile. This text has no such letter in the fonts of the tested platforms.
  'default (blurred background, photo 0.85)': WatermarkConfig(enabled: true, exifMode: _exif, customExifText: 'Lightkiln 85mm f/1.4 1/500s ISO 200'),
  'solid color, photo 1.0': WatermarkConfig(
    enabled: true,
    backgroundType: BackgroundType.solidColor,
    backgroundColor: Color(0xFFF2F2F2),
    imageScale: 1.0,
    exifMode: _exif,
    customExifText: 'Lightkiln',
  ),
  'solid color, photo 0.5, square canvas, overlay, large corners + shadow': WatermarkConfig(
    enabled: true,
    backgroundType: BackgroundType.solidColor,
    imageScale: 0.5,
    canvasAspectRatio: CanvasAspectRatio.square,
    infoPlacement: InfoPlacement.overlayBottomRight,
    exifMode: _exif,
    customExifText: 'overlay text',
    cornerRadius: 40,
    shadowIntensity: 1.0,
  ),
  'blurred background, photo 1.0, no corners, no shadow': WatermarkConfig(enabled: true, imageScale: 1.0, cornerRadius: 0, shadowIntensity: 0, showExif: false),
};

(int differing, int maxDiff) _diff(Uint8List a, Uint8List b) {
  expect(a.length, b.length);
  var n = 0, max = 0;
  for (var i = 0; i < a.length; i += 4) {
    var m = 0;
    for (var c = 0; c < 4; c++) {
      m = math.max(m, (a[i + c] - b[i + c]).abs());
    }
    if (m > 0) n++;
    max = math.max(max, m);
  }
  return (n, max);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() {
    WatermarkExporter.debugTileEdge = null;
    GpuLimits.debugMaxTextureSize = null;
    Exporter.debugBlockEdge = null;
  });

  Future<ExportPixels> photo(int w, int h) async {
    final src = await photoLikeSource(w, h, sensorNoise: 4);
    try {
      final bd = await src.toByteData(format: ui.ImageByteFormat.rawRgba);
      return ExportPixels.copyOf(bd!.buffer.asUint8List(), w, h);
    } finally {
      src.dispose();
    }
  }

  group('the result does not depend on the tiles', () {
    for (final size in [(1536, 1024), (1000, 1500)]) {
      for (final e in _cases.entries) {
        test('${size.$1}×${size.$2} ${e.key}', () async {
          final px = await photo(size.$1, size.$2);
          addTearDown(px.dispose);
          Future<(Uint8List, int, int)> run(int edge) async {
            WatermarkExporter.debugTileEdge = edge;
            final out = await WatermarkExporter.composite(image: px, config: e.value, metadata: null);
            try {
              return (Uint8List.fromList(out.bytes), out.width, out.height);
            } finally {
              out.dispose();
            }
          }

          final (ref, w, h) = await run(1 << 20);
          expect(w, greaterThan(size.$1 ~/ 2));
          for (final edge in [256, 193]) {
            final (b, bw, bh) = await run(edge);
            expect((bw, bh), (w, h));
            final (n, max) = _diff(ref, b);
            expect(max, lessThanOrEqualTo(2), reason: 'edge $edge: $n pixels differ, by at most $max levels');
            expect(n / (w * h), lessThan(0.03), reason: 'edge $edge: $n pixels differ');
          }
        });
      }
    }
  });

  test('tileCuts covers the canvas, respects the edge limit except around corners, and never cuts through a rounded corner', () {
    for (final (size, edge, lo, hi, r) in [
      (1599, 256, 146.3, 1451.9, 21.9),
      (1061, 256, 146.3, 914.3, 73.1),
      (7100, 2048, 512.4, 6536.4, 76.8),
      (941, 193, 220.2, 720.2, 47.6),
      (300, 64, 10.0, 290.0, 200.0), // radius larger than half the photo: the two corners merge into one range
      (500, 128, 0.0, 500.0, 30.0), // no frame
      (500, 128, 20.0, 480.0, 0.0), // no rounded corners
    ]) {
      final cuts = WatermarkExporter.tileCuts(size, edge, lo, hi, r);
      expect(cuts.first, 0);
      expect(cuts.last, size);
      for (var i = 1; i < cuts.length; i++) {
        expect(cuts[i], greaterThan(cuts[i - 1]));
      }
      final boxes = r > 0.5 ? [(lo, lo + r), (hi - r, hi)] : const <(double, double)>[];
      for (final c in cuts) {
        for (final (a, b) in boxes) {
          expect(c > a && c < b, isFalse, reason: '$size / $edge: cut $c lies in the corner [$a, $b] ($cuts)');
        }
      }
      for (var i = 1; i < cuts.length; i++) {
        final p0 = cuts[i - 1], p1 = cuts[i];
        final holdsCorner = boxes.any((b) => b.$1 >= p0 - 2 && b.$2 <= p1 + 2);
        if (!holdsCorner) expect(p1 - p0, lessThanOrEqualTo(edge), reason: '$size / $edge: $cuts');
      }
    }
  });

  group('photo aligned to whole pixels', () {
    // A fractional frame width puts the photo at a fractional position in the reference layout.
    const plain = WatermarkConfig(
      enabled: true,
      backgroundType: BackgroundType.solidColor,
      backgroundColor: Color(0xFF00C000),
      borderWidth: 37.3,
      imageScale: 1.0,
      cornerRadius: 0,
      shadowIntensity: 0,
      showExif: false,
    );
    final oneToOne = <String, WatermarkConfig>{
      'solid background': plain,
      'solid background + shadow + EXIF below': plain.copyWith(
        shadowIntensity: 1.0,
        showExif: true,
        exifMode: _exif,
        customExifText: 'aligned',
      ),
      'blurred background + square canvas + EXIF above': plain.copyWith(
        backgroundType: BackgroundType.blurredOriginal,
        canvasAspectRatio: CanvasAspectRatio.square,
        infoPlacement: InfoPlacement.above,
        showExif: true,
        exifMode: _exif,
        customExifText: 'aligned',
        borderWidth: 61.7,
      ),
      'corners 40 + shadow': plain.copyWith(cornerRadius: 40, shadowIntensity: 0.6),
    };

    test("imagePlacement: whole pixels inside the canvas; the photo's own size at scale 1.0, rounded at other scales", () {
      var fractional = 0, total = 0;
      for (final (w, h) in [(1536, 1024), (1000, 1500), (1537, 1023), (6024, 4016), (9504, 6336)]) {
        for (final scale in [1.0, 0.85, 0.637, 0.5]) {
          for (final base in oneToOne.values) {
            final config = base.copyWith(imageScale: scale);
            final layout = WatermarkExporter.debugLayout(width: w, height: h, config: config, metadata: null);
            final r = layout.image;
            final what = '$w×$h × $scale: $r, canvas ${layout.canvasWidth}×${layout.canvasHeight}';
            expect(r.left >= 0 && r.top >= 0, isTrue, reason: what);
            expect(r.right <= layout.canvasWidth && r.bottom <= layout.canvasHeight, isTrue, reason: what);
            expect((r.width, r.height), ((w * scale).round(), (h * scale).round()), reason: what);
            // The rounded position is at most half a pixel from the fractional one of the reference
            // layout.
            final g = WatermarkGeometry.compute(
              imageAspectRatio: w / h,
              config: config,
              hasLogo: false,
              showExif: config.showExif,
            );
            final x = g.imageRect.left * g.exportScale(w), y = g.imageRect.top * g.exportScale(w);
            expect((r.left - x).abs() <= 0.5 && (r.top - y).abs() <= 0.5, isTrue, reason: '$what, reference position ($x, $y)');
            total++;
            if ((x - x.roundToDouble()).abs() > 0.05 || (y - y.roundToDouble()).abs() > 0.05) fractional++;
          }
        }
      }
      expect(fractional, greaterThan(total ~/ 2), reason: 'most reference positions here should be fractional, otherwise the alignment is not tested');
    });

    for (final size in [(1536, 1024), (1000, 1500), (1537, 1023)]) {
      for (final e in oneToOne.entries) {
        test('scale 1.0: the photo area matches the input bit for bit, ${size.$1}×${size.$2} ${e.key}', () async {
          final (w, h) = size;
          final px = await photo(w, h);
          addTearDown(px.dispose);
          final layout = WatermarkExporter.debugLayout(width: w, height: h, config: e.value, metadata: null);
          final r = layout.image;
          expect((r.width, r.height), (w, h));
          // Skip a square of the radius at each corner, which contains the antialiased pixels of
          // the arc.
          final corner = e.value.cornerRadius <= 0
              ? 0
              : (e.value.cornerRadius * w / (WatermarkGeometry.kBaseWidth - 2 * e.value.borderWidth)).ceil() + 2;
          // One tile for the whole canvas, then tile edges that cross the photo.
          for (final edge in [1 << 20, 193]) {
            WatermarkExporter.debugTileEdge = edge;
            final out = await WatermarkExporter.composite(image: px, config: e.value, metadata: null);
            try {
              expect((out.width, out.height), (layout.canvasWidth, layout.canvasHeight));
              final got = out.readRect(r), want = px.bytes;
              var bad = 0, first = '';
              for (var y = 0; y < h; y++) {
                final cornerRow = y < corner || y >= h - corner;
                for (var x = 0; x < w; x++) {
                  if (cornerRow && (x < corner || x >= w - corner)) continue;
                  final i = (y * w + x) * 4;
                  if (got[i] != want[i] ||
                      got[i + 1] != want[i + 1] ||
                      got[i + 2] != want[i + 2] ||
                      got[i + 3] != want[i + 3]) {
                    if (bad++ == 0) first = '($x, $y): ${got.sublist(i, i + 4)} ≠ ${want.sublist(i, i + 4)}';
                  }
                }
              }
              expect(bad, 0, reason: 'edge $edge: $bad pixels differ, first $first');
            } finally {
              out.dispose();
            }
          }
        });
      }
    }

    for (final scale in [0.85, 0.637, 0.5]) {
      test('scale $scale: straight edges lie on pixel borders, without translucent edges', () async {
        // A solid photo on a solid background: every canvas pixel is one of the two colors, never a
        // blend.
        const w = 1537, h = 1023;
        const photoColor = [200, 30, 50, 255], bgColor = [0, 192, 0, 255];
        final px = ExportPixels.allocate(w, h);
        addTearDown(px.dispose);
        final bytes = px.bytes;
        for (var i = 0; i < bytes.length; i += 4) {
          bytes.setRange(i, i + 4, photoColor);
        }
        final config = plain.copyWith(imageScale: scale);
        final layout = WatermarkExporter.debugLayout(width: w, height: h, config: config, metadata: null);
        final r = layout.image;
        for (final edge in [1 << 20, 193]) {
          WatermarkExporter.debugTileEdge = edge;
          final out = await WatermarkExporter.composite(image: px, config: config, metadata: null);
          try {
            final got = out.bytes;
            var bad = 0, first = '';
            for (var y = 0; y < out.height; y++) {
              for (var x = 0; x < out.width; x++) {
                final inside = x >= r.left && x < r.right && y >= r.top && y < r.bottom;
                final want = inside ? photoColor : bgColor;
                // Allow 1 level inside the photo: resampling weights do not sum to exactly 1 on
                // every backend, even for a solid image. The background is a solid fill and must be
                // equal.
                final tol = inside ? 1 : 0;
                final i = (y * out.width + x) * 4;
                for (var c = 0; c < 4; c++) {
                  if ((got[i + c] - want[c]).abs() > tol) {
                    if (bad++ == 0) first = '($x, $y): ${got.sublist(i, i + 4)}, expected $want (photo at $r)';
                    break;
                  }
                }
              }
            }
            expect(bad, 0, reason: 'edge $edge: $bad pixels are neither the photo color nor the background color, first $first');
          } finally {
            out.dispose();
          }
        }
      });
    }
  });

  test('the shadow is as dark and as wide as the one the preview widget draws', () async {
    const w = 800, h = 600;
    const config = WatermarkConfig(
      enabled: true,
      backgroundType: BackgroundType.solidColor,
      backgroundColor: Color(0xFFFFFFFF),
      borderWidth: 100,
      imageScale: 1.0,
      cornerRadius: 0,
      shadowIntensity: 1.0,
      showExif: false,
    );
    final px = ExportPixels.allocate(w, h);
    addTearDown(px.dispose);
    final out = await WatermarkExporter.composite(image: px, config: config, metadata: null);
    addTearDown(out.dispose);
    final layout = WatermarkExporter.debugLayout(width: w, height: h, config: config, metadata: null);
    final g = WatermarkGeometry.compute(imageAspectRatio: w / h, config: config, hasLogo: false, showExif: false);
    final scale = g.exportScale(w);

    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder)..drawColor(const Color(0xFFFFFFFF), ui.BlendMode.src);
    final shadow = BoxShadow(
      color: Colors.black.withValues(alpha: 0.6),
      blurRadius: g.shadowBlur,
      offset: Offset(0, g.shadowOffsetY),
    ).scale(scale);
    // In tests toPaint has no blur (debugDisableShadows).
    final paint = shadow.toPaint()..maskFilter = ui.MaskFilter.blur(ui.BlurStyle.normal, shadow.blurSigma);
    canvas.drawRect(layout.image.toRect().shift(shadow.offset), paint);
    final image = await recorder.endRecording().toImage(out.width, out.height);
    addTearDown(image.dispose);
    final want = (await image.toByteData(format: ui.ImageByteFormat.rawRgba))!.buffer.asUint8List();

    // The column below the middle of the photo's lower edge, from the darkest shadow to none.
    final r = layout.image;
    final x = r.left + r.width ~/ 2;
    for (var y = r.bottom; y < out.height; y++) {
      final i = (y * out.width + x) * 4;
      expect(out.bytes[i], closeTo(want[i], 2), reason: 'y = $y');
    }
    expect(want[(r.bottom * out.width + x) * 4], lessThan(180));
  });

  test('a long thin photo has a blurred-background thumbnail of at least one pixel', () async {
    final px = ExportPixels.allocate(4000, 2);
    addTearDown(px.dispose);
    final out = await WatermarkExporter.composite(
      image: px,
      config: const WatermarkConfig(enabled: true, showExif: false),
      metadata: null,
    );
    addTearDown(out.dispose);
    expect(out.width, greaterThan(4000 ~/ 2));
  });

  test('a canvas larger than the maximum texture size gives the same result as without the limit, up to rounding', () async {
    final px = await photo(1536, 1024);
    addTearDown(px.dispose);
    const config = WatermarkConfig(enabled: true, exifMode: _exif, customExifText: 'limit');
    final ref = await WatermarkExporter.composite(image: px, config: config, metadata: null);
    addTearDown(ref.dispose);
    GpuLimits.debugMaxTextureSize = 600;
    final out = await WatermarkExporter.composite(image: px, config: config, metadata: null);
    addTearDown(out.dispose);
    expect(math.max(out.width, out.height), greaterThan(600));
    expect((out.width, out.height), (ref.width, ref.height));
    expect(_diff(ref.bytes, out.bytes).$2, lessThanOrEqualTo(2));
  });

  test('cancelling throws WatermarkCancelled and releases the canvas', () async {
    final px = await photo(900, 600);
    addTearDown(px.dispose);
    WatermarkExporter.debugTileEdge = 128;
    final before = ExportPixels.debugLiveCount;
    var calls = 0;
    await expectLater(
      WatermarkExporter.composite(
        image: px,
        config: _cases.values.first,
        metadata: null,
        isCancelled: () => ++calls > 5,
      ),
      throwsA(isA<WatermarkCancelled>()),
    );
    expect(ExportPixels.debugLiveCount, before);
  });

  group('Exporter.exportDocument with a watermark', () {
    late ShaderRegistry shaders;
    late Directory tmp;
    late String input;
    const iw = 600, ih = 400;
    const doc = EditDocument(source: SourceInfo(iw, ih), develop: DevelopParams(exposure: 0.3));
    const config = WatermarkConfig(
      enabled: true,
      backgroundType: BackgroundType.solidColor,
      backgroundColor: Color(0xFF303030),
      exifMode: _exif,
      customExifText: 'exported',
    );

    setUpAll(() async {
      shaders = await loadShaderRegistry();
      tmp = Directory.systemTemp.createTempSync('lightkiln_export_wm_');
      input = p.join(tmp.path, 'in.png');
      final src = await photoLikeSource(iw, ih, sensorNoise: 3);
      final png = await src.toByteData(format: ui.ImageByteFormat.png);
      File(input).writeAsBytesSync(png!.buffer.asUint8List());
      src.dispose();
    });

    tearDownAll(() => tmp.deleteSync(recursive: true));

    Future<File> export(String name, {WatermarkCompositor? compositor, CancelCheck? isCancelled}) =>
        Exporter.exportDocument(
          inputPath: input,
          outputDir: tmp.path,
          filenameTemplate: name,
          seq: 0,
          format: ExportFormat.png,
          shaders: shaders,
          document: doc,
          writeExif: false,
          watermarkConfig: config,
          watermarkCompositor: compositor,
          isCancelled: isCancelled,
        );

    test('the output is the render composited onto the canvas, and the manifest has the watermark stage', () async {
      Exporter.debugBlockEdge = 150;
      WatermarkExporter.debugTileEdge = 160;
      ExportPixels? seen;
      Uint8List? expected;
      final f = await export(
        'wm',
        compositor: ({required image, required config, required metadata, isCancelled}) async {
          seen = image;
          expect((image.width, image.height), (iw, ih));
          final out = await WatermarkExporter.composite(image: image, config: config, metadata: metadata);
          expected = Uint8List.fromList(out.bytes);
          return out;
        },
      );
      expect(seen!.isDisposed, isTrue, reason: 'the buffer of the render must be released after compositing');
      final codec = await ui.instantiateImageCodec(f.readAsBytesSync());
      final out = (await codec.getNextFrame()).image;
      addTearDown(out.dispose);
      expect(out.width, greaterThan(iw));
      final bytes = (await out.toByteData(format: ui.ImageByteFormat.rawRgba))!.buffer.asUint8List();
      expect(bytes, expected);
    });

    test('image scale 1.0: the photo area matches the export without a watermark bit for bit', () async {
      Exporter.debugBlockEdge = 150;
      WatermarkExporter.debugTileEdge = 160;
      const aligned = WatermarkConfig(
        enabled: true,
        backgroundType: BackgroundType.solidColor,
        backgroundColor: Color(0xFF303030),
        borderWidth: 37.3,
        imageScale: 1.0,
        cornerRadius: 0,
        exifMode: _exif,
        customExifText: 'aligned',
      );
      Future<(Uint8List, int, int)> exported(String name, WatermarkConfig? watermark) async {
        final f = await Exporter.exportDocument(
          inputPath: input,
          outputDir: tmp.path,
          filenameTemplate: name,
          seq: 0,
          format: ExportFormat.png,
          shaders: shaders,
          document: doc,
          writeExif: false,
          watermarkConfig: watermark,
        );
        final codec = await ui.instantiateImageCodec(f.readAsBytesSync());
        final image = (await codec.getNextFrame()).image;
        try {
          final bd = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
          return (Uint8List.fromList(bd!.buffer.asUint8List()), image.width, image.height);
        } finally {
          image.dispose();
          codec.dispose();
        }
      }

      final (bare, bw, bh) = await exported('bare', null);
      expect((bw, bh), (iw, ih));
      final (framed, fw, fh) = await exported('framed', aligned);
      final layout = WatermarkExporter.debugLayout(width: iw, height: ih, config: aligned, metadata: null);
      expect((fw, fh), (layout.canvasWidth, layout.canvasHeight));
      final r = layout.image;
      expect((r.width, r.height), (iw, ih));
      for (var y = 0; y < ih; y++) {
        final a = (y * iw) * 4, b = ((r.top + y) * fw + r.left) * 4;
        expect(
          Uint8List.sublistView(framed, b, b + iw * 4),
          Uint8List.sublistView(bare, a, a + iw * 4),
          reason: 'row $y',
        );
      }
    });

    test('when compositing fails the export fails, writes no image without the watermark and releases the buffer', () async {
      final before = ExportPixels.debugLiveCount;
      await expectLater(
        export('wm_failed', compositor: ({required image, required config, required metadata, isCancelled}) async {
          throw StateError('compose failed');
        }),
        throwsStateError,
      );
      expect(File(p.join(tmp.path, 'wm_failed.png')).existsSync(), isFalse);
      expect(ExportPixels.debugLiveCount, before);
    });

    test('cancelling while compositing throws ExportCancelledException, writes no file and releases the buffer', () async {
      WatermarkExporter.debugTileEdge = 64;
      final before = ExportPixels.debugLiveCount;
      var inWatermark = false, calls = 0;
      await expectLater(
        export(
          'wm_cancelled',
          compositor: ({required image, required config, required metadata, isCancelled}) {
            inWatermark = true;
            return WatermarkExporter.composite(image: image, config: config, metadata: metadata, isCancelled: isCancelled);
          },
          isCancelled: () => inWatermark && ++calls > 3,
        ),
        throwsA(isA<ExportCancelledException>()),
      );
      expect(File(p.join(tmp.path, 'wm_cancelled.png')).existsSync(), isFalse);
      expect(ExportPixels.debugLiveCount, before);
    });
  });
}
