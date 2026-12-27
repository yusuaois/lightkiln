import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';

import '../../../core/constants/math_constants.dart';
import '../../../core/document/document.dart';
import '../../../core/geometry/geometry_chain.dart';
import '../../../core/models/lens_correction_params.dart';
import '../../../core/registry/retouch_tools.dart';
import '../../../persistence/codec_v2/codec_v2.dart';
import '../../../retouch/retouch_runtime.dart';
import '../../raster/stroke_gate.dart';
import '../shader_registry.dart';

/// 新管线（§3.1.6）的节点种类。合成顺序固定：
///
/// 规范空间 C：Source → Denoise? → RetouchSegment… ══ Tap.retouched
/// 输出空间 O：GeometryWarp → Develop ══ Tap.developed →
///   每个局部调整：组件（CoverageRaster → EdgeRefine? → CoverageWarp | AnalyticMask | RangeMask）→ MaskCompose
///   ══ Tap.mask(id) → LocalApply | HistoryApply → … ══ Tap.localsApplied → Sharpen? ══ Tap.full
enum DocNodeKind {
  source,
  denoise,
  retouchSegment,
  geometryWarp,
  develop,
  coverageRaster,
  edgeRefine,
  coverageWarp,
  analyticMask,
  rangeMask,
  maskCompose,
  localApply,
  historyApply,
  sharpen,
}

/// 截断点：一个用途只能截掉渲染图末尾的一段（§3.1.6「用途与截断点」）
@immutable
final class DocTap {
  final DocTapKind kind;

  /// [DocTapKind.mask] 时的局部调整
  final NodeId? local;

  const DocTap._(this.kind, [this.local]);

  static const retouched = DocTap._(DocTapKind.retouched);
  static const developed = DocTap._(DocTapKind.developed);
  static const localsApplied = DocTap._(DocTapKind.localsApplied);
  static const full = DocTap._(DocTapKind.full);
  const DocTap.mask(NodeId local) : this._(DocTapKind.mask, local);

  /// 截断点在规范空间 C（否则在输出空间 O）
  bool get canonical => kind == DocTapKind.retouched;

  @override
  bool operator ==(Object other) =>
      other is DocTap && other.kind == kind && other.local == local;

  @override
  int get hashCode => Object.hash(kind, local);

  @override
  String toString() => local == null ? kind.name : '${kind.name}(${local!.value})';
}

enum DocTapKind { retouched, developed, mask, localsApplied, full }

/// 渲染图里的一个节点：只是描述（参数和指纹），执行在 `doc_executor.dart` 里按种类穷尽地 switch。
/// 是否出现只由文档决定（[DocGraphBuilder]）
sealed class DocNode {
  const DocNode();

  /// 在一份文档里唯一
  String get id;
  DocNodeKind get kind;

  /// 参数指纹：与 LOD、区域无关（同一文档在各用途下清单一致）
  int get fp;

  /// 这个节点需要的 shader；执行前全部检查，缺一个整次渲染就失败
  Set<ShaderId> get shaders;
}

/// 源图：规范空间 C 的金字塔层级（盒式降采样）。源图身份和分辨率属于 LOD，不进 fp
final class DocSourceNode extends DocNode {
  const DocSourceNode();
  @override
  String get id => 'source';
  @override
  DocNodeKind get kind => DocNodeKind.source;
  @override
  int get fp => 0;

  /// 源图的层级逐级 2×2 缩小；规范层不是金字塔的一层时最后再缩放一次
  @override
  Set<ShaderId> get shaders => const {ShaderId.pyramidDown, ShaderId.scaleLevel};
}

/// GPU 降噪（在 C 里，修饰层之前）
final class DocDenoiseNode extends DocNode {
  /// 0..1
  final double luma;
  final double color;
  const DocDenoiseNode({required this.luma, required this.color});
  @override
  String get id => 'denoise';
  @override
  DocNodeKind get kind => DocNodeKind.denoise;
  @override
  int get fp => Object.hash(luma, color);
  @override
  Set<ShaderId> get shaders => const {ShaderId.denoise, ShaderId.denoiseChromaDown, ShaderId.denoiseChroma};
}

