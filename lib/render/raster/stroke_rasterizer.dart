import 'dart:developer' show Timeline;
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';

import '../../core/document/stroke.dart';
import '../../core/geometry/raster_frame.dart';
import '../graph/gpu_pacer.dart';
import '../graph/intermediate_format.dart';
import '../graph/shader_registry.dart';
import '../float32.dart';
import '../graph/v2/named_uniforms.dart';
import 'stroke_fold.dart';
import 'stroke_gate.dart';

/// Maximum number of points per chunk (CHUNK_PTS in `dab_coverage.frag`).
const kStrokeChunkPoints = 32;

/// Maximum number of chunks per draw (MAX_CHUNKS in `dab_coverage.frag`), limited by the uniform
/// buffer: a runtime stage of Impeller has 6208 bytes, and 8 chunks take 5440. Strokes with more
/// chunks are split into regions with a draw each (see [StrokeRasterizer]).
const kStrokeChunksPerDraw = 8;

/// Maximum number of chunks per draw with a color gate (MAX_CHUNKS in `dab_coverage_gated.frag`).
/// The reference colors take uniform space too, so 8 do not fit.
const kStrokeGatedChunksPerDraw = 7;

/// Smallest edge in canvas pixels when splitting into regions. Regions up to this size are not
/// split further.
const kStrokeMinRegion = 64.0;

/// Largest edge in canvas pixels of a region chained through intermediate passes, which limits an
/// intermediate to 1024² (4 MB). Larger regions must be split: an intermediate for a whole stroke
/// on a large canonical layer would take about 100 MB, and Skia frees it only after a readback.
const kStrokeMaxChainRegion = 1024.0;

/// Size of unreleased intermediates in bytes (nominal, 8-bit RGBA) at which the rasterizer waits
/// for them and disposes them before going on. Within a chain it waits for the latest one
/// ([settleDeferredPass]); between draws it rasterizes the coverage canvas. Reached only by very
/// long chains or many adjacent regions that cannot be split.
const kStrokeTempBudgetBytes = 64 << 20;

/// Segments per group for culling in the shader (GROUP_SEGS in `dab_coverage.frag`). 8 groups cover
/// the 31 segments of a chunk.
const _kGroupSegments = 4;

/// Groups per chunk (CHUNK_GROUPS in `dab_coverage.frag`).
const _kChunkGroups = 8;

/// Value of ln(1 − flow) passed to the shader for flow = 1. exp(−30·F) is below 8-bit precision for
/// F ≥ 0.5.
const _kLogFlowOne = -30.0;

/// Antialiasing width in LOD pixels. Narrower soft edges are widened to it around their 0.5
/// contour.
const kStrokeAaPx = 1.0;

/// Polyline of a stroke on a canvas (the coverage frame): canvas position, radius in canvas pixels
/// including pressure, and ln(1 − flow) per point.
///
/// Deterministic: the same stroke and frame give bit-identical results, so live frames can be
/// promoted into the cache. Input points are used directly as vertices without resampling. Only
/// neighbors closer than [minStep] canvas pixels are merged, which limits the work on coarse LODs
/// with an error below a pixel. Both ends are always kept.
@immutable
final class StrokePolyline {
  final Float64List x, y, r, logFlow;

  /// Index of each kept point in the stroke, after merging points that are too close.
  final Int32List index;

  const StrokePolyline._(this.x, this.y, this.r, this.logFlow, this.index);

  int get length => x.length;

  /// Largest radius in canvas pixels.
  double get maxRadius => r.fold(0.0, math.max);

  /// Whether any point has flow < 1. The stroke then needs the accumulated value `1 − (1 −
  /// flow)^F`; otherwise its coverage is fMax.
  bool get needsAccum => logFlow.any((v) => v > _kLogFlowOne);

  factory StrokePolyline.of(Stroke s, RasterFrame frame, {double minStep = 0.25}) {
    final pts = s.points;
    final n = pts.length;
    // Radius from C pixels to canvas pixels: the geometric mean of both axes, which are usually
    // equal.
    final sx = frame.width / frame.extent.width;
    final sy = frame.height / frame.extent.height;
    final scale = math.sqrt(sx * sy);
    double d2(int a, int b) {
      final dx = (pts.x(a) - pts.x(b)) * sx, dy = (pts.y(a) - pts.y(b)) * sy;
      return dx * dx + dy * dy;
    }

    final min2 = minStep * minStep;
    final keep = <int>[0];
    for (var i = 1; i < n; i++) {
      if (i == n - 1) {
        // Always keep the last point. If it is too close to the previously kept one, drop that one
        // unless it is the first.
        if (keep.length > 1 && d2(keep.last, i) < min2) keep.removeLast();
        keep.add(i);
      } else if (d2(keep.last, i) >= min2) {
        keep.add(i);
      }
    }
    final m = keep.length;
    final x = Float64List(m), y = Float64List(m), r = Float64List(m), lf = Float64List(m);
    // Pressure mapping: size `mix(minSize, 1, curve(p))`, flow `mix(minFlow, 1, curve(p))`.
    final map = s.pressure;
    final gamma = map.size || map.flow ? map.gamma : 1.0;
    for (var k = 0; k < m; k++) {
      final i = keep[k];
      x[k] = frame.toPixelX(pts.x(i));
      y[k] = frame.toPixelY(pts.y(i));
      final c = PressureMapping.curveValue(pts.pressureAt(i), gamma);
      r[k] = s.radius * map.sizeScaleOf(c) * scale;
      final flow = (s.flow * map.flowScaleOf(c)).clamp(0.0, 1.0);
      lf[k] = flow >= 1.0 ? _kLogFlowOne : math.max(math.log(1 - flow), _kLogFlowOne);
    }
    return StrokePolyline._(x, y, r, lf, Int32List.fromList(keep));
  }

  /// Number of chunks of [kStrokeChunkPoints] points. Adjacent chunks share a point, so each
  /// segment belongs to one chunk.
  int get chunkCount => length <= kStrokeChunkPoints ? 1 : (length - 2) ~/ (kStrokeChunkPoints - 1) + 1;

  /// Returns the points of chunk [k].
  ({int start, int end}) chunkAt(int k) {
    final start = k * (kStrokeChunkPoints - 1);
    return (start: start, end: math.min(start + kStrokeChunkPoints, length));
  }

