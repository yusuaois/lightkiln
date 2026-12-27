import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../core/models/watermark_config.dart';
import '../native/raw_bridge.dart';

/// Layout of the watermark border, shared by the preview and the export.
///
/// All sizes refer to a canvas of fixed width ([kBaseWidth]) and do not depend on the screen.
/// [exportScale] converts them to full-resolution pixels.
class WatermarkGeometry {
  /// Width of the reference canvas in logical pixels.
  static const double kBaseWidth = 1000.0;

  // ---- Output: absolute pixels on the reference canvas ----

  /// Size of the reference canvas.
  final Size canvasSize;

  /// Area of the photo, clipped with rounded corners.
  final Rect imageRect;

  /// Area of the information layer (logo and EXIF).
  final Rect infoRect;

  /// Border width.
  final double borderWidth;

  /// Corner radius.
  final double cornerRadius;

  /// Blur radius of the shadow.
  final double shadowBlur;

  /// Vertical offset of the shadow.
  final double shadowOffsetY;

  /// Maximum logo height.
  final double logoMaxH;

  /// Padding of text and content.
  final double textPad;

  /// Whether there is a logo.
  final bool hasLogo;

  /// Whether there is EXIF text.
  final bool hasExif;

  /// Scale of the photo, copied from config.imageScale.
  final double imageScale;

  const WatermarkGeometry({
    required this.canvasSize,
    required this.imageRect,
    required this.infoRect,
    required this.borderWidth,
    required this.cornerRadius,
    required this.shadowBlur,
    required this.shadowOffsetY,
    required this.logoMaxH,
    required this.textPad,
    required this.hasLogo,
    required this.hasExif,
    required this.imageScale,
  });

  // ---- Factory ----

  /// Computes the layout for a photo with the given aspect ratio (width / height after cropping).
  /// [showExif] overrides config.showExif, so that the caller can say whether there is any EXIF
  /// text.
  factory WatermarkGeometry.compute({
    required double imageAspectRatio,
    required WatermarkConfig config,
    required bool hasLogo,
    required bool showExif,
  }) {
    final borderW = config.borderWidth;
    final imageScale = config.imageScale.clamp(0.01, 1.0);
    final placement = config.infoPlacement;
    final isOverlay = placement.isOverlay;

    // ---- Photo area ----
    final availW = (kBaseWidth - 2 * borderW).clamp(1.0, kBaseWidth);
    final imageDisplayW = availW * imageScale;
    final imageDisplayH = imageDisplayW / imageAspectRatio;

    // ---- Height of the information layer ----
    final logoH = hasLogo ? config.logoSize * 48.0 : 0.0;
    final estTextH = showExif ? config.fontSize * kWatermarkTextLines : 0.0;
    final gap = (hasLogo && showExif) ? config.textPadding / 2.0 : 0.0;
    final infoContentH = logoH + gap + estTextH + 2 * config.textPadding;
    final infoH = infoContentH;

    // In overlay mode the information layer is at most 75% as wide as the photo.
    final infoW = isOverlay
        ? (imageDisplayW * 0.75).clamp(120.0, imageDisplayW)
        : imageDisplayW;

    // Canvas size. In overlay mode the canvas needs no extra space for the information layer.
    final contentW = imageDisplayW + 2 * borderW;
    final contentH = isOverlay
        ? imageDisplayH + 2 * borderW
        : imageDisplayH + 2 * borderW + infoH;

    final targetRatio = config.canvasAspectRatio.value;
    double canvasW = contentW;
    double canvasH = contentH;
    if (targetRatio != null) {
      final currentRatio = canvasW / canvasH;
      if (currentRatio < targetRatio) {
        canvasW = canvasH * targetRatio;
      } else {
        canvasH = canvasW / targetRatio;
      }
    }
    final offsetX = (canvasW - contentW) / 2.0;
    final offsetY = (canvasH - contentH) / 2.0;

    // ---- Positions ----
    final imageX = offsetX + borderW;
    final imageY = offsetY + borderW + (placement == InfoPlacement.above ? infoH : 0);

    // Position of the information layer.
    final double infoX, infoY;
    final overlayPad = config.textPadding;

    switch (placement) {
      case InfoPlacement.above:
        infoX = offsetX + borderW;
        infoY = offsetY;
        break;
      case InfoPlacement.below:
        infoX = offsetX + borderW;
        infoY = offsetY + imageDisplayH + 2 * borderW;
        break;
      case InfoPlacement.overlayTopLeft:
        infoX = imageX + overlayPad;
        infoY = imageY + overlayPad;
        break;
      case InfoPlacement.overlayTopRight:
        infoX = imageX + imageDisplayW - infoW - overlayPad;
        infoY = imageY + overlayPad;
        break;
      case InfoPlacement.overlayBottomLeft:
        infoX = imageX + overlayPad;
        infoY = imageY + imageDisplayH - infoH - overlayPad;
        break;
      case InfoPlacement.overlayBottomRight:
        infoX = imageX + imageDisplayW - infoW - overlayPad;
        infoY = imageY + imageDisplayH - infoH - overlayPad;
    }

    return WatermarkGeometry(
      canvasSize: Size(canvasW, canvasH),
      imageRect: Rect.fromLTWH(imageX, imageY, imageDisplayW, imageDisplayH),
      infoRect: Rect.fromLTWH(infoX, infoY, infoW, infoH),
      borderWidth: borderW,
      cornerRadius: config.cornerRadius,
      shadowBlur: config.shadowIntensity * 30.0,
      shadowOffsetY: config.shadowIntensity * 8.0,
      logoMaxH: logoH,
      textPad: config.textPadding,
      hasLogo: hasLogo,
      hasExif: showExif,
      imageScale: imageScale,
    );
  }

