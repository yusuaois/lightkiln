import 'dart:ui';

import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/foundation.dart';
import '../theme/app_colors.dart';

enum BackgroundType {
  solidColor,

  /// Custom image from Lightkiln/custom_watermarks/.
  image,

  /// The developed photo with a Gaussian blur.
  blurredOriginal,
}

/// Light or dark: decides the text color and the logo folder.
enum WatermarkColorMode { light, dark }

/// Position of the info layer (logo and EXIF).
enum InfoPlacement {
  /// Above the photo.
  above,

  /// Below the photo.
  below,

  /// Over the photo, top left.
  overlayTopLeft,

  /// Over the photo, top right.
  overlayTopRight,

  /// Over the photo, bottom left.
  overlayBottomLeft,

  /// Over the photo, bottom right.
  overlayBottomRight,
}

extension InfoPlacementExt on InfoPlacement {
  /// Whether the info layer lies over the photo.
  bool get isOverlay => switch (this) {
    InfoPlacement.overlayTopLeft ||
    InfoPlacement.overlayTopRight ||
    InfoPlacement.overlayBottomLeft ||
    InfoPlacement.overlayBottomRight => true,
    _ => false,
  };
}

/// Source of the EXIF text.
enum ExifMode {
  /// Taken from RawMetadata.
  auto,

  /// Text entered by the user.
  custom,
}

/// EXIF fields that can be shown in the watermark.
enum ExifField {
  cameraModel,

  lensModel,

  /// ISO
  iso,

  aperture,

  shutter,

  focalLength,
}

extension ExifFieldExt on ExifField {
  String get displayLabelKey => switch (this) {
    ExifField.cameraModel => 'watermarkExifCamera',
    ExifField.lensModel => 'watermarkExifLens',
    ExifField.iso => 'ISO',
    ExifField.aperture => 'watermarkExifAperture',
    ExifField.shutter => 'watermarkExifShutter',
    ExifField.focalLength => 'watermarkExifFocalLength',
  };
}

enum LogoSource {
  /// Built-in brand logo (assets/borders/logos/).
  builtin,

  /// Logo imported by the user.
  custom,
}

/// Aspect ratio of the canvas.
enum CanvasAspectRatio {
  /// Follows the photo.
  auto,

  square,

  /// 4:3
  ratio4_3,

  /// 3:2
  ratio3_2,

  /// 16:9
  ratio16_9,

  ratio3_4,

  ratio2_3,

  ratio9_16,
}

/// Width / height, null for auto.
extension CanvasAspectRatioExt on CanvasAspectRatio {
  double? get value => switch (this) {
    CanvasAspectRatio.auto => null,
    CanvasAspectRatio.square => 1.0,
    CanvasAspectRatio.ratio4_3 => 4.0 / 3.0,
    CanvasAspectRatio.ratio3_2 => 3.0 / 2.0,
    CanvasAspectRatio.ratio16_9 => 16.0 / 9.0,
    CanvasAspectRatio.ratio3_4 => 3.0 / 4.0,
    CanvasAspectRatio.ratio2_3 => 2.0 / 3.0,
    CanvasAspectRatio.ratio9_16 => 9.0 / 16.0,
  };

  /// Label shown in the UI.
  String get displayLabel => switch (this) {
    CanvasAspectRatio.auto => tr("auto"),
    CanvasAspectRatio.square => '1:1',
    CanvasAspectRatio.ratio4_3 => '4:3',
    CanvasAspectRatio.ratio3_2 => '3:2',
    CanvasAspectRatio.ratio16_9 => '16:9',
    CanvasAspectRatio.ratio3_4 => '3:4',
    CanvasAspectRatio.ratio2_3 => '2:3',
    CanvasAspectRatio.ratio9_16 => '9:16',
  };
}

/// Brands with a built-in logo.
const kAvailableLogoBrands = [
  'canon',
  'caye',
  'dji',
  'fujifilm',
  'hasselblad',
  'leica',
  'nikon',
  'olympus',
  'panasonic',
  'pentax',
  'ricoh',
  'sony',
  'zeiss',
];

