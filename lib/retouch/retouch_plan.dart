import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import '../core/document/document.dart';
import '../core/geometry/raster_frame.dart';
import '../core/registry/retouch_tools.dart';
import '../persistence/codec_v2/codec_v2.dart';
import '../render/graph/v2/doc_graph.dart';
import '../render/tiles/tile_id.dart';
import 'retouch_runtime.dart';

/// Largest coverage rectangle in pixels that a stroke keeps as a single patch. Above it, tools that
/// allow it split the stroke on a grid of [kRetouchPieceEdge] into pieces with a patch each.
const int kRetouchPatchMaxPixels = 2048 * 2048;

/// Grid size for the pieces in layer pixels, anchored at the origin of the layer.
const int kRetouchPieceEdge = 1024;

/// For tests: replaces [kRetouchPatchMaxPixels] and [kRetouchPieceEdge], so that small images can
/// be split. Null uses the constants.
@visibleForTesting
int? debugRetouchPatchMaxPixels;
@visibleForTesting
int? debugRetouchPieceEdge;

/// Current values of both limits. The plan of the same retouch layers depends on them.
(int, int) get retouchPieceLimits =>
    (debugRetouchPatchMaxPixels ?? kRetouchPatchMaxPixels, debugRetouchPieceEdge ?? kRetouchPieceEdge);

/// A unit of the retouch plan on a canonical frame: the patch of a stroke or a piece of one, or a
/// mix patch at the end of a layer with opacity below 1.
///
/// A patch is the complete composite on [rect] up to and including this unit. The retouched result
/// of any region is therefore the base with the patches that touch it drawn in index order, later
/// ones on top.
@immutable
final class RetouchUnit {
  /// Index in [RetouchPlan.units], which is also the order of compositing.
  final int index;

  /// Number of the dependency segment, counted across layers; the mix of a layer is a segment of
  /// its own. A stroke reads the segment input, which contains only units of lower stages.
  final int stage;

  /// Its retouch layer.
  final NodeId layer;

  /// The stroke, or null for a mix unit.
  final RetouchStroke? stroke;

  /// Rectangle that it writes, in canonical pixels.
  final TileRect rect;

  /// Whether this is a piece of a stroke rather than the whole coverage rectangle.
  final bool piece;

  /// Rectangle that it reads from the segment input. Null when it reads none (history brush, mix
  /// unit).
  final TileRect? read;

  /// Layer opacity, for a mix unit.
  final double? mixOpacity;

  /// Content of the canvas before this unit: units with a lower index that touch [rect], in
  /// ascending order. For a mix unit, the units before the layer (its input).
  final List<int> dst;

  /// Segment input that it reads: units of lower stages that touch [read], in ascending order. For
  /// a mix unit, the units up to the end of the layer (its result).
  final List<int> src;

  /// Key of the patch: its own content (stroke fingerprint, rectangle, frame, base), the keys of
  /// [dst] and [src], and that of the snapshot. It changes only when a unit it transitively depends
  /// on changes. 64 bits ([retouchKey]), because a collision of the 29-bit `Object.hash` would
  /// silently show wrong content.
  final int key;

  /// Key of the heal membranes, which read only the segment input (stroke, coverage rectangle,
  /// frame, base, keys of [src]). Null for other tools.
  final int? membraneKey;

  const RetouchUnit({
    required this.index,
    required this.stage,
    required this.layer,
    required this.stroke,
    required this.rect,
    required this.piece,
    required this.read,
    required this.mixOpacity,
    required this.dst,
    required this.src,
    required this.key,
    required this.membraneKey,
  });

  bool get isMix => stroke == null;

  @override
  String toString() =>
      'RetouchUnit($index, stage $stage, ${isMix ? 'mix ${mixOpacity!}' : stroke!.toolId}, $rect'
      '${read == null ? '' : ', read $read'}, dst $dst, src $src)';
}

/// Plan of the retouch layers on a canonical frame: what each unit writes, reads and depends on,
/// and its key. Does no GPU work. Whole-layer renders (one pass per segment) and region renders
/// (patches) share its keys.
///
/// Dependencies are decided by **pixel rectangles** on the frame, which include the antialiased
/// edge, rounding and bilinear neighbors, and not by `retouchTargetBounds` in C, whose margin is
/// too small on coarse LODs. The meaning is that of the dependency segments: a stroke reads the
/// segment input (units of lower stages) and writes onto the state right before it (units with a
/// lower index, including earlier strokes of its segment).
final class RetouchPlan {
  final RasterFrame frame;

