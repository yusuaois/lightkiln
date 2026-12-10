// 合成的画笔笔画，分帧喂给实时会话用（阶段 7b）：`viewport_live_stroke_test.dart`、调度和缓存的随机测试。

import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/core/registry/registry.dart';
import 'package:e4pix/state/providers.dart';

/// 一笔的前 [n] 个点（同一个缓冲区上的视图，像采样器交出来的那样）
Stroke strokePrefix(Stroke s, int n) => s.copyWith(
  points: StrokePoints(
    xy: Float32List.sublistView(s.points.xy, 0, 2 * n),
    pressure: Uint8List.sublistView(s.points.pressure, 0, n),
    dt: Uint16List.sublistView(s.points.dt, 0, n),
  ),
);

/// 提交时的那一笔：点另拷一份（`StrokeInputSampler.toStrokePoints` 也是拷贝）
Stroke strokeCommitted(Stroke s) => s.copyWith(
  points: StrokePoints(
    xy: Float32List.fromList(s.points.xy),
    pressure: Uint8List.fromList(s.points.pressure),
    dt: Uint16List.fromList(s.points.dt),
  ),
);

/// 合成的一笔：从 [from]（C 坐标）出发的随机游走，[points] 个点、相邻点隔 [step] 个 C 像素上下，带随机的压力，
/// 不出 [within]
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

/// 把一笔作为仿制笔画（取样偏移 [offset]，C 像素）追加到最后一个修饰层，没有修饰层时新建一层（id 固定）——与
/// `retouchLiveIntent` 给仿制的放法同一种改法
BrushStrokePlacement placeClone(Vec2 offset) => BrushStrokePlacement(
  local: null,
  labelKeys: const ['spotRemoveTitle'],
  key: ('retouch', 'clone', offset.x, offset.y),
  apply: (d, s) => d.appendRetouchStroke(
    RetouchStroke(stroke: s, toolId: 'clone', toolVersion: 1, data: OffsetToolData(offset)),
    newLayerId: const NodeId('r_live'),
  ),
);

/// 把一笔作为修复笔画（取样偏移 [offset]，C 像素）追加到最后一个修饰层——与 `retouchLiveIntent` 给修复的放法同一种
/// 改法（预览区那一侧另带 `LiveBrushIntent.lags`）
BrushStrokePlacement placeHeal(Vec2 offset) => BrushStrokePlacement(
  local: null,
  labelKeys: const ['healBrushTitle'],
  key: ('retouch', 'heal', offset.x, offset.y),
  apply: (d, s) => d.appendRetouchStroke(
    RetouchStroke(stroke: s, toolId: 'heal', toolVersion: 1, data: OffsetToolData(offset)),
    newLayerId: const NodeId('r_live'),
  ),
);

/// 把一笔作为还没有源点的污点修复追加到最后一个修饰层——与 `retouchLiveIntent` 给污点修复的放法同一种改法
/// （预览区那一侧另带 `LiveBrushIntent.traceOnly`：不开会话，只出笔迹）
BrushStrokePlacement placeSpot() => BrushStrokePlacement(
  local: null,
  labelKeys: const ['spotHealTitle'],
  key: ('retouch', 'spotHeal'),
  apply: (d, s) => d.appendRetouchStroke(
    RetouchStroke(stroke: s, toolId: 'spotHeal', toolVersion: 1, data: SpotHealData.pending),
    newLayerId: const NodeId('r_live'),
  ),
);

/// 把一笔作为历史画笔笔画追加进去，读快照 [id]；[snapshot] 不为 null 而文档里还没有这个快照时一起写进去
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

/// 把一笔追加到局部调整 [local] 的画笔组件 [comp]（与 `LocalAdjustmentActions.placementFor` 同一种改法）
BrushStrokePlacement placeInto(NodeId local, NodeId comp) => BrushStrokePlacement(
  local: local,
  labelKeys: const ['brush'],
  key: ('local', local, comp),
  apply: (d, s) => d.updateLocal(
    local,
    (l) => l.updateComponent(comp, (c) => (c as BrushComponent).copyWith(strokes: [...c.strokes, s])),
  ),
);

/// 预设画笔第一笔那样的放法（7d）：局部调整 [local] 还不存在时新建它（一个画笔组件 [comp]、效果 [params]，空的 = 中性），
/// 带着这一笔；已经有了就加到那个组件里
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
