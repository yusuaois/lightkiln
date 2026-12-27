import '../../core/document/document.dart';
import '../../core/geometry/geometry_chain.dart';
import '../../core/geometry/raster_frame.dart';
import '../../persistence/codec_v2/codec_v2.dart';
import '../../retouch/retouch_plan.dart';
import '../graph/v2/detail_kernels.dart';
import '../graph/v2/doc_graph.dart';
import '../graph/v2/edge_refine.dart';
import '../graph/v2/warp_pass.dart';
import 'tile_id.dart';

/// Returns a content key for the cache: 64-bit FNV-1a ([TreeHasher], as for document fingerprints).
/// [parts] may contain only basic types and lists or maps of them. `Object.hash` is not used
/// because it has only 29 bits, and a collision would silently show wrong content.
int contentKey(List<Object?> parts) => (TreeHasher()..add(parts)).value;

/// Computes the content keys of all cache entries of a render.
///
/// Invariant: **equal keys mean bit-identical pixels**. A key combines all parameters of its node
/// with the keys of its inputs, down to the source identity. Stroke inputs (retouch, brush
/// coverage) include only strokes that touch what the rectangle reads. Therefore:
/// - Global develop edits keep the keys of `warped` and masks.
/// - Painting, erasing or undoing a stroke changes only the rectangles that read it.
/// - Geometry edits keep canonical-space keys and change all output-space keys.
/// - A new source (second decode, full size instead of the preview) changes everything.
/// Document parameters are hashed from their **encoded content** ([DocumentEncoder], memoized
/// 64-bit fingerprints), so new codec fields enter the keys automatically. Other inputs are listed
/// explicitly: source identity, LOD, rectangle, canonical frame, LUT load serials and debug
/// switches that affect pixels ([salt]).
///
/// Rectangles are pixel rectangles of the output layer at LOD [outputLod]. With sharpen, callers
/// pass the rectangle with its halo, on which the nodes before sharpen run.
final class TileKeyer {
  /// Source identity (`CanonicalSource.identity`): grid, decoder with its demosaic quality, and the
  /// image itself.
  final int sourceKey;
  final RasterFrame canonFrame;
  final GeometryChain chain;

  /// Content key of the geometry ([geometryKeyOf]).
  final int geometryKey;
  final int outputLod;
  final bool supersample;

  /// Nodes that this render executes, up to and including the tap.
  final List<DocNode> nodes;

  /// Plan of the retouch layers, or null without retouch segments.
  final RetouchPlan? plan;

  /// Key of the base ([baseKeyOf]): source identity, canonical frame and denoise.
  final int baseKey;

  /// Range of the output layer.
  final TileRect outputLayer;

  /// Range of the brush coverage layer on the canonical pixel grid, and its frame
  /// (`coverageBoundsFor`).
  final TileRect covBounds;
  final RasterFrame covFrame;

  /// Returns the strokes that touch a rectangle on the canonical pixel grid, in document order.
  /// Null means all strokes of the component.
  final List<Stroke> Function(BrushComponent c, TileRect? absRegion) strokesIn;

  /// Load serials of LUTs A and B, 0 when not loaded. They change when a LUT file with the same
  /// name is loaded again.
  final int lutSerialA, lutSerialB;

  /// Debug switches that affect pixels.
  final int salt;

  /// Whether the output of develop is dithered, which it is when a local adjustment follows
  /// (`dither.dart`). The pixels differ.
  final bool developDithers;

  /// Coarse grid of edge refinement on this canonical layer (`edgeRefineGridFor`).
  final EdgeRefineGrid refineGrid;

  /// Key calculator of the level for Auto Mask reference colors (`autoMaskRefLevel`), whose
  /// [canonFrame] is the frame of that level. Null without a component with a color gate.
  final TileKeyer? refLevel;

  /// Key calculators of the snapshots that history restore uses, by snapshot id: their
  /// sub-documents up to the local adjustments, on the same source, canonical layer and output
  /// layer.
  final Map<NodeId, TileKeyer> snapshotKeyers;

