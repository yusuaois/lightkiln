import 'dart:ui';

import 'package:flutter/foundation.dart';

import '../../persistence/tolerant_json.dart';

sealed class MaskShape {
  const MaskShape();

  Map<String, dynamic> toJson();

  /// Strict parser: throws on unknown types and wrong fields, so callers such as AI suggestions can
  /// report it.
  static MaskShape fromJson(Map<String, dynamic> j) {
    final type = j['type'] as String;
    switch (type) {
      case 'linear':
        return LinearGradientMask.fromJson(j);
      case 'radial':
        return RadialGradientMask.fromJson(j);
      case 'brush':
        return BrushMask.fromJson(j);
      default:
        throw FormatException('Unknown mask type: $type');
    }
  }

  /// Tolerant parser for sidecars: returns [UnknownMask] for unknown types and wrong fields.
  ///
  /// Still throws when [j] is not an object; the caller then makes the whole item a placeholder.
  static MaskShape fromJsonTolerant(Map<String, dynamic> j) {
    try {
      return fromJson(j);
    } catch (e) {
      return UnknownMask(UnknownJson(j, reason: '$e'));
    }
  }
}

/// Unreadable mask: a type of a newer version or damaged fields.
///
/// Has no effect when rendering, and [raw] is written back verbatim.
@immutable
class UnknownMask extends MaskShape {
  final UnknownJson raw;
  const UnknownMask(this.raw);

  @override
  Map<String, dynamic> toJson() => raw.value as Map<String, dynamic>;

  @override
  bool operator ==(Object other) =>
      identical(this, other) || (other is UnknownMask && raw == other.raw);

  @override
  int get hashCode => raw.hashCode;
}

@immutable
class LinearGradientMask extends MaskShape {
  /// Start point, normalized to 0–1.
  final double startX;
  final double startY;
  final double endX;
  final double endY;

  const LinearGradientMask({
    required this.startX,
    required this.startY,
    required this.endX,
    required this.endY,
  });

  static const defaultTopToBottom = LinearGradientMask(
    startX: 0.5,
    startY: 0.0,
    endX: 0.5,
    endY: 0.5,
  );

  LinearGradientMask copyWith({
    double? startX,
    double? startY,
    double? endX,
    double? endY,
  }) => LinearGradientMask(
    startX: startX ?? this.startX,
    startY: startY ?? this.startY,
    endX: endX ?? this.endX,
    endY: endY ?? this.endY,
  );

  @override
  Map<String, dynamic> toJson() => {
    'type': 'linear',
    'startX': startX,
    'startY': startY,
    'endX': endX,
    'endY': endY,
  };

  factory LinearGradientMask.fromJson(Map<String, dynamic> j) =>
      LinearGradientMask(
        startX: (j['startX'] as num?)?.toDouble() ?? 0.5,
        startY: (j['startY'] as num?)?.toDouble() ?? 0.0,
        endX: (j['endX'] as num?)?.toDouble() ?? 0.5,
        endY: (j['endY'] as num?)?.toDouble() ?? 0.5,
      );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is LinearGradientMask &&
          startX == other.startX &&
          startY == other.startY &&
          endX == other.endX &&
          endY == other.endY);

  @override
  int get hashCode => Object.hash(startX, startY, endX, endY);
}

@immutable
class RadialGradientMask extends MaskShape {
  final double centerX;
  final double centerY;
  final double radiusX; // Radius along x, 0–1
  final double radiusY;
  final double rotation; // Radians
  final double feather; // 0–1: 0 is a hard edge, 1 the softest
  final bool inverted; // Whether the mask is outside the ellipse

  const RadialGradientMask({
    required this.centerX,
    required this.centerY,
    required this.radiusX,
    required this.radiusY,
    this.rotation = 0.0,
    this.feather = 0.5,
    this.inverted = false,
  });

  static const defaultCircle = RadialGradientMask(
    centerX: 0.5,
    centerY: 0.5,
    radiusX: 0.25,
    radiusY: 0.25,
  );

  RadialGradientMask copyWith({
    double? centerX,
    double? centerY,
    double? radiusX,
    double? radiusY,
    double? rotation,
    double? feather,
    bool? inverted,
  }) => RadialGradientMask(
    centerX: centerX ?? this.centerX,
    centerY: centerY ?? this.centerY,
    radiusX: radiusX ?? this.radiusX,
    radiusY: radiusY ?? this.radiusY,
    rotation: rotation ?? this.rotation,
    feather: feather ?? this.feather,
    inverted: inverted ?? this.inverted,
  );

