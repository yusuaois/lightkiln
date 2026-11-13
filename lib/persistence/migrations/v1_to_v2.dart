import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' show Rect;

import '../../core/document/document.dart';
import '../../core/geometry/geometry_chain.dart';
import '../../core/geometry/raster_frame.dart';
import '../../core/geometry/vec.dart';
import '../../core/models/grain_params.dart';
import '../../core/models/hsl_bands.dart';
import '../../core/models/lens_correction_params.dart';
import '../../core/models/perspective_params.dart';
import '../../core/models/rgb_curves.dart';
import '../../core/models/tethered_shot.dart';
import '../../core/registry/registry.dart';
import '../asset_store.dart';
import '../codec_v2/fingerprint.dart';
import '../codec_v2/sidecar_v2.dart';
import '../sidecar_envelope.dart';

/// v1 → v2 迁移（§3.1.12「v1 迁移规则」、§3.5.2、§3.5.4 Q3）。
///
/// 原则：**保留 v1 管线实际渲染出的位置**，而不是保留当时存的数字。v1 的数据经过 v1 管线（按
/// v1 的几何参数构建的 [GeometryChain]，阶段 3 起与真实渲染器的契约测试对齐）渲染到哪里，
/// 迁移后的 C 坐标经新的链渲染就落在哪里。
///
/// v1 格式是冻结的，这里自带 v1 的读取规则（与 v1 的 `SidecarService` 逐项相同的容错：
/// 读不懂的局部调整、蒙版、marks 不丢，变成占位或放进 extras），不依赖 5c 要删除的 v1 画笔
/// 模型。纯函数：需要的栅格像素由调用方预先读好放进 [MigrationContext.assetPixels]。
/// id 由输入内容确定性地派生：同一份 v1 文件每次迁移得到同一份文档
final class V1ToV2 extends SidecarMigration {
  const V1ToV2();

  @override
  int get fromVersion => 1;

  @override
  Map<String, dynamic> migrate(Map<String, dynamic> json, MigrationContext ctx) {
    final source = ctx.source;
    if (source == null) {
      throw StateError('v1 → v2 迁移需要源图尺寸（SourceInfo）');
    }
    final file = toModel(json, source, ctx.assetPixels);
    return SidecarV2Codec.encodeEmbedded(file);
  }

  /// v1 JSON → v2 文件模型（[migrate] 的前半段，测试用来直接检查模型）
  static SidecarV2 toModel(
    Map<String, dynamic> json,
    SourceInfo source,
    Map<String, Uint8List> assetPixels,
  ) => _Migrator(json, source, assetPixels).run();
}

/// v1 sidecar 的顶层键（其余的原样放进 v2 的顶层 extras）
const _v1TopKeys = {'version', 'params', 'rating', 'flag', 'savedAt', 'assets'};

/// v1 `params` 的已知键（其余的放进 `document.extras.v1UnknownParams`）
const _v1ParamKeys = {
  'exposure', 'temperature', 'tint', 'contrast', 'highlights', 'shadows', //
  'whites', 'blacks', 'saturation', 'vibrance', 'sharpenAmount',
  'sharpenRadius', 'sharpenMasking', 'denoiseLuma', 'denoiseColor',
  'lutNameA', 'lutIntensity', 'lutNameB', 'lutIntensityB', 'curves', 'hsl',
  'grain', 'crop', 'locals', 'lensCorrection', 'perspective', 'srEnabled',
  'srScale', 'brushMarks',
};

/// v1 画笔 id（brush_manifest 的注册顺序：多支画笔 createdAt 相同时按这个顺序）
const _v1Brushes = [
  'spot_removal',
  'healing',
  'spot_heal',
  'dodge_burn',
  'sponge',
  'history_brush',
];

/// 缺 createdAt 的 mark：v1 排在所有 mark 之前合成
final _missingCreatedAt = DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);

/// v1 的一个 mark（各画笔的共同部分 + 效果参数）
final class _V1Mark {
  final Vec2 target; // S6 归一化
  final Vec2 source; // S6 归一化（效果类与 target 相同）
  final double radius; // 相对 S6 宽度
  final double hardness;
  final DateTime createdAt;

  /// 效果类画笔落笔时冻结的参数（减淡加深：mode / range / exposure；海绵：mode / flow），
  /// 用来分组成局部调整
  final String effectKey;
  final Map<String, Object?> effect;

  const _V1Mark(
    this.target,
    this.source,
    this.radius,
    this.hardness,
    this.createdAt, [
    this.effectKey = '',
    this.effect = const {},
  ]);
}

/// v1 的一笔：同一支画笔里 createdAt 相同的连续 marks（v1 `PixelBrushNode._buildStrokes`）
final class _V1Stroke {
  final String brush;
  final int order; // 画笔注册顺序 × 1e6 + 在列表里的位置：createdAt 相同时的次序
  final List<_V1Mark> marks;
  final List<Object?> raw; // 原始 JSON（换算失败时放进 extras）
  _V1Stroke(this.brush, this.order, this.marks, this.raw);
  DateTime get createdAt => marks.first.createdAt;
  String get effectKey => marks.first.effectKey;
}

final class _Migrator {
  final Map<String, dynamic> json;
  final SourceInfo source;
  final Map<String, Uint8List> assetPixels;
  late final _Ids _ids;
  late final GeometryChain _chain;

  /// 迁移时没法转换、原样保留的 v1 数据
  final _unknownBrushMarks = <String, List<Object?>>{};
  final _unknownParams = <String, Object?>{};

  _Migrator(this.json, this.source, this.assetPixels);

  SidecarV2 run() {
    _ids = _Ids(jsonEncode(json));
    final pRaw = json['params'];
    if (pRaw != null && pRaw is! Map<String, dynamic>) {
      throw FormatException('params 应为对象：${pRaw.runtimeType}');
    }
    final p = (pRaw as Map<String, dynamic>?) ?? const <String, dynamic>{};
    for (final e in p.entries) {
      if (!_v1ParamKeys.contains(e.key)) _unknownParams[e.key] = e.value;
    }

    final develop = _develop(p);
    final geometry = _geometry(p);
    _chain = GeometryChain.of(source, geometry.params);

    final (retouch, effectLocals) = _brushMarks(p['brushMarks']);
    final locals = [...effectLocals, ..._locals(p['locals'])];

    final docExtras = <String, Object?>{
      if (_unknownBrushMarks.isNotEmpty) 'v1UnknownBrushMarks': _unknownBrushMarks,
      if (_unknownParams.isNotEmpty) 'v1UnknownParams': _unknownParams,
    };
    final doc = EditDocument(
      source: source,
      develop: develop,
      geometry: geometry,
      retouch: retouch,
      locals: locals,
      output: OutputParams(
        srEnabled: p['srEnabled'] as bool? ?? false,
        srScale: (p['srScale'] as num?)?.toInt() ?? 2,
      ),
      extras: JsonExtras(docExtras),
    );

    // 资产表：活着的栅格在编码时重新嵌入；只被占位引用、旧表里有的条目原样带着
    final table = json['assets'];
    final carried = <String, Object?>{};
    if (table is Map) {
      final live = SidecarV2Codec.liveAssetIds(doc);
      final placeholders = [
        for (final l in doc.locals) ...[
          if (l.unparsed != null) l.unparsed!.value,
          for (final c in l.components)
            if (c is UnknownComponent) c.raw.value,
        ],
        doc.extras.keys,
      ];
      for (final id in collectAssetRefs(placeholders)) {
        if (!live.contains(id) && table.containsKey(id)) carried[id] = table[id];
      }
    }

    final savedAt = json['savedAt'];
    return SidecarV2(
      document: doc,
      rating: (json['rating'] as num?)?.toInt() ?? 0,
      flag: switch (json['flag']) {
        'pick' => ShotFlag.pick,
        'reject' => ShotFlag.reject,
        _ => ShotFlag.none,
      },
      writer: RawJson({'migratedFrom': 1, 'savedAt': ?savedAt}),
      extras: JsonExtras({
        for (final e in json.entries)
          if (!_v1TopKeys.contains(e.key)) e.key: e.value,
      }),
      carriedAssets: carried,
    );
  }

