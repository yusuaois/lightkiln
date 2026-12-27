import 'package:flutter/foundation.dart';

import 'develop_params.dart';
import 'local_adjustment.dart';
import 'raw_json.dart';
import 'retouch.dart';

/// An entry of `doc.snapshots`, used by history brush strokes and by history restores.
sealed class Snapshot {
  const Snapshot();
}

/// Full content of a moment in the history: develop with denoise, retouch layers and local
/// adjustments.
///
/// It holds no geometry: rendering always uses the current one. History brush strokes use only the
/// denoise settings and [retouch], history restores use everything. Files store the full content,
/// not a difference; strokes are shared by id + fp to keep them small (codec_v2).
@immutable
final class HistorySnapshot extends Snapshot {
  final String label;

  /// Creation time, UTC. A local adjustment inside a snapshot may only refer to earlier snapshots,
  /// so there are no cycles.
  final DateTime at;

  /// Document version (`EditDocument.revision`) it was made from.
  final int fromRevision;
  final DevelopParams develop;
  final RetouchStack retouch;
  final List<LocalAdjustment> locals;
  JsonExtras get extras => _extras ?? JsonExtras.empty;
  final JsonExtras? _extras;

  const HistorySnapshot({
    required this.label,
    required this.at,
    required this.fromRevision,
    this.develop = DevelopParams.neutral,
    this.retouch = RetouchStack.empty,
    this.locals = const [],
    JsonExtras? extras,
  }) : _extras = extras;

  /// The same snapshot with another [retouch] stack, for storing the source found for a spot heal.
  HistorySnapshot withRetouch(RetouchStack retouch) => HistorySnapshot(
    label: label,
    at: at,
    fromRevision: fromRevision,
    develop: develop,
    retouch: retouch,
    locals: locals,
    extras: _extras,
  );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is HistorySnapshot &&
          label == other.label &&
          at == other.at &&
          fromRevision == other.fromRevision &&
          develop == other.develop &&
          retouch == other.retouch &&
          extras == other.extras &&
          listEquals(locals, other.locals));

  @override
  int get hashCode => Object.hash(
    label,
    at,
    fromRevision,
    develop,
    retouch,
    extras,
    Object.hashAll(locals),
  );
}

/// Unreadable snapshot, kept verbatim. Strokes and local adjustments that refer to it are disabled
/// when rendering.
@immutable
final class UnknownSnapshot extends Snapshot {
  final RawJson raw;
  const UnknownSnapshot(this.raw);

  @override
  bool operator ==(Object other) =>
      identical(this, other) || (other is UnknownSnapshot && raw == other.raw);

  @override
  int get hashCode => raw.hashCode;
}
