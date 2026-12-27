import 'dart:ui';

import 'package:flutter/foundation.dart';

import '../shared/stamp/stamp_mark.dart';

enum SpongeMode {
  /// Increases saturation.
  saturate,

  /// Decreases saturation.
  desaturate,
}

/// A mark of the v1 sponge brush.
///
/// Each mark stores the mode and flow that were set when it was painted.
@immutable
class SpongeMark implements StampMark {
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

  final SpongeMode mode;

  /// Flow, 0–1.
  final double flow;

  @override
  final DateTime createdAt;

  const SpongeMark({
    required this.target,
    required this.createdAt,
    this.radius = 0.02,
    this.hardness = 1.0,
    this.mode = SpongeMode.saturate,
    this.flow = 0.5,
  });

  SpongeMark copyWith({
    Offset? target,
    double? radius,
    double? hardness,
    SpongeMode? mode,
    double? flow,
    DateTime? createdAt,
  }) {
    return SpongeMark(
      target: target ?? this.target,
      radius: radius ?? this.radius,
      hardness: hardness ?? this.hardness,
      mode: mode ?? this.mode,
      flow: flow ?? this.flow,
      createdAt: createdAt ?? this.createdAt,
    );
  }

  @override
  Map<String, dynamic> toJson() => {
    'targetX': target.dx,
    'targetY': target.dy,
    'radius': radius,
    'hardness': hardness,
    'mode': mode.name,
    'flow': flow,
    'createdAt': createdAt.toUtc().toIso8601String(),
  };

  factory SpongeMark.fromJson(Map<String, dynamic> json) {
    final createdAt = StampMark.parseCreatedAt(json);
    return SpongeMark(
      target: Offset(
        (json['targetX'] as num?)?.toDouble() ?? 0.0,
        (json['targetY'] as num?)?.toDouble() ?? 0.0,
      ),
      radius: (json['radius'] as num?)?.toDouble() ?? 0.02,
      hardness: (json['hardness'] as num?)?.toDouble() ?? 1.0,
      mode: StampMark.parseEnum(
        SpongeMode.values,
        json['mode'],
        'mode',
        fallback: SpongeMode.saturate,
      ),
      flow: (json['flow'] as num?)?.toDouble() ?? 0.5,
      createdAt: createdAt,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is SpongeMark &&
      other.target == target &&
      other.radius == radius &&
      other.hardness == hardness &&
      other.mode == mode &&
      other.flow == flow &&
      other.createdAt == createdAt;

  @override
  int get hashCode =>
      Object.hash(target, radius, hardness, mode, flow, createdAt);
}
