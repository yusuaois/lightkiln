import 'dart:ui' show Rect;

import 'package:flutter/foundation.dart';

import '../color/color_distance.dart';
import '../geometry/raster_frame.dart';
import '../geometry/vec.dart';
import 'node_id.dart';
import 'raw_json.dart';
import 'stroke.dart';

/// How a component is folded into the coverage c, which starts at 0.
///
/// add: c ← c + (1 − c)·x; subtract: c ← c·(1 − x); intersect: c ← c·x.
enum MaskOp { add, subtract, intersect }

/// Mask component. Type ids, versions and codecs are registered in `lib/core/registry/`.
sealed class MaskComponent {
  const MaskComponent();

  NodeId get id;
  MaskOp get op;
  bool get enabled;

  /// Opacity of the component, 0–1.
  double get opacity;
  JsonExtras get extras;
}

/// Brush component: strokes (paint = srcOver, erase = dstOut) with optional edge-aware refinement.
@immutable
final class BrushComponent extends MaskComponent {
  @override
  final NodeId id;
  @override
  final MaskOp op;
  @override
  final bool enabled;
  @override
  final double opacity;
  final List<Stroke> strokes;
  final EdgeRefine? refine;
  @override
  JsonExtras get extras => _extras ?? JsonExtras.empty;
  final JsonExtras? _extras;

  const BrushComponent({
    required this.id,
    this.op = MaskOp.add,
    this.enabled = true,
    this.opacity = 1.0,
    this.strokes = const [],
    this.refine,
    JsonExtras? extras,
  }) : _extras = extras;

  /// Bounding box of all strokes, in canonical pixels.
  Rect? get bounds {
    Rect? r;
    for (final s in strokes) {
      final b = s.bounds;
      if (b == null) continue;
      r = r == null ? b : r.expandToInclude(b);
    }
    return r;
  }

  BrushComponent copyWith({
    MaskOp? op,
    bool? enabled,
    double? opacity,
    List<Stroke>? strokes,
  }) => BrushComponent(
    id: id,
    op: op ?? this.op,
    enabled: enabled ?? this.enabled,
    opacity: opacity ?? this.opacity,
    strokes: strokes ?? this.strokes,
    refine: refine,
    extras: _extras,
  );

  /// The same component with the Auto Mask parameters [refine]; null turns it off.
  BrushComponent withRefine(EdgeRefine? refine) => BrushComponent(
    id: id,
    op: op,
    enabled: enabled,
    opacity: opacity,
    strokes: strokes,
    refine: refine,
    extras: _extras,
  );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is BrushComponent &&
          id == other.id &&
          op == other.op &&
          enabled == other.enabled &&
          opacity == other.opacity &&
          refine == other.refine &&
          extras == other.extras &&
          listEquals(strokes, other.strokes));

  @override
  int get hashCode => Object.hash(
    id,
    op,
    enabled,
    opacity,
    refine,
    extras,
    Object.hashAll(strokes),
  );
}

/// Auto Mask: paints only pixels whose color is close to those under the brush tip (color gate,
/// `dab_coverage_gated.frag`). The parameters mean the same as in v1.
@immutable
final class EdgeRefine {
  /// Color tolerance 0–1. Higher values accept a wider range.
  final double tolerance;

  /// Edge strength 0–1. Used only by the guided filter (`DocGraphBuilder.debugEdgeRefine`), not by
  /// the color gate.
  final double edgeStrength;

  const EdgeRefine({this.tolerance = 0.15, this.edgeStrength = 0.6});

  @override
  bool operator ==(Object other) =>
      other is EdgeRefine &&
      other.tolerance == tolerance &&
      other.edgeStrength == edgeStrength;

  @override
  int get hashCode => Object.hash(tolerance, edgeStrength);
}

/// Linear gradient. The anchors are in canonical space and are mapped to output space, where it is
/// evaluated.
///
/// `t = dot(p − s', e' − s') / ‖e' − s'‖²`, coverage `smoothstep(0, 1, t)`.
@immutable
final class LinearGradientComponent extends MaskComponent {
  @override
  final NodeId id;
  @override
  final MaskOp op;
  @override
  final bool enabled;
  @override
  final double opacity;
  final Vec2 start;
  final Vec2 end;
  @override
  JsonExtras get extras => _extras ?? JsonExtras.empty;
  final JsonExtras? _extras;

  const LinearGradientComponent({
    required this.id,
    this.op = MaskOp.add,
    this.enabled = true,
    this.opacity = 1.0,
    required this.start,
    required this.end,
    JsonExtras? extras,
  }) : _extras = extras;