  // ── 全局参数：与 v1 `AdjustmentParams.fromJson` 相同的默认值和类型要求 ──

  /// 取反（0 仍写 0，不写成 −0.0）
  static double _negate(double v) => v == 0 ? 0 : -v;

  DevelopParams _develop(Map<String, dynamic> j) {
    double d(String k, double fallback) => (j[k] as num?)?.toDouble() ?? fallback;
    return DevelopParams(
      exposure: d('exposure', 0),
      temperature: (j['temperature'] as num?)?.toInt() ?? 5500,
      tint: d('tint', 0),
      contrast: d('contrast', 0),
      highlights: d('highlights', 0),
      shadows: d('shadows', 0),
      whites: d('whites', 0),
      // v1 的全局黑色是「正 = 压暗」（黑点上移），v2 起与 Lightroom 一致「正 = 提亮」（shader 审计 Q3）：
      // 取反后意图不变。局部调整的黑色在 v1 里本来就是「正 = 提亮」，不取反
      blacks: _negate(d('blacks', 0)),
      saturation: d('saturation', 0),
      vibrance: d('vibrance', 0),
      sharpenAmount: d('sharpenAmount', 0),
      sharpenRadius: d('sharpenRadius', 1),
      sharpenMasking: d('sharpenMasking', 0),
      denoiseLuma: d('denoiseLuma', 0),
      denoiseColor: d('denoiseColor', 0),
      lutNameA: j['lutNameA'] as String? ?? '',
      lutIntensityA: d('lutIntensity', 1),
      lutNameB: j['lutNameB'] as String? ?? '',
      lutIntensityB: d('lutIntensityB', 1),
      curves: j['curves'] != null
          ? RgbCurves.fromJson(j['curves'] as Map<String, dynamic>)
          : RgbCurves.identity,
      hsl: j['hsl'] != null
          ? HslBands.fromJson(j['hsl'] as Map<String, dynamic>)
          : HslBands.neutral,
      grain: j['grain'] != null
          ? GrainParams.fromJson(j['grain'] as Map<String, dynamic>)
          : GrainParams.neutral,
    );
  }

  DocumentGeometry _geometry(Map<String, dynamic> j) {
    final c = (j['crop'] as Map<String, dynamic>?) ?? const <String, dynamic>{};
    return DocumentGeometry(
      lens: j['lensCorrection'] != null
          ? LensCorrectionParams.fromJson(j['lensCorrection'] as Map<String, dynamic>)
          : LensCorrectionParams.neutral,
      perspective: j['perspective'] != null
          ? PerspectiveParams.fromJson(j['perspective'] as Map<String, dynamic>)
          : PerspectiveParams.identity,
      // v1 的 orientation 按 % 4 渲染
      orient: OrientGeometry(
        quarterTurns: ((c['orientation'] as num?)?.toInt() ?? 0) % 4,
        straighten: (c['straighten'] as num?)?.toDouble() ?? 0,
        flipH: c['flipH'] as bool? ?? false,
        flipV: c['flipV'] as bool? ?? false,
      ),
      crop: CropBox(
        x: (c['x'] as num?)?.toDouble() ?? 0,
        y: (c['y'] as num?)?.toDouble() ?? 0,
        width: (c['width'] as num?)?.toDouble() ?? 1,
        height: (c['height'] as num?)?.toDouble() ?? 1,
      ),
    );
  }

  // ── 局部调整 ──

  /// 输出 L0 尺寸（v1 的局部调整坐标相对它归一化）
  double get _outW => _chain.outputSize.width.toDouble();
  double get _outH => _chain.outputSize.height.toDouble();

  Vec2 _outPx(double nx, double ny) => Vec2(nx * _outW, ny * _outH);

  List<LocalAdjustment> _locals(Object? raw) {
    if (raw == null) return const [];
    if (raw is! List) throw FormatException('locals 应为列表：${raw.runtimeType}');
    final out = <LocalAdjustment>[];
    for (var i = 0; i < raw.length; i++) {
      final item = raw[i];
      final id = _ids.next(NodeId.local);
      try {
        out.add(_local(item as Map<String, dynamic>, id));
      } catch (e) {
        // v1 读不懂的整项（v1 里是 LocalAdjustment.unparsedItem）：原样保留
        out.add(
          LocalAdjustment.unparsedItem(
            RawJson({'id': id.value, 'v1Local': item}, reason: '$e'),
            i,
          ),
        );
      }
    }
    return out;
  }

  static const _v1LocalKeys = {'id', 'name', 'mask', 'params', 'enabled'};

  LocalAdjustment _local(Map<String, dynamic> j, NodeId id) {
    // 与 v1 LocalAdjustment.fromJson 相同：这些字段读不懂时整项变成占位
    j['id'] as String;
    final name = j['name'] as String;
    final mask = j['mask'] as Map<String, dynamic>;
    final params = _localParams(j['params'] as Map<String, dynamic>);
    final enabled = j['enabled'] as bool? ?? true;
    final components = _maskComponents(mask);
    final maskExtras = mask['type'] == 'brush'
        ? {
            for (final e in mask.entries)
              if (!const {'type', 'strokes', 'base'}.contains(e.key)) e.key: e.value,
          }
        : const <String, Object?>{};
    return LocalAdjustment(
      id: id,
      name: name,
      enabled: enabled,
      components: components,
      effect: ParamsEffect(params),
      extras: JsonExtras({
        for (final e in j.entries)
          if (!_v1LocalKeys.contains(e.key)) e.key: e.value,
        if (maskExtras.isNotEmpty) 'v1MaskExtras': maskExtras,
      }),
    );
  }

  static const _v1LocalParamKeys = {
    'exposure', 'contrast', 'highlights', 'shadows', 'whites', 'blacks', //
    'temperatureShift', 'temperature', 'tint', 'saturation', 'vibrance',
  };

