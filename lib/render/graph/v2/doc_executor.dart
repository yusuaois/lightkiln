import 'dart:async';
import 'dart:developer' show Timeline;
import 'dart:io' show Platform;
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';

import '../../../core/document/document.dart';
import '../../../core/geometry/geometry_chain.dart';
import '../../../core/geometry/raster_frame.dart';
import '../../../core/geometry/vec.dart';
import '../../../core/models/export_errors.dart';
import '../../../core/registry/local_params.dart';
import '../../../core/registry/retouch_tools.dart';
import '../../../core/registry/spot_heal_edits.dart';
import '../../../persistence/codec_v2/codec_v2.dart';
import '../../../retouch/retouch_plan.dart';
import '../../../retouch/retouch_runtime.dart';
import '../../../retouch/spot_heal_search.dart';
import '../../../services/debug/error_log.dart';
import '../../cache/lut_texture_cache.dart';
import '../../curve_baker.dart';
import '../../develop_uniforms.dart';
import '../../dither.dart';
import '../../float32.dart';
import '../../gpu_limits.dart';
import '../../raster/live_stroke_tracker.dart';
import '../../raster/stroke_fold.dart';
import '../../raster/stroke_gate.dart';
import '../../raster/stroke_rasterizer.dart';
import '../../tiles/region_assembler.dart';
import '../../tiles/stroke_index.dart';
import '../../source_pixels.dart';
import '../../source_pyramid.dart';
import '../../tiles/tile_cache.dart';
import '../../tiles/tile_id.dart';
import '../../tiles/tile_key.dart';
import '../../tone_curve.dart';
import '../shader_registry.dart';
import '../gpu_pacer.dart';
import '../intermediate_format.dart';
import 'detail_kernels.dart';
import 'doc_graph.dart';
import 'doc_purposes.dart';
import 'edge_refine.dart';
import 'mask_fold.dart';
import 'named_uniforms.dart';
import 'passes.dart';
import 'warp_pass.dart';

part 'live_session.dart';

/// Source image in canonical space, or a proxy of it. [image] covers `[0, W]×[0, H]`.
@immutable
final class CanonicalSource {
  /// The source as one image: full size for a standard photo, a pyramid level for a RAW, whose
  /// full-size pixels are in [pixels]. Null when there are only [pixels] (export). When [wide],
  /// this is [SourcePixels.level].
  ui.Image? get image => wide ? pixels?.level : _image;
  final ui.Image? _image;

  /// Pixels that [image] covers. The texture of a wide image is twice as wide.
  TileRect? get imageRect {
    final img = image;
    return img == null ? null : TileRect(0, 0, wide ? img.width ~/ 2 : img.width, img.height);
  }

  /// Whether the source is a wide image ([isWide]). Pixels at hand decide, because [info] comes
  /// from the edit and may be from another decoder.
  bool get wide => pixels?.wide ?? info.wide;

  /// Grid size, orientation convention and decoder, including the demosaic quality.
  final SourceInfo info;

  /// Image that gives the source its identity, when [image] is a clone of it.
  final ui.Image? _identityOf;

  final SourcePixels? _pixels;

  /// Whether [pixels] is fixed ([pinned]) and equals [_pixels], whatever is attached to [image]
  /// now.
  final bool _pinned;

  const CanonicalSource(ui.Image image, this.info, {ui.Image? identityOf, SourcePixels? pixels})
    : _image = image,
      _identityOf = identityOf,
      _pixels = pixels,
      _pinned = false;

  /// Creates a source with full-size pixels only. Every level is computed from them.
  const CanonicalSource.fromPixels(SourcePixels pixels, this.info)
    : _image = null,
      _identityOf = null,
      _pixels = pixels,
      _pinned = false;

  const CanonicalSource._pin(this._image, this.info, this._identityOf, this._pixels) : _pinned = true;

  /// Returns the same source with [pixels] fixed at this moment.
  ///
  /// Pixels are attached to [image] ([SourcePixels.attach]) and may come or go during a render,
  /// while several places ask for them. The executor pins the source once per request
  /// (`DocRenderExecutor._prepare`) and uses that copy for the state, all keys and sub-requests.
  /// Otherwise a level upscaled without pixels could be stored under a key that promises them.
  CanonicalSource pinned() => _pinned ? this : CanonicalSource._pin(_image, info, _identityOf, pixels);

  /// Full-size pixels in memory, given explicitly or attached to [image] ([SourcePixels.attach]).
  /// Null once released.
  ///
  /// Renders finer than [image] read from them and upload only the region they need, so no
  /// full-size texture exists.
  SourcePixels? get pixels {
    final img = _identityOf ?? _image;
    final p = _pixels ?? (_pinned || img == null ? null : SourcePixels.of(img));
    return p == null || p.isFreed ? null : p;
  }

  static final _serials = Expando<int>('sourceSerial');
  static int _nextSerial = 1;

  /// 64-bit identity of the source: grid, decoder with demosaic quality, pixel count and the image
  /// itself. Every cache key derives from it.
  ///
  /// Images are told apart by a serial number, because `identityHashCode` may repeat. Whether
  /// full-size pixels are available is not included: they decode to the same picture, so pixels
  /// that arrive later leave existing entries valid. Only levels finer than [image] depend on that,
  /// and their keys add it ([DocRenderExecutor.sourceKeyFor]).
  int get identity {
    final img = _identityOf ?? _image;
    final px = img == null ? pixels : null;
    return contentKey([
      'source',
      info.width,
      info.height,
      info.decoder.name,
      info.decoder.version,
      info.decoder.demosaic,
      image?.width ?? 0,
      image?.height ?? 0,
      img == null ? 0 : (_serials[img] ??= _nextSerial++),
      px == null ? 0 : (_serials[px] ??= _nextSerial++),
      // How levels are reduced (debugPyramidLinear).
      pyramidLinearNow,
      // Whether quantization dithers (debugDisableDither).
      ditherNow,
    ]);
  }
}

@immutable
/// A request to render a document for one purpose.
///
/// Every property that changes pixels must be part of the cache keys or be handed to sub-requests:
/// - [transient], through the denoise mode (`_Run.denoiseMode`).
/// - Whether the source has full-size pixels ([CanonicalSource.pixels]), read once per request
///   ([CanonicalSource.pinned]).
/// - Debug switches (`DocRenderExecutor._debugSalt`, [CanonicalSource.identity]).
/// The denoise mode is in the base key and in the snapshot key when the document or the snapshot
/// denoises. Snapshot sub-renders inherit [transient]. The spot heal search does not, because its
/// result must not depend on the purpose.
///
/// [isCancelled], [pause], [prefetch] and [yielding] only affect order and caching.
class DocRenderRequest {
  /// The current document. Some purposes render another one derived from it
  /// ([DocPurposeSpec.document]).
  final EditDocument document;
  final DocPurpose purpose;
  final CanonicalSource source;

  /// Output LOD k for purposes with [OutLodByCaller]: one output pixel covers 2^k L0 pixels.
  final int? outputLod;

  /// Local adjustment whose mask [DocPurpose.maskView] shows.
  final NodeId? maskLocal;

  /// Canonical frame for purposes with [CanonByCaller].
  final RasterFrame? canonicalFrame;

  /// Output LOD for purposes that do not let the caller choose, such as export. For tests that
  /// compare pixels at the same LOD.
  final int? debugOutputLod;

  /// Returns true when the render should stop. Checked between nodes; the render then ends with
  /// [DocRenderCancelled].
  final bool Function()? isCancelled;

  /// Whether the result will soon be stale, as during a slider drag. Its cache entries are evicted
  /// first, and denoise runs on the level itself.
  final bool transient;

  /// Asked at every checkpoint (between nodes, tiles and pieces). The render waits for a returned
  /// future, keeping what it has computed, and then checks [isCancelled] again. Null means go on.
  final Future<void>? Function()? pause;

  /// Whether the result is computed ahead of use. Its cache entries have [CachePriority.prefetch]
  /// until a regular render uses them. Does not affect pixels.
  final bool prefetch;

  /// Whether nobody is waiting for the result. The render then yields to the event loop at every
  /// checkpoint, as [prefetch] always does. Does not affect pixels.
  final bool yielding;

  const DocRenderRequest({
    required this.document,
    required this.purpose,
    required this.source,
    this.outputLod,
    this.maskLocal,
    this.canonicalFrame,
    @visibleForTesting this.debugOutputLod,
    this.isCancelled,
    this.transient = false,
    this.pause,
    this.prefetch = false,
    this.yielding = false,
  }) : assert(!(transient && prefetch), 'a prefetch request cannot be transient');
}

/// What a batch of [DocRenderExecutor.renderTiles] or `prefetchTiles` rendered and how long it
/// took.
///
/// The caller passes an empty object and the executor fills it, also when the batch is cancelled or
/// fails.
class TileBatchStats {
  /// Number of tiles taken from the cache.
  int hits = 0;

  /// Number of tiles rendered.
  int rendered = 0;

  /// Time from the start of the preparation to the last tile handed out, or to the cancellation.
  /// Includes waiting for the GPU, but not yielding to higher lanes.
  Duration renderTime = Duration.zero;

  /// Time until the first tile was finished, or null. Includes the preparation of the whole batch,
  /// so it is usually much longer than for later tiles.
  Duration? firstTileTime;

  /// Time until the last finished tile. In an interrupted batch, the rest of [renderTime] went into
  /// a tile that is not counted in [rendered].
  Duration? lastTileTime;

  /// Mean ms per rendered tile, or null when none was rendered.
  double? get msPerTile => rendered == 0 ? null : renderTime.inMicroseconds / 1000 / rendered;

  /// Estimates the mean ms per tile if all [total] tiles had been rendered, for a batch that
  /// rendered only some of them.
  ///
  /// With two or more finished tiles, the time of each later one is taken from the finished ones
  /// only, and the preparation is spread over [total]. With fewer, the result is a lower bound: the
  /// time spent divided by [total]. Simpler formulas overestimate and would switch the prefetch
  /// ring off by mistake.
  double estimatedMsPerTile(int total, {bool interrupted = true}) {
    final t = renderTime.inMicroseconds / 1000, n = math.max(1, total);
    final first = firstTileTime;
    if (rendered >= n || rendered < 2 || first == null) return t / n;
    final f = first.inMicroseconds / 1000;
    final done = (lastTileTime ?? renderTime).inMicroseconds / 1000;
    final steady = math.max(0.0, done - f) / (rendered - 1);
    final left = n - rendered;
    // The tile that was interrupted takes at least the time already spent on it.
    final inFlight = interrupted ? math.max(t - done, steady) : 0.0;
    return (done + inFlight + (interrupted ? left - 1 : left) * steady) / n;
  }
}

/// Thrown when [DocRenderRequest.isCancelled] stops a render.
class DocRenderCancelled implements Exception {
  const DocRenderCancelled();

  @override
  String toString() => 'DocRenderCancelled';
}

/// A node of a manifest.
@immutable
class DocManifestNode {
  final String id;
  final DocNodeKind kind;
  final int fp;
  const DocManifestNode(this.id, this.kind, this.fp);

  @override
  bool operator ==(Object other) =>
      other is DocManifestNode && id == other.id && kind == other.kind && fp == other.fp;

  @override
  int get hashCode => Object.hash(id, kind, fp);

  @override
  String toString() => '${kind.name}($id)';
}

/// The nodes that a render executed. For the same document they are the same in every purpose,
/// apart from LOD, region and the export stages.
@immutable
class DocManifest {
  final DocPurpose purpose;
  final int graphFp;
  final List<DocManifestNode> nodes;
  final DocTap tap;

  /// Output LOD, or null for a tap in canonical space.
  final int? outputLod;

  /// Size of the canonical layer.
  final ({int width, int height}) canonical;

  /// Identity of the source, including the demosaic quality.
  final int sourceIdentity;

  /// `whole`, or `tiles:<rendered>/<tiles in the layer>`.
  final String region;
  final List<String> outputStages;

  const DocManifest({
    required this.purpose,
    required this.graphFp,
    required this.nodes,
    required this.tap,
    required this.outputLod,
    required this.canonical,
    required this.sourceIdentity,
    this.region = 'whole',
    this.outputStages = const [],
  });

  /// Adds the export stages: super-resolution, watermark, encoding.
  DocManifest withOutputStages(List<String> stages) => DocManifest(
    purpose: purpose,
    graphFp: graphFp,
    nodes: nodes,
    tap: tap,
    outputLod: outputLod,
    canonical: canonical,
    sourceIdentity: sourceIdentity,
    region: region,
    outputStages: List.unmodifiable(stages),
  );

  /// Whether graph, nodes and tap are equal.
  bool sameGraphAs(DocManifest other) =>
      graphFp == other.graphFp && tap == other.tap && listEquals(nodes, other.nodes);

  @override
  String toString() =>
      'DocManifest(${purpose.name}, tap=$tap, lod=$outputLod, '
      'canonical=${canonical.width}x${canonical.height}, nodes=$nodes)';
}

class DocRenderResult {
  final ui.Image image;
  final DocManifest manifest;

  /// Space of [image].
  final GeoSpace space;

  /// Frame that [image] covers for a tap in canonical space. Results of SAM and smart select use it
  /// directly as their raster frame.
  final RasterFrame? canonicalFrame;

  /// Content key of [image], or null for a tap in canonical space or without a cache. Equal keys
  /// mean bit-identical pixels. Live sessions use it to check what is on screen ([LiveTarget.key]).
  final int? contentKey;

  const DocRenderResult({
    required this.image,
    required this.manifest,
    required this.space,
    this.canonicalFrame,
    this.contentKey,
  });

  void dispose() => image.dispose();
}

/// Renders documents.
///
/// Takes only a document and a purpose: [DocGraphBuilder] builds the graph from the document and
/// [ShaderRegistry] provides the shaders. A missing program throws [ShaderNotReady], and an error
/// in any node fails the whole render.
///
/// [render] draws the whole layer, [renderTiles] tiles of it and [renderRegions] batches of
/// rectangles for export. The last two need [DocPurposeSpec.tiles]. All share the code that draws a
/// rectangle in output space and match bit for bit. In canonical space, [render] computes the whole
/// layer; the others compute only what their rectangles read and compose retouch strokes from
/// patches ([RetouchPlan]).
///
/// With a [cache], results and intermediates are stored by content key ([TileKeyer]): final tiles,
/// warp results, output-space coverage of textured mask components, the retouched layer, patches
/// and membranes, denoised regions, source levels and canonical brush coverage. Equal keys mean
/// bit-identical pixels, so cached and cold renders match. The owner clears the cache when the
/// source changes. Several executors may share one.
class DocRenderExecutor {
  final ShaderRegistry shaders;
  late final StrokeRasterizer _raster = StrokeRasterizer(shaders);

  /// Cache shared across renders, and possibly with other executors. Null disables caching.
  final TileCache? cache;

  /// Makes geometry_warp output magenta when it needs a texel outside its input region.
  @visibleForTesting
  static bool debugWarpOutOfBounds = false;

  /// Makes the image warp of [renderTiles] receive only the region that its own tile reads, instead
  /// of the region shared by the batch.
  @visibleForTesting
  static bool debugCropWarpInput = false;

  /// Coverage regions that the last [renderTiles] painted strokes on, and fallbacks to whole-frame
  /// coverage.
  @visibleForTesting
  int debugCoverageRegionsDrawn = 0;

  /// Number of readbacks of the level that Auto Mask references are taken from.
  @visibleForTesting
  int debugRefLevelReads = 0;

  /// Number of stroke points that got an Auto Mask reference.
  @visibleForTesting
  int debugRefPoints = 0;
  @visibleForTesting
  int debugCoverageWholeFallbacks = 0;

  /// Number of strokes drawn to coverage canvases. Only increases.
  @visibleForTesting
  int debugStrokesDrawn = 0;

  /// Number of patches and membranes computed and taken from the cache. Only increases.
  @visibleForTesting
  int debugPatchesComputed = 0;

  /// Number of retouched layers made from a cached one plus the patch of a spot heal whose source
  /// was just found (`_Run._canonWithResolvedSpot`).
  @visibleForTesting
  int debugSpotLayerReused = 0;

  /// Last few reuses of that kind across all executors, for the performance script: how the patch
  /// was drawn, how long it took and how many patches were computed.
  @visibleForTesting
  static final debugSpotLayerReuses = <Map<String, Object?>>[];

  /// Number of canonical compositions made inside frames of live retouch strokes
  /// (`_Run.liveRetouchRegion`). Only needed for layer opacity below 1 and for overlapping units of
  /// the same segment.
  int debugLiveComposes = 0;

  /// Number of membrane computations of live heal strokes, one per update (`_Run.liveHealPatch`).
  /// Not counted in [debugMembranesComputed], which counts the cached path.
  int debugLiveMembranes = 0;
  @visibleForTesting
  int debugPatchHits = 0;
  @visibleForTesting
  int debugMembranesComputed = 0;
  @visibleForTesting
  int debugMembraneHits = 0;

  /// Runs per node kind; output-space nodes count per rectangle. Only increases. Tests use it to
  /// check what an edit recomputes.
  @visibleForTesting
  final Map<DocNodeKind, int> debugNodeRuns = {};

  /// Runs of [kind] in [debugNodeRuns].
  @visibleForTesting
  int debugRunsOf(DocNodeKind kind) => debugNodeRuns[kind] ?? 0;

  void _ran(DocNodeKind kind) {
    debugNodeRuns[kind] = (debugNodeRuns[kind] ?? 0) + 1;
    debugStepTrace?.call(Timeline.now, kind.name, null);
  }

  /// Trace hook of the performance script, null otherwise.
  ///
  /// Reports `step` at every checkpoint of the outermost run ([_Run.step]), `sub` before it for a
  /// sub-run with its [snapshot] id, and the kind of every executed node. Times are `Timeline.now`
  /// in µs.
  static void Function(int us, String what, String? snapshot)? debugStepTrace;

  /// Trace hook of the performance script, null otherwise.
  ///
  /// Reports, for each request with history restore, the time spent preparing snapshots: [syncUs]
  /// on the UI thread, [totalUs] including awaits, the number of sub-runs [subs], and whether a
  /// snapshot picture was [used].
  static void Function(int syncUs, int totalUs, int subs, bool used)? debugSubRunsTrace;

  /// Number of sub-runs created for snapshots, one per snapshot and render. Only increases.
  @visibleForTesting
  int debugSnapshotRuns = 0;

  /// Number of rectangles on which a snapshot's sub-graph computed its picture, counting each cell.
  /// Only increases.
  @visibleForTesting
  int debugSnapshotRects = 0;

  /// Replaces [kHistoryCropCell] in tests. Does not change pixels.
  @visibleForTesting
  static int? debugHistoryCropCell;

  /// Whether snapshot pictures are computed cell by cell. Null follows the backend: split on Skia
  /// (`_Run._snapshotOn`). Does not change pixels.
  @visibleForTesting
  static bool? debugSplitSnapshot;

  /// Number of snapshot checkpoints cropped from entries of the outermost run
  /// (`_Run._pinFromHost`). Only increases.
  @visibleForTesting
  int debugSnapshotCrops = 0;

  /// Number of snapshot pictures computed cell by cell. Only increases.
  @visibleForTesting
  int debugSnapshotSplits = 0;

  /// Cell size for history restore. On rectangles larger than two cells, the snapshot picture is
  /// computed only on the bounding box of the cells where the mask may be nonzero.
  static const int kHistoryCropCell = kTileEdge;

  /// Last 64 canonical rectangles that denoise drew, in debug builds.
  @visibleForTesting
  final List<TileRect> debugDenoiseRects = [];

  /// Canonical region of the last [renderTiles]. Null for the whole layer or when none was needed.
  @visibleForTesting
  TileRect? debugLastCanonRegion;

  DocRenderExecutor(this.shaders, {this.cache});

  /// Number of renders whose intermediates are not released yet. 0 when everything is quiet, also
  /// after cancellations. Prepared live sessions are counted in [debugLiveSessions].
  @visibleForTesting
  static int debugLiveRuns = 0;

  /// Number of live sessions ([beginLive]) neither committed nor cancelled.
  @visibleForTesting
  static int debugLiveSessions = 0;

  /// Extra wait at every checkpoint, so that tests can make edits arrive in the middle of a render
  /// on fast GPUs.
  @visibleForTesting
  static Future<void> Function()? debugStepDelay;

  /// Called after the last tile of a [renderTiles] batch is drawn and before the tiles are handed
  /// out, past the last check of `isCancelled`.
  @visibleForTesting
  static Future<void> Function()? debugAfterLastTile;

  /// Budget for patches and membranes within one [renderRegions] request, in nominal bytes. Lower
  /// on phones and tablets. On Android, images take twice their nominal size.
  static int get batchPatchBudgetBytes => switch (defaultTargetPlatform) {
    TargetPlatform.android || TargetPlatform.iOS => 80 << 20,
    _ => 256 << 20,
  };

  /// Maximum size of a denoised region that is kept in the cache, in pixels.
  static const int kDenoisedCacheMaxPixels = 8 << 20;

  /// Whether coarse levels take their denoise from the full-size result (`_Run.denoiseMode`). Part
  /// of the base key.
  @visibleForTesting
  static bool debugDenoiseFromFull = true;

  /// Number of blocks denoised at full size.
  int debugFullDenoiseBlocks = 0;

  /// Number of denoised blocks halved from a finer level in the cache.
  int debugFinerDenoiseBlocks = 0;

  /// Block edge for uploads when coarser levels are computed from full-size pixels. A power of 2,
  /// by default [kSourceBlock].
  @visibleForTesting
  static int? debugSourceBlock;
  static int get sourceBlock => debugSourceBlock ?? kSourceBlock;

  /// Whether plans and key calculators are memoized on the document ([_DocDerived]).
  @visibleForTesting
  static bool debugDocMemo = true;

  /// Number of hits in that memo. Only increases.
  @visibleForTesting
  static int debugKeyerMemoHits = 0;
  @visibleForTesting
  static int debugPlanMemoHits = 0;

  /// Debug switches that change pixels, as part of the keys.
  static int get _debugSalt =>
      (debugWarpOutOfBounds ? 1 : 0) | (ditherNow ? 0 : 2) | (debugDitherLastPass ? 4 : 0);

  /// Returns the cache key of [source] reduced to a [width]×[height] layer
  /// ([CacheKind.sourceLevel]).
  static int _levelKey(CanonicalSource source, int width, int height) =>
      contentKey(['level', sourceKeyFor(source, width, height), width, height]);

  /// Returns the key of the content of [source] on a [width]×[height] canonical layer.
  ///
  /// Consists of the source identity and, for levels finer than [CanonicalSource.image], whether
  /// full-size pixels are available. When these arrive, only finer levels are recomputed.
  static int sourceKeyFor(CanonicalSource source, int width, int height) {
    final img = source.imageRect;
    if (img == null || (width <= img.width && height <= img.height)) return source.identity;
    return contentKey(['finer', source.identity, source.pixels != null]);
  }

  /// Whether full-size pixels would change the result of [req].
  ///
  /// True when the canonical layer is finer than the source image, or when the document or a
  /// snapshot it uses denoises. A RAW from the decode cache has no pixels at first; such a render
  /// makes it decode them at once (`ImageNotifier.requestFullSource`).
  static bool benefitsFromFullSource(DocRenderRequest req) {
    final img = req.source.imageRect;
    final k = req.outputLod;
    if (img == null || k == null || req.transient) return false;
    final doc = req.purpose.spec.document(req.document);
    final m = doc.chain.warpSourceLodFor(k);
    final frame = levelFrame(doc.source, m);
    if (frame.width > img.width || frame.height > img.height) return true;
    if (m < 1) return false;
    // Visited snapshots. The history brush uses only their canonical part, history restore also
    // their local adjustments, so the two are tracked separately.
    final retouched = <NodeId>{}, restored = <NodeId>{};
    bool denoises(EditDocument? d, DocTap tap) {
      if (d == null) return false;
      final nodes = DocGraphBuilder.build(d).nodesFor(tap);
      if (nodes.any((n) => n is DocDenoiseNode)) return true;
      for (final n in nodes) {
        if (n is HistoryApplyNode) {
          final id = n.snapshotId;
          if (restored.add(id) && denoises(d.snapshotDocumentWithLocals(id), DocTap.localsApplied)) return true;
        } else if (n is RetouchSegmentNode) {
          for (final s in n.strokes) {
            if (s.data case HistoryToolData(snapshotId: final id?)) {
              if (retouched.add(id) && denoises(d.snapshotDocument(id), DocTap.retouched)) return true;
            }
          }
        }
      }
      return false;
    }

    return denoises(doc, DocTap.full);
  }

  /// Computes the level one finer than the reduced image of [source] and stores it with
  /// [CachePriority.prefetch].
  ///
  /// A document that resamples reads this level for the fit-to-window preview, as do tiles around
  /// 50 % zoom. Computing it when idle avoids a delay at the first rotation.
  ///
  /// Returns whether the level was stored. It is not when there is no cache or no full-size pixels,
  /// when the finer level is the full size, when it is already cached, or when it does not fit.
  /// [isCancelled] is checked between blocks and throws [DocRenderCancelled].
  Future<bool> prewarmFinerLevel(CanonicalSource source, {bool Function()? isCancelled}) async {
    final cache = this.cache;
    final px = source.pixels;
    final image = source.imageRect;
    if (cache == null || px == null || image == null) return false;
    var m = 0;
    while (m < 16) {
      final s = pyramidLevelSize(px.width, px.height, m);
      if (s.width == image.width && s.height == image.height) break;
      if (s.width <= image.width && s.height <= image.height) return false; // Not a pyramid level
      m++;
    }
    if (m < 2 || m >= 16) return false;
    final size = pyramidLevelSize(px.width, px.height, m - 1);
    final key = _levelKey(source, size.width, size.height);
    if (cache.contains(CacheKind.sourceLevel, key)) return false;
    // Too large for one cache entry: it is read by region when needed (_Run._sourceOn).
    if (!cache.canHold(source.wide ? size.width * 2 : size.width, size.height)) return false;
    px.retain();
    try {
      final level = await pyramidLevelFromPixels(
        shaders,
        px,
        m - 1,
        block: sourceBlock,
        checkCancelled: () {
          if (isCancelled?.call() ?? false) throw const DocRenderCancelled();
        },
      );
      return cache.put(CacheKind.sourceLevel, key, level, priority: CachePriority.prefetch);
    } finally {
      px.release();
    }
  }

  /// Returns the output layer of [document] for [purpose] at [outputLod]. The tiles of
  /// [renderTiles] belong to it.
  static TileLayer outputLayer(EditDocument document, DocPurpose purpose, int outputLod) =>
      TileLayer.output(purpose.spec.document(document).chain.outputSize, outputLod);

  /// Returns the manifest without rendering.
  static DocManifest plan(
    EditDocument document,
    DocPurpose purpose, {
    NodeId? maskLocal,
    int? outputLod,
    ({int width, int height}) canonical = (width: 0, height: 0),
    int sourceIdentity = 0,
  }) {
    final spec = purpose.spec;
    final tap = _tapOf(spec, maskLocal);
    final graph = DocGraphBuilder.build(spec.document(document), maskLocal: tap.local);
    return DocManifest(
      purpose: purpose,
      graphFp: graph.fp,
      nodes: [for (final n in graph.nodesFor(tap)) DocManifestNode(n.id, n.kind, n.fp)],
      tap: tap,
      outputLod: outputLod,
      canonical: canonical,
      sourceIdentity: sourceIdentity,
    );
  }

  static DocTap _tapOf(DocPurposeSpec spec, NodeId? maskLocal) => switch (spec.tap) {
    DocTapKind.retouched => DocTap.retouched,
    DocTapKind.developed => DocTap.developed,
    DocTapKind.localsApplied => DocTap.localsApplied,
    DocTapKind.full => DocTap.full,
    DocTapKind.mask => DocTap.mask(
      maskLocal ?? (throw ArgumentError('maskView needs maskLocal')),
    ),
  };

  /// Renders the whole layer as one rectangle.
  Future<DocRenderResult> render(DocRenderRequest req) => _render(req, cache: cache);

  /// Renders [tiles] of the [outputLayer] and hands each to [onTile], which takes ownership of the
  /// image. Needs [DocPurposeSpec.tiles].
  ///
  /// [want] is asked first for every tile, with its content key, and returns false for tiles the
  /// caller already has. Cached tiles are handed out at once, the others are drawn in the given
  /// order. [cacheOnly] skips drawing.
  ///
  /// [together] is asked once afterwards. When it returns true, all drawn tiles are handed out
  /// after the last one, for callers that swap the batch in as a whole. This waits for the GPU only
  /// once; handing out tiles one by one waits for each.
  ///
  /// Tiles already handed out remain valid when [DocRenderRequest.isCancelled] stops the batch.
  Future<DocManifest> renderTiles(
    DocRenderRequest req,
    Iterable<TileId> tiles,
    void Function(TileId id, ui.Image image) onTile, {
    bool Function(TileId id, int key)? want,
    bool cacheOnly = false,
    bool Function()? together,
    TileBatchStats? stats,
  }) => _renderTiles(req, tiles, onTile, want: want, cacheOnly: cacheOnly, together: together, stats: stats);

  /// Renders those of [tiles] that are not cached and stores them without handing them out. Returns
  /// how many were rendered.
  ///
  /// [req] must have `prefetch: true`. Cached tiles are not touched, so they still count as not
  /// viewed. Does nothing without a cache. [stats] receives the counts and times.
  Future<int> prefetchTiles(DocRenderRequest req, Iterable<TileId> tiles, {TileBatchStats? stats}) async {
    assert(req.prefetch, 'a prefetch request needs prefetch: true');
    if (cache == null) return 0;
    var n = 0;
    await _renderTiles(req, tiles, (_, _) => n++, prefetchOnly: true, stats: stats);
    return n;
  }

  /// Uploads the part of the source that [outRect] reads and keeps it in the cache. [outRect] is in
  /// LOD pixels of the output layer.
  ///
  /// Only for sources with full-size pixels in memory, so that panning into the region needs no
  /// upload. Does nothing when the region is cached already, too large or unknown. Uploads small
  /// blocks ([_kPrewarmBlock]) and yields between them; blocks of an interrupted run are not kept.
  Future<void> prewarmSource(DocRenderRequest req, TileRect outRect) async {
    if (cache == null || !req.purpose.spec.tiles || req.source.pixels == null) return;
    final p = await _prepare(req, cache: cache);
    final run = p.run..yieldingBlock = _kPrewarmBlock;
    try {
      final r = outRect.intersect(TileLayer.output(run.chain.outputSize, p.k!).bounds);
      if (r.isEmpty) return;
      final need = run.keys.canonInput(r);
      if (need == null || need.area > kWarpInputMaxPixels || !run._canonFits(need)) return;
      final canon = TileRect(0, 0, p.canonFrame.width, p.canonFrame.height);
      final s = await run._sourceOn(need.intersect(canon));
      s.image.dispose();
    } finally {
      run.disposeAll();
    }
  }

  static const int _kPrewarmBlock = 1024;

  /// Prepares the intermediates of [tiles] that do not depend on develop: warp results, masks and
  /// snapshot pictures for history restore, with everything they need.
  ///
  /// Returns how many tiles were drawn, and the cache keys of their intermediates. The caller must
  /// keep these fresh with `TileCache.touch`, because they are not read until a slider is dragged.
  /// Does nothing without a cache.
  ///
  /// A slider drag renders tiles one level coarser (`ViewportRenderNotifier.dragCoarserTiles`), for
  /// which nothing is cached. With this, even its first step runs only the passes from develop on.
  /// [req] must be the request of the drag (`transient: true`), otherwise the keys differ.
  ///
  /// Entries are stored with normal priority; as transient ones they would be evicted first. Like a
  /// prefetch, the job is a guest (`_Run.guest`): it never evicts brush coverage and does not
  /// promote what it reads. The coverage it rasterizes for masks is not stored
  /// (`_Run.storeCoverage`), because it is large and the masks already contain it.
  Future<({int rendered, List<(CacheKind, int)> keys})> prewarmIntermediates(
    DocRenderRequest req,
    Iterable<TileId> tiles,
  ) async {
    if (cache == null || !req.purpose.spec.tiles) return (rendered: 0, keys: const <(CacheKind, int)>[]);
    final p = await _prepare(req, cache: cache, priority: CachePriority.normal);
    final run = p.run
      ..storeCoverage = false
      ..guest = true;
    try {
      final layer = TileLayer.output(run.chain.outputSize, p.k!);
      final hasWarp = p.nodes.any((n) => n is GeometryWarpNode);
      final todo = <TileRect>[];
      final keys = <(CacheKind, int)>[];
      // Snapshot pictures do not depend on the slider either: the cached region that contains the
      // needed range.
      List<int?> snapshotsOn(TileRect rect) => [
        for (final (layerKey, need) in run.snapshotNeeds(p.nodes, rect))
          cache!.regionKeyOf(CacheKind.snapshot, layerKey, need),
      ];
      for (final id in tiles) {
        final tile = layer.rectOf(id);
        final rect = run.withHalo(p.nodes, tile, layer.bounds);
        final mine = [
          if (hasWarp) (CacheKind.warped, run.keys.warpedKey(rect)),
          ...run.coverageKeysOn(p.nodes, p.tap, rect),
        ];
        keys.addAll(mine);
        final snaps = snapshotsOn(rect);
        if (mine.every((k) => cache!.contains(k.$1, k.$2)) && !snaps.contains(null)) {
          // Already prepared: mark as recently used, so that storing other tiles does not evict
          // them first.
          for (final k in [...mine, for (final s in snaps) (CacheKind.snapshot, s!)]) {
            if (k.$1 == CacheKind.snapshot) keys.add(k);
            cache!.touch(k.$1, k.$2);
          }
        } else {
          todo.add(tile);
        }
      }
      if (todo.isEmpty) return (rendered: 0, keys: keys);
      for (final batch in run.canonBatches(p.nodes, todo, (t) => t, layer.bounds)) {
        run.planRects(p.nodes, p.tap, batch, layer.bounds);
        await run.prepareCanonRegion(p.nodes, run.rectsNeedingCanon(p.nodes, batch, layer.bounds), layer.bounds);
        for (final tile in batch) {
          await run.step();
          (await run.renderRect(p.nodes, p.tap, tile, layer.bounds)).dispose();
          for (final s in snapshotsOn(run.withHalo(p.nodes, tile, layer.bounds))) {
            if (s != null) keys.add((CacheKind.snapshot, s));
          }
        }
        run.endBatch();
      }
      return (rendered: todo.length, keys: keys);
    } finally {
      run.disposeAll();
    }
  }

