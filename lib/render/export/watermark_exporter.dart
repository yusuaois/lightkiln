import 'dart:async';
import 'dart:developer' as dev;
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import '../../core/theme/app_colors.dart';

import '../../core/models/watermark_config.dart';
import '../../native/raw_bridge.dart';
import '../../services/watermark/watermark_logo_loader.dart';
import '../../utils/image_loader_util.dart';
import '../gpu_limits.dart';
import '../tiles/tile_id.dart';
import '../watermark_geometry.dart';
import 'export_pixels.dart';

/// Maximum edge of the photo part that one watermark tile uses, in photo pixels. Equals the canvas
/// tile edge when the photo is not scaled down.
const int kWatermarkTileEdge = 2048;

/// Thrown when `isCancelled` stops the watermark.
class WatermarkCancelled implements Exception {
  const WatermarkCancelled();

  @override
  String toString() => 'WatermarkCancelled';
}

/// Draws the watermark border at export resolution.
///
/// The layout comes from [WatermarkGeometry], as in the preview, with every size scaled by the same
/// factor: full width × image scale / width of the reference image rectangle. Text is laid out
/// again at export resolution and the logo is decoded from its file.
class WatermarkExporter {
  WatermarkExporter._();

  /// Replaces the tile edge derived from [kWatermarkTileEdge] in tests. Null uses the constant.
  @visibleForTesting
  static int? debugTileEdge;

