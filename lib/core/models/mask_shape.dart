import 'dart:ui';

import 'package:flutter/foundation.dart';

import '../../persistence/tolerant_json.dart';

sealed class MaskShape {
  const MaskShape();

  Map<String, dynamic> toJson();

  /// 严格解析：未知类型或字段不对时抛异常（AI 建议等调用方据此报错）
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

  /// sidecar 用的容错解析：读不懂（未知类型、缺字段、类型不对）时返回
  /// [UnknownMask]，不抛异常。[j] 不是对象时也抛，由上层把整个局部调整变成占位项
  static MaskShape fromJsonTolerant(Map<String, dynamic> j) {
    try {
      return fromJson(j);
    } catch (e) {
      return UnknownMask(UnknownJson(j, reason: '$e'));
    }
  }
}

/// 读不懂的蒙版（较新版本的蒙版类型、字段损坏）。
///
/// 渲染时不生效：渲染器对非线性 / 径向 / 画笔的蒙版绑定全黑的 dummy 蒙版纹理
/// （`full_pipeline_renderer.dart` 的 `_getDummyMask`），覆盖率为 0。
/// 写回时原样输出 [raw]。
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
  /// 起点 归一化 [0..1]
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
  final double radiusX; // 在 x 轴方向的半径 [0..1]
  final double radiusY;
  final double rotation; // 弧度
  final double feather; // [0..1]，软化程度，0=硬边，1=最软
  final bool inverted; // true: mask 是椭圆外部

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
  final List<Offset> points; // 归一化 [0..1]，相对裁剪后输出
  final double radius; // 归一化（相对宽度）
  final double hardness; // 0..1，1=硬边
  final double flow; // 流量 0..1，每笔沉积量
  final bool erase; // true=擦除
  final bool autoMask; // 自动蒙版（边缘吸附）
  final double tolerance; // 颜色容差 0..1，越大吸附范围越宽
  final double edgeStrength; // 边缘强度 0..1（导向滤波贴边强度）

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

/// baseRaster 生成时用的 guide 在哪个空间（01-audit S13），供阶段 5a 迁移
enum RasterGuideSpace {
  /// 未做镜头校正的源图（只跑 develop 的 guide）
  source,

  /// 做过镜头校正的源图（有像素画笔 marks 时用的 compose guide）
  lensCorrected,
}

@immutable
class BrushMask extends MaskShape {
  final List<BrushStroke> strokes;
  final Uint8List? baseRaster;
  final int baseW;
  final int baseH;

  /// baseRaster 覆盖的区域：guide 参考图（全尺寸解码的源图，或镜头校正后的源图）
  /// 上的像素矩形 `[left, top, right, bottom]`
  final List<int>? baseExtent;

  /// 生成 baseRaster 时用的 guide 所在的空间
  final RasterGuideSpace? baseGuideSpace;

  /// sidecar 里有 base 引用、但资产读不出来（文件缺失、哈希不符）或引用本身
  /// 读不懂：保留原始 JSON，写回时原样输出。此时 [baseRaster] 为 null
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

  /// `base` 只写元数据；像素作为资产存，资产 id（`asset`）由 sidecar 编码时填入
  /// （`SidecarService`，见 `lib/persistence/asset_store.dart`）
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

  /// `base` 先原样存进 [unresolvedBase]，由 [resolveBase] 换成像素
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

  /// 用资产表解出 base 引用。资产缺失、尺寸不符、字段读不懂（包括较新版本的
  /// guideSpace）时原样返回：引用保留在 [unresolvedBase]，写回时原样输出。
  /// extent / guideSpace 缺失时照常解出，对应字段为 null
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