  /// Returns the bounds of the points [start, end), including radius and antialiased edge.
  ui.Rect boundsOf(int start, int end, double pad) {
    var minX = double.infinity, minY = double.infinity;
    var maxX = double.negativeInfinity, maxY = double.negativeInfinity;
    for (var i = start; i < end; i++) {
      final e = r[i] + pad;
      minX = math.min(minX, x[i] - e);
      minY = math.min(minY, y[i] - e);
      maxX = math.max(maxX, x[i] + e);
      maxY = math.max(maxY, y[i] + e);
    }
    return ui.Rect.fromLTRB(minX, minY, maxX, maxY);
  }
}

/// Rasterizes the coverage of brush components of local adjustments and of retouch strokes. There
/// is no CPU path.
///
/// Within a stroke, `c = min(fMax, 1 − (1 − flow)^F)` (see `dab_coverage.frag`). With flow = 1 the
/// cross-section is the tip curve. Between strokes, paint uses srcOver and erase dstOut, with the
/// opacity as the limit of the stroke. Coverage is stored as premultiplied white and read from
/// alpha.
///
/// Uses **neither advanced blend modes nor saveLayer**, which are slow on Impeller. The shader
/// combines up to [kStrokeChunksPerDraw] chunks in one draw onto the coverage canvas:
/// - A stroke within that limit takes one draw on its bounds.
/// - A longer one is split in space into disjoint regions ([planRegions]), each drawn once with
///   only the chunks that touch it.
/// - A stroke being painted (`fold` of `rasterize`) continues from its final chunks ([StrokeFold]),
///   so the number of passes does not grow with it ([_drawFolded]).
/// - Regions that cannot be split (large tip, scribbling in one place) chain groups of chunks
///   through deferred intermediate passes, up to [kStrokeMaxChainRegion]², which hold fMax and the
///   accumulated value. The last group draws onto the canvas.
/// The result does not depend on regions or chunks per draw, because the shader quantizes to 8 bits
/// after each chunk. All draw rectangles lie on whole pixels ([_pixelAligned]); they are bounds
/// with a margin, so rounding outward changes nothing.
///
/// Work is paced by frame ([GpuPacer]), so that hundreds of strokes do not block the GPU:
/// - Large canvases (from [kStrokeSplitMinPixels]) with many strokes are drawn cell by cell and
///   assembled ([_cellsFor]).
/// - When the draws on a canvas or cell fill a piece ([GpuPacer.pieceFull]), it is rasterized and
///   drawing continues on the result.
/// Between pieces and cells it can wait for the GPU, let frames through or cancel.
final class StrokeRasterizer {
  final ShaderRegistry shaders;

  StrokeRasterizer(this.shaders);

  /// For tests: maximum number of chunks per draw (1..[kStrokeChunksPerDraw]). Does not affect the
  /// result.
  @visibleForTesting
  static int? debugChunksPerDraw;

  /// For tests: replaces [kStrokeTempBudgetBytes]. A very small value waits after every
  /// intermediate pass and rasterizes the canvas after every draw. Does not affect the result.
  @visibleForTesting
  static int? debugTempBudgetBytes;

  /// For tests: intermediate passes and draws onto the coverage canvas in the last [rasterize].
  @visibleForTesting
  int debugLastIntermediatePasses = 0;
  @visibleForTesting
  int debugLastDraws = 0;

  /// For tests: how often the last [rasterize] rasterized the canvas midway, because of too many
  /// intermediates or a full piece.
  @visibleForTesting
  int debugLastFlushes = 0;

  /// For tests: number of cells in the last [rasterize], 0 when the canvas was drawn as a whole.
  @visibleForTesting
  int debugLastCells = 0;

  /// Total estimated cost of all draws in the last [rasterize], including intermediate passes
  /// ([GpuPacer.strokeDrawCost]), and their total area in pixels. For calibrating the cost model.
  double debugLastCost = 0;
  double debugLastDrawArea = 0;

  /// Totals over all rasterizers of the process: calls of [rasterize], draws onto coverage canvases
  /// and intermediate passes. They only grow, so use differences. On Impeller these counts, not the
  /// pixels, determine the cost of strokes.
  @visibleForTesting
  static int debugTotalRasterizations = 0;
  @visibleForTesting
  static int debugTotalDraws = 0;
  @visibleForTesting
  static int debugTotalIntermediatePasses = 0;

  /// Returns [r] rounded outward to whole pixels.
  static ui.Rect _pixelAligned(ui.Rect r) => ui.Rect.fromLTRB(
    r.left.floorToDouble(),
    r.top.floorToDouble(),
    r.right.ceilToDouble(),
    r.bottom.ceilToDouble(),
  );

  /// Returns the coverage of [strokes] on [frame]. The caller owns the image. Canvas pixels are the
  /// pixels of [frame].
  ///
  /// [region] limits the drawing to a rectangle on the pixel grid of [frame] and gives an image of
  /// that size. It is in whole pixels and may extend outside the frame, for example for a coverage
  /// frame larger than the source. The canvas is translated while **points and shader coordinates
  /// stay the same**, so every pixel is bit-identical to drawing the whole frame. Moving the points
  /// instead would round differently in float32. Strokes and chunks that do not touch the region
  /// are skipped.
  ///
  /// [base] holds the coverage of the preceding strokes on the same [frame] and [region] to
  /// continue from. Strokes are composited in order into 8-bit images, so the result equals drawing
  /// all of them from scratch. The coverage cache relies on this.
  ///
  /// [baseOrigin] is the integer position of the top-left corner of [base] on the grid of [frame].
  /// With it, [base] may be larger than [region] but must contain it; the part inside is copied
  /// exactly. Live frames use this to draw on a small part of the committed coverage without
  /// cropping it first.
  ///
  /// With [deferred], the final canvas pass does not wait until it is submitted (`rasterizePass`).
  /// The caller must use the image afterwards, and failures of intermediate passes are not reported
  /// here.
  ///
  /// [fold] holds the final chunks of the last stroke, which is being painted, on the same [frame].
  /// They are reused and extended with a bit-identical result. Ignored when [region] extends
  /// outside its `clip`.
  ///
  /// [checkpoint] is awaited each time the canvas was rasterized midway because of pacing. The
  /// caller can yield there, or cancel by throwing; intermediates are already disposed.
  Future<ui.Image> rasterize(
    RasterFrame frame,
    Iterable<Stroke> strokes, {
    ui.Image? base,
    ui.Offset? baseOrigin,
    ui.Rect? region,
    StrokeFold? fold,
    Future<void> Function()? checkpoint,
    bool deferred = false,
  }) => _rasterize(
    frame, strokes, null, //
    base: base, baseOrigin: baseOrigin, region: region, fold: fold, checkpoint: checkpoint, deferred: deferred,
  );