  TileKeyer({
    required this.sourceKey,
    required this.canonFrame,
    required this.chain,
    required this.geometryKey,
    required this.outputLod,
    required this.supersample,
    required this.nodes,
    required this.plan,
    required this.baseKey,
    required this.outputLayer,
    required this.covBounds,
    required this.covFrame,
    required this.strokesIn,
    this.lutSerialA = 0,
    this.lutSerialB = 0,
    this.salt = 0,
    this.developDithers = false,
    this.refineGrid = const EdgeRefineGrid(1, kEdgeRefineRadius),
    this.refLevel,
    this.snapshotKeyers = const {},
  }) {
    for (final n in nodes) {
      switch (n) {
        case CoverageRasterNode(:final gate?):
          _gate[n.component.id] = gate;
        case EdgeRefineNode():
          _refine[n.component.id] = n;
        case GeometryWarpNode():
          _warp = n;
        case DocDevelopNode():
          _develop = n;
        case MaskComposeNode():
          _compose[n.local.id] = n;
        default:
          break;
      }
    }
  }

  GeometryWarpNode? _warp;
  DocDevelopNode? _develop;
  final _compose = <NodeId, MaskComposeNode>{};
  final _refine = <NodeId, EdgeRefineNode>{};
  final _gate = <NodeId, double>{};

  static final _geometryMemo = Expando<int>('geometryKey');

  /// Returns the content key of the geometry: all encoded geometry (lens, perspective, orientation,
  /// crop), including disabled fields, and the size of the source grid.
  static int geometryKeyOf(EditDocument doc) {
    final g = doc.geometry;
    final tree = _geometryMemo[g] ??= contentKey(['geometry', DocumentEncoder.write().geometry(g)]);
    return contentKey(['chain', doc.source.width, doc.source.height, tree]);
  }

  static List<Object?> frameKeyOf(RasterFrame f) => [
    f.width,
    f.height,
    f.extent.left,
    f.extent.top,
    f.extent.width,
    f.extent.height,
  ];

  /// Returns the key of the base: the source on the canonical layer [canonFrame], denoised if there
  /// is a node. [denoiseMode] is 0 for denoising on this level and 1 for denoising at full size and
  /// reducing (`_Run.denoiseMode`), which give different pixels.
  static int baseKeyOf(int sourceKey, RasterFrame canonFrame, DocDenoiseNode? denoise, {int denoiseMode = 0}) =>
      contentKey([
        'base',
        sourceKey,
        frameKeyOf(canonFrame),
        denoise?.luma ?? -1.0,
        denoise?.color ?? -1.0,
        denoise == null ? 0 : denoiseMode,
      ]);

  /// Returns the key of a parameter effect: all its parameters, sorted by name.
  static int applyKeyOf(LocalApplyNode n) {
    final v = n.effect.params.values;
    final keys = v.keys.toList()..sort();
    return contentKey([
      'applyParams',
      for (final k in keys) [k, v[k]],
    ]);
  }

  // ---- Input regions, shared with the executor: a render reads exactly the regions its keys cover ----

  final _canonInput = <TileRect, TileRect?>{};
  final _covInput = <TileRect, TileRect?>{};

  /// Returns the part of the canonical layer, in layer pixels, that the image warp reads for the
  /// output rectangle [rect]. Null means the whole layer: [rect] is the whole output layer, a pixel
  /// has no preimage, or the region exceeds the limits.
  TileRect? canonInput(TileRect rect) => rect == outputLayer ? null : canonReads(rect);

  /// Returns the same region as [canonInput], but also computes the region when [rect] is the whole
  /// layer, since a cropped photo reads only part of the canonical layer.
  TileRect? canonReads(TileRect rect) {
    final warp = _warp;
    if (warp == null) return null;
    if (_canonInput.containsKey(rect)) return _canonInput[rect];
    return _canonInput[rect] = warpInputRect(
      chain: chain,
      outputLod: outputLod,
      outputRect: rect,
      inputLayer: canonFrame,
      lensColor: warp.lens,
    );
  }

  /// Returns the part of the coverage layer, in pixels of [covFrame], that the coverage warp reads
  /// for the output rectangle [rect], or null for all of it.
  TileRect? coverageInput(TileRect rect) {
    if (rect == outputLayer) return null;
    if (_covInput.containsKey(rect)) return _covInput[rect];
    return _covInput[rect] = warpInputRect(
      chain: chain,
      outputLod: outputLod,
      outputRect: rect,
      inputLayer: covFrame,
      mode: WarpMode.coverage,
    );
  }