  /// v1 `LocalParams.fromJson`：`temperatureShift` 缺失时读旧名 `temperature`
  LocalParamValues _localParams(Map<String, dynamic> j) {
    double d(String k) => (j[k] as num?)?.toDouble() ?? 0;
    final temp = ((j['temperatureShift'] ?? j['temperature']) as num?)?.toInt() ?? 0;
    final all = {
      'exposure': d('exposure'),
      'contrast': d('contrast'),
      'highlights': d('highlights'),
      'shadows': d('shadows'),
      'whites': d('whites'),
      'blacks': d('blacks'),
      'temperatureShift': temp.toDouble(),
      'tint': d('tint'),
      'saturation': d('saturation'),
      'vibrance': d('vibrance'),
    };
    return LocalParamValues(
      {
        for (final e in all.entries)
          if (e.value != localParamDefByKey[e.key]!.neutral) e.key: e.value,
      },
      extras: JsonExtras({
        for (final e in j.entries)
          if (!_v1LocalParamKeys.contains(e.key)) e.key: e.value,
      }),
    );
  }

  /// v1 蒙版 → 组件。读不懂、或落在几何定义域外换算不了时，整个 v1 蒙版原样放进
  /// `v1Mask` 占位（渲染时不生效，与 v1 读不懂时一样）
  List<MaskComponent> _maskComponents(Map<String, dynamic> mask) {
    try {
      return switch (mask['type']) {
        'linear' => [_linear(mask)],
        'radial' => [_radial(mask)],
        'brush' => _brush(mask),
        final t => throw FormatException('v1 未知的蒙版类型：$t'),
      };
    } catch (e) {
      return [
        UnknownComponent(
          RawJson({
            'id': _ids.next(NodeId.component).value,
            'type': UnknownComponent.v1Mask,
            'v': 1,
            'op': 'add',
            'mask': mask,
          }, reason: '$e'),
        ),
      ];
    }
  }

  static const _v1LinearKeys = {'type', 'startX', 'startY', 'endX', 'endY'};
  static const _v1RadialKeys = {
    'type', 'centerX', 'centerY', 'radiusX', 'radiusY', 'rotation', //
    'feather', 'inverted',
  };

  Vec2 _toC(Vec2 outPx) =>
      _chain.toCanonical(outPx) ??
      (throw FormatException('输出点 $outPx 落在几何定义域外'));

  /// v1 线性渐变：在输出 uv 空间里 `t = dot(uv − s, d) / ‖d‖²`，等值线是 uv 空间的直线。
  /// 换到像素空间梯度是 `G = S⁻¹·g`（S = diag(outW, outH)，g = d / ‖d‖²），取
  /// `e_px = s_px + G / ‖G‖²`，两个锚点再经 toCanonical
  MaskComponent _linear(Map<String, dynamic> m) {
    final sx = (m['startX'] as num?)?.toDouble() ?? 0.5;
    final sy = (m['startY'] as num?)?.toDouble() ?? 0.0;
    final ex = (m['endX'] as num?)?.toDouble() ?? 0.5;
    final ey = (m['endY'] as num?)?.toDouble() ?? 0.5;
    final dx = ex - sx, dy = ey - sy;
    final lenSq = dx * dx + dy * dy;
    final sPx = _outPx(sx, sy);
    final Vec2 ePx;
    if (lenSq < 1e-6) {
      // v1 在这里整幅蒙版为 0；锚点照原样换算（5b 的求值同样把退化的渐变当 0）
      ePx = _outPx(ex, ey);
    } else {
      final g = Vec2(dx / lenSq / _outW, dy / lenSq / _outH);
      final gg = g.dot(g);
      ePx = sPx + g * (1 / gg);
    }
    return LinearGradientComponent(
      id: _ids.next(NodeId.component),
      start: _toC(sPx),
      end: _toC(ePx),
      extras: JsonExtras({
        for (final e in m.entries)
          if (!_v1LinearKeys.contains(e.key)) e.key: e.value,
      }),
    );
  }

  /// v1 径向渐变：uv 空间的二次型 `d = uᵀ·R(θ)·D·R(θ)ᵀ·u`（D = diag(1/rx², 1/ry²)）→
  /// 像素空间 `Q = S⁻¹·M·S⁻¹`，特征分解得到输出像素里的 rx'、ry'、θ'；中心经 toCanonical，
  /// 半径和角度经 similarityAt(c) 的逆换到 C。羽化、反选的语义不变
  MaskComponent _radial(Map<String, dynamic> m) {
    final cx = (m['centerX'] as num).toDouble();
    final cy = (m['centerY'] as num).toDouble();
    final rx = math.max((m['radiusX'] as num).toDouble(), 1e-4);
    final ry = math.max((m['radiusY'] as num).toDouble(), 1e-4);
    final th = (m['rotation'] as num?)?.toDouble() ?? 0;
    final feather = (m['feather'] as num?)?.toDouble() ?? 0.5;
    final inverted = m['inverted'] as bool? ?? false;

    // M = R(θ)·D·R(θ)ᵀ
    final c = math.cos(th), s = math.sin(th);
    final ia = 1 / (rx * rx), ib = 1 / (ry * ry);
    final m00 = c * c * ia + s * s * ib;
    final m01 = c * s * (ia - ib);
    final m11 = s * s * ia + c * c * ib;
    // Q = S⁻¹·M·S⁻¹
    final q00 = m00 / (_outW * _outW);
    final q01 = m01 / (_outW * _outH);
    final q11 = m11 / (_outH * _outH);
    // 特征分解：θ' 方向的特征值 λ1 → rx' = 1/√λ1
    final tp = 0.5 * math.atan2(2 * q01, q00 - q11);
    final cp = math.cos(tp), sp = math.sin(tp);
    final l1 = q00 * cp * cp + 2 * q01 * sp * cp + q11 * sp * sp;
    final l2 = q00 * sp * sp - 2 * q01 * sp * cp + q11 * cp * cp;
    final rxOut = 1 / math.sqrt(l1), ryOut = 1 / math.sqrt(l2);

    final center = _toC(_outPx(cx, cy));
    final sim = _chain.similarityAt(center) ??
        (throw FormatException('径向渐变中心 $center 处没有雅可比'));
    // C 里的方向：Qᵀ·u_θ'（Q 正交，Qᵀ = Q⁻¹；含镜像时同样成立）
    final qt = Mat2(sim.q.a, sim.q.c, sim.q.b, sim.q.d);
    final dirC = qt.transform(Vec2(cp, sp));
    return RadialGradientComponent(
      id: _ids.next(NodeId.component),
      center: center,
      rx: rxOut / sim.scale,
      ry: ryOut / sim.scale,
      rotation: math.atan2(dirC.y, dirC.x),
      feather: feather,
      inverted: inverted,
      extras: JsonExtras({
        for (final e in m.entries)
          if (!_v1RadialKeys.contains(e.key)) e.key: e.value,
      }),
    );
  }