  /// Rasterizes with a color gate (Auto Mask). Parameters and result are as for [rasterize].
  ///
  /// The tip value and deposit of every segment of every stroke, erasing ones included, are
  /// multiplied by the gate of that segment (`dab_coverage_gated.frag`). The guide image of [gate]
  /// must contain [StrokeGate.neededFor] of what is drawn, or of [StrokeFold.clip] with [fold]. All
  /// calls that share a [fold] must use the same gate: tolerance, guide content and reference
  /// colors of the final points.
  Future<ui.Image> rasterizeGated(
    RasterFrame frame,
    Iterable<Stroke> strokes,
    StrokeGate gate, {
    ui.Image? base,
    ui.Offset? baseOrigin,
    ui.Rect? region,
    StrokeFold? fold,
    Future<void> Function()? checkpoint,
    bool deferred = false,
  }) => _rasterize(
    frame, strokes, gate, //
    base: base, baseOrigin: baseOrigin, region: region, fold: fold, checkpoint: checkpoint, deferred: deferred,
  );

  Future<ui.Image> _rasterize(
    RasterFrame frame,
    Iterable<Stroke> strokes,
    StrokeGate? gate, {
    ui.Image? base,
    ui.Offset? baseOrigin,
    ui.Rect? region,
    StrokeFold? fold,
    Future<void> Function()? checkpoint,
    bool deferred = false,
  }) async {
    final canvasRect =
        region ?? ui.Rect.fromLTWH(0, 0, frame.width.toDouble(), frame.height.toDouble());
    assert(
      gate == null ||
          (gate.guide.width == gate.guideRect.width &&
              gate.guide.height == gate.guideRect.height &&
              gate.guideRect.intersect(gate.neededFor(canvasRect)) == gate.neededFor(canvasRect)),
      'guide image ${gate.guideRect} does not contain what $canvasRect reads: ${gate.neededFor(canvasRect)} (canonical layer ${gate.layerRect})',
    );
    assert(
      canvasRect == _pixelAligned(canvasRect) && canvasRect.width >= 1 && canvasRect.height >= 1,
      'region must lie on whole pixels: $canvasRect',
    );
    final width = canvasRect.width.toInt(), height = canvasRect.height.toInt();
    assert(base == null || baseOrigin != null || (base.width == width && base.height == height));
    assert(
      base == null ||
          baseOrigin == null ||
          (baseOrigin == ui.Offset(baseOrigin.dx.roundToDouble(), baseOrigin.dy.roundToDouble()) &&
              (baseOrigin & ui.Size(base.width.toDouble(), base.height.toDouble())).contains(canvasRect.topLeft) &&
              baseOrigin.dx + base.width >= canvasRect.right &&
              baseOrigin.dy + base.height >= canvasRect.bottom),
      'base (top-left $baseOrigin, ${base.width}×${base.height}) does not contain $canvasRect',
    );
    final baseAt = baseOrigin ?? canvasRect.topLeft;
    debugLastIntermediatePasses = 0;
    debugLastDraws = 0;
    debugLastFlushes = 0;
    debugLastCells = 0;
    debugLastCost = 0;
    debugLastDrawArea = 0;
    debugTotalRasterizations++;
    final trace = debugPassTrace;
    final traceStart = trace == null ? 0 : Timeline.now;

    // Polyline and bounds in whole pixels of each stroke on this frame, without strokes that miss
    // the canvas.
    final prepared = <_PreparedStroke>[];
    if (fold != null && fold.clip.expandToInclude(canvasRect) != fold.clip) fold = null;
    assert(fold == null || fold.frame == frame);
    final live = fold == null ? null : strokes.last;
    for (final s in strokes) {
      if (s.points.isEmpty || s.opacity <= 0 || s.flow <= 0) continue;
      final line = identical(s, live) ? fold!.begin(s) : StrokePolyline.of(s, frame);
      final bounds = _pixelAligned(line.boundsOf(0, line.length, kStrokeAaPx));
      final rect = bounds.intersect(canvasRect);
      if (rect.isEmpty || rect.width <= 0 || rect.height <= 0) continue;
      prepared.add((stroke: s, line: line, bounds: bounds, gate: gate == null ? null : _GatedStroke.of(gate, s)));
    }
    if (prepared.isEmpty || !identical(prepared.last.stroke, live)) fold = null;
    final cells = fold != null ? null : _cellsFor(prepared, canvasRect);
    final result = cells == null
        ? await _rasterizeCanvas(
            prepared, canvasRect, //
            base: base, baseOrigin: baseAt, fold: fold, checkpoint: checkpoint, deferred: deferred,
          )
        : await _rasterizeCells(prepared, canvasRect, cells, base: base, baseOrigin: baseAt, checkpoint: checkpoint);
    trace?.call(
      'strokes=${prepared.length} draws=$debugLastDraws mid=$debugLastIntermediatePasses '
      'flush=$debugLastFlushes cells=$debugLastCells',
      traceStart,
      Timeline.now,
      width,
      height,
    );
    return result;
  }

  /// Smallest canvas in pixels that is drawn cell by cell when it has many strokes. On smaller
  /// ones, stopping midway only costs copying a small image.
  static const int kStrokeSplitMinPixels = 1500000;

  /// For tests: replaces [kStrokeSplitMinPixels].
  @visibleForTesting
  static int? debugSplitMinPixels;

  /// Range of the cell edge in canvas pixels.
  static const double kStrokeCellMinEdge = 256, kStrokeCellMaxEdge = 1024;

