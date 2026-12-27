import 'package:lightkiln/core/models/hsl_bands.dart';
import 'package:lightkiln/core/models/crop_params.dart';
import 'package:lightkiln/core/models/grain_params.dart';
import 'package:lightkiln/core/models/lens_correction_params.dart';
import 'package:lightkiln/core/models/perspective_params.dart';
import 'package:flutter/foundation.dart';

import '../../brushes/shared/stamp/stamp_mark.dart';
import '../../persistence/tolerant_json.dart';
import 'local_adjustment.dart';
import 'rgb_curves.dart';

/// A change of parameters made by a control. It gets the current ones, because after a slow frame
/// several changes can arrive before the controls are built again.
typedef ParamsEdit = AdjustmentParams Function(AdjustmentParams p);

@immutable
class AdjustmentParams {
  final double exposure; // EV [-5, +5]
  final int temperature; // K [2000, 12000]
  final double tint; // [-100, +100]
  final double contrast; // [-100, +100]
  final double highlights;
  final double shadows;
  final double whites;
  final double blacks;
  final double saturation;
  final double vibrance;
  final double sharpenAmount; // 0–100, 0 = off
  final double sharpenRadius; // 0.5–3.0 pixels
  final double sharpenMasking; // 0–100, 0 sharpens the whole image
  final double denoiseLuma; // 0–100
  final double denoiseColor; // 0–100
  final String lutNameA;
  final double lutIntensity;
  final String lutNameB;
  final double lutIntensityB;
  final RgbCurves curves;
  final HslBands hsl;
  final GrainParams grain;
  final CropParams crop;
  final List<LocalAdjustment> locals;
  final LensCorrectionParams lensCorrection;
  final PerspectiveParams perspective;

  /// Whether super-resolution is on.
  final bool srEnabled;

  /// Super-resolution factor. Always 2 so far.
  final int srScale;

  /// Marks of all brushes, by [BrushManifest.id].
  final Map<String, List<StampMark>> brushMarks;

  /// Unreadable marks of the sidecar by brush id, kept and written back verbatim.
  ///
  /// Holds the whole list of an unknown brush id, and single marks of known brushes that cannot be
  /// parsed. Neither rendering nor the UI uses them.
  final Map<String, List<UnknownJson>> unknownBrushMarks;

  const AdjustmentParams({
    this.exposure = 0.0,
    this.temperature = 5500,
    this.tint = 0.0,
    this.contrast = 0.0,
    this.highlights = 0.0,
    this.shadows = 0.0,
    this.whites = 0.0,
    this.blacks = 0.0,
    this.saturation = 0.0,
    this.vibrance = 0.0,
    this.sharpenAmount = 0.0,
    this.sharpenRadius = 1.0,
    this.sharpenMasking = 0.0,
    this.denoiseLuma = 0.0,
    this.denoiseColor = 0.0,
    this.lutNameA = '',
    this.lutIntensity = 1.0,
    this.lutNameB = '',
    this.lutIntensityB = 1.0,
    this.curves = RgbCurves.identity,
    this.hsl = HslBands.neutral,
    this.grain = GrainParams.neutral,
    this.crop = CropParams.identity,
    this.locals = const [],
    this.lensCorrection = LensCorrectionParams.neutral,
    this.perspective = PerspectiveParams.identity,
    this.srEnabled = false,
    this.srScale = 2,
    this.brushMarks = const {},
    this.unknownBrushMarks = const {},
  });

  static const neutral = AdjustmentParams();