  /// v1 画笔蒙版（v1 先铺 baseRaster，再按顺序在同一张覆盖率上 paint / erase 每一笔）→ 组件：
  /// - 栅格基底是第一个组件；
  /// - 连续的、边缘感知参数相同的 paint 笔画合成一个 Brush(add)；
  /// - erase 只能擦它之前的全部覆盖率：只有第一个组件里可以直接放 erase 笔画，
  ///   其余情况放进 Brush(subtract)（笔画按 paint 存，c·(1−x) 与逐笔 dstOut 相同）；
  /// - v1 的 flow 是每笔的不透明度上限（saveLayer(alpha: flow)），迁移成 opacity，flow = 1；
  /// - 没有笔画也没有栅格：阶段 2 之前的 SAM 局部调整，栅格从未保存，占位 `v1RasterNotSaved`
  List<MaskComponent> _brush(Map<String, dynamic> m) {
    final strokes = [
      for (final s in (m['strokes'] as List?) ?? const [])
        _V1BrushStroke.parse(Map<String, dynamic>.from(s as Map)),
    ];
    final hasBase = m.containsKey('base');
    final out = <Object>[]; // MaskComponent | _BrushDraft
    final base = hasBase ? _base(m['base']) : null;
    if (base != null) out.add(base);
    // v1 有 autoMask 笔画或解出了栅格基底时走 CPU 路径（笔尖衰减与 v2 相同），否则走 GPU 路径
    // （高斯模糊的圆，见 [_blurredTip]）
    final blurred = !strokes.any((s) => s.autoMask) && base is! RasterComponent;
    if (strokes.isEmpty && !hasBase) {
      return [
        UnknownComponent(
          RawJson({
            'id': _ids.next(NodeId.component).value,
            'type': UnknownComponent.v1RasterNotSaved,
            'v': 1,
            'op': 'add',
          }, reason: UnknownComponent.v1RasterNotSaved),
        ),
      ];
    }
    for (final s in strokes) {
      final last = out.isEmpty ? null : out.last;
      final key = s.autoMask ? (s.tolerance, s.edgeStrength) : null;
      if (last is _BrushDraft && last.key == key) {
        if (!s.erase && last.op == MaskOp.add) {
          last.strokes.add(_stroke(s, StrokeMode.paint, blurred));
          continue;
        }
        if (s.erase && last.op == MaskOp.add && out.length == 1) {
          last.strokes.add(_stroke(s, StrokeMode.erase, blurred));
          continue;
        }
        if (s.erase && last.op == MaskOp.subtract) {
          last.strokes.add(_stroke(s, StrokeMode.paint, blurred));
          continue;
        }
      }
      if (!s.erase) {
        out.add(_BrushDraft(MaskOp.add, key, [_stroke(s, StrokeMode.paint, blurred)]));
      } else if (out.isEmpty) {
        out.add(_BrushDraft(MaskOp.add, key, [_stroke(s, StrokeMode.erase, blurred)]));
      } else {
        out.add(_BrushDraft(MaskOp.subtract, key, [_stroke(s, StrokeMode.paint, blurred)]));
      }
    }
    return [
      for (final c in out)
        if (c is _BrushDraft)
          BrushComponent(
            id: _ids.next(NodeId.component),
            op: c.op,
            strokes: c.strokes,
            refine: c.key == null
                ? null
                : EdgeRefine(tolerance: c.key!.$1, edgeStrength: c.key!.$2),
          )
        else
          c as MaskComponent,
    ];
  }

  /// v1 局部画笔的一笔：点是输出归一化坐标，半径相对输出宽度。
  /// 点 `(nx·outW, ny·outH)` → toCanonical；半径 `r·outW / s`，s 取笔画中点的 similarityAt。
  /// [blurred]：v1 走 GPU 路径，笔尖按 [_blurredTip] 换算
  Stroke _stroke(_V1BrushStroke s, StrokeMode mode, bool blurred) {
    final pts = [for (final p in s.points) _toC(_outPx(p.x, p.y))];
    final mid = pts[pts.length ~/ 2];
    final sim = _chain.similarityAt(mid) ??
        (throw FormatException('笔画中点 $mid 处没有雅可比'));
    final (rOut, hardness) = blurred
        ? _blurredTip(s.radius * _outW, s.hardness)
        : (s.radius * _outW, s.hardness);
    return Stroke(
      id: _ids.next(NodeId.stroke),
      mode: mode,
      radius: rOut / sim.scale,
      hardness: hardness,
      flow: 1,
      opacity: s.flow.clamp(0.0, 1.0),
      points: StrokePoints.fromVecs(pts),
    );
  }

  /// v1 的 baseRaster（阶段 2 起写入的栅格资产）→ 栅格组件
  MaskComponent _base(Object? b) {
    UnknownComponent v1Base(String reason) => UnknownComponent(
      RawJson({
        'id': _ids.next(NodeId.component).value,
        'type': UnknownComponent.v1Base,
        'v': 1,
        'op': 'add',
        'base': b,
      }, reason: reason),
    );
    // v1 BrushMask.resolveBase 的规则：这些字段读不懂时引用原样保留、不生效
    if (b is! Map) return v1Base('base 不是对象');
    final id = b['asset'], w = b['w'], h = b['h'];
    if (id is! String || w is! int || h is! int || w <= 0 || h <= 0) {
      return v1Base('base 字段不对');
    }
    final rawSpace = b['guideSpace'];
    if (rawSpace != null && rawSpace != 'source' && rawSpace != 'lensCorrected') {
      return v1Base('未知的 guideSpace：$rawSpace');
    }
    final ext = b['extent'];
    if (ext != null && (ext is! List || ext.length != 4 || ext.any((v) => v is! int))) {
      return v1Base('extent 不对');
    }
    // extent 是 guide 参考图（全尺寸解码的源图，或镜头校正后的源图）的像素矩形，与 C 同单位
    final extent = ext == null
        ? Rect.fromLTWH(0, 0, source.width.toDouble(), source.height.toDouble())
        : Rect.fromLTRB(
            (ext[0] as int).toDouble(),
            (ext[1] as int).toDouble(),
            (ext[2] as int).toDouble(),
            (ext[3] as int).toDouble(),
          );
    if (!(extent.width > 0 && extent.height > 0)) return v1Base('extent 为空');
    final lensSpace = rawSpace == 'lensCorrected' && !_chain.lens.isIdentity;
    final pixels = assetPixels[id];
    final cid = _ids.next(NodeId.component);
    final provenance = RasterProvenance(
      producer: 'v1',
      guideTap: 'v1:${rawSpace ?? 'source'}',
      guideMaxEdge: math.max(w, h),
    );
    if (pixels == null || pixels.length != w * h) {
      if (lensSpace) return v1Base(UnknownComponent.missingAssetReason);
      // 资产缺失：写成 v2 的栅格组件占位，资产文件找回来后重新读取就能解出
      return UnknownComponent(
        RawJson({
          'id': cid.value,
          'type': 'raster',
          'v': 1,
          'op': 'add',
          'enabled': true,
          'opacity': 1.0,
          'asset': id,
          'frame': {
            'extent': [extent.left, extent.top, extent.right, extent.bottom],
            'w': w,
            'h': h,
          },
          'provenance': {
            'producer': provenance.producer,
            'seeds': const [],
            'guide': {'tap': provenance.guideTap, 'maxEdge': provenance.guideMaxEdge},
          },
        }, reason: UnknownComponent.missingAssetReason),
      );
    }
    final frame = RasterFrame(extent, w, h);
    final out = lensSpace ? _resampleLensCorrected(pixels, frame) : pixels;
    final asset = MaskAsset(out, w, h);
    return RasterComponent(
      id: cid,
      asset: AssetRef(asset.id, w, h, out),
      frame: frame,
      provenance: provenance,
    );
  }