  /// Returns why the stroke that [apply] adds to [document] cannot have a live session, or null
  /// when it can.
  ///
  /// Such a stroke shows only its trace while painting, and [beginLive] throws [UnsupportedError]
  /// for it:
  /// - Strokes in a brush component with edge refinement, because the refined result also changes
  ///   around the painted area.
  /// - Retouch strokes in a document with such a component, because its coverage depends on the
  ///   guide image, which changes. For components with a color gate, the session decides per frame
  ///   ([LiveGateTouched]).
  static String? liveUnsupported(EditDocument document, LiveStrokeApply apply) {
    const probeId = NodeId('s_live_probe');
    final probe = Stroke(id: probeId, radius: 1, points: StrokePoints.fromVecs(const [Vec2(0, 0)]));
    return _liveUnsupportedIn(apply(document, probe), probeId);
  }

  /// [probed] is the document with the probe stroke [probeId] added at the end of its component or
  /// retouch layer.
  static String? _liveUnsupportedIn(EditDocument probed, NodeId probeId) {
    var refined = false;
    for (final l in probed.locals) {
      if (l.isPlaceholder) continue;
      for (final c in l.components) {
        if (c is! BrushComponent || c.strokes.isEmpty) continue;
        if (!DocGraphBuilder.refines(c)) continue;
        if (c.strokes.last.id == probeId) return 'a stroke in a component with edge refinement has no live session';
        if (c.enabled) refined = true;
      }
    }
    if (!refined) return null;
    for (final l in probed.retouch.layers.reversed) {
      if (l.isPlaceholder || l.strokes.isEmpty) continue;
      final last = l.strokes.last;
      if (last is RetouchStroke && last.id == probeId) return 'a retouch stroke has no live session in a document with edge refinement';
    }
    return null;
  }

  /// Returns the lineage of the coverage of [c] in the cache ([TileCache.markPainting],
  /// `putCoverage`).
  ///
  /// [snapshot] names the snapshot whose sub-document contains [c]. A component with the same id in
  /// the current document may have other strokes and gets its own lineage, as do components with a
  /// color gate.
  static int coverageLineage(BrushComponent c, {NodeId? snapshot}) => contentKey([
    'covLineage',
    c.id.value,
    if (snapshot != null) snapshot.value,
    if (DocGraphBuilder.gates(c)) 'gate',
  ]);

  /// Prepares the coverage of the brush components of [local] on the region that [tiles] read, and
  /// marks them as being painted, so that their coverage is evicted last.
  ///
  /// Call it when a local adjustment with a brush is selected: the first stroke then draws only
  /// itself. Does nothing without brush components or a cache.
  ///
  /// [holdSlot] is given while the brush tool points at [local], one slot each for the effect and
  /// the mask hint. The newest version of the region is then held outside the share limit of
  /// painted components ([TileCache.holdCoverage]).
  Future<void> prewarmCoverage(DocRenderRequest req, Iterable<TileId> tiles, NodeId local, {Object? holdSlot}) async {
    if (cache == null || !req.purpose.spec.tiles) return;
    final p = await _prepare(req, cache: cache);
    final run = p.run..settleStored = true;
    try {
      final brushes = [
        for (final n in p.nodes)
          if (n is CoverageWarpNode && n.local == local && n.component is BrushComponent) n.component as BrushComponent,
      ];
      if (brushes.isEmpty) return;
      final layer = TileLayer.output(run.chain.outputSize, p.k!);
      final whole = TileRect(0, 0, run._covBounds.width, run._covBounds.height);
      TileRect? region;
      for (final id in tiles) {
        final rect = run.withHalo(p.nodes, layer.rectOf(id), layer.bounds);
        final r = rect == layer.bounds ? null : run.keys.coverageInput(rect);
        if (r == null) {
          region = whole;
          break;
        }
        region = region == null ? r : region.expandToInclude(r);
      }
      if (region == null) return;
      if (region.area > kWarpInputMaxPixels || region.width > kWarpInputMaxEdge || region.height > kWarpInputMaxEdge) {
        region = whole;
      }
      // Marks them together; one by one, each would replace the previous.
      cache!.markPainting([for (final c in brushes) coverageLineage(c)]);
      final abs = region.shift(run._covBounds.left, run._covBounds.top);
      if (holdSlot != null) {
        cache!.holdCoverage(
          holdSlot,
          frameKey: contentKey(['covFrame', ...TileKeyer.frameKeyOf(run.canonFrame)]),
          rect: abs,
          lineages: [for (final c in brushes) coverageLineage(c)],
        );
      }
      for (final c in brushes) {
        await run.step();
        // Coverage of the previous stroke is still being stored, probably for this region. Wait for
        // it instead of drawing it twice.
        final storing = LiveSession._storing[this];
        if (storing != null) {
          await storing;
          await run.step();
        }
        final cov = await run._coverageOn(c, abs);
        cov.image.dispose();
      }
    } finally {
      run.disposeAll();
    }
  }

  /// Opens a [LiveSession], which renders each frame of a brush stroke while painting.
  ///
  /// [req] describes the document before the stroke, the purpose (viewport or `maskView`) and the
  /// output LOD, and needs [DocPurposeSpec.tiles]. [apply] adds the stroke to the document, the
  /// same function the commit uses. [targets] are the images on screen to draw on: the visible
  /// tiles or the whole layer.
  ///
  /// Prepares everything a stroke needs, so it can be called before pointer down: graph and keys
  /// with and without a probe stroke, the checkpoints of the targets and the committed coverage. A
  /// cancelled request throws [DocRenderCancelled] and leaves nothing behind. The session must end
  /// with [LiveSession.commit] or [LiveSession.cancel].
  ///
  /// [retouchReach], for heal, is how far the coverage rectangle may extend beyond the points, in C
  /// pixels (brush radius + `healHalo`). Checkpoints cover the targets expanded by it. An estimate
  /// that is too small costs one wait but does not change the result.
  Future<LiveSession> beginLive(
    DocRenderRequest req, {
    required LiveStrokeApply apply,
    required List<LiveTarget> targets,
    double retouchReach = 0,
  }) async {
    if (!req.purpose.spec.tiles) {
      throw ArgumentError('${req.purpose} cannot have a live session');
    }
    // A probe stroke shows which component the stroke goes to and whether the graph changes. Its
    // position does not matter.
    const probeId = NodeId('s_live_probe');
    final probe = Stroke(id: probeId, radius: 1, points: StrokePoints.fromVecs(const [Vec2(0, 0)]));
    final probed = apply(req.document, probe);
    final unsupported = _liveUnsupportedIn(probed, probeId);
    if (unsupported != null) throw UnsupportedError(unsupported);
    final base = await _prepare(_liveBaseRequest(req, probed, probeId), cache: cache);
    // All pixels of the session use the request properties of this moment. They are compared at
    // commit ([LiveSession.commit]).
    final props = base.run.pixelProps;
    _Prepared? live;
    final states = <_LiveTarget>[];
    _CovBase? baseCov;
    _LiveRetouch? retouch;
    _LiveGate? gate;
    try {
      // Properties that change pixels are passed on. Both states share the pinned source, so they
      // agree on whether full-size pixels are available. Spot heal searches its source after
      // pointer up and has nothing to show while painting. Such a stroke is not in the graph, so it
      // is recognized in the document.
      for (final s in probed.retouchStrokes) {
        if (s.id != probeId) continue;
        final rt = retouchRuntimeFor(s.toolId);
        if (rt != null && rt.hasMembranes && s.data is! OffsetToolData) {
          throw UnsupportedError('${rt.toolId} has no live session');
        }
      }
      live = await _prepare(
        DocRenderRequest(
          document: probed,
          purpose: req.purpose,
          source: base.run.source,
          outputLod: req.outputLod,
          maskLocal: req.maskLocal,
          canonicalFrame: req.canonicalFrame,
          debugOutputLod: req.debugOutputLod,
          isCancelled: req.isCancelled,
          transient: req.transient,
          pause: req.pause,
        ),
        cache: cache,
      );
      final lrun = live.run
        ..storeIntermediates = false
        ..deferPasses = true;
      CoverageWarpNode? liveNode;
      for (final n in live.nodes) {
        final c = n is CoverageWarpNode ? n.component : null;
        if (c is BrushComponent && c.strokes.any((s) => s.id == probeId)) liveNode = n as CoverageWarpNode;
      }
      lrun.liveLocal = liveNode?.local;
      final baseLocal = liveNode == null ? null : base.graph.doc.localById(liveNode.local);
      final baseAt = liveNode == null ? null : baseLocal?.componentById(liveNode.component.id);
      final baseComp = baseAt is BrushComponent ? baseAt : null;
      // Segment that contains the probe stroke. It is in the graph only when its layer is enabled
      // with opacity > 0 and the tool can render.
      RetouchSegmentNode? liveSeg;
      RetouchStroke? liveRetouch;
      if (liveNode == null) {
        for (final n in live.nodes) {
          if (n is! RetouchSegmentNode) continue;
          for (final s in n.strokes) {
            if (s.id == probeId) {
              liveSeg = n;
              liveRetouch = s;
            }
          }
        }
      }
      // Retouch strokes do not affect a mask view that reads no image (no luminance range).
      final retouches = liveSeg != null && LiveSession._needsWarped(live);
      final runtime = retouches ? retouchRuntimeFor(liveRetouch!.toolId) : null;
      if (runtime != null && runtime.hasMembranes && liveRetouch!.data is! OffsetToolData) {
        // Spot heal finds its source after pointer up. Heal knows its offset at pointer down and
        // recomputes the whole stroke on every update.
        throw UnsupportedError('${runtime.toolId} has no live session');
      }
      // A retouch stroke changes only canonical space. If the nodes from the warp on are the same,
      // the content on the targets can still serve as the base.
      final rebase = liveSeg != null
          ? retouches && !_liveSameSuffix(base, live)
          : !_liveSameStructure(base, live, liveNode?.local, liveNode?.component.id);
      final affects = liveNode != null || rebase || retouches;
      final layer = lrun._outputLayer;
      final brun = base.run;
      for (final lt in targets) {
        assert(!lt.rect.isEmpty && layer.contains(lt.rect), '${lt.rect} is outside the output layer $layer');
        final key = brun.keys.finalKey(base.tap, brun.withHalo(base.nodes, lt.rect, layer), lt.rect);
        final t = _LiveTarget(lt.rect, lrun.withHalo(live.nodes, lt.rect, layer), key);
        states.add(t);
        if (!affects) continue;
        final image = lt.image;
        if (!rebase && image != null && (lt.key == null || lt.key == key)) t.underlay = image.clone();
        // Take checkpoints from the cache only. The session computes missing ones in the background
        // ([LiveSession._prepare]).
        await LiveSession._pin(base, live, liveNode, t, cacheOnly: true, liveWarp: retouches);
        // Output-space coverage of the stroke's component before the stroke. At commit it is merged
        // with the stroke and stored under the committed key.
        if (liveNode != null) {
          if (baseComp == null || baseComp.strokes.isEmpty) {
            t.covKnown = true;
          } else {
            final hit = brun.checkpoints ? brun.fetch(CacheKind.mask, brun.keys.covOKey(baseComp, t.rectH)) : null;
            t.covUnder = hit;
            t.covKnown = hit != null || !brun.keys.brushTouches(baseComp, t.rectH);
          }
        }
      }
      // Committed coverage of the component, if it is cached. Rasterizing it here could take too
      // long: the stroke prepares a block around the tip instead, and the idle job prepares the
      // whole ([LiveSession._committedCoverageFor]).
      TileRect? region;
      if (liveNode != null && baseComp != null && baseComp.strokes.isNotEmpty && states.isNotEmpty) {
        region = LiveSession._coverageRegion(lrun, states, live.nodes) ?? lrun._covBounds;
        cache?.markPainting([coverageLineage(baseComp)]);
        baseCov = LiveSession._cachedCoverage(brun, baseComp, region);
      }
      // The component has a color gate: its guide image and reference level also come from the
      // cache only.
      final tolerance = liveNode == null ? null : lrun.keys.gateOf(liveNode.component as BrushComponent);
      if (tolerance != null && states.isNotEmpty) {
        // A whole-layer target that is redrawn as a whole reads the coverage of the whole frame.
        final whole = states.any((t) => t.rectH == layer);
        final read = whole ? null : region ?? LiveSession._coverageRegion(lrun, states, live.nodes);
        gate = _LiveGate(brun, tolerance, (read ?? lrun._covBounds).inflate(LiveSession._kReadMargin));
        // On a very wide photo that is visible as a whole, the stroke shows only its trace.
        if (!brun._canonFits(gate.region)) throw UnsupportedError('the guide image of the color gate does not fit in a texture');
        await gate.pinCached();
      }
      // Canonical checkpoints of a retouch stroke, also from the cache only.
      if (retouches && runtime != null && states.isNotEmpty) {
        retouch = _LiveRetouch.create(base, live, liveSeg.layer, liveRetouch!, runtime, states, reach: retouchReach)
          ..pinCached();
      }
      brun.heldBySession();
      lrun.heldBySession();
      return LiveSession._(
        this,
        req,
        apply,
        base,
        live,
        liveNode,
        baseComp,
        rebase,
        states,
        baseCov,
        region,
        props,
        retouch,
        gate,
        probed,
      );
    } catch (_) {
      retouch?.dispose();
      gate?.dispose();
      baseCov?.image.dispose();
      for (final t in states) {
        t.dispose();
      }
      base.run.disposeAll();
      live?.run.disposeAll();
      rethrow;
    }
  }

  /// Returns the request for the state before the stroke, normally [req].
  ///
  /// A mask view may ask for a local adjustment that has no mask before the stroke, because the
  /// stroke creates it. The state before is then [probed] without the probe stroke, an empty brush
  /// component whose mask is 0 everywhere, so the graph matches the one with the stroke. Keys at
  /// commit still use the real document, which [LiveSession] keeps in [req].
  static DocRenderRequest _liveBaseRequest(DocRenderRequest req, EditDocument probed, NodeId probeId) {
    final local = req.maskLocal;
    if (req.purpose.spec.tap != DocTapKind.mask || local == null) return req;
    final doc = req.purpose.spec.document(req.document);
    if (DocGraphBuilder.build(doc, maskLocal: local).maskEnd.containsKey(local)) return req;
    final empty = probed.updateLocal(
      local,
      (l) => l.copyWith(
        components: [
          for (final c in l.components)
            if (c is BrushComponent && c.strokes.any((s) => s.id == probeId))
              c.copyWith(strokes: [for (final s in c.strokes) if (s.id != probeId) s])
            else
              c,
        ],
      ),
    );
    return DocRenderRequest(
      document: empty,
      purpose: req.purpose,
      source: req.source,
      outputLod: req.outputLod,
      maskLocal: local,
      canonicalFrame: req.canonicalFrame,
      debugOutputLod: req.debugOutputLod,
      isCancelled: req.isCancelled,
      transient: req.transient,
      pause: req.pause,
    );
  }

  Future<DocManifest> _renderTiles(
    DocRenderRequest req,
    Iterable<TileId> tiles,
    void Function(TileId id, ui.Image image) onTile, {
    bool Function(TileId id, int key)? want,
    bool cacheOnly = false,
    bool prefetchOnly = false,
    bool Function()? together,
    TileBatchStats? stats,
  }) async {
    if (!req.purpose.spec.tiles) {
      throw ArgumentError('${req.purpose} cannot be rendered in tiles');
    }
    final p = await _prepare(req, cache: cache);
    final run = p.run;
    debugCoverageRegionsDrawn = 0;
    debugCoverageWholeFallbacks = 0;
    try {
      final layer = TileLayer.output(run.chain.outputSize, p.k!);
      final keyed = run.checkpoints || want != null;
      // The result of a mask view is the mask itself, stored under the mask key.
      final kind = p.tap.kind == DocTapKind.mask ? CacheKind.mask : CacheKind.finalTile;
      var count = 0;
      final wanted = <(TileId, TileRect, int?)>[];
      for (final id in tiles) {
        final rect = layer.rectOf(id);
        final key = keyed ? run.keys.finalKey(p.tap, run.withHalo(p.nodes, rect, layer.bounds), rect) : null;
        if (want != null && !want(id, key!)) {
          // The caller is showing this content: it and its sources are still in use.
          if (run.checkpoints) cache!.touch(kind, key, keep: run.priority);
          continue;
        }
        wanted.add((id, rect, key));
      }
      final todo = <(TileId, TileRect, int?)>[];
      for (final w in wanted) {
        if (prefetchOnly) {
          // Prefetch leaves cached tiles alone.
          if (!cache!.contains(kind, w.$3!)) todo.add(w);
          continue;
        }
        final hit = run.checkpoints ? cache!.get(kind, w.$3!, keep: run.priority) : null;
        if (hit != null) {
          count++;
          stats?.hits++;
          onTile(w.$1, hit);
        } else {
          todo.add(w);
        }
      }
      if (todo.isNotEmpty && !cacheOnly) {
        final clock = Stopwatch()..start();
        final pausedBefore = run.pausedUs;
        run.storeIntermediates = !prefetchOnly;
        final handing = <Future<void>>[];
        final held = <(TileId, ui.Image)>[];
        try {
          // The time includes the preparation, also for a batch that is cancelled during it
          // ([TileBatchStats.renderTime]).
          final batches = run.canonBatches(p.nodes, todo, (t) => t.$2, layer.bounds);
          bool? atEnd;
          drawing:
          for (final batch in batches) {
            final rects = [for (final t in batch) t.$2];
            if (!identical(batch, batches.first)) run.endBatch();
            run.planRects(p.nodes, p.tap, rects, layer.bounds);
            await run.prepareCanonRegion(p.nodes, run.rectsNeedingCanon(p.nodes, rects, layer.bounds), layer.bounds);
            debugLastCanonRegion = run._canonRect;
            // A tile is handed out when the GPU has finished it, so that its frame does not wait.
            // The loop goes on drawing the next one meanwhile. With [together], all are handed out
            // at the end.
            atEnd ??= !prefetchOnly && GpuPacer.enabled && (together?.call() ?? false);
            for (final (id, rect, key) in batch) {
              await run.step();
              // The tile outlives the render, so detach it from its inputs.
              final image = await detachImage(await run.renderRect(p.nodes, p.tap, rect, layer.bounds));
              if (run.checkpoints) {
                run.store(kind, key!, prefetchOnly ? image : image.clone(), at: rect);
                run.linkOutput(kind, key, p.nodes, p.tap, rect, layer.bounds);
              }
              count++;
              if (stats != null) {
                stats.rendered++;
                stats.lastTileTime = Duration(
                  microseconds: math.max(0, clock.elapsedMicroseconds - (run.pausedUs - pausedBefore)),
                );
                stats.firstTileTime ??= stats.lastTileTime;
              }
              if (prefetchOnly) {
                // Prefetch: the cache owns the image now, so only report it. When the cache refused
                // it, its share is full and drawing more is pointless.
                if (!cache!.contains(kind, key!)) break drawing;
                onTile(id, image);
              } else if (atEnd) {
                held.add((id, image));
              } else if (GpuPacer.enabled) {
                handing.add(GpuPacer.whenDone(image).then((_) => onTile(id, image)));
              } else {
                onTile(id, image);
              }
            }
          }
        } finally {
          final after = debugAfterLastTile;
          if (after != null) await after();
          // Tiles that are finished are handed out even after a cancellation or an error.
          if (held.isNotEmpty) {
            // When the last one is done, all before it are.
            await GpuPacer.whenDone(held.last.$2);
            for (final (id, image) in held) {
              onTile(id, image);
            }
          }
          if (handing.isNotEmpty) await Future.wait(handing);
          stats?.renderTime = Duration(microseconds: math.max(0, clock.elapsedMicroseconds - (run.pausedUs - pausedBefore)));
        }
      }
      return DocManifest(
        purpose: req.purpose,
        graphFp: p.graph.fp,
        nodes: [for (final n in p.nodes) DocManifestNode(n.id, n.kind, n.fp)],
        tap: p.tap,
        outputLod: p.k,
        canonical: (width: p.canonFrame.width, height: p.canonFrame.height),
        sourceIdentity: req.source.identity,
        region: 'tiles:$count/${layer.tiles.length}',
      );
    } finally {
      run.disposeAll();
    }
  }

  /// Returns the content keys of [tiles] for [req] without rendering. Equal keys mean equal pixels.
  Future<Map<TileId, int>> tileKeys(DocRenderRequest req, Iterable<TileId> tiles) async {
    final p = await _prepare(req, cache: cache);
    try {
      final layer = TileLayer.output(p.run.chain.outputSize, p.k!);
      return {
        for (final id in tiles)
          id: p.run.keys.finalKey(p.tap, p.run.withHalo(p.nodes, layer.rectOf(id), layer.bounds), layer.rectOf(id)),
      };
    } finally {
      p.run.disposeAll();
    }
  }

  /// Renders [batches] of output-layer rectangles, which need not align with tiles, and awaits
  /// [onRect] for each. The image is disposed after [onRect] returns. Needs [DocPurposeSpec.tiles].
  ///
  /// Used by export: only one batch of intermediates exists at a time. The result is bit-identical
  /// to a whole-layer render, however the rectangles are split and batched. Each batch computes
  /// only the canonical region it reads ([_Run.prepareCanonRegion]) and rasterizes brush coverage
  /// once ([_Run.planRects]). Only retouch patches and heal membranes are kept between batches,
  /// within a budget, until the request ends.
  ///
  /// [DocRenderRequest.isCancelled] is checked between nodes. An error in any rectangle fails the
  /// request.
  Future<DocManifest> renderRegions(
    DocRenderRequest req,
    Iterable<List<TileRect>> batches,
    Future<void> Function(TileRect rect, ui.Image image) onRect,
  ) async {
    if (!req.purpose.spec.tiles) {
      throw ArgumentError('${req.purpose} cannot be rendered in regions');
    }
    // Cache of this request, for patches and membranes only. It ignores the available memory, which
    // the export checks itself.
    final local = TileCache(budgetBytes: batchPatchBudgetBytes, availableMemory: () => null);
    final p = await _prepare(req, cache: local, batched: true);
    final run = p.run;
    try {
      final layer = TileLayer.output(run.chain.outputSize, p.k!).bounds;
      var count = 0;
      for (final batch in batches) {
        await run.step();
        assert(batch.every((r) => !r.isEmpty && layer.contains(r)), '$batch is outside the output layer $layer');
        run.planRects(p.nodes, p.tap, batch, layer);
        await run.prepareCanonRegion(p.nodes, batch, layer);
        for (final rect in batch) {
          await run.step();
          // Detach the image to cut the chain of this block. A failed rasterization throws here.
          final image = await detachImage(await run.renderRect(p.nodes, p.tap, rect, layer));
          try {
            await onRect(rect, image);
          } finally {
            image.dispose();
          }
          count++;
        }
        run.endBatch();
      }
      return DocManifest(
        purpose: req.purpose,
        graphFp: p.graph.fp,
        nodes: [for (final n in p.nodes) DocManifestNode(n.id, n.kind, n.fp)],
        tap: p.tap,
        outputLod: p.k,
        canonical: (width: p.canonFrame.width, height: p.canonFrame.height),
        sourceIdentity: req.source.identity,
        region: 'rects:$count',
      );
    } finally {
      run.disposeAll();
      local.clear();
    }
  }

  /// Renders the whole layer.
  ///
  /// [cache] is null for the spot heal search, which draws its frame only once. [priority] is that
  /// of the stored entries, by default derived from [req]; snapshot sub-renders use their parent's.
  Future<DocRenderResult> _render(
    DocRenderRequest req, {
    required TileCache? cache,
    CachePriority? priority,
  }) async {
    final p = await _prepare(req, cache: cache, priority: priority);
    final run = p.run;
    try {
      // Taps in output space are stored by content key. The tap in canonical space is the retouched
      // checkpoint, handled in prepareCanon.
      int? key;
      TileRect? layer;
      DocRenderResult result(ui.Image image) => DocRenderResult(
        image: image,
        manifest: DocManifest(
          purpose: req.purpose,
          graphFp: p.graph.fp,
          nodes: [for (final n in p.nodes) DocManifestNode(n.id, n.kind, n.fp)],
          tap: p.tap,
          outputLod: p.k,
          canonical: (width: p.canonFrame.width, height: p.canonFrame.height),
          sourceIdentity: req.source.identity,
        ),
        space: req.purpose.spec.space,
        canonicalFrame: p.tap.canonical ? p.canonFrame : null,
        contentKey: key,
      );

      // The result of a mask view is the mask itself, stored under the mask key.
      final kind = p.tap.kind == DocTapKind.mask ? CacheKind.mask : CacheKind.finalTile;
      if (run.checkpoints && !p.tap.canonical) {
        layer = run._outputLayer;
        key = run.keys.finalKey(p.tap, layer, layer);
        final hit = cache!.get(kind, key, keep: run.priority);
        if (hit != null) return result(hit);
      }
      var out = await run.execute(p.nodes, p.tap);
      // The guides of smart select and subject are read as 8 bits. A snapshot goes back into the
      // graph and stays wide.
      if (run.wide && p.tap.canonical && req.purpose != DocPurpose.historySnapshot) {
        final wide = out;
        out = await narrowImage(shaders, wide);
        wide.dispose();
      }
      // Detach the result from its chain; a failed rasterization throws here instead of returning a
      // black image. Also wait until the GPU has finished it.
      final image = await GpuPacer.settled(await detachImage(out));
      if (key != null) {
        run.store(kind, key, image.clone(), at: layer);
        run.linkOutput(kind, key, p.nodes, p.tap, layer!, layer);
      }
      return result(image);
    } finally {
      run.disposeAll();
    }
  }

  /// Prepares a render for all entry points: document, graph, shaders, LOD and canonical layer.
  ///
  /// [batched] is set by [renderRegions], whose [cache] holds only patches and membranes.
  Future<_Prepared> _prepare(
    DocRenderRequest req, {
    required TileCache? cache,
    bool batched = false,
    CachePriority? priority,
  }) async {
    final spec = req.purpose.spec;
    assert(
      req.source.info.sameGrid(req.document.source),
      'source grid ${req.source.info} does not match the document grid ${req.document.source}',
    );
    // Read once whether full-size pixels are available and use this answer for the whole request
    // ([CanonicalSource.pinned]). They may come or go during the awaits below.
    final source = req.source.pinned();
    // A wide-range photo releases its image and pixels together, so the photo was switched in
    // between.
    if (source.wide && source.pixels == null) throw const DocRenderCancelled();
    // Hold the full-size pixels from here on, in case the caller switches the source. [_Run] holds
    // them itself until disposeAll.
    final early = source.pixels?..retain();
    final EditDocument doc;
    final _Prepared p;
    try {
      // Spot heals without a source are not in the graph (`RetouchToolRuntime.canRender`). They
      // appear once their source has been found and written to the document.
      doc = spec.document(req.document);
      p = _plan(req, doc, source: source, cache: cache, batched: batched, priority: priority);
    } finally {
      early?.release();
    }

    // Check the shaders of all nodes first, including the sub-graphs of snapshots. A missing one
    // fails the render; no pass is skipped.
    final trace = DocRenderExecutor.debugSubRunsTrace != null;
    final t0 = trace ? Timeline.now : 0;
    final subs = p.run.snapshotGraphs();
    final missing = shaders.missing({...p.graph.shadersFor(p.tap), for (final g in subs.values) ...g.shaders});
    if (missing.isNotEmpty) {
      p.run.disposeAll();
      throw ShaderNotReady(missing);
    }
    var syncUs = trace ? Timeline.now - t0 : 0;
    try {
      if (source.wide) await shaders.loadWide();
      // Load develop textures first: the load serials of LUTs are part of the keys.
      final develop = p.nodes.whereType<DocDevelopNode>().firstOrNull;
      if (develop != null) await p.run._developAssets(develop.params);
      final t1 = trace ? Timeline.now : 0;
      // A snapshot with LUTs needs their serials for its keys, so create its sub-run now.
      for (final e in subs.entries.toList()) {
        final d = e.value.develop;
        if (d == null || !e.value.usesLut) continue;
        final ts = trace ? Timeline.now : 0;
        final assets = p.run.subRun(e.key)._developAssets(d.params);
        if (trace) syncUs += Timeline.now - ts;
        await assets;
      }
      if (trace && subs.isNotEmpty) p.run._subPrepUs = (syncUs, syncUs + Timeline.now - t1);
    } catch (_) {
      p.run.disposeAll();
      rethrow;
    }
    return p;
  }

  /// Does the part of [_prepare] that does not touch the GPU: builds the graph and the run, and
  /// chooses the LOD and canonical layer.
  ///
  /// [doc] is the document that this purpose renders. [source] is the pinned source of [_prepare];
  /// without it, it is pinned here.
  _Prepared _plan(
    DocRenderRequest req,
    EditDocument doc, {
    required TileCache? cache,
    CanonicalSource? source,
    bool batched = false,
    CachePriority? priority,
  }) {
    final spec = req.purpose.spec;
    final tap = _tapOf(spec, req.maskLocal);
    final graph = DocGraphBuilder.build(doc, maskLocal: tap.local);
    final nodes = graph.nodesFor(tap);
    final chain = doc.chain;
    int? k;
    RasterFrame canonFrame;
    if (tap.canonical) {
      canonFrame = switch (spec.lod) {
        CanonMaxEdge(:final maxEdge) => _fitFrame(doc.source, maxEdge),
        CanonByCaller() =>
          req.canonicalFrame ?? (throw ArgumentError('${req.purpose} needs canonicalFrame')),
        _ => throw StateError('${req.purpose}: a tap in canonical space needs a canonical LOD rule'),
      };
    } else {
      k = req.debugOutputLod ?? _outputLod(spec.lod, chain, req);
      canonFrame = levelFrame(doc.source, chain.warpSourceLodFor(k));
    }

    // The warp supersamples 2×2 within the output footprint when it reads one level finer than
    // canonicalLodFor.
    final supersample = k != null && chain.warpSourceLodFor(k) < chain.canonicalLodFor(k);
    final run = _Run(
      this,
      doc,
      chain,
      source ?? req.source.pinned(),
      canonFrame,
      k ?? 0,
      supersample,
      nodes,
      cache: cache,
      batched: batched,
      priority:
          priority ??
          (req.transient ? CachePriority.transient : (req.prefetch ? CachePriority.prefetch : CachePriority.normal)),
      transient: req.transient,
      exporting: req.purpose == DocPurpose.export,
      cancelled: req.isCancelled,
      pause: req.pause,
      // Nodes of the whole graph, not only up to the tap: develop must give the same bits for the
      // mask and developed taps as for the effect.
      applyNodes: _Run.localChainOf(graph.nodes),
      tap: tap,
    )..yieldAtSteps = req.prefetch || req.yielding;
    return _Prepared(graph, tap, nodes, k, canonFrame, run);
  }

  /// Returns the content keys of the cache entries for [req], without rendering. For tests.
  ///
  /// - `final:<tile>`: the final result; the only key for a tap in canonical space.
  /// - `warped:<tile>`: the image after the warp.
  /// - `mask:<local>:<tile>`: the mask content of a local adjustment.
  /// - `covO:<local>:<component>:<tile>`: output-space coverage of a textured component, only where
  ///   the adjustment runs.
  /// - `snap:<local>:<tile>`: the snapshot picture that history restore reads, only where needed.
  /// - `snapLayer:<local>`: that picture on the whole layer, the key of its stored regions.
  /// [tiles] defaults to all tiles of the layer. Spot heals without a source are left out and LUT
  /// serials count as 0.
  @visibleForTesting
  Map<String, int> debugKeys(DocRenderRequest req, {Iterable<TileId>? tiles}) {
    final p = _plan(req, req.purpose.spec.document(req.document), cache: null);
    final run = p.run;
    try {
      if (p.tap.canonical) return {'final': run.keys.finalKey(p.tap, run._outputLayer, run._outputLayer)};
      final layer = TileLayer.output(run.chain.outputSize, p.k!);
      final out = <String, int>{};
      for (final id in tiles ?? layer.tiles) {
        final tile = layer.rectOf(id);
        final rect = run.withHalo(p.nodes, tile, layer.bounds);
        out['final:$id'] = run.keys.finalKey(p.tap, rect, tile);
        if (p.nodes.any((n) => n is GeometryWarpNode)) out['warped:$id'] = run.keys.warpedKey(rect);
        for (final n in p.nodes) {
          if (n is MaskComposeNode) out['mask:${n.local.id.value}:$id'] = run.keys.maskKey(n, rect);
          if (n is CoverageWarpNode && (p.tap.kind == DocTapKind.mask || !run.maskIsZeroOn(n.local, rect))) {
            out['covO:${n.local.value}:${n.component.id.value}:$id'] = run.keys.covOKey(n.component, rect);
          }
          if (n is HistoryApplyNode && run._snapshotIds.contains(n.snapshotId) && !run.maskIsZeroOn(n.local.id, rect)) {
            out['snap:${n.local.id.value}:$id'] = run.keys.snapshotKey(n.snapshotId, rect);
            out['snapLayer:${n.local.id.value}'] = run.keys.snapshotLayerKey(n.snapshotId);
          }
        }
      }
      return out;
    } finally {
      run.disposeAll();
    }
  }

