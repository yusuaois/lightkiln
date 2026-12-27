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

/// Node kinds of the render graph, in their fixed order:
///
///   Canonical space C: Source → Denoise? → RetouchSegment… ══ Tap.retouched
///   Output space O: GeometryWarp → Develop ══ Tap.developed →
///     per local adjustment: components
///       (CoverageRaster → EdgeRefine? → CoverageWarp | AnalyticMask | RangeMask)
///       → MaskCompose ══ Tap.mask(id) → LocalApply | HistoryApply → …
///     ══ Tap.localsApplied → Sharpen? ══ Tap.full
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

/// A tap: the point up to which a render runs the graph. A purpose can only cut off the end of the
/// graph.
@immutable
final class DocTap {
  final DocTapKind kind;

  /// The local adjustment for [DocTapKind.mask].
  final NodeId? local;

  const DocTap._(this.kind, [this.local]);

  static const retouched = DocTap._(DocTapKind.retouched);
  static const developed = DocTap._(DocTapKind.developed);
  static const localsApplied = DocTap._(DocTapKind.localsApplied);
  static const full = DocTap._(DocTapKind.full);
  const DocTap.mask(NodeId local) : this._(DocTapKind.mask, local);

  /// Whether the tap is in canonical space C, otherwise in output space O.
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

/// A node of the render graph: only a description with parameters and a fingerprint.
/// `doc_executor.dart` executes it with an exhaustive switch. Whether a node exists depends only on
/// the document ([DocGraphBuilder]).
sealed class DocNode {
  const DocNode();

  /// Unique within a document.
  String get id;
  DocNodeKind get kind;

  /// Fingerprint of the parameters. Independent of LOD and region, so a document has the same graph
  /// for every purpose.
  int get fp;

  /// Shaders this node needs. All are checked before execution, and the render fails if one is
  /// missing.
  Set<ShaderId> get shaders;
}

/// The source: a pyramid level of canonical space C, reduced by box filtering. Its identity and
/// resolution belong to the LOD, not to [fp].
final class DocSourceNode extends DocNode {
  const DocSourceNode();
  @override
  String get id => 'source';
  @override
  DocNodeKind get kind => DocNodeKind.source;
  @override
  int get fp => 0;

  /// Levels are halved 2×2 one by one, with a last scaling step when the canonical layer is not a
  /// pyramid level.
  @override
  Set<ShaderId> get shaders => const {ShaderId.pyramidDown, ShaderId.scaleLevel};
}

/// Denoise on the GPU, in C before the retouch layers.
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

/// A segment of a retouch layer. All its strokes read the segment input. What they read does not
/// touch what earlier strokes of the segment write, so the result equals running the strokes one by
/// one.
final class RetouchSegmentNode extends DocNode {
  final RetouchLayer layer;
  final int index;
  final List<RetouchStroke> strokes;
  final bool firstOfLayer;
  final bool lastOfLayer;

  /// Fingerprints of the snapshots that history brushes in this segment refer to. The segment is
  /// recomputed when a snapshot changes.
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

/// The single geometry warp: K⁻¹·O⁻¹·H⁻¹·L⁻¹ in one sampling step, with lateral chromatic
/// aberration and vignetting gain.
final class GeometryWarpNode extends DocNode {
  final GeometryChain chain;

  /// Color part of the lens correction (lateral chromatic aberration, vignetting). The geometric
  /// part is in [chain].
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

/// Global develop, in O after the geometry. Grain is generated in global output L0 coordinates.
final class DocDevelopNode extends DocNode {
  final DevelopParams params;

  /// Reference height for the grain size: the source height in L0 pixels.
  final int grainRefHeight;
  const DocDevelopNode(this.params, this.grainRefHeight);
  @override
  String get id => 'develop';
  @override
  DocNodeKind get kind => DocNodeKind.develop;