  @override
  Map<String, dynamic> toJson() => {
    'type': 'radial',
    'centerX': centerX,
    'centerY': centerY,
    'radiusX': radiusX,
    'radiusY': radiusY,
    'rotation': rotation,
    'feather': feather,
    'inverted': inverted,
  };

  factory RadialGradientMask.fromJson(Map<String, dynamic> j) =>
      RadialGradientMask(
        centerX: (j['centerX'] as num).toDouble(),
        centerY: (j['centerY'] as num).toDouble(),
        radiusX: (j['radiusX'] as num).toDouble(),
        radiusY: (j['radiusY'] as num).toDouble(),
        rotation: (j['rotation'] as num?)?.toDouble() ?? 0.0,
        feather: (j['feather'] as num?)?.toDouble() ?? 0.5,
        inverted: j['inverted'] as bool? ?? false,
      );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is RadialGradientMask &&
          centerX == other.centerX &&
          centerY == other.centerY &&
          radiusX == other.radiusX &&
          radiusY == other.radiusY &&
          rotation == other.rotation &&
          feather == other.feather &&
          inverted == other.inverted);

  @override
  int get hashCode => Object.hash(
    centerX,
    centerY,
    radiusX,
    radiusY,
    rotation,
    feather,
    inverted,
  );
}

@immutable
class BrushStroke {
  final List<Offset> points; // Normalized to 0–1 in the cropped output
  final double radius; // Relative to the width
  final double hardness; // 0–1, 1 is a hard edge
  final double flow; // Amount deposited per stroke, 0–1
  final bool erase;
  final bool autoMask; // Auto Mask, snaps to edges
  final double tolerance; // Color tolerance 0–1. Higher values accept a wider range.
  final double edgeStrength; // Edge strength of the guided filter, 0–1

  const BrushStroke({
    required this.points,
    required this.radius,
    this.hardness = 0.8,
    this.flow = 1.0,
    this.erase = false,
    this.autoMask = false,
    this.tolerance = 0.15,
    this.edgeStrength = 0.6,
  });

  Map<String, dynamic> toJson() => {
    'points': points.map((p) => [p.dx, p.dy]).toList(),
    'radius': radius,
    'hardness': hardness,
    'flow': flow,
    'erase': erase,
    'autoMask': autoMask,
    'tolerance': tolerance,
    'edgeStrength': edgeStrength,
  };

  factory BrushStroke.fromJson(Map<String, dynamic> j) => BrushStroke(
    points: (j['points'] as List).map((e) {
      final l = e as List;
      return Offset((l[0] as num).toDouble(), (l[1] as num).toDouble());
    }).toList(),
    radius: (j['radius'] as num).toDouble(),
    hardness: (j['hardness'] as num?)?.toDouble() ?? 0.8,
    flow: (j['flow'] as num?)?.toDouble() ?? 1.0,
    erase: j['erase'] as bool? ?? false,
    autoMask: j['autoMask'] as bool? ?? false,
    tolerance: (j['tolerance'] as num?)?.toDouble() ?? 0.15,
    edgeStrength: (j['edgeStrength'] as num?)?.toDouble() ?? 0.6,
  );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is BrushStroke &&
          radius == other.radius &&
          hardness == other.hardness &&
          flow == other.flow &&
          erase == other.erase &&
          autoMask == other.autoMask &&
          tolerance == other.tolerance &&
          edgeStrength == other.edgeStrength &&
          listEquals(points, other.points));

  @override
  int get hashCode => Object.hash(
    radius,
    hardness,
    flow,
    erase,
    autoMask,
    tolerance,
    edgeStrength,
    Object.hashAll(points),
  );
}

/// Space of the guide image a baseRaster was made from. Used by the v1 migration.
enum RasterGuideSpace {
  /// Source image without lens correction (guide with only develop applied).
  source,

  /// Lens-corrected source image (guide with pixel brush marks composited).
  lensCorrected,
}

@immutable
class BrushMask extends MaskShape {
  final List<BrushStroke> strokes;
  final Uint8List? baseRaster;
  final int baseW;
  final int baseH;

  /// Area covered by the baseRaster: a pixel rectangle `[left, top, right, bottom]` in the guide
  /// image, the full-size source or its lens-corrected version.
  final List<int>? baseExtent;