/// All settings of the watermark border.
@immutable
class WatermarkConfig {
  final bool enabled;

  // ---- Layout ----
  final double blurRadius; // 0–100 px
  final double borderWidth; // 20–200 px
  final double imageScale; // 0.0–1.0

  // ---- Look ----
  final double cornerRadius; // 0–100 px
  final double shadowIntensity; // 0.0–1.0

  // ---- Background ----
  final BackgroundType backgroundType;
  final Color backgroundColor;

  /// File name of the custom background in Lightkiln/custom_watermarks/.
  final String? customBackgroundPath;

  /// Aspect ratio of the canvas. Null or auto follows the photo.
  final CanvasAspectRatio canvasAspectRatio;

  // ── Logo ──
  final LogoSource logoSource;

  /// Built-in brand, when logoSource == builtin.
  final String? logoBrand;

  /// File name of the custom logo in custom_watermarks/, when logoSource == custom.
  final String? customLogoPath;
  final double logoSize; // Relative size, 0.0–1.0
  final double logoOpacity; // 0.0–1.0

  // ---- Text and EXIF ----
  final bool showExif;
  final ExifMode exifMode;

  /// Selected EXIF fields. Empty shows all.
  final Set<ExifField> enabledExifFields;

  /// Custom EXIF text, when exifMode == custom.
  final String? customExifText;
  final String? fontFamily;
  final double fontSize; // pt
  final int fontWeightIndex; // 0=w400 … 4=w800
  final double textOpacity; // 0.0–1.0
  final double textPadding; // Content margin in px
  final WatermarkColorMode colorMode;
  final InfoPlacement infoPlacement;

  /// Language of the UI: Chinese characters have different glyphs per region. Set only for exports
  /// and not saved; the preview follows the UI.
  final Locale? locale;

  const WatermarkConfig({
    this.enabled = false,
    this.blurRadius = 30.0,
    this.borderWidth = 80.0,
    this.imageScale = 0.85,
    this.cornerRadius = 12.0,
    this.shadowIntensity = 0.35,
    this.backgroundType = BackgroundType.blurredOriginal,
    this.backgroundColor = AppColors.fallbackBg,
    this.customBackgroundPath,
    this.canvasAspectRatio = CanvasAspectRatio.auto,
    this.logoSource = LogoSource.builtin,
    this.logoBrand,
    this.customLogoPath,
    this.logoSize = 0.5,
    this.logoOpacity = 0.9,
    this.showExif = true,
    this.exifMode = ExifMode.auto,
    this.enabledExifFields = const {},
    this.customExifText,
    this.fontFamily,
    this.fontSize = 13.0,
    this.fontWeightIndex = 2, // w600
    this.textOpacity = 0.9,
    this.textPadding = 12.0,
    this.colorMode = WatermarkColorMode.light,
    this.infoPlacement = InfoPlacement.below,
    this.locale,
  });

  static const defaults = WatermarkConfig();

  WatermarkConfig get toggled => copyWith(enabled: !enabled);

  /// Changes the background to [color], and the text and logo to light or dark, whichever stands
  /// out from it. Over the photo they stay as they are.
  WatermarkConfig withBackgroundColor(Color color) => copyWith(
    backgroundColor: color,
    colorMode: switch (color.computeLuminance()) {
      _ when infoPlacement.isOverlay => null,
      // Black and white have the same contrast to 0.18.
      > 0.18 => WatermarkColorMode.dark,
      _ => WatermarkColorMode.light,
    },
  );