  /// Hash of the encoded parameters without denoise and sharpen, which have their own nodes. No
  /// field is picked by hand.
  @override
  int get fp => (TreeHasher()
        ..add('develop')
        ..add(_passFp(params))
        ..add(grainRefHeight))
      .value;

  static final _passFpMemo = Expando<int>('developPassFp');

  /// Returns the fingerprint of the fields of [p] that the develop pass uses (encoded, without
  /// denoise and sharpen).
  static int _passFp(DevelopParams p) => _passFpMemo[p] ??= () {
    final tree = DocumentEncoder.write().develop(p)
      ..removeWhere((k, _) => k.startsWith('denoise') || k.startsWith('sharpen'));
    return (TreeHasher()..add(tree)).value;
  }();

  /// Whether all fields that the develop pass uses are neutral. The executor then skips the pass
  /// and hands the input on.
  ///
  /// Running it would quantize again after a round trip between sRGB and linear light. With dither,
  /// a value whose rounding error exceeds the margin of 1/64 level can move to the next level, and
  /// an unedited photo must not change in a single pixel.
  bool get isNeutral => _passFp(params) == _passFp(DevelopParams.neutral);

  @override
  Set<ShaderId> get shaders => const {ShaderId.develop};
}

/// Coverage of a brush component in C.
final class CoverageRasterNode extends DocNode {
  final NodeId local;
  final BrushComponent component;

  /// Clamped tolerance of the color gate (Auto Mask), or null without a gate.
  final double? gate;
  const CoverageRasterNode(this.local, this.component, {this.gate});
  @override
  String get id => 'cov:${local.value}:${component.id.value}';
  @override
  DocNodeKind get kind => DocNodeKind.coverageRaster;

  /// Rasterization depends only on the strokes and, with a color gate, on the tolerance. Edge
  /// refinement parameters belong to [EdgeRefineNode].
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

/// Edge refinement: a guided filter on the coverage of a brush component in C, guided by the
/// luminance of the canonical layer at the same LOD (`edge_refine_*.frag`, `edge_refine.dart`).
/// Runs within its `CoverageWarp`, after the coverage is rasterized.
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

/// Warps coverage from C, either rasterized brush strokes or a raster component, to O with the
/// single-channel mode of geometry_warp.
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

/// Linear or radial gradient, evaluated analytically in O. GeometryChain maps its anchors forward.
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

/// Luminance or color range. Reads Tap.developed directly in the fold and has no pass of its own.
final class RangeMaskNode extends DocNode {
  final NodeId local;

  /// A [LuminanceRangeComponent] or [ColorRangeComponent].
  final MaskComponent component;
  const RangeMaskNode(this.local, this.component);
  @override
  String get id => 'range:${local.value}:${component.id.value}';
  @override
  DocNodeKind get kind => DocNodeKind.rangeMask;
  @override
  int get fp => component.fp;

  /// No pass of its own: evaluated in the mask fold (`mask_fold.dart`).
  @override
  Set<ShaderId> get shaders => const {ShaderId.maskCompose};
}

/// Combines the components of a local adjustment in order (add, subtract, intersect, with opacity),
/// then applies inversion and amount ══ Tap.mask(id).
///
/// For a mask view it draws the mask as an image. For the effect it runs no pass: `LocalApply`
/// folds the components.
final class MaskComposeNode extends DocNode {
  final LocalAdjustment local;

  /// Components to combine, enabled and readable, in document order.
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

/// Parameter effect of a local adjustment (`local_apply.frag`). Folds the mask components in the
/// same pass (`mask_fold.dart`). When there are too many for one pass, `mask_compose.frag` folds
/// the leading groups into intermediates first.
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

/// History restore: out = mix(in, snapshot picture, mask).
///
/// The snapshot picture is its sub-document (`snapshotDocumentWithLocals`) rendered on the same
/// rectangle up to [DocTap.localsApplied]. Folds the mask components in the same pass, like
/// [LocalApplyNode].
final class HistoryApplyNode extends DocNode {
  final LocalAdjustment local;
  final HistoryRestoreEffect effect;