/// 修饰层的一段（§3.1.8 依赖分段）：段里的笔画都读「段输入」，读取区域与同段更早笔画的目标
/// 不相交，所以结果与严格逐笔执行相同
final class RetouchSegmentNode extends DocNode {
  final RetouchLayer layer;
  final int index;
  final List<RetouchStroke> strokes;
  final bool firstOfLayer;
  final bool lastOfLayer;

  /// 段里历史画笔引用的快照的指纹（快照内容变了，这一段也要重算）
  final List<int> snapshotFps;

  const RetouchSegmentNode({
    required this.layer,
    required this.index,
    required this.strokes,
    required this.firstOfLayer,
    required this.lastOfLayer,
    this.snapshotFps = const [],
  });

  @override
  String get id => 'retouch:${layer.id.value}:$index';
  @override
  DocNodeKind get kind => DocNodeKind.retouchSegment;
  @override
  int get fp => Object.hash(
    layer.opacity,
    firstOfLayer,
    lastOfLayer,
    Object.hashAll([for (final s in strokes) s.fp]),
    Object.hashAll(snapshotFps),
  );
  @override
  Set<ShaderId> get shaders => {
    for (final s in strokes) ...?retouchRuntimeFor(s.toolId)?.shaders,
  };
}

/// 一次几何 warp：K⁻¹·O⁻¹·H⁻¹·L⁻¹ 一次采样 + TCA + 暗角增益
final class GeometryWarpNode extends DocNode {
  final GeometryChain chain;

  /// 镜头的颜色部分（TCA、暗角）；几何部分在 [chain] 里
  final LensCorrectionParams lens;
  const GeometryWarpNode(this.chain, this.lens);
  @override
  String get id => 'warp';
  @override
  DocNodeKind get kind => DocNodeKind.geometryWarp;
  @override
  int get fp => Object.hash(
    chain.fp,
    lens.isCaActive,
    lens.isCaActive ? Object.hash(lens.caRed, lens.caBlue) : 0,
    lens.vignettingEnabled,
    lens.vignettingEnabled
        ? Object.hash(lens.vignettingK1, lens.vignettingK2, lens.vignettingK3)
        : 0,
  );
  @override
  Set<ShaderId> get shaders => const {ShaderId.geometryWarp};
}

/// 全局调色（在 O 里，几何之后）。颗粒在输出 L0 全局坐标上生成
final class DocDevelopNode extends DocNode {
  final DevelopParams params;

  /// 颗粒尺寸的参考高度（L0 像素，源图高度）
  final int grainRefHeight;
  const DocDevelopNode(this.params, this.grainRefHeight);
  @override
  String get id => 'develop';
  @override
  DocNodeKind get kind => DocNodeKind.develop;

  /// develop pass 用到的字段：编码后去掉降噪、锐化（它们各有节点）求哈希，不手挑字段
  @override
  int get fp => (TreeHasher()
        ..add('develop')
        ..add(_passFp(params))
        ..add(grainRefHeight))
      .value;

  static final _passFpMemo = Expando<int>('developPassFp');

  /// [p] 里 develop pass 用到的字段（编码后去掉降噪、锐化）的指纹
  static int _passFp(DevelopParams p) => _passFpMemo[p] ??= () {
    final tree = DocumentEncoder.write().develop(p)
      ..removeWhere((k, _) => k.startsWith('denoise') || k.startsWith('sharpen'));
    return (TreeHasher()..add(tree)).value;
  }();

  /// develop pass 用到的字段全部是中性的：shader 算出来的就是输入本身（只差浮点误差），执行器不跑这个 pass，
  /// 输入原样往下走。
  ///
  /// 不跳过的话输入要经过 sRGB → 线性 → sRGB 再量化一次：往返的误差平时远小于半级，四舍五入之后看不出来；
  /// 量化带抖动（6i）之后，误差超过抖动留的余量（1/64 级）的像素有机会被推到相邻的一级——flutter_tester 的软件
  /// 光栅化器上 `pow` 是近似的，中性文档里有 0.2% 的值因此差 1 级。没有编辑过的图必须一个像素都不变
  bool get isNeutral => _passFp(params) == _passFp(DevelopParams.neutral);