  LinearGradientComponent copyWith({
    MaskOp? op,
    bool? enabled,
    double? opacity,
    Vec2? start,
    Vec2? end,
  }) => LinearGradientComponent(
    id: id,
    op: op ?? this.op,
    enabled: enabled ?? this.enabled,
    opacity: opacity ?? this.opacity,
    start: start ?? this.start,
    end: end ?? this.end,
    extras: _extras,
  );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is LinearGradientComponent &&
          id == other.id &&
          op == other.op &&
          enabled == other.enabled &&
          opacity == other.opacity &&
          start == other.start &&
          end == other.end &&
          extras == other.extras);

  @override
  int get hashCode =>
      Object.hash(id, op, enabled, opacity, start, end, extras);
}

/// Radial gradient. Center, radii and angle are in canonical space.
///
/// Evaluated in output space with `c' = toOutput(c)`, `(s, Q) = similarityAt(c)`, `rx' = s·rx`, `θ'
/// = angle(Q·u_θ)`. In the local axes of the ellipse `d = (x/rx)² + (y/ry)²` and the coverage is `1
/// − smoothstep(1 − feather, 1, d)`, complemented when [inverted].
@immutable
final class RadialGradientComponent extends MaskComponent {
  @override
  final NodeId id;
  @override
  final MaskOp op;
  @override
  final bool enabled;
  @override
  final double opacity;
  final Vec2 center;

  /// Canonical pixels.
  final double rx;
  final double ry;

  /// Radians in canonical space: positive is clockwise, because y points down.
  final double rotation;
  final double feather;
  final bool inverted;
  @override
  JsonExtras get extras => _extras ?? JsonExtras.empty;
  final JsonExtras? _extras;

  const RadialGradientComponent({
    required this.id,
    this.op = MaskOp.add,
    this.enabled = true,
    this.opacity = 1.0,
    required this.center,
    required this.rx,
    required this.ry,
    this.rotation = 0.0,
    this.feather = 0.5,
    this.inverted = false,
    JsonExtras? extras,
  }) : _extras = extras;

  RadialGradientComponent copyWith({
    MaskOp? op,
    bool? enabled,
    double? opacity,
    Vec2? center,
    double? rx,
    double? ry,
    double? rotation,
    double? feather,
    bool? inverted,
  }) => RadialGradientComponent(
    id: id,
    op: op ?? this.op,
    enabled: enabled ?? this.enabled,
    opacity: opacity ?? this.opacity,
    center: center ?? this.center,
    rx: rx ?? this.rx,
    ry: ry ?? this.ry,
    rotation: rotation ?? this.rotation,
    feather: feather ?? this.feather,
    inverted: inverted ?? this.inverted,
    extras: _extras,
  );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is RadialGradientComponent &&
          id == other.id &&
          op == other.op &&
          enabled == other.enabled &&
          opacity == other.opacity &&
          center == other.center &&
          rx == other.rx &&
          ry == other.ry &&
          rotation == other.rotation &&
          feather == other.feather &&
          inverted == other.inverted &&
          extras == other.extras);

  @override
  int get hashCode => Object.hash(
    id,
    op,
    enabled,
    opacity,
    center,
    rx,
    ry,
    rotation,
    feather,
    inverted,
    extras,
  );
}

/// Reference to a raster asset, an 8-bit single-channel mask addressed by content.
///
/// The id is `a_` + the first 32 digits of its sha256 (`MaskAsset`). The pixels are in memory with
/// the document.
@immutable
final class AssetRef {
  final String id;
  final int width;
  final int height;
  final Uint8List pixels;

  const AssetRef(this.id, this.width, this.height, this.pixels);

  @override
  bool operator ==(Object other) =>
      other is AssetRef &&
      other.id == id &&
      other.width == width &&
      other.height == height;

  @override
  int get hashCode => Object.hash(id, width, height);
}

/// The inputs a raster was made from. The raster itself is what counts.
@immutable
final class RasterProvenance {
  /// `sam`, `smartRegion`, or `v1` for a migrated raster with unknown inputs.
  final String producer;
  final String? model;
  final String? modelVersion;

  /// Seeds in canonical space: (x, y, +1 / −1).
  final List<(double, double, int)> seeds;

  /// Tap of the guide image. `v1:source` or `v1:lensCorrected` for migrated rasters.
  final String? guideTap;
  final int? guideMaxEdge;

  const RasterProvenance({
    required this.producer,
    this.model,
    this.modelVersion,
    this.seeds = const [],
    this.guideTap,
    this.guideMaxEdge,
  });