  /// Fingerprints of the snapshot and all earlier ones, which its sub-document contains. The result
  /// of this node changes with their content.
  final List<int> snapshotFps;

  const HistoryApplyNode(this.local, this.effect, {this.snapshotFps = const []});

  NodeId get snapshotId => effect.snapshotId;
  @override
  String get id => 'history:${local.id.value}';
  @override
  DocNodeKind get kind => DocNodeKind.historyApply;

  /// Covers the snapshot id, its content ([snapshotFps]) and the amount and inversion of the local
  /// adjustment. The components belong to [MaskComposeNode].
  @override
  int get fp => Object.hash(effect.snapshotId, local.amount, local.invert, Object.hashAll(snapshotFps));
  @override
  Set<ShaderId> get shaders => const {ShaderId.historyApply, ShaderId.maskCompose};
}

/// Sharpen, the last node in O. The radius scales with the LOD.
final class DocSharpenNode extends DocNode {
  /// 0..1
  final double amount;

  /// In L0 pixels.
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

/// A render graph built from the document alone: its nodes in execution order and the position of
/// each tap.
@immutable
final class DocGraph {
  final EditDocument doc;
  final List<DocNode> nodes;

  /// End index (exclusive) of the nodes for [DocTap.retouched] and [DocTap.developed].
  final int retouchedEnd;
  final int developedEnd;

  /// End index (exclusive) of the nodes for [DocTap.mask], after the MaskCompose of each local
  /// adjustment.
  final Map<NodeId, int> maskEnd;

  /// End index (exclusive) of the nodes for [DocTap.localsApplied], before sharpen.
  final int localsEnd;

  const DocGraph(this.doc, this.nodes, this.retouchedEnd, this.developedEnd, this.maskEnd, this.localsEnd);

  /// Returns the nodes to execute up to and including [tap]. Only cuts off the end of the graph.
  List<DocNode> nodesFor(DocTap tap) => switch (tap.kind) {
    DocTapKind.retouched => nodes.sublist(0, retouchedEnd),
    DocTapKind.developed => nodes.sublist(0, developedEnd),
    DocTapKind.mask => nodes.sublist(
      0,
      maskEnd[tap.local] ??
          (throw ArgumentError('the document has no active local adjustment ${tap.local?.value}')),
    ),
    DocTapKind.localsApplied => nodes.sublist(0, localsEnd),
    DocTapKind.full => nodes,
  };

  int get fp => Object.hashAll(nodes.map((n) => Object.hash(n.kind, n.id, n.fp)));

  Set<ShaderId> shadersFor(DocTap tap) => {
    for (final n in nodesFor(tap)) ...n.shaders,
  };
}

/// The only place that builds render graphs. Depends on the document alone: callers pass neither
/// programs nor switches for passes.
abstract final class DocGraphBuilder {
  /// Whether these develop parameters put a denoise node in the graph.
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

  /// Places the retouch layers, each split into segments by dependency. Skips strokes that are
  /// unreadable, use an unknown tool or cannot be rendered (history brush without its snapshot,
  /// spot heal without a source). Their data stays in the document.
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

  /// Whether the effect of [local] is part of the render graph.
  ///
  /// It is when the adjustment is enabled, has an amount above 0, and has either parameters that
  /// are not all neutral or a history restore whose snapshot is usable in [doc]
  /// ([EditDocument.snapshotRefStatus] is ok). Otherwise painting it changes no pixel. The UI uses
  /// this same test to show the mask overlay while painting an adjustment that has no effect yet.
  static bool localApplies(LocalAdjustment local, EditDocument doc) {
    if (!local.enabled || local.amount <= 0) return false;
    return switch (local.effect) {
      ParamsEffect(:final params) => !params.isNeutral,
      HistoryRestoreEffect(:final snapshotId) =>
        doc.snapshotRefStatus(snapshotId) == SnapshotRefStatus.ok,
      UnknownEffect() => false,
    };
  }