  @override
  Set<ShaderId> get shaders => const {ShaderId.develop};
}

/// 画笔组件在 C 里的覆盖率
final class CoverageRasterNode extends DocNode {
  final NodeId local;
  final BrushComponent component;

  /// 带颜色门（自动蒙版）时的容差，钳过的；不带门时为 null
  final double? gate;
  const CoverageRasterNode(this.local, this.component, {this.gate});
  @override
  String get id => 'cov:${local.value}:${component.id.value}';
  @override
  DocNodeKind get kind => DocNodeKind.coverageRaster;

  /// 光栅化只看笔画：不含边缘感知的参数（它在 [EdgeRefineNode] 里）。带颜色门时还看容差
  @override
  int get fp {
    final strokes =
        component.refine == null ? component.fp : (_strokesFp[component] ??= component.withRefine(null).fp);
    final g = gate;
    return g == null ? strokes : Object.hash(strokes, g);
  }

  static final _strokesFp = Expando<int>('coverageRasterFp');
  @override
  Set<ShaderId> get shaders =>
      gate == null ? const {ShaderId.dabCoverage} : const {ShaderId.dabCoverage, ShaderId.dabCoverageGated};
}

/// 边缘感知：画笔组件在 C 里的覆盖率按规范层（`Tap.retouched`，同一个 LOD）的亮度做导向滤波
/// （`edge_refine_*.frag`，`edge_refine.dart`）。在它的 `CoverageWarp` 里、覆盖率光栅化之后做
final class EdgeRefineNode extends DocNode {
  final NodeId local;
  final BrushComponent component;
  const EdgeRefineNode(this.local, this.component);

  EdgeRefine get refine => component.refine!;
  @override
  String get id => 'refine:${local.value}:${component.id.value}';
  @override
  DocNodeKind get kind => DocNodeKind.edgeRefine;
  @override
  int get fp => Object.hash(refine.tolerance, refine.edgeStrength);
  @override
  Set<ShaderId> get shaders =>
      const {ShaderId.edgeRefineCoeff, ShaderId.edgeRefineMean, ShaderId.edgeRefineApply};
}

/// C 里的覆盖率（画笔组件的光栅化结果，或栅格组件）经 geometry_warp 的单通道模式到 O
final class CoverageWarpNode extends DocNode {
  final NodeId local;
  final MaskComponent component;
  final GeometryChain chain;
  const CoverageWarpNode(this.local, this.component, this.chain);
  @override
  String get id => 'covWarp:${local.value}:${component.id.value}';
  @override
  DocNodeKind get kind => DocNodeKind.coverageWarp;
  @override
  int get fp => Object.hash(component.fp, chain.fp);
  @override
  Set<ShaderId> get shaders => const {ShaderId.geometryWarp};
}

/// 线性 / 径向渐变：在 O 里解析求值，锚点由 GeometryChain 前向映射（D2）
final class AnalyticMaskNode extends DocNode {
  final NodeId local;
  final MaskComponent component;
  final GeometryChain chain;
  const AnalyticMaskNode(this.local, this.component, this.chain);
  @override
  String get id => 'analytic:${local.value}:${component.id.value}';
  @override
  DocNodeKind get kind => DocNodeKind.analyticMask;
  @override
  int get fp => Object.hash(component.fp, chain.fp);
  @override
  Set<ShaderId> get shaders => const {ShaderId.maskCompose};
}

/// 明亮度范围、颜色范围：读 Tap.developed（折叠时直接读调色之后的图，没有自己的 pass）
final class RangeMaskNode extends DocNode {
  final NodeId local;

  /// [LuminanceRangeComponent] 或 [ColorRangeComponent]
  final MaskComponent component;
  const RangeMaskNode(this.local, this.component);
  @override
  String get id => 'range:${local.value}:${component.id.value}';
  @override
  DocNodeKind get kind => DocNodeKind.rangeMask;
  @override
  int get fp => component.fp;

  /// 没有自己的 pass：在蒙版的折叠里求值（`mask_fold.dart`，6i）
  @override
  Set<ShaderId> get shaders => const {ShaderId.maskCompose};
}