  /// `guideSpace = lensCorrected` 的栅格在镜头校正后的空间（S6）：对 C 里同一个 frame 的每个像素
  /// 中心经 L 前向映射到 S6，在旧栅格上双线性采样（插值误差 ≤ 0.5 栅格像素）。落在旧栅格外为 0
  Uint8List _resampleLensCorrected(Uint8List src, RasterFrame frame) {
    final w = frame.width, h = frame.height;
    final out = Uint8List(w * h);
    final lens = _chain.lens;
    for (var j = 0; j < h; j++) {
      for (var i = 0; i < w; i++) {
        final s6 = lens.fwd(Vec2(frame.centerX(i), frame.centerY(j)));
        if (s6 == null || !s6.isFinite) continue;
        // 连续像素坐标（像素 i 覆盖 [i, i+1)）：落在旧栅格外为 0
        final u = frame.toPixel(s6);
        if (u.x < 0 || u.y < 0 || u.x > w || u.y > h) continue;
        final idx = frame.toSampleIndex(s6);
        out[j * w + i] = _bilinear(src, w, h, idx.x, idx.y);
      }
    }
    return out;
  }

  /// 双线性采样，(x, y) 以「像素中心 = 整数索引」为坐标，边缘钳到最近的像素
  static int _bilinear(Uint8List src, int w, int h, double x, double y) {
    final x0 = x.floor(), y0 = y.floor();
    final fx = x - x0, fy = y - y0;
    int at(int i, int j) => src[j.clamp(0, h - 1) * w + i.clamp(0, w - 1)];
    final top = at(x0, y0) * (1 - fx) + at(x0 + 1, y0) * fx;
    final bot = at(x0, y0 + 1) * (1 - fx) + at(x0 + 1, y0 + 1) * fx;
    return (top * (1 - fy) + bot * fy).round().clamp(0, 255);
  }

  // ── 像素画笔 marks ──

  /// v1 的 brushMarks → (修饰层, 减淡加深 / 海绵生成的局部调整)
  (RetouchStack, List<LocalAdjustment>) _brushMarks(Object? raw) {
    if (raw == null) return (RetouchStack.empty, const []);
    if (raw is! Map) throw FormatException('brushMarks 应为对象：$raw');
    final strokes = <_V1Stroke>[];
    for (final entry in raw.entries) {
      final id = entry.key as String;
      final list = entry.value;
      if (list is! List) throw FormatException('brushMarks.$id 应为列表');
      if (list.isEmpty) continue;
      final rank = _v1Brushes.indexOf(id);
      if (rank < 0) {
        // 未知画笔 id（较新版本加的画笔）：整个列表原样保留
        _unknownBrushMarks[id] = [...list];
        continue;
      }
      // 逐个 mark 容错：读不懂的 mark 原样保留（与 v1 的 unknownBrushMarks 相同）
      final marks = <(_V1Mark, Object?)>[];
      for (final item in list) {
        try {
          marks.add((_parseMark(id, item as Map<String, dynamic>), item));
        } catch (_) {
          (_unknownBrushMarks[id] ??= []).add(item);
        }
      }
      // v1 PixelBrushNode._buildStrokes：createdAt 相同的连续 marks 是一笔
      var start = 0;
      for (var i = 1; i <= marks.length; i++) {
        if (i == marks.length || marks[i].$1.createdAt != marks[start].$1.createdAt) {
          strokes.add(
            _V1Stroke(id, rank * 1000000 + start, [
              for (final m in marks.sublist(start, i)) m.$1,
            ], [
              for (final m in marks.sublist(start, i)) m.$2,
            ]),
          );
          start = i;
        }
      }
    }
    // 多支画笔按 createdAt 排序合成（v1 的排序不稳定，这里同时刻按画笔注册顺序、列表位置）
    strokes.sort((a, b) {
      final t = a.createdAt.compareTo(b.createdAt);
      return t != 0 ? t : a.order.compareTo(b.order);
    });

    final retouch = <RetouchItem>[];
    final effectGroups = <String, List<(_V1Stroke, Stroke)>>{};
    for (final s in strokes) {
      final converted = _pixelStroke(s);
      if (converted == null) {
        (_unknownBrushMarks[s.brush] ??= []).addAll(s.raw);
        continue;
      }
      switch (s.brush) {
        case 'spot_removal' || 'healing':
          retouch.add(
            RetouchStroke(
              stroke: converted,
              toolId: s.brush == 'healing' ? 'heal' : 'clone',
              toolVersion: 1,
              data: OffsetToolData(_offset(s.marks.first)),
            ),
          );
        case 'spot_heal':
          retouch.add(
            RetouchStroke(
              stroke: converted,
              toolId: 'spotHeal',
              toolVersion: 1,
              data: SpotHealData.pending,
            ),
          );
        case 'history_brush':
          // v1 不保存快照：重开后 marks 不生效；迁移后同样不生效，UI 提示「快照缺失」
          retouch.add(
            RetouchStroke(
              stroke: converted,
              toolId: 'history',
              toolVersion: 1,
              data: const HistoryToolData(),
            ),
          );
        default:
          (effectGroups['${s.brush}|${s.effectKey}'] ??= []).add((s, converted));
      }
    }

    final layers = retouch.isEmpty
        ? const <RetouchLayer>[]
        : [RetouchLayer(id: _ids.next(NodeId.retouchLayer), strokes: retouch)];
    final locals = [
      for (final g in effectGroups.values) _effectLocal(g),
    ];
    return (RetouchStack(layers: layers), locals);
  }

  _V1Mark _parseMark(String brush, Map<String, dynamic> j) {
    final createdAt = _createdAt(j);
    final radius = (j['radius'] as num?)?.toDouble() ?? 0.02;
    final hardness = (j['hardness'] as num?)?.toDouble() ?? 1.0;
    Vec2 listPt(String k) {
      final l = j[k] as List?;
      return l != null && l.length >= 2
          ? Vec2((l[0] as num).toDouble(), (l[1] as num).toDouble())
          : Vec2.zero;
    }

    Vec2 xyPt() => Vec2(
      (j['targetX'] as num?)?.toDouble() ?? 0,
      (j['targetY'] as num?)?.toDouble() ?? 0,
    );
    String enumOf(String k, List<String> values, String fallback) {
      final v = j[k];
      if (v == null) return fallback;
      if (v is String && values.contains(v)) return v;
      throw FormatException('未知的 $k：$v');
    }

    switch (brush) {
      case 'spot_removal' || 'healing':
        return _V1Mark(listPt('target'), listPt('source'), radius, hardness, createdAt);
      case 'history_brush':
        final t = listPt('target');
        return _V1Mark(t, t, radius, hardness, createdAt);
      case 'spot_heal':
        final t = xyPt();
        return _V1Mark(t, t, radius, hardness, createdAt);
      case 'dodge_burn':
        final t = xyPt();
        final mode = enumOf('mode', const ['dodge', 'burn'], 'dodge');
        final range = enumOf('range', const ['shadows', 'midtones', 'highlights'], 'midtones');
        final exposure = (j['exposure'] as num?)?.toDouble() ?? 0.5;
        return _V1Mark(t, t, radius, hardness, createdAt, '$mode|$range|$exposure', {
          'mode': mode,
          'range': range,
          'exposure': exposure,
        });
      case 'sponge':
        final t = xyPt();
        final mode = enumOf('mode', const ['saturate', 'desaturate'], 'saturate');
        final flow = (j['flow'] as num?)?.toDouble() ?? 0.5;
        return _V1Mark(t, t, radius, hardness, createdAt, '$mode|$flow', {
          'mode': mode,
          'flow': flow,
        });
    }
    throw StateError('不是 v1 画笔：$brush');
  }