  /// Splits [canvasRect] evenly into cells of about one piece of work each, when pacing is on, the
  /// canvas is large and the strokes cost more than two pieces. Otherwise returns null.
  ///
  /// Rasterizing a large canvas midway and continuing on it would add a pass over the whole canvas
  /// at every stop. Cells only draw their own area, which adds up to one canvas, and are assembled
  /// once at the end, however many there are. Cells without strokes are not drawn.
  List<ui.Rect>? _cellsFor(List<_PreparedStroke> strokes, ui.Rect canvasRect) {
    if (!GpuPacer.enabled) return null;
    final area = canvasRect.width * canvasRect.height;
    if (area < (debugSplitMinPixels ?? kStrokeSplitMinPixels)) return null;
    var est = 0.0;
    for (final p in strokes) {
      final r = p.bounds.intersect(canvasRect);
      est += GpuPacer.strokeDrawCost(r.width * r.height, accum: p.line.needsAccum, gated: p.gate != null);
    }
    final piece = GpuPacer.pieceMs;
    if (est < 2 * piece) return null;
    final want = (est / piece).ceil();
    final edge = math.sqrt(area / want).clamp(kStrokeCellMinEdge, kStrokeCellMaxEdge);
    final nx = (canvasRect.width / edge).ceil(), ny = (canvasRect.height / edge).ceil();
    if (nx * ny < 2) return null;
    final w = canvasRect.width.toInt(), h = canvasRect.height.toInt();
    double x(int i) => canvasRect.left + (w * i ~/ nx);
    double y(int j) => canvasRect.top + (h * j ~/ ny);
    return [
      for (var j = 0; j < ny; j++)
        for (var i = 0; i < nx; i++) ui.Rect.fromLTRB(x(i), y(j), x(i + 1), y(j + 1)),
    ];
  }

  /// Draws disjoint [cells] that cover [canvasRect] one by one and assembles them. Each cell is
  /// drawn as if it were the `region` of its own call, so the result is bit-identical to drawing
  /// the canvas as a whole.
  Future<ui.Image> _rasterizeCells(
    List<_PreparedStroke> strokes,
    ui.Rect canvasRect,
    List<ui.Rect> cells, {
    ui.Image? base,
    required ui.Offset baseOrigin,
    Future<void> Function()? checkpoint,
  }) async {
    final parts = <(ui.Image, ui.Rect)>[];
    try {
      for (final cell in cells) {
        final mine = [for (final p in strokes) if (p.bounds.overlaps(cell)) p];
        // No stroke touches this cell: the assembled image shows the base there, or nothing without
        // one.
        if (mine.isEmpty) continue;
        final img = await _rasterizeCanvas(mine, cell, base: base, baseOrigin: baseOrigin, checkpoint: checkpoint);
        parts.add((img, cell));
        debugLastCells++;
        // Between cells the caller can yield or cancel.
        if (checkpoint != null) await checkpoint();
      }
      final recorder = ui.PictureRecorder();
      final c = ui.Canvas(recorder)..translate(-canvasRect.left, -canvasRect.top);
      final copy = ui.Paint()..blendMode = ui.BlendMode.src;
      if (base != null) c.drawImage(base, baseOrigin, copy);
      for (final (img, cell) in parts) {
        c.drawImage(img, cell.topLeft, copy);
      }
      final pic = recorder.endRecording();
      try {
        return await rasterizePass(pic, canvasRect.width.toInt(), canvasRect.height.toInt(), heavy: true);
      } finally {
        pic.dispose();
      }
    } finally {
      for (final (img, _) in parts) {
        img.dispose();
      }
    }
  }

  /// Draws [strokes] in order on [canvasRect], a rectangle on the pixel grid of the frame, and
  /// returns an image of that size. [base] holds the preceding strokes, with its top-left corner at
  /// [baseOrigin], and may be larger than [canvasRect]. [fold] belongs to the last stroke.
  Future<ui.Image> _rasterizeCanvas(
    List<_PreparedStroke> strokes,
    ui.Rect canvasRect, {
    ui.Image? base,
    required ui.Offset baseOrigin,
    StrokeFold? fold,
    Future<void> Function()? checkpoint,
    bool deferred = false,
  }) async {
    final width = canvasRect.width.toInt(), height = canvasRect.height.toInt();
    final origin = canvasRect.topLeft;
    // Either all or none of the strokes in a call have a gate.
    final gated = strokes.isNotEmpty && strokes.first.gate != null;
    final maxChunks = gated ? kStrokeGatedChunksPerDraw : kStrokeChunksPerDraw;
    final perDraw = (debugChunksPerDraw ?? maxChunks).clamp(1, maxChunks);
    final budget = debugTempBudgetBytes ?? kStrokeTempBudgetBytes;

    // Translate the canvas to the integer top-left corner of canvasRect. All draws then use pixel
    // coordinates of the frame.
    ui.Canvas begin(ui.PictureRecorder r, ui.Image? under, ui.Offset at) {
      final c = ui.Canvas(r)..translate(-origin.dx, -origin.dy);
      if (under != null) {
        c.drawImage(under, at, ui.Paint()..blendMode = ui.BlendMode.src);
      }
      return c;
    }

    ui.PictureRecorder? recorder = ui.PictureRecorder();
    var canvas = begin(recorder, base, baseOrigin);
    // Cost of the canvas pass itself, which copies the base when continuing. The cost of the
    // recorded stroke draws is in temps ([GpuPacer]).
    final canvasCost = GpuPacer.passCost(width, height);
    // Shader of the coverage canvas pass: one per pass, disposed after recording.
    NamedUniforms? u;
    // Images not yet checked and disposed: deferred intermediates, checked after the canvas pass,
    // and the canvas of the last midway rasterization. Disposed once the canvas is rasterized.
    final temps = _Temps();
    final live = fold == null ? null : strokes.last.stroke;
    try {
      for (final p in strokes) {
        final s = p.stroke;
        final rect = p.bounds.intersect(canvasRect);
        if (rect.isEmpty || rect.width <= 0 || rect.height <= 0) continue;
        final folding = identical(s, live) ? fold : null;
        final chunks = folding != null ? const <_StrokeChunk>[] : _StrokeChunk.of(p.line, rect);
        if (folding == null && chunks.isEmpty) continue;
        final accum = p.line.needsAccum;
        final paint = ui.Paint()
          ..blendMode = s.mode == StrokeMode.erase ? ui.BlendMode.dstOut : ui.BlendMode.srcOver;

        // Draws the last group of a region onto the coverage canvas.
        Future<void> draw(_RegionDraw d) async {
          final shader = u ??= NamedUniforms.of(shaders, _shaderOf(p));
          _bind(shader, p, d, accum: accum, output: true);
          canvas.drawRect(d.drawRect, paint..shader = shader.shader);
          debugLastDraws++;
          debugTotalDraws++;
          temps.cost += _account(p, d.drawRect, accum: accum);

          // Pacing: stop once the draws on this canvas fill a piece. On a large canvas a piece
          // costs several times the copy of the base that each stop needs.
          if (temps.bytes < budget && !GpuPacer.pieceFull(temps.cost, canvasCost: canvasCost)) return;
          // Too many intermediates, or a full piece: rasterize the canvas so far, dispose the
          // intermediates and continue on the result. Regions are disjoint and each draw is the
          // complete result of the stroke there, so stopping within a stroke does not change the
          // result.
          final pic = recorder!.endRecording();
          recorder = null;
          shader.dispose();
          u = null;
          final ui.Image soFar;
          try {
            soFar = await rasterizePass(pic, width, height, heavy: true, cost: canvasCost + temps.cost);
            debugLastFlushes++;
          } finally {
            pic.dispose();
          }
          temps.cost = 0;
          try {
            temps.check();
          } catch (_) {
            soFar.dispose();
            rethrow;
          }
          temps
            ..dispose()
            ..images.add(soFar);
          // Between pieces the caller can yield or cancel.
          if (checkpoint != null) await checkpoint();
          final r = recorder = ui.PictureRecorder();
          canvas = begin(r, soFar, origin);
        }

        if (folding != null) {
          await _drawFolded(p, folding, rect, accum: accum, perDraw: perDraw, temps: temps, draw: draw);
        } else {
          await _drawChunks(p, chunks, rect, accum: accum, perDraw: perDraw, temps: temps, draw: draw);
        }
      }
      final pic = recorder!.endRecording();
      recorder = null;
      u?.dispose();
      u = null;
      final ui.Image result;
      try {
        result = await rasterizePass(pic, width, height, heavy: true, deferred: deferred, cost: canvasCost + temps.cost);
      } finally {
        pic.dispose();
      }
      // Without waiting, the raster tasks of the intermediates have not run yet and failures cannot
      // be detected (see `deferred` of [rasterize]).
      if (deferred) return result;
      try {
        temps.check();
      } catch (_) {
        result.dispose();
        rethrow;
      }
      return result;
    } finally {
      u?.dispose();
      recorder?.endRecording().dispose();
      temps.dispose();
    }
  }