  final _refineInput = <TileRect, ({TileRect coverage, TileRect guide})?>{};

  /// Returns the edge refinement node of [c], or null without refinement.
  EdgeRefineNode? refineOf(BrushComponent c) => _refine[c.id];

  /// Returns what a component with edge refinement reads for the output rectangle [rect]: the
  /// coverage rectangle on the canonical pixel grid ([coverageInput] expanded by the support of the
  /// filter) and the rectangle of the guide image inside the canonical layer. Null means
  /// everything.
  ({TileRect coverage, TileRect guide})? refineInput(TileRect rect) {
    if (_refineInput.containsKey(rect)) return _refineInput[rect];
    final cin = coverageInput(rect);
    if (cin == null) return _refineInput[rect] = null;
    final plan = EdgeRefinePlan(
      cin.shift(covBounds.left, covBounds.top),
      canonFrame.width,
      canonFrame.height,
      refineGrid,
    );
    return _refineInput[rect] = (coverage: plan.coverage, guide: plan.guide);
  }

  // ---- Color gate (Auto Mask) ----

  /// Returns the tolerance of the color gate of [c], or null without one.
  double? gateOf(BrushComponent c) => _gate[c.id];

  /// Returns the part of the canonical layer ([width] × [height]) that gated rasterization reads
  /// for [abs] on its pixel grid: the texels its pixels fall into when clamped to the layer
  /// (`StrokeGate.neededFor`).
  static TileRect gateGuideOn(TileRect abs, int width, int height) => TileRect(
    abs.left.clamp(0, width - 1),
    abs.top.clamp(0, height - 1),
    abs.right.clamp(1, width),
    abs.bottom.clamp(1, height),
  );

  final _refKey = Map<Stroke, int>.identity();

  /// Returns the key of a stroke's reference colors (`strokeRefColors`): its fingerprint, the frame
  /// of that level, and the content of the level at the texels its points fall into (the base and
  /// the retouch units that write to them).
  int refKey(Stroke s) => _refKey[s] ??= () {
    final ref = refLevel!;
    final f = ref.canonFrame;
    final pts = s.points;
    final b = pts.pointBounds;
    final plan = ref.plan;
    final units = <int>[];
    if (b != null && plan != null) {
      int tx(double x) => f.toPixelX(x).floor().clamp(0, f.width - 1);
      int ty(double y) => f.toPixelY(y).floor().clamp(0, f.height - 1);
      final box = TileRect(tx(b.left), ty(b.top), tx(b.right) + 1, ty(b.bottom) + 1);
      for (final i in plan.overlapping(box)) {
        final r = plan.units[i].rect;
        for (var p = 0; p < pts.length; p++) {
          final x = tx(pts.x(p)), y = ty(pts.y(p));
          if (x >= r.left && x < r.right && y >= r.top && y < r.bottom) {
            units.add(plan.units[i].key);
            break;
          }
        }
      }
    }
    return contentKey(['maskRef', s.fp, frameKeyOf(f), ref.baseKey, units]);
  }();

  // ---- Keys ----

  final _canon = <TileRect?, int>{};
  final _warped = <TileRect, int>{};
  final _developed = <TileRect, int>{};
  final _mask = <(NodeId, TileRect), int>{};
  final _cov = <(NodeId, TileRect), int>{};
  final _covO = <(NodeId, TileRect), int>{};
  final _covStrokes = <(NodeId, TileRect), List<Stroke>>{};

  /// Returns the key of the canonical layer (source, denoise, retouch) on [region] in layer pixels,
  /// or of all of it when null: the base and the retouch units that touch the region, whose keys
  /// cover their dependencies. Without any such unit the key does not depend on the region.
  int canonKey(TileRect? region) => _canon[region] ??= () {
    final plan = this.plan;
    // No retouch layer and no unit that touches the region mean the same content, so the keys must
    // be equal. Otherwise the first retouch stroke, or removing the last one, would invalidate
    // every tile.
    if (plan == null) return contentKey(['canon', baseKey, const <int>[]]);
    final layer = TileRect(0, 0, canonFrame.width, canonFrame.height);
    return contentKey([
      'canon',
      baseKey,
      [for (final i in plan.overlapping(region ?? layer)) plan.units[i].key],
    ]);
  }();

  List<int> _rect(TileRect r) => [r.left, r.top, r.right, r.bottom];