  /// v1 `StampMark.parseCreatedAt`：缺失时排在最前；有值但读不懂时这个 mark 读不懂
  static DateTime _createdAt(Map<String, dynamic> j) {
    final raw = j['createdAt'];
    if (raw == null) return _missingCreatedAt;
    if (raw is! String) throw FormatException('createdAt 不是字符串：$raw');
    return DateTime.parse(raw).toUtc();
  }

  /// S6（镜头校正后）的归一化坐标 → C：`(x·W, y·H)` → L⁻¹
  Vec2? _s6ToC(Vec2 n) => _chain.map(
    Vec2(n.x * source.width, n.y * source.height),
    from: GeoSpace.lensCorrected,
    to: GeoSpace.canonical,
  );

  /// v1 像素画笔的一笔 → [Stroke]。点：S6 → L⁻¹ → C；半径 `r·W / s_L`（s_L 取笔画中点处镜头段的
  /// similarityAt，没有镜头时为 1）；flow = 1、opacity = 1（v1 每个 dab 都是 α = 1）。
  /// 笔尖都按 v1 一笔里逐 mark 累积后的横截面换算：仿制 / 修复 / 历史画笔的 mark 是
  /// `1 − smoothstep(h·r, r, d)`（[v1StampStrokeTip]），减淡加深、海绵的是 GPU 路径的模糊圆
  /// （[v1EffectStrokeTip]）。污点修复的 v1 蒙版是另一种画法（单点笔画的并集再取阈值），笔尖原样迁移。
  /// 有点落在镜头折叠区外、没有原像时返回 null（整笔原样放进 extras）
  Stroke? _pixelStroke(_V1Stroke s) {
    final pts = <Vec2>[];
    for (final m in s.marks) {
      final c = _s6ToC(m.target);
      if (c == null || !c.isFinite) return null;
      pts.add(c);
    }
    final mid = pts[pts.length ~/ 2];
    final sim = _chain.similarityAt(
      mid,
      from: GeoSpace.canonical,
      to: GeoSpace.lensCorrected,
    );
    if (sim == null) return null;
    final m0 = s.marks.first;
    final rPx = m0.radius * source.width;
    final (rS6, hardness, trimS6) = switch (s.brush) {
      'dodge_burn' || 'sponge' => v1EffectStrokeTip(rPx, m0.hardness, _medianSpacing(s.marks)),
      'spot_removal' || 'healing' || 'history_brush' => v1StampStrokeTip(
        rPx,
        m0.hardness,
        _medianSpacing(s.marks),
      ),
      _ => (rPx, m0.hardness, 0.0),
    };
    return Stroke(
      id: _ids.next(NodeId.stroke),
      radius: rS6 / sim.scale,
      hardness: hardness,
      flow: 1,
      opacity: 1,
      points: StrokePoints.fromVecs(trimS6 > 0 ? _trimEnds(pts, trimS6 / sim.scale) : pts),
    );
  }

  /// 折线两端各缩进 [d]（沿折线量）；总长不到 2d 时缩成中点（按弧长）
  static List<Vec2> _trimEnds(List<Vec2> pts, double d) {
    if (pts.length < 2) return pts;
    final cum = [0.0];
    for (var i = 1; i < pts.length; i++) {
      cum.add(cum.last + (pts[i] - pts[i - 1]).length);
    }
    final total = cum.last;
    Vec2 at(double t) {
      for (var i = 1; i < pts.length; i++) {
        if (cum[i] >= t) {
          final seg = cum[i] - cum[i - 1];
          return seg == 0 ? pts[i] : pts[i - 1] + (pts[i] - pts[i - 1]) * ((t - cum[i - 1]) / seg);
        }
      }
      return pts.last;
    }

    if (total <= 2 * d) return [at(total / 2)];
    return [
      at(d),
      for (var i = 1; i < pts.length - 1; i++)
        if (cum[i] > d && cum[i] < total - d) pts[i],
      at(total - d),
    ];
  }

  /// 一笔里相邻 mark 的间距（S6 像素）的中位数；只有一个 mark 时为 null
  double? _medianSpacing(List<_V1Mark> marks) {
    if (marks.length < 2) return null;
    final d = [
      for (var i = 1; i < marks.length; i++)
        Vec2(
          (marks[i].target.x - marks[i - 1].target.x) * source.width,
          (marks[i].target.y - marks[i - 1].target.y) * source.height,
        ).length,
    ]..sort();
    return d[d.length ~/ 2];
  }

  /// 仿制 / 修复的取样偏移：`L⁻¹(source) − L⁻¹(target)`，取这一笔的第一个 mark
  Vec2 _offset(_V1Mark m) {
    final t = _s6ToC(m.target), s = _s6ToC(m.source);
    if (t == null || s == null) {
      // 取样源落在镜头折叠区外：按 S6 的偏移保留（只在极端畸变下出现）
      return Vec2(
        (m.source.x - m.target.x) * source.width,
        (m.source.y - m.target.y) * source.height,
      );
    }
    return s - t;
  }

