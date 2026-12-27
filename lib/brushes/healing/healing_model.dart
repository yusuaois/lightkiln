import 'dart:ui';

import 'package:flutter/foundation.dart';

import '../shared/stamp/stamp_mark.dart';

/// A mark of the v1 healing brush.
///
/// Transfers the texture of the source and keeps the color and brightness of the target.
/// Coordinates are normalized to 0–1 in the uncropped source image.
@immutable
class HealingMark implements StampMark {
  /// Source point, normalized to the source image.
  @override
  final Offset source;

  /// Target point, normalized to the source image.
  @override
  final Offset target;

  /// Radius as a fraction of the source width. 0.02 is 2% of the width.
  @override
  final double radius;

  /// Edge hardness 0–1: 1 is a hard edge, 0 a soft one.
  @override
  final double hardness;

  @override
  final DateTime createdAt;

  const HealingMark({
    required this.source,
    required this.target,
    required this.createdAt,
    this.radius = 0.02,
    this.hardness = 1.0,
  });

  @override
  Map<String, dynamic> toJson() => {
    'source': [source.dx, source.dy],
    'target': [target.dx, target.dy],
    'radius': radius,
    'hardness': hardness,
    'createdAt': createdAt.toUtc().toIso8601String(),
  };

  factory HealingMark.fromJson(Map<String, dynamic> j) {
    final src = j['source'] as List?;
    final tgt = j['target'] as List?;
    final createdAt = StampMark.parseCreatedAt(j);
    return HealingMark(
      source: src != null && src.length >= 2
          ? Offset((src[0] as num).toDouble(), (src[1] as num).toDouble())
          : Offset.zero,
      target: tgt != null && tgt.length >= 2
          ? Offset((tgt[0] as num).toDouble(), (tgt[1] as num).toDouble())
          : Offset.zero,
      radius: (j['radius'] as num?)?.toDouble() ?? 0.02,
      hardness: (j['hardness'] as num?)?.toDouble() ?? 1.0,
      createdAt: createdAt,
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is HealingMark &&
          source == other.source &&
          target == other.target &&
          radius == other.radius &&
          hardness == other.hardness &&
          createdAt == other.createdAt);

  @override
  int get hashCode => Object.hash(source, target, radius, hardness, createdAt);

  @override
  String toString() =>
      'HealingMark(source: $source, target: $target, radius: $radius, hardness: $hardness, createdAt: $createdAt)';
}
