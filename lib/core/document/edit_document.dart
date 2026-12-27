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

/// Parameters of the export stage.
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

/// Whether a snapshot reference can be used.
enum SnapshotRefStatus {
  ok,

  /// The snapshot does not exist.
  missing,

  /// The snapshot is an [UnknownSnapshot].
  unreadable,

  /// A snapshot refers to one that is not earlier, which could form a cycle.
  notEarlier,
}

/// Document model v2: pure data, without Riverpod or dart:ui objects.
///
/// All spatial data (strokes, gradient anchors, raster extents, retouch strokes, clone offsets) is
/// in canonical space, in full-size pixels of [source]. The content fingerprint `fp` is derived by
/// the codec in `lib/persistence/codec_v2/`.
@immutable
final class EditDocument {
  final SourceInfo source;
  final DevelopParams develop;
  final DocumentGeometry geometry;

  /// Ordered retouch layers, applied before develop.
  final RetouchStack retouch;

  /// Ordered local adjustments, applied after develop.
  final List<LocalAdjustment> locals;

  /// Snapshots of the history brush and of history restores: develop, retouch and locals, no
  /// geometry.
  final Map<NodeId, Snapshot> snapshots;
  final OutputParams output;

  /// Unknown keys, and v1 data kept by the migration (`v1UnknownBrushMarks`, `v1UnknownParams`).
  JsonExtras get extras => _extras ?? JsonExtras.empty;
  final JsonExtras? _extras;

  /// Incremented by every commit and saved, for diagnosis.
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

  /// A document without edits, used to compare with the original.
  factory EditDocument.original(SourceInfo source) =>
      EditDocument(source: source);

  /// Geometry chain of the current geometry.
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

  /// Whether snapshot [id] can be used. When the reference is inside snapshot [within], it must be
  /// earlier than that.
  SnapshotRefStatus snapshotRefStatus(NodeId id, {HistorySnapshot? within}) {
    final s = snapshots[id];
    if (s == null) return SnapshotRefStatus.missing;
    if (s is UnknownSnapshot) return SnapshotRefStatus.unreadable;
    if (within != null && !(s as HistorySnapshot).at.isBefore(within.at)) {
      return SnapshotRefStatus.notEarlier;
    }
    return SnapshotRefStatus.ok;
  }

  /// Moves the spatial data to another source image, for presets, sync and tethered shots.
  ///
  /// Coordinates scale by `(W'/W, H'/H)`, radii by `√(sx·sy)`. Develop and geometry parameters are
  /// normalized and stay. With a different aspect ratio ellipses and brush tips are not kept
  /// exactly; the caller tells the user.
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

  /// Whether the documents differ at most in [revision].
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

/// Tool data that `retarget` can scale, such as a clone offset.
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