  /// Returns the key of `GeometryWarp` on [rect].
  int warpedKey(TileRect rect) => _warped[rect] ??= contentKey([
    'warp',
    canonKey(canonInput(rect)),
    geometryKey,
    outputLod,
    supersample,
    _rect(rect),
    salt,
  ]);

  /// Returns the key after global develop (`Develop`).
  int developedKey(TileRect rect) => _developed[rect] ??= contentKey([
    'develop',
    warpedKey(rect),
    _develop!.fp,
    lutSerialA,
    lutSerialB,
    developDithers,
  ]);

  /// Returns the key of the coverage of brush component [c] for the output rectangle [rect]: the
  /// fingerprints of the strokes that touch its input region, in document order. Equal strokes on
  /// the same canonical frame give equal coverage.
  ///
  /// With edge refinement, the input region is the expanded one ([refineInput]), and the
  /// parameters, the coarse grid and the content of the guide image are added. With a color gate,
  /// the tolerance, the canonical content on the input region clamped to the layer, and the
  /// reference colors ([refKey]) are added.
  int coverageKey(BrushComponent c, TileRect rect) => _cov[(c.id, rect)] ??= () {
    final strokes = [for (final s in _strokesFor(c, rect)) s.fp];
    final gate = _gate[c.id];
    if (gate != null) {
      final abs = coverageInput(rect)?.shift(covBounds.left, covBounds.top) ?? covBounds;
      return contentKey([
        'covGated',
        frameKeyOf(canonFrame),
        strokes,
        gate,
        canonKey(gateGuideOn(abs, canonFrame.width, canonFrame.height)),
        [for (final s in _strokesFor(c, rect)) refKey(s)],
      ]);
    }
    final n = _refine[c.id];
    if (n == null) return contentKey(['cov', frameKeyOf(canonFrame), strokes]);
    return contentKey([
      'covRefined',
      frameKeyOf(canonFrame),
      strokes,
      n.refine.tolerance,
      n.refine.edgeStrength,
      refineGrid.cell,
      refineGrid.radius,
      canonKey(refineInput(rect)?.guide),
    ]);
  }();

  /// Returns the strokes of [c] that touch its coverage input region for the output rectangle
  /// [rect], in document order.
  List<Stroke> _strokesFor(BrushComponent c, TileRect rect) => _covStrokes[(c.id, rect)] ??= strokesIn(
    c,
    _refine.containsKey(c.id)
        ? refineInput(rect)?.coverage
        : coverageInput(rect)?.shift(covBounds.left, covBounds.top),
  );

  /// Whether any stroke of [c] touches the coverage region that the output rectangle [rect] reads.
  /// If not, the coverage is exactly 0 there, before and after the warp.
  bool brushTouches(BrushComponent c, TileRect rect) => _strokesFor(c, rect).isNotEmpty;

  /// Returns the key of the output-space coverage of a textured component [c] (brush, raster) on
  /// [rect], the result of `CoverageWarp`.
  ///
  /// Depends only on its own content (brush: the strokes that touch the input region; raster:
  /// [_rasterContent]), geometry, LOD and rectangle. Changing its operation or opacity, the amount
  /// or inversion of the adjustment, or other components does not invalidate it.
  int covOKey(MaskComponent c, TileRect rect) => _covO[(c.id, rect)] ??= contentKey([
    'covO',
    geometryKey,
    outputLod,
    supersample,
    _rect(rect),
    salt,
    ...switch (c) {
      BrushComponent() => ['brush', coverageKey(c, rect)],
      RasterComponent() => ['raster', _rasterContent(c)],
      _ => throw ArgumentError('${c.runtimeType} has no output-space coverage'),
    },
  ]);

  final _rasterFp = <NodeId, int>{};

  /// Returns the content of a raster component: its fingerprint with a fixed operation and opacity,
  /// which only matter in the fold (`foldMask`). Uses the encoded content instead of picked fields,
  /// so that new fields are included automatically.
  int _rasterContent(RasterComponent c) => _rasterFp[c.id] ??= c.copyWith(op: MaskOp.add, opacity: 1.0).fp;