  static int _outputLod(DocLodRule rule, GeometryChain chain, DocRenderRequest req) {
    switch (rule) {
      case OutLodFull():
        assert(req.outputLod == null, 'the LOD of ${req.purpose} comes from the purpose table');
        return 0;
      case OutLodByCaller():
        return req.outputLod ?? (throw ArgumentError('${req.purpose} needs an output LOD from the caller'));
      case OutLodCoarsest(:final minEdge):
        final out = chain.outputSize;
        var k = 0;
        while (true) {
          final s = math.pow(2, k + 1).toDouble();
          final edge = math.max((out.width / s).ceil(), (out.height / s).ceil());
          if (edge < minEdge) return k;
          k++;
        }
      case CanonMaxEdge() || CanonByCaller():
        throw StateError('${req.purpose}: a tap in output space cannot use a canonical LOD rule');
    }
  }

  /// Returns the frame of canonical level [m]: `n_w × n_h` pixels, n = ceil(side / 2^m), covering
  /// `[0, n_w · 2^m] × [0, n_h · 2^m]`.
  ///
  /// One pixel is exactly 2^m source pixels, because levels are built by averaging 2×2 blocks. When
  /// a side is not a multiple of 2^m, the frame extends less than one pixel beyond the source. A
  /// frame of `[0, W] × [0, H]` would shift strokes and masks against the image.
  static RasterFrame levelFrame(SourceInfo src, int m) {
    final s = 1 << m;
    final w = math.max(1, (src.width + s - 1) ~/ s), h = math.max(1, (src.height + s - 1) ~/ s);
    return RasterFrame.covering((w * s).toDouble(), (h * s).toDouble(), w, h);
  }

  static RasterFrame _fitFrame(SourceInfo src, int maxEdge) {
    final longest = math.max(src.width, src.height);
    final s = longest > maxEdge ? maxEdge / longest : 1.0;
    return RasterFrame.covering(
      src.width.toDouble(),
      src.height.toDouble(),
      math.max(1, (src.width * s).round()),
      math.max(1, (src.height * s).round()),
    );
  }

  // ---- Spot heal source search (resolveOnCommit) ----

  /// Whether [searchSpotHealOffset] runs in isolates. Widget tests turn it off, because their fake
  /// clock never gets an isolate's result; the outcome is the same.
  static bool spotScoreInIsolate = true;

  /// Number of scoring workers. Null chooses by the number of cores ([spotScoreWorkersFor]). Does
  /// not change the result.
  static int? spotScoreWorkers;

  static int get _spotWorkersNow => spotScoreWorkers ?? spotScoreWorkersFor(Platform.numberOfProcessors);

  /// Times in ms and sizes of the last few searches.
  @visibleForTesting
  static final debugSpotSearches = <Map<String, Object?>>[];

  /// Returns the frame in which the source of [s] is searched.
  ///
  /// Depends only on the stroke radius and the source size, so every purpose and LOD finds the same
  /// offset. Full size up to a radius of 8 C pixels; larger strokes are reduced to that radius,
  /// down to a long edge of 640.
  static RasterFrame spotSearchFrame(SourceInfo src, Stroke s) {
    final r = math.max(s.radius, 1.0);
    final scale = math.min(1.0, math.max(8 / r, 640 / math.max(src.width, src.height)));
    return RasterFrame.covering(
      src.width.toDouble(),
      src.height.toDouble(),
      math.max(1, (src.width * scale).round()),
      math.max(1, (src.height * scale).round()),
    );
  }

  /// Returns the stroke [strokeId] and the document to search its source in: earlier layers and
  /// earlier strokes of its layer, taken as opaque, without local adjustments. Null when the stroke
  /// is not in [doc].
  static ({EditDocument below, RetouchStroke stroke})? spotSearchInput(EditDocument doc, NodeId strokeId) {
    final layers = doc.retouch.layers;
    for (var li = 0; li < layers.length; li++) {
      final layer = layers[li];
      if (layer.isPlaceholder) continue;
      for (var si = 0; si < layer.strokes.length; si++) {
        final item = layer.strokes[si];
        if (item is! RetouchStroke || item.id != strokeId) continue;
        final below = doc.copyWith(
          retouch: RetouchStack(
            layers: [
              ...layers.take(li),
              layer.copyWith(strokes: layer.strokes.take(si).toList(), opacity: 1),
            ],
          ),
          locals: const [],
        );
        return (below: below, stroke: item);
      }
    }
    return null;
  }

  /// Receives the pixels read back for each search, the frame, and their rectangle in it, before
  /// scoring.
  @visibleForTesting
  static void Function(Uint8List rgba, RasterFrame frame, TileRect window)? debugSpotInput;

  /// Forces the search to render the whole layer (true) or a region (false). Null decides with
  /// [_Run.spotSearchWholeLayer].
  @visibleForTesting
  static bool? debugSpotWholeLayer;

  /// Searches the source of the spot heal stroke [strokeId] in [doc] and returns its sampling
  /// offset in C pixels.
  ///
  /// Returns null when there is no suitable candidate or no such stroke. Throws
  /// [DocRenderCancelled] when [isCancelled] returns true.
  ///
  /// Searches the retouched image below the stroke ([spotSearchInput]) and renders only the window
  /// that the search reads ([spotHealSearchWindow]). When most retouch units of the frame would
  /// become patches, it renders the whole layer instead ([_Run.spotSearchWholeLayer]). The result
  /// is the same either way. Uses the cache of this executor and yields at its checkpoints
  /// ([pause]). Scoring runs in isolates ([spotScoreInIsolate]).
  Future<Vec2?> searchSpotHeal(
    EditDocument doc,
    NodeId strokeId,
    CanonicalSource source, {
    bool Function()? isCancelled,
    Future<void>? Function()? pause,
  }) async {
    final input = spotSearchInput(doc, strokeId);
    if (input == null) return null;
    final (:below, stroke: s) = input;
    final frame = spotSearchFrame(doc.source, s.stroke);
    final window = spotHealSearchWindow(frame, s.stroke);
    if (window == null) return null;
    final sw = Stopwatch()..start();
    final t0 = Timeline.now;
    final levelKey = _levelKey(source, frame.width, frame.height);
    final levelCachedBefore = cache?.contains(CacheKind.sourceLevel, levelKey);
    final patches0 = debugPatchesComputed;
    final p = await _prepare(
      cache: cache,
      DocRenderRequest(
        document: below,
        purpose: DocPurpose.historySnapshot,
        source: source,
        canonicalFrame: frame,
        isCancelled: isCancelled,
        pause: pause,
      ),
    );
    final Uint8List rgba;
    int renderMs, sourceMs = 0;
    var whole = false;
    try {
      final run = p.run..yieldingBlock = sourceBlock;
      await run.step();
      whole = debugSpotWholeLayer ?? run.spotSearchWholeLayer(window);
      final ({ui.Image image, TileRect rect}) region;
      if (whole) {
        // The window is the whole frame: one pass per segment instead of one patch per unit.
        await run.prepareCanon(p.nodes);
        region = (image: run._canon!, rect: TileRect(0, 0, frame.width, frame.height));
        run._canon = null;
      } else {
        _ran(DocNodeKind.source);
        region = await run._canonRegionOf(run.doc, p.nodes, window);
      }
      ui.Image img = region.image;
      try {
        if (region.rect != window) {
          final cut = await cropRegion(img, region.rect, window);
          img.dispose();
          img = cut;
        }
        renderMs = sw.elapsedMilliseconds;
        sourceMs = run.debugSourceUs ~/ 1000;
        if (run.wide) {
          final narrow = await narrowImage(shaders, img);
          img.dispose();
          img = narrow;
        }
        final bd = await img.toByteData(format: ui.ImageByteFormat.rawRgba);
        rgba = bd!.buffer.asUint8List(bd.offsetInBytes, bd.lengthInBytes);
      } finally {
        img.dispose();
      }
    } finally {
      p.run.disposeAll();
    }
    final readMs = sw.elapsedMilliseconds;
    if (isCancelled?.call() ?? false) throw const DocRenderCancelled();
    final stroke = s.stroke;
    debugSpotInput?.call(rgba, frame, window);
    final scored = spotScoreInIsolate
        ? await _scoreInIsolate(rgba, frame, stroke, window, _spotWorkersNow)
        : spotHealScore(rgba: rgba, frame: frame, stroke: stroke, window: window);
    final offset = scored.offset;
    debugSpotSearches.add({
      't0Us': t0,
      't1Us': Timeline.now,
      'frameW': frame.width,
      'frameH': frame.height,
      'windowW': window.width,
      'windowH': window.height,
      'radius': double.parse(stroke.radius.toStringAsFixed(2)),
      'points': stroke.points.length,
      'strokesBelow': below.retouchStrokes.length,
      // Whether the whole layer was rendered.
      'wholeLayer': whole,
      'renderMs': renderMs,
      // Time for the source level (upload, reduce, scale). The rest is plan, keys, retouch patches
      // and denoise.
      'sourceMs': sourceMs,
      'patchesComputed': debugPatchesComputed - patches0,
      // Whether the whole source level fits in a cache entry, and whether it was cached before and
      // after the search.
      'levelFits': cache?.canHold(frame.width, frame.height),
      'levelCachedBefore': levelCachedBefore,
      'levelCachedAfter': cache?.contains(CacheKind.sourceLevel, levelKey),
      'cacheBudgetMB': cache == null ? null : cache!.budgetBytes >> 20,
      'readbackMs': readMs - renderMs,
      'scoreMs': sw.elapsedMilliseconds - readMs,
      for (final e in scored.stats.entries) 'score_${e.key}': e.value,
      'found': offset != null,
    });
    if (debugSpotSearches.length > 32) debugSpotSearches.removeAt(0);
    return offset;
  }

  /// Scores in isolates ([spotHealScoreInIsolates]). A static function, so that the closure does
  /// not capture images or the run of its caller.
  static Future<SpotHealScore> _scoreInIsolate(Uint8List rgba, RasterFrame frame, Stroke stroke, TileRect window, int workers) =>
      spotHealScoreInIsolates(rgba: rgba, frame: frame, stroke: stroke, window: window, workers: workers);

  /// Searches the source of every spot heal in [doc] that has none, one after the other.
  ///
  /// First the strokes of the current retouch layers in document order, then those that exist only
  /// in history snapshots ([SpotHealEdits.pendingSpotHeals]), which are searched on the content of
  /// their snapshot. Each search sees the results before it ([searchSpotHeal]). A result is written
  /// to every occurrence of the stroke, and an occurrence that already has a source provides it.
  /// Strokes without a suitable source stay pending.
  ///
  /// Renders do not call this: they skip pending strokes. In the UI, `SpotHealResolver` searches
  /// them one by one; export calls this before rendering.
  Future<SpotHealResolution> resolvePendingSpotHeals(
    EditDocument doc,
    CanonicalSource source, {
    bool Function()? isCancelled,
    Future<void>? Function()? pause,
  }) async {
    var out = doc;
    final notFound = <NodeId>[];
    for (final id in doc.pendingSpotHeals) {
      final known = out.spotHealOffsetOf(id);
      if (known != null) {
        out = out.withSpotHealOffset(id, known);
        continue;
      }
      final target = out.spotHealSearchDocument(id);
      if (target == null) continue;
      final offset = await searchSpotHeal(target, id, source, isCancelled: isCancelled, pause: pause);
      if (offset == null) {
        notFound.add(id);
        continue;
      }
      out = out.withSpotHealOffset(id, offset);
    }
    return SpotHealResolution(out, notFound);
  }
}

/// Result of [DocRenderExecutor.resolvePendingSpotHeals].
class SpotHealResolution {
  /// The document with all sources that were found. The other strokes are still pending.
  final EditDocument document;

  /// Strokes without a suitable source.
  final List<NodeId> notFound;

  const SpotHealResolution(this.document, this.notFound);
}

/// Result of [DocRenderExecutor._prepare].
class _Prepared {
  final DocGraph graph;
  final DocTap tap;
  final List<DocNode> nodes;

  /// Output LOD, or null for a tap in canonical space.
  final int? k;
  final RasterFrame canonFrame;
  final _Run run;

  const _Prepared(this.graph, this.tap, this.nodes, this.k, this.canonFrame, this.run);
}

/// Textures of the develop pass (LUTs, curve table), prepared once per render and shared by its
/// tiles.
class _DevelopAssets {
  final ui.Image? lutA;
  final int lutSizeA;
  final ui.Image? lutB;
  final int lutSizeB;
  final ui.Image? curve;

  /// Load serials of the LUTs for the cache keys, or 0 when not loaded.
  final int lutSerialA, lutSerialB;

  const _DevelopAssets(
    this.lutA,
    this.lutSizeA,
    this.lutB,
    this.lutSizeB,
    this.curve, {
    this.lutSerialA = 0,
    this.lutSerialB = 0,
  });

  void dispose() {
    lutA?.dispose();
    lutB?.dispose();
    curve?.dispose();
  }
}

/// Checkpoints of an output rectangle, taken from the cache before drawing. This pins them for the
/// render.
class _RectCheckpoints {
  /// Image after the warp, or null on a miss.
  ui.Image? warped;

  /// Output-space coverage of the components that hit.
  final covO = <CoverageWarpNode, ui.Image>{};

  void dispose() {
    warped?.dispose();
    warped = null;
    for (final img in covO.values) {
      img.dispose();
    }
    covO.clear();
  }
}

/// The parts of a snapshot's sub-graph for history restore that do not depend on a render: nodes up
/// to the local adjustments, their effect nodes, shaders, denoise and develop nodes, whether a
/// brush component has a color gate, and the snapshots referenced inside.
final class _SnapshotGraph {
  final List<DocNode> nodes;
  final List<DocNode> applyNodes;
  final Set<ShaderId> shaders;
  final DocDenoiseNode? denoise;
  final DocDevelopNode? develop;
  final bool gated;
  final Set<NodeId> snapshotIds;

  _SnapshotGraph._(this.nodes, this.applyNodes, this.shaders, this.denoise, this.develop, this.gated, this.snapshotIds);

  factory _SnapshotGraph.of(EditDocument sub) {
    final graph = DocGraphBuilder.build(sub);
    final nodes = graph.nodesFor(DocTap.localsApplied);
    return _SnapshotGraph._(
      nodes,
      _Run.localChainOf(graph.nodes),
      graph.shadersFor(DocTap.localsApplied),
      nodes.sublist(0, _Run._retouchPrefix(nodes)).whereType<DocDenoiseNode>().firstOrNull,
      nodes.whereType<DocDevelopNode>().firstOrNull,
      _Run._gatedIn(nodes),
      {
        for (final n in nodes)
          if (n is HistoryApplyNode) n.snapshotId,
      },
    );
  }

  /// Whether develop of the snapshot uses a LUT file, whose load serial is part of the keys.
  bool get usesLut {
    final p = develop?.params;
    return p != null && (p.lutNameA.isNotEmpty || p.lutNameB.isNotEmpty);
  }
}

/// Auto Mask reference colors of a stroke (`strokeRefColors`), memoized on the stroke by
/// `TileKeyer.refKey`. Keeps the last few.
abstract final class _StrokeRefs {
  static const _kEach = 4;
  static final _memo = Expando<List<(int, Uint8List)>>('autoMaskRefs');

  static Uint8List? find(Stroke s, int key) {
    for (final (k, refs) in _memo[s] ?? const <(int, Uint8List)>[]) {
      if (k == key) return refs;
    }
    return null;
  }

  static void put(Stroke s, int key, Uint8List refs) {
    final m = _memo[s] ??= [];
    if (m.length == _kEach) m.removeAt(0);
    m.add((key, refs));
  }
}

/// Results derived from an immutable document: key calculators are memoized on the document,
/// retouch plans on its retouch layers.
///
/// They depend only on that object and the values passed when asking, never on the state of a
/// render. Only the most recently used objects keep theirs, because history keeps every document
/// alive.
final class _DocDerived {
  static final _memo = Expando<_DocDerived>('docDerived');
  static final _recent = <_DocDerived>[];
  static const _kDocs = 12, _kEach = 12;

  static _DocDerived of(Object owner) {
    final d = _memo[owner] ??= _DocDerived();
    if (_recent.isEmpty || !identical(_recent.last, d)) {
      _recent
        ..remove(d)
        ..add(d);
      if (_recent.length > _kDocs) _recent.removeAt(0)._clear();
    }
    return d;
  }

  final _plans = <Object, RetouchPlan>{};
  final _keyers = <Object, TileKeyer>{};
  final _graphs = <Object, _SnapshotGraph>{};

  void _clear() {
    _plans.clear();
    _keyers.clear();
    _graphs.clear();
  }

  static T? _take<T>(Map<Object, T> m, Object sig) {
    final hit = m.remove(sig);
    if (hit != null) m[sig] = hit;
    return hit;
  }

  static void _put<T>(Map<Object, T> m, Object sig, T v) {
    m[sig] = v;
    if (m.length > _kEach) m.remove(m.keys.first);
  }

  RetouchPlan plan(Object sig, RetouchPlan Function() build) {
    final hit = _take(_plans, sig);
    if (hit != null) {
      DocRenderExecutor.debugPlanMemoHits++;
      assert(_samePlan(hit, build()), 'memoized retouch plan differs from a new one ($sig)');
      return hit;
    }
    final v = build();
    _put(_plans, sig, v);
    return v;
  }

  /// Returns the sub-graph of a snapshot. [sig] covers everything it depends on besides the
  /// document.
  _SnapshotGraph snapshotGraph(Object sig, _SnapshotGraph Function() build) {
    final hit = _take(_graphs, sig);
    if (hit != null) return hit;
    final v = build();
    _put(_graphs, sig, v);
    return v;
  }

  /// Returns the memoized key calculator, or null without creating one.
  TileKeyer? peekKeyer(Object sig) => _take(_keyers, sig);

  TileKeyer keyer(Object sig, TileKeyer Function() build) {
    final hit = _take(_keyers, sig);
    if (hit != null) {
      DocRenderExecutor.debugKeyerMemoHits++;
      assert(_sameKeyer(hit, build()), 'memoized key calculator differs from a new one ($sig)');
      return hit;
    }
    final v = build();
    _put(_keyers, sig, v);
    return v;
  }

  static bool _samePlan(RetouchPlan? a, RetouchPlan? b) {
    if (a == null || b == null) return a == null && b == null;
    if (a.frame != b.frame || a.baseKey != b.baseKey || a.units.length != b.units.length) return false;
    for (var i = 0; i < a.units.length; i++) {
      final x = a.units[i], y = b.units[i];
      if (x.key != y.key || x.membraneKey != y.membraneKey || x.rect != y.rect || !identical(x.stroke, y.stroke)) {
        return false;
      }
    }
    return true;
  }

  static bool _sameKeyer(TileKeyer a, TileKeyer b) {
    if (a.sourceKey != b.sourceKey ||
        a.canonFrame != b.canonFrame ||
        a.geometryKey != b.geometryKey ||
        a.outputLod != b.outputLod ||
        a.supersample != b.supersample ||
        a.baseKey != b.baseKey ||
        a.outputLayer != b.outputLayer ||
        a.covBounds != b.covBounds ||
        a.covFrame != b.covFrame ||
        a.lutSerialA != b.lutSerialA ||
        a.lutSerialB != b.lutSerialB ||
        a.salt != b.salt ||
        a.developDithers != b.developDithers ||
        a.refineGrid != b.refineGrid ||
        a.nodes.length != b.nodes.length ||
        a.snapshotKeyers.length != b.snapshotKeyers.length ||
        !_samePlan(a.plan, b.plan)) {
      return false;
    }
    final ra = a.refLevel, rb = b.refLevel;
    if (ra == null || rb == null ? !identical(ra, rb) : !_sameKeyer(ra, rb)) return false;
    for (final e in a.snapshotKeyers.entries) {
      final other = b.snapshotKeyers[e.key];
      if (other == null || !_sameKeyer(e.value, other)) return false;
    }
    for (var i = 0; i < a.nodes.length; i++) {
      if (a.nodes[i].runtimeType != b.nodes[i].runtimeType) return false;
    }
    return true;
  }
}

/// State of one render. Each image field owns its image and disposes the old one when replaced.
///
/// Canonical-space nodes (source, denoise, retouch) run here, on the whole layer ([prepareCanon])
/// or on the region that is read ([prepareCanonRegion]). Output-space nodes run in [_RectRun] on
/// one rectangle: the whole layer in [execute], a tile with its sharpen halo in [renderRect].
class _Run {
  final DocRenderExecutor ex;
  final EditDocument doc;
  final GeometryChain chain;

  /// The pinned source of this request ([CanonicalSource.pinned]). Its `pixels` agree with
  /// [pixels], and so do all keys and sub-requests derived from it.
  final CanonicalSource source;
  final RasterFrame canonFrame;
  final int k;
  final bool supersample;

  /// Nodes that this render executes, up to and including the tap.
  final List<DocNode> nodes;

  /// The executor's cache, or the request's own when [batched]. Null disables caching.
  final TileCache? cache;

  /// Whether one request draws several batches ([DocRenderExecutor.renderRegions]). [cache] then
  /// holds only patches and membranes; the canonical source level is also kept between batches.
  final bool batched;

  /// Priority of the cache entries that this render stores.
  final CachePriority priority;
  final bool Function()? cancelled;

  /// Yields at checkpoints, see `DocRenderRequest.pause`.
  final Future<void>? Function()? pause;

  /// Whether to yield to the event loop at every checkpoint, see [step].
  bool yieldAtSteps = false;

  /// Whether to store warp results, masks and coverage regions in the cache.
  ///
  /// Off when prefetching tiles outside the viewport (`DocRenderExecutor.prefetchTiles`):
  /// intermediates are several times larger than final tiles and would push out what has been
  /// viewed.
  bool get storeIntermediates => (_outer ?? this)._storeIntermediates;
  set storeIntermediates(bool v) => _storeIntermediates = v;
  bool _storeIntermediates = true;

  /// Whether to store the brush coverage this render rasterizes.
  /// `DocRenderExecutor.prewarmIntermediates` turns it off.
  bool get storeCoverage => (_outer ?? this)._storeCoverage;
  set storeCoverage(bool v) => _storeCoverage = v;
  bool _storeCoverage = true;

  /// Whether this render prepares ahead (`DocRenderExecutor.prewarmIntermediates`) and uses the
  /// cache as a guest (`TileCache.put`, `get`).
  bool get guest => (_outer ?? this)._guest;
  set guest(bool v) => _guest = v;
  bool _guest = false;

  /// Whether rasterized coverage is stored only after the GPU has finished it
  /// (`DocRenderExecutor.prewarmCoverage`).
  ///
  /// Live sessions count coverage as ready once it is cached. On Impeller a pass returns when it is
  /// submitted, so without the wait the first frame of a stroke could queue behind hundreds of
  /// strokes. Waits only after [kSettleMinStrokes] strokes: a wait after every quick stroke would
  /// not finish before the next one begins.
  bool get settleStored => (_outer ?? this)._settleStored;
  set settleStored(bool v) => _settleStored = v;
  bool _settleStored = false;

  /// Strokes rasterized since the last wait of [settleStored].
  int _drawnSinceSettle = 0;
  static const int kSettleMinStrokes = 32;

  /// [_patched] applies when at most this many strokes differ, old and new ones counted. It stores
  /// the region below a stroke only when that saves more than this many strokes per update.
  static const int kPatchStrokes = 4;

  /// Whether output-space passes are `deferred` ([rasterizePass]). Set for the run that renders the
  /// frames of a [LiveSession], which stores nothing in the cache.
  bool get deferPasses => (_outer ?? this)._deferPasses;
  set deferPasses(bool v) => _deferPasses = v;
  bool _deferPasses = false;

  /// Effect nodes (`LocalApply`, `HistoryApply`) of the whole graph, in order. The index of a node
  /// gives its dither salt; the last pass of develop and these nodes does not dither.
  final List<DocNode> applyNodes;

  static List<DocNode> localChainOf(List<DocNode> nodes) => [
    for (final n in nodes)
      if (n is LocalApplyNode || n is HistoryApplyNode) n,
  ];

  /// Local adjustment that the live stroke paints into, in the run that renders live frames. Its
  /// mask changes every frame, so the document does not describe it.
  NodeId? liveLocal;

  /// Provides the snapshot picture in live frames, cropped from the checkpoints of the session.
  /// `need` is the range in the output layer. The caller owns the image.
  Future<ui.Image> Function(HistoryApplyNode n, TileRect need)? liveSnapshot;

  /// Snapshot whose sub-document this run renders within [_outer], or null for a render's own run.
  final NodeId? snapshotOf;

  /// Outermost run of this render, or null when this is it. A sub-run belongs to the same request
  /// and shares its source, layers, cache, priority, cancellation and checkpoints ([step]).
  final _Run? _outer;

  /// Whether this is an export ([DocPurpose.export]), which fails on a LUT that does not load.
  /// Other purposes ignore the LUT.
  final bool _exporting;

  /// Sub-runs by snapshot, nested ones included, stored on the outermost run. Created when a
  /// snapshot picture must be computed ([subRun]).
  final _subs = <NodeId, _Run>{};

  /// Sub-graphs by snapshot, stored on the outermost run.
  final _subGraphs = <NodeId, _SnapshotGraph>{};

  /// Time in µs spent preparing sub-runs (synchronous, total), and whether the request read a
  /// snapshot picture. For [DocRenderExecutor.debugSubRunsTrace].
  (int, int)? _subPrepUs;
  bool _snapUsed = false;

  /// Synchronous time in µs spent on snapshot keys ([_timedForSnapshots]), stored on the outermost
  /// run.
  int _subKeysUs = 0;
  bool _timingSubKeys = false;

  /// Adds the time of [body] to [_subKeysUs]. Nested calls are not counted twice.
  T _timedForSnapshots<T>(T Function() body) {
    final root = _outer ?? this;
    if (root._timingSubKeys) return body();
    root._timingSubKeys = true;
    final t0 = Timeline.now;
    try {
      return body();
    } finally {
      root._subKeysUs += Timeline.now - t0;
      root._timingSubKeys = false;
    }
  }

  /// Tap up to which [nodes] were taken from the graph. When null, [keys] is not shared with other
  /// renders.
  final DocTap? tap;

  /// Whether develop dithers: only when a local adjustment follows.
  bool get developDithers => debugDitherLastPass || applyNodes.isNotEmpty;

  /// Whether the local adjustment at [index] dithers: only when another one follows.
  bool applyDithers(int index) => debugDitherLastPass || index != applyNodes.length - 1;

  _Run(
    this.ex,
    this.doc,
    this.chain,
    this.source,
    this.canonFrame,
    this.k,
    this.supersample,
    this.nodes, {
    this.cache,
    this.batched = false,
    this.priority = CachePriority.normal,
    this.transient = false,
    this.cancelled,
    this.pause,
    this.applyNodes = const [],
    this.tap,
    this.snapshotOf,
    bool exporting = false,
    _Run? outer,
  }) : pixels = source.pixels,
       _exporting = exporting,
       _outer = outer {
    pixels?.retain();
    DocRenderExecutor.debugLiveRuns++;
  }

  bool _disposed = false;

  /// Whether a live session holds this run ([heldBySession]).
  bool _held = false;

  /// Marks this run as held by a live session until its end. It no longer counts as an unfinished
  /// render in `DocRenderExecutor.debugLiveRuns`.
  void heldBySession() {
    if (_disposed || _held) return;
    _held = true;
    DocRenderExecutor.debugLiveRuns--;
    for (final s in _subs.values) {
      s.heldBySession();
    }
  }

  /// Whether this renders a step of a slider drag (`DocRenderRequest.transient`).
  final bool transient;

  /// Full-size pixels of the source ([CanonicalSource.pixels]), retained for the duration of the
  /// render.
  final SourcePixels? pixels;
  bool _pixelsReleased = false;

  /// Whether checkpoints go through the cache: final and warp results, masks, the retouched layer,
  /// coverage, denoised regions and source levels.
  bool get checkpoints => cache != null && !batched;

  /// Whether retouch patches and heal membranes go through the cache (by [RetouchUnit.key]).
  bool get patchCache => cache != null;

  void checkCancelled() {
    if (cancelled?.call() ?? false) throw const DocRenderCancelled();
  }

  /// Checkpoint between nodes, tiles and pieces.
  ///
  /// Throws when cancelled, and waits here while a higher lane is active
  /// (`DocRenderRequest.pause`).
  Future<void> step() async {
    final outer = _outer;
    if (outer != null) {
      DocRenderExecutor.debugStepTrace?.call(Timeline.now, 'sub', snapshotOf?.value);
      return outer.step();
    }
    DocRenderExecutor.debugStepTrace?.call(Timeline.now, 'step', null);
    // Prefetch yields a full event loop turn, not a microtask, so that pending input, frames and
    // visible renders run first. Preparation between passes would otherwise block the UI thread.
    if (yieldAtSteps) await Future<void>.delayed(Duration.zero);
    final delay = DocRenderExecutor.debugStepDelay;
    if (delay != null) await delay();
    checkCancelled();
    final wait = pause?.call();
    if (wait != null) {
      final t0 = _pauseClock.elapsedMicroseconds;
      await wait;
      pausedUs += _pauseClock.elapsedMicroseconds - t0;
      checkCancelled();
    }
  }

  /// Time in µs spent waiting for higher lanes at checkpoints. Subtracted from tile timings.
  int pausedUs = 0;
  final _pauseClock = Stopwatch()..start();

  // ---- Sources of cache entries (TileCache.link) ----
  //
  // A hit also refreshes the entries it was computed from. A final result links to the warp result
  // and masks of its rectangle; warp results and the retouched layer link to the canonical entries
  // this render used. The next edit needs those, but tiles that keep hitting never read them. Brush
  // coverage is not a source of a mask: it is needed again only when its strokes change, and
  // TileCache.putCoverage decides about it.

  static const _canonKinds = {
    CacheKind.patch,
    CacheKind.membrane,
    CacheKind.denoised,
    CacheKind.sourceLevel,
    CacheKind.retouched,
  };

  /// Canonical entries that this render read or stored, and the entries computed from them.
  final _canonUsed = <(CacheKind, int)>{};
  final _canonDerived = <(CacheKind, int)>[];

  /// Returns a clone of a cache entry, or null.
  ui.Image? fetch(CacheKind kind, int key) {
    final hit = cache!.get(kind, key, keep: priority, guest: guest);
    if (hit != null && _canonKinds.contains(kind)) _canonUsed.add((kind, key));
    return hit;
  }

  /// Links the canonical entries used to the warp results computed from them. Called at the end of
  /// a render.
  void linkStored() {
    if (cache == null || _canonDerived.isEmpty || _canonUsed.isEmpty) return;
    cache!.link(_canonDerived, _canonUsed.toList(growable: false));
    _canonDerived.clear();
  }

  /// Links the final result [key] to its sources: the warp result, component coverage and snapshot
  /// pictures ([_snapRead]) of the same rectangle.
  void linkOutput(CacheKind kind, int key, List<DocNode> nodes, DocTap tap, TileRect tile, TileRect layer) {
    final rect = withHalo(nodes, tile, layer);
    cache!.link(
      [(kind, key)],
      [
        // A mask view does not read the warp result directly.
        if (kind == CacheKind.finalTile && nodes.any((n) => n is GeometryWarpNode))
          (CacheKind.warped, keys.warpedKey(rect)),
        ...coverageKeysOn(nodes, tap, rect),
        ..._snapRead,
      ],
    );
    _snapRead.clear();
  }

  // ---- Whether a local adjustment runs on a rectangle ----

  final _zeroMemo = <(NodeId, TileRect), bool>{};

  /// Whether the mask of [local] is 0 everywhere on the output rectangle [rect]. Its nodes are then
  /// skipped there.
  ///
  /// Must be conservative: true only when the shader would fold to exactly 0 for every pixel, so
  /// that tiled renders, which skip, match whole-layer renders. Subtract and intersect keep 0, so
  /// it is enough that the mask is not inverted and every add component is 0 on [rect]:
  /// - Brush: no stroke's bounds touch the coverage region that the rectangle reads.
  /// - Gradients: [MaskFoldItem.isZeroOn], with a margin.
  /// - Raster components and ranges are never assumed to be 0.
  bool maskIsZeroOn(NodeId local, TileRect rect) => _zeroMemo[(local, rect)] ??= () {
    final n = keys.composeOf(local);
    if (n.local.invert) return false;
    final s = lodScale;
    final l0 = ui.Rect.fromLTRB(rect.left * s, rect.top * s, rect.right * s, rect.bottom * s);
    for (final c in n.components) {
      if (c.op != MaskOp.add || c.opacity <= 0) continue;
      switch (c) {
        case BrushComponent():
          if (keys.brushTouches(c, rect)) return false;
        case LinearGradientComponent() || RadialGradientComponent():
          if (!MaskFoldItem.gradient(c, chain).isZeroOn(l0)) return false;
        default:
          return false;
      }
    }
    return true;
  }();