  /// Whether the render of [doc] lacks a selection: a local adjustment in the render graph
  /// ([localApplies]) has an enabled component with nonzero opacity whose selection data is missing
  /// ([UnknownComponent.missingAsset]) and which is therefore ignored. Includes the snapshots that
  /// history restores use.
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

  /// Returns the fingerprints of snapshot [id] and all earlier readable ones, which make up its
  /// sub-document.
  static List<int> _snapshotFps(EditDocument doc, NodeId id) {
    final snap = doc.snapshots[id];
    if (snap is! HistorySnapshot) return const [];
    return [
      snap.fp,
      for (final e in doc.snapshots.values)
        if (e is HistorySnapshot && e.at.isBefore(snap.at)) e.fp,
    ];
  }

  /// Places the local adjustments. The only place that decides their position: after develop and
  /// before sharpen (`LocalStage.postDevelop`).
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
      // A color range without a sampled color counts as absent, also in the mask view and when
      // inverted.
      final enabled = [
        for (final c in local.components)
          if (c.enabled && c is! UnknownComponent && !(c is ColorRangeComponent && c.samples.isEmpty)) c,
      ];
      if (enabled.isEmpty) continue;
      // Leave out components without influence: the fold starts at 0, so the result is the same. If
      // nothing else remains and the mask is not inverted, the whole adjustment does nothing (for
      // example a new brush without strokes) and is skipped. The mask view combines them as they
      // are.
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
      // One node per kind of effect. An unreadable effect does nothing (localApplies is false).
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

  /// Test switch for edge refinement: components with [BrushComponent.refine] use the guided filter
  /// instead of the color gate. Off in the product, because the guided filter only softens the mask
  /// edge instead of keeping similar colors. Not part of any key, so use a new executor and cache
  /// after changing it.
  @visibleForTesting
  static bool debugEdgeRefine = false;

  /// What the graph structure depends on besides the document. Include it in the signature wherever
  /// graphs are memoized on documents.
  static Object get structureSig => debugEdgeRefine;

  /// Whether the coverage of [c] gets edge refinement: the switch is on and the strength is above
  /// 0. At strength 0 the result is bit-identical to none.
  static bool refines(BrushComponent c) => debugEdgeRefine && (c.refine?.edgeStrength ?? 0) > 0;

  /// Whether the coverage of [c] has a color gate (Auto Mask), which is whenever it has refine
  /// parameters.
  static bool gates(BrushComponent c) => !debugEdgeRefine && c.refine != null;

  /// Returns the tolerance of a gated component, clamped to [kAutoMaskMinTolerance]..1, or null
  /// without a gate.
  static double? gateOf(BrushComponent c) =>
      gates(c) ? c.refine!.tolerance.clamp(kAutoMaskMinTolerance, 1.0).toDouble() : null;

  /// Whether a component never changes the combined result: its opacity is 0, or it is a brush
  /// without strokes that adds or subtracts. An empty brush that intersects clears the result, so
  /// it does not count.
  static bool _inert(MaskComponent c) =>
      c.opacity <= 0 ||
      (c is BrushComponent && c.strokes.isEmpty && c.op != MaskOp.intersect);
}

/// Splits strokes into segments by dependency: a stroke starts a new segment when what it reads
/// touches the target of a stroke in the current one.
///
/// Strokes of a segment read the segment input. No earlier stroke of the segment has written there,
/// so the result equals running the strokes one by one. Takes O(strokes × segment length).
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

/// Whether [next] starts a new segment after strokes with targets [currentTargets]
/// ([retouchTargetBounds]), that is, whether its read footprint touches one of them.
///
/// [segmentRetouchStrokes] and live sessions share this test, so that a stroke being painted falls
/// into the same segment as in the render graph.
bool retouchStartsNewSegment(Iterable<ui.Rect> currentTargets, RetouchStroke next) {
  final read = retouchRuntimeFor(next.toolId)?.readFootprint(next);
  return read != null && currentTargets.any((t) => t.overlaps(read));
}