  /// Returns the key of the mask of local adjustment [n] on [rect] (`MaskCompose`). Depends only on
  /// its components, geometry, LOD and rectangle, and with a luminance range also on the developed
  /// image.
  ///
  /// Mask views are stored under it. For the effect the mask is not an image, because `local_apply`
  /// folds its components, and this is only part of the final key.
  int maskKey(MaskComposeNode n, TileRect rect) => _mask[(n.local.id, rect)] ??= contentKey([
    'mask',
    geometryKey,
    outputLod,
    supersample,
    _rect(rect),
    salt,
    n.local.amount,
    n.local.invert,
    for (final c in n.components)
      [
        c.op.name,
        c.opacity,
        ...switch (c) {
          BrushComponent() => ['brush', coverageKey(c, rect)],
          RasterComponent() => ['raster', c.fp],
          LinearGradientComponent() || RadialGradientComponent() => ['analytic', c.fp],
          LuminanceRangeComponent() || ColorRangeComponent() => ['range', c.fp, developedKey(rect)],
          UnknownComponent() => ['unknown', c.fp],
        },
      ],
  ]);

  MaskComposeNode composeOf(NodeId local) =>
      _compose[local] ?? (throw ArgumentError('the graph has no mask for local adjustment ${local.value}'));

  /// Forgets everything memoized for [rect] (input regions, strokes, keys). Live frames use a
  /// different patch rectangle each time, and these tables would otherwise grow with every frame.
  void forgetRect(TileRect rect) {
    _canonInput.remove(rect);
    _covInput.remove(rect);
    _refineInput.remove(rect);
    _warped.remove(rect);
    _developed.remove(rect);
    _mask.removeWhere((k, _) => k.$2 == rect);
    _cov.removeWhere((k, _) => k.$2 == rect);
    _covO.removeWhere((k, _) => k.$2 == rect);
    _covStrokes.removeWhere((k, _) => k.$2 == rect);
  }

  /// For tests: number of entries memoized by rectangle (input regions, strokes, keys).
  int get debugRectEntries =>
      _canonInput.length +
      _covInput.length +
      _refineInput.length +
      _canon.length +
      _warped.length +
      _developed.length +
      _mask.length +
      _cov.length +
      _covO.length +
      _covStrokes.length;

  /// Returns the key of the picture of snapshot [id], its sub-document up to the local adjustments,
  /// on the output rectangle [rect].
  int snapshotKey(NodeId id, TileRect rect) => _snapshotKeyer(id).finalKey(DocTap.localsApplied, rect, rect);

  /// Returns the key of the whole picture of snapshot [id] on this layer. It identifies the layer
  /// of entries stored by region.
  int snapshotLayerKey(NodeId id) => _snapshotLayer[id] ??= contentKey([
    'snapshotLayer',
    _snapshotKeyer(id).finalKey(DocTap.localsApplied, outputLayer, outputLayer),
  ]);

  final _snapshotLayer = <NodeId, int>{};

  TileKeyer _snapshotKeyer(NodeId id) =>
      snapshotKeyers[id] ?? (throw ArgumentError('no key calculator for snapshot ${id.value}'));

  /// Returns the key of the result at [tap] on [outRect]. [rect] is where the nodes before sharpen
  /// run: [outRect] with its halo, or [outRect] itself without sharpen.
  int finalKey(DocTap tap, TileRect rect, TileRect outRect) {
    switch (tap.kind) {
      case DocTapKind.retouched:
        return canonKey(null);
      case DocTapKind.developed:
        return developedKey(rect);
      case DocTapKind.mask:
        return maskKey(composeOf(tap.local!), rect);
      case DocTapKind.localsApplied || DocTapKind.full:
        // Up to localsApplied, [nodes] contains no sharpen.
        var s = developedKey(rect);
        for (final n in nodes) {
          if (n is LocalApplyNode) {
            s = contentKey(['apply', s, applyKeyOf(n), maskKey(composeOf(n.local.id), rect)]);
          } else if (n is HistoryApplyNode) {
            s = contentKey(['history', s, snapshotKey(n.snapshotId, rect), maskKey(composeOf(n.local.id), rect)]);
          } else if (n is DocSharpenNode) {
            final halo = debugSharpenHaloLimit ?? kSharpenHaloLimit;
            s = contentKey(['sharpen', s, n.amount, n.radius, n.masking, _rect(outRect), halo.base, halo.rel]);
          }
        }
        return s;
    }
  }
}