  /// Returns the keys of the output-space coverage that this render uses on [rect]. A mask view
  /// uses only its own local adjustment; the effect leaves out those with a zero mask.
  List<(CacheKind, int)> coverageKeysOn(List<DocNode> nodes, DocTap tap, TileRect rect) {
    final maskTap = tap.kind == DocTapKind.mask ? tap.local : null;
    return [
      for (final n in nodes)
        if (n is CoverageWarpNode &&
            (maskTap == null ? !maskIsZeroOn(n.local, rect) : n.local == maskTap))
          (CacheKind.mask, keys.covOKey(n.component, rect)),
    ];
  }

  /// Stores [image] in the cache, which takes ownership. [at] is its rectangle in the output layer,
  /// used to evict by distance from the viewport.
  void store(CacheKind kind, int key, ui.Image image, {TileRect? at, CachePriority? priority}) {
    if (_canonKinds.contains(kind)) _canonUsed.add((kind, key));
    if (kind == CacheKind.warped || kind == CacheKind.retouched) _canonDerived.add((kind, key));
    if (_subKeepsOut(kind, key, image)) return;
    cache!.put(kind, key, image, priority: _tier(priority ?? this.priority), at: _atL0(at), guest: guest);
  }

  /// Stores the region [image] in the cache, which takes ownership (`TileCache.putRegion`).
  void storeRegion(CacheKind kind, int key, int layerKey, TileRect rect, ui.Image image) {
    if (_subKeepsOut(kind, key, image)) return;
    cache!.putRegion(
      kind,
      key,
      layerKey,
      rect,
      image,
      priority: _tier(CachePriority.normal),
      guest: guest,
      forSnapshot: _outer != null,
    );
  }

  /// Converts [at] from output pixels at LOD [k] to L0.
  ui.Rect? _atL0(TileRect? at) {
    if (at == null) return null;
    final s = lodScale;
    return ui.Rect.fromLTRB(at.left * s, at.top * s, at.right * s, at.bottom * s);
  }

  /// Returns the priority for storing. New intermediates of a sub-run are [CachePriority.bulk] in a
  /// normal render: they are needed only when the snapshot picture itself is not cached.
  CachePriority _tier(CachePriority p) => _outer != null && p == CachePriority.normal ? CachePriority.bulk : p;

  /// Disposes [image] and returns true when a sub-run must not store it.
  ///
  /// In a prefetch nothing is stored. An entry already present, shared with the current document,
  /// is only marked as used; its priority and coverage lineage stay.
  bool _subKeepsOut(CacheKind kind, int key, ui.Image image) {
    if (_outer == null) return false;
    final shared = cache!.contains(kind, key);
    if (storeIntermediates && !shared) return false;
    if (shared) cache!.touch(kind, key);
    image.dispose();
    return true;
  }

  // ---- Keys ----

  late final List<DocNode> _prefixNodes = nodes.sublist(0, _retouchPrefix(nodes));
  late final DocDenoiseNode? _denoiseNode = _prefixNodes.whereType<DocDenoiseNode>().firstOrNull;

  /// Key of the base: the source on the canonical layer, or its denoised result.
  late final int baseKey = TileKeyer.baseKeyOf(sourceKey, canonFrame, _denoiseNode, denoiseMode: denoiseMode);

  /// Key of the source content on the canonical layer ([DocRenderExecutor.sourceKeyFor]).
  late final int sourceKey = DocRenderExecutor.sourceKeyFor(source, canonFrame.width, canonFrame.height);

  /// Pyramid level of the canonical layer, or null when [canonFrame] is not a level frame.
  late final int? _canonLevel = _levelOf(canonFrame);

  int? _levelOf(RasterFrame frame) {
    for (var m = 0; m <= 16; m++) {
      final f = DocRenderExecutor.levelFrame(doc.source, m);
      if (f.width == frame.width && f.height == frame.height) {
        return f.extent == frame.extent ? m : null;
      }
      if (f.width < frame.width && f.height < frame.height) break;
    }
    return null;
  }

  /// Whether the full-size source is at hand, as pixels in memory or as [CanonicalSource.image].
  bool get _hasFullSource {
    if (pixels != null) return true;
    final img = source.imageRect;
    return img != null && img.width == doc.source.width && img.height == doc.source.height;
  }

  /// Whether images are wide ([isWide]) from the canonical layer to the local adjustments. After
  /// [_RectRun.narrow] they are 8-bit.
  bool get wide => source.wide;

  /// How denoise runs; part of the base key ([TileKeyer.baseKeyOf]).
  /// - 1: denoises at full size and halves the result down to this level ([_denoisedFromFull]).
  ///   Previews and export then show the same denoise.
  /// - 0: denoises on this level with parameters matched to the LOD. Used while dragging a slider,
  ///   at full size, for frames that are not a pyramid level and without a full-size source.
  ///
  /// Mode 1 exists because luma denoising is not linear: whether faint texture survives depends on
  /// its contrast relative to the noise of the level, so denoising before and after downsampling
  /// differ.
  ///
  /// Depends only on the request, never on the content of the cache.
  late final int denoiseMode = _denoiseModeOn(_canonLevel);

  /// Returns the denoise mode for a canonical layer at pyramid level [level].
  int _denoiseModeOn(int? level) =>
      DocRenderExecutor.debugDenoiseFromFull && !transient && (level ?? 0) >= 1 && _hasFullSource ? 1 : 0;

  /// Properties of the request that change pixels and are not part of the document.
  ///
  /// Two renders with equal values differ only by their documents. [LiveSession.commit] compares
  /// them before storing the pixels of the session under keys from another run.
  late final ({int sourceKey, bool fullSource, int denoiseMode, bool transient, int k, int salt}) pixelProps = (
    sourceKey: sourceKey,
    fullSource: _hasFullSource,
    denoiseMode: denoiseMode,
    transient: transient,
    k: k,
    salt: DocRenderExecutor._debugSalt,
  );

  /// Retouch plan on the canonical frame, or null without retouch segments. Provides the keys of
  /// patches, membranes and canonical content for whole-layer and region renders.
  late final RetouchPlan? plan = _prefixNodes.any((n) => n is RetouchSegmentNode) ? _planFor(doc, _prefixNodes) : null;

  /// Key calculator. It memoizes keys, input regions and strokes per rectangle, and is shared by
  /// renders of the same document at the same tap, layer and base ([_DocDerived]).
  late final TileKeyer keys = () {
    final lutA = _devAssets?.lutSerialA ?? 0, lutB = _devAssets?.lutSerialB ?? 0;
    final salt = DocRenderExecutor._debugSalt;
    TileKeyer build() {
      final frame = canonFrame, bounds = _covBounds;
      return TileKeyer(
        sourceKey: sourceKey,
        canonFrame: frame,
        chain: chain,
        geometryKey: TileKeyer.geometryKeyOf(doc),
        outputLod: k,
        supersample: supersample,
        nodes: nodes,
        plan: plan,
        baseKey: baseKey,
        outputLayer: _outputLayer,
        covBounds: bounds,
        covFrame: _covFrame,
        // Must not capture this run: the calculator outlives it.
        strokesIn: (c, abs) => _strokesOn(frame, c, abs ?? bounds),
        lutSerialA: lutA,
        lutSerialB: lutB,
        salt: salt,
        developDithers: developDithers,
        refineGrid: edgeRefineGridFor(_canonLevel ?? 0),
        refLevel: _gated ? _refKeyer : null,
        snapshotKeyers: {
          for (final id in _snapshotIds)
            id: DocRenderExecutor.debugSubRunsTrace == null ? _subKeys(id) : _timedForSnapshots(() => _subKeys(id)),
        },
      );
    }

    final t = tap;
    if (t == null || !DocRenderExecutor.debugDocMemo) return build();
    // Everything this calculator depends on besides the document: tap, canonical and output layer,
    // base key, LUT serials, debug switches, node count (edge refinement adds nodes), the size
    // limit for splitting patches and the base of the reference level.
    return _DocDerived.of(doc).keyer(
      _keyerSig(
        t,
        baseKey: baseKey,
        lutA: lutA,
        lutB: lutB,
        developDithers: developDithers,
        nodeCount: nodes.length,
        subsKey: _subsKey,
        refSig: _gated ? _refSig(_denoiseNode) : null,
      ),
      build,
    );
  }();

  /// Returns the signature for [_DocDerived.keyer]. Layers, source and denoise mode of a sub-run
  /// are those of the outermost run, so the signature is the same when computed on either
  /// ([_subKeys]).
  Object _keyerSig(
    DocTap t, {
    required int baseKey,
    required int lutA,
    required int lutB,
    required bool developDithers,
    required int nodeCount,
    required int subsKey,
    required int? refSig,
  }) => (
    t,
    canonFrame,
    k,
    supersample,
    sourceKey,
    baseKey,
    denoiseMode,
    lutA,
    lutB,
    DocRenderExecutor._debugSalt,
    developDithers,
    _canonLevel,
    nodeCount,
    retouchPieceLimits,
    subsKey,
    refSig,
  );

  // ---- History restore: sub-runs for snapshots ----

  /// Snapshots that this render meets (`HistoryApply` in [nodes]). None for taps before the local
  /// adjustments.
  late final Set<NodeId> _snapshotIds = () {
    final t = tap?.kind;
    if (t != null && t != DocTapKind.localsApplied && t != DocTapKind.full) return const <NodeId>{};
    return {
      for (final n in nodes)
        if (n is HistoryApplyNode) n.snapshotId,
    };
  }();

  /// Everything the keys of sub-runs depend on besides the document: LUT serials, node counts and
  /// the base of the reference level, nested ones included.
  late final int _subsKey = DocRenderExecutor.debugSubRunsTrace == null
      ? _subsKeyOf(_snapshotIds)
      : _timedForSnapshots(() => _subsKeyOf(_snapshotIds));

  int _subsKeyOf(Set<NodeId> ids) {
    if (ids.isEmpty) return 0;
    final root = _outer ?? this;
    return contentKey([
      for (final id in ids)
        () {
          final g = _subGraph(id);
          // A snapshot with LUTs has its sub-run created and loaded before the render starts. For
          // others the serial is 0.
          final assets = root._subs[id]?._devAssets;
          return [
            id.value,
            assets?.lutSerialA ?? 0,
            assets?.lutSerialB ?? 0,
            g.nodes.length,
            g.gated ? _refSig(g.denoise) : 0,
            _subsKeyOf(g.snapshotIds),
          ];
        }(),
    ]);
  }

  /// Takes the LUT serials of [from] and its sub-runs. For a run that only computes keys and loads
  /// no textures.
  void adoptLutSerials(_Run from) {
    _DevelopAssets like(_DevelopAssets? a) =>
        _DevelopAssets(null, 0, null, 0, null, lutSerialA: a?.lutSerialA ?? 0, lutSerialB: a?.lutSerialB ?? 0);
    _devAssets = like(from._devAssets);
    for (final e in from._subs.entries) {
      final a = e.value._devAssets;
      if (a != null && (a.lutSerialA != 0 || a.lutSerialB != 0)) subRun(e.key)._devAssets = like(a);
    }
  }

  /// Returns the sub-document of the snapshot [id], taken from the document of the outermost run.
  EditDocument _subDoc(NodeId id) =>
      (_outer ?? this).doc.snapshotDocumentWithLocals(id) ?? (throw StateError('snapshot ${id.value} cannot be rendered'));

  /// Returns the sub-graph of the snapshot [id], memoized on the sub-document, so that it is built
  /// once across renders.
  _SnapshotGraph _subGraph(NodeId id) => (_outer ?? this)._subGraphs[id] ??= () {
    final sub = _subDoc(id);
    if (!DocRenderExecutor.debugDocMemo) return _SnapshotGraph.of(sub);
    return _DocDerived.of(sub).snapshotGraph(DocGraphBuilder.structureSig, () => _SnapshotGraph.of(sub));
  }();

  /// Returns the sub-run of the snapshot [id], which renders its sub-document up to the local
  /// adjustments with the settings of this render. Created on first use, once per snapshot and
  /// render.
  _Run subRun(NodeId id) {
    final root = _outer ?? this;
    final hit = root._subs[id];
    if (hit != null) return hit;
    assert(!root._disposed, 'cannot create a sub-run after the outermost run was disposed');
    final g = _subGraph(id);
    ex.debugSnapshotRuns++;
    final sub = root._subs[id] = _Run(
      ex,
      _subDoc(id),
      root.chain,
      root.source,
      root.canonFrame,
      root.k,
      root.supersample,
      g.nodes,
      cache: root.cache,
      batched: root.batched,
      priority: root.priority,
      transient: root.transient,
      cancelled: root.cancelled,
      pause: root.pause,
      applyNodes: g.applyNodes,
      tap: DocTap.localsApplied,
      snapshotOf: id,
      outer: root,
    );
    if (root._held) sub.heldBySession();
    return sub;
  }

  /// Returns the key calculator of the snapshot [id]: that of its sub-run if there is one,
  /// otherwise the memoized one. Computing keys does not need a sub-run.
  TileKeyer _subKeys(NodeId id) {
    final root = _outer ?? this;
    final built = root._subs[id];
    if (built != null || !DocRenderExecutor.debugDocMemo) return (built ?? subRun(id)).keys;
    final g = _subGraph(id);
    final hit = _DocDerived.of(_subDoc(id)).peekKeyer(
      _keyerSig(
        DocTap.localsApplied,
        baseKey: TileKeyer.baseKeyOf(sourceKey, canonFrame, g.denoise, denoiseMode: denoiseMode),
        lutA: 0,
        lutB: 0,
        developDithers: debugDitherLastPass || g.applyNodes.isNotEmpty,
        nodeCount: g.nodes.length,
        subsKey: _subsKeyOf(g.snapshotIds),
        refSig: g.gated ? _refSig(g.denoise) : null,
      ),
    );
    return hit ?? subRun(id).keys;
  }

  /// Sub-graphs of all snapshots that this render meets, nested ones included. Call on the
  /// outermost run.
  Map<NodeId, _SnapshotGraph> snapshotGraphs() {
    assert(_outer == null);
    final seen = <NodeId>{};
    void walk(Set<NodeId> ids) {
      for (final id in ids) {
        if (seen.add(id)) walk(_subGraph(id).snapshotIds);
      }
    }

    walk(_snapshotIds);
    return _subGraphs;
  }

  /// Renders the snapshot picture on the output rectangle [rect], bit-identical to a whole-layer
  /// render. Then drops the intermediates of the rectangle.
  Future<ui.Image> renderOwnRect(TileRect rect) async {
    assert(_outer != null);
    ex.debugSnapshotRects++;
    final t = tap!, layer = _outputLayer;
    try {
      if (checkpoints) await _pinFromHost(nodes, t, rect, layer);
      planRects(nodes, t, [rect], layer);
      await prepareCanonRegion(nodes, rectsNeedingCanon(nodes, [rect], layer), layer);
      return await _runRect(nodes, t, rect, layer);
    } finally {
      endBatch();
    }
  }

  /// Rectangle, with halo, on which the outermost run is executing history restore, or null. Stored
  /// on the outermost run.
  TileRect? _hostRect;

  /// `CoverageWarp` nodes of the graph by component.
  late final Map<NodeId, CoverageWarpNode> _covWarps = {
    for (final n in nodes)
      if (n is CoverageWarpNode) n.component.id: n,
  };

  /// Takes the checkpoints of a sub-run on [tile] from the outermost run where possible.
  ///
  /// When a warp result or component coverage misses but has the same key as the outermost run on
  /// the same rectangle, it is cropped from the entry on the enclosing [_hostRect]. The crop is not
  /// stored. The two keys are computed with each graph's own component, because the calculators
  /// memoize strokes by component id.
  Future<void> _pinFromHost(List<DocNode> nodes, DocTap tap, TileRect tile, TileRect layer) async {
    final root = _outer!, host = root._hostRect;
    final rect = _pin(nodes, tap, tile, layer: layer);
    if (host == null || host == rect || !host.contains(rect)) return;
    final c = _ck[rect]!;
    Future<ui.Image?> cut(CacheKind kind, int key) async {
      final hit = fetch(kind, key);
      if (hit == null) return null;
      try {
        final part = await cropRegion(hit, host, rect, deferred: deferPasses);
        ex.debugSnapshotCrops++;
        return part;
      } finally {
        hit.dispose();
      }
    }

    if (c.warped == null &&
        nodes.any((n) => n is GeometryWarpNode) &&
        root.nodes.any((n) => n is GeometryWarpNode) &&
        keys.warpedKey(rect) == root.keys.warpedKey(rect)) {
      c.warped = await cut(CacheKind.warped, root.keys.warpedKey(host));
    }
    for (final n in nodes) {
      if (n is! CoverageWarpNode || c.covO.containsKey(n) || maskIsZeroOn(n.local, rect)) continue;
      final mine = root._covWarps[n.component.id]?.component;
      if (mine == null || keys.covOKey(n.component, rect) != root.keys.covOKey(mine, rect)) continue;
      final part = await cut(CacheKind.mask, root.keys.covOKey(mine, host));
      if (part != null) c.covO[n] = part;
    }
  }

  /// Returns the picture of the snapshot [id] on the output rectangle [need]. The caller owns the
  /// image.
  ///
  /// Looks for a cached region of the layer that contains it ([CacheKind.snapshot]), otherwise
  /// renders it with the sub-run and stores it. The region is recorded in [_snapRead], and one
  /// stored during a drag is promoted to the priority of this request.
  Future<ui.Image> _snapshotLayer(NodeId id, TileRect need) async {
    (_outer ?? this)._snapUsed = true;
    final layerKey = checkpoints ? keys.snapshotLayerKey(id) : 0;
    if (checkpoints) {
      final found = cache!.findRegion(CacheKind.snapshot, layerKey, need, keep: priority, guest: guest);
      if (found != null) {
        _snapRead.add((CacheKind.snapshot, found.key));
        if (found.rect == need) return found.image;
        try {
          return await cropRegion(found.image, found.rect, need, deferred: deferPasses);
        } finally {
          found.image.dispose();
        }
      }
    }
    final sub = subRun(id);
    var img = await _snapshotOn(sub, need);
    if (checkpoints && storeIntermediates) {
      img = await detachImage(img);
      final key = snapshotRegionKey(layerKey, need);
      final stored = cache!.putRegion(
        CacheKind.snapshot,
        key,
        layerKey,
        need,
        img.clone(),
        priority: _tier(priority),
        at: _atL0(need),
        guest: guest,
      );
      if (stored) {
        // This region was computed from the earlier snapshots that the sub-run read (nesting).
        if (sub._snapRead.isNotEmpty) cache!.link([(CacheKind.snapshot, key)], [...sub._snapRead]);
        _snapRead.add((CacheKind.snapshot, key));
      }
    }
    sub._snapRead.clear();
    return img;
  }

  /// Returns the key under which the snapshot picture of layer [layerKey]
  /// ([TileKeyer.snapshotLayerKey]) on [need] is stored.
  static int snapshotRegionKey(int layerKey, TileRect need) =>
      contentKey(['snapshotRegion', layerKey, need.left, need.top, need.right, need.bottom]);

  /// Returns the cached picture of the snapshot [id] that contains [need], with its rectangle in
  /// the output layer and its key, or null. For checkpoints of live sessions; call on the outermost
  /// run. The caller owns the image.
  ({ui.Image image, TileRect rect, int key})? cachedSnapshotRegion(NodeId id, TileRect need) {
    assert(_outer == null);
    if (!checkpoints) return null;
    return cache!.findRegion(CacheKind.snapshot, keys.snapshotLayerKey(id), need, keep: priority, guest: guest);
  }

  /// Computes and stores the picture of the snapshot [id] on [need]. For checkpoints of live
  /// sessions; call on the outermost run.
  ///
  /// The key is null when the cache did not take the entry. The caller owns the image. [host] is a
  /// rectangle for which the outermost run holds a warp result and coverage to crop from
  /// ([_pinFromHost]).
  Future<({ui.Image image, TileRect rect, int? key})> computeSnapshotRegion(
    NodeId id,
    TileRect need, {
    TileRect? host,
  }) async {
    assert(_outer == null && !deferPasses);
    final hit = cachedSnapshotRegion(id, need);
    if (hit != null) return hit;
    _hostRect = host;
    ui.Image img;
    try {
      img = await _snapshotLayer(id, need);
    } finally {
      _hostRect = null;
      _snapRead.clear();
    }
    if (!(checkpoints && storeIntermediates)) return (image: await detachImage(img), rect: need, key: null);
    final key = snapshotRegionKey(keys.snapshotLayerKey(id), need);
    return (image: img, rect: need, key: cache!.contains(CacheKind.snapshot, key) ? key : null);
  }

  /// Computes the snapshot picture on [need] with [sub].
  ///
  /// On Skia, work handed to the raster thread cannot be stopped, so a rectangle larger than a tile
  /// and its halo is computed in cells of [DocRenderExecutor.kHistoryCropCell] with a [step]
  /// between them. The result is bit-identical.
  Future<ui.Image> _snapshotOn(_Run sub, TileRect need) async {
    final cell = DocRenderExecutor.debugHistoryCropCell ?? DocRenderExecutor.kHistoryCropCell;
    final unit = cell + 2 * haloOf(nodes);
    final split = DocRenderExecutor.debugSplitSnapshot ?? !GpuPacer.enabled;
    if (!split || (need.width <= unit && need.height <= unit)) return sub.renderOwnRect(need);
    final parts = <(ui.Image, TileRect)>[];
    final read = <(CacheKind, int)>[];
    try {
      for (var y = need.top - need.top % cell; y < need.bottom; y += cell) {
        for (var x = need.left - need.left % cell; x < need.right; x += cell) {
          final c = TileRect(x, y, x + cell, y + cell).intersect(need);
          if (parts.isNotEmpty) await step();
          parts.add((await sub.renderOwnRect(c), c));
          read.addAll(sub._snapRead);
        }
      }
      ex.debugSnapshotSplits++;
      return await assembleRegion(need, parts, deferred: deferPasses);
    } finally {
      for (final (img, _) in parts) {
        img.dispose();
      }
      sub._snapRead
        ..clear()
        ..addAll(read);
    }
  }

  /// Snapshot pictures read or stored on the current rectangle and not linked yet. [linkOutput]
  /// links them to the final result, a sub-run to its own picture. Cleared for each rectangle
  /// ([_runRect]).
  final _snapRead = <(CacheKind, int)>[];

  /// Returns the snapshot pictures that history restore reads on [rect], with halo: the layer key
  /// and the range. Leaves out adjustments whose mask is 0 there, by the same test as [_runRect]
  /// and [_historyApply].
  List<(int, TileRect)> snapshotNeeds(List<DocNode> nodes, TileRect rect) => [
    for (final n in nodes)
      if (n is HistoryApplyNode && _snapshotIds.contains(n.snapshotId) && !maskIsZeroOn(n.local.id, rect))
        if (_historyBounds(n.local.id, rect) case final need?) (keys.snapshotLayerKey(n.snapshotId), need),
  ];

  /// Returns the range of [rect] where the mask of [local] may be nonzero, or null when it is 0
  /// everywhere.
  ///
  /// A rectangle of up to two cells per side is returned as is. Larger ones ask [maskIsZeroOn] per
  /// cell and return the bounding box of the others.
  TileRect? _historyBounds(NodeId local, TileRect rect) {
    final cell = DocRenderExecutor.debugHistoryCropCell ?? DocRenderExecutor.kHistoryCropCell;
    if (rect.width <= 2 * cell && rect.height <= 2 * cell) return rect;
    // The mask of the live stroke's own adjustment is unknown here, so the whole rectangle is
    // needed.
    if (_outer == null && local == liveLocal) return rect;
    TileRect? bounds;
    for (var y = rect.top - rect.top % cell; y < rect.bottom; y += cell) {
      for (var x = rect.left - rect.left % cell; x < rect.right; x += cell) {
        final c = TileRect(x, y, x + cell, y + cell).intersect(rect);
        if (maskIsZeroOn(local, c)) continue;
        bounds = bounds == null ? c : bounds.expandToInclude(c);
      }
    }
    return bounds;
  }

  /// Runs `history_apply`, which folds the components of [mask] in the same pass, like [_apply].
  ///
  /// The snapshot picture is fetched only where the mask may be nonzero ([_historyBounds]);
  /// elsewhere the shader returns its input without reading the picture. Live frames
  /// ([liveSnapshot]) ask for the whole [rect]: their cells would differ in every frame and the
  /// memo per rectangle would grow. For [index] and [dither] see [_apply].
  Future<ui.Image> _historyApply(
    HistoryApplyNode n,
    MaskComposeNode mask,
    TileRect rect,
    ui.Image input,
    ui.Image? developed,
    Map<CoverageWarpNode, ui.Image> covO, {
    required int index,
    bool dither = true,
  }) async {
    final live = _outer == null ? liveSnapshot : null;
    final need = live != null ? rect : _historyBounds(n.local.id, rect);
    if (need == null) return input;
    ex._ran(n.kind);
    ui.Image snap;
    if (live != null) {
      snap = await live(n, need);
    } else {
      if (_outer == null) _hostRect = rect;
      try {
        snap = await _snapshotLayer(n.snapshotId, need);
      } finally {
        if (_outer == null) _hostRect = null;
      }
    }
    try {
      if (need != rect) {
        final placed = await assembleRegion(rect, [(snap, need)], deferred: deferPasses);
        snap.dispose();
        snap = placed;
      }
      final fold = await _foldItems(mask, rect, input, developed, covO);
      try {
        final u = NamedUniforms.of(shaders, ShaderId.historyApply, wide: wide);
        u.vec2('uSize', rect.width.toDouble(), rect.height.toDouble());
        bindMaskFold(
          u,
          items: fold.items,
          rect: rect,
          lodScale: lodScale,
          amount: mask.local.amount,
          invert: mask.local.invert,
          placeholder: input,
          developed: developed,
        );
        bindDither(u, DitherSalt.local(index), originX: rect.left, originY: rect.top, enabled: dither);
        u.sampler('uInput', input);
        u.sampler('uSnapshot', snap);
        u.debugExpectAll(shaderUniformNames[ShaderId.historyApply]!);
        return await passToImage(u, rect.width, rect.height, deferred: deferPasses);
      } finally {
        for (final img in fold.owned) {
          img.dispose();
        }
      }
    } finally {
      snap.dispose();
    }
  }

  /// Canonical result: the whole layer ([prepareCanon]) or its part [_canonRect]
  /// ([prepareCanonRegion]).
  ui.Image? _canon;
  TileRect? _canonRect;
  ui.Image? _layerInput;
  final _snapshots = <NodeId, ui.Image?>{};

  /// Images of a region render that must live until its end, such as snapshot regions.
  final _regionKeep = <ui.Image>[];

  // ---- Shared by all output rectangles, prepared once per render ----
  _DevelopAssets? _devAssets;

  /// Asset images of the raster components, by component id.
  final _rasterImages = <String, ui.Image>{};

  /// Coverage computed in this render, by component id and rectangle on the canonical pixel grid.
  final _covMemo = <(String, TileRect), ({ui.Image image, TileRect rect})>{};

  /// Spatial index of each brush component.
  final _strokeIndex = <String, StrokeIndex>{};

  /// Coverage region shared by the brush components of a local adjustment in a tiled render, in
  /// pixels of [_covFrame] ([planRects]). Without an entry, each rectangle uses its own region.
  final _covGroup = <NodeId, TileRect>{};

  /// Checkpoints taken from the cache, by rectangle with halo ([planRects]).
  final _ck = <TileRect, _RectCheckpoints>{};

  /// Brush coverage layer: a rectangle on the canonical pixel grid, possibly larger than the
  /// source, and its frame.
  late final TileRect _covBounds = coverageBoundsFor(chain, canonFrame);
  late final RasterFrame _covFrame = coverageFrameOf(_covBounds, chain, canonFrame);

  ShaderRegistry get shaders => ex.shaders;
  double get lodScale => (1 << k).toDouble();

  /// Pixel range of the output layer at LOD k.
  late final TileRect _outputLayer = () {
    final size = chain.warpGeometry(outputLod: k).outputSize;
    return TileRect(0, 0, size.width, size.height);
  }();

  void _setCanon(ui.Image? v) {
    final old = _canon;
    if (old != null && !identical(old, v)) old.dispose();
    _canon = v;
  }

  /// Returns the local adjustment that the mask node [n] belongs to, or null when it is not a mask
  /// node.
  static NodeId? _maskLocalOf(DocNode n) => switch (n) {
    CoverageRasterNode(:final local) ||
    EdgeRefineNode(:final local) ||
    CoverageWarpNode(:final local) ||
    AnalyticMaskNode(:final local) ||
    RangeMaskNode(:final local) => local,
    MaskComposeNode(:final local) => local.id,
    _ => null,
  };

  /// Returns the local adjustment that [n] belongs to, as a mask or effect node, or null.
  static NodeId? _localOf(DocNode n) => switch (n) {
    LocalApplyNode(:final local) || HistoryApplyNode(:final local) => local.id,
    _ => _maskLocalOf(n),
  };

  /// Returns the number of nodes up to the last retouch segment (source, denoise, retouch).
  static int _retouchPrefix(List<DocNode> nodes) {
    var i = 0;
    while (i < nodes.length &&
        (nodes[i] is DocSourceNode || nodes[i] is DocDenoiseNode || nodes[i] is RetouchSegmentNode)) {
      i++;
    }
    return i;
  }

  /// Whether the spot heal search (`DocRenderExecutor.searchSpotHeal`) should render the whole
  /// layer instead of the region [window]. The pixels are the same.
  ///
  /// A patch per retouch unit costs more than a stroke in a whole-layer pass, but a region leaves
  /// out strokes elsewhere. The whole layer wins when its retouched result is cached, or when
  /// [window] covers at least a quarter of the frame and at least half of all units would need a
  /// new patch.
  bool spotSearchWholeLayer(TileRect window) {
    final plan = this.plan;
    if (plan == null || plan.units.isEmpty || !checkpoints) return false;
    if (cache!.contains(CacheKind.retouched, keys.canonKey(null))) return true;
    if (window.area * 4 < canonFrame.width * canonFrame.height) return false;
    final need = plan.needed([window], have: (u) => cache!.contains(CacheKind.patch, u.key));
    return need.length * 2 >= plan.units.length;
  }

  /// Runs the canonical-space nodes at the start of [nodes] on the whole layer and stores the
  /// result in [_canon].
  ///
  /// The checkpoint is [CacheKind.retouched], with the key of the base and all retouch units. With
  /// only a source node there is none: [_sourceLevel] already keeps that image.
  Future<void> prepareCanon(List<DocNode> nodes) async {
    final prefix = _retouchPrefix(nodes);
    final key = checkpoints && prefix > 1 ? keys.canonKey(null) : null;
    if (key != null) {
      final hit = fetch(CacheKind.retouched, key);
      if (hit != null) {
        _setCanon(hit);
        return;
      }
      final reused = await _canonWithResolvedSpot();
      if (reused != null) {
        _setCanon(reused);
        store(CacheKind.retouched, key, reused.clone());
        return;
      }
    }
    if (wide && nodes.take(prefix).any((n) => n is RetouchSegmentNode)) {
      // Wide images cannot be blended stroke by stroke on the canvas, so each stroke is a patch, as
      // in a region render.
      final whole = await _canonRegionOf(doc, nodes.take(prefix).toList(), _canonLayer);
      _setCanon(whole.image);
      if (key != null) store(CacheKind.retouched, key, whole.image.clone());
      return;
    }
    for (var i = 0; i < prefix; i++) {
      await step();
      ex._ran(nodes[i].kind);
      switch (nodes[i]) {
        case DocSourceNode():
          // Denoise from full size does not need the source on this level.
          if (denoiseMode == 1 && i + 1 < prefix && nodes[i + 1] is DocDenoiseNode) break;
          _setCanon(await _sourceLevel());
        case final DocDenoiseNode n:
          _setCanon(
            denoiseMode == 1
                ? await _denoisedFromFull(n, TileRect(0, 0, canonFrame.width, canonFrame.height))
                : await _denoise(n, _canon!),
          );
        case final RetouchSegmentNode n:
          await _retouch(n);
        default:
          throw StateError('not a canonical-space node: ${nodes[i]}');
      }
    }
    // The checkpoint outlives the render, so detach it from its inputs.
    if (key != null) {
      _canon = await detachImage(_canon!);
      store(CacheKind.retouched, key, _canon!.clone());
    }
  }