  // ---- Export scale ----

  /// Left and right margin on the reference canvas. The canvas fits its content, so both equal
  /// [borderWidth].
  double get horizontalMargin => borderWidth;

  /// Returns the factor from the reference canvas to the export canvas. [fullResImageWidth] is the
  /// width of the full-resolution render in pixels. Multiply all reference sizes by this factor
  /// when exporting.
  double exportScale(int fullResImageWidth) {
    return (fullResImageWidth * imageScale) / imageRect.width;
  }

  /// Returns the size of the export canvas in pixels.
  Size exportCanvasSize(int fullResImageWidth) {
    final s = exportScale(fullResImageWidth);
    return Size(canvasSize.width * s, canvasSize.height * s);
  }


  @override
  String toString() {
    final w = canvasSize.width.toStringAsFixed(1);
    final h = canvasSize.height.toStringAsFixed(1);
    final iw = imageRect.width.toStringAsFixed(1);
    final ih = imageRect.height.toStringAsFixed(1);
    final bw = borderWidth.toStringAsFixed(1);
    final hm = horizontalMargin.toStringAsFixed(1);
    final ix = imageRect.left.toStringAsFixed(1);
    final iy = imageRect.top.toStringAsFixed(1);
    final nfx = infoRect.left.toStringAsFixed(1);
    final nfw = infoRect.width.toStringAsFixed(1);
    return 'WatermarkGeometry(canvas:${w}x$h image:${iw}x$ih@($ix,$iy) '
        'border:$bw hMargin:$hm info:${nfw}x${infoRect.height.toStringAsFixed(1)}@($nfx,${infoRect.top.toStringAsFixed(1)}) '
        'scale:$imageScale)';
  }
}

// ---- Helpers that depend only on the configuration ----

/// Whether the configuration shows a logo.
bool watermarkHasLogo(WatermarkConfig c) {
  if (c.logoSource == LogoSource.custom && c.customLogoPath != null) {
    return true;
  }
  if (c.logoSource == LogoSource.builtin && c.logoBrand != null) return true;
  return false;
}

/// Returns the text on the border: what the user typed in custom mode, otherwise text from
/// [metadata]. Null when it is disabled or empty.
String? resolveWatermarkExif(WatermarkConfig config, RawMetadata? metadata) {
  if (!config.showExif) return null;
  if (config.exifMode == ExifMode.custom) {
    final t = config.customExifText?.trim();
    return (t != null && t.isNotEmpty) ? t : null;
  }
  if (metadata == null) return null;
  final s = metadata.watermarkExif(enabledFields: config.enabledExifFields);
  return s.isEmpty ? null : s;
}

/// Maximum number of text lines. [WatermarkGeometry] reserves space for as many.
const int kWatermarkTextLines = 2;

/// Returns the style of the border text for the preview and the export. Does not inherit from the
/// UI theme. [scale] converts from the reference canvas to the actual one.
TextStyle watermarkTextStyle(WatermarkConfig config, {double scale = 1}) => TextStyle(
  inherit: false,
  fontSize: config.fontSize * scale,
  fontWeight: fontWeightFromIndex(config.fontWeightIndex),
  color: (config.colorMode == WatermarkColorMode.light ? Colors.white : Colors.black).withValues(
    alpha: config.textOpacity,
  ),
  fontFamily: config.fontFamily,
  locale: config.locale,
);

/// Maps an index of 0–4 to a [FontWeight].
FontWeight fontWeightFromIndex(int index) {
  const map = [
    FontWeight.w400,
    FontWeight.w500,
    FontWeight.w600,
    FontWeight.w700,
    FontWeight.w800,
  ];
  return map[index.clamp(0, map.length - 1)];
}

/// Returns the asset path of a logo.
String logoAssetPath(String brand, WatermarkColorMode mode) {
  final dir = mode == WatermarkColorMode.light ? 'light' : 'dark';
  return 'assets/borders/logos/$dir/$brand.webp';
}

/// Returns the parameters for blurring the background. The export blurs a thumbnail with thumbSigma
/// and enlarges it to the canvas; the preview blurs on the reference canvas with canvasSigma. Both
/// look equally blurred.
({int thumbW, int thumbH, double canvasSigma, double thumbSigma}) computeBlurParams({
  required double srcWidth,
  required double srcHeight,
  required double blurSigma,
  required double refCanvasWidth,
  required double refCanvasHeight,
  double maxThumbEdge = 256.0,
}) {
  final srcLong = math.max(srcWidth, srcHeight);
  final downscale = srcLong > maxThumbEdge ? maxThumbEdge / srcLong : 1.0;
  final thumbW = math.max(1, (srcWidth * downscale).round());
  final thumbH = math.max(1, (srcHeight * downscale).round());
  final fillScale = math.max(refCanvasWidth / thumbW, refCanvasHeight / thumbH);
  final canvasSigma = (blurSigma * downscale * fillScale).clamp(0.0, 50.0);
  return (thumbW: thumbW, thumbH: thumbH, canvasSigma: canvasSigma, thumbSigma: canvasSigma / fillScale);
}