  /// Draws a stroke being painted ([fold]) in [rect], bit-identical to [_drawChunks] with all
  /// chunks.
  ///
  /// If no touched cell has a folded image and each region fits in one draw, draws like that.
  /// Otherwise goes cell by cell and continues from the folded image with the remaining chunks that
  /// touch the area. If those do not fit in one draw, folds all final chunks right away, which
  /// leaves only the one or two chunks at the end that are not final.
  ///
  /// If nothing was folded in this frame, folds at most one cell for later frames: one whose
  /// remaining chunks almost fill a draw ([StrokeFold.ahead]), or one with many chunks and no image
  /// yet ([StrokeFold.first]).
  Future<void> _drawFolded(
    _PreparedStroke p,
    StrokeFold fold,
    ui.Rect rect, {
    required bool accum,
    required int perDraw,
    required _Temps temps,
    required Future<void> Function(_RegionDraw d) draw,
  }) async {
    final cells = fold.cellsIn(rect);
    final tail = [for (var k = fold.finalChunks; k < p.line.chunkCount; k++) k];
    StrokeFoldCell? next;
    var most = 0;
    final first = StrokeFold.first(perDraw);
    void consider(StrokeFoldCell cell, int left, int enough) {
      if (cell.unfoldedCount == 0 || left <= most) return;
      if (left < enough && cell.unfoldedCount < first) return;
      next = cell;
      most = left;
    }

    if (cells.every((c) => c.image == null)) {
      final chunks = _StrokeChunk.of(p.line, rect);
      if (chunks.isEmpty) return;
      final regions = planRegions(rect, [for (final c in chunks) c.rect], perDraw);
      if (regions.every((r) => r.chunks.length <= perDraw)) {
        await _drawChunks(p, chunks, rect, accum: accum, perDraw: perDraw, temps: temps, draw: draw);
        for (final cell in cells) {
          consider(cell, cell.unfoldedCount, first);
        }
        if (next != null) await _foldCell(p, next!, perDraw);
        fold.trim();
        return;
      }
    }
    var folded = false;
    for (final cell in cells) {
      final region = cell.bounds.intersect(rect);
      var chunks = _StrokeChunk.of(p.line, region, cell.unfolded.followedBy(tail));
      if (chunks.length > perDraw && cell.unfoldedCount > 0) {
        await _foldCell(p, cell, perDraw);
        folded = true;
        chunks = _StrokeChunk.of(p.line, region, tail);
      }
      final prev = cell.image != null && cell.rect.overlaps(region) ? (image: cell.image!, rect: cell.rect) : null;
      if (chunks.isEmpty) {
        if (prev == null) continue;
        chunks = [_StrokeChunk.none];
      }
      // Draw the whole cell without splitting it into regions, because [prev] must be carried over
      // where no chunk touches.
      await draw(
        chunks.length <= perDraw
            ? _RegionDraw(region, chunks, prev)
            : await _relay(p, chunks, region, from: prev, accum: accum, perDraw: perDraw, temps: temps),
      );
      consider(cell, chunks.length, StrokeFold.ahead(perDraw));
    }
    if (!folded && next != null) await _foldCell(p, next!, perDraw);
    fold.trim();
  }