  /// Builds the retouched layer from a cached one plus the patch of a spot heal whose source was
  /// just found, or returns null.
  ///
  /// A spot heal enters the document without a source and is not rendered. Once its source is
  /// known, the key of the whole layer changes and every segment would be redrawn. Instead, look at
  /// the last two units for a unit U such that:
  /// - U is a spot heal with a source, not split, in a layer with opacity 1.
  /// - The layer of the base and the other units is cached. No later unit then draws over U or
  ///   reads from it, because its key would contain U.
  /// The new layer is that one with U's rectangle replaced by its patch.
  Future<ui.Image?> _canonWithResolvedSpot() async {
    final plan = this.plan;
    if (plan == null || !checkpoints) return null;
    final layer = _canonLayer;
    var tried = 0;
    for (var i = plan.units.length - 1; i >= 0 && tried < 2; i--) {
      final u = plan.units[i];
      final rs = u.stroke;
      if (rs == null || rs.data is! SpotHealData || (rs.data as SpotHealData).isPending) continue;
      tried++;
      if (u.piece || plan.units.any((v) => v.index != i && v.stroke?.id == rs.id)) continue;
      final opacity = doc.retouch.layers.where((l) => l.id == u.layer).firstOrNull?.opacity;
      if (opacity == null || opacity < 1) continue;
      if (plan.units.skip(i + 1).any((v) => v.dst.contains(i) || v.src.contains(i))) continue;
      // Whole layer of the other units, under their current keys.
      final rest = [for (final v in plan.units) if (v.index != i) v.key];
      final old = fetch(CacheKind.retouched, contentKey(['canon', plan.baseKey, rest]));
      if (old == null) continue;
      try {
        // Check again that the document before, with U unresolved, has exactly these units.
        final before = doc.replaceRetouchStroke(
          rs.id,
          RetouchStroke(stroke: rs.stroke, toolId: rs.toolId, toolVersion: rs.toolVersion, data: SpotHealData.pending),
        );
        final beforePrefix = DocGraphBuilder.build(before).nodesFor(DocTap.retouched);
        if (!beforePrefix.any((n) => n is RetouchSegmentNode)) continue;
        final beforePlan = _planFor(before, beforePrefix);
        if (beforePlan.baseKey != plan.baseKey || !listEquals(rest, [for (final v in beforePlan.units) v.key])) continue;
        await step();
        final sw = Stopwatch()..start();
        final patches0 = ex.debugPatchesComputed;
        // Patch of U. The cached layer can serve as both inputs of U, the content below it and its
        // segment input, when no later unit touches what U writes or reads and every earlier unit
        // that U reads is in an earlier segment. Otherwise it is computed by region, which first
        // needs the patches below. This relies on `readPixels` of heal containing the rectangle it
        // writes. For clone it does not, so the test would have to change.
        final touched = u.read == null ? u.rect : u.rect.expandToInclude(u.read!);
        final direct =
            !plan.units.skip(i + 1).any((v) => v.rect.overlaps(touched)) &&
            (u.read == null ||
                setEquals({for (final w in plan.units.take(i)) if (w.rect.overlaps(u.read!)) w.index}, u.src.toSet()));
        final ui.Image patch;
        final TileRect patchRect;
        if (direct) {
          final solo = RetouchUnit(
            index: u.index,
            stage: u.stage,
            layer: u.layer,
            stroke: rs,
            rect: u.rect,
            piece: u.piece,
            read: u.read,
            mixOpacity: null,
            dst: const [],
            src: const [],
            key: u.key,
            membraneKey: u.membraneKey,
          );
          patch = await detachImage(await _strokePatch(doc, plan, solo, <int, ui.Image>{}, old, layer));
          ex.debugPatchesComputed++;
          store(CacheKind.patch, u.key, patch.clone(), priority: CachePriority.normal);
          patchRect = u.rect;
        } else {
          final r = await _canonRegionOf(doc, _prefixNodes, u.rect);
          patch = r.image;
          patchRect = r.rect;
        }
        try {
          final img = await detachImage(await assembleRegion(layer, [(old, layer), (patch, patchRect)]));
          ex.debugSpotLayerReused++;
          DocRenderExecutor.debugSpotLayerReuses.add({
            'direct': direct,
            'ms': sw.elapsedMilliseconds,
            'patchesComputed': ex.debugPatchesComputed - patches0,
            'layer': '${layer.width}x${layer.height}',
          });
          if (DocRenderExecutor.debugSpotLayerReuses.length > 16) DocRenderExecutor.debugSpotLayerReuses.removeAt(0);
          return img;
        } finally {
          patch.dispose();
        }
      } finally {
        old.dispose();
      }
    }
    return null;
  }

  /// Renders the whole output layer as one rectangle.
  Future<ui.Image> execute(List<DocNode> nodes, DocTap tap) async {
    final prefix = _retouchPrefix(nodes);
    if (tap.canonical) {
      assert(prefix == nodes.length);
      await prepareCanon(nodes);
      final out = _canon!;
      _canon = null;
      return out;
    }
    final layer = _outputLayer;
    if (checkpoints) _pin(nodes, tap, layer);
    return _runRect(nodes, tap, layer, layer, wholeRender: true);
  }

  /// Renders the rectangle [tile] of the output layer; [layer] is the range of the whole layer.
  /// Needs [planRects] and [prepareCanonRegion] first.
  ///
  /// With sharpen, the nodes before it run on the tile expanded by the halo, and sharpen draws only
  /// [tile]. The result is bit-identical to a whole-layer render.
  Future<ui.Image> renderRect(List<DocNode> nodes, DocTap tap, TileRect tile, TileRect layer) =>
      _runRect(nodes, tap, tile, layer);

  /// Whether [n] must run for a mask view of [local]: the warp, its own mask nodes, and develop
  /// when it has a luminance or color range.
  bool _neededForMask(DocNode n, NodeId local, bool hasRange) => switch (n) {
    GeometryWarpNode() => true,
    DocDevelopNode() => hasRange,
    _ => _maskLocalOf(n) == local,
  };

  /// Whether the mask of [local] reads the image: ranges read the developed image, edge refinement
  /// the canonical layer.
  static bool _maskReadsPicture(List<DocNode> nodes, NodeId local) =>
      nodes.any((n) => (n is RangeMaskNode || n is EdgeRefineNode) && _maskLocalOf(n) == local);

  /// Runs the output-space nodes on [tile] with the checkpoints from [_ck], and stores new warp
  /// results and component coverage.
  ///
  /// Local adjustments with a zero mask are skipped ([maskIsZeroOn]), except in a mask view. With
  /// [wholeRender] the canonical layer is computed only when the warp needs it, and dropped
  /// afterwards.
  Future<ui.Image> _runRect(
    List<DocNode> nodes,
    DocTap tap,
    TileRect tile,
    TileRect layer, {
    bool wholeRender = false,
  }) async {
    final prefix = _retouchPrefix(nodes);
    final rect = withHalo(nodes, tile, layer);
    final whole = rect == layer;
    final ck = _ck.remove(rect);
    _snapRead.clear();
    final maskTap = tap.kind == DocTapKind.mask ? tap.local : null;
    final maskHasRange = maskTap != null && nodes.any((n) => n is RangeMaskNode && n.local == maskTap);
    final rr = _RectRun(
      this,
      rect,
      outRect: tile,
      whole: whole,
      needDeveloped: nodes.any((n) => n is RangeMaskNode),
      maskTap: maskTap,
    );
    try {
      var start = prefix;
      final warped = ck?.warped;
      if (warped != null || (wholeRender && maskTap != null && !_maskReadsPicture(nodes, maskTap))) {
        ck?.warped = null;
        // A mask that reads no image: one empty pixel to bind to unused samplers.
        rr.image = warped ?? await drawToImage(1, 1, (_) {});
        start = nodes.indexWhere((n) => n is GeometryWarpNode) + 1;
        assert(start > 0);
      } else if (wholeRender) {
        await prepareCanon(nodes);
      }
      for (var i = start; i < nodes.length; i++) {
        final n = nodes[i];
        await step();
        if (maskTap != null && !_neededForMask(n, maskTap, maskHasRange)) continue;
        final local = _localOf(n);
        if (local != null && maskTap == null && maskIsZeroOn(local, rect)) continue;
        if (n is CoverageWarpNode) {
          final hit = ck?.covO.remove(n);
          if (hit != null) {
            rr.putCoverage(n, hit);
            continue;
          }
        }
        await rr.exec(n);
        if (checkpoints && storeIntermediates) {
          // The checkpoint outlives the render, so detach it from its inputs.
          if (n is GeometryWarpNode) {
            rr.image = await detachImage(rr.image!);
            store(CacheKind.warped, keys.warpedKey(rect), rr.image!.clone(), at: rect);
          } else if (n is CoverageWarpNode) {
            final img = await detachImage(rr.takeCoverage(n)!);
            rr.putCoverage(n, img);
            store(CacheKind.mask, keys.covOKey(n.component, rect), img.clone(), at: rect);
          }
        }
        // The canonical layer is not needed after the warp, except as the guide image of components
        // still to be refined.
        if (wholeRender && n is GeometryWarpNode) {
          final canon = _canon;
          if (canon != null &&
              _canonRect == null &&
              _guideMemo == null &&
              nodes.skip(i + 1).any((m) => switch (m) {
                EdgeRefineNode(:final local) => maskTap == null || local == maskTap,
                CoverageRasterNode(:final local, gate: _?) => maskTap == null || local == maskTap,
                _ => false,
              })) {
            _guideMemo = (image: canon.clone(), rect: TileRect(0, 0, canonFrame.width, canonFrame.height));
          }
          _setCanon(null);
        }
      }
      // The snapshot picture is drawn into the wide image of the outermost run.
      if (maskTap == null && _outer == null) await rr.narrow();
      final out = rr.take(tap);
      // With a halo there is a sharpen node; it is the last one and draws only the tile.
      assert(isWide(out, tile.width) == (wide && _outer != null) && out.height == tile.height, 'the result of $tap does not have the size of $tile');
      return out;
    } finally {
      rr.dispose();
      ck?.dispose();
    }
  }

  /// Returns [tile] expanded by the sharpen halo ([sharpenHalo]) and clipped to the layer.
  TileRect withHalo(List<DocNode> nodes, TileRect tile, TileRect layer) =>
      tile.inflate(haloOf(nodes)).intersect(layer);

  /// Returns the sharpen halo of [nodes] in pixels, 0 without sharpen.
  int haloOf(List<DocNode> nodes) {
    var halo = 0;
    for (final n in nodes) {
      if (n is DocSharpenNode) halo = sharpenHalo(n, lodScale);
    }
    return halo;
  }

  /// Takes the checkpoints for [tile] from the cache, which pins them for this render, and returns
  /// the rectangle with halo.
  TileRect _pin(List<DocNode> nodes, DocTap tap, TileRect tile, {TileRect? layer}) {
    final rect = withHalo(nodes, tile, layer ?? _outputLayer);
    if (_ck.containsKey(rect)) return rect;
    final c = _ck[rect] = _RectCheckpoints();
    final maskTap = tap.kind == DocTapKind.mask ? tap.local : null;
    for (final n in nodes) {
      if (n is! CoverageWarpNode) continue;
      if (maskTap == null ? maskIsZeroOn(n.local, rect) : n.local != maskTap) continue;
      final hit = fetch(CacheKind.mask, keys.covOKey(n.component, rect));
      if (hit != null) c.covO[n] = hit;
    }
    if (nodes.any((n) => n is GeometryWarpNode)) {
      c.warped = fetch(CacheKind.warped, keys.warpedKey(rect));
    }
    return rect;
  }

  /// Plans a batch of [tiles], rectangles of the output layer. Call it before rendering them.
  ///
  /// Takes their checkpoints from the cache. For each local adjustment, joins the coverage regions
  /// of the rectangles that still need its brush coverage into one ([_covGroup]), so that each
  /// component is rasterized once and a stroke is drawn once. A fixed canonical grid would draw
  /// each stroke in every cell it touches and round up the area.
  ///
  /// Regions that exceed [kWarpInputMaxPixels] together are not joined. A rectangle without a
  /// conservative region reads the whole frame.
  void planRects(List<DocNode> nodes, DocTap tap, List<TileRect> tiles, TileRect layer) {
    _covGroup.clear();
    final rects = [
      for (final t in tiles) checkpoints ? _pin(nodes, tap, t, layer: layer) : withHalo(nodes, t, layer),
    ];
    final maskTap = tap.kind == DocTapKind.mask ? tap.local : null;
    final locals = <NodeId>{
      for (final n in nodes)
        if (n is CoverageRasterNode && (maskTap == null || n.local == maskTap)) n.local,
    };
    for (final local in locals) {
      final brushes = [
        for (final n in nodes)
          if (n is CoverageWarpNode && n.local == local && n.component is BrushComponent) n,
      ];
      TileRect? union;
      var whole = false;
      for (final rect in rects) {
        if (maskTap == null && maskIsZeroOn(local, rect)) continue;
        final hits = _ck[rect]?.covO;
        if (hits != null && brushes.every(hits.containsKey)) continue; // Output-space coverage is complete
        if (rect == layer) {
          whole = true; // Reads the whole frame
          break;
        }
        final r = keys.coverageInput(rect);
        if (r == null) continue;
        union = union == null ? r : union.expandToInclude(r);
      }
      if (whole ||
          union == null ||
          union.area > kWarpInputMaxPixels ||
          union.width > kWarpInputMaxEdge ||
          union.height > kWarpInputMaxEdge) {
        continue;
      }
      _covGroup[local] = union;
    }
  }

  /// Joins the coverage regions that [rects] read for [local] into one, like [planRects] does for a
  /// batch.
  ///
  /// [rects] are rectangles of the output layer with halo. Live sessions use this to prepare the
  /// checkpoints of several targets at once (`LiveSession._pinMissing`). Regions that are too large
  /// together are not joined.
  void groupCoverage(NodeId local, Iterable<TileRect> rects) {
    _covGroup.remove(local);
    TileRect? union;
    for (final rect in rects) {
      if (rect == _outputLayer) return;
      final r = keys.coverageInput(rect);
      if (r == null) continue;
      union = union == null ? r : union.expandToInclude(r);
    }
    if (union == null ||
        union.area > kWarpInputMaxPixels ||
        union.width > kWarpInputMaxEdge ||
        union.height > kWarpInputMaxEdge) {
      return;
    }
    _covGroup[local] = union;
  }

  /// Returns those of [tiles] that have no cached warp result and need the canonical layer.
  List<TileRect> rectsNeedingCanon(List<DocNode> nodes, List<TileRect> tiles, TileRect layer) => [
    for (final t in tiles)
      if (_ck[withHalo(nodes, t, layer)]?.warped == null) t,
  ];

  /// Drops what belongs to one batch ([DocRenderExecutor.renderRegions]): the canonical region,
  /// coverage and snapshot regions. Develop textures, raster assets and stroke indexes stay for the
  /// next batch.
  void endBatch() {
    _setCanon(null);
    _canonRect = null;
    _covGroup.clear();
    for (final img in [for (final c in _covMemo.values) c.image, ..._refineMemo.values, ..._regionKeep]) {
      img.dispose();
    }
    _covMemo.clear();
    _refineMemo.clear();
    _guideMemo?.image.dispose();
    _guideMemo = null;
    _gateGuide?.image.dispose();
    _gateGuide = null;
    _regionKeep.clear();
    for (final c in _ck.values) {
      c.dispose();
    }
    _ck.clear();
  }

  void disposeAll() {
    if (!_disposed) {
      _disposed = true;
      if (!_held) DocRenderExecutor.debugLiveRuns--;
      final prep = _subPrepUs;
      if (prep != null) {
        DocRenderExecutor.debugSubRunsTrace?.call(
          prep.$1 + _subKeysUs,
          prep.$2 + _subKeysUs,
          _subs.length,
          _snapUsed,
        );
      }
    }
    linkStored();
    for (final s in _subs.values) {
      s.disposeAll();
    }
    _subs.clear();
    if (!_pixelsReleased) {
      _pixelsReleased = true;
      pixels?.release();
    }
    _levelMemo?.dispose();
    for (final img in [_canon, _layerInput]) {
      img?.dispose();
    }
    for (final img in _snapshots.values) {
      img?.dispose();
    }
    for (final img in _regionKeep) {
      img.dispose();
    }
    for (final img in _rasterImages.values) {
      img.dispose();
    }
    for (final c in _covMemo.values) {
      c.image.dispose();
    }
    for (final img in _refineMemo.values) {
      img.dispose();
    }
    _guideMemo?.image.dispose();
    _gateGuide?.image.dispose();
    for (final c in _ck.values) {
      c.dispose();
    }
    _devAssets?.dispose();
  }

  // ---- Canonical space C ----

  /// Returns the source on [canonFrame], halved level by level and scaled in a last step if needed.
  /// Cached by source identity and size ([CacheKind.sourceLevel]).
  ///
  /// The cached image is not detached ([detachImage]): on Skia it keeps only the source, which is
  /// alive anyway, and the levels in between, while detaching costs more than downsampling again.
  Future<ui.Image> _sourceLevel() async {
    final tw = canonFrame.width, th = canonFrame.height;
    final whole = source.imageRect;
    if (whole != null && whole.width == tw && whole.height == th) return source.image!.clone();
    if (batched) {
      // Batched: reduced once per request, not detached either.
      return (_levelMemo ??= await _makeSourceLevel()).clone();
    }
    return _makeSourceLevel();
  }

  /// Canonical source level kept for this request when [batched].
  ui.Image? _levelMemo;

  Future<ui.Image> _makeSourceLevel() async {
    final tw = canonFrame.width, th = canonFrame.height;
    final key = DocRenderExecutor._levelKey(source, tw, th);
    if (checkpoints) {
      final hit = fetch(CacheKind.sourceLevel, key);
      if (hit != null) return hit;
    }
    var layer = source.imageRect;
    final px = pixels;
    if (px != null && (layer == null || layer.width < tw || layer.height < th)) {
      // Finer than the image at hand: compute it from the full-size pixels.
      final level = await _levelFromPixels(px, tw, th);
      if (checkpoints) store(CacheKind.sourceLevel, key, level.clone(), priority: CachePriority.normal);
      return level;
    }
    if (layer == null) throw StateError('the source has neither an image nor pixels');
    var img = source.image!;
    var owned = false;
    for (var i = pyramidLevelAbove(layer.width, layer.height, tw, th); i > 0; i--) {
      // 2×2 averages by texel index, bit-identical to the same level built in blocks from full-size
      // pixels.
      final next = await pyramidDown(shaders, img, layer: layer);
      if (owned) img.dispose();
      img = next;
      owned = true;
      layer = TileRect(0, 0, (layer!.width + 1) ~/ 2, (layer.height + 1) ~/ 2);
    }
    final size = TileRect(0, 0, tw, th);
    if (layer != size) {
      final next = await scaleLevel(shaders, img, layer: layer!, size: size);
      if (owned) img.dispose();
      img = next;
      owned = true;
    }
    if (checkpoints) store(CacheKind.sourceLevel, key, img.clone(), priority: CachePriority.normal);
    return img;
  }

  /// Reduces [px] to a whole [tw]×[th] layer ([pyramidLevelFromPixels]), uploading block by block.
  ///
  /// A size that is not a pyramid level is scaled in a last step ([scaleLevel]). The whole layer at
  /// full size is needed only by whole-layer renders and throws `TextureTooLarge` when it does not
  /// fit; tiled renders use [_sourceOn].
  ///
  /// With [yieldingBlock], there is a [step] between blocks and before scaling. Other renders must
  /// not yield more often: it slows down painting.
  Future<ui.Image> _levelFromPixels(SourcePixels px, int tw, int th) async {
    final m = pyramidLevelAbove(px.width, px.height, tw, th);
    final from = pyramidLevelSize(px.width, px.height, m);
    final level = await pyramidLevelFromPixels(
      shaders,
      px,
      m,
      block: yieldingBlock ?? DocRenderExecutor.sourceBlock,
      checkCancelled: checkCancelled,
      checkpoint: yieldingBlock == null ? null : step,
      blockLevel0: yieldingBlock != null,
    );
    if (from.width == tw && from.height == th) return level;
    try {
      if (yieldingBlock != null) await step();
      return await scaleLevel(
        shaders,
        level,
        layer: TileRect(0, 0, from.width, from.height),
        size: TileRect(0, 0, tw, th),
      );
    } finally {
      level.dispose();
    }
  }

  /// Returns a part of the source on the canonical layer that contains [need], and its rectangle.
  /// The caller disposes the image.
  ///
  /// Returns the whole layer when it exists or can be reduced from the image at hand. A finer layer
  /// is computed from [CanonicalSource.pixels]: only the region, aligned outward to
  /// [_kSourceRegionAlign], is uploaded and reduced, and it is cached by region.
  Future<({ui.Image image, TileRect rect})> _sourceOn(TileRect need) async {
    final sw = Stopwatch()..start();
    try {
      return await _sourceOnTimed(need);
    } finally {
      debugSourceUs += sw.elapsedMicroseconds;
    }
  }

  /// Time in µs that this run spent in [_sourceOn].
  int debugSourceUs = 0;

  /// Block size for uploads from full-size pixels, with a yield between blocks, or null for no
  /// yielding. Set for the spot heal search and source prefetch, which run alongside visible tiles
  /// and live sessions.
  int? yieldingBlock;

  Future<({ui.Image image, TileRect rect})> _sourceOnTimed(TileRect need) async {
    final layer = TileRect(0, 0, canonFrame.width, canonFrame.height);
    final px = pixels;
    final whole = source.imageRect;
    if (px == null ||
        need == layer ||
        (whole != null && whole.width >= layer.width && whole.height >= layer.height)) {
      return (image: await _sourceLevel(), rect: layer);
    }
    final m = _canonLevel;
    return _levelRegion(layer, need, (r) async {
      if (m != null) return _pixelRegion(px, m, r);
      // Not a pyramid level: scale from the coarsest level that is not smaller, using only the part
      // that is read.
      final from = pyramidLevelAbove(px.width, px.height, layer.width, layer.height);
      final size = pyramidLevelSize(px.width, px.height, from);
      final level = TileRect(0, 0, size.width, size.height);
      final src = await _levelRegion(
        level,
        scaleLevelReads(r, layer: level, size: layer),
        (r) => _pixelRegion(px, from, r),
      );
      try {
        return await scaleLevel(shaders, src.image, layer: level, size: layer, inRect: src.rect, out: r);
      } finally {
        src.image.dispose();
      }
    });
  }

  Future<ui.Image> _pixelRegion(SourcePixels px, int m, TileRect r) => pyramidLevelFromPixels(
    shaders,
    px,
    m,
    block: yieldingBlock ?? DocRenderExecutor.sourceBlock,
    checkCancelled: checkCancelled,
    checkpoint: yieldingBlock == null ? null : step,
    blockLevel0: yieldingBlock != null,
    region: r,
  );

  /// Returns a part of the reduced source of size [layer] that contains [need]: the whole layer or
  /// a region from the cache, otherwise a region aligned outward to [_kSourceRegionAlign], computed
  /// by [make] and cached.
  Future<({ui.Image image, TileRect rect})> _levelRegion(
    TileRect layer,
    TileRect need,
    Future<ui.Image> Function(TileRect rect) make,
  ) async {
    final levelKey = DocRenderExecutor._levelKey(source, layer.width, layer.height);
    if (checkpoints) {
      final whole = fetch(CacheKind.sourceLevel, levelKey);
      if (whole != null) return (image: whole, rect: layer);
      final found = cache!.findRegion(CacheKind.sourceLevel, levelKey, need, guest: guest, forSnapshot: _outer != null);
      if (found != null) {
        _canonUsed.add((CacheKind.sourceLevel, found.key));
        return (image: found.image, rect: found.rect);
      }
    }
    final r = _snapOut(need, _kSourceRegionAlign).intersect(layer);
    final img = await make(r);
    if (checkpoints) {
      final key = contentKey(['levelRegion', levelKey, r.left, r.top, r.right, r.bottom]);
      _canonUsed.add((CacheKind.sourceLevel, key));
      storeRegion(CacheKind.sourceLevel, key, levelKey, r, img.clone());
    }
    return (image: img, rect: r);
  }

  static const int _kSourceRegionAlign = 512;
  static const int _kDenoisedAlign = 256;

  /// Returns [out] of the canonical layer, denoised at full size and halved down to this level
  /// ([denoiseMode] 1, level m ≥ 1).
  ///
  /// Works in blocks on the [DocRenderExecutor.sourceBlock] grid. Each block uploads its part of
  /// the source plus the denoise halo, denoises with L0 parameters and is halved m times. The
  /// result is bit-identical however it is split.
  ///
  /// Each finished block is cached (`CacheKind.denoised`), so an interrupted preview continues
  /// where it stopped. A block that is cached on a finer level is halved from that one
  /// ([_denoisedFromFiner]).
  Future<ui.Image> _denoisedFromFull(DocDenoiseNode n, TileRect out) async {
    final m = _canonLevel!;
    assert(m >= 1);
    final fw = doc.source.width, fh = doc.source.height;
    final full = TileRect(0, 0, fw, fh);
    final layerKey = TileKeyer.baseKeyOf(sourceKey, canonFrame, n, denoiseMode: 1);
    if (checkpoints) {
      final found = cache!.findRegion(CacheKind.denoised, layerKey, out, guest: guest);
      if (found != null) {
        _canonUsed.add((CacheKind.denoised, found.key));
        if (found.rect == out) return found.image;
        try {
          return await cropRegion(found.image, found.rect, out);
        } finally {
          found.image.dispose();
        }
      }
    }
    final halo = DenoisePlan.of(n, 1.0).halo;
    final block = DocRenderExecutor.sourceBlock;
    assert(block % (1 << m) == 0);
    final r0 = TileRect(out.left << m, out.top << m, math.min(out.right << m, fw), math.min(out.bottom << m, fh));
    final parts = <(ui.Image, TileRect)>[];
    try {
      for (var by = r0.top - r0.top % block; by < r0.bottom; by += block) {
        for (var bx = r0.left - r0.left % block; bx < r0.right; bx += block) {
          await step();
          // Needed part of this block. Its edges are multiples of 2^m or image edges, so it reduces
          // to whole pixels of [out].
          final b = TileRect(
            math.max(bx, r0.left),
            math.max(by, r0.top),
            math.min(bx + block, r0.right),
            math.min(by + block, r0.bottom),
          );
          final part = TileRect(b.left >> m, b.top >> m, _ceilShift(b.right, m), _ceilShift(b.bottom, m));
          ui.Image? img;
          if (checkpoints) {
            final found = cache!.findRegion(CacheKind.denoised, layerKey, part, guest: guest);
            if (found != null) {
              _canonUsed.add((CacheKind.denoised, found.key));
              parts.add((found.image, found.rect));
              continue;
            }
            var finer = await _denoisedFromFiner(n, part);
            if (finer != null) {
              try {
                finer = await detachImage(finer);
                final key = contentKey(['denoised', layerKey, part.left, part.top, part.right, part.bottom]);
                _canonUsed.add((CacheKind.denoised, key));
                storeRegion(CacheKind.denoised, key, layerKey, part, finer.clone());
              } catch (_) {
                finer?.dispose();
                rethrow;
              }
              parts.add((finer, part));
              continue;
            }
          }
          // Input of the full-size denoise of this block: the source pixels on the block expanded
          // by the halo.
          final inR = b.inflate(halo).intersect(full);
          final whole = source.image;
          final px = pixels;
          final ui.Image src;
          final TileRect srcRect;
          if (px != null) {
            src = await px.upload(inR);
            srcRect = inR;
          } else {
            src = whole!.clone();
            srcRect = full;
          }
          try {
            ex.debugFullDenoiseBlocks++;
            img = await _denoise(n, src, inRect: srcRect, outRect: b, fullSize: true);
          } finally {
            src.dispose();
          }
          var rect = b;
          var lw = fw, lh = fh;
          try {
            for (var i = 0; i < m; i++) {
              final next = TileRect(rect.left ~/ 2, rect.top ~/ 2, (rect.right + 1) ~/ 2, (rect.bottom + 1) ~/ 2);
              final down = await pyramidDown(
                shaders,
                img!,
                inRect: rect,
                layer: TileRect(0, 0, lw, lh),
                outRect: next,
              );
              img.dispose();
              img = down;
              rect = next;
              lw = (lw + 1) ~/ 2;
              lh = (lh + 1) ~/ 2;
            }
          } catch (_) {
            img?.dispose();
            rethrow;
          }
          assert(rect == part, '$rect ≠ $part');
          if (checkpoints) {
            img = await detachImage(img!);
            final key = contentKey(['denoised', layerKey, part.left, part.top, part.right, part.bottom]);
            _canonUsed.add((CacheKind.denoised, key));
            storeRegion(CacheKind.denoised, key, layerKey, part, img.clone());
          }
          parts.add((img!, part));
        }
      }
      if (parts.length == 1 && parts.single.$2 == out) {
        final only = parts.removeLast();
        return only.$1;
      }
      var result = await assembleRegion(out, parts);
      // Also store the whole range, which evicts the blocks it contains. Later requests for any
      // part of this level then hit.
      if (checkpoints && out.area <= DocRenderExecutor.kDenoisedCacheMaxPixels) {
        result = await detachImage(result);
        final key = contentKey(['denoised', layerKey, out.left, out.top, out.right, out.bottom]);
        _canonUsed.add((CacheKind.denoised, key));
        storeRegion(CacheKind.denoised, key, layerKey, out, result.clone());
      }
      return result;
    } finally {
      for (final p in parts) {
        p.$1.dispose();
      }
    }
  }

  /// Returns [part] of the canonical layer (level m) from a cached **finer level** of the same
  /// denoise, or null.
  ///
  /// Level j (1 ≤ j < m) is the full-size denoise halved j times, so halving it m − j more times
  /// gives level m. Reduction and dither depend only on texel indices, so the result is
  /// bit-identical to computing it from full size.
  ///
  /// This serves the histogram and the color picker, whose coarser layers would otherwise repeat
  /// the full-size denoise. The key of level j is that of a non-transient render with a full-size
  /// source ([denoiseMode] 1). A result denoised directly on that level during a drag has another
  /// key and is not used.
  Future<ui.Image?> _denoisedFromFiner(DocDenoiseNode n, TileRect part) async {
    final m = _canonLevel!;
    for (var j = m - 1; j >= 1; j--) {
      final frame = DocRenderExecutor.levelFrame(doc.source, j);
      final layerKey = TileKeyer.baseKeyOf(
        DocRenderExecutor.sourceKeyFor(source, frame.width, frame.height),
        frame,
        n,
        denoiseMode: 1,
      );
      if (!cache!.hasRegionOf(CacheKind.denoised, layerKey)) continue;
      // Range of [part] on level m − s.
      TileRect at(int s, int w, int h) =>
          TileRect(part.left << s, part.top << s, math.min(part.right << s, w), math.min(part.bottom << s, h));
      var lw = frame.width, lh = frame.height;
      final found = cache!.findRegion(CacheKind.denoised, layerKey, at(m - j, lw, lh), guest: guest);
      if (found == null) continue;
      var img = found.image;
      var rect = found.rect;
      try {
        for (var s = m - j - 1; s >= 0; s--) {
          final next = at(s, (lw + 1) ~/ 2, (lh + 1) ~/ 2);
          final down = await pyramidDown(shaders, img, inRect: rect, layer: TileRect(0, 0, lw, lh), outRect: next);
          img.dispose();
          img = down;
          rect = next;
          lw = (lw + 1) ~/ 2;
          lh = (lh + 1) ~/ 2;
        }
      } catch (_) {
        img.dispose();
        rethrow;
      }
      assert(rect == part, '$rect ≠ $part');
      ex.debugFinerDenoiseBlocks++;
      return img;
    }
    return null;
  }

  static int _ceilShift(int v, int m) => (v + (1 << m) - 1) >> m;

  /// Returns [out] of the canonical layer after denoise. The input is the source on [out] expanded
  /// by the halo ([_sourceOn]).
  Future<ui.Image> _denoiseOn(DocDenoiseNode n, TileRect out) async {
    if (denoiseMode == 1) return _denoisedFromFull(n, out);
    final layer = TileRect(0, 0, canonFrame.width, canonFrame.height);
    final halo = DenoisePlan.of(n, denoiseLodScale).halo;
    final src = await _sourceOn(out.inflate(halo).intersect(layer));
    try {
      return await _denoise(n, src.image, inRect: src.rect, outRect: out);
    } finally {
      src.image.dispose();
    }
  }

  /// Runs denoise. [input] covers [inRect] of the canonical layer and the output covers [outRect];
  /// null means the whole layer.
  ///
  /// [inRect] must contain [outRect] expanded by [denoiseHalo], clipped to the layer. Neighbors are
  /// read by texel index of the layer and clamped to it, so the result is bit-identical to a
  /// whole-layer denoise.
  ///
  /// Chroma is denoised at low resolution ([DenoisePlan], factor f):
  /// - `denoise_chroma_down` averages the chroma of each f×f block. Skipped when f = 1.
  /// - `denoise_chroma` runs the bilateral filter at low resolution.
  /// - `denoise` filters luma and upsamples the chroma guided by it.
  /// The low-resolution grid is anchored at the layer origin, and the first two passes draw only
  /// the blocks that [outRect] needs.
  ///
  /// With [fullSize], runs on the full-size grid of the source with L0 parameters
  /// ([_denoisedFromFull]) instead of on the canonical layer.
  Future<ui.Image> _denoise(
    DocDenoiseNode n,
    ui.Image input, {
    TileRect? inRect,
    TileRect? outRect,
    bool fullSize = false,
  }) async {
    final layer = fullSize
        ? TileRect(0, 0, doc.source.width, doc.source.height)
        : TileRect(0, 0, canonFrame.width, canonFrame.height);
    final inR = inRect ?? layer;
    final out = outRect ?? layer;
    assert(isWide(input, inR.width) == wide && input.height == inR.height);
    // L0 pixels of C per canonical pixel. Determines the spatial kernels, range sigmas and the
    // low-resolution factor.
    final plan = DenoisePlan.of(n, fullSize ? 1.0 : denoiseLodScale);
    assert(inR.contains(out.inflate(plan.halo).intersect(layer)), 'denoise input $inR does not contain $out expanded by ${plan.halo}');
    assert(() {
      if (ex.debugDenoiseRects.length >= 64) ex.debugDenoiseRects.removeAt(0);
      ex.debugDenoiseRects.add(out);
      return true;
    }());
    final f = plan.factor;
    final low = TileRect(0, 0, (layer.width + f - 1) ~/ f, (layer.height + f - 1) ~/ f);
    ui.Image? chroma;
    var chromaRect = const TileRect(0, 0, 1, 1);
    try {
      if (plan.hasColor) {
        // The last pass reads bilinear neighbors at low resolution: align [out] outward to f and
        // expand by one block.
        chromaRect = TileRect(
          out.left ~/ f - 1,
          out.top ~/ f - 1,
          (out.right + f - 1) ~/ f + 1,
          (out.bottom + f - 1) ~/ f + 1,
        ).intersect(low);
        if (f > 1) {
          final downRect = chromaRect.inflate(plan.chromaTaps).intersect(low);
          final a = NamedUniforms.of(shaders, ShaderId.denoiseChromaDown, wide: wide);
          a.vec4('uInRect', inR.left.toDouble(), inR.top.toDouble(), inR.width.toDouble(), inR.height.toDouble());
          a.vec4('uValidRect', 0, 0, layer.width.toDouble(), layer.height.toDouble());
          a.float('uFactor', f.toDouble());
          a.sampler('uImage', input);
          a.debugExpectAll(shaderUniformNames[ShaderId.denoiseChromaDown]!);
          // Twice as wide: low-resolution pixel (I, J) stores chroma in texel (2I, J) and luma in
          // (2I + 1, J).
          final down = await passToRect(
            a,
            TileRect(2 * downRect.left, downRect.top, 2 * downRect.right, downRect.bottom),
            wide: false,
          );
          try {
            chroma = await _denoiseChroma(plan, down, downRect, chromaRect, low, direct: false);
          } finally {
            down.dispose();
          }
        } else {
          chroma = await _denoiseChroma(plan, input, inR, chromaRect, low, direct: true);
        }
      }
      final u = NamedUniforms.of(shaders, ShaderId.denoise, wide: wide);
      u.vec4('uInRect', inR.left.toDouble(), inR.top.toDouble(), inR.width.toDouble(), inR.height.toDouble());
      u.vec4('uValidRect', 0, 0, layer.width.toDouble(), layer.height.toDouble());
      u.vec4Array('uLumaKernel', plan.lumaKernel);
      u.float('uLumaTaps', plan.lumaTaps.toDouble());
      // 1 / (2σ²) depends only on uniforms, so it is computed here and not in the shader
      // (float32.dart).
      u.float('uLumaInv2s2', f32Inv2Sigma2(plan.lumaSigma));
      u.float('uLuma', plan.lumaMix);
      u.vec4(
        'uChromaRect',
        chromaRect.left.toDouble(),
        chromaRect.top.toDouble(),
        chromaRect.width.toDouble(),
        chromaRect.height.toDouble(),
      );
      u.vec2('uLowSize', low.width.toDouble(), low.height.toDouble());
      u.float('uFactor', f.toDouble());
      u.vec2('uGuide', plan.guide.luma, plan.guide.chroma);
      u.float('uColor', plan.hasColor ? plan.colorMix : 0.0);
      bindDither(u, DitherSalt.denoise);
      u.sampler('uImage', input);
      u.sampler('uChroma', chroma ?? blankSamplerImage());
      u.debugExpectAll(shaderUniformNames[ShaderId.denoise]!);
      return await passToRect(u, out);
    } finally {
      chroma?.dispose();
    }
  }