/// 按顺序组合一个局部调整的组件（加 / 减 / 交、opacity），再做反相和数量 ══ Tap.mask(id)。
/// 蒙版显示时它把蒙版画成一张图；出效果时不单独跑 pass，组件留到 `LocalApply` 里折叠（6i）
final class MaskComposeNode extends DocNode {
  final LocalAdjustment local;

  /// 参与组合的组件（已启用、能读懂），按文档顺序
  final List<MaskComponent> components;
  const MaskComposeNode(this.local, this.components);
  @override
  String get id => 'compose:${local.id.value}';
  @override
  DocNodeKind get kind => DocNodeKind.maskCompose;
  @override
  int get fp => Object.hash(
    local.amount,
    local.invert,
    Object.hashAll([for (final c in components) c.fp]),
  );
  @override
  Set<ShaderId> get shaders => const {ShaderId.maskCompose};
}

/// 局部调整的参数效果（`local_apply.frag`）。蒙版的组件在这个 pass 里当场折叠（`mask_fold.dart`，6i）；
/// 组件多到一个 pass 放不下时前面几组先用 `mask_compose.frag` 折叠成中间结果
final class LocalApplyNode extends DocNode {
  final LocalAdjustment local;
  final ParamsEffect effect;
  const LocalApplyNode(this.local, this.effect);
  @override
  String get id => 'apply:${local.id.value}';
  @override
  DocNodeKind get kind => DocNodeKind.localApply;
  @override
  int get fp => Object.hashAll([
    for (final e in effect.params.values.entries) Object.hash(e.key, e.value),
  ]);
  @override
  Set<ShaderId> get shaders => const {ShaderId.localApply, ShaderId.maskCompose};
}

/// 恢复历史画面：out = mix(in, 快照的画面, 蒙版)。快照的画面是它的子文档（`snapshotDocumentWithLocals`）在同一矩形上
/// 截到 [DocTap.localsApplied] 的结果；蒙版的组件与 [LocalApplyNode] 一样在这个 pass 里当场折叠
final class HistoryApplyNode extends DocNode {
  final LocalAdjustment local;
  final HistoryRestoreEffect effect;

  /// 快照和比它早的快照的指纹（子文档带的那些）：快照的内容变了，这个节点的结果也变
  final List<int> snapshotFps;

  const HistoryApplyNode(this.local, this.effect, {this.snapshotFps = const []});

  NodeId get snapshotId => effect.snapshotId;
  @override
  String get id => 'history:${local.id.value}';
  @override
  DocNodeKind get kind => DocNodeKind.historyApply;

  /// 快照 id、快照的内容（[snapshotFps]）和局部调整自己的数量、反相（组件在 [MaskComposeNode] 里）
  @override
  int get fp => Object.hash(effect.snapshotId, local.amount, local.invert, Object.hashAll(snapshotFps));
  @override
  Set<ShaderId> get shaders => const {ShaderId.historyApply, ShaderId.maskCompose};
}

/// 锐化（在 O 里，最后）。半径按 LOD 缩放（§3.5.10）
final class DocSharpenNode extends DocNode {
  /// 0..1
  final double amount;

  /// L0 像素
  final double radius;

  /// 0..1
  final double masking;
  const DocSharpenNode({required this.amount, required this.radius, required this.masking});
  @override
  String get id => 'sharpen';
  @override
  DocNodeKind get kind => DocNodeKind.sharpen;
  @override
  int get fp => Object.hash(amount, radius, masking);
  @override
  Set<ShaderId> get shaders => const {ShaderId.sharpen, ShaderId.sharpenBlur};
}

/// 只从文档构建的渲染图（按执行顺序的节点列表 + 各截断点的位置）
@immutable
final class DocGraph {
  final EditDocument doc;
  final List<DocNode> nodes;

  /// [DocTap.retouched] / [DocTap.developed] 截到第几个节点（不含）
  final int retouchedEnd;
  final int developedEnd;

  /// [DocTap.mask] 截到第几个节点（不含）：这个局部调整的 MaskCompose 之后
  final Map<NodeId, int> maskEnd;

  /// [DocTap.localsApplied] 截到第几个节点（不含）：锐化之前
  final int localsEnd;

