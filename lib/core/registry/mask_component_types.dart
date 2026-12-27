import 'dart:ui' show Rect;

import 'package:flutter/foundation.dart';

import '../color/color_distance.dart';
import '../document/mask_component.dart';
import '../document/node_id.dart';
import '../document/stroke.dart';
import '../geometry/raster_frame.dart';
import 'json_support.dart';

/// Callbacks of the codec for component types, implemented in `lib/persistence/codec_v2/`.
abstract interface class ComponentDecodeContext {
  /// Decodes a stroke, which inside snapshots may be a `{"ref", "fp"}` reference. Throws when it is
  /// unreadable or the reference cannot be resolved.
  Stroke stroke(Object? json, String path);

  /// Mask from the asset table. Null when the file is missing or its hash does not match.
  AssetRef? asset(String id, int width, int height);
}

abstract interface class ComponentEncodeContext {
  /// Encodes a stroke: the full object or, inside snapshots, a reference. For fingerprints, the
  /// fingerprint of the stroke.
  Object? stroke(Stroke s);

  /// Registers a raster to be written to the asset table.
  void asset(AssetRef a);
}

/// Thrown for a missing asset. The codec keeps the component verbatim as
/// `UnknownComponent(missingAsset)`.
final class MissingAssetException implements Exception {
  final String assetId;
  const MissingAssetException(this.assetId);
  @override
  String toString() => 'MissingAssetException($assetId)';
}

/// Space in which a component is evaluated.
enum ComponentSpace {
  /// Rasterized in canonical space, then warped to the output (brush, raster).
  canonicalRaster,

  /// Evaluated analytically in output space; GeometryChain maps the anchors forward (gradients).
  outputAnalytic,

  /// Reads an image in output space (range components read `Tap.developed`).
  outputImageDependent,
}

/// Header fields of every component: `id`, `type`, `v`, `op`, `enabled`, `opacity`.
@immutable
final class ComponentHeader {
  final NodeId id;
  final MaskOp op;
  final bool enabled;
  final double opacity;
  const ComponentHeader(this.id, this.op, this.enabled, this.opacity);
}

/// Data side of a mask component type: type id, version, codec, space and bounds.
abstract class MaskComponentType<C extends MaskComponent> {
  const MaskComponentType();

  String get typeId;

  /// The `v` in files. A component with a higher version becomes `UnknownComponent` and is kept
  /// verbatim.
  int get schemaVersion;
  ComponentSpace get space;

  bool accepts(MaskComponent c) => c is C;

  /// Reads the body of a component.
  ///
  /// The header was already read; [r] is the whole object. Ends with `r.extras()` to collect
  /// unknown keys.
  C decode(ComponentHeader h, JsonReader r, ComponentDecodeContext ctx);

  /// Writes the body of a component. The codec writes the header.
  void encodeBody(C c, Map<String, Object?> out, ComponentEncodeContext ctx);

  /// Bounding box in canonical space. Null means the whole image (gradients, range components).
  Rect? canonicalBounds(C c) => null;

  void encodeBodyOf(
    MaskComponent c,
    Map<String, Object?> out,
    ComponentEncodeContext ctx,
  ) => encodeBody(c as C, out, ctx);
}

final class BrushComponentType extends MaskComponentType<BrushComponent> {
  const BrushComponentType();
  @override
  String get typeId => 'brush';
  @override
  int get schemaVersion => 1;
  @override
  ComponentSpace get space => ComponentSpace.canonicalRaster;

  @override
  BrushComponent decode(ComponentHeader h, JsonReader r, ComponentDecodeContext ctx) {
    final raw = r.list('strokes');
    final strokes = [
      for (var i = 0; i < raw.length; i++) ctx.stroke(raw[i], 'strokes[$i]'),
    ];
    final rf = r.childOrNull('refine');
    return BrushComponent(
      id: h.id,
      op: h.op,
      enabled: h.enabled,
      opacity: h.opacity,
      strokes: strokes,
      refine: rf == null
          ? null
          : EdgeRefine(
              tolerance: rf.dbl('tolerance'),
              edgeStrength: rf.dbl('edgeStrength'),
            ),
      extras: r.extras(),
    );
  }

  @override
  void encodeBody(BrushComponent c, Map<String, Object?> out, ComponentEncodeContext ctx) {
    out['strokes'] = [for (final s in c.strokes) ctx.stroke(s)];
    final rf = c.refine;
    if (rf != null) {
      out['refine'] = withExtras({
        'tolerance': rf.tolerance,
        'edgeStrength': rf.edgeStrength,
      }, c.extras.nestedOf('refine'));
    }
  }

  @override
  Rect? canonicalBounds(BrushComponent c) => c.bounds;
}