  @override
  bool operator ==(Object other) =>
      other is RasterProvenance &&
      other.producer == producer &&
      other.model == model &&
      other.modelVersion == modelVersion &&
      listEquals(other.seeds, seeds) &&
      other.guideTap == guideTap &&
      other.guideMaxEdge == guideMaxEdge;

  @override
  int get hashCode => Object.hash(
    producer,
    model,
    modelVersion,
    Object.hashAll(seeds),
    guideTap,
    guideMaxEdge,
  );
}

/// Raster component, the result of SAM or a smart region: a bitmap that covers [frame] in canonical
/// space.
@immutable
final class RasterComponent extends MaskComponent {
  @override
  final NodeId id;
  @override
  final MaskOp op;
  @override
  final bool enabled;
  @override
  final double opacity;
  final AssetRef asset;
  final RasterFrame frame;
  final RasterProvenance? provenance;
  @override
  JsonExtras get extras => _extras ?? JsonExtras.empty;
  final JsonExtras? _extras;

  RasterComponent({
    required this.id,
    this.op = MaskOp.add,
    this.enabled = true,
    this.opacity = 1.0,
    required this.asset,
    required this.frame,
    this.provenance,
    JsonExtras? extras,
  }) : _extras = extras {
    if (frame.width != asset.width || frame.height != asset.height) {
      throw ArgumentError(
        'frame ${frame.width}×${frame.height} does not match asset ${asset.width}×${asset.height}',
      );
    }
  }

  RasterComponent copyWith({MaskOp? op, bool? enabled, double? opacity}) =>
      RasterComponent(
        id: id,
        op: op ?? this.op,
        enabled: enabled ?? this.enabled,
        opacity: opacity ?? this.opacity,
        asset: asset,
        frame: frame,
        provenance: provenance,
        extras: _extras,
      );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is RasterComponent &&
          id == other.id &&
          op == other.op &&
          enabled == other.enabled &&
          opacity == other.opacity &&
          asset == other.asset &&
          frame == other.frame &&
          provenance == other.provenance &&
          extras == other.extras);

  @override
  int get hashCode => Object.hash(
    id,
    op,
    enabled,
    opacity,
    asset,
    frame,
    provenance,
    extras,
  );
}

/// Curve of a luminance range. `lum` is the BT.709 weighted sum of the developed sRGB-encoded
/// values.
///
/// - shadows: `1 − smoothstep(0, 0.75, lum)`
/// - midtones: `smoothstep(0, 0.5, lum) · (1 − smoothstep(0.5, 1, lum))`
/// - highlights: `smoothstep(0.25, 1, lum)`
/// - custom: `smoothstep(lo − feather, lo, lum) · (1 − smoothstep(hi, hi + feather, lum))`. `hi ≥
///   1` means no upper end. With feather 0 both ends are included (`lo ≤ lum ≤ hi`).
///
/// The three presets equal custom curves with their [range].
@immutable
sealed class LumCurve {
  const LumCurve();

  /// Both ends and the feather.
  ({double lo, double hi, double feather}) get range;
}

enum LumPreset { shadows, midtones, highlights }

final class LumPresetCurve extends LumCurve {
  final LumPreset preset;
  const LumPresetCurve(this.preset);

  @override
  ({double lo, double hi, double feather}) get range => switch (preset) {
    LumPreset.shadows => (lo: 0, hi: 0, feather: 0.75),
    LumPreset.midtones => (lo: 0.5, hi: 0.5, feather: 0.5),
    LumPreset.highlights => (lo: 1, hi: 1, feather: 0.75),
  };

  @override
  bool operator ==(Object other) =>
      other is LumPresetCurve && other.preset == preset;

  @override
  int get hashCode => preset.hashCode;
}

final class LumCustomCurve extends LumCurve {
  final double lo;
  final double hi;
  final double feather;
  const LumCustomCurve({required this.lo, required this.hi, this.feather = 0.1});

  @override
  ({double lo, double hi, double feather}) get range => (lo: lo, hi: hi, feather: feather);

  @override
  bool operator ==(Object other) =>
      other is LumCustomCurve &&
      other.lo == lo &&
      other.hi == hi &&
      other.feather == feather;

  @override
  int get hashCode => Object.hash(lo, hi, feather);
}

/// Luminance range component. Reads `Tap.developed`; the dodge, burn and sponge presets intersect
/// it with a brush.
@immutable
final class LuminanceRangeComponent extends MaskComponent {
  @override
  final NodeId id;
  @override
  final MaskOp op;
  @override
  final bool enabled;
  @override
  final double opacity;
  final LumCurve curve;
  @override
  JsonExtras get extras => _extras ?? JsonExtras.empty;
  final JsonExtras? _extras;

