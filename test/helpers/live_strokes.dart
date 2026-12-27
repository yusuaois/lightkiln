// Synthetic brush strokes, fed frame by frame to a live session.

import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:lightkiln/core/registry/registry.dart';
import 'package:lightkiln/state/providers.dart';

/// The first [n] points of a stroke, as a view of the same buffer like the sampler hands them over.
Stroke strokePrefix(Stroke s, int n) => s.copyWith(
  points: StrokePoints(
    xy: Float32List.sublistView(s.points.xy, 0, 2 * n),
    pressure: Uint8List.sublistView(s.points.pressure, 0, n),
    dt: Uint16List.sublistView(s.points.dt, 0, n),
  ),
);

/// The stroke as committed: its points are a copy, as `StrokeInputSampler.toStrokePoints` makes one
/// too.
Stroke strokeCommitted(Stroke s) => s.copyWith(
  points: StrokePoints(
    xy: Float32List.fromList(s.points.xy),
    pressure: Uint8List.fromList(s.points.pressure),
    dt: Uint16List.fromList(s.points.dt),
  ),
);

/// Synthetic stroke: a random walk from [from] (C coordinates) with [points] points about [step] C
/// pixels apart and random pressure, kept inside [within].
Stroke walkStroke(
  int seed,
  Vec2 from, {
  required ui.Rect within,
  String id = 's_live',
  int points = 60,
  double step = 4,
  double radius = 9,
  double hardness = 0.7,
  double flow = 1,
  double opacity = 1,
  StrokeMode mode = StrokeMode.paint,
  PressureMapping pressure = PressureMapping.none,
}) {
  final r = math.Random(seed);
  final b = within;
  var x = from.x.clamp(b.left, b.right), y = from.y.clamp(b.top, b.bottom);
  var th = r.nextDouble() * 2 * math.pi;
  var p = 0.3 + 0.5 * r.nextDouble();
  final pts = <Vec2>[], pr = <double>[];
  for (var i = 0; i < points; i++) {
    pts.add(Vec2(x, y));
    pr.add(p);
    th += (r.nextDouble() - 0.5) * 0.8;
    final s = step * (0.5 + r.nextDouble());
    x += math.cos(th) * s;
    y += math.sin(th) * s;
    if (x < b.left || x > b.right) {
      th = math.pi - th;
      x = x.clamp(b.left, b.right);
    }
    if (y < b.top || y > b.bottom) {
      th = -th;
      y = y.clamp(b.top, b.bottom);
    }
    p = (p + (r.nextDouble() - 0.5) * 0.3).clamp(0.05, 1.0);
  }
  return Stroke(
    id: NodeId(id),
    mode: mode,
    radius: radius,
    hardness: hardness,
    flow: flow,
    opacity: opacity,
    pressure: pressure,
    points: StrokePoints.fromVecs(pts, pressure01: pr),
  );
}

/// Appends the stroke as a clone stroke with sampling offset [offset] (C pixels) to the last
/// retouch layer, or to a new layer with a fixed id when there is none. Edits the document the same
/// way as the clone placement of `retouchLiveIntent`.
BrushStrokePlacement placeClone(Vec2 offset) => BrushStrokePlacement(
  local: null,
  labelKeys: const ['spotRemoveTitle'],
  key: ('retouch', 'clone', offset.x, offset.y),
  apply: (d, s) => d.appendRetouchStroke(
    RetouchStroke(stroke: s, toolId: 'clone', toolVersion: 1, data: OffsetToolData(offset)),
    newLayerId: const NodeId('r_live'),
  ),
);

/// Appends the stroke as a heal stroke with sampling offset [offset] (C pixels) to the last retouch
/// layer. Edits the document the same way as the heal placement of `retouchLiveIntent`; the
/// viewport side also needs `LiveBrushIntent.lags`.
BrushStrokePlacement placeHeal(Vec2 offset) => BrushStrokePlacement(
  local: null,
  labelKeys: const ['healBrushTitle'],
  key: ('retouch', 'heal', offset.x, offset.y),
  apply: (d, s) => d.appendRetouchStroke(
    RetouchStroke(stroke: s, toolId: 'heal', toolVersion: 1, data: OffsetToolData(offset)),
    newLayerId: const NodeId('r_live'),
  ),
);

/// Appends the stroke as a spot heal without a source to the last retouch layer. Edits the document
/// the same way as the spot heal placement of `retouchLiveIntent`; the viewport side also needs
/// `LiveBrushIntent.traceOnly`, which opens no session and shows only the trace.
BrushStrokePlacement placeSpot() => BrushStrokePlacement(
  local: null,
  labelKeys: const ['spotHealTitle'],
  key: ('retouch', 'spotHeal'),
  apply: (d, s) => d.appendRetouchStroke(
    RetouchStroke(stroke: s, toolId: 'spotHeal', toolVersion: 1, data: SpotHealData.pending),
    newLayerId: const NodeId('r_live'),
  ),
);

/// Appends the stroke as a history brush stroke that reads snapshot [id]. When [snapshot] is not
/// null and the document lacks it, it is written along with the stroke.
BrushStrokePlacement placeHistory(NodeId id, {HistorySnapshot? snapshot}) => BrushStrokePlacement(
  local: null,
  labelKeys: const ['historyBrushTitle'],
  key: ('retouch', 'history', id),
  apply: (d, s) {
    final next = snapshot == null || d.snapshots.containsKey(id) ? d : d.withSnapshot(id, snapshot);
    return next.appendRetouchStroke(
      RetouchStroke(stroke: s, toolId: 'history', toolVersion: 1, data: HistoryToolData(snapshotId: id)),
      newLayerId: const NodeId('r_live'),
    );
  },
);

/// Appends the stroke to brush component [comp] of local adjustment [local]. Edits the document the
/// same way as `LocalAdjustmentActions.placementFor`.
BrushStrokePlacement placeInto(NodeId local, NodeId comp) => BrushStrokePlacement(
  local: local,
  labelKeys: const ['brush'],
  key: ('local', local, comp),
  apply: (d, s) => d.updateLocal(
    local,
    (l) => l.updateComponent(comp, (c) => (c as BrushComponent).copyWith(strokes: [...c.strokes, s])),
  ),
);

/// Places a stroke like the first stroke of a preset brush: creates local adjustment [local] with
/// one brush component [comp] and the effect [params] (empty = neutral) that holds the stroke. When
/// [local] exists, the stroke goes into that component.
BrushStrokePlacement placeNew(NodeId local, NodeId comp, Map<String, double> params) => BrushStrokePlacement(
  local: local,
  labelKeys: const ['brush'],
  key: ('new', local, comp),
  selectsLocal: true,
  apply: (d, s) => d.localById(local) == null
      ? d.addLocal(
          LocalAdjustment(
            id: local,
            components: [BrushComponent(id: comp, strokes: [s])],
            effect: ParamsEffect(LocalParamValues(params)),
          ),
        )
      : d.updateLocal(
          local,
          (l) => l.updateComponent(comp, (c) => (c as BrushComponent).copyWith(strokes: [...c.strokes, s])),
        ),
);