final class LinearGradientComponentType
    extends MaskComponentType<LinearGradientComponent> {
  const LinearGradientComponentType();
  @override
  String get typeId => 'linear';
  @override
  int get schemaVersion => 1;
  @override
  ComponentSpace get space => ComponentSpace.outputAnalytic;

  @override
  LinearGradientComponent decode(
    ComponentHeader h,
    JsonReader r,
    ComponentDecodeContext ctx,
  ) => LinearGradientComponent(
    id: h.id,
    op: h.op,
    enabled: h.enabled,
    opacity: h.opacity,
    start: r.vec2('start'),
    end: r.vec2('end'),
    extras: r.extras(),
  );

  @override
  void encodeBody(
    LinearGradientComponent c,
    Map<String, Object?> out,
    ComponentEncodeContext ctx,
  ) {
    out['start'] = vec2Json(c.start);
    out['end'] = vec2Json(c.end);
  }
}

final class RadialGradientComponentType
    extends MaskComponentType<RadialGradientComponent> {
  const RadialGradientComponentType();
  @override
  String get typeId => 'radial';
  @override
  int get schemaVersion => 1;
  @override
  ComponentSpace get space => ComponentSpace.outputAnalytic;

  @override
  RadialGradientComponent decode(
    ComponentHeader h,
    JsonReader r,
    ComponentDecodeContext ctx,
  ) => RadialGradientComponent(
    id: h.id,
    op: h.op,
    enabled: h.enabled,
    opacity: h.opacity,
    center: r.vec2('center'),
    rx: r.dbl('rx'),
    ry: r.dbl('ry'),
    rotation: r.dbl('rotation'),
    feather: r.dbl('feather'),
    inverted: r.boolean('inverted'),
    extras: r.extras(),
  );

  @override
  void encodeBody(
    RadialGradientComponent c,
    Map<String, Object?> out,
    ComponentEncodeContext ctx,
  ) {
    out['center'] = vec2Json(c.center);
    out['rx'] = c.rx;
    out['ry'] = c.ry;
    out['rotation'] = c.rotation;
    out['feather'] = c.feather;
    out['inverted'] = c.inverted;
  }
}

final class RasterComponentType extends MaskComponentType<RasterComponent> {
  const RasterComponentType();
  @override
  String get typeId => 'raster';
  @override
  int get schemaVersion => 1;
  @override
  ComponentSpace get space => ComponentSpace.canonicalRaster;

  @override
  RasterComponent decode(ComponentHeader h, JsonReader r, ComponentDecodeContext ctx) {
    final id = r.str('asset');
    final f = r.child('frame');
    final ext = f.doubles('extent', length: 4);
    final w = f.integer('w'), hh = f.integer('h');
    if (w <= 0 || hh <= 0) throw FormatException('invalid frame size: $w×$hh');
    final extent = Rect.fromLTRB(ext[0], ext[1], ext[2], ext[3]);
    if (!(extent.width > 0 && extent.height > 0)) {
      throw FormatException('invalid frame.extent: $ext');
    }
    final pv = r.childOrNull('provenance');
    final provenance = pv == null ? null : _decodeProvenance(pv);
    final asset = ctx.asset(id, w, hh);
    if (asset == null) throw MissingAssetException(id);
    return RasterComponent(
      id: h.id,
      op: h.op,
      enabled: h.enabled,
      opacity: h.opacity,
      asset: asset,
      frame: RasterFrame(extent, w, hh),
      provenance: provenance,
      extras: r.extras(),
    );
  }

  static RasterProvenance _decodeProvenance(JsonReader r) {
    final seeds = r.has('seeds') ? r.list('seeds') : const [];
    final g = r.childOrNull('guide');
    return RasterProvenance(
      producer: r.str('producer'),
      model: r.strOrNull('model'),
      modelVersion: r.strOrNull('modelVersion'),
      seeds: [
        for (var i = 0; i < seeds.length; i++) _seed(seeds[i], 'seeds[$i]'),
      ],
      guideTap: g?.str('tap'),
      guideMaxEdge: g?.integer('maxEdge'),
    );
  }

  static (double, double, int) _seed(Object? v, String path) {
    if (v is! List || v.length != 3 || v[2] is! int) {
      throw FormatException('$path should be [x, y, ±1]: $v');
    }
    final p = JsonReader.vec2Of([v[0], v[1]], path);
    return (p.x, p.y, v[2] as int);
  }