  const DocGraph(this.doc, this.nodes, this.retouchedEnd, this.developedEnd, this.maskEnd, this.localsEnd);

  /// 截断点之前（含）要执行的节点：只截掉末尾一段
  List<DocNode> nodesFor(DocTap tap) => switch (tap.kind) {
    DocTapKind.retouched => nodes.sublist(0, retouchedEnd),
    DocTapKind.developed => nodes.sublist(0, developedEnd),
    DocTapKind.mask => nodes.sublist(
      0,
      maskEnd[tap.local] ??
          (throw ArgumentError('文档里没有生效的局部调整 ${tap.local?.value}')),
    ),
    DocTapKind.localsApplied => nodes.sublist(0, localsEnd),
    DocTapKind.full => nodes,
  };

  int get fp => Object.hashAll(nodes.map((n) => Object.hash(n.kind, n.id, n.fp)));

  Set<ShaderId> shadersFor(DocTap tap) => {
    for (final n in nodesFor(tap)) ...n.shaders,
  };
}

/// 构造新管线渲染图的唯一入口：只看文档。调用方不传 program，也不传「要不要某个 pass」的开关
abstract final class DocGraphBuilder {
  /// [maskLocal]：蒙版显示（[DocTapKind.mask]）要看的局部调整。它的蒙版节点总是进图（效果是中性的、
  /// 数量为 0、关着时也一样），否则新建后还没调参数的局部调整画了也看不到红色提示；
  /// 它的 LocalApply 照常只在生效时进图
  /// 这份调色参数会不会让图里有降噪节点
  static bool denoises(DevelopParams d) => d.denoiseLuma > kParamEpsilon || d.denoiseColor > kParamEpsilon;

  static DocGraph build(EditDocument doc, {NodeId? maskLocal}) {
    final nodes = <DocNode>[const DocSourceNode()];
    final d = doc.develop;
    if (denoises(d)) {
      nodes.add(DocDenoiseNode(luma: d.denoiseLuma / 100.0, color: d.denoiseColor / 100.0));
    }
    _placeRetouch(doc, nodes);
    final retouchedEnd = nodes.length;

    final chain = doc.chain;
    nodes.add(GeometryWarpNode(chain, doc.geometry.lens));
    nodes.add(DocDevelopNode(d, doc.source.height));
    final developedEnd = nodes.length;

    final maskEnd = <NodeId, int>{};
    _placeLocals(doc, chain, nodes, maskEnd, maskLocal);
    final localsEnd = nodes.length;

    if (d.sharpenAmount > kParamEpsilon) {
      nodes.add(
        DocSharpenNode(
          amount: d.sharpenAmount / 100.0,
          radius: d.sharpenRadius,
          masking: d.sharpenMasking / 100.0,
        ),
      );
    }
    return DocGraph(doc, List.unmodifiable(nodes), retouchedEnd, developedEnd, maskEnd, localsEnd);
  }

  /// 修饰层：每层按依赖分段（§3.1.8）。读不懂的笔画、未知工具、不能渲染的笔画（快照缺失的历史画笔、
  /// 还没选源点的污点修复）跳过，数据保留
  static void _placeRetouch(EditDocument doc, List<DocNode> nodes) {
    for (final layer in doc.retouch.layers) {
      if (layer.isPlaceholder || !layer.enabled || layer.opacity <= 0) continue;
      final strokes = <RetouchStroke>[
        for (final s in layer.strokes)
          if (s is RetouchStroke && !s.stroke.points.isEmpty && _renderable(s, doc)) s,
      ];
      if (strokes.isEmpty) continue;
      final segments = segmentRetouchStrokes(strokes);
      for (var i = 0; i < segments.length; i++) {
        final seg = segments[i];
        nodes.add(
          RetouchSegmentNode(
            layer: layer,
            index: i,
            strokes: seg,
            firstOfLayer: i == 0,
            lastOfLayer: i == segments.length - 1,
            snapshotFps: [
              for (final s in seg)
                if (s.data case HistoryToolData(:final snapshotId?))
                  doc.snapshots[snapshotId]?.fp ?? 0,
            ],
          ),
        );
      }
    }
  }

