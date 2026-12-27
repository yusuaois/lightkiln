import 'dart:ui' show Rect;

import 'package:flutter/foundation.dart';

import '../color/color_distance.dart';
import '../geometry/raster_frame.dart';
import '../geometry/vec.dart';
import 'node_id.dart';
import 'raw_json.dart';
import 'stroke.dart';

/// 组件按顺序组合进局部调整的覆盖率 c（从 0 开始）：
/// add：c ← c + (1−c)·x；subtract：c ← c·(1−x)；intersect：c ← c·x
enum MaskOp { add, subtract, intersect }

/// 蒙版组件（§3.1.4）。每种组件的类型 id、版本和编解码登记在 `lib/core/registry/`
sealed class MaskComponent {
  const MaskComponent();

  NodeId get id;
  MaskOp get op;
  bool get enabled;

  /// 0..1，组件自身的强度
  double get opacity;
  JsonExtras get extras;
}

/// 画笔组件：若干笔画（paint = srcOver、erase = dstOut），可选的边缘感知（取代 v1 的 autoMask）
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

  /// 所有笔画的外包（C 像素）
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

  /// 同一个组件，自动蒙版的参数换成 [refine]（null = 关掉）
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

/// 自动蒙版：只画到颜色与笔尖经过处相近的像素（颜色门，`dab_coverage_gated.frag`）。参数沿用 v1 autoMask 的含义
@immutable
final class EdgeRefine {
  /// 颜色容差 0..1，越大吸附范围越宽
  final double tolerance;

  /// 贴边强度 0..1。颜色门不用它，只有导向滤波用（`DocGraphBuilder.debugEdgeRefine`）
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

/// 线性渐变：起点、终点在 C 里（D2：在输出空间求值，锚点经 GeometryChain 前向映射）。
/// `t = dot(p − s', e' − s') / ‖e' − s'‖²`，覆盖率 `smoothstep(0, 1, t)`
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

/// 径向渐变：中心、半径、角度都在 C 里（D2）。求值时 `c' = toOutput(c)`，
/// `(s, Q) = similarityAt(c)`，`rx' = s·rx`，`θ' = angle(Q·u_θ)`；
/// `d = (x/rx)² + (y/ry)²`（椭圆局部坐标），覆盖率 `1 − smoothstep(1 − feather, 1, d)`，
/// [inverted] 取补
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

  /// C 像素
  final double rx;
  final double ry;

  /// 弧度，C 坐标系（y 向下时顺时针为正）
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

/// 栅格资产的引用：内容寻址的单通道 8 位蒙版（`MaskAsset`，id = `a_` + sha256 前 32 位）。
/// 像素随文档一起在内存里（读文件时从资产表解出）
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

/// 「以栅格为准，同时记录输入」（D6）
@immutable
final class RasterProvenance {
  /// `sam` | `smartRegion` | `v1`（从 v1 迁移，不知道当时的输入）
  final String producer;
  final String? model;
  final String? modelVersion;

  /// C 坐标的正负种子点：(x, y, +1 / −1)
  final List<(double, double, int)> seeds;

  /// 生成时用的 guide：截断点 + 最长边。v1 迁移时是 `v1:source` / `v1:lensCorrected`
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

/// 栅格组件（SAM / 智能选区的结果）：位图在 C 里覆盖 [frame]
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
        'frame ${frame.width}×${frame.height} 与资产 ${asset.width}×${asset.height} 不符',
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

/// 明亮度范围曲线。预设曲线与 v1 `dodge_burn.frag` 的范围蒙版逐项相同
/// （lum = 显影后 sRGB 编码值的 BT.709 加权和）：
/// - shadows：`1 − smoothstep(0, 0.75, lum)`
/// - midtones：`smoothstep(0, 0.5, lum) · (1 − smoothstep(0.5, 1, lum))`
/// - highlights：`smoothstep(0.25, 1, lum)`
/// - 自定义：`smoothstep(lo − feather, lo, lum) · (1 − smoothstep(hi, hi + feather, lum))`；
///   `hi ≥ 1` 时没有上限，羽化是 0 时两端都算在内（`lo ≤ lum ≤ hi`）
///
/// 三档就是三条自定义曲线（[range]）：代进自定义的算式，结果和各自的算式相同
@immutable
sealed class LumCurve {
  const LumCurve();

  /// 两端和羽化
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

/// 明亮度范围组件：读取 `Tap.developed`（§3.1.6），减淡 / 加深 / 海绵预设用它与画笔求交（D4）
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

/// 颜色范围组件：读取 `Tap.developed`，选中和 [samples] 里任何一个颜色相近的像素。
/// 一个颜色都没有时当成没有这个组件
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

  /// 取的颜色，每个是 sRGB 编码值 `[r, g, b]`，最多 [kColorRangeMaxSamples] 个
  final List<List<double>> samples;

  /// 0..1：多远的颜色还算相近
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

/// 读不懂的组件（未知类型、更新的版本、缺字段、未知枚举值、资产缺失……）。
/// 渲染时视为禁用，UI 显示「无法识别的项」，写回时原样输出 [raw]
@immutable
final class UnknownComponent extends MaskComponent {
  final RawJson raw;

  const UnknownComponent(this.raw);

  /// 迁移时为 v1 里没法转换的数据生成的占位类型（写在 [raw] 的 `type` 里，重新读取后仍然认得）
  static const v1RasterNotSaved = 'v1RasterNotSaved';
  static const v1Mask = 'v1Mask';
  static const v1Base = 'v1Base';

  /// [raw] 里的 `type`
  String? get type => raw['type'] is String ? raw['type'] as String : null;

  /// 引用的资产不在资产表里（「选区数据缺失」，可以用 provenance 重新计算）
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