  /// Runs the chroma bilateral filter of denoise, cross-guided by luma, on [rect] of the
  /// low-resolution layer [low].
  ///
  /// [input] covers [inRect] of that layer. It is the double-width output of the downsampling pass
  /// (chroma and luma), or with [direct] the RGB of the canonical layer, which is the
  /// low-resolution layer when f = 1.
  Future<ui.Image> _denoiseChroma(
    DenoisePlan plan,
    ui.Image input,
    TileRect inRect,
    TileRect rect,
    TileRect low, {
    required bool direct,
  }) {
    final u = NamedUniforms.of(shaders, ShaderId.denoiseChroma, wide: wide);
    u.vec4('uInRect', inRect.left.toDouble(), inRect.top.toDouble(), inRect.width.toDouble(), inRect.height.toDouble());
    u.vec4('uValidRect', 0, 0, low.width.toDouble(), low.height.toDouble());
    u.vec4Array('uKernel', plan.chromaKernel);
    u.float('uTaps', plan.chromaTaps.toDouble());
    u.vec2('uInv2s2', f32Inv2Sigma2(plan.chromaSigma.chroma), f32Inv2Sigma2(plan.chromaSigma.luma));
    u.float('uDirect', direct ? 1.0 : 0.0);
    u.sampler('uImage', input);
    u.debugExpectAll(shaderUniformNames[ShaderId.denoiseChroma]!);
    return passToRect(u, rect, wide: false);
  }

  /// L0 pixels of C per canonical pixel (`uLodScale` of denoise).
  double get denoiseLodScale => canonFrame.extent.width / canonFrame.width;

  /// Pixel range of the source [0, W]×[0, H] on the canonical canvas.
  ui.Rect get _sourcePixels => ui.Rect.fromLTRB(
    canonFrame.toPixelX(0),
    canonFrame.toPixelY(0),
    canonFrame.toPixelX(doc.source.width.toDouble()),
    canonFrame.toPixelY(doc.source.height.toDouble()),
  );