  /// Folds the final chunks of [cell] that are not in its image yet, in one pass: copies the old
  /// image and draws the new chunks on it (mode 0), chaining where one draw is not enough. The
  /// image serves later frames, so it is detached from its inputs ([detachImage]).
  Future<void> _foldCell(_PreparedStroke p, StrokeFoldCell cell, int perDraw) async {
    StrokeFold.debugFolds++;
    // With pressure on flow, later points can have flow < 1 even if the first ones do not, so keep
    // the accumulated value too.
    final accum = p.line.needsAccum || p.stroke.pressure.flow;
    final chunks = _StrokeChunk.of(p.line, cell.bounds, cell.unfolded);
    final prev = cell.image == null ? null : (image: cell.image!, rect: cell.rect);
    final area = _RegionDraw(cell.bounds, chunks, null).drawRect;
    final rect = prev == null ? area : area.expandToInclude(prev.rect);
    final width = rect.width.toInt(), height = rect.height.toInt();
    final temps = _Temps();
    final u = NamedUniforms.of(shaders, _shaderOf(p));
    final recorder = ui.PictureRecorder();
    ui.Picture? pic;
    try {
      try {
        final canvas = ui.Canvas(recorder)..translate(-rect.left, -rect.top);
        if (prev != null) canvas.drawImage(prev.image, prev.rect.topLeft, ui.Paint()..blendMode = ui.BlendMode.src);
        Future<void> draw(_RegionDraw d) async {
          _bind(u, p, d, accum: accum, output: false);
          canvas.drawRect(d.drawRect, ui.Paint()..shader = u.shader);
          temps.cost += _account(p, d.drawRect, accum: accum);
        }

        await _drawChunks(p, chunks, area, from: prev, accum: accum, perDraw: perDraw, temps: temps, draw: draw);
      } finally {
        pic = recorder.endRecording();
        u.dispose();
      }
      final cost = GpuPacer.passCost(width, height) + temps.cost;
      final image = await detachImage(
        await rasterizePass(pic, width, height, heavy: true, deferred: true, cost: cost),
      );
      debugLastIntermediatePasses++;
      debugTotalIntermediatePasses++;
      try {
        // If detaching waited, the intermediates are rasterized as well. Otherwise the caller
        // checks (`deferred` of `rasterizePass`).
        if (!deferredResultsNeedMark) temps.check();
      } catch (_) {
        image.dispose();
        rethrow;
      }
      cell.put(image, rect);
    } finally {
      pic?.dispose();
      temps.dispose();
    }
  }

  /// Draws the [chunks] of a stroke, in stroke order, in [rect] on top of [from].
  ///
  /// Splits into disjoint regions ([planRegions]), each with only the chunks that touch it. Regions
  /// that need more than one draw are chained first ([_relay]), and [draw] receives the last group.
  /// Regions without chunks are not drawn; the caller must have copied [from] there.
  Future<void> _drawChunks(
    _PreparedStroke p,
    List<_StrokeChunk> chunks,
    ui.Rect rect, {
    _PrevImage? from,
    required bool accum,
    required int perDraw,
    required _Temps temps,
    required Future<void> Function(_RegionDraw d) draw,
  }) async {
    for (final r in planRegions(rect, [for (final c in chunks) c.rect], perDraw)) {
      final mine = [for (final i in r.chunks) chunks[i]];
      final d = mine.length <= perDraw
          ? _RegionDraw(r.rect, mine, from)
          : await _relay(p, mine, r.rect, from: from, accum: accum, perDraw: perDraw, temps: temps);
      await draw(d);
    }
  }

  /// Chains the chunks of a region in groups of [perDraw], starting on top of [from]. Each group
  /// except the last takes an intermediate pass. Returns the last group with the image it reads.
  /// [temps] holds the images on the way.
  Future<_RegionDraw> _relay(
    _PreparedStroke p,
    List<_StrokeChunk> chunks,
    ui.Rect rect, {
    _PrevImage? from,
    required bool accum,
    required int perDraw,
    required _Temps temps,
  }) async {
    final budget = debugTempBudgetBytes ?? kStrokeTempBudgetBytes;
    final last = (chunks.length - 1) ~/ perDraw * perDraw;
    _PrevImage? prev;
    // Earlier intermediates of this chain, still referenced by the display lists of later ones.
    final older = _Temps();
    try {
      for (var c0 = 0; c0 < last; c0 += perDraw) {
        final group = _RegionDraw(rect, chunks.sublist(c0, c0 + perDraw), prev ?? from);
        final next = await _intermediatePass(p, group, accum: accum);
        temps.cost += _account(p, rect, accum: accum);
        if (prev != null) older.add(prev.image);
        prev = (image: next, rect: rect);
        debugLastIntermediatePasses++;
        debugTotalIntermediatePasses++;
        if (older.images.isNotEmpty && temps.bytes + older.bytes >= budget) {
          // The chain has grown too large: wait for the latest image, which implies all earlier
          // ones, then check and dispose those.
          prev = null; // settleDeferredPass has already disposed it on failure
          prev = (image: await settleDeferredPass(next), rect: rect);
          older
            ..check()
            ..dispose();
        }
      }
    } catch (_) {
      prev?.image.dispose();
      older.dispose();
      rethrow;
    }
    older.images.forEach(temps.add);
    if (prev != null) temps.add(prev.image);
    return _RegionDraw(rect, chunks.sublist(last), prev);
  }

  /// Returns the intermediate of the first [count] chunks of [stroke] in [rect], an integer
  /// rectangle on the grid of the frame (mode 0: R = fMax so far, G = accumulated), with a color
  /// gate if [gate] is given. For tests.
  @visibleForTesting
  Future<ui.Image> debugIntermediate(RasterFrame frame, Stroke stroke, ui.Rect rect, int count, {StrokeGate? gate}) async {
    final line = StrokePolyline.of(stroke, frame);
    final p = (stroke: stroke, line: line, bounds: rect, gate: gate == null ? null : _GatedStroke.of(gate, stroke));
    final chunks = _StrokeChunk.of(line, rect).sublist(0, count);
    return await settleDeferredPass(
      await _intermediatePass(p, _RegionDraw(rect, chunks, null), accum: line.needsAccum),
    );
  }

  static ShaderId _shaderOf(_PreparedStroke p) => p.gate == null ? ShaderId.dabCoverage : ShaderId.dabCoverageGated;

  /// Returns the cost of a draw or intermediate pass for the pixels of stroke [p] in [rect].
  /// [accum] is whether the accumulated flow is needed.
  double _account(_PreparedStroke p, ui.Rect rect, {required bool accum}) {
    final area = rect.width * rect.height;
    final cost = GpuPacer.strokeDrawCost(area, accum: accum, gated: p.gate != null);
    debugLastCost += cost;
    debugLastDrawArea += area;
    return cost;
  }