  WatermarkConfig copyWith({
    bool? enabled,
    double? blurRadius,
    double? borderWidth,
    double? imageScale,
    double? cornerRadius,
    double? shadowIntensity,
    BackgroundType? backgroundType,
    Color? backgroundColor,
    String? customBackgroundPath,
    bool clearCustomBg = false,
    CanvasAspectRatio? canvasAspectRatio,
    LogoSource? logoSource,
    String? logoBrand,
    bool clearLogoBrand = false,
    String? customLogoPath,
    bool clearCustomLogo = false,
    double? logoSize,
    double? logoOpacity,
    bool? showExif,
    ExifMode? exifMode,
    Set<ExifField>? enabledExifFields,
    bool clearExifFields = false,
    String? customExifText,
    bool clearCustomExif = false,
    String? fontFamily,
    bool clearFontFamily = false,
    double? fontSize,
    int? fontWeightIndex,
    double? textOpacity,
    double? textPadding,
    WatermarkColorMode? colorMode,
    InfoPlacement? infoPlacement,
    Locale? locale,
  }) => WatermarkConfig(
    enabled: enabled ?? this.enabled,
    blurRadius: blurRadius ?? this.blurRadius,
    borderWidth: borderWidth ?? this.borderWidth,
    imageScale: imageScale ?? this.imageScale,
    cornerRadius: cornerRadius ?? this.cornerRadius,
    shadowIntensity: shadowIntensity ?? this.shadowIntensity,
    backgroundType: backgroundType ?? this.backgroundType,
    backgroundColor: backgroundColor ?? this.backgroundColor,
    customBackgroundPath: clearCustomBg
        ? null
        : (customBackgroundPath ?? this.customBackgroundPath),
    canvasAspectRatio: canvasAspectRatio ?? this.canvasAspectRatio,
    logoSource: logoSource ?? this.logoSource,
    logoBrand: clearLogoBrand ? null : (logoBrand ?? this.logoBrand),
    customLogoPath: clearCustomLogo
        ? null
        : (customLogoPath ?? this.customLogoPath),
    logoSize: logoSize ?? this.logoSize,
    logoOpacity: logoOpacity ?? this.logoOpacity,
    showExif: showExif ?? this.showExif,
    exifMode: exifMode ?? this.exifMode,
    enabledExifFields: clearExifFields
        ? {}
        : (enabledExifFields ?? this.enabledExifFields),
    customExifText: clearCustomExif
        ? null
        : (customExifText ?? this.customExifText),
    fontFamily: clearFontFamily ? null : (fontFamily ?? this.fontFamily),
    fontSize: fontSize ?? this.fontSize,
    fontWeightIndex: fontWeightIndex ?? this.fontWeightIndex,
    textOpacity: textOpacity ?? this.textOpacity,
    textPadding: textPadding ?? this.textPadding,
    colorMode: colorMode ?? this.colorMode,
    infoPlacement: infoPlacement ?? this.infoPlacement,
    locale: locale ?? this.locale,
  );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is WatermarkConfig &&
          enabled == other.enabled &&
          blurRadius == other.blurRadius &&
          borderWidth == other.borderWidth &&
          imageScale == other.imageScale &&
          cornerRadius == other.cornerRadius &&
          shadowIntensity == other.shadowIntensity &&
          backgroundType == other.backgroundType &&
          backgroundColor == other.backgroundColor &&
          customBackgroundPath == other.customBackgroundPath &&
          canvasAspectRatio == other.canvasAspectRatio &&
          logoSource == other.logoSource &&
          logoBrand == other.logoBrand &&
          customLogoPath == other.customLogoPath &&
          logoSize == other.logoSize &&
          logoOpacity == other.logoOpacity &&
          showExif == other.showExif &&
          exifMode == other.exifMode &&
          setEquals(enabledExifFields, other.enabledExifFields) &&
          customExifText == other.customExifText &&
          fontFamily == other.fontFamily &&
          fontSize == other.fontSize &&
          fontWeightIndex == other.fontWeightIndex &&
          textOpacity == other.textOpacity &&
          textPadding == other.textPadding &&
          colorMode == other.colorMode &&
          infoPlacement == other.infoPlacement &&
          locale == other.locale;

  @override
  int get hashCode => Object.hashAll([
    enabled,
    blurRadius,
    borderWidth,
    imageScale,
    cornerRadius,
    shadowIntensity,
    backgroundType,
    backgroundColor,
    customBackgroundPath,
    canvasAspectRatio,
    logoSource,
    logoBrand,
    customLogoPath,
    logoSize,
    logoOpacity,
    showExif,
    exifMode,
    Object.hashAll(enabledExifFields),
    customExifText,
    fontFamily,
    fontSize,
    fontWeightIndex,
    textOpacity,
    textPadding,
    colorMode,
    infoPlacement,
    locale,
  ]);