  /// Space of the guide the baseRaster was made from.
  final RasterGuideSpace? baseGuideSpace;

  /// Original JSON of a base reference that cannot be resolved (file missing, hash mismatch,
  /// unreadable).
  ///
  /// It is written back verbatim, and [baseRaster] is null.
  final UnknownJson? unresolvedBase;

  const BrushMask({
    this.strokes = const [],
    this.baseRaster,
    this.baseW = 0,
    this.baseH = 0,
    this.baseExtent,
    this.baseGuideSpace,
    this.unresolvedBase,
  });

  BrushMask copyWith({
    List<BrushStroke>? strokes,
    Uint8List? baseRaster,
    int? baseW,
    int? baseH,
    List<int>? baseExtent,
    RasterGuideSpace? baseGuideSpace,
  }) => BrushMask(
    strokes: strokes ?? this.strokes,
    baseRaster: baseRaster ?? this.baseRaster,
    baseW: baseW ?? this.baseW,
    baseH: baseH ?? this.baseH,
    baseExtent: baseExtent ?? this.baseExtent,
    baseGuideSpace: baseGuideSpace ?? this.baseGuideSpace,
    unresolvedBase: baseRaster != null ? null : unresolvedBase,
  );

  BrushMask addStroke(BrushStroke s) => copyWith(strokes: [...strokes, s]);

  bool get isEmpty => strokes.isEmpty && baseRaster == null;

  /// Writes only metadata for `base`. The pixels are stored as an asset, whose id (`asset`)
  /// `SidecarService` fills in (see `lib/persistence/asset_store.dart`).
  @override
  Map<String, dynamic> toJson() => {
    'type': 'brush',
    'strokes': strokes.map((s) => s.toJson()).toList(),
    if (baseRaster != null)
      'base': {
        'w': baseW,
        'h': baseH,
        if (baseExtent != null) 'extent': baseExtent,
        if (baseGuideSpace != null) 'guideSpace': baseGuideSpace!.name,
      }
    else if (unresolvedBase != null)
      'base': unresolvedBase!.value,
  };

  /// Keeps `base` in [unresolvedBase] until [resolveBase] replaces it by pixels.
  factory BrushMask.fromJson(Map<String, dynamic> j) => BrushMask(
    strokes:
        (j['strokes'] as List?)
            ?.map(
              (e) => BrushStroke.fromJson(Map<String, dynamic>.from(e as Map)),
            )
            .toList() ??
        const [],
    unresolvedBase: j.containsKey('base') ? UnknownJson(j['base']) : null,
  );

  /// Resolves the base reference with the asset table.
  ///
  /// Returned unchanged when the asset is missing, its size differs or a field is unreadable; the
  /// reference then stays in [unresolvedBase] and is written back verbatim. A missing extent or
  /// guideSpace is allowed and gives null.
  BrushMask resolveBase(Uint8List? Function(String assetId) pixelsOf) {
    final b = unresolvedBase?.value;
    if (b is! Map) return this;
    final id = b['asset'], w = b['w'], h = b['h'];
    if (id is! String || w is! int || h is! int) return this;

    final rawSpace = b['guideSpace'];
    final space = RasterGuideSpace.values.asNameMap()[rawSpace];
    if (rawSpace != null && space == null) return this;

    final ext = b['extent'];
    if (ext != null &&
        (ext is! List || ext.length != 4 || ext.any((v) => v is! int))) {
      return this;
    }

    final pixels = pixelsOf(id);
    if (pixels == null || pixels.length != w * h) return this;
    return BrushMask(
      strokes: strokes,
      baseRaster: pixels,
      baseW: w,
      baseH: h,
      baseExtent: ext == null ? null : List<int>.unmodifiable(ext as List),
      baseGuideSpace: space,
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is BrushMask &&
          baseW == other.baseW &&
          baseH == other.baseH &&
          identical(baseRaster, other.baseRaster) &&
          listEquals(baseExtent, other.baseExtent) &&
          baseGuideSpace == other.baseGuideSpace &&
          unresolvedBase == other.unresolvedBase &&
          listEquals(strokes, other.strokes));

  @override
  int get hashCode => Object.hash(
    Object.hashAll(strokes),
    identityHashCode(baseRaster),
    baseW,
    baseH,
    baseExtent == null ? null : Object.hashAll(baseExtent!),
    baseGuideSpace,
    unresolvedBase,
  );
}
