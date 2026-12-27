import 'dart:ui';

/// Common interface of v1 brush marks that move pixels from a source to a target.
abstract class StampMark {
  /// Source point, normalized to the source image.
  Offset get source;

  /// Target point, normalized to the source image.
  Offset get target;

  /// Radius as a fraction of the source width.
  double get radius;

  /// Edge hardness 0–1: 1 is a hard edge, 0 a soft one.
  double get hardness;

  /// Creation time. Marks of all brushes are composited in this order.
  DateTime get createdAt;

  /// Serializes to a JSON-compatible map.
  Map<String, dynamic> toJson();

  /// Time used for marks without createdAt: they are composited before all others.
  static final missingCreatedAt = DateTime.fromMillisecondsSinceEpoch(
    0,
    isUtc: true,
  ).toLocal();

  /// Parses createdAt from JSON.
  ///
  /// Returns [missingCreatedAt] when it is missing. Throws [FormatException] when it is present but
  /// unreadable, so that the sidecar reader keeps the mark verbatim as a placeholder.
  static DateTime parseCreatedAt(Map<String, dynamic> json) {
    final raw = json['createdAt'];
    if (raw == null) return missingCreatedAt;
    if (raw is! String) throw FormatException('createdAt is not a string: $raw');
    return DateTime.parse(raw).toLocal();
  }

  /// Looks up an enum value by name.
  ///
  /// Throws [FormatException] for an unknown name (a mode added by a newer version), so that the
  /// sidecar reader keeps the mark verbatim as a placeholder.
  static T parseEnum<T extends Enum>(
    List<T> values,
    Object? raw,
    String field, {
    required T fallback,
  }) {
    if (raw == null) return fallback;
    for (final v in values) {
      if (v.name == raw) return v;
    }
    throw FormatException('unknown $field: $raw');
  }
}