  const LuminanceRangeComponent({
    required this.id,
    this.op = MaskOp.intersect,
    this.enabled = true,
    this.opacity = 1.0,
    required this.curve,
    JsonExtras? extras,
  }) : _extras = extras;

  LuminanceRangeComponent copyWith({
    MaskOp? op,
    bool? enabled,
    double? opacity,
    LumCurve? curve,
  }) => LuminanceRangeComponent(
    id: id,
    op: op ?? this.op,
    enabled: enabled ?? this.enabled,
    opacity: opacity ?? this.opacity,
    curve: curve ?? this.curve,
    extras: _extras,
  );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is LuminanceRangeComponent &&
          id == other.id &&
          op == other.op &&
          enabled == other.enabled &&
          opacity == other.opacity &&
          curve == other.curve &&
          extras == other.extras);

  @override
  int get hashCode => Object.hash(id, op, enabled, opacity, curve, extras);
}

/// Color range component. Reads `Tap.developed` and selects pixels close to any of [samples].
///
/// Without samples it acts as if the component were not there.
@immutable
final class ColorRangeComponent extends MaskComponent {
  @override
  final NodeId id;
  @override
  final MaskOp op;
  @override
  final bool enabled;
  @override
  final double opacity;

  /// Picked colors as sRGB-encoded `[r, g, b]`, at most [kColorRangeMaxSamples].
  final List<List<double>> samples;

  /// How far a color may differ, 0–1.
  final double range;
  final ColorMetric metric;
  @override
  JsonExtras get extras => _extras ?? JsonExtras.empty;
  final JsonExtras? _extras;

  const ColorRangeComponent({
    required this.id,
    this.op = MaskOp.intersect,
    this.enabled = true,
    this.opacity = 1.0,
    this.samples = const [],
    this.range = 0.5,
    this.metric = ColorMetric.ycc,
    JsonExtras? extras,
  }) : _extras = extras;

  ColorRangeComponent copyWith({
    MaskOp? op,
    bool? enabled,
    double? opacity,
    List<List<double>>? samples,
    double? range,
  }) => ColorRangeComponent(
    id: id,
    op: op ?? this.op,
    enabled: enabled ?? this.enabled,
    opacity: opacity ?? this.opacity,
    samples: samples ?? this.samples,
    range: range ?? this.range,
    metric: metric,
    extras: _extras,
  );

  static bool _sameSamples(List<List<double>> a, List<List<double>> b) {
    if (identical(a, b)) return true;
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (!listEquals(a[i], b[i])) return false;
    }
    return true;
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is ColorRangeComponent &&
          id == other.id &&
          op == other.op &&
          enabled == other.enabled &&
          opacity == other.opacity &&
          _sameSamples(samples, other.samples) &&
          range == other.range &&
          metric == other.metric &&
          extras == other.extras);

  @override
  int get hashCode =>
      Object.hash(id, op, enabled, opacity, Object.hashAll([for (final s in samples) Object.hashAll(s)]), range, metric, extras);
}

/// Unknown component: unknown type, newer version, missing field, unknown enum value or missing
/// asset.
///
/// Disabled when rendering, shown as unrecognized in the UI, and [raw] is written back verbatim.
@immutable
final class UnknownComponent extends MaskComponent {
  final RawJson raw;

  const UnknownComponent(this.raw);

  /// Placeholder types for v1 data the migration cannot convert. Stored as `type` in [raw], so they
  /// are recognized when read again.
  static const v1RasterNotSaved = 'v1RasterNotSaved';
  static const v1Mask = 'v1Mask';
  static const v1Base = 'v1Base';

  /// The `type` in [raw].
  String? get type => raw['type'] is String ? raw['type'] as String : null;

  /// Whether the referenced asset is missing. The provenance can be used to compute it again.
  bool get missingAsset => raw.reason == missingAssetReason;
  static const missingAssetReason = 'missingAsset';

  String get reason => raw.reason;

  @override
  NodeId get id {
    final v = raw['id'];
    return v is String ? NodeId(v) : const NodeId('');
  }

  @override
  MaskOp get op =>
      MaskOp.values.asNameMap()[raw['op']] ?? MaskOp.add;

  @override
  bool get enabled => false;

  @override
  double get opacity => 0;

  @override
  JsonExtras get extras => JsonExtras.empty;

  @override
  bool operator ==(Object other) =>
      identical(this, other) || (other is UnknownComponent && raw == other.raw);

  @override
  int get hashCode => raw.hashCode;
}