  AdjustmentParams copyWith({
    double? exposure,
    int? temperature,
    double? tint,
    double? contrast,
    double? highlights,
    double? shadows,
    double? whites,
    double? blacks,
    double? saturation,
    double? vibrance,
    double? sharpenAmount,
    double? sharpenRadius,
    double? sharpenMasking,
    double? denoiseLuma,
    double? denoiseColor,
    String? lutNameA,
    double? lutIntensity,
    String? lutNameB,
    double? lutIntensityB,
    RgbCurves? curves,
    HslBands? hsl,
    GrainParams? grain,
    CropParams? crop,
    List<LocalAdjustment>? locals,
    LensCorrectionParams? lensCorrection,
    PerspectiveParams? perspective,
    bool? srEnabled,
    int? srScale,
    Map<String, List<StampMark>>? brushMarks,
    Map<String, List<UnknownJson>>? unknownBrushMarks,
  }) => AdjustmentParams(
    exposure: exposure ?? this.exposure,
    temperature: temperature ?? this.temperature,
    tint: tint ?? this.tint,
    contrast: contrast ?? this.contrast,
    highlights: highlights ?? this.highlights,
    shadows: shadows ?? this.shadows,
    whites: whites ?? this.whites,
    blacks: blacks ?? this.blacks,
    saturation: saturation ?? this.saturation,
    vibrance: vibrance ?? this.vibrance,
    sharpenAmount: sharpenAmount ?? this.sharpenAmount,
    sharpenRadius: sharpenRadius ?? this.sharpenRadius,
    sharpenMasking: sharpenMasking ?? this.sharpenMasking,
    denoiseLuma: denoiseLuma ?? this.denoiseLuma,
    denoiseColor: denoiseColor ?? this.denoiseColor,
    lutNameA: lutNameA ?? this.lutNameA,
    lutIntensity: lutIntensity ?? this.lutIntensity,
    lutNameB: lutNameB ?? this.lutNameB,
    lutIntensityB: lutIntensityB ?? this.lutIntensityB,
    curves: curves ?? this.curves,
    hsl: hsl ?? this.hsl,
    grain: grain ?? this.grain,
    crop: crop ?? this.crop,
    locals: locals ?? this.locals,
    lensCorrection: lensCorrection ?? this.lensCorrection,
    perspective: perspective ?? this.perspective,
    srEnabled: srEnabled ?? this.srEnabled,
    srScale: srScale ?? this.srScale,
    brushMarks: brushMarks ?? this.brushMarks,
    unknownBrushMarks: unknownBrushMarks ?? this.unknownBrushMarks,
  );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AdjustmentParams &&
          exposure == other.exposure &&
          temperature == other.temperature &&
          tint == other.tint &&
          contrast == other.contrast &&
          highlights == other.highlights &&
          shadows == other.shadows &&
          whites == other.whites &&
          blacks == other.blacks &&
          saturation == other.saturation &&
          vibrance == other.vibrance &&
          sharpenAmount == other.sharpenAmount &&
          sharpenRadius == other.sharpenRadius &&
          sharpenMasking == other.sharpenMasking &&
          denoiseLuma == other.denoiseLuma &&
          denoiseColor == other.denoiseColor &&
          lutNameA == other.lutNameA &&
          lutIntensity == other.lutIntensity &&
          lutNameB == other.lutNameB &&
          lutIntensityB == other.lutIntensityB &&
          curves == other.curves &&
          hsl == other.hsl &&
          grain == other.grain &&
          crop == other.crop &&
          lensCorrection == other.lensCorrection &&
          perspective == other.perspective &&
          srEnabled == other.srEnabled &&
          srScale == other.srScale &&
          listEquals(locals, other.locals) &&
          _mapEquals(brushMarks, other.brushMarks) &&
          _mapEquals(unknownBrushMarks, other.unknownBrushMarks);

  @override
  int get hashCode => Object.hashAll([
    exposure,
    temperature,
    tint,
    contrast,
    highlights,
    shadows,
    whites,
    blacks,
    saturation,
    vibrance,
    sharpenAmount,
    sharpenRadius,
    sharpenMasking,
    denoiseLuma,
    denoiseColor,
    lutNameA,
    lutIntensity,
    lutNameB,
    lutIntensityB,
    curves,
    hsl,
    grain,
    crop,
    Object.hashAll(locals),
    lensCorrection,
    perspective,
    srEnabled,
    srScale,
    Object.hashAll(
      brushMarks.entries.map(
        (e) => Object.hash(e.key, Object.hashAll(e.value)),
      ),
    ),
    Object.hashAll(
      unknownBrushMarks.entries.map(
        (e) => Object.hash(e.key, Object.hashAll(e.value)),
      ),
    ),
  ]);

  static bool _mapEquals<T>(Map<String, List<T>> a, Map<String, List<T>> b) {
    if (a.length != b.length) return false;
    for (final entry in a.entries) {
      if (!b.containsKey(entry.key)) return false;
      if (!listEquals(entry.value, b[entry.key])) return false;
    }
    return true;
  }