  /// 减淡 / 加深 / 海绵：同一组 (模式, 范围, 强度) 的笔画合成一个局部调整（D4、Q3 (a)）。
  /// 减淡 / 加深：`[Brush(add), LuminanceRange(intersect, 原范围曲线)]`，强度按「中灰等效」
  /// 换成局部曝光 EV：v1 在 sRGB 0.5 上的结果 `(1 + s) / 2`（减淡）/ `(1 − s) / 2`（加深），
  /// `s = min(exposure·0.7, 0.95)`，EV = log₂(lin(结果) / lin(0.5))。
  /// 海绵：`[Brush(add)]`，HSL 饱和度 ±flow 按中等饱和度（0.5）等效成局部饱和度 ±200·flow
  /// （封顶 ±100）。多笔叠加从逐笔累积变成封顶，视觉会变（迁移后不提示，Q3）
  LocalAdjustment _effectLocal(List<(_V1Stroke, Stroke)> group) {
    final first = group.first.$1;
    final e = first.marks.first.effect;
    final strokes = [for (final g in group) g.$2];
    final brush = BrushComponent(id: _ids.next(NodeId.component), strokes: strokes);
    if (first.brush == 'dodge_burn') {
      final dodge = e['mode'] == 'dodge';
      final s = math.min((e['exposure'] as double) * 0.7, 0.95).clamp(0.0, 0.95);
      final out = dodge ? (1 + s) / 2 : (1 - s) / 2;
      final ev = localParamDefByKey['exposure']!.clamp(
        math.log(_srgbToLinear(out) / _srgbToLinear(0.5)) / math.ln2,
      );
      return LocalAdjustment(
        id: _ids.next(NodeId.local),
        components: [
          brush,
          LuminanceRangeComponent(
            id: _ids.next(NodeId.component),
            curve: LumPresetCurve(
              LumPreset.values.byName(e['range'] as String),
            ),
          ),
        ],
        effect: ParamsEffect(LocalParamValues({if (ev != 0) 'exposure': ev})),
        presetId: dodge ? BrushToolPreset.dodgeId : BrushToolPreset.burnId,
      );
    }
    final flow = e['flow'] as double;
    final sat = localParamDefByKey['saturation']!.clamp(
      (e['mode'] == 'saturate' ? 1 : -1) * 200 * flow,
    );
    return LocalAdjustment(
      id: _ids.next(NodeId.local),
      components: [brush],
      effect: ParamsEffect(LocalParamValues({if (sat != 0) 'saturation': sat})),
      presetId: BrushToolPreset.spongeId,
    );
  }

  /// v1 GPU 路径的笔尖（`brush_rasterizer.dart` 的 `_rasterizeGeometric`）：半径 r 的圆经高斯模糊，
  /// σ = 0.5·r·(1 − h)（σ ≤ 0.5 px 时不模糊，是抗锯齿的硬边圆）。v2 只有一条衰减曲线
  /// `1 − smoothstep(h'·R', R', d)`：取 0.5 等值线仍在 r、中点斜率与高斯边缘相同
  /// （smoothstep 中点斜率 1.5 / 宽度 = φ(0) / σ），得 R' = r + 1.88σ，h' = (r − 1.88σ) / R'。
  /// [rPx] 是 v1 渲染时的像素半径（局部画笔：r·outW；减淡加深 / 海绵：r·W）
  static (double, double) _blurredTip(double rPx, double h) {
    final sigma = 0.5 * rPx * (1 - h.clamp(0.0, 1.0));
    if (sigma <= 0.5) return (rPx, 1.0);
    const k = 1.5 / 0.3989422804014327 / 2; // 半宽 / σ ≈ 1.88
    final big = rPx + k * sigma;
    return (big, ((rPx - k * sigma) / big).clamp(0.0, 1.0));
  }

  static double _srgbToLinear(double c) => c <= 0.04045
      ? c / 12.92
      : math.pow((c + 0.055) / 1.055, 2.4).toDouble();
}

/// v1 局部画笔的一笔（与 v1 `BrushStroke.fromJson` 相同的必需字段和默认值）
final class _V1BrushStroke {
  final List<Vec2> points;
  final double radius;
  final double hardness;
  final double flow;
  final bool erase;
  final bool autoMask;
  final double tolerance;
  final double edgeStrength;

  _V1BrushStroke(
    this.points,
    this.radius,
    this.hardness,
    this.flow,
    this.erase,
    this.autoMask,
    this.tolerance,
    this.edgeStrength,
  );

  factory _V1BrushStroke.parse(Map<String, dynamic> j) {
    final pts = [
      for (final e in j['points'] as List)
        Vec2(((e as List)[0] as num).toDouble(), (e[1] as num).toDouble()),
    ];
    if (pts.isEmpty) throw const FormatException('v1 笔画没有点');
    return _V1BrushStroke(
      pts,
      (j['radius'] as num).toDouble(),
      (j['hardness'] as num?)?.toDouble() ?? 0.8,
      (j['flow'] as num?)?.toDouble() ?? 1.0,
      j['erase'] as bool? ?? false,
      j['autoMask'] as bool? ?? false,
      (j['tolerance'] as num?)?.toDouble() ?? 0.15,
      (j['edgeStrength'] as num?)?.toDouble() ?? 0.6,
    );
  }
}

final class _BrushDraft {
  final MaskOp op;
  final (double, double)? key;
  final List<Stroke> strokes;
  _BrushDraft(this.op, this.key, this.strokes);
}

/// 迁移时的确定性 id：由输入内容的哈希和序号派生，同一份 v1 文件每次得到同样的 id
final class _Ids {
  final int _seed;
  var _n = 0;
  final _used = <String>{};

  _Ids(String content) : _seed = (TreeHasher()..add(content)).value;

  NodeId next(String prefix) {
    while (true) {
      final h = (TreeHasher()
            ..add(_seed)
            ..add(_n++))
          .value;
      final hex = fpHex(h);
      final v = '${prefix}_${int.parse(hex.substring(0, 8), radix: 16).toRadixString(36)}'
          '${int.parse(hex.substring(8), radix: 16).toRadixString(36)}';
      if (_used.add(v)) return NodeId(v);
    }
  }
}

// ── v1 减淡加深 / 海绵一笔的笔尖（§3.5.11 决定 1 之后的校准）──

/// v1 GPU 路径单个 mark 的覆盖率：半径 [r] 的圆经 [sigma] 的高斯模糊（`MaskFilter.blur`），在离圆心
/// [rho] 处的值。径向积分 ∫₀ʳ x/σ² · exp(−(x − ρ)²/2σ²) · I0e(xρ/σ²) dx（I0e(z) = e⁻ᶻ·I₀(z)，
/// 数值稳定），Simpson 64 段，只积 ρ ± 7σ 的范围
double v1BlurredDisc(double rho, double r, double sigma) {
  final a = math.max(0.0, rho - 7 * sigma), b = math.min(r, rho + 7 * sigma);
  if (b <= a) return 0;
  final s2 = sigma * sigma;
  double f(double x) =>
      x / s2 * math.exp(-(x - rho) * (x - rho) / (2 * s2)) * _i0e(x * rho / s2);
  const n = 64;
  final step = (b - a) / n;
  var sum = f(a) + f(b);
  for (var i = 1; i < n; i++) {
    sum += (i.isOdd ? 4 : 2) * f(a + i * step);
  }
  return (sum * step / 3).clamp(0.0, 1.0);
}

/// e⁻ᶻ·I₀(z)，z ≥ 0（Abramowitz–Stegun 9.8.1 / 9.8.2，相对误差 < 2e-7）
double _i0e(double z) {
  double poly(double t, List<double> c) => c.reversed.fold(0.0, (acc, k) => acc * t + k);
  if (z <= 3.75) {
    final t = (z / 3.75) * (z / 3.75);
    const c = [1.0, 3.5156229, 3.0899424, 1.2067492, 0.2659732, 0.0360768, 0.0045813];
    return poly(t, c) * math.exp(-z);
  }
  const c = [
    0.39894228, 0.01328592, 0.00225319, -0.00157565, 0.00916281, //
    -0.02057706, 0.02635537, -0.01647633, 0.00392377,
  ];
  return poly(3.75 / z, c) / math.sqrt(z);
}