  /// Draws [image] with its watermark border and returns a new canvas, which the caller must
  /// dispose.
  ///
  /// [image] is the finished photo at full resolution and is not disposed.
  ///
  /// The canvas is drawn tile by tile: each tile records the same commands in canvas coordinates
  /// under a translation, and uploads only the part of the photo it uses. So neither the canvas nor
  /// the photo is limited by the maximum texture size.
  ///
  /// [isCancelled] is checked between tiles and throws [WatermarkCancelled].
  static Future<ExportPixels> composite({
    required ExportPixels image,
    required WatermarkConfig config,
    required RawMetadata? metadata,
    bool Function()? isCancelled,
  }) async {
    final w = image.width, h = image.height;
    // ---- 1. Layout on the reference canvas ----
    final hasLogo = watermarkHasLogo(config);
    final exifStr = resolveWatermarkExif(config, metadata);
    final geometry = WatermarkGeometry.compute(
      imageAspectRatio: w / h,
      config: config,
      hasLogo: hasLogo,
      showExif: exifStr != null,
    );

    // ---- 2. Export scale and photo position in whole pixels ----
    final scale = geometry.exportScale(w);
    final placement = imagePlacement(geometry, w, h);
    final (cw, ch) = _canvasSize(geometry, w, placement);
    final imageDst = placement.toRect();
    // Not scaled: copies pixels 1:1 without resampling.
    final oneToOne = placement.width == w && placement.height == h;
    dev.log(
      '══╣ WatermarkExport Geometry Dump ╠══\n'
      '  inputImageSize        = $w×$h\n'
      '  calculatedScale       = ${scale.toStringAsFixed(4)}\n'
      '  FinalCanvasSize       = $cw×$ch\n'
      '  finalDrawRect (image) = $imageDst\n'
      '  ── reference geometry ──\n'
      '  $geometry',
      name: 'WatermarkExporter',
    );

    ui.Image? logoImg;
    ui.Image? bgBlur;
    ui.Image? customBg;
    ExportPixels? out;
    try {
      // ---- 3. Logo, EXIF paragraph and background ----
      if (hasLogo) logoImg = await WatermarkLogoLoader.load(config);
      final exifPara = exifStr == null ? null : textParagraph(exifStr, config, scale);
      exifPara?.layout(
        ui.ParagraphConstraints(width: (geometry.infoRect.width - 2 * geometry.textPad) * scale),
      );
      if (config.backgroundType == BackgroundType.blurredOriginal) {
        bgBlur = await _makeBlurBg(image, config.blurRadius, scale, cw, ch);
      } else if (config.backgroundType == BackgroundType.image &&
          config.customBackgroundPath != null) {
        customBg = await loadWatermarkFileImage(config.customBackgroundPath!);
      }
      final layers = _Layers(
        config: config,
        geometry: geometry,
        scale: scale,
        canvasW: cw,
        canvasH: ch,
        imageDst: imageDst,
        imageOneToOne: oneToOne,
        logo: logoImg,
        exif: exifPara,
        background: bgBlur ?? customBg,
      );

      // ---- 4. Tiles ----
      // Scale from photo to canvas, at most 1. The tile edge keeps the photo part within
      // kWatermarkTileEdge.
      final sx = imageDst.width / w, sy = imageDst.height / h;
      final shrink = math.min(1.0, math.min(sx, sy));
      // Also at most half the maximum texture size, for the tile and its photo part.
      final maxTexture = GpuLimits.maxTextureSize ?? await GpuLimits.probe();
      final edge =
          debugTileEdge ??
          math.max(
            64,
            math.min(
              math.min(kWatermarkTileEdge, (maxTexture * shrink).floor() ~/ 2),
              math.max(256, (kWatermarkTileEdge * shrink).floor()),
            ),
          );
      // Neighborhood read by resampling, in photo pixels: 2 texels of the cubic kernel, scaled up
      // when shrinking with mipmaps. A 1:1 copy reads none.
      final margin = oneToOne ? 0 : (2 / shrink).ceil() + 2;
      // When shrinking, align the photo part to 16 so that all tiles build their mipmaps on the
      // same grid and match along the seams.
      final align = shrink < 1 ? 16 : 1;
      final result = out = ExportPixels.allocate(cw, ch);
      final cornerR = math.min(
        geometry.cornerRadius * scale,
        math.min(imageDst.width, imageDst.height) / 2,
      );
      final xs = tileCuts(cw, edge, imageDst.left, imageDst.right, cornerR);
      final ys = tileCuts(ch, edge, imageDst.top, imageDst.bottom, cornerR);
      final tiles = [
        for (var j = 0; j + 1 < ys.length; j++)
          for (var i = 0; i + 1 < xs.length; i++) TileRect(xs[i], ys[j], xs[i + 1], ys[j + 1]),
      ];
      for (final tile in tiles) {
        if (isCancelled?.call() ?? false) throw const WatermarkCancelled();
        // Photo part of this tile: canvas range → photo pixels, expanded by margin and clipped to
        // the photo.
        final hit = tile.toRect().intersect(imageDst);
        ui.Image? part;
        ui.Rect? partDst;
        if (hit.width > 0 && hit.height > 0) {
          // Round outward to a multiple of align. Clamp to ≥ 0 first, because ~/ truncates toward
          // zero.
          int down(double v) => math.max(0, v.floor() - margin) ~/ align * align;
          int up(double v) => (math.max(0, v.ceil() + margin) + align - 1) ~/ align * align;
          final src = TileRect(
            down((hit.left - imageDst.left) / sx),
            down((hit.top - imageDst.top) / sy),
            up((hit.right - imageDst.left) / sx),
            up((hit.bottom - imageDst.top) / sy),
          ).intersect(TileRect(0, 0, w, h));
          if (!src.isEmpty) {
            part = await _upload(image.readRect(src), src.width, src.height);
            // Where this part lands when the whole photo is drawn to imageDst. Photo edges use the
            // edges of imageDst directly, without rounding errors.
            partDst = ui.Rect.fromLTRB(
              src.left == 0 ? imageDst.left : imageDst.left + src.left * sx,
              src.top == 0 ? imageDst.top : imageDst.top + src.top * sy,
              src.right == w ? imageDst.right : imageDst.left + src.right * sx,
              src.bottom == h ? imageDst.bottom : imageDst.top + src.bottom * sy,
            );
          }
        }
        try {
          final rec = ui.PictureRecorder();
          final cvs = ui.Canvas(rec, ui.Rect.fromLTWH(0, 0, tile.width.toDouble(), tile.height.toDouble()));
          cvs.translate(-tile.left.toDouble(), -tile.top.toDouble());
          // Whether the tile touches the bounding square of a rounded corner.
          final r = cornerR + 1;
          final hasCorner =
              cornerR > 0.5 &&
              (tile.left < imageDst.left + r || tile.right > imageDst.right - r) &&
              (tile.top < imageDst.top + r || tile.bottom > imageDst.bottom - r) &&
              tile.toRect().overlaps(imageDst.inflate(1));
          layers.paint(cvs, part, partDst, roundedClip: hasCorner);
          final pic = rec.endRecording();
          final ui.Image tileImage;
          try {
            tileImage = await pic.toImage(tile.width, tile.height);
          } finally {
            pic.dispose();
          }
          try {
            if (tileImage.width != tile.width || tileImage.height != tile.height) {
              throw TextureTooLarge(tile.width, tile.height, GpuLimits.maxTextureSize);
            }
            final bd = await tileImage.toByteData(format: ui.ImageByteFormat.rawRgba);
            if (bd == null) throw StateError('watermark: reading back a tile failed');
            result.writeRect(tile, bd.buffer.asUint8List());
          } finally {
            tileImage.dispose();
          }
        } finally {
          part?.dispose();
        }
      }
      out = null;
      return result;
    } finally {
      out?.dispose();
      bgBlur?.dispose();
      customBg?.dispose();
      logoImg?.dispose();
    }
  }