  Map<String, dynamic> toJson() => {
    'exposure': exposure,
    'temperature': temperature,
    'tint': tint,
    'contrast': contrast,
    'highlights': highlights,
    'shadows': shadows,
    'whites': whites,
    'blacks': blacks,
    'saturation': saturation,
    'vibrance': vibrance,
    'sharpenAmount': sharpenAmount,
    'sharpenRadius': sharpenRadius,
    'sharpenMasking': sharpenMasking,
    'denoiseLuma': denoiseLuma,
    'denoiseColor': denoiseColor,
    'lutNameA': lutNameA,
    'lutIntensity': lutIntensity,
    'lutNameB': lutNameB,
    'lutIntensityB': lutIntensityB,
    'curves': curves.toJson(),
    'hsl': hsl.toJson(),
    'grain': grain.toJson(),
    'crop': crop.toJson(),
    'locals': locals.map((e) => e.toJsonValue()).toList(),
    'lensCorrection': lensCorrection.toJson(),
    'perspective': perspective.toJson(),
    'srEnabled': srEnabled,
    'srScale': srScale,
    'brushMarks': {
      for (final id in {...brushMarks.keys, ...unknownBrushMarks.keys})
        id: [
          ...?brushMarks[id]?.map((m) => m.toJson()),
          ...?unknownBrushMarks[id]?.map((u) => u.value),
        ],
    },
  };

  /// Parses the parameters. An unreadable local adjustment becomes [LocalAdjustment.unparsedItem].
  ///
  /// The caller parses the marks (`SidecarService`, mark by mark).
  factory AdjustmentParams.fromJson(
    Map<String, dynamic> j, {
    Map<String, List<StampMark>>? brushMarks,
    Map<String, List<UnknownJson>>? unknownBrushMarks,
  }) {
    return AdjustmentParams(
      exposure: (j['exposure'] as num?)?.toDouble() ?? 0.0,
      temperature: (j['temperature'] as num?)?.toInt() ?? 5500,
      tint: (j['tint'] as num?)?.toDouble() ?? 0.0,
      contrast: (j['contrast'] as num?)?.toDouble() ?? 0.0,
      highlights: (j['highlights'] as num?)?.toDouble() ?? 0.0,
      shadows: (j['shadows'] as num?)?.toDouble() ?? 0.0,
      whites: (j['whites'] as num?)?.toDouble() ?? 0.0,
      blacks: (j['blacks'] as num?)?.toDouble() ?? 0.0,
      saturation: (j['saturation'] as num?)?.toDouble() ?? 0.0,
      vibrance: (j['vibrance'] as num?)?.toDouble() ?? 0.0,
      sharpenAmount: (j['sharpenAmount'] as num?)?.toDouble() ?? 0.0,
      sharpenRadius: (j['sharpenRadius'] as num?)?.toDouble() ?? 1.0,
      sharpenMasking: (j['sharpenMasking'] as num?)?.toDouble() ?? 0.0,
      denoiseLuma: (j['denoiseLuma'] as num?)?.toDouble() ?? 0.0,
      denoiseColor: (j['denoiseColor'] as num?)?.toDouble() ?? 0.0,
      lutNameA: j['lutNameA'] as String? ?? '',
      lutIntensity: (j['lutIntensity'] as num?)?.toDouble() ?? 1.0,
      lutNameB: j['lutNameB'] as String? ?? '',
      lutIntensityB: (j['lutIntensityB'] as num?)?.toDouble() ?? 1.0,
      curves: j['curves'] != null
          ? RgbCurves.fromJson(j['curves'] as Map<String, dynamic>)
          : RgbCurves.identity,
      hsl: j['hsl'] != null
          ? HslBands.fromJson(j['hsl'] as Map<String, dynamic>)
          : HslBands.neutral,
      grain: j['grain'] != null
          ? GrainParams.fromJson(j['grain'] as Map<String, dynamic>)
          : GrainParams.neutral,
      crop: j['crop'] != null
          ? CropParams.fromJson(j['crop'] as Map<String, dynamic>)
          : CropParams.identity,
      locals: parseListTolerant(
        j['locals'],
        (e, _) => LocalAdjustment.fromJson(e as Map<String, dynamic>),
        LocalAdjustment.unparsedItem,
      ),
      lensCorrection: j['lensCorrection'] != null
          ? LensCorrectionParams.fromJson(
              j['lensCorrection'] as Map<String, dynamic>,
            )
          : LensCorrectionParams.neutral,
      perspective: j['perspective'] != null
          ? PerspectiveParams.fromJson(j['perspective'] as Map<String, dynamic>)
          : PerspectiveParams.identity,
      srEnabled: j['srEnabled'] as bool? ?? false,
      srScale: (j['srScale'] as num?)?.toInt() ?? 2,
      brushMarks: brushMarks ?? const {},
      unknownBrushMarks: unknownBrushMarks ?? const {},
    );
  }
}
