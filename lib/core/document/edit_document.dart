import 'dart:math' as math;
import 'dart:ui' show Rect;

import 'package:flutter/foundation.dart';

import '../geometry/geometry_chain.dart';
import '../geometry/raster_frame.dart';
import '../geometry/vec.dart';
import 'develop_params.dart';
import 'document_geometry.dart';
import 'local_adjustment.dart';
import 'mask_component.dart';
import 'node_id.dart';
import 'raw_json.dart';
import 'retouch.dart';
import 'snapshot.dart';
import 'stroke.dart';

/// 导出阶段的参数
@immutable
final class OutputParams {
  final bool srEnabled;
  final int srScale;
  JsonExtras get extras => _extras ?? JsonExtras.empty;
  final JsonExtras? _extras;

  const OutputParams({this.srEnabled = false, this.srScale = 2, JsonExtras? extras})
    : _extras = extras;

  static const neutral = OutputParams();

  OutputParams copyWith({bool? srEnabled, int? srScale}) => OutputParams(
    srEnabled: srEnabled ?? this.srEnabled,
    srScale: srScale ?? this.srScale,
    extras: _extras,
  );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is OutputParams &&
          srEnabled == other.srEnabled &&
          srScale == other.srScale &&
          extras == other.extras);

  @override
  int get hashCode => Object.hash(srEnabled, srScale, extras);
}

/// 快照引用的状态（§3.5.2「环与嵌套」）
enum SnapshotRefStatus {
  ok,

  /// 快照不存在
  missing,

  /// 快照读不懂（[UnknownSnapshot]）
  unreadable,

  /// 在快照 h 里引用了不早于 h 的快照（可能成环）
  notEarlier,
}

/// 文档模型 v2（§3.1.4）：纯数据，不依赖 Riverpod、不持有 dart:ui 对象。
/// 所有空间数据（笔画、渐变锚点、栅格 extent、修饰笔画、仿制偏移）都在规范空间 C
/// （[source] 的网格，单位是 S0 像素）里。
///
/// 内容指纹 `fp` 由编解码器派生（`lib/persistence/codec_v2/`），不在这里手写
@immutable
final class EditDocument {
  final SourceInfo source;
  final DevelopParams develop;
  final DocumentGeometry geometry;

  /// 有序修饰层（develop 之前）
  final RetouchStack retouch;

  /// 有序局部调整（develop 之后）
  final List<LocalAdjustment> locals;

  /// H1 和 H2 共用的快照：develop + retouch + locals，不含几何
  final Map<NodeId, Snapshot> snapshots;
  final OutputParams output;

  /// 读不懂的键，以及迁移时放进来的 v1 数据（`v1UnknownBrushMarks`、`v1UnknownParams`）
  JsonExtras get extras => _extras ?? JsonExtras.empty;
  final JsonExtras? _extras;

  /// 每次提交 +1，持久化，用于诊断
  final int revision;

  const EditDocument({
    required this.source,
    this.develop = DevelopParams.neutral,
    this.geometry = DocumentGeometry.identity,
    this.retouch = RetouchStack.empty,
    this.locals = const [],
    this.snapshots = const {},
    this.output = OutputParams.neutral,
    JsonExtras? extras,
    this.revision = 0,
  }) : _extras = extras;

  /// 没有任何编辑的文档（对比原图）
  factory EditDocument.original(SourceInfo source) =>
      EditDocument(source: source);

  /// 当前几何下的几何链
  GeometryChain get chain => geometry.chainFor(source);

  EditDocument copyWith({
    SourceInfo? source,
    DevelopParams? develop,
    DocumentGeometry? geometry,
    RetouchStack? retouch,
    List<LocalAdjustment>? locals,
    Map<NodeId, Snapshot>? snapshots,
    OutputParams? output,
    int? revision,
  }) => EditDocument(
    source: source ?? this.source,
    develop: develop ?? this.develop,
    geometry: geometry ?? this.geometry,
    retouch: retouch ?? this.retouch,
    locals: locals ?? this.locals,
    snapshots: snapshots ?? this.snapshots,
    output: output ?? this.output,
    extras: _extras,
    revision: revision ?? this.revision,
  );

  /// 快照 [id] 能不能被引用。[within] 是引用方所在的快照（H2 嵌套），引用的快照必须早于它
  SnapshotRefStatus snapshotRefStatus(NodeId id, {HistorySnapshot? within}) {
    final s = snapshots[id];
    if (s == null) return SnapshotRefStatus.missing;
    if (s is UnknownSnapshot) return SnapshotRefStatus.unreadable;
    if (within != null && !(s as HistorySnapshot).at.isBefore(within.at)) {
      return SnapshotRefStatus.notEarlier;
    }
    return SnapshotRefStatus.ok;
  }