  static bool _renderable(RetouchStroke s, EditDocument doc) =>
      retouchRuntimeFor(s.toolId)?.canRender(s, doc) ?? false;

  /// [local] 的效果进不进渲染图：开着、数量大于 0，而且是参数不全是中性的参数效果，或是快照在 [doc] 里能用
  /// （[EditDocument.snapshotRefStatus] 为 ok）的恢复历史画面。不进图的局部调整画上去
  /// 画面逐位不变（它的蒙版只在蒙版显示时渲染）——「这个局部调整现在是不是中性的」只有这一个判断，界面也用它
  /// （效果是中性的时候涂抹中临时显示蒙版提示）
  static bool localApplies(LocalAdjustment local, EditDocument doc) {
    if (!local.enabled || local.amount <= 0) return false;
    return switch (local.effect) {
      ParamsEffect(:final params) => !params.isNeutral,
      HistoryRestoreEffect(:final snapshotId) =>
        doc.snapshotRefStatus(snapshotId) == SnapshotRefStatus.ok,
      UnknownEffect() => false,
    };
  }

  /// [doc] 渲染出来少了一块选区：进渲染图的局部调整（[localApplies]）里，有开着、强度不是 0 的组件选区数据缺失
  /// （[UnknownComponent.missingAsset]，渲染时当它不在）。恢复历史画面用到的快照里的也算
  static bool selectionDataMissing(EditDocument doc) {
    for (final local in doc.locals) {
      if (local.isPlaceholder || !localApplies(local, doc)) continue;
      for (final c in local.components) {
        if (c is UnknownComponent && c.missingAsset && c.raw['enabled'] != false && c.raw['opacity'] != 0) return true;
      }
      if (local.effect case HistoryRestoreEffect(:final snapshotId)) {
        final then = doc.snapshotDocumentWithLocals(snapshotId);
        if (then != null && selectionDataMissing(then)) return true;
      }
    }
    return false;
  }

  /// 快照 [id] 和比它早的、读得懂的快照的指纹（它的子文档带的就是这些）
  static List<int> _snapshotFps(EditDocument doc, NodeId id) {
    final snap = doc.snapshots[id];
    if (snap is! HistorySnapshot) return const [];
    return [
      snap.fp,
      for (final e in doc.snapshots.values)
        if (e is HistorySnapshot && e.at.isBefore(snap.at)) e.fp,
    ];
  }

  /// 局部调整的生效位置只在这里决定（现在：develop 之后、锐化之前，`LocalStage.postDevelop`）
  static void _placeLocals(
    EditDocument doc,
    GeometryChain chain,
    List<DocNode> nodes,
    Map<NodeId, int> maskEnd,
    NodeId? maskLocal,
  ) {
    for (final local in doc.locals) {
      if (local.isPlaceholder) continue;
      final shown = local.id == maskLocal;
      final applies = localApplies(local, doc);
      if (!applies && !shown) continue;
      // 还没有取颜色的颜色范围当成没有这个组件：显示蒙版、反相时也一样
      final enabled = [
        for (final c in local.components)
          if (c.enabled && c is! UnknownComponent && !(c is ColorRangeComponent && c.samples.isEmpty)) c,
      ];
      if (enabled.isEmpty) continue;
      // 不起作用的组件不进图：结果与带着它们组合完全相同（mask_compose.frag 从 0 开始折叠）。
      // 只剩这种组件、又不反相时整个局部调整没有作用（例如新建后还没画的画笔），跳过。
      // 显示蒙版时照原样组合
      final live = shown ? enabled : [for (final c in enabled) if (!_inert(c)) c];
      if (live.isEmpty && !local.invert) continue;
      final comps = live.isEmpty ? enabled : live;
      for (final c in comps) {
        switch (c) {
          case BrushComponent():
            final gate = gateOf(c);
            nodes.add(CoverageRasterNode(local.id, c, gate: gate));
            if (refines(c)) nodes.add(EdgeRefineNode(local.id, c));
            nodes.add(CoverageWarpNode(local.id, c, chain));
          case RasterComponent():
            nodes.add(CoverageWarpNode(local.id, c, chain));
          case LinearGradientComponent() || RadialGradientComponent():
            nodes.add(AnalyticMaskNode(local.id, c, chain));
          case LuminanceRangeComponent() || ColorRangeComponent():
            nodes.add(RangeMaskNode(local.id, c));
          case UnknownComponent():
            break;
        }
      }
      nodes.add(MaskComposeNode(local, comps));
      maskEnd[local.id] = nodes.length;
      if (!applies) continue;
      // 效果按种类放节点；读不懂的效果不生效（localApplies 为 false）
      switch (local.effect) {
        case final ParamsEffect e:
          nodes.add(LocalApplyNode(local, e));
        case final HistoryRestoreEffect e:
          nodes.add(HistoryApplyNode(local, e, snapshotFps: _snapshotFps(doc, e.snapshotId)));
        case UnknownEffect():
          break;
      }
    }
  }

