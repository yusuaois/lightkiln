import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/geometry/vec.dart';
import '../state/providers.dart';

/// Retouch tools: clone stamp, healing brush, spot heal and history brush.
enum RetouchToolKind {
  clone('clone', DevelopTool.spotRemove, 'spotRemoveTitle'),
  heal('heal', DevelopTool.healing, 'healingTitle'),
  spotHeal('spotHeal', DevelopTool.spotHeal, 'spotHealTitle'),
  history('history', DevelopTool.historyBrush, 'historyBrushTitle');

  /// `toolId` of the retouch strokes (`retouch_tools.dart`).
  final String toolId;

  /// Entry in the toolbar on the right.
  final DevelopTool tool;
  final String titleKey;
  const RetouchToolKind(this.toolId, this.tool, this.titleKey);

  /// Whether the tool needs a source point (clone stamp, healing brush).
  bool get needsSource => this == clone || this == heal;

  /// Whether pressure can control the flow. For heal and spot heal, flow < 1 would mean healing
  /// halfway, so pressure controls only their size.
  bool get pressureFlow => this == clone || this == history;

  static RetouchToolKind? ofTool(DevelopTool t) {
    for (final k in values) {
      if (k.tool == t) return k;
    }
    return null;
  }
}

/// Range of the brush size of the retouch tools, as radius ÷ output width. The UI shows it as for
/// local brushes.
const double kRetouchRadiusMin = 0.002, kRetouchRadiusMax = 0.1;

/// Brush settings of a retouch tool.
@immutable
class RetouchBrush {
  /// Radius relative to the output width. Constant on screen, so it is divided by the zoom, and
  /// converted to C pixels on commit.
  final double radius;
  final double hardness;
  const RetouchBrush({this.radius = 0.02, this.hardness = 1.0});
  RetouchBrush copyWith({double? radius, double? hardness}) => RetouchBrush(
    radius: radius ?? this.radius,
    hardness: hardness ?? this.hardness,
  );
}

@immutable
class RetouchToolState {
  /// Brush settings of each tool, kept when switching tools.
  final Map<RetouchToolKind, RetouchBrush> brushes;

  /// Source point of clone and heal in C coordinates. Cleared when the photo changes. Once aligned,
  /// it is the source that matches the end of the last stroke.
  final Vec2? source;

  /// Offset of aligned sampling (source − target in C pixels). The first stroke after sampling sets
  /// it, later strokes use it, and the sample point follows the cursor. Cleared by sampling again.
  final Vec2? alignedOffset;

  /// Whether the next click takes a sample, set by the sample button. Alt + click does the same.
  final bool sampling;

  const RetouchToolState({
    this.brushes = const {
      RetouchToolKind.clone: RetouchBrush(),
      RetouchToolKind.heal: RetouchBrush(),
      RetouchToolKind.spotHeal: RetouchBrush(radius: 0.015, hardness: 0.6),
      RetouchToolKind.history: RetouchBrush(radius: 0.03, hardness: 0.6),
    },
    this.source,
    this.alignedOffset,
    this.sampling = false,
  });

  RetouchBrush brushOf(RetouchToolKind k) => brushes[k] ?? const RetouchBrush();

  /// Returns the sample point for a cursor at [cursor] in C coordinates: following the cursor once
  /// aligned, otherwise [source].
  Vec2? sourceFor(Vec2? cursor) {
    final o = alignedOffset;
    if (o != null && cursor != null) return Vec2(cursor.x + o.x, cursor.y + o.y);
    return source;
  }

  RetouchToolState copyWith({
    Map<RetouchToolKind, RetouchBrush>? brushes,
    Vec2? source,
    bool clearSource = false,
    Vec2? alignedOffset,
    bool clearAligned = false,
    bool? sampling,
  }) => RetouchToolState(
    brushes: brushes ?? this.brushes,
    source: clearSource ? null : (source ?? this.source),
    alignedOffset: clearSource || clearAligned ? null : (alignedOffset ?? this.alignedOffset),
    sampling: sampling ?? this.sampling,
  );
}

class RetouchToolNotifier extends Notifier<RetouchToolState> {
  @override
  RetouchToolState build() {
    // The sample point belongs to the previous photo.
    ref.listen(documentProvider.select((s) => s.path), (prev, next) {
      if (prev != next) state = state.copyWith(clearSource: true, sampling: false);
    });
    return const RetouchToolState();
  }

  void setBrush(RetouchToolKind k, RetouchBrush b) =>
      state = state.copyWith(brushes: {...state.brushes, k: b});

  /// Sets the source point and turns off the sample button, like releasing Alt. The next stroke
  /// sets the aligned offset again.
  void setSource(Vec2 c) =>
      state = state.copyWith(source: c, clearAligned: true, sampling: false);

  /// Returns the sample offset (source − target) for a stroke that begins at [first] in C
  /// coordinates. The first stroke after sampling sets the aligned offset, later ones use it. Null
  /// without a sample.
  Vec2? offsetForStroke(Vec2 first) {
    final aligned = state.alignedOffset;
    if (aligned != null) return aligned;
    final src = state.source;
    if (src == null) return null;
    final o = Vec2(src.x - first.x, src.y - first.y);
    state = state.copyWith(alignedOffset: o);
    return o;
  }

  /// Ends a stroke at [last] in C coordinates: the sample point stays at the matching position and
  /// is shown there while the cursor is outside the photo.
  void strokeEnded(Vec2 last) {
    final o = state.alignedOffset;
    if (o == null) return;
    state = state.copyWith(source: Vec2(last.x + o.x, last.y + o.y));
  }

  void toggleSampling() => state = state.copyWith(sampling: !state.sampling);
}

final retouchToolProvider =
    NotifierProvider<RetouchToolNotifier, RetouchToolState>(
      RetouchToolNotifier.new,
    );

/// The active retouch tool, as selected in the toolbar on the right, or null for other tools.
final activeRetouchToolProvider = Provider<RetouchToolKind?>(
  (ref) => RetouchToolKind.ofTool(ref.watch(developToolProvider)),
);