  /// Returns the position of the photo on the export canvas, rounded to whole pixels.
  ///
  /// At a fractional position the whole photo would be resampled and its straight edges would
  /// become semitransparent. With whole pixels, an unscaled photo is copied 1:1 by [composite] and
  /// equals the export without a watermark.
  static TileRect imagePlacement(WatermarkGeometry geometry, int imageWidth, int imageHeight) {
    final scale = geometry.exportScale(imageWidth);
    // The scaled reference size equals the photo size × imageScale. The latter has no rounding
    // error at 1.0.
    return TileRect.fromLTWH(
      (geometry.imageRect.left * scale).round(),
      (geometry.imageRect.top * scale).round(),
      math.max(1, (imageWidth * geometry.imageScale).round()),
      math.max(1, (imageHeight * geometry.imageScale).round()),
    );
  }

  /// Returns the size of the export canvas: the scaled reference canvas, rounded up, large enough
  /// for the rounded photo position.
  static (int, int) _canvasSize(WatermarkGeometry geometry, int imageWidth, TileRect placement) {
    final size = geometry.exportCanvasSize(imageWidth);
    return (math.max(size.width.ceil(), placement.right), math.max(size.height.ceil(), placement.bottom));
  }

  /// Returns the layout that [composite] uses for a [width]×[height] photo.
  @visibleForTesting
  static ({int canvasWidth, int canvasHeight, TileRect image}) debugLayout({
    required int width,
    required int height,
    required WatermarkConfig config,
    required RawMetadata? metadata,
  }) {
    final geometry = WatermarkGeometry.compute(
      imageAspectRatio: width / height,
      config: config,
      hasLogo: watermarkHasLogo(config),
      showExif: resolveWatermarkExif(config, metadata) != null,
    );
    final placement = imagePlacement(geometry, width, height);
    final (cw, ch) = _canvasSize(geometry, width, placement);
    return (canvasWidth: cw, canvasHeight: ch, image: placement);
  }

  /// Returns the tile boundaries along one canvas direction: 0, …, [size], at most [edge] apart,
  /// with none inside a rounded corner.
  ///
  /// The photo covers [lo]..[hi] and its corners `[lo, lo + radius]` and `[hi − radius, hi]`. A
  /// curve cut by the canvas edge is subdivided differently and its antialiased pixels change, so
  /// each corner must lie in one tile. That tile may be longer than [edge], up to [radius].
  @visibleForTesting
  static List<int> tileCuts(int size, int edge, double lo, double hi, double radius) {
    final cuts = <int>{0, size};
    // Ranges that must not be cut: [a, b) and [c, d).
    var keep = <(int, int)>[];
    if (radius > 0.5) {
      final a = math.max(0, lo.floor() - 1), b = math.min(size, (lo + radius).ceil() + 1);
      final c = math.max(0, (hi - radius).floor() - 1), d = math.min(size, hi.ceil() + 1);
      keep = b >= c ? [(a, d)] : [(a, b), (c, d)];
      for (final (p, q) in keep) {
        cuts
          ..add(p)
          ..add(q);
      }
    }
    final sorted = cuts.toList()..sort();
    final out = <int>[0];
    for (var i = 0; i + 1 < sorted.length; i++) {
      final p = sorted[i], q = sorted[i + 1];
      if (q <= p) continue;
      final whole = keep.any((k) => k.$1 == p && k.$2 == q);
      final n = whole ? 1 : (q - p + edge - 1) ~/ edge;
      for (var k = 1; k <= n; k++) {
        out.add(p + (q - p) * k ~/ n);
      }
    }
    return out;
  }