  /// 测试用：打开边缘感知，带 [BrushComponent.refine] 的组件改走导向滤波、不带颜色门。产品里关着：导向滤波只把
  /// 蒙版的边抹软，不是只留颜色相近的像素。不进键：切换之后要用新的执行器和缓存
  @visibleForTesting
  static bool debugEdgeRefine = false;

  /// 文档之外决定图的结构的东西：按文档对象记着图的地方把它放进签名
  static Object get structureSig => debugEdgeRefine;

  /// 画笔组件 [c] 的覆盖率要不要做边缘感知：打开了、有参数而且强度大于 0（强度为 0 时结果逐位等于不做）
  static bool refines(BrushComponent c) => debugEdgeRefine && (c.refine?.edgeStrength ?? 0) > 0;

  /// 画笔组件 [c] 的覆盖率带不带颜色门（自动蒙版）：有参数就带
  static bool gates(BrushComponent c) => !debugEdgeRefine && c.refine != null;

  /// 带颜色门的组件的容差（钳到 [kAutoMaskMinTolerance]..1）；不带门时为 null
  static double? gateOf(BrushComponent c) =>
      gates(c) ? c.refine!.tolerance.clamp(kAutoMaskMinTolerance, 1.0).toDouble() : null;

  /// 组合时不改变结果的组件：不透明度为 0（三种运算都是恒等），或没有笔画的画笔做相加 / 相减
  /// （覆盖率处处为 0；相交则会把结果清零，不算）
  static bool _inert(MaskComponent c) =>
      c.opacity <= 0 ||
      (c is BrushComponent && c.strokes.isEmpty && c.op != MaskOp.intersect);
}

/// 依赖分段（§3.1.8）：第 k 笔的读取区域与当前段里已有笔画的目标相交，就从第 k 笔开新段。
/// 段内的笔画都读段输入；它们读的区域没有被同段更早的笔画写过，所以结果与严格逐笔执行相同。
///
/// 复杂度 O(笔画数 × 段长)；阶段 6 换成规范空间的均匀网格索引
List<List<RetouchStroke>> segmentRetouchStrokes(List<RetouchStroke> strokes) {
  final out = <List<RetouchStroke>>[];
  var current = <RetouchStroke>[];
  final targets = <ui.Rect>[];
  for (final s in strokes) {
    if (retouchStartsNewSegment(targets, s)) {
      out.add(current);
      current = [];
      targets.clear();
    }
    current.add(s);
    targets.add(retouchTargetBounds(s));
  }
  if (current.isNotEmpty) out.add(current);
  return out;
}

/// 依赖分段的那一条判断：当前段里已有笔画的目标是 [currentTargets]（各自的 [retouchTargetBounds]）时，[next] 接在
/// 后面要不要另起一段——它的读取足迹与其中一个相交。[segmentRetouchStrokes] 用它；实时会话也用它定涂抹中的这一笔
/// 这一帧落在哪一段（`LiveSession`：同样的判断，结果才与渲染图里的分段一致）
bool retouchStartsNewSegment(Iterable<ui.Rect> currentTargets, RetouchStroke next) {
  final read = retouchRuntimeFor(next.toolId)?.readFootprint(next);
  return read != null && currentTargets.any((t) => t.overlaps(read));
}