  /// Key of the base: source identity, frame and denoise.
  final int baseKey;
  final List<RetouchUnit> units;

  /// Membrane keys of heal strokes by object identity, for whole-layer renders. Heal is never
  /// split, so each stroke has one unit.
  final Map<RetouchStroke, int> membraneKeys;

  RetouchPlan._(this.frame, this.baseKey, this.units, this.membraneKeys);

  /// Builds the plan for the retouch [segments] of the render graph, in order. [baseKey] is the key
  /// of the base ([retouchKey]). [snapshotKey] returns the content key of a snapshot that a history
  /// brush refers to.
  factory RetouchPlan.build({
    required List<RetouchSegmentNode> segments,
    required RasterFrame frame,
    required int baseKey,
    required int Function(NodeId id) snapshotKey,
  }) {
    final units = <RetouchUnit>[];
    final membraneKeys = Map<RetouchStroke, int>.identity();
    final e = frame.extent;
    final frameKey = [frame.width, frame.height, e.left, e.top, e.width, e.height];
    List<int> rectKey(TileRect r) => [r.left, r.top, r.right, r.bottom];
    var stage = 0;
    var layerFirst = 0;

    List<int> overlapping(TileRect r, {int end = -1, int maxStage = 1 << 30}) => [
      for (final u in units)
        if ((end < 0 || u.index < end) && u.stage < maxStage && u.rect.overlaps(r)) u.index,
    ];
    List<int> keysOf(List<int> idx) => [for (final i in idx) units[i].key];

    for (final seg in segments) {
      if (seg.firstOfLayer) layerFirst = units.length;
      for (final s in seg.strokes) {
        final rt = retouchRuntimeFor(s.toolId);
        if (rt == null) continue;
        final cov = retouchCoverageRect(s.stroke, frame, halo: rt.coverageHalo(s.stroke));
        if (cov == null) continue;
        final pieces = rt.splittable && cov.area > (debugRetouchPatchMaxPixels ?? kRetouchPatchMaxPixels)
            ? _pieces(s.stroke, cov, frame)
            : [cov];
        final strokeFp = s.fp;
        final snap = switch (s.data) {
          HistoryToolData(:final snapshotId?) => snapshotKey(snapshotId),
          _ => 0,
        };
        for (final rect in pieces) {
          final read = rt.readPixels(s, rect, frame);
          final dst = overlapping(rect);
          final src = read == null ? const <int>[] : overlapping(read, maxStage: stage);
          final srcKey = keysOf(src);
          final membraneKey = rt.hasMembranes
              ? retouchKey(['membrane', s.toolId, strokeFp, rectKey(cov), frameKey, baseKey, srcKey])
              : null;
          if (membraneKey != null) membraneKeys[s] = membraneKey;
          units.add(
            RetouchUnit(
              index: units.length,
              stage: stage,
              layer: seg.layer.id,
              stroke: s,
              rect: rect,
              piece: pieces.length > 1,
              read: read,
              mixOpacity: null,
              dst: dst,
              src: src,
              key: retouchKey([
                'unit', s.toolId, strokeFp, rectKey(rect), frameKey, baseKey, keysOf(dst), srcKey, snap, //
              ]),
              membraneKey: membraneKey,
            ),
          );
        }
      }
      stage++;
      if (seg.lastOfLayer && seg.layer.opacity < 1) {
        // Layer opacity: mix(layer input, layer result, opacity), with a mix patch per unit
        // rectangle of the layer. They come after all units of the layer and therefore cover its
        // result.
        final end = units.length;
        final op = seg.layer.opacity.clamp(0.0, 1.0);
        for (var i = layerFirst; i < end; i++) {
          final rect = units[i].rect;
          final before = overlapping(rect, end: layerFirst);
          final after = overlapping(rect, end: end);
          units.add(
            RetouchUnit(
              index: units.length,
              stage: stage,
              layer: seg.layer.id,
              stroke: null,
              rect: rect,
              piece: false,
              read: null,
              mixOpacity: op,
              dst: before,
              src: after,
              key: retouchKey(['mix', op, rectKey(rect), frameKey, baseKey, keysOf(before), keysOf(after)]),
              membraneKey: null,
            ),
          );
        }
        stage++;
      }
    }
    return RetouchPlan._(frame, baseKey, List.unmodifiable(units), membraneKeys);
  }