  static Future<ui.Image> _upload(Uint8List rgba, int width, int height) async {
    final c = Completer<ui.Image>();
    ui.decodeImageFromPixels(rgba, width, height, ui.PixelFormat.rgba8888, c.complete);
    return checkDecodedSize(await c.future, width, height);
  }

  /// Draws the blurred background: a thumbnail of the photo (long edge ≤ 256, averaged on the CPU
  /// in an isolate), blurred. [_Layers.paint] scales it up.
  static Future<ui.Image> _makeBlurBg(
    ExportPixels src,
    double sigma,
    double exportScale,
    int tw,
    int th,
  ) async {
    final b = computeBlurParams(
      srcWidth: src.width.toDouble(),
      srcHeight: src.height.toDouble(),
      blurSigma: sigma,
      refCanvasWidth: tw / exportScale,
      refCanvasHeight: th / exportScale,
    );
    final address = src.address, sw = src.width, sh = src.height;
    final thumbW = b.thumbW, thumbH = b.thumbH;
    final thumbBytes = await Isolate.run(() => _boxThumb(address, sw, sh, thumbW, thumbH));
    final thumb = await _upload(thumbBytes, thumbW, thumbH);
    try {
      final r1 = ui.PictureRecorder();
      final c1 = ui.Canvas(r1);
      c1.saveLayer(
        ui.Rect.fromLTWH(0, 0, thumbW.toDouble(), thumbH.toDouble()),
        ui.Paint()
          ..imageFilter = ui.ImageFilter.blur(
            sigmaX: b.thumbSigma,
            sigmaY: b.thumbSigma,
            tileMode: ui.TileMode.clamp,
          ),
      );
      c1.drawImage(thumb, ui.Offset.zero, ui.Paint());
      c1.restore();
      final p1 = r1.endRecording();
      try {
        return await p1.toImage(thumbW, thumbH);
      } finally {
        p1.dispose();
      }
    } finally {
      thumb.dispose();
    }
  }

  /// Reduces the RGBA image at [address] from [sw]×[sh] to [tw]×[th] by averaging.
  ///
  /// Skips pixels at large ratios, with at least 8×8 samples per thumbnail pixel. That is enough
  /// because the result is blurred.
  static Uint8List _boxThumb(int address, int sw, int sh, int tw, int th) {
    final src = ExportPixels.view(address, sw, sh).bytes;
    final sum = Uint32List(tw * th * 4);
    final count = Uint32List(tw * th);
    final step = math.max(1, math.min(sw ~/ tw, sh ~/ th) ~/ 8);
    for (var y = 0; y < sh; y += step) {
      final ty = math.min(th - 1, y * th ~/ sh);
      for (var x = 0; x < sw; x += step) {
        final tx = math.min(tw - 1, x * tw ~/ sw);
        final t = ty * tw + tx;
        final s = (y * sw + x) * 4, d = t * 4;
        sum[d] += src[s];
        sum[d + 1] += src[s + 1];
        sum[d + 2] += src[s + 2];
        sum[d + 3] += src[s + 3];
        count[t]++;
      }
    }
    final out = Uint8List(tw * th * 4);
    for (var t = 0; t < tw * th; t++) {
      final n = count[t];
      if (n == 0) continue;
      for (var c = 0; c < 4; c++) {
        out[t * 4 + c] = (sum[t * 4 + c] + (n >> 1)) ~/ n;
      }
    }
    return out;
  }

  @visibleForTesting
  static ui.Paragraph textParagraph(String text, WatermarkConfig config, double scale) {
    final pb =
        ui.ParagraphBuilder(
            ui.ParagraphStyle(
              textAlign: TextAlign.center,
              maxLines: kWatermarkTextLines,
              ellipsis: '…',
              textDirection: ui.TextDirection.ltr,
            ),
          )
          ..pushStyle(watermarkTextStyle(config, scale: scale).getTextStyle())
          ..addText(text);
    return pb.build();
  }
}

/// All layers of the watermark canvas, in canvas pixels. Every tile draws the same commands.
class _Layers {
  final WatermarkConfig config;
  final WatermarkGeometry geometry;
  final double scale;
  final int canvasW, canvasH;

  /// Position of the photo on the canvas in whole pixels ([WatermarkExporter.imagePlacement]).
  final ui.Rect imageDst;