  /// 预设、同步、联机拍摄沿用参数时，把空间数据换到另一张源图上（§3.1.4、Q8 的「按比例重映射」）：
  /// 坐标按 `(W'/W, H'/H)` 缩放，半径按 `√(sx·sy)` 缩放。develop、几何参数（都是归一化的）不变。
  /// 纵横比不同时椭圆、笔尖不能精确保持（调用方负责提示）
  EditDocument retarget(SourceInfo other) {
    final sx = other.width / source.width, sy = other.height / source.height;
    final r = _Retarget(sx, sy);
    return EditDocument(
      source: other,
      develop: develop,
      geometry: geometry,
      retouch: r.retouch(retouch),
      locals: [for (final l in locals) r.local(l)],
      snapshots: {
        for (final e in snapshots.entries)
          e.key: switch (e.value) {
            final HistorySnapshot h => HistorySnapshot(
              label: h.label,
              at: h.at,
              fromRevision: h.fromRevision,
              develop: h.develop,
              retouch: r.retouch(h.retouch),
              locals: [for (final l in h.locals) r.local(l)],
              extras: h.extras,
            ),
            final UnknownSnapshot u => u,
          },
      },
      output: output,
      extras: _extras,
      revision: revision,
    );
  }

  /// 只差 [revision] 的算同一份
  bool sameContent(EditDocument other) => identical(this, other) || this == other.copyWith(revision: revision);

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is EditDocument &&
          source == other.source &&
          develop == other.develop &&
          geometry == other.geometry &&
          retouch == other.retouch &&
          output == other.output &&
          extras == other.extras &&
          revision == other.revision &&
          listEquals(locals, other.locals) &&
          mapEquals(snapshots, other.snapshots));

  @override
  int get hashCode => Object.hash(
    source,
    develop,
    geometry,
    retouch,
    output,
    extras,
    revision,
    Object.hashAll(locals),
    Object.hashAll(snapshots.entries.map((e) => Object.hash(e.key, e.value))),
  );
}

/// 可以被 retarget 缩放的工具数据（仿制偏移等）
abstract interface class ScalableToolData {
  ToolData scaled(double sx, double sy);
}

class _Retarget {
  final double sx, sy, sr;
  _Retarget(this.sx, this.sy) : sr = math.sqrt(sx * sy);

  Vec2 p(Vec2 v) => Vec2(v.x * sx, v.y * sy);

  Stroke stroke(Stroke s) =>
      s.copyWith(radius: s.radius * sr, points: s.points.scaled(sx, sy));

  RetouchStack retouch(RetouchStack st) => RetouchStack(
    layers: [
      for (final l in st.layers)
        l.isPlaceholder
            ? l
            : l.copyWith(
                strokes: [
                  for (final s in l.strokes)
                    switch (s) {
                      final RetouchStroke rs => RetouchStroke(
                        stroke: stroke(rs.stroke),
                        toolId: rs.toolId,
                        toolVersion: rs.toolVersion,
                        data: rs.data is ScalableToolData
                            ? (rs.data as ScalableToolData).scaled(sx, sy)
                            : rs.data,
                      ),
                      final UnknownRetouchStroke u => u,
                    },
                ],
              ),
    ],
    extras: st.extras,
  );

  LocalAdjustment local(LocalAdjustment l) => l.isPlaceholder
      ? l
      : l.copyWith(components: [for (final c in l.components) component(c)]);

  MaskComponent component(MaskComponent c) => switch (c) {
    final BrushComponent b => b.copyWith(
      strokes: [for (final s in b.strokes) stroke(s)],
    ),
    final LinearGradientComponent g => LinearGradientComponent(
      id: g.id,
      op: g.op,
      enabled: g.enabled,
      opacity: g.opacity,
      start: p(g.start),
      end: p(g.end),
      extras: g.extras,
    ),
    final RadialGradientComponent g => RadialGradientComponent(
      id: g.id,
      op: g.op,
      enabled: g.enabled,
      opacity: g.opacity,
      center: p(g.center),
      rx: g.rx * sr,
      ry: g.ry * sr,
      rotation: g.rotation,
      feather: g.feather,
      inverted: g.inverted,
      extras: g.extras,
    ),
    final RasterComponent g => RasterComponent(
      id: g.id,
      op: g.op,
      enabled: g.enabled,
      opacity: g.opacity,
      asset: g.asset,
      frame: RasterFrame(
        Rect.fromLTRB(
          g.frame.extent.left * sx,
          g.frame.extent.top * sy,
          g.frame.extent.right * sx,
          g.frame.extent.bottom * sy,
        ),
        g.frame.width,
        g.frame.height,
      ),
      provenance: switch (g.provenance) {
        null => null,
        final RasterProvenance pv => RasterProvenance(
          producer: pv.producer,
          model: pv.model,
          modelVersion: pv.modelVersion,
          seeds: [for (final (x, y, s) in pv.seeds) (x * sx, y * sy, s)],
          guideTap: pv.guideTap,
          guideMaxEdge: pv.guideMaxEdge,
        ),
      },
      extras: g.extras,
    ),
    final LuminanceRangeComponent g => g,
    final ColorRangeComponent g => g,
    final UnknownComponent u => u,
  };
}