/// 硬边圆（σ ≤ 0.5 px）的抗锯齿斜坡半宽：覆盖率 = clamp(r − ρ + 半宽, 0, 1)
const double _kAaHalfWidth = 0.5;

/// v1 减淡加深 / 海绵的一笔 → v2 笔尖 (R', h') 和两端的缩进量 trim（都是像素）。
///
/// v1 把一笔存成很密的单点 mark，每个 mark 是一个模糊圆（σ = 0.5·r·(1 − h)，σ ≤ 0.5 px 时是抗锯齿
/// 的硬边圆），各自一个 layer 用 srcOver 合成：同一笔的覆盖率是 1 − ∏(1 − gᵢ)，间距越密 0.5 等值线
/// 越往外。v2 在 flow = 1 时一笔的横截面就是笔尖曲线（与间距无关，§3.5.11 决定 1），所以按「间距
/// [spacingPx] 的一串 mark 排成直线、累积后的横截面 A(d)」拟合：0.5 等值线 d₅₀ 与那里的斜率都与 A
/// 相同（`1 − smoothstep(h'R', R', d)` 的中点在 R'(1 + h')/2、斜率 1.5 / (R'(1 − h'))）。
/// 端点处只有一侧有 mark，v1 的 0.5 等值线在最后一个 mark 外 e₅₀ < d₅₀ 处；v2 的圆头半径是 d₅₀，
/// 所以折线两端各缩进 trim = d₅₀ − e₅₀。
/// 只有一个 mark（[spacingPx] 为 null）或 mark 之间不重叠时就是单个模糊圆（`_blurredTip`），不缩进
(double, double, double) v1EffectStrokeTip(double rPx, double h, double? spacingPx) {
  final sigma = 0.5 * rPx * (1 - h.clamp(0.0, 1.0));
  final hard = sigma <= 0.5;
  final fit = _fitLineOfMarks(
    hard
        ? (rho) => (rPx - rho + _kAaHalfWidth).clamp(0.0, 1.0)
        : (rho) => v1BlurredDisc(rho, rPx, sigma),
    reach: rPx + (hard ? 1.0 : 7 * sigma),
    spacingPx: spacingPx,
    hard: hard,
    slopeStep: math.max(0.05 * sigma, 0.05),
  );
  if (fit != null) return fit;
  final (r, hh) = _Migrator._blurredTip(rPx, h);
  return (r, hh, 0.0);
}

/// v1 仿制 / 修复 / 历史画笔的一笔 → v2 笔尖 (R', h') 和两端的缩进量 trim（都是像素）。
///
/// 这三支画笔的 shader（`spot_remove.frag`、`healing.frag`、`history_brush.frag`）逐个 mark 做
/// `mix(color, 源, gᵢ)`，gᵢ = `1 − smoothstep(h·r, r, d)`（h ≥ 0.999 时是不抗锯齿的 `step`）。同一笔的
/// 偏移相同，所以原图的权重是 ∏(1 − gᵢ)，覆盖率 1 − ∏(1 − gᵢ)：与减淡 / 海绵一样是逐 mark 累积，
/// 间距越密 0.5 等值线越往外（v1 按 0.15·r 的间距取 mark）。拟合方法同 [v1EffectStrokeTip]。
/// 只有一个 mark 或 mark 之间不重叠时，单个 mark 的笔尖就是 v2 的笔尖，原样保留、不缩进
(double, double, double) v1StampStrokeTip(double rPx, double h, double? spacingPx) {
  final hh = h.clamp(0.0, 1.0);
  final hard = hh >= 0.999;
  final inner = hh * rPx;
  double g(double rho) {
    if (hard) return rho < rPx ? 1.0 : 0.0;
    if (rho <= inner) return 1.0;
    if (rho >= rPx) return 0.0;
    final t = (rho - inner) / (rPx - inner);
    return 1 - t * t * (3 - 2 * t);
  }

  return _fitLineOfMarks(
        g,
        reach: rPx,
        spacingPx: spacingPx,
        hard: hard,
        slopeStep: math.max(0.05 * (rPx - inner), 0.05),
      ) ??
      (rPx, h, 0.0);
}

/// 一串 mark 排成直线、逐个 srcOver 累积（覆盖率 1 − ∏(1 − gᵢ)）后的横截面 → v2 笔尖 (R', h', trim)。
/// [g] 是单个 mark 在离中心 ρ 处的覆盖率，[reach] 之外为 0。0.5 等值线 d₅₀ 与那里的斜率都与累积后的
/// 横截面相同（`1 − smoothstep(h'R', R', d)` 的中点在 R'(1 + h')/2、斜率 1.5 / (R'(1 − h'))）；
/// [hard] 时 h' = 1。端点只有一侧有 mark，0.5 等值线在最后一个 mark 外 e₅₀ 处，折线两端各缩进
/// d₅₀ − e₅₀。没有 mark 间距、mark 之间不重叠或拟合不出时返回 null（由调用方按单个 mark 换算）
(double, double, double)? _fitLineOfMarks(
  double Function(double rho) g, {
  required double reach,
  required double? spacingPx,
  required bool hard,
  required double slopeStep,
}) {
  if (spacingPx == null || spacingPx >= 2 * reach) return null;
  final s = math.max(spacingPx, 0.25);
  final n = (reach / s).ceil() + 1;
  // 直线上间距 s 的一串 mark 在离线 d 处的累积覆盖率（对 mark 的相位取 8 个点平均）
  double acc(double d) {
    const phases = 8;
    var sum = 0.0;
    for (var k = 0; k < phases; k++) {
      final phi = (2 * k + 1) / (2 * phases) * s; // 每段的中点
      var keep = 1.0;
      for (var i = -n; i <= n; i++) {
        final t = phi + i * s;
        if (t.abs() <= reach) keep *= 1 - g(math.sqrt(d * d + t * t));
      }
      sum += 1 - keep;
    }
    return sum / phases;
  }

  // 端点：最后一个 mark 在 0，其余在 −s, −2s…；沿笔画方向在端点外 x 处的覆盖率
  double end(double x) {
    var keep = 1.0;
    for (var i = 0; i <= n; i++) {
      keep *= 1 - g(x + i * s);
    }
    return 1 - keep;
  }

  double solve(double Function(double) f) {
    var lo = 0.0, hi = reach;
    for (var i = 0; i < 48; i++) {
      final mid = (lo + hi) / 2;
      if (f(mid) > 0.5) {
        lo = mid;
      } else {
        hi = mid;
      }
    }
    return (lo + hi) / 2;
  }

  if (acc(reach) >= 0.5 || acc(0) <= 0.5) return null;
  final d50 = solve(acc);
  final trim = end(0) > 0.5 ? math.max(0.0, d50 - solve(end)) : 0.0;
  if (hard) return (d50, 1.0, trim);
  final dd = slopeStep;
  final slope = (acc(d50 - dd) - acc(d50 + dd)) / (2 * dd);
  final width = slope > 0 ? 1.5 / slope : 0.0;
  if (d50 <= width / 2) return (2 * d50, 0.0, trim);
  final big = d50 + width / 2;
  return (big, ((d50 - width / 2) / big).clamp(0.0, 1.0), trim);
}