  /// Whether [imageDst] has the size of the photo, which is then drawn 1:1 without resampling.
  final bool imageOneToOne;
  final ui.Image? logo;

  /// Laid-out EXIF paragraph.
  final ui.Paragraph? exif;

  /// Background image that fills the canvas, or null for a solid color or a failed load.
  final ui.Image? background;

  const _Layers({
    required this.config,
    required this.geometry,
    required this.scale,
    required this.canvasW,
    required this.canvasH,
    required this.imageDst,
    required this.imageOneToOne,
    required this.logo,
    required this.exif,
    required this.background,
  });

  /// Draws the tile. [part] is the part of the photo that goes to [partDst] in canvas coordinates,
  /// or null when the tile has none.
  ///
  /// [roundedClip] says that the tile contains a rounded corner and clips with a rounded rectangle.
  /// Other tiles must use a plain rectangle: the backend picks its clip implementation by the
  /// canvas bounds, and antialiased edges would change with the tile size.
  void paint(ui.Canvas cvs, ui.Image? part, ui.Rect? partDst, {required bool roundedClip}) {
    final canvas = ui.Rect.fromLTWH(0, 0, canvasW.toDouble(), canvasH.toDouble());
    final cornerR = geometry.cornerRadius * scale;

    // ---- Background ----
    final bg = background;
    if (config.backgroundType == BackgroundType.solidColor) {
      cvs.drawRect(canvas, ui.Paint()..color = config.backgroundColor);
    } else if (bg != null) {
      paintImage(canvas: cvs, rect: canvas, image: bg, fit: BoxFit.cover);
    } else {
      cvs.drawRect(canvas, ui.Paint()..color = AppColors.fallbackBg);
    }

    // ---- Shadow ----
    if (config.shadowIntensity > 0.001) {
      final shadowAlpha = (config.shadowIntensity * 0.6 * 255).round().clamp(0, 255);
      cvs.drawRRect(
        ui.RRect.fromRectAndRadius(
          imageDst.shift(ui.Offset(0, geometry.shadowOffsetY * scale)),
          ui.Radius.circular(cornerR),
        ),
        ui.Paint()
          ..color = ui.Color.fromARGB(shadowAlpha, 0, 0, 0)
          ..maskFilter = ui.MaskFilter.blur(
            ui.BlurStyle.normal,
            Shadow.convertRadiusToSigma(geometry.shadowBlur) * scale,
          ),
      );
    }

    // ---- Photo ----
    if (part != null) {
      cvs.save();
      if (roundedClip) {
        cvs.clipRRect(ui.RRect.fromRectAndRadius(imageDst, ui.Radius.circular(cornerR)));
      } else {
        cvs.clipRect(imageDst);
      }
      cvs.drawImageRect(
        part,
        ui.Rect.fromLTWH(0, 0, part.width.toDouble(), part.height.toDouble()),
        partDst!,
        // At 1:1 partDst has the size of the part and whole-pixel edges, so nearest-neighbor copies
        // pixels.
        ui.Paint()..filterQuality = imageOneToOne ? ui.FilterQuality.none : ui.FilterQuality.high,
      );
      cvs.restore();
    }

    // ---- Logo and EXIF, vertically centered in infoRect ----
    final logoImg = logo;
    final para = exif;
    if (logoImg == null && para == null) return;
    final infoL = geometry.infoRect.left * scale, infoT = geometry.infoRect.top * scale;
    final infoW = geometry.infoRect.width * scale, infoH = geometry.infoRect.height * scale;
    final textPad = geometry.textPad * scale;
    final logoH = geometry.logoMaxH * scale;
    var contentH = 0.0;
    if (logoImg != null) contentH += logoH;
    if (logoImg != null && para != null) contentH += textPad / 2.0;
    if (para != null) contentH += para.height;
    var y = infoT + (infoH - contentH) / 2.0;
    if (logoImg != null) {
      // Scaled down when too wide.
      paintImage(
        canvas: cvs,
        rect: ui.Rect.fromLTWH(infoL + textPad, y, infoW - 2 * textPad, logoH),
        image: logoImg,
        opacity: config.logoOpacity,
        fit: BoxFit.contain,
      );
      y += logoH;
      if (para != null) y += textPad / 2.0;
    }
    if (para != null) cvs.drawParagraph(para, ui.Offset(infoL + textPad, y));
  }
}