  // ---- JSON ----

  Map<String, dynamic> toJson() => {
    'version': 1,
    'blurRadius': blurRadius,
    'borderWidth': borderWidth,
    'imageScale': imageScale,
    'cornerRadius': cornerRadius,
    'shadowIntensity': shadowIntensity,
    'backgroundType': backgroundType.name,
    'backgroundColor': backgroundColor.toARGB32(),
    'customBackgroundPath': customBackgroundPath,
    'canvasAspectRatio': canvasAspectRatio.name,
    'logoSource': logoSource.name,
    'logoBrand': logoBrand,
    'customLogoPath': customLogoPath,
    'logoSize': logoSize,
    'logoOpacity': logoOpacity,
    'showExif': showExif,
    'exifMode': exifMode.name,
    'enabledExifFields': enabledExifFields.map((f) => f.name).toList(),
    'customExifText': customExifText,
    'fontFamily': fontFamily,
    'fontSize': fontSize,
    'fontWeightIndex': fontWeightIndex,
    'textOpacity': textOpacity,
    'textPadding': textPadding,
    'colorMode': colorMode.name,
    'infoPlacement': infoPlacement.name,
  };

  /// Parses the settings. Unreadable items get their default, and numbers are clamped to the slider
  /// ranges.
  ///
  /// The main switch is always off after a start.
  factory WatermarkConfig.fromJson(Map<String, dynamic> json) {
    T read<T>(String key, T fallback) => switch (json[key]) {
      final T v => v,
      _ => fallback,
    };
    double number(String key, double fallback, double min, double max) => switch (json[key]) {
      final num v => v.toDouble().clamp(min, max),
      _ => fallback,
    };
    T named<T extends Enum>(String key, List<T> values, T fallback) => values.asNameMap()[json[key]] ?? fallback;

    const d = defaults;
    final argb = json['backgroundColor'];
    return WatermarkConfig(
      blurRadius: number('blurRadius', d.blurRadius, 0, 100),
      borderWidth: number('borderWidth', d.borderWidth, 20, 200),
      imageScale: number('imageScale', d.imageScale, 0, 1),
      cornerRadius: number('cornerRadius', d.cornerRadius, 0, 100),
      shadowIntensity: number('shadowIntensity', d.shadowIntensity, 0, 1),
      backgroundType: named('backgroundType', BackgroundType.values, d.backgroundType),
      backgroundColor: argb is int ? Color(argb) : d.backgroundColor,
      customBackgroundPath: read('customBackgroundPath', d.customBackgroundPath),
      canvasAspectRatio: named('canvasAspectRatio', CanvasAspectRatio.values, d.canvasAspectRatio),
      logoSource: named('logoSource', LogoSource.values, d.logoSource),
      logoBrand: read('logoBrand', d.logoBrand),
      customLogoPath: read('customLogoPath', d.customLogoPath),
      logoSize: number('logoSize', d.logoSize, 0.1, 1),
      logoOpacity: number('logoOpacity', d.logoOpacity, 0, 1),
      showExif: read('showExif', d.showExif),
      exifMode: named('exifMode', ExifMode.values, d.exifMode),
      enabledExifFields: {
        if (json['enabledExifFields'] case final List<dynamic> names)
          for (final name in names) ?ExifField.values.asNameMap()[name],
      },
      customExifText: read('customExifText', d.customExifText),
      fontFamily: read('fontFamily', d.fontFamily),
      fontSize: number('fontSize', d.fontSize, 8, 36),
      fontWeightIndex: number('fontWeightIndex', d.fontWeightIndex.toDouble(), 0, 4).round(),
      textOpacity: number('textOpacity', d.textOpacity, 0, 1),
      textPadding: number('textPadding', d.textPadding, 4, 60),
      colorMode: named('colorMode', WatermarkColorMode.values, d.colorMode),
      infoPlacement: named('infoPlacement', InfoPlacement.values, d.infoPlacement),
    );
  }
}
