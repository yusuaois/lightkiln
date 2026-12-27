import 'dart:ui';

import 'package:flutter/foundation.dart';

import '../shared/stamp/stamp_mark.dart';

/// A mark of the v1 spot healing brush.
///
/// The user circles a defect and the tool fills it from the pixels around it, without a source
/// point.
@immutable
class SpotHealMark implements StampMark {
  /// Effect brushes have no source offset.
  @override
  Offset get source => target;

  /// Center, normalized to the uncropped source image.
  @override
  final Offset target;

  /// Radius as a fraction of the source width.
  @override
  final double radius;

  /// Hardness: 1 is a hard step, 0 a smoothstep over the whole radius.
  @override
  final double hardness;

  @override
  final DateTime createdAt;

  const SpotHealMark({
    required this.target,
    required this.createdAt,
    this.radius = 0.02,
    this.hardness = 1.0,
  });

  SpotHealMark copyWith({
    Offset? target,
    double? radius,
    double? hardness,
    DateTime? createdAt,
  }) {
    return SpotHealMark(
      target: target ?? this.target,
      radius: radius ?? this.radius,
      hardness: hardness ?? this.hardness,
      createdAt: createdAt ?? this.createdAt,
    );
  }

  @override
  Map<String, dynamic> toJson() => {
    'targetX': target.dx,
    'targetY': target.dy,
    'radius': radius,
    'hardness': hardness,
    'createdAt': createdAt.toUtc().toIso8601String(),
  };

  factory SpotHealMark.fromJson(Map<String, dynamic> json) {
    final createdAt = StampMark.parseCreatedAt(json);
    return SpotHealMark(
      target: Offset(
        (json['targetX'] as num?)?.toDouble() ?? 0.0,
        (json['targetY'] as num?)?.toDouble() ?? 0.0,
      ),
      radius: (json['radius'] as num?)?.toDouble() ?? 0.02,
      hardness: (json['hardness'] as num?)?.toDouble() ?? 1.0,
      createdAt: createdAt,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is SpotHealMark &&
      other.target == target &&
      other.radius == radius &&
      other.hardness == hardness &&
      other.createdAt == createdAt;

  @override
  int get hashCode => Object.hash(target, radius, hardness, createdAt);
}
