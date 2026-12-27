import 'dart:ui' show Rect;

import 'package:flutter/foundation.dart';

import 'node_id.dart';
import 'raw_json.dart';
import 'stroke.dart';

/// Data of a retouch tool (clone offset, snapshot id of the history brush), interpreted by its
/// `RetouchTool` in `lib/core/registry/retouch_tools.dart`. Implementations must be immutable value
/// types.
abstract class ToolData {
  const ToolData();
}

/// An item of a retouch layer: a stroke or an unknown placeholder.
sealed class RetouchItem {
  const RetouchItem();
  NodeId get id;
}

/// Retouch stroke: a [Stroke] plus a tool and its data.
@immutable
final class RetouchStroke extends RetouchItem {
  final Stroke stroke;

  /// `clone`, `heal`, `spotHeal`, `history` or a later tool.
  final String toolId;
  final int toolVersion;
  final ToolData data;

  const RetouchStroke({
    required this.stroke,
    required this.toolId,
    required this.toolVersion,
    required this.data,
  });

  @override
  NodeId get id => stroke.id;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is RetouchStroke &&
          stroke == other.stroke &&
          toolId == other.toolId &&
          toolVersion == other.toolVersion &&
          data == other.data);

  @override
  int get hashCode => Object.hash(stroke, toolId, toolVersion, data);
}

/// Unknown retouch stroke: unknown tool, newer tool version or missing fields. Skipped when
/// rendering and written back verbatim.
@immutable
final class UnknownRetouchStroke extends RetouchItem {
  final RawJson raw;
  const UnknownRetouchStroke(this.raw);

  @override
  NodeId get id {
    final v = raw['id'];
    return v is String ? NodeId(v) : const NodeId('');
  }

  String? get toolId => raw['tool'] is String ? raw['tool'] as String : null;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is UnknownRetouchStroke && raw == other.raw);

  @override
  int get hashCode => raw.hashCode;
}

/// Retouch layer. One layer can mix tools, and later strokes sample the result of earlier ones.
@immutable
final class RetouchLayer {
  final NodeId id;
  final String name;
  final bool enabled;
  final double opacity;
  final List<RetouchItem> strokes;
  JsonExtras get extras => _extras ?? JsonExtras.empty;
  final JsonExtras? _extras;

  /// Original JSON of an unreadable layer: a placeholder, skipped when rendering and written back
  /// verbatim.
  final RawJson? unparsed;

  const RetouchLayer({
    required this.id,
    this.name = '',
    this.enabled = true,
    this.opacity = 1.0,
    this.strokes = const [],
    JsonExtras? extras,
  }) : _extras = extras,
       unparsed = null;

  RetouchLayer.unparsedItem(RawJson raw, int index)
    : id = NodeId(raw['id'] is String ? raw['id'] as String : 'r_unknown$index'),
      name = raw['name'] is String ? raw['name'] as String : '',
      enabled = false,
      opacity = 0,
      strokes = const [],
      _extras = null,
      unparsed = raw;

  bool get isPlaceholder => unparsed != null;

  /// Bounding box of all readable strokes, in canonical pixels.
  Rect? get bounds {
    Rect? r;
    for (final s in strokes) {
      if (s is! RetouchStroke) continue;
      final b = s.stroke.bounds;
      if (b == null) continue;
      r = r == null ? b : r.expandToInclude(b);
    }
    return r;
  }

  RetouchLayer copyWith({
    String? name,
    bool? enabled,
    double? opacity,
    List<RetouchItem>? strokes,
  }) {
    assert(unparsed == null, 'a placeholder cannot be changed');
    return RetouchLayer(
      id: id,
      name: name ?? this.name,
      enabled: enabled ?? this.enabled,
      opacity: opacity ?? this.opacity,
      strokes: strokes ?? this.strokes,
      extras: _extras,
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is RetouchLayer &&
          id == other.id &&
          name == other.name &&
          enabled == other.enabled &&
          opacity == other.opacity &&
          extras == other.extras &&
          unparsed == other.unparsed &&
          listEquals(strokes, other.strokes));

  @override
  int get hashCode => Object.hash(
    id,
    name,
    enabled,
    opacity,
    extras,
    unparsed,
    Object.hashAll(strokes),
  );
}

/// Ordered retouch layers, applied before develop.
@immutable
final class RetouchStack {
  final List<RetouchLayer> layers;
  JsonExtras get extras => _extras ?? JsonExtras.empty;
  final JsonExtras? _extras;

  const RetouchStack({this.layers = const [], JsonExtras? extras})
    : _extras = extras;

  static const empty = RetouchStack();

  bool get isEmpty => layers.isEmpty;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is RetouchStack &&
          extras == other.extras &&
          listEquals(layers, other.layers));

  @override
  int get hashCode => Object.hash(extras, Object.hashAll(layers));
}