  Future<void> _retouch(RetouchSegmentNode n) async {
    final input = _canon!;
    if (n.firstOfLayer && n.layer.opacity < 1) {
      _layerInput?.dispose();
      _layerInput = input.clone();
    }
    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder);
    canvas.drawImage(input, ui.Offset.zero, ui.Paint());
    final layer = TileRect(0, 0, canonFrame.width, canonFrame.height);
    final ctx = RetouchPaintContext(
      shaders: shaders,
      rasterizer: ex._raster,
      canvas: canvas,
      input: input,
      inputRect: layer,
      frame: canonFrame,
      sourcePixels: _sourcePixels,
      snapshot: (id, _) async {
        final img = await _snapshot(id);
        return img == null ? null : (image: img, rect: layer);
      },
      membranes: !patchCache || !_hasMembranes(n)
          ? null
          : (s, compute) => _membranesFor(plan!.membraneKeys[s], compute),
    );
    ui.Image out;
    try {
      for (final s in n.strokes) {
        await retouchRuntimeFor(s.toolId)!.paint(ctx, s);
      }
      final pic = recorder.endRecording();
      try {
        out = await rasterizePass(pic, input.width, input.height);
      } finally {
        pic.dispose();
      }
    } finally {
      for (final img in ctx.keepAlive) {
        img.dispose();
      }
    }
    _setCanon(out);
    final layerInput = _layerInput;
    if (n.lastOfLayer && layerInput != null) {
      // Layer opacity: mix(layer input, layer result, opacity), only inside the rectangles that
      // strokes of this layer wrote, as the mix patches of region renders do. Elsewhere both are
      // equal, but on Impeller x·α + x·(1 − α) does not always round back to x.
      final result = _canon!;
      final clip = ui.Path();
      for (final u in plan!.units) {
        if (!u.isMix && u.layer == n.layer.id) clip.addRect(u.rect.toRect());
      }
      final blended = await drawToImage(result.width, result.height, (c) {
        c.drawImage(layerInput, ui.Offset.zero, ui.Paint());
        c.save();
        c.clipPath(clip, doAntiAlias: false);
        c.drawImage(
          result,
          ui.Offset.zero,
          ui.Paint()..color = ui.Color.fromRGBO(0, 0, 0, n.layer.opacity.clamp(0.0, 1.0)),
        );
        c.restore();
      });
      _setCanon(blended);
      layerInput.dispose();
      _layerInput = null;
    }
  }

  /// Returns the retouched image of a snapshot on the same frame, for the history brush.
  ///
  /// The sub-graph of the snapshot contains only denoise and retouch layers. A history brush inside
  /// a snapshot can only refer to earlier snapshots (others count as missing), so the recursion
  /// ends.
  ///
  /// The nested render inherits this request, including [transient], cancellation, yielding, cache
  /// and priority. Its denoise mode then matches this render, region renders ([_snapshotRegion])
  /// and [_snapshotKey], and its results are cached.
  Future<ui.Image?> _snapshot(NodeId id) async {
    if (_snapshots.containsKey(id)) return _snapshots[id];
    final sub = doc.snapshotDocument(id);
    ui.Image? img;
    if (sub != null) {
      final r = await ex._render(
        // Batched renders (export) never get here: they go by region ([_snapshotRegion]). Their
        // cache holds only patches and membranes.
        cache: batched ? null : cache,
        priority: priority,
        DocRenderRequest(
          document: sub,
          purpose: DocPurpose.historySnapshot,
          source: source,
          canonicalFrame: canonFrame,
          transient: transient,
          isCancelled: cancelled,
          pause: pause,
          yielding: yieldAtSteps,
        ),
      );
      img = r.image;
    }
    _snapshots[id] = img;
    return img;
  }

  // ---- Canonical space by region ([renderTiles]) ----

  static bool _hasMembranes(DocNode n) =>
      n is RetouchSegmentNode &&
      n.strokes.any((s) => retouchRuntimeFor(s.toolId)?.hasMembranes ?? false);

  /// Returns the plan of the retouch segments of [doc] on the canonical frame. [prefix] is a
  /// leading part of the graph of [doc]. Memoized on the retouch layers ([_DocDerived]), so
  /// documents that differ only in develop or local adjustments share it.
  RetouchPlan _planFor(EditDocument doc, Iterable<DocNode> prefix) {
    final denoise = prefix.whereType<DocDenoiseNode>().firstOrNull;
    final segments = prefix.whereType<RetouchSegmentNode>().toList();
    final baseKey = TileKeyer.baseKeyOf(sourceKey, canonFrame, denoise, denoiseMode: denoiseMode);
    RetouchPlan build() => RetouchPlan.build(
      segments: segments,
      frame: canonFrame,
      baseKey: baseKey,
      snapshotKey: (id) => _snapshotKey(doc, id),
    );
    if (!DocRenderExecutor.debugDocMemo) return build();
    // The segments follow from the retouch layers and the snapshot table, and only a leading part
    // is used, so their count identifies them. Snapshot keys change with the denoise mode.
    return _DocDerived.of(doc.retouch).plan((
      doc.snapshots,
      canonFrame,
      baseKey,
      denoiseMode,
      segments.length,
      retouchPieceLimits,
    ), build);
  }

  /// Returns the content key of a snapshot that a history brush refers to. Covers the snapshot, all
  /// earlier ones (it can only refer to those) and the denoise mode.
  ///
  /// When a snapshot or an earlier one has denoise, its pixels on this layer depend on
  /// [denoiseMode]. The base key of a document without denoise does not contain the mode
  /// ([TileKeyer.baseKeyOf]), so it is added here. Otherwise a normal render could reuse history
  /// brush patches computed during a drag, by `prewarmIntermediates`, or before the full-size
  /// pixels arrived.
  int _snapshotKey(EditDocument doc, NodeId id) {
    final snap = doc.snapshots[id];
    if (snap is! HistorySnapshot) return 0;
    final earlier = [
      for (final e in doc.snapshots.values)
        if (e is HistorySnapshot && e.at.isBefore(snap.at)) e,
    ];
    final denoises = DocGraphBuilder.denoises(snap.develop) || earlier.any((e) => DocGraphBuilder.denoises(e.develop));
    return retouchKey([
      'snapshot',
      snap.fp,
      [for (final e in earlier) e.fp],
      if (denoises) denoiseMode,
    ]);
  }

  /// Returns the heal membranes for [key] from the cache when [patchCache] is set, otherwise from
  /// [compute]. The caller owns the images.
  Future<List<ui.Image>> _membranesFor(int? key, Future<List<ui.Image>> Function() compute) async {
    if (!patchCache || key == null) {
      ex.debugMembranesComputed++;
      return compute();
    }
    final k0 = contentKey(['membrane', key, 0]), k1 = contentKey(['membrane', key, 1]);
    final a = fetch(CacheKind.membrane, k0);
    final b = fetch(CacheKind.membrane, k1);
    if (a != null && b != null) {
      ex.debugMembraneHits++;
      return [a, b];
    }
    a?.dispose();
    b?.dispose();
    ex.debugMembranesComputed++;
    // Membranes outlive this render, so detach them.
    final pair = [for (final img in await compute()) await detachImage(img)];
    store(CacheKind.membrane, k0, pair[0].clone(), priority: CachePriority.normal);
    store(CacheKind.membrane, k1, pair[1].clone(), priority: CachePriority.normal);
    return pair;
  }

  /// Whether part [r] of the canonical layer fits in a texture. If the whole layer fits, every part
  /// does.
  ///
  /// A pixel of a wide image takes two texels. Source regions are aligned outward ([_levelRegion]);
  /// denoised ones are aligned and then expanded by the halo ([_canonRegionOf]). [denoise] is the
  /// denoise node of a snapshot.
  bool _canonFits(TileRect r, [DocDenoiseNode? denoise]) {
    final n = denoise ?? _denoiseNode;
    final read = n == null ? r : _snapOut(r, _kDenoisedAlign).inflate(DenoisePlan.of(n, denoiseLodScale).halo);
    final up = _snapOut(read, _kSourceRegionAlign).intersect(_canonLayer);
    return GpuLimits.fits(wide ? up.width * 2 : up.width, up.height);
  }

  /// Whether [r], joined from several rectangles, is too large to prepare at once.
  /// [prepareCanonRegion] then reads the whole layer.
  static bool _canonTooLarge(TileRect r) =>
      r.area > kWarpInputMaxPixels || r.width > kWarpInputMaxEdge || r.height > kWarpInputMaxEdge;

  /// Splits [items] to draw into batches, each with its own canonical region
  /// ([prepareCanonRegion]). [rectOf] gives the rectangle in the output layer. Call [endBatch]
  /// between batches.
  ///
  /// A single batch is enough when the whole layer fits in a texture, since a region that is too
  /// large then falls back to it. Otherwise (very wide photos, and wide images at two texels per
  /// pixel) the joined region of each batch stays within [kWarpInputMaxPixels] texels. Keeps the
  /// given order.
  List<List<T>> canonBatches<T>(
    List<DocNode> nodes,
    List<T> items,
    TileRect Function(T item) rectOf,
    TileRect layer,
  ) {
    if (items.length < 2 || _canonFits(_canonLayer)) return [items];
    final batches = <List<T>>[];
    final reads = <TileRect?>[];
    for (final item in items) {
      final r = keys.canonReads(withHalo(nodes, rectOf(item), layer));
      var at = -1;
      if (r != null) {
        at = reads.indexWhere((u) {
          if (u == null) return false;
          final both = u.expandToInclude(r);
          return !_canonTooLarge(both) && _canonFits(both) && (wide ? 2 : 1) * both.area <= kWarpInputMaxPixels;
        });
      }
      if (at < 0) {
        batches.add([item]);
        reads.add(r);
      } else {
        batches[at].add(item);
        reads[at] = reads[at]!.expandToInclude(r!);
      }
    }
    return batches;
  }

  /// Runs the canonical-space nodes only on region R0, the union of what [outRects] read through
  /// the warp, and stores the result in [_canon] and [_canonRect]. Call it before rendering tiles.
  /// [outRects] are pixel rectangles of the output layer [outLayer].
  ///
  /// - With only a source, uses its level directly.
  /// - With denoise or retouch, composites R0 from the base (the source level, denoised on the
  ///   needed region if any) and the stroke patches that touch it ([_canonRegionOf]). A patch is
  ///   the full result of a stroke, or a piece of a long one, on its coverage rectangle. It is
  ///   cached by [RetouchUnit.key], so panning, develop edits and new strokes elsewhere reuse it.
  ///
  /// R0 is the whole layer when a tile has no conservative input region or R0 exceeds the limit.
  Future<void> prepareCanonRegion(List<DocNode> nodes, List<TileRect> outRects, TileRect outLayer) async {
    final prefix = _retouchPrefix(nodes);
    final layer = TileRect(0, 0, canonFrame.width, canonFrame.height);
    // Guide image needed by coverage regions of this batch that are still to be refined. Join it
    // with R0, so that the batch composites and denoises once.
    final guide = _guideUnion(nodes);
    if (outRects.isEmpty && guide == null) {
      // All images after the `warp` came from the cache, so no canonical layer is needed.
      _setCanon(null);
      _canonRect = null;
      return;
    }
    TileRect? r0;
    for (final out in outRects) {
      final r = keys.canonReads(withHalo(nodes, out, outLayer));
      if (r == null) {
        r0 = layer;
        break;
      }
      r0 = r0 == null ? r : r0.expandToInclude(r);
    }
    // When the whole layer does not fit in a texture, keep reading only this region.
    if (outRects.isNotEmpty && (r0 == null || _canonTooLarge(r0) && _canonFits(layer))) r0 = layer;
    if (guide != null && r0 != layer) {
      final u = r0 == null ? guide : r0.expandToInclude(guide);
      if (!_canonTooLarge(u) && _canonFits(u)) r0 = u;
    }
    if (r0 == null) {
      // Needed only as a guide and too large when joined: skip it here and fetch it during
      // refinement ([_guideOn]).
      _setCanon(null);
      _canonRect = null;
      return;
    }
    ex._ran(DocNodeKind.source);
    if (prefix <= 1) {
      // Only a source: use the image of the whole layer directly when it exists. If the full size
      // is only in memory, upload R0 alone.
      final s = await _sourceOn(r0.intersect(layer));
      _setCanon(s.image);
      _canonRect = s.rect == layer ? null : s.rect;
      return;
    }
    final region = await _canonRegionOf(doc, nodes.take(prefix).toList(), r0.intersect(layer));
    _setCanon(region.image);
    _canonRect = region.rect == layer ? null : region.rect;
  }

  /// Computes the canonical-space nodes of [doc] (source, denoise, retouch segments in [prefix]) on
  /// [r0]. Returns the image and its rectangle, which contains [r0] and may be larger when no
  /// retouch stroke touches it. The caller owns the image.
  ///
  /// Bit-identical to a whole-layer render: a patch draws its stroke the same way, on a shifted
  /// canvas with sampling by texel index. The segment input it reads consists of patches from
  /// earlier segments, and it is drawn on top of patches with a lower index ([RetouchPlan]).
  ///
  /// [only] selects the units to composite. Others are ignored, but dependencies of selected units
  /// still apply. Live sessions use it for their checkpoints (`LiveSession`). Pass [knownPlan] when
  /// the plan of [doc] already exists.
  Future<({ui.Image image, TileRect rect})> _canonRegionOf(
    EditDocument doc,
    List<DocNode> prefix,
    TileRect r0, {
    bool Function(RetouchUnit u)? only,
    RetouchPlan? knownPlan,
  }) async {
    final layer = TileRect(0, 0, canonFrame.width, canonFrame.height);
    final denoise = prefix.whereType<DocDenoiseNode>().firstOrNull;
    // The plan of the main document is built once per render; each snapshot sub-document has its
    // own.
    final plan =
        knownPlan ?? (identical(doc, this.doc) ? (this.plan ?? _planFor(doc, prefix)) : _planFor(doc, prefix));
    final units = plan.units;

    // Take the cached patches first, which pins them for this batch, then compute the others in
    // index order.
    final patches = <int, ui.Image>{};
    try {
      final toCompute = <int>[];
      final need = plan.needed(
        [r0],
        have: patchCache ? (u) => cache!.contains(CacheKind.patch, u.key) : null,
        where: only,
      );
      for (final i in need) {
        final hit = patchCache ? fetch(CacheKind.patch, units[i].key) : null;
        if (hit != null) {
          patches[i] = hit;
          ex.debugPatchHits++;
        } else {
          toCompute.add(i);
        }
      }

      // The base: the source level, or its denoised result on a region.
      // - Usually denoise runs once on the bounds of all rectangles involved: R0 and what the units
      //   to compute write and read.
      // - Batched renders (export) denoise only R0. Units that write or read outside it get a small
      //   denoised piece of their own, dropped after use ([pieceLevel]). A clone or heal source can
      //   be far away, and the joined bounds would then approach the whole layer in every batch.
      // The source is also fetched only where needed ([_sourceOn]).
      final ui.Image base;
      final TileRect baseRect;
      var d = r0;
      if (!batched) {
        for (final i in toCompute) {
          final u = units[i];
          d = d.expandToInclude(u.rect);
          if (u.read != null) d = d.expandToInclude(u.read!);
        }
      }
      d = d.intersect(layer);
      // The bounds do not fit in a texture: as in batches, take only R0 and separate pieces for
      // units out of reach.
      if (!_canonFits(d, denoise)) d = r0;
      if (denoise == null) {
        final s = await _sourceOn(d);
        base = s.image;
        baseRect = s.rect;
      } else {
        // The denoised base is a deterministic function of the pixel on the whole layer, so a
        // cached region that contains [d] can be used directly.
        final cacheable = checkpoints && d.area <= DocRenderExecutor.kDenoisedCacheMaxPixels;
        final found = cacheable ? cache!.findRegion(CacheKind.denoised, plan.baseKey, d, guest: guest) : null;
        if (found != null) {
          _canonUsed.add((CacheKind.denoised, found.key));
          base = found.image;
          baseRect = found.rect;
        } else {
          // Align outward, so that the next, slightly different region is still contained.
          final dr = cacheable ? _snapOut(d, _kDenoisedAlign).intersect(layer) : d;
          ex._ran(DocNodeKind.denoise);
          var img = await _denoiseOn(denoise, dr);
          // _denoisedFromFull has already cached the result of denoising at full size.
          if (cacheable && denoiseMode != 1) {
            img = await detachImage(img);
            final regionKey = contentKey(['denoised', plan.baseKey, dr.left, dr.top, dr.right, dr.bottom]);
            _canonUsed.add((CacheKind.denoised, regionKey));
            storeRegion(CacheKind.denoised, regionKey, plan.baseKey, dr, img.clone());
          }
          base = img;
          baseRect = dr;
        }
      }

      var baseOwned = true;
      try {
        for (final i in toCompute) {
          await step();
          final u = units[i];
          // Base for what this unit writes and reads. Fetched separately when one texture cannot
          // hold the bounds of both.
          final pieces = <ui.Image>[];
          Future<({ui.Image image, TileRect rect})> baseOn(TileRect need) async {
            if (baseRect.contains(need)) return (image: base, rect: baseRect);
            // In batches the base covers only R0. This unit takes its own small piece, denoised if
            // needed, dropped after use.
            final s = denoise == null ? await _sourceOn(need) : (image: await _denoiseOn(denoise, need), rect: need);
            pieces.add(s.image);
            return s;
          }

          ui.Image img;
          try {
            final rect = u.rect.intersect(layer), read = u.read?.intersect(layer);
            final both = read == null ? rect : rect.expandToInclude(read);
            final apart = read != null && !_canonFits(both, denoise);
            final b = await baseOn(apart ? rect : both);
            img = u.isMix
                ? await _mixPatch(u, units, patches, b.image, b.rect)
                : await _strokePatch(
                    doc,
                    plan,
                    u,
                    patches,
                    b.image,
                    b.rect,
                    readFrom: apart ? await baseOn(read) : null,
                  );
          } finally {
            for (final piece in pieces) {
              piece.dispose();
            }
          }
          ex.debugPatchesComputed++;
          if (patchCache) {
            // Patches outlive this render, so detach them.
            img = await detachImage(img);
            store(CacheKind.patch, u.key, img.clone(), priority: CachePriority.normal);
          }
          patches[i] = img;
        }
        final over = only == null
            ? plan.overlapping(r0)
            : [for (final i in plan.overlapping(r0)) if (only(units[i])) i];
        if (over.isEmpty && baseRect.contains(r0)) {
          // No patch touches R0, so the result is the base.
          baseOwned = false;
          return (image: base, rect: baseRect);
        }
        return (image: await _composite(r0, over, units, patches, base, baseRect), rect: r0);
      } finally {
        if (baseOwned) base.dispose();
      }
    } finally {
      for (final img in patches.values) {
        img.dispose();
      }
    }
  }

  /// Returns [r] aligned outward to multiples of [grid].
  static TileRect _snapOut(TileRect r, int grid) {
    int down(int v) => v - v % grid; // % is never negative in Dart for a positive divisor
    int up(int v) => down(v + grid - 1);
    return TileRect(down(r.left), down(r.top), up(r.right), up(r.bottom));
  }

  /// Composites the base and the patches [deps] on [rect] of the layer. Later patches cover earlier
  /// ones.
  Future<ui.Image> _composite(
    TileRect rect,
    List<int> deps,
    List<RetouchUnit> units,
    Map<int, ui.Image> patches,
    ui.Image base,
    TileRect baseRect,
  ) => drawToRect(rect, (c) => _drawUnder(c, deps, units, patches, base, baseRect), wide: wide);

  /// Draws the base and the patches [deps] in layer coordinates. Copies bytes exactly: integer
  /// positions, nearest neighbor, src.
  static void _drawUnder(
    ui.Canvas c,
    List<int> deps,
    List<RetouchUnit> units,
    Map<int, ui.Image> patches,
    ui.Image base,
    TileRect baseRect,
  ) {
    drawPixels(c, base, baseRect);
    for (final d in deps) {
      drawPixels(c, patches[d]!, units[d].rect);
    }
  }

  /// Draws [under], the content before the stroke, and then stroke [s] clipped to [clip], on [rect]
  /// of the layer. For the other parameters see [RetouchPaintContext].
  Future<ui.Image> _paintStroke(
    TileRect rect,
    RetouchStroke s, {
    required void Function(ui.Canvas c) under,
    required ui.Image input,
    required TileRect inputRect,
    required TileRect? clip,
    required Future<RetouchSnapshotImage?> Function(NodeId id, TileRect rect) snapshot,
    required Future<List<ui.Image>> Function(RetouchStroke s, Future<List<ui.Image>> Function() compute)? membranes,
    bool deferred = false,
    StrokeFold? fold,
  }) async {
    final kept = <ui.Image>[];
    try {
      return await drawToRect(rect, wide: wide, deferred: deferred, (canvas) async {
        under(canvas);
        final ctx = RetouchPaintContext(
          shaders: shaders,
          rasterizer: ex._raster,
          canvas: canvas,
          input: input,
          inputRect: inputRect,
          frame: canonFrame,
          sourcePixels: _sourcePixels,
          clip: clip,
          snapshot: snapshot,
          membranes: membranes,
          deferred: deferred,
          fold: fold,
          under: wide ? (r) => drawToRect(r, under, wide: true, deferred: deferred) : null,
          keepAlive: kept,
        );
        await retouchRuntimeFor(s.toolId)!.paint(ctx, s);
      });
    } finally {
      for (final img in kept) {
        img.dispose();
      }
    }
  }

  /// Mixes [over], of the size of [rect], into [under] with [opacity] on [rect] of the layer. With
  /// [on] and [around] the result has the size of [on], and shows [around] outside [rect].
  Future<ui.Image> _mixOver(
    TileRect rect,
    void Function(ui.Canvas c) under,
    ui.Image over,
    double opacity, {
    TileRect? on,
    void Function(ui.Canvas c)? around,
    bool deferred = false,
  }) async {
    if (!wide) {
      return drawToRect(on ?? rect, deferred: deferred, (c) {
        around?.call(c);
        c.clipRect(rect.toRect(), doAntiAlias: false);
        under(c);
        drawPixels(c, over, rect, blend: ui.BlendMode.srcOver, opacity: opacity);
      });
    }
    final below = await drawToRect(rect, under, wide: true, deferred: deferred);
    final all = await drawToImage(1, 1, (c) => c.drawColor(const ui.Color(0xFFFFFFFF), ui.BlendMode.src));
    final ui.Image mixed;
    try {
      mixed = await mixWide(shaders, below, over, all, opacity: opacity, deferred: deferred);
    } finally {
      below.dispose();
      all.dispose();
    }
    if (on == null) return mixed;
    try {
      return await drawToRect(on, wide: true, deferred: deferred, (c) {
        around?.call(c);
        drawPixels(c, mixed, rect);
      });
    } finally {
      mixed.dispose();
    }
  }

  /// Computes the patch of a stroke or a piece of one.
  ///
  /// Draws the content before the stroke (the base and [RetouchUnit.dst]) on [RetouchUnit.rect],
  /// then the stroke as a whole-layer render would. The segment input it reads is the base and
  /// [RetouchUnit.src] on [RetouchUnit.read], or the base alone when no earlier segment touches
  /// that range. [readFrom] is a base piece fetched separately that contains [RetouchUnit.read].
  Future<ui.Image> _strokePatch(
    EditDocument doc,
    RetouchPlan plan,
    RetouchUnit u,
    Map<int, ui.Image> patches,
    ui.Image base,
    TileRect baseRect, {
    ({ui.Image image, TileRect rect})? readFrom,
  }) async {
    final s = u.stroke!;
    final read = u.read;
    final from = readFrom ?? (image: base, rect: baseRect);
    ui.Image? srcImage;
    if (read != null && (u.src.isNotEmpty || !from.rect.contains(read))) {
      srcImage = await _composite(read, u.src, plan.units, patches, from.image, from.rect);
    }
    try {
      return await _paintStroke(
        u.rect,
        s,
        under: (c) => _drawUnder(c, u.dst, plan.units, patches, base, baseRect),
        input: srcImage ?? from.image,
        inputRect: srcImage != null ? read! : from.rect,
        clip: u.piece ? u.rect : null,
        snapshot: (id, rect) => _snapshotRegion(doc, id, rect),
        membranes: (_, compute) => _membranesFor(u.membraneKey, compute),
      );
    } finally {
      srcImage?.dispose();
    }
  }

  /// Computes the patch for a layer's opacity: mix(layer input, layer result, opacity). Draws it as
  /// a whole-layer render does, with the translucent layer result over the layer input.
  Future<ui.Image> _mixPatch(
    RetouchUnit u,
    List<RetouchUnit> units,
    Map<int, ui.Image> patches,
    ui.Image base,
    TileRect baseRect,
  ) async {
    final after = await _composite(u.rect, u.src, units, patches, base, baseRect);
    try {
      return await _mixOver(
        u.rect,
        (c) => _drawUnder(c, u.dst, units, patches, base, baseRect),
        after,
        u.mixOpacity!,
      );
    } finally {
      after.dispose();
    }
  }

  /// Returns the part of the retouched image of a snapshot that contains [rect], on the same frame,
  /// for the history brush. Computed by region from the patches of the snapshot's sub-document.
  Future<RetouchSnapshotImage?> _snapshotRegion(EditDocument doc, NodeId id, TileRect rect) async {
    final s = _snapshotDoc(doc, id);
    if (s == null) return null;
    final r = await _canonRegionOf(s.doc, s.prefix, rect);
    _regionKeep.add(r.image);
    return (image: r.image, rect: r.rect);
  }

  /// Returns the sub-document of snapshot [id], which has only denoise and retouch layers, and its
  /// canonical-space nodes. Null when the snapshot is missing or unreadable.
  ({EditDocument doc, List<DocNode> prefix})? _snapshotDoc(EditDocument doc, NodeId id) {
    final sub = doc.snapshotDocument(id);
    if (sub == null) return null;
    return (doc: sub, prefix: DocGraphBuilder.build(sub).nodesFor(DocTap.retouched));
  }

  // ---- Live sessions: canonical checkpoints and frames of retouch strokes (`LiveSession`) ----

  TileRect get _canonLayer => TileRect(0, 0, canonFrame.width, canonFrame.height);

  /// Returns the content key of the base of [plan] composited with the units selected by [only] on
  /// [region] of the layer.
  ///
  /// For the whole layer and all units this equals the key under which a whole-layer render stores
  /// its retouched layer (`TileKeyer.canonKey(null)`). At fit the live session can then use that
  /// image directly, and what it stores on promotion serves the next whole-layer render.
  int canonImageKey(RetouchPlan plan, TileRect region, bool Function(RetouchUnit u)? only) {
    final sel = [
      for (final i in plan.overlapping(region))
        if (only == null || only(plan.units[i])) plan.units[i].key,
    ];
    if (region == _canonLayer && sel.length == plan.units.length) return contentKey(['canon', plan.baseKey, sel]);
    return contentKey(['canonImage', plan.baseKey, region.left, region.top, region.right, region.bottom, sel]);
  }

  /// Returns a **cached** part of the base (the canonical source level, denoised if any) that
  /// contains [d], or null. Does no GPU work. Looks for the same entries as [_canonRegionOf].
  _CanonImage? _baseRegionCached(DocDenoiseNode? denoise, int baseKey, TileRect d) {
    if (!checkpoints) return null;
    final layer = _canonLayer;
    if (denoise != null) {
      final found = cache!.findRegion(CacheKind.denoised, baseKey, d, guest: guest);
      if (found == null) return null;
      _canonUsed.add((CacheKind.denoised, found.key));
      return _CanonImage(found.image, found.rect, (CacheKind.denoised, found.key));
    }
    if (source.imageRect == layer) return _CanonImage(source.image!.clone(), layer, null);
    final levelKey = DocRenderExecutor._levelKey(source, layer.width, layer.height);
    final level = fetch(CacheKind.sourceLevel, levelKey);
    if (level != null) return _CanonImage(level, layer, (CacheKind.sourceLevel, levelKey));
    final found = cache!.findRegion(CacheKind.sourceLevel, levelKey, d, guest: guest, forSnapshot: _outer != null);
    if (found == null) return null;
    _canonUsed.add((CacheKind.sourceLevel, found.key));
    return _CanonImage(found.image, found.rect, (CacheKind.sourceLevel, found.key));
  }

  /// Returns a **cached** part of the base of [plan] with the units selected by [only] that
  /// contains [region], or null. Does no GPU work and does not wait. When no selected unit touches
  /// [region], it is a part of the base and may be larger.
  _CanonImage? canonImageCached(
    RetouchPlan plan,
    DocDenoiseNode? denoise,
    TileRect region,
    bool Function(RetouchUnit u)? only,
  ) {
    if (!checkpoints) return null;
    final any = plan.overlapping(region).any((i) => only == null || only(plan.units[i]));
    if (!any) return _baseRegionCached(denoise, plan.baseKey, region);
    final key = canonImageKey(plan, region, only);
    final hit = fetch(CacheKind.retouched, key);
    return hit == null ? null : _CanonImage(hit, region, (CacheKind.retouched, key));
  }

  /// Returns the image of [canonImageCached] and computes what is missing. Missing patches and
  /// bases are computed and cached as usual; the composite is detached and cached by content key
  /// (`CacheKind.retouched`).
  ///
  /// [doc] and [prefix] belong to the document of [plan]: the main one or a snapshot's
  /// sub-document. [wholeLayer] computes the case of the whole layer with all units. Its one
  /// whole-layer pass per segment is much cheaper than a patch per unit, and it caches its result
  /// under the same key. The caller owns the returned image.
  Future<_CanonImage> canonImage(
    EditDocument doc,
    List<DocNode> prefix,
    RetouchPlan plan,
    TileRect region,
    bool Function(RetouchUnit u)? only, {
    Future<ui.Image> Function()? wholeLayer,
  }) async {
    final denoise = prefix.whereType<DocDenoiseNode>().firstOrNull;
    final cached = canonImageCached(plan, denoise, region, only);
    if (cached != null) return cached;
    final selected = plan.overlapping(region).where((i) => only == null || only(plan.units[i])).length;
    if (selected > 0 && wholeLayer != null && region == _canonLayer && selected == plan.units.length) {
      final img = await wholeLayer();
      return _CanonImage(img, region, checkpoints ? (CacheKind.retouched, canonImageKey(plan, region, only)) : null);
    }
    final r = await _canonRegionOf(doc, prefix, region, only: only, knownPlan: plan);
    // No selected unit touches this region, so this is the base. It is cached by region itself,
    // under a key not known here.
    if (selected == 0) return _CanonImage(r.image, r.rect, null);
    assert(r.rect == region);
    final img = await detachImage(r.image);
    if (!checkpoints) return _CanonImage(img, region, null);
    final key = canonImageKey(plan, region, only);
    store(CacheKind.retouched, key, img.clone());
    return _CanonImage(img, region, (CacheKind.retouched, key));
  }

  /// Returns the retouched whole layer from [prepareCanon], with its usual caching, as a detached
  /// image owned by the caller.
  Future<ui.Image> wholeCanon() async {
    await prepareCanon(nodes);
    final img = _canon!;
    _canon = null;
    // With checkpoints, [prepareCanon] has already detached it. With only a source node it is a
    // clone of the source level, which needs no detaching.
    return checkpoints || _retouchPrefix(nodes) <= 1 ? img : await detachImage(img);
  }

  /// Disposes images that a whole-layer render left in this run, such as whole-layer snapshots and
  /// layer inputs. Live sessions call it on the run of the document before the stroke, which lives
  /// until the session ends, after preparing whole-layer checkpoints.
  void dropWholeLayerLeftovers() {
    for (final img in _snapshots.values) {
      img?.dispose();
    }
    _snapshots.clear();
    _layerInput?.dispose();
    _layerInput = null;
  }

  /// Whether [liveRetouchRegion] can draw [q] from the images prepared in [lr] alone.
  ///
  /// False when something would have to be composited on the fly (layer opacity below 1 with
  /// existing units in the layer, or a unit of the previous stroke in the same segment within the
  /// range read) or the range read is not covered. Ask this before storing canonical results in the
  /// background after pointer up: the run of the document before the stroke is gone by then.
  bool liveRetouchReady(_LiveRetouch lr, TileRect q, RetouchStroke rs) {
    final before = lr.before;
    if (before == null || !before.rect.contains(q)) return false;
    if (lr.opacity < 1 && (lr.hasMixUnits || lr.hasLayerUnits)) return false;
    final cov = retouchCoverageRect(rs.stroke, canonFrame, halo: lr.rt.coverageHalo(rs.stroke));
    // Heal draws the whole stroke on its whole coverage rectangle: the membrane is solved for the
    // whole stroke and cannot be clipped.
    if (lr.rt.hasMembranes && cov != null && !q.contains(cov)) return false;
    final w = cov?.intersect(q);
    if (w == null || w.isEmpty) return true;
    final read = lr.rt.readPixels(rs, w, canonFrame);
    if (read == null) return true;
    if (!retouchStartsNewSegment(lr.lastSegTargets, rs) && lr.lastSegRects.any((r) => r.overlaps(read))) return false;
    return (lr.src ?? before).rect.contains(read);
  }

  /// Returns [q] of the layer with the content before pointer down recorded in [lr] and the stroke
  /// so far, [rs]. Bit-identical to the canonical nodes of the document with this stroke, in both
  /// whole-layer and region renders. The image has the size of [q] and belongs to the caller.
  ///
  /// Works like [_strokePatch] and [_mixPatch], with the stroke clipped to [q] like a piece of it
  /// (`RetouchUnit.piece`):
  /// - Draws the content before the stroke ([_LiveRetouch.before]: the base and all units except
  ///   the trailing mix patches of this layer), then the stroke as its tool does.
  /// - Reads the segment input from the prepared images. If the stroke shares its segment with the
  ///   previous stroke of the layer ([retouchStartsNewSegment] is false) and a unit of that one
  ///   touches the range read, the segment input is composited on the fly without it. This only
  ///   happens on coarse levels.
  /// - With layer opacity below 1, mixes with the layer input inside the coverage rectangle. If the
  ///   layer already had units, the layer input and the final content before the stroke are
  ///   composited in every frame.
  ///
  /// With [deferred], passes do not wait for submission, except for what is composited on the fly.
  /// [fold] is the folded result of the chunks that are already final, for clone and history brush
  /// frames; do not pass it for results that are stored.
  ///
  /// For heal tools, [q] must contain the whole coverage rectangle. [liveHealPatch] computes the
  /// patch once per update and [liveHealRegion] composites regions from it. [membranes] is the
  /// callback passed to the tool (`RetouchPaintContext.membranes`).
  Future<ui.Image> liveRetouchRegion(
    _LiveRetouch lr,
    TileRect q,
    RetouchStroke rs, {
    required bool deferred,
    StrokeFold? fold,
    Future<List<ui.Image>> Function(RetouchStroke s, Future<List<ui.Image>> Function() compute)? membranes,
  }) async {
    final rt = lr.rt;
    final before = lr.before!;
    if (!before.rect.contains(q)) {
      throw StateError('live session: $q of the canonical layer is outside the prepared ${before.rect}');
    }
    final brun = lr.base.run;
    final cov = retouchCoverageRect(rs.stroke, canonFrame, halo: rt.coverageHalo(rs.stroke));
    if (rt.hasMembranes && cov != null && !q.contains(cov)) {
      throw StateError('live session: a heal stroke must be drawn on its whole coverage rectangle $cov, which $q does not contain');
    }
    final w = cov?.intersect(q);
    final mixed = lr.opacity < 1;
    // Outside the stroke: the content of the document before it.
    final ownFinal = mixed && lr.hasMixUnits ? await brun._canonRegionOf(brun.doc, brun._prefixNodes, q) : null;
    if (ownFinal != null) ex.debugLiveComposes++;
    final finalImage = ownFinal?.image ?? before.image;
    final finalRect = ownFinal?.rect ?? before.rect;
    ({ui.Image image, TileRect rect})? ownSrc, ownIn;
    try {
      if (w == null || w.isEmpty) return await cropRegion(finalImage, finalRect, q, deferred: deferred);
      var input = before.image;
      var inputRect = before.rect;
      final read = rt.readPixels(rs, w, canonFrame);
      if (read != null) {
        if (!retouchStartsNewSegment(lr.lastSegTargets, rs) && lr.lastSegRects.any((r) => r.overlaps(read))) {
          ownSrc = await brun._canonRegionOf(brun.doc, brun._prefixNodes, read, only: lr.srcJoin);
          ex.debugLiveComposes++;
          input = ownSrc.image;
          inputRect = ownSrc.rect;
        } else {
          final s = lr.src ?? before;
          input = s.image;
          inputRect = s.rect;
        }
        if (!inputRect.contains(read)) {
          throw StateError('live session: the range $read that the stroke reads is outside the prepared $inputRect');
        }
      }
      // Draws the content before the stroke and the stroke, clipped to [r], on [r] of the layer.
      final snap = lr.snap;
      Future<ui.Image> strokeOn(TileRect r) => _paintStroke(
        r,
        rs,
        under: (c) => drawPixels(c, before.image, before.rect),
        input: input,
        inputRect: inputRect,
        clip: r,
        snapshot: (_, _) async => snap == null ? null : (image: snap.image, rect: snap.rect),
        membranes: membranes,
        deferred: deferred,
        fold: fold,
      );

      if (!mixed) return await strokeOn(q);
      // Layer opacity: mix(layer input, layer result, opacity), only inside the coverage rectangle
      // of the stroke, drawn as in [_mixPatch].
      final result = await strokeOn(w);
      try {
        if (lr.hasLayerUnits) {
          ownIn = await brun._canonRegionOf(brun.doc, brun._prefixNodes, w, only: lr.otherLayers);
          ex.debugLiveComposes++;
        }
        final inImage = ownIn?.image ?? before.image;
        final inRect = ownIn?.rect ?? before.rect;
        return await _mixOver(
          w,
          (c) => drawPixels(c, inImage, inRect),
          result,
          lr.opacity.clamp(0.0, 1.0),
          on: q,
          around: (c) => drawPixels(c, finalImage, finalRect),
          deferred: deferred,
        );
      } finally {
        result.dispose();
      }
    } finally {
      ownFinal?.image.dispose();
      ownSrc?.image.dispose();
      ownIn?.image.dispose();
    }
  }

  /// Computes the patch of the heal stroke so far, [rs], on its **whole coverage rectangle**: the
  /// content before pointer down recorded in [lr] with the stroke, and its two membranes. Null when
  /// the rectangle does not touch the canonical layer. The caller owns the images
  /// ([_HealPatch.dispose]).
  ///
  /// This is the result of [liveRetouchRegion] on the coverage rectangle, bit-identical to the
  /// patch in a cold render ([_strokePatch]). The prepared range must contain the coverage
  /// rectangle and what it reads (`_LiveRetouch.cover`).
  ///
  /// With [deferred], the passes do not wait for submission, for when every frame computes one. By
  /// default they wait, so that frames can get in between the dozens of passes of an update
  /// (`rasterizePass`).
  Future<_HealPatch?> liveHealPatch(_LiveRetouch lr, RetouchStroke rs, {bool deferred = false}) async {
    final cov = retouchCoverageRect(rs.stroke, canonFrame, halo: lr.rt.coverageHalo(rs.stroke));
    if (cov == null) return null;
    final kept = <ui.Image>[];
    final composes = ex.debugLiveComposes;
    try {
      final image = await liveRetouchRegion(
        lr,
        cov,
        rs,
        deferred: deferred,
        membranes: (_, compute) async {
          ex.debugLiveMembranes++;
          final pair = await compute();
          kept.addAll([for (final m in pair) m.clone()]);
          return pair;
        },
      );
      return _HealPatch(
        rs.stroke,
        cov,
        image,
        kept,
        // Not the patch of the unit if the layer opacity is below 1, which makes it mixed content,
        // or if a segment or layer input was composited on the fly.
        asUnit: lr.opacity >= 1 && ex.debugLiveComposes == composes,
      );
    } catch (_) {
      for (final m in kept) {
        m.dispose();
      }
      rethrow;
    }
  }

  /// Returns [q] of the layer: the content before pointer down recorded in [lr], covered by the
  /// current heal patch ([_LiveRetouch.heal]). Copies bytes exactly, as a cold render does with
  /// patches. The image has the size of [q] and belongs to the caller.
  Future<ui.Image> liveHealRegion(_LiveRetouch lr, TileRect q, {required bool deferred}) async {
    final before = lr.before!;
    if (!before.rect.contains(q)) {
      throw StateError('live session: $q of the canonical layer is outside the prepared ${before.rect}');
    }
    final brun = lr.base.run;
    final patch = lr.heal;
    // Outside the patch: the content of the document before the stroke. Composited on the fly when
    // the layer already had mix patches, see [liveRetouchRegion].
    final ownFinal = lr.opacity < 1 && lr.hasMixUnits ? await brun._canonRegionOf(brun.doc, brun._prefixNodes, q) : null;
    if (ownFinal != null) ex.debugLiveComposes++;
    final finalImage = ownFinal?.image ?? before.image;
    final finalRect = ownFinal?.rect ?? before.rect;
    try {
      if (patch == null || !patch.rect.overlaps(q)) return await cropRegion(finalImage, finalRect, q, deferred: deferred);
      return await drawToRect(q, wide: wide, deferred: deferred, (c) {
        drawPixels(c, finalImage, finalRect);
        drawPixels(c, patch.image, patch.rect);
      });
    } finally {
      ownFinal?.image.dispose();
    }
  }

  // ---- Output space O; [rect] is the pixel rectangle of the output layer to draw ----

  Future<ui.Image> _warpImage(GeometryWarpNode n, TileRect rect, {required bool whole}) async {
    final canon = _canon!;
    // The canonical layer: whole, or the region that this request uses ([prepareCanonRegion]),
    // which contains what each tile reads.
    TileRect? inRect = _canonRect;
    ui.Image? cropped;
    if (!whole && DocRenderExecutor.debugCropWarpInput) {
      final need = warpInputRect(
        chain: chain,
        outputLod: k,
        outputRect: rect,
        inputLayer: canonFrame,
        lensColor: n.lens,
      );
      if (need != null) {
        cropped = await cropRegion(
          canon,
          inRect ?? TileRect(0, 0, canonFrame.width, canonFrame.height),
          need,
          deferred: deferPasses,
        );
        inRect = need;
      }
    }
    try {
      return await runGeometryWarp(
        shaders: shaders,
        chain: chain,
        outputLod: k,
        input: cropped ?? canon,
        inputLayer: canonFrame,
        inputRect: inRect,
        outputRect: rect,
        lensColor: n.lens,
        supersample: supersample,
        debugOutOfBounds: DocRenderExecutor.debugWarpOutOfBounds,
        deferred: deferPasses,
      );
    } finally {
      cropped?.dispose();
    }
  }

  Future<_DevelopAssets> _developAssets(DevelopParams p) async {
    final existing = _devAssets;
    if (existing != null) return existing;
    final lutA = p.lutNameA.isEmpty ? null : await LutTextureCache.instance.load(p.lutNameA);
    final lutB = p.lutNameB.isEmpty ? null : await LutTextureCache.instance.load(p.lutNameB);
    if ((_outer ?? this)._exporting) {
      if (lutA == null && p.lutNameA.isNotEmpty && p.lutIntensityA != 0) throw LutMissingException(p.lutNameA);
      if (lutB == null && p.lutNameB.isNotEmpty && p.lutIntensityB != 0) throw LutMissingException(p.lutNameB);
    }
    final lutAImg = lutA?.texture.clone();
    final lutBImg = lutB?.texture.clone();
    ui.Image? curve;
    try {
      curve = p.curves.isIdentity ? null : await bakeCurveTexture(p.curves);
    } catch (_) {
      lutAImg?.dispose();
      lutBImg?.dispose();
      rethrow;
    }
    return _devAssets = _DevelopAssets(
      lutAImg,
      lutA?.size ?? 0,
      lutBImg,
      lutB?.size ?? 0,
      curve,
      lutSerialA: lutA?.serial ?? 0,
      lutSerialB: lutB?.serial ?? 0,
    );
  }

  Future<ui.Image> _develop(DocDevelopNode n, ui.Image input, TileRect rect, {bool dither = true}) async {
    final assets = await _developAssets(n.params);
    final u = NamedUniforms.of(shaders, ShaderId.develop, wide: wide);
    applyDocDevelopUniforms(
      u: u,
      renderSize: ui.Size(rect.width.toDouble(), rect.height.toDouble()),
      params: n.params,
      // Grain lives in global output L0 coordinates: the L0 position of the top-left corner of this
      // rectangle.
      placement: GrainPlacement(
        originX: rect.left * lodScale,
        originY: rect.top * lodScale,
        lodScale: lodScale,
        refHeight: n.grainRefHeight.toDouble(),
      ),
      layerLeft: rect.left,
      layerTop: rect.top,
      dither: dither,
      image: input,
      lutTexture: assets.lutA,
      lutSize: assets.lutSizeA,
      lutTextureB: assets.lutB,
      lutSizeB: assets.lutSizeB,
      curveTexture: assets.curve,
    );
    return passToImage(u, rect.width, rect.height, deferred: deferPasses);
  }

  /// Warps coverage from C, either rasterized brush strokes or a raster asset, to [rect] with the
  /// coverage mode of geometry_warp.
  Future<ui.Image> _coverageWarp(CoverageWarpNode n, TileRect rect, {required bool whole}) async {
    final ui.Image input;
    final RasterFrame layer;
    TileRect? inRect;
    var owned = false;
    switch (n.component) {
      case final BrushComponent c:
        final cov = await _brushCoverage(n.local, c, rect, whole: whole);
        input = cov.image;
        inRect = cov.rect;
        layer = _covFrame;
        owned = true;
      case final RasterComponent r:
        // Assets are small enough to use whole, without a sub-region.
        input = _rasterImages[r.id.value] ??=
            await maskToImage(r.asset.pixels, r.asset.width, r.asset.height);
        layer = r.frame;
      default:
        throw StateError('CoverageWarp does not support ${n.component.runtimeType}');
    }
    try {
      return await runGeometryWarp(
        shaders: shaders,
        chain: chain,
        outputLod: k,
        input: input,
        inputLayer: layer,
        inputRect: inRect,
        outputRect: rect,
        mode: WarpMode.coverage,
        supersample: supersample,
        debugOutOfBounds: DocRenderExecutor.debugWarpOutOfBounds,
        deferred: deferPasses,
      );
    } finally {
      if (owned) input.dispose();
    }
  }

  /// Returns the coverage of brush component [c] in [local] for the output rectangle [rect]: the
  /// image, which the caller disposes, and its pixel rectangle in the coverage layer ([_covFrame]),
  /// or null for the whole layer.
  ///
  /// It is the whole layer in whole-layer renders and when there is no conservative input region
  /// ([warpInputRect] is null). Tiled renders rasterize only the region needed and only the strokes
  /// that touch it. The region is the one shared by the local adjustment ([planRects]), or the
  /// rectangle's own when that does not contain it.
  Future<({ui.Image image, TileRect? rect})> _brushCoverage(
    NodeId local,
    BrushComponent c,
    TileRect rect, {
    required bool whole,
  }) async {
    final input = whole ? null : keys.coverageInput(rect);
    final TileRect region; // pixels of the coverage layer
    if (input == null) {
      if (!whole) ex.debugCoverageWholeFallbacks++;
      region = TileRect(0, 0, _covBounds.width, _covBounds.height);
    } else {
      final group = _covGroup[local];
      region = group != null && group.contains(input) ? group : input;
    }
    // Convert coverage layer pixels, whose origin is the top-left corner of _covBounds, to the
    // canonical pixel grid.
    final abs = region.shift(_covBounds.left, _covBounds.top);
    final refine = keys.refineOf(c);
    final cov = refine == null ? await _coverageOn(c, abs) : await _refinedOn(refine, abs);
    final r = cov.rect.shift(-_covBounds.left, -_covBounds.top);
    final all = r == TileRect(0, 0, _covBounds.width, _covBounds.height);
    return (image: cov.image, rect: all ? null : r);
  }

  /// Returns the strokes whose bounds touch [abs] on the canonical pixel grid, in document order.
  /// Bounds include the antialiased edge and one more pixel. Extra strokes are harmless, because
  /// they contribute exactly 0 there.
  List<Stroke> _strokesIn(BrushComponent c, TileRect abs) {
    final index = _strokeIndex[c.id.value] ??= StrokeIndex.of(c, c.strokes);
    return index.query(_strokeQueryRect(abs));
  }

  /// Returns the strokes like [_strokesIn], but without a run. [frame] is the canonical frame.
  static List<Stroke> _strokesOn(RasterFrame frame, BrushComponent c, TileRect abs) =>
      StrokeIndex.of(c, c.strokes).query(_queryRectOn(frame, abs));

  ui.Rect _strokeQueryRect(TileRect abs) => _queryRectOn(canonFrame, abs);

  /// Returns a test for whether a stroke touches [abs] on the canonical pixel grid.
  bool Function(Stroke) _touching(TileRect abs) {
    final q = _strokeQueryRect(abs);
    return (s) {
      final b = s.bounds;
      return b != null && b.left <= q.right && b.right >= q.left && b.top <= q.bottom && b.bottom >= q.top;
    };
  }

  /// Pixels beyond the bounding box of a stroke that still count as touched: the antialiased edge
  /// and one more.
  static const _kStrokeReach = kStrokeAaPx + 1;

  static ui.Rect _queryRectOn(RasterFrame frame, TileRect abs) {
    const pad = _kStrokeReach;
    final lo = frame.fromPixel(Vec2(abs.left - pad, abs.top - pad));
    final hi = frame.fromPixel(Vec2(abs.right + pad, abs.bottom + pad));
    return ui.Rect.fromLTRB(lo.x, lo.y, hi.x, hi.y);
  }

  /// Returns the coverage of brush component [c] on [need], a rectangle on the canonical pixel
  /// grid: the image, which the caller disposes, and the rectangle it covers, which contains
  /// [need]. Computed once per render for the same rectangle.
  ///
  /// Composites from cached regions first ([CacheKind.coverage]). The part of a region inside
  /// [need] is usable when the strokes it has drawn there are a prefix of the current ones. Gaps
  /// are rasterized separately, and the last strokes that the pieces miss are drawn on top. A new
  /// stroke then costs only itself, also when it crosses cached regions after a pan. For a change
  /// to an earlier stroke, see [_patched].
  ///
  /// The result is bit-identical to drawing from the start: strokes are composited in document
  /// order into an 8-bit canvas, so continuing from the first p strokes
  /// ([StrokeRasterizer.rasterize] with `base`) is the same. Strokes whose bounds do not touch a
  /// region contribute exactly 0 there.
  Future<({ui.Image image, TileRect rect})> _coverageOn(BrushComponent c, TileRect need) async {
    final memoKey = (c.id.value, need);
    final kept = _covMemo[memoKey];
    if (kept != null) return (image: kept.image.clone(), rect: kept.rect);
    final now = _strokesIn(c, need);
    // The cache groups coverage regions by component: its lineage and current stroke count, neither
    // of which is in the content key.
    final who = (lineage: DocRenderExecutor.coverageLineage(c, snapshot: snapshotOf), total: c.strokes.length);
    final out = await _coverageOf(now, need, who, gate: keys.gateOf(c));
    _covMemo[memoKey] = (image: out.image.clone(), rect: out.rect);
    return out;
  }

  /// Returns the coverage of the strokes [now], those that touch [need] in document order.
  /// Composites it from the cache if possible, see [_coverageOn], and otherwise draws it from
  /// scratch. For [under], see [CoverageRegion.under].
  Future<({ui.Image image, TileRect rect})> _coverageOf(
    List<Stroke> now,
    TileRect need,
    ({int lineage, int total}) who, {
    double? gate,
    bool under = false,
  }) async {
    final cached = checkpoints ? await _coverageFromCache(now, need, who, gate: gate, under: under) : null;
    if (cached != null) return cached;
    final img = await _drawTail(now, 0, need, who, gate: gate);
    return (image: _storing ? await _keepCoverage(now, need, img, who, gate: gate, under: under) : img, rect: need);
  }

  /// Whether rasterized coverage goes into the cache.
  bool get _storing => checkpoints && storeIntermediates && storeCoverage;

  /// Drops the memoized result of [_coverageOn] for [c] on [need].
  ///
  /// For long-lived runs (live sessions), after taking the image. The memo serves rectangles of one
  /// render that read the same region; kept until the session ends, it would be a texture outside
  /// the cache budget.
  void forgetCoverage(BrushComponent c, TileRect need) {
    _covMemo.remove((c.id.value, need))?.image.dispose();
  }

  // ---- Color gate (Auto Mask, `raster/stroke_gate.dart`) ----

  /// Whether the graph of this render has a brush component with a color gate.
  late final bool _gated = _gatedIn(nodes);

  static bool _gatedIn(List<DocNode> nodes) => nodes.any((n) => n is CoverageRasterNode && n.gate != null);

  /// Frame of the level that reference colors are read from.
  late final RasterFrame _refFrame = DocRenderExecutor.levelFrame(
    doc.source,
    autoMaskRefLevel(doc.source.width, doc.source.height),
  );

  /// Returns the base key of that level, with the denoise node of the document. This is what
  /// [_refKeyer] depends on besides the document ([_keyerSig]).
  int _refSig(DocDenoiseNode? denoise) => TileKeyer.baseKeyOf(
    DocRenderExecutor.sourceKeyFor(source, _refFrame.width, _refFrame.height),
    _refFrame,
    denoise,
    denoiseMode: _denoiseModeOn(_levelOf(_refFrame)),
  );

  /// Request that renders that level: the canonical layer after the retouch layers. Inherits
  /// transient, cancellation and yielding from this request, so the same rule picks the denoise
  /// mode.
  DocRenderRequest get _refRequest => DocRenderRequest(
    document: doc,
    purpose: DocPurpose.historySnapshot,
    source: source,
    canonicalFrame: _refFrame,
    transient: transient,
    isCancelled: cancelled,
    pause: pause,
    yielding: (_outer ?? this).yieldAtSteps,
  );

  /// Key calculator of that level.
  late final TileKeyer _refKeyer = () {
    final p = ex._plan(_refRequest, doc, source: source, cache: null);
    try {
      return p.run.keys;
    } finally {
      p.run.disposeAll();
    }
  }();

  /// Content key of that level.
  late final int _refLevelKey = (keys.refLevel ?? _refKeyer).canonKey(null);

  Uint8List? _refBytes;

  /// The result of [_refLevelBytes] from the cache, or null.
  Uint8List? get _cachedRefLevelBytes => _refBytes ??= cache?.refLevelBytes(_refLevelKey);

  /// Returns that level as RGBA8. Wide images are narrowed to 8 bits, with everything brighter than
  /// white as white. Cached by the content key of the whole layer; on a miss, this render computes
  /// and reads it back without waiting for other renders.
  Future<Uint8List> _refLevelBytes() async {
    final hit = _cachedRefLevelBytes;
    if (hit != null) return hit;
    final r = await ex._render(cache: batched ? null : cache, priority: priority, _refRequest);
    final level = wide ? await _to8Bit(r.image) : r.image;
    final Uint8List bytes;
    try {
      final data = await level.toByteData(format: ui.ImageByteFormat.rawRgba);
      if (data == null) throw StateError('cannot read back the reference color level');
      bytes = data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
    } finally {
      level.dispose();
    }
    ex.debugRefLevelReads++;
    cache?.putRefLevelBytes(_refLevelKey, bytes);
    return _refBytes = bytes;
  }

  /// Returns the reference colors of [strokes], memoized on the strokes. The level is fetched only
  /// when some are missing, and then those of all gated components in the graph are computed
  /// together.
  Future<Map<Stroke, Uint8List>> _refsOf(List<Stroke> strokes) async {
    final out = Map<Stroke, Uint8List>.identity();
    bool all() => strokes.every((s) {
      final refs = _StrokeRefs.find(s, keys.refKey(s));
      if (refs != null) out[s] = refs;
      return refs != null;
    });
    if (all()) return out;
    final bytes = await _refLevelBytes();
    for (final n in nodes) {
      if (n is! CoverageRasterNode || n.gate == null) continue;
      for (final s in n.component.strokes) {
        final k = keys.refKey(s);
        if (_StrokeRefs.find(s, k) != null) continue;
        _StrokeRefs.put(s, k, strokeRefColors(s.points, _refFrame, bytes));
        ex.debugRefPoints += s.points.length;
      }
    }
    all();
    return out;
  }

  /// Narrows a wide image to 8 bits and disposes [image].
  Future<ui.Image> _to8Bit(ui.Image image) async {
    try {
      return await narrowImage(shaders, image);
    } finally {
      image.dispose();
    }
  }

  /// Guide image of the color gate, kept for this render ([_gateGuideOn]).
  ({ui.Image image, TileRect rect})? _gateGuide;

  void keepGateGuide(ui.Image image, TileRect rect) {
    _gateGuide?.image.dispose();
    _gateGuide = (image: image, rect: rect);
  }

  /// Returns the guide image of the color gate: the canonical layer on [need] ([_guideOn]), with
  /// wide images narrowed to 8 bits. The caller owns the image, which can be larger than [need].
  Future<({ui.Image image, TileRect rect})> _gateGuideOn(TileRect need) async {
    final kept = _gateGuide;
    if (kept != null && kept.rect.contains(need)) return (image: kept.image.clone(), rect: kept.rect);
    final g = await _guideOn(need);
    if (!wide) return g;
    final image = await _to8Bit(g.image);
    keepGateGuide(image.clone(), g.rect);
    return (image: image, rect: g.rect);
  }

  /// Returns the key for what gated coverage also depends on: the tolerance and the canonical
  /// content on [rect], clamped to the layer.
  int _gateKey(double gate, TileRect rect) => contentKey([
    'covGate',
    gate,
    keys.canonKey(TileKeyer.gateGuideOn(rect, canonFrame.width, canonFrame.height)),
  ]);

  /// Rasterizes the coverage of [strokes] on [rect] with a color gate of the given [tolerance]. The
  /// top left corner of [base] is at [baseOrigin].
  Future<ui.Image> _drawGated(
    List<Stroke> strokes,
    TileRect rect,
    double tolerance,
    ui.Image? base, [
    ui.Offset? baseOrigin,
  ]) async {
    assert(!deferPasses, 'gated coverage is not drawn in the per-frame run of a live session; use `LiveSession._liveCoverage`');
    final refs = await _refsOf(strokes);
    final w = canonFrame.width, h = canonFrame.height;
    final g = await _gateGuideOn(TileKeyer.gateGuideOn(rect, w, h));
    try {
      return await ex._raster.rasterizeGated(
        canonFrame,
        strokes,
        StrokeGate(
          guide: g.image,
          guideRect: g.rect.toRect(),
          layerRect: ui.Rect.fromLTWH(0, 0, w.toDouble(), h.toDouble()),
          tolerance: tolerance,
          refsOf: (s) => refs[s]!,
        ),
        base: base,
        baseOrigin: baseOrigin,
        region: rect.toRect(),
        checkpoint: step,
      );
    } finally {
      g.image.dispose();
    }
  }

  // ---- Edge refinement (`edge_refine.dart`) ----

  /// Refined coverage computed in this render, by component id and rectangle on the canonical pixel
  /// grid.
  final _refineMemo = <(String, TileRect), ui.Image>{};

  /// Part of the guide image that does not come from the current canonical layer ([_guideOn]), kept
  /// for this render.
  ({ui.Image image, TileRect rect})? _guideMemo;

  /// Returns the refined coverage of the brush component of [n] on [need], a rectangle on the
  /// canonical pixel grid. The caller owns the image. Coverage and guide image are read on [need]
  /// expanded by their support ([EdgeRefinePlan]). Computed once per render for the same rectangle.
  Future<({ui.Image image, TileRect rect})> _refinedOn(EdgeRefineNode n, TileRect need) async {
    assert(!deferPasses, 'edge refinement does not run in the per-frame run of a live session');
    final c = n.component;
    final memoKey = (c.id.value, need);
    final kept = _refineMemo[memoKey];
    if (kept != null) return (image: kept.clone(), rect: need);
    final grid = keys.refineGrid;
    final plan = EdgeRefinePlan(need, canonFrame.width, canonFrame.height, grid);
    final cov = await _coverageOn(c, plan.coverage);
    ui.Image? guide;
    try {
      final g = await _guideOn(plan.guide);
      guide = g.image;
      if (wide) guide = await _to8Bit(g.image);
      await step();
      ex._ran(DocNodeKind.edgeRefine);
      final out = await runEdgeRefine(
        shaders: shaders,
        out: need,
        grid: grid,
        params: EdgeRefineParams.of(n.refine),
        layerWidth: canonFrame.width,
        layerHeight: canonFrame.height,
        guide: guide,
        guideRect: g.rect,
        coverage: cov.image,
        coverageRect: cov.rect,
        checkpoint: step,
      );
      _refineMemo[memoKey] = out.clone();
      return (image: out, rect: need);
    } finally {
      cov.image.dispose();
      guide?.dispose();
    }
  }

  /// Returns the canonical layer (source, denoise, retouch) on [need] as guide image for edge
  /// refinement, and its rectangle, which contains [need]. The caller owns the image.
  ///
  /// Uses the current canonical layer when it covers [need]; otherwise computes it separately and
  /// keeps it for this render.
  Future<({ui.Image image, TileRect rect})> _guideOn(TileRect need) async {
    final layer = TileRect(0, 0, canonFrame.width, canonFrame.height);
    final have = _canon;
    if (have != null) {
      final r = _canonRect ?? layer;
      if (r.contains(need)) return (image: have.clone(), rect: r);
    }
    final memo = _guideMemo;
    if (memo != null && memo.rect.contains(need)) return (image: memo.image.clone(), rect: memo.rect);
    final ({ui.Image image, TileRect rect}) g;
    if (need == layer) {
      // Whole layer: compute it like a whole-layer render, through its checkpoints. The current
      // region stays as it is.
      final keepCanon = _canon, keepRect = _canonRect;
      _canon = null;
      _canonRect = null;
      try {
        await prepareCanon(nodes);
        g = (image: _canon!, rect: layer);
        _canon = null;
      } finally {
        _canon?.dispose();
        _canon = keepCanon;
        _canonRect = keepRect;
      }
    } else {
      // Patches and bases read here are not sources of the `warp` result of this render.
      final used = _canonUsed.toSet();
      try {
        g = _prefixNodes.length <= 1 ? await _sourceOn(need) : await _canonRegionOf(doc, _prefixNodes, need);
      } finally {
        _canonUsed.retainAll(used);
      }
    }
    _guideMemo?.image.dispose();
    _guideMemo = (image: g.image.clone(), rect: g.rect);
    return g;
  }

  /// Returns the union of the guide rectangles that components with edge refinement or a color gate
  /// read in the coverage regions of this batch ([_covGroup]), or null without any.
  TileRect? _guideUnion(List<DocNode> nodes) {
    TileRect? u;
    for (final n in nodes) {
      if (n is CoverageRasterNode && n.gate != null) {
        final group = _covGroup[n.local];
        if (group == null) continue;
        final g = TileKeyer.gateGuideOn(
          group.shift(_covBounds.left, _covBounds.top),
          canonFrame.width,
          canonFrame.height,
        );
        u = u == null ? g : u.expandToInclude(g);
        continue;
      }
      if (n is! EdgeRefineNode) continue;
      final group = _covGroup[n.local];
      if (group == null) continue;
      final g = EdgeRefinePlan(
        group.shift(_covBounds.left, _covBounds.top),
        canonFrame.width,
        canonFrame.height,
        keys.refineGrid,
      ).guide;
      u = u == null ? g : u.expandToInclude(g);
    }
    return u;
  }

  /// Draws `now[from, …)` on top of [base], which holds `now[0, from)` on [rect] and is null when
  /// starting from scratch.
  ///
  /// Whole coverage, which the preview extends with every stroke on the same rectangle, also stores
  /// a copy at each anchor, a stroke count that is a multiple of [TileCache.coverageAnchorStep].
  /// Undo to a state that was never rendered continues from there.
  Future<ui.Image> _drawTail(
    List<Stroke> now,
    int from,
    TileRect rect,
    ({int lineage, int total}) who, {
    ui.Image? base,
    double? gate,
  }) async {
    const step = TileCache.coverageAnchorStep;
    final n = now.length;
    final anchor = checkpoints && rect == _covBounds ? (n - 1) ~/ step * step : 0;
    if (anchor > from && anchor < n) {
      var mid = await _drawCoverage(now.sublist(from, anchor), rect, base: base, gate: gate);
      if (_storing) mid = await _keepCoverage(now.sublist(0, anchor), rect, mid, who, gate: gate);
      try {
        return await _drawCoverage(now.sublist(anchor), rect, base: mid, gate: gate);
      } finally {
        mid.dispose();
      }
    }
    return _drawCoverage(now.sublist(from), rect, base: base, gate: gate);
  }

  /// Rasterizes the coverage of [strokes] on [rect]. [base] holds the result of the strokes before
  /// them on [baseRect], by default [rect]; [gate] is the tolerance of the color gate, if any.
  Future<ui.Image> _drawCoverage(
    List<Stroke> strokes,
    TileRect rect, {
    ui.Image? base,
    TileRect? baseRect,
    double? gate,
  }) {
    if (strokes.isNotEmpty) {
      ex.debugCoverageRegionsDrawn++;
      ex.debugStrokesDrawn += strokes.length;
      _drawnSinceSettle += strokes.length;
    }
    final origin = baseRect?.toRect().topLeft;
    if (gate != null && strokes.isNotEmpty) return _drawGated(strokes, rect, gate, base, origin);
    // Coverage of hundreds of strokes is submitted in several parts, with a chance to yield or
    // cancel in between.
    return ex._raster.rasterize(
      canonFrame, strokes, //
      base: base, baseOrigin: origin, region: rect.toRect(), checkpoint: step,
    );
  }

  /// Stores the coverage of [strokes] on [rect] in the cache. Returns the detached image to
  /// continue with.
  Future<ui.Image> _keepCoverage(
    List<Stroke> strokes,
    TileRect rect,
    ui.Image image,
    ({int lineage, int total}) who, {
    double? gate,
    bool under = false,
  }) async {
    // Cached coverage outlives this render. Without detaching, every continued drawing would keep
    // the chain of all earlier images alive.
    final img = await detachImage(image);
    // Preparing for pointer down: after rasterizing many strokes, wait for the GPU before storing
    // (see [settleStored]).
    if (settleStored && _drawnSinceSettle >= kSettleMinStrokes) {
      _drawnSinceSettle = 0;
      await GpuPacer.whenDone(img);
    }
    final frameKey = contentKey(['covFrame', ...TileKeyer.frameKeyOf(canonFrame)]);
    final gateKey = gate == null ? 0 : _gateKey(gate, rect);
    final refs = gate == null ? null : [for (final s in strokes) keys.refKey(s)];
    final key = contentKey([
      'coverage',
      frameKey,
      rect.left,
      rect.top,
      rect.right,
      rect.bottom,
      [for (final s in strokes) s.fp],
      if (refs != null) ...[gateKey, refs],
    ]);
    final copy = img.clone();
    if (!_subKeepsOut(CacheKind.coverage, key, copy)) {
      cache!.putCoverage(
        key, frameKey, who.lineage, rect, strokes, copy, //
        total: who.total, gate: gateKey, refs: refs, under: under,
      );
    }
    return img;
  }

  /// Whether stroke [i] of the cached region [e] is the current stroke [s]. With a color gate, the
  /// reference colors must be equal too.
  bool _isStroke(CoverageRegion e, int i, Stroke s) =>
      (identical(e.strokes[i], s) || e.strokes[i].fp == s.fp) && (e.refs == null || e.refs![i] == keys.refKey(s));

  /// Returns how many of the first [strokes] are the strokes of the cached region [e] that pass
  /// [touches], or null when those are not a prefix.
  int? _prefixOf(CoverageRegion e, bool Function(Stroke) touches, List<Stroke> strokes) {
    var n = 0;
    for (var i = 0; i < e.strokes.length; i++) {
      if (!touches(e.strokes[i])) continue;
      if (n >= strokes.length || !_isStroke(e, i, strokes[n])) return null;
      n++;
    }
    return n;
  }

  /// Composites [need] from cached coverage regions, see [_coverageOn]. [now] holds the current
  /// strokes that touch [need]. Returns null when no region is usable or more than half of the area
  /// would have to be drawn; the caller then draws from scratch.
  Future<({ui.Image image, TileRect rect})?> _coverageFromCache(
    List<Stroke> now,
    TileRect need,
    ({int lineage, int total}) who, {
    double? gate,
    bool under = false,
  }) async {
    final frameKey = contentKey(['covFrame', ...TileKeyer.frameKeyOf(canonFrame)]);
    final order = Map<Stroke, int>.identity();
    for (var i = 0; i < now.length; i++) {
      order[now[i]] = i;
    }
    // With a color gate, the tolerance and the canonical content must be the same as when it was
    // drawn.
    final regions = [
      for (final e in cache!.coverageRegions(frameKey, who.lineage))
        if (e.rect.overlaps(need) && (gate == null || e.gate == _gateKey(gate, e.rect))) e,
    ];

    // Usable pieces. Indices refer to now.
    final pieces = <_CoveragePiece>[];
    for (final e in regions) {
      final sub = e.rect.intersect(need);
      final touches = _touching(sub);
      final nowSub = [for (final s in now) if (touches(s)) s];
      final matched = _prefixOf(e, touches, nowSub);
      if (matched == null) continue;
      pieces.add((
        e: e,
        sub: sub,
        firstMissing: matched < nowSub.length ? order[nowSub[matched]]! : now.length,
        last: matched == 0 ? -1 : order[nowSub[matched - 1]]!,
      ));
    }

    // One piece covers everything and misses nothing: use the cached image directly. It can be
    // larger than need, because the warp reads by its rectangle.
    for (final pc in pieces) {
      if (pc.sub == need && pc.firstMissing == now.length) {
        final img = cache!.get(CacheKind.coverage, pc.e.key);
        if (img != null) return (image: img, rect: pc.e.rect);
      }
    }

    /// Chooses pieces in the current order of [pieces].
    ///
    /// The chosen pieces share the prefix now[0, cut), where cut is the smallest first missing
    /// stroke among them. A piece that has drawn strokes after cut cannot be used, since those
    /// would be drawn twice; candidates that would pull cut below what a chosen piece has drawn are
    /// skipped. The uncovered [strips] are drawn from scratch; returns null when they exceed half
    /// of the area. [drawn] is the total number of strokes to draw.
    ({List<_CoveragePiece> chosen, int cut, List<(TileRect, List<Stroke>)> strips, int drawn})? choose() {
      var remainder = [need];
      var cut = now.length;
      var maxLast = -1;
      final chosen = <_CoveragePiece>[];
      for (final pc in pieces) {
        if (!remainder.any((r) => r.overlaps(pc.sub))) continue;
        final newCut = pc.firstMissing < cut ? pc.firstMissing : cut;
        if (maxLast >= newCut || pc.last >= newCut) continue;
        chosen.add(pc);
        cut = newCut;
        if (pc.last > maxLast) maxLast = pc.last;
        remainder = [for (final r in remainder) ..._subtract(r, pc.sub)];
        if (remainder.isEmpty) break;
      }
      if (remainder.fold<int>(0, (a, r) => a + r.area) * 2 > need.area) return null;
      final strips = [for (final r in remainder) (r, now.take(cut).where(_touching(r)).toList())];
      final drawn = strips.fold(now.length - cut, (a, s) => a + s.$2.length);
      return (chosen: chosen, cut: cut, strips: strips, drawn: drawn);
    }

    // Try two orders and use the one that draws less: fewest missing strokes first, or largest area
    // first. A small new piece can otherwise block an older version that covers everything, because
    // it has drawn strokes that the older one misses.
    int less(_CoveragePiece x, _CoveragePiece y) => y.firstMissing.compareTo(x.firstMissing);
    int larger(_CoveragePiece x, _CoveragePiece y) => y.sub.area.compareTo(x.sub.area);
    pieces.sort((x, y) => less(x, y) != 0 ? less(x, y) : larger(x, y));
    final byMissing = choose();
    pieces.sort((x, y) => larger(x, y) != 0 ? larger(x, y) : less(x, y));
    final byArea = choose();
    final pick = byMissing != null && (byArea == null || byMissing.drawn <= byArea.drawn) ? byMissing : byArea;
    final patched = await _patched(regions, now, need, who, pick?.drawn ?? now.length, gate: gate, under: under);
    if (patched != null || pick == null) return patched;
    final (:chosen, :cut, :strips, drawn: _) = pick;

    final parts = <(ui.Image, TileRect)>[];
    try {
      for (final pc in chosen) {
        final img = cache!.get(CacheKind.coverage, pc.e.key);
        if (img == null) return null; // just evicted: draw from scratch
        parts.add((img, pc.e.rect));
      }
      for (final (r, strokes) in strips) {
        parts.add((await _drawCoverage(strokes, r, gate: gate), r));
      }
      // Paint order: uncovered strips first, then cached pieces from small to large; overlaps have
      // equal content. A single piece whose rectangle is need, as after each stroke in the same
      // place, serves as the base directly.
      final whole = parts.length == 1 && parts.single.$2 == need;
      ui.Image img = whole ? parts.single.$1.clone() : await assembleRegion(need, parts.reversed);
      if (cut < now.length) {
        final next = await _drawTail(now, cut, need, who, base: img, gate: gate);
        img.dispose();
        img = next;
      }
      return (image: _storing ? await _keepCoverage(now, need, img, who, gate: gate, under: under) : img, rect: need);
    } finally {
      for (final p in parts) {
        p.$1.dispose();
      }
    }
  }

  /// Handles a change to a stroke that is not the last one, such as dragging its size or undoing
  /// that.
  ///
  /// When a region in [regions] contains [need] and its strokes differ from [now] in only a few,
  /// the two are bit-identical outside the rectangle that these few reach, the dirty rectangle.
  /// Copies the region and redraws only that rectangle, with the strokes that touch it. Returns
  /// null when this takes no fewer strokes than [limit], the number needed to continue from a
  /// prefix.
  ///
  /// A drag changes the same stroke many times. The strokes before it are therefore stored as a
  /// region of their own around the dirty rectangle ([CoverageRegion.under]), and each update draws
  /// only the stroke and the later ones that touch the rectangle.
  Future<({ui.Image image, TileRect rect})?> _patched(
    List<CoverageRegion> regions,
    List<Stroke> now,
    TileRect need,
    ({int lineage, int total}) who,
    int limit, {
    double? gate,
    bool under = false,
  }) async {
    if (limit < 2) return null;
    // The region whose differing strokes reach the smallest rectangle. It shares the first `same`
    // strokes with the current ones.
    ({CoverageRegion e, TileRect dirty, int same})? old;
    final touches = _touching(need);
    for (final e in regions) {
      if (!e.rect.contains(need)) continue;
      final had = [for (var i = 0; i < e.strokes.length; i++) if (touches(e.strokes[i])) i];
      final short = math.min(had.length, now.length);
      var head = 0, tail = 0;
      while (head < short && _isStroke(e, had[head], now[head])) {
        head++;
      }
      while (head + tail < short && _isStroke(e, had[had.length - 1 - tail], now[now.length - 1 - tail])) {
        tail++;
      }
      final changed = [
        for (final i in had.getRange(head, had.length - tail)) e.strokes[i],
        ...now.getRange(head, now.length - tail),
      ];
      if (changed.length > kPatchStrokes) continue;
      final dirty = _reachOf(changed).intersect(need);
      if (dirty.isEmpty || old != null && old.dirty.area <= dirty.area) continue;
      old = (e: e, dirty: dirty, same: head);
    }
    if (old == null) return null;
    final (:e, :dirty, :same) = old;

    // The region to continue from in the dirty rectangle, and how many strokes of `redo` it has
    // drawn. The first `below` strokes of `redo` are unchanged.
    final inDirty = _touching(dirty);
    final redo = [for (final s in now) if (inDirty(s)) s];
    final below = now.take(same).where(inDirty).length;
    CoverageRegion? from;
    var drawn = 0;
    for (final r in regions) {
      final n = r.rect.contains(dirty) ? _prefixOf(r, inDirty, redo) ?? 0 : 0;
      if (n > drawn) (from, drawn) = (r, n);
    }

    final parts = <ui.Image>[];
    try {
      final kept = cache!.get(CacheKind.coverage, e.key);
      if (kept == null) return null; // evicted just now
      parts.add(kept);
      ui.Image? base;
      TileRect? baseRect;
      final saves = math.min(redo.length - drawn, limit) - (redo.length - below);
      final around = dirty.inflate(math.max(dirty.width, dirty.height) ~/ 4).intersect(need);
      if (transient && _storing && !under && saves > kPatchStrokes && cache!.keepsUnder(need, around)) {
        final lower = now.take(same).where(_touching(around)).toList();
        (image: base, rect: baseRect) = await _coverageOf(lower, around, who, gate: gate, under: true);
        drawn = below;
      } else if (redo.length - drawn >= limit) {
        return null;
      } else if (from != null) {
        base = cache!.get(CacheKind.coverage, from.key);
        baseRect = from.rect;
        if (base == null) return null;
      }
      if (base != null) parts.add(base);
      final patch = await _drawCoverage(redo.sublist(drawn), dirty, base: base, baseRect: baseRect, gate: gate);
      parts.add(patch);
      final img = await assembleRegion(need, [(kept, e.rect), (patch, dirty)]);
      return (image: _storing ? await _keepCoverage(now, need, img, who, gate: gate, under: under) : img, rect: need);
    } finally {
      for (final img in parts) {
        img.dispose();
      }
    }
  }

  /// Returns the rectangle that [strokes] reach on the canonical pixel grid, expanded as in
  /// [_touching].
  TileRect _reachOf(List<Stroke> strokes) {
    final b = [for (final s in strokes) ?s.bounds];
    if (b.isEmpty) return const TileRect(0, 0, 0, 0);
    final all = b.reduce((x, y) => x.expandToInclude(y));
    final lo = canonFrame.toPixel(Vec2(all.left, all.top)), hi = canonFrame.toPixel(Vec2(all.right, all.bottom));
    return TileRect.enclosing(ui.Rect.fromLTRB(lo.x, lo.y, hi.x, hi.y).inflate(_kStrokeReach));
  }

  /// Returns what remains of [a] without [b] as up to 4 disjoint rectangles.
  static List<TileRect> _subtract(TileRect a, TileRect b) {
    final c = a.intersect(b);
    if (c.isEmpty) return [a];
    return [
      if (c.top > a.top) TileRect(a.left, a.top, a.right, c.top),
      if (c.bottom < a.bottom) TileRect(a.left, c.bottom, a.right, a.bottom),
      if (c.left > a.left) TileRect(a.left, c.top, c.left, c.bottom),
      if (c.right < a.right) TileRect(c.right, c.top, a.right, c.bottom),
    ];
  }

  /// Returns the items that the components of local adjustment [n] fold into (`mask_fold.dart`).
  /// Components with a texture take it out of [covO], and it moves to the returned `owned`.
  ///
  /// When there are more components than one pass can hold, the leading groups are folded by
  /// `mask_compose` passes into 8-bit intermediates, each the first item of the next group. Returns
  /// the items of the last group, which the caller's pass folds together with inversion and amount,
  /// and the images to dispose after that pass. [placeholder] is bound to unused samplers.
  Future<({List<MaskFoldItem> items, List<ui.Image> owned})> _foldItems(
    MaskComposeNode n,
    TileRect rect,
    ui.Image placeholder,
    ui.Image? developed,
    Map<CoverageWarpNode, ui.Image> covO,
  ) async {
    final groups = maskFoldGroups(n.components);
    var owned = <ui.Image>[];
    ui.Image? partial;
    try {
      for (var g = 0; g < groups.length; g++) {
        final items = <MaskFoldItem>[if (partial != null) MaskFoldItem.texture(partial)];
        for (final c in groups[g]) {
          switch (c) {
            case BrushComponent() || RasterComponent():
              final node = covO.keys.firstWhere((k) => k.local == n.local.id && identical(k.component, c));
              final img = covO.remove(node)!;
              owned.add(img);
              items.add(MaskFoldItem.texture(img, op: c.op, opacity: c.opacity));
            case LinearGradientComponent() || RadialGradientComponent():
              items.add(MaskFoldItem.gradient(c, chain));
            case LuminanceRangeComponent():
              items.add(MaskFoldItem.range(c));
            case ColorRangeComponent():
              items.add(MaskFoldItem.color(c));
            case UnknownComponent():
              break; // not part of the graph
          }
        }
        if (g == groups.length - 1) {
          final out = (items: items, owned: owned);
          owned = const [];
          partial = null;
          return out;
        }
        // Intermediate: folds this group into an image, without inversion or amount.
        ex._ran(DocNodeKind.maskCompose);
        final u = NamedUniforms.of(shaders, ShaderId.maskCompose);
        bindMaskFold(
          u,
          items: items,
          rect: rect,
          lodScale: lodScale,
          amount: 1,
          invert: false,
          placeholder: placeholder,
          developed: developed,
        );
        u.vec2('uSize', rect.width.toDouble(), rect.height.toDouble());
        u.debugExpectAll(shaderUniformNames[ShaderId.maskCompose]!);
        final next = await passToImage(u, rect.width, rect.height, deferred: deferPasses);
        for (final img in owned) {
          img.dispose();
        }
        owned = [next];
        partial = next;
      }
      throw StateError('a local adjustment without components does not belong in the render graph');
    } finally {
      for (final img in owned) {
        img.dispose();
      }
    }
  }

  /// Draws the mask of local adjustment [n] as an image for the mask view (`Tap.mask`), with the
  /// same fold as in the effect (`mask_compose.frag`).
  Future<ui.Image> _composeMask(
    MaskComposeNode n,
    TileRect rect,
    ui.Image placeholder,
    ui.Image? developed,
    Map<CoverageWarpNode, ui.Image> covO,
  ) async {
    final fold = await _foldItems(n, rect, placeholder, developed, covO);
    try {
      final u = NamedUniforms.of(shaders, ShaderId.maskCompose);
      bindMaskFold(
        u,
        items: fold.items,
        rect: rect,
        lodScale: lodScale,
        amount: n.local.amount,
        invert: n.local.invert,
        placeholder: placeholder,
        developed: developed,
      );
      u.vec2('uSize', rect.width.toDouble(), rect.height.toDouble());
      u.debugExpectAll(shaderUniformNames[ShaderId.maskCompose]!);
      return await passToImage(u, rect.width, rect.height, deferred: deferPasses);
    } finally {
      for (final img in fold.owned) {
        img.dispose();
      }
    }
  }

  /// Applies a local adjustment on [rect] of the output layer. `local_apply` folds the components
  /// of [mask] in the same pass; when there are too many, the leading groups are folded first
  /// ([_foldItems]).
  ///
  /// [index] is the position of this node among the effect nodes and serves as dither salt:
  /// quantizing a pixel twice with the same dither value would bias its mean. [dither] is whether
  /// the output of this pass is dithered (`_Run.applyDithers`).
  Future<ui.Image> _apply(
    LocalApplyNode n,
    MaskComposeNode mask,
    TileRect rect,
    ui.Image input,
    ui.Image? developed,
    Map<CoverageWarpNode, ui.Image> covO, {
    required int index,
    bool dither = true,
  }) async {
    final fold = await _foldItems(mask, rect, input, developed, covO);
    try {
      final u = NamedUniforms.of(shaders, ShaderId.localApply, wide: wide);
      u.vec2('uSize', rect.width.toDouble(), rect.height.toDouble());
      double param(String key) {
        final d = localParamDefByKey[key]!;
        return d.clamp(n.effect.params.valueOf(d.key, neutral: d.neutral));
      }

      for (final d in localParamDefs) {
        // Quotients that depend only on uniforms are computed here and not in the shader
        // (float32.dart). f32DivByConst multiplies by the reciprocal, as hosts do for a literal
        // divisor, so results are bit-identical.
        if (d.uniformName case final name?) u.float(name, f32DivByConst(param(d.key), d.uniformDivisor));
      }
      // The five tone sliders use the same function as global develop (ToneCurve).
      bindToneCurve(
        u,
        ToneCurve.of(
          contrast: param('contrast'),
          highlights: param('highlights'),
          shadows: param('shadows'),
          whites: param('whites'),
          blacks: param('blacks'),
          wide: u.wide,
        ),
      );
      bindMaskFold(
        u,
        items: fold.items,
        rect: rect,
        lodScale: lodScale,
        amount: mask.local.amount,
        invert: mask.local.invert,
        placeholder: input,
        developed: developed,
      );
      bindDither(u, DitherSalt.local(index), originX: rect.left, originY: rect.top, enabled: dither);
      u.sampler('uInput', input);
      u.debugExpectAll(shaderUniformNames[ShaderId.localApply]!);
      return await passToImage(u, rect.width, rect.height, deferred: deferPasses);
    } finally {
      for (final img in fold.owned) {
        img.dispose();
      }
    }
  }

  /// Runs sharpen: a discrete Gaussian with σ = radius / 2^k, separated into two passes. For small
  /// σ the amount of detail is proportional to σ².
  ///
  /// `sharpen_blur` blurs luminance horizontally and stores 16 bits. `sharpen` blurs vertically,
  /// sharpens luminance only and softly limits overshoot by the luminance range of the 3×3
  /// neighborhood ([kSharpenHaloLimit]).
  ///
  /// [input] covers [inRect] of the output layer and the result covers [outRect]. Both are the
  /// whole layer in whole-layer renders. For a tile, [inRect] is the tile with its halo
  /// ([_withHalo]) and [outRect] the tile: edges of the image clamp, edges of the tile read the
  /// halo. The horizontal pass draws [outRect] extended up and down by the kernel radius, clipped
  /// to the layer.
  Future<ui.Image> _sharpen(DocSharpenNode n, ui.Image input, TileRect inRect, TileRect outRect) async {
    assert(input.width == inRect.width && input.height == inRect.height);
    final layer = _outputLayer;
    final kernel = sharpenKernel(n.radius, lodScale);
    assert(inRect.contains(outRect.inflate(sharpenHalo(n, lodScale)).intersect(layer)));
    final blurRect = TileRect(
      outRect.left,
      outRect.top - kernel.taps,
      outRect.right,
      outRect.bottom + kernel.taps,
    ).intersect(layer);
    void common(NamedUniforms u) {
      u.vec4(
        'uInRect',
        inRect.left.toDouble(),
        inRect.top.toDouble(),
        inRect.width.toDouble(),
        inRect.height.toDouble(),
      );
      u.vec4('uValidRect', 0, 0, layer.width.toDouble(), layer.height.toDouble());
      u.vec4Array('uKernel', kernel.half);
      u.float('uTaps', kernel.taps.toDouble());
      u.sampler('uImage', input);
    }

    final b = NamedUniforms.of(shaders, ShaderId.sharpenBlur);
    common(b);
    b.debugExpectAll(shaderUniformNames[ShaderId.sharpenBlur]!);
    final blur = await passToRect(b, blurRect, deferred: deferPasses);
    try {
      final u = NamedUniforms.of(shaders, ShaderId.sharpen);
      common(u);
      u.vec4(
        'uBlurRect',
        blurRect.left.toDouble(),
        blurRect.top.toDouble(),
        blurRect.width.toDouble(),
        blurRect.height.toDouble(),
      );
      u.float('uAmount', sharpenGain(n.amount));
      u.float('uRadius', n.radius / lodScale);
      u.float('uMasking', n.masking);
      final halo = debugSharpenHaloLimit ?? kSharpenHaloLimit;
      u.vec2('uHalo', halo.base, halo.rel);
      u.sampler('uBlur', blur);
      u.debugExpectAll(shaderUniformNames[ShaderId.sharpen]!);
      return await passToRect(u, outRect, deferred: deferPasses);
    } finally {
      blur.dispose();
    }
  }
}