  /// Splits the bounds [rect] of a stroke into disjoint regions, each with the indices of the
  /// chunks that touch it, in stroke order. [chunkRects] are the bounds of the chunks in whole
  /// pixels. Regions without chunks are left out.
  ///
  /// A region with at most [perDraw] chunks takes one draw. Others are either chained, with an
  /// intermediate pass per group except the last, or halved along the longer edge on whole pixels,
  /// each half choosing again. Picks the option with fewer intermediate passes, then fewer draws,
  /// subject to:
  /// - Regions larger than [kStrokeMaxChainRegion] cannot be chained, because the intermediate
  ///   would be too large.
  /// - Regions up to [kStrokeMinRegion] are not split.
  /// A long stroke that does not turn back needs no intermediate pass. With a tip larger than the
  /// region, or scribbling in one place, both halves touch nearly all chunks, so the region is
  /// chained as a whole.
  @visibleForTesting
  static List<({ui.Rect rect, List<int> chunks})> planRegions(
    ui.Rect rect,
    List<ui.Rect> chunkRects,
    int perDraw,
  ) {
    // Cost = intermediate passes + a tiny factor × draws.
    const drawCost = 1 / 1024;
    ({double cost, List<({ui.Rect rect, List<int> chunks})> regions}) best(ui.Rect r, List<int> c) {
      if (c.isEmpty) return (cost: 0, regions: const []);
      final whole = (
        cost: (c.length - 1) ~/ perDraw + drawCost,
        regions: [(rect: r, chunks: c)],
      );
      final size = math.max(r.width, r.height);
      if (c.length <= perDraw || size <= kStrokeMinRegion) return whole;
      final ui.Rect a, b;
      if (r.width >= r.height) {
        final mid = r.left + (r.width / 2).floorToDouble();
        a = ui.Rect.fromLTRB(r.left, r.top, mid, r.bottom);
        b = ui.Rect.fromLTRB(mid, r.top, r.right, r.bottom);
      } else {
        final mid = r.top + (r.height / 2).floorToDouble();
        a = ui.Rect.fromLTRB(r.left, r.top, r.right, mid);
        b = ui.Rect.fromLTRB(r.left, mid, r.right, r.bottom);
      }
      final ca = [for (final i in c) if (chunkRects[i].overlaps(a)) i];
      final cb = [for (final i in c) if (chunkRects[i].overlaps(b)) i];
      final canChain = size <= kStrokeMaxChainRegion;
      // Both halves still touch all chunks, so splitting cannot help: neither half would cost less
      // than the whole.
      if (canChain && ca.length == c.length && cb.length == c.length) return whole;
      final sa = best(a, ca), sb = best(b, cb);
      final split = (cost: sa.cost + sb.cost, regions: [...sa.regions, ...sb.regions]);
      return canChain && whole.cost <= split.cost ? whole : split;
    }

    return best(rect, [for (var i = 0; i < chunkRects.length; i++) i]).regions;
  }

  /// Runs the intermediate pass of a group of chunks in a region. The image has the size of the
  /// region, with R = fMax so far and G = accumulated (mode 0 of `dab_coverage.frag`). `d.prev` is
  /// the preceding result and is not disposed here.
  Future<ui.Image> _intermediatePass(_PreparedStroke p, _RegionDraw d, {required bool accum}) async {
    final rect = d.rect;
    final recorder = ui.PictureRecorder();
    final u = NamedUniforms.of(shaders, _shaderOf(p));
    final ui.Picture pic;
    try {
      // Translate the canvas to the integer top-left corner of rect. Shader coordinates remain
      // pixels of the coverage canvas.
      final canvas = ui.Canvas(recorder)..translate(-rect.left, -rect.top);
      _bind(u, p, d, accum: accum, output: false);
      // Undrawn parts are transparent black = (fMax 0, accumulated 0). The shader outputs alpha 1,
      // so srcOver replaces.
      canvas.drawRect(d.drawRect, ui.Paint()..shader = u.shader);
    } finally {
      pic = recorder.endRecording();
      u.dispose();
    }
    try {
      // The caller adds the cost to the canvas pass, because this one is deferred.
      return await rasterizePass(
        pic,
        rect.width.toInt(),
        rect.height.toInt(),
        heavy: true,
        deferred: true,
        cost: 0,
      );
    } finally {
      pic.dispose();
    }
  }

  /// Binds the chunks of a draw (`d.chunks`) to [u]: up to [kStrokeChunksPerDraw], or
  /// [kStrokeGatedChunksPerDraw] with a gate, in stroke order and not necessarily adjacent.
  /// [output] is true for a draw onto the coverage canvas and false for an intermediate.
  void _bind(NamedUniforms u, _PreparedStroke p, _RegionDraw d, {required bool accum, required bool output}) {
    final s = p.stroke, line = p.line, chunks = d.chunks, prev = d.prev;
    final gate = p.gate;
    assert(chunks.isNotEmpty && chunks.length <= (gate == null ? kStrokeChunksPerDraw : kStrokeGatedChunksPerDraw));
    final last = line.length - 1;
    final pts = <double>[];
    final groups = <double>[];
    final boxes = <double>[];
    final infos = <double>[];
    for (final c in chunks) {
      pts.addAll(c.points);
      groups.addAll(c.groups);
      boxes.addAll([c.box.left, c.box.top, c.box.right, c.box.bottom]);
      infos.addAll(c.info);
    }
    u.vec4Array('uPts', pts);
    u.vec4Array('uGroups', groups);
    u.vec4Array('uChunkBox', boxes);
    u.vec4Array('uChunk', infos);
    u.vec4('uLast', line.x[last], line.y[last], line.r[last], line.logFlow[last]);
    u.vec4('uTip', s.hardness.clamp(0.0, 1.0), kStrokeAaPx, accum ? 1 : 0, s.opacity.clamp(0.0, 1.0));
    u.vec4('uOut', chunks.length.toDouble(), output ? 1 : 0, prev != null ? 1 : 0, 0);
    if (prev != null) {
      final r = prev.rect;
      u.vec4('uPrevRect', r.left, r.top, r.width, r.height);
    } else {
      u.vec4('uPrevRect', 0, 0, 1, 1);
    }
    // A draw without uPrev still needs an image bound.
    u.sampler('uPrev', prev?.image ?? blankSamplerImage());
    if (gate != null) gate.bind(u, line, chunks);
    u.debugExpectAll(shaderUniformNames[_shaderOf(p)]!);
  }
}

/// What a gated stroke needs: the gate and the reference color of each point.
final class _GatedStroke {
  final StrokeGate gate;
  final Uint8List refs;

  const _GatedStroke._(this.gate, this.refs);

  factory _GatedStroke.of(StrokeGate gate, Stroke s) {
    final refs = gate.refsOf(s);
    assert(refs.length == s.points.length * 3, '${refs.length} bytes of reference colors for a stroke of ${s.points.length} points');
    return _GatedStroke._(gate, refs);
  }