  /// Splits a long stroke: intersects its coverage rectangle with the grid of [kRetouchPieceEdge]
  /// and keeps only cells that the stroke passes, that is, that touch the bounds of a segment
  /// expanded by radius and antialiased edge. Its coverage is 0 in all other cells.
  static List<TileRect> _pieces(Stroke s, TileRect cov, RasterFrame frame) {
    final edge = debugRetouchPieceEdge ?? kRetouchPieceEdge;
    final sx = frame.width / frame.extent.width, sy = frame.height / frame.extent.height;
    final pts = s.points.xy;
    final n = s.points.length;
    final pad = s.radius * math.max(sx, sy) + 4;
    final segs = <TileRect>[];
    for (var i = 0; i < math.max(1, n - 1); i++) {
      final j = math.min(i + 1, n - 1);
      final x0 = frame.toPixelX(pts[2 * i].toDouble()), y0 = frame.toPixelY(pts[2 * i + 1].toDouble());
      final x1 = frame.toPixelX(pts[2 * j].toDouble()), y1 = frame.toPixelY(pts[2 * j + 1].toDouble());
      segs.add(
        TileRect(
          (math.min(x0, x1) - pad).floor(),
          (math.min(y0, y1) - pad).floor(),
          (math.max(x0, x1) + pad).ceil(),
          (math.max(y0, y1) + pad).ceil(),
        ),
      );
    }
    final out = <TileRect>[];
    final gx0 = (cov.left / edge).floor(), gx1 = ((cov.right - 1) / edge).floor();
    final gy0 = (cov.top / edge).floor(), gy1 = ((cov.bottom - 1) / edge).floor();
    for (var gy = gy0; gy <= gy1; gy++) {
      for (var gx = gx0; gx <= gx1; gx++) {
        final cell = TileRect(gx * edge, gy * edge, (gx + 1) * edge, (gy + 1) * edge).intersect(cov);
        if (cell.isEmpty) continue;
        if (segs.any((r) => r.overlaps(cell))) out.add(cell);
      }
    }
    return out;
  }

  /// Returns the units whose patches are needed to draw [consumers], rectangles in canonical
  /// pixels: those that touch them and all their transitive dependencies ([RetouchUnit.dst],
  /// [RetouchUnit.src]), in ascending order.
  ///
  /// Units for which [have] returns true are already cached and their dependencies are not
  /// followed. [where] limits the units to start from, but not their dependencies, to composite
  /// only some of them. Live sessions use it for the content before a stroke, without the trailing
  /// mix patches of its layer.
  List<int> needed(
    Iterable<TileRect> consumers, {
    bool Function(RetouchUnit u)? have,
    bool Function(RetouchUnit u)? where,
  }) {
    final mark = List.filled(units.length, false);
    final work = <int>[];
    for (final u in units) {
      if ((where == null || where(u)) && consumers.any((c) => c.overlaps(u.rect))) {
        mark[u.index] = true;
        work.add(u.index);
      }
    }
    while (work.isNotEmpty) {
      final u = units[work.removeLast()];
      if (have?.call(u) ?? false) continue;
      for (final d in [...u.dst, ...u.src]) {
        if (!mark[d]) {
          mark[d] = true;
          work.add(d);
        }
      }
    }
    return [
      for (var i = 0; i < units.length; i++)
        if (mark[i]) i,
    ];
  }

  /// Returns the units that touch [r], in ascending order: the patches to draw for the composite on
  /// [r].
  List<int> overlapping(TileRect r) => [
    for (final u in units)
      if (u.rect.overlaps(r)) u.index,
  ];
}

/// Returns a key for the retouch cache: 64-bit FNV-1a ([TreeHasher]). [parts] may contain only
/// basic types and lists of them.
int retouchKey(List<Object?> parts) => (TreeHasher()..add(parts)).value;
