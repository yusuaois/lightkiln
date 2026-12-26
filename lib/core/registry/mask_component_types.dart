import 'dart:ui' show Rect;

import 'package:flutter/foundation.dart';

import '../color/color_distance.dart';
import '../document/mask_component.dart';
import '../document/node_id.dart';
import '../document/stroke.dart';
import '../geometry/raster_frame.dart';
import 'json_support.dart';

/// 编解码器给组件类型的回调（实现在 `lib/persistence/codec_v2/`）
abstract interface class ComponentDecodeContext {
  /// 解出一笔。快照里可以是 `{"ref", "fp"}` 引用（§3.5.2）；读不懂或引用解析不了时抛异常
  Stroke stroke(Object? json, String path);

  /// 资产表里能读出的蒙版；缺失（文件丢了、哈希不符）时为 null
  AssetRef? asset(String id, int width, int height);
}

abstract interface class ComponentEncodeContext {
  /// 一笔的编码：写文件时是完整对象（快照里可能是引用），算指纹时是这一笔的指纹
  Object? stroke(Stroke s);

  /// 登记要写进资产表的栅格
  void asset(AssetRef a);
}

/// 资产缺失：编解码器把这个组件变成 `UnknownComponent(missingAsset)`，原样保留
final class MissingAssetException implements Exception {
  final String assetId;
  const MissingAssetException(this.assetId);
  @override
  String toString() => 'MissingAssetException($assetId)';
}

/// 组件在哪个空间求值（§3.1.5 ②）
enum ComponentSpace {
  /// 在 C 里光栅化，再经 warp 到输出（画笔、栅格）
  canonicalRaster,

  /// 在输出空间解析求值，锚点由 GeometryChain 前向映射（线性、径向渐变）
  outputAnalytic,

  /// 在输出空间读图（范围组件读 `Tap.developed`）
  outputImageDependent,
}

/// 所有组件共有的头部字段（编解码器读写：`id`、`type`、`v`、`op`、`enabled`、`opacity`）
@immutable
final class ComponentHeader {
  final NodeId id;
  final MaskOp op;
  final bool enabled;
  final double opacity;
  const ComponentHeader(this.id, this.op, this.enabled, this.opacity);
}

/// 扩展点 ②（§3.1.5）：一种蒙版组件。阶段 5a 只有数据侧（类型 id、版本、编解码、空间、外包）；
/// 求值节点、依赖的图像截断点和编辑手柄在 5b 加
abstract class MaskComponentType<C extends MaskComponent> {
  const MaskComponentType();

  String get typeId;

  /// 文件里的 `v`。读到比它大的版本时这一项变成 `UnknownComponent`，原样保留
  int get schemaVersion;
  ComponentSpace get space;

  bool accepts(MaskComponent c) => c is C;

  /// 读组件体（头部已经读过，[r] 是整个组件对象）。最后用 `r.extras()` 收集读不懂的键
  C decode(ComponentHeader h, JsonReader r, ComponentDecodeContext ctx);

  /// 写组件体（头部由编解码器写）
  void encodeBody(C c, Map<String, Object?> out, ComponentEncodeContext ctx);

  /// C 中的外包；null = 全图（渐变、范围组件）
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
    if (w <= 0 || hh <= 0) throw FormatException('frame 尺寸无效：$w×$hh');
    final extent = Rect.fromLTRB(ext[0], ext[1], ext[2], ext[3]);
    if (!(extent.width > 0 && extent.height > 0)) {
      throw FormatException('frame.extent 无效：$ext');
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
      throw FormatException('$path 应为 [x, y, ±1]：$v');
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
      throw FormatException('samples 最多 $kColorRangeMaxSamples 个：${list.length}');
    }
    final name = r.str('metric');
    final metric = ColorMetric.byName(name);
    if (metric == null) throw FormatException('metric 是未知的值：$name');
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

/// 组件类型注册表（编码时按 [MaskComponentType.accepts] 找，解码时按 `type` 找）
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
      orElse: () => throw ArgumentError('没有登记的组件类型：${c.runtimeType}'),
    );