  /// Binds what `dab_coverage_gated.frag` has in addition: the tolerance, the guide image and the
  /// reference colors of [chunks].
  void bind(NamedUniforms u, StrokePolyline line, List<_StrokeChunk> chunks) {
    u.vec4('uGate', f32Div(1, gate.tolerance.clamp(kAutoMaskMinTolerance, 1.0)), 0, 0, 0);
    final g = gate.guideRect, v = gate.layerRect;
    u.vec4('uGuideRect', g.left, g.top, f32Div(1, g.width), f32Div(1, g.height));
    u.vec4('uGuideValid', v.left, v.top, v.right, v.bottom);
    u.sampler('uGuide', gate.guide);
    final last = line.index[line.length - 1] * 3;
    u.vec4('uLastRef', refs[last].toDouble(), refs[last + 1].toDouble(), refs[last + 2].toDouble(), 0);
    // One float per point: R·65536 + G·256 + B.
    final packed = <double>[];
    for (final c in chunks) {
      final n = c.info[0].toInt();
      for (var i = 0; i < kStrokeChunkPoints; i++) {
        final o = i < n ? line.index[c.start + i] * 3 : -1;
        packed.add(o < 0 ? 0 : refs[o] * 65536.0 + refs[o + 1] * 256.0 + refs[o + 2]);
      }
    }
    u.vec4Array('uRefs', packed);
  }
}

/// A stroke prepared for a frame: its polyline and its bounds, which include radius and antialiased
/// edge, rounded outward to whole pixels and not clipped to the canvas. [gate] holds the color gate
/// and reference colors, if any.
typedef _PreparedStroke = ({Stroke stroke, StrokePolyline line, ui.Rect bounds, _GatedStroke? gate});

/// Result of the preceding chunks (output of mode 0 of `dab_coverage.frag`) and its rectangle on
/// the canvas. Counts as 0 outside.
typedef _PrevImage = ({ui.Image image, ui.Rect rect});

/// A draw in region [rect] with [chunks], on top of [prev].
final class _RegionDraw {
  final ui.Rect rect;
  final List<_StrokeChunk> chunks;
  final _PrevImage? prev;

  const _RegionDraw(this.rect, this.chunks, this.prev);

  /// Rectangle to draw: the bounds of the chunks in whole pixels, joined with the rectangle of
  /// [prev], where preceding chunks may contribute.
  ui.Rect get drawRect {
    var all = prev?.rect ?? chunks.first.rect;
    for (final c in chunks) {
      if (!identical(c, _StrokeChunk.none)) all = all.expandToInclude(c.rect);
    }
    return all.intersect(rect);
  }
}

/// Images not yet checked and disposed, and the cost recorded for the same pass.
final class _Temps {
  final images = <ui.Image>[];

  /// Total size in bytes of the images passed to [add] (nominal, 8-bit RGBA).
  int bytes = 0;
  double cost = 0;

  void add(ui.Image image) {
    images.add(image);
    bytes += image.width * image.height * 4;
  }

  /// Checks each image for rasterization failures. Deferred intermediate passes (`rasterizePass`)
  /// do not report them, so call this after waiting for a later pass, whose raster task runs after
  /// theirs.
  void check() => images.forEach(throwIfRasterizationFailed);

  void dispose() {
    for (final img in images) {
      img.dispose();
    }
    images.clear();
    bytes = 0;
  }
}

/// A chunk of a stroke, up to [kStrokeChunkPoints] points, prepared in the uniform layout of
/// `dab_coverage.frag`.
final class _StrokeChunk {
  /// Points as x, y, R, ln(1 − flow), padded with 0 to [kStrokeChunkPoints] points.
  final Float64List points;

  /// Bounds of each group of 4 segments, expanded by R and the antialiasing width like those of the
  /// chunk, padded with 0 to 8 groups. The shader skips groups whose bounds exclude the pixel.
  final Float64List groups;

  /// Bounds of all points, expanded by R and the antialiasing width. The chunk contributes exactly
  /// 0 to pixels outside.
  final ui.Rect box;

  /// [box] rounded outward to whole pixels and clipped to the bounds of the stroke on the canvas.
  final ui.Rect rect;

  /// Number of points, then three flags (0 or 1): the first point starts the stroke, the last point
  /// ends it, all points have the same R.
  final List<double> info;

  /// Index of the first point in the polyline.
  final int start;

  const _StrokeChunk(this.points, this.groups, this.box, this.rect, this.info, this.start);

  /// A chunk without points, which contributes nowhere. For draws that only carry over the
  /// preceding result.
  static final none = _StrokeChunk(
    Float64List(kStrokeChunkPoints * 4), Float64List(_kChunkGroups * 4), ui.Rect.zero, ui.Rect.zero, const [0, 0, 0, 0], 0, //
  );

  /// Returns the chunks of [line], or only those in [only] (increasing indices), without those
  /// completely outside [clip], the bounds of the stroke on the canvas.
  static List<_StrokeChunk> of(StrokePolyline line, ui.Rect clip, [Iterable<int>? only]) {
    final last = line.length - 1;
    final out = <_StrokeChunk>[];
    for (final k in only ?? Iterable<int>.generate(line.chunkCount)) {
      final c = line.chunkAt(k);
      final box = line.boundsOf(c.start, c.end, kStrokeAaPx);
      final rect = StrokeRasterizer._pixelAligned(box).intersect(clip);
      if (rect.width <= 0 || rect.height <= 0) continue;
      final points = Float64List(kStrokeChunkPoints * 4);
      var sameRadius = true;
      for (var i = c.start, o = 0; i < c.end; i++) {
        if (line.r[i] != line.r[c.start]) sameRadius = false;
        points[o++] = line.x[i];
        points[o++] = line.y[i];
        points[o++] = line.r[i];
        points[o++] = line.logFlow[i];
      }
      final groups = Float64List(_kChunkGroups * 4);
      for (var g = c.start, o = 0; g < c.end - 1; g += _kGroupSegments) {
        final b = line.boundsOf(g, math.min(g + _kGroupSegments + 1, c.end), kStrokeAaPx);
        groups[o++] = b.left;
        groups[o++] = b.top;
        groups[o++] = b.right;
        groups[o++] = b.bottom;
      }
      out.add(
        _StrokeChunk(points, groups, box, rect, [
          (c.end - c.start).toDouble(),
          c.start == 0 ? 1 : 0,
          c.end - 1 == last ? 1 : 0,
          sameRadius ? 1 : 0,
        ], c.start),
      );
    }
    return out;
  }
}