  @override
  void encodeBody(RasterComponent c, Map<String, Object?> out, ComponentEncodeContext ctx) {
    ctx.asset(c.asset);
    final e = c.frame.extent;
    out['asset'] = c.asset.id;
    out['frame'] = withExtras({
      'extent': [e.left, e.top, e.right, e.bottom],
      'w': c.frame.width,
      'h': c.frame.height,
    }, c.extras.nestedOf('frame'));
    final pv = c.provenance;
    if (pv != null) {
      final px = c.extras.nestedOf('provenance');
      out['provenance'] = withExtras({
        'producer': pv.producer,
        if (pv.model != null) 'model': pv.model,
        if (pv.modelVersion != null) 'modelVersion': pv.modelVersion,
        'seeds': [for (final (x, y, s) in pv.seeds) [x, y, s]],
        if (pv.guideTap != null)
          'guide': withExtras({
            'tap': pv.guideTap,
            'maxEdge': pv.guideMaxEdge,
          }, px.nestedOf('guide')),
      }, px);
    }
  }

  @override
  Rect? canonicalBounds(RasterComponent c) => c.frame.extent;
}

final class LuminanceRangeComponentType
    extends MaskComponentType<LuminanceRangeComponent> {
  const LuminanceRangeComponentType();
  @override
  String get typeId => 'lumRange';
  @override
  int get schemaVersion => 1;
  @override
  ComponentSpace get space => ComponentSpace.outputImageDependent;

  @override
  LuminanceRangeComponent decode(
    ComponentHeader h,
    JsonReader r,
    ComponentDecodeContext ctx,
  ) {
    final LumCurve curve;
    if (r.has('curve') && r.json['curve'] is String) {
      curve = LumPresetCurve(r.enumOf('curve', LumPreset.values));
    } else {
      final c = r.child('curve');
      curve = LumCustomCurve(
        lo: c.dbl('lo'),
        hi: c.dbl('hi'),
        feather: c.dbl('feather'),
      );
    }
    return LuminanceRangeComponent(
      id: h.id,
      op: h.op,
      enabled: h.enabled,
      opacity: h.opacity,
      curve: curve,
      extras: r.extras(),
    );
  }

  @override
  void encodeBody(
    LuminanceRangeComponent c,
    Map<String, Object?> out,
    ComponentEncodeContext ctx,
  ) {
    out['curve'] = switch (c.curve) {
      LumPresetCurve(:final preset) => preset.name,
      LumCustomCurve(:final lo, :final hi, :final feather) => withExtras({
        'lo': lo,
        'hi': hi,
        'feather': feather,
      }, c.extras.nestedOf('curve')),
    };
  }
}

final class ColorRangeComponentType extends MaskComponentType<ColorRangeComponent> {
  const ColorRangeComponentType();
  @override
  String get typeId => 'colorRange';
  @override
  int get schemaVersion => 1;
  @override
  ComponentSpace get space => ComponentSpace.outputImageDependent;

  @override
  ColorRangeComponent decode(ComponentHeader h, JsonReader r, ComponentDecodeContext ctx) {
    final list = r.list('samples');
    if (list.length > kColorRangeMaxSamples) {
      throw FormatException('samples has more than $kColorRangeMaxSamples entries: ${list.length}');
    }
    final name = r.str('metric');
    final metric = ColorMetric.byName(name);
    if (metric == null) throw FormatException('metric has an unknown value: $name');
    return ColorRangeComponent(
      id: h.id,
      op: h.op,
      enabled: h.enabled,
      opacity: h.opacity,
      samples: [for (var i = 0; i < list.length; i++) _sample(list[i], 'samples[$i]')],
      range: r.dbl('range'),
      metric: metric,
      extras: r.extras(),
    );
  }

  static List<double> _sample(Object? v, String path) =>
      List.unmodifiable(JsonReader({'c': v}, path).doubles('c', length: 3));

  @override
  void encodeBody(ColorRangeComponent c, Map<String, Object?> out, ComponentEncodeContext ctx) {
    out['samples'] = [
      for (final s in c.samples) [s[0], s[1], s[2]],
    ];
    out['range'] = c.range;
    out['metric'] = c.metric.name;
  }
}

/// All component types. Encoding finds them by [MaskComponentType.accepts], decoding by `type`.
const maskComponentTypes = <MaskComponentType>[
  BrushComponentType(),
  LinearGradientComponentType(),
  RadialGradientComponentType(),
  RasterComponentType(),
  LuminanceRangeComponentType(),
  ColorRangeComponentType(),
];

MaskComponentType? componentTypeById(String typeId) {
  for (final t in maskComponentTypes) {
    if (t.typeId == typeId) return t;
  }
  return null;
}

MaskComponentType componentTypeOf(MaskComponent c) =>
    maskComponentTypes.firstWhere(
      (t) => t.accepts(c),
      orElse: () => throw ArgumentError('component type is not registered: ${c.runtimeType}'),
    );