/// A usable piece of cached brush coverage: [sub], the part of region [e] inside the needed
/// rectangle. What it has drawn is a prefix of the current strokes that touch [sub]. [firstMissing]
/// is the index of the first stroke it misses, [last] that of the last one it has.
typedef _CoveragePiece = ({CoverageRegion e, TileRect sub, int firstMissing, int last});

/// State of the output-space nodes on one rectangle: the whole layer, or a tile, expanded by the
/// halo with sharpen. Each image field owns its image and disposes the old one when replaced.
class _RectRun {
  final _Run run;

  /// Pixel rectangle in the output layer at LOD k that all nodes before sharpen draw.
  final TileRect rect;

  /// Rectangle that sharpen draws: [rect] without the halo.
  final TileRect outRect;

  /// Whether [rect] is the whole layer.
  final bool whole;

  /// Whether to keep the developed image, for luminance range components.
  final bool needDeveloped;

  /// Local adjustment shown by a mask view (`Tap.mask`), whose `MaskCompose` draws the mask as an
  /// image. Null when rendering the effect, where `LocalApply` folds the mask in its own pass.
  final NodeId? maskTap;

  ui.Image? image;
  ui.Image? developed;
  ui.Image? composed;

  /// Component coverage already in output space, by `CoverageWarp` node, waiting to be folded.
  final covO = <CoverageWarpNode, ui.Image>{};

  /// `MaskCompose` nodes of the local adjustments, which list the components to fold in
  /// `LocalApply`.
  final _compose = <NodeId, MaskComposeNode>{};

  _RectRun(
    this.run,
    this.rect, {
    TileRect? outRect,
    required this.whole,
    required this.needDeveloped,
    this.maskTap,
  }) : outRect = outRect ?? rect;

  void putCoverage(CoverageWarpNode n, ui.Image image) {
    covO.remove(n)?.dispose();
    covO[n] = image;
  }

  ui.Image? takeCoverage(CoverageWarpNode n) => covO.remove(n);

  void _setImage(ui.Image v) {
    final old = image;
    if (old != null && !identical(old, v)) old.dispose();
    image = v;
  }

  /// Executes one output-space node. The switch is exhaustive, so a new node kind that is not
  /// handled fails to compile.
  ///
  /// `debugNodeRuns` counts only nodes that run a pass. Analytic masks, luminance ranges and
  /// coverage rasterization have none of their own (they run in the fold or in `CoverageWarp`), and
  /// `MaskCompose` counts only when it draws an image.
  Future<void> exec(DocNode n) async {
    switch (n) {
      case DocSourceNode() || DocDenoiseNode() || RetouchSegmentNode():
        throw StateError('canonical-space nodes are executed by _Run.prepareCanon: $n');
      case GeometryWarpNode():
        run.ex._ran(n.kind);
        _setImage(await run._warpImage(n, rect, whole: whole));
      case DocDevelopNode():
        // With only neutral parameters this pass does nothing: skip it and pass the input on (see
        // DocDevelopNode.isNeutral).
        if (!n.isNeutral) {
          run.ex._ran(n.kind);
          _setImage(await run._develop(n, image!, rect, dither: run.developDithers));
        }
        if (needDeveloped) {
          developed?.dispose();
          developed = _wide ? await _narrowed() : image!.clone();
        }
      case CoverageRasterNode() || EdgeRefineNode():
        break; // rasterized and refined in its CoverageWarp, on the region this rectangle needs (_Run._brushCoverage)
      case CoverageWarpNode():
        run.ex._ran(n.kind);
        putCoverage(n, await run._coverageWarp(n, rect, whole: whole));
      case AnalyticMaskNode() || RangeMaskNode():
        break; // evaluated in the fold (mask_fold.dart): gradients by position, luminance ranges from the developed image
      case MaskComposeNode():
        _compose[n.local.id] = n;
        if (n.local.id == maskTap) {
          // Mask view: draw the mask as an image.
          run.ex._ran(n.kind);
          final out = await run._composeMask(n, rect, image!, developed, covO);
          composed?.dispose();
          composed = out;
        }
      case LocalApplyNode():
        // This pass also folds the components of the mask.
        run.ex._ran(n.kind);
        final index = run.applyNodes.indexOf(n);
        _setImage(
          await run._apply(
            n,
            _compose[n.local.id]!,
            rect,
            image!,
            developed,
            covO,
            index: index,
            dither: run.applyDithers(index),
          ),
        );
      case HistoryApplyNode():
        // This pass also folds the components of the mask. The snapshot picture comes from its
        // sub-run on this rectangle or from the cache.
        final index = run.applyNodes.indexOf(n);
        _setImage(
          await run._historyApply(
            n,
            _compose[n.local.id]!,
            rect,
            image!,
            developed,
            covO,
            index: index,
            dither: run.applyDithers(index),
          ),
        );
      case DocSharpenNode():
        await narrow();
        // Reads [rect], which includes the halo, and draws only [outRect].
        run.ex._ran(n.kind);
        _setImage(await run._sharpen(n, image!, rect, outRect));
    }
  }

  /// Whether [image] is a wide image.
  late bool _wide = run.wide;

  Future<ui.Image> _narrowed() => narrowImage(run.shaders, image!, deferred: run.deferPasses);

  /// Narrows [image] to 8 bits if it is still wide. Runs before sharpen, or before the result is
  /// handed out when there is no sharpen.
  Future<void> narrow() async {
    if (!_wide) return;
    _setImage(await _narrowed());
    _wide = false;
  }

  /// Returns the result at [tap] and transfers its ownership to the caller.
  ui.Image take(DocTap tap) {
    switch (tap.kind) {
      case DocTapKind.retouched:
        throw StateError('a canonical-space tap cannot be taken in output space');
      case DocTapKind.mask:
        final out = composed!;
        composed = null;
        return out;
      case DocTapKind.developed || DocTapKind.localsApplied || DocTapKind.full:
        final out = image!;
        image = null;
        return out;
    }
  }

  void dispose() {
    for (final img in [image, developed, composed, ...covO.values]) {
      img?.dispose();
    }
    covO.clear();
  }
}

/// Returns the range that brush coverage of local adjustments takes in canonical space, as an
/// integer rectangle on the pixel grid of [level], the canonical layer.
///
/// It is the source rectangle joined with the preimage of the output in C, aligned outward to
/// pixels, because strokes outside the source still act on the clamped border. The preimage is
/// limited to 3 times the source size. The top-left corner can be negative.
TileRect coverageBoundsFor(GeometryChain chain, RasterFrame level) {
  final w = chain.source.width.toDouble(), h = chain.source.height.toDouble();
  var ext = ui.Rect.fromLTWH(0, 0, w, h);
  final out = chain.outputSize;
  final pre = chain.canonicalBoundsOf(
    ui.Rect.fromLTWH(0, 0, out.width.toDouble(), out.height.toDouble()),
  );
  if (pre != null) {
    ext = ext.expandToInclude(pre.intersect(ui.Rect.fromLTRB(-w, -h, 2 * w, 2 * h)));
  }
  final sx = level.width / w, sy = level.height / h;
  final x0 = (ext.left * sx).floor(), y0 = (ext.top * sy).floor();
  final x1 = (ext.right * sx).ceil(), y1 = (ext.bottom * sy).ceil();
  return TileRect(x0, y0, math.max(x0 + 1, x1), math.max(y0 + 1, y1));
}

/// Returns the frame of [bounds] ([coverageBoundsFor]), with pixel (0, 0) at its top-left corner.
RasterFrame coverageFrameOf(TileRect bounds, GeometryChain chain, RasterFrame level) {
  final sx = level.width / chain.source.width, sy = level.height / chain.source.height;
  return RasterFrame(
    ui.Rect.fromLTRB(bounds.left / sx, bounds.top / sy, bounds.right / sx, bounds.bottom / sy),
    bounds.width,
    bounds.height,
  );
}

/// Returns the canonical coverage frame of the brush components of local adjustments (see
/// [coverageBoundsFor]).
RasterFrame coverageFrameFor(GeometryChain chain, RasterFrame level) =>
    coverageFrameOf(coverageBoundsFor(chain, level), chain, level);

/// Returns the radius in canonical pixels that denoise reads around a pixel ([DenoisePlan.halo]).
/// When denoising a region, the input must contain the output expanded by it.
int denoiseHalo(DocDenoiseNode n, double lodScale) => DenoisePlan.of(n, lodScale).halo;
