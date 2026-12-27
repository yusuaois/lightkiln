import 'dart:ui';

import 'package:flutter/foundation.dart';

import '../shared/stamp/stamp_mark.dart';

enum DodgeBurnMode {
  /// Brightens pixels.
  dodge,

  /// Darkens pixels.
  burn,
}

/// Tonal range, as in Photoshop.
enum DodgeBurnRange {
  shadows,

  midtones,

  highlights,
}

/// A mark of the v1 dodge / burn brush.
///
/// Each mark stores the mode, range and exposure that were set when it was painted.
@immutable
class DodgeBurnMark implements StampMark {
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

  final DodgeBurnMode mode;

  final DodgeBurnRange range;

  /// Exposure strength, 0–1.
  final double exposure;

  @override
  final DateTime createdAt;

  const DodgeBurnMark({
    required this.target,
    required this.createdAt,
    this.radius = 0.02,
    this.hardness = 1.0,
    this.mode = DodgeBurnMode.dodge,
    this.range = DodgeBurnRange.midtones,
    this.exposure = 0.5,
  });

  DodgeBurnMark copyWith({
    Offset? target,
    double? radius,
    double? hardness,
    DodgeBurnMode? mode,
    DodgeBurnRange? range,
    double? exposure,
    DateTime? createdAt,
  }) {
    return DodgeBurnMark(
      target: target ?? this.target,
      radius: radius ?? this.radius,
      hardness: hardness ?? this.hardness,
      mode: mode ?? this.mode,
      range: range ?? this.range,
      exposure: exposure ?? this.exposure,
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
    'range': range.name,
    'exposure': exposure,
    'createdAt': createdAt.toUtc().toIso8601String(),
  };

  factory DodgeBurnMark.fromJson(Map<String, dynamic> json) {
    final createdAt = StampMark.parseCreatedAt(json);
    return DodgeBurnMark(
      target: Offset(
        (json['targetX'] as num?)?.toDouble() ?? 0.0,
        (json['targetY'] as num?)?.toDouble() ?? 0.0,
      ),
      radius: (json['radius'] as num?)?.toDouble() ?? 0.02,
      hardness: (json['hardness'] as num?)?.toDouble() ?? 1.0,
      mode: StampMark.parseEnum(
        DodgeBurnMode.values,
        json['mode'],
        'mode',
        fallback: DodgeBurnMode.dodge,
      ),
      range: StampMark.parseEnum(
        DodgeBurnRange.values,
        json['range'],
        'range',
        fallback: DodgeBurnRange.midtones,
      ),
      exposure: (json['exposure'] as num?)?.toDouble() ?? 0.5,
      createdAt: createdAt,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is DodgeBurnMark &&
      other.target == target &&
      other.radius == radius &&
      other.hardness == hardness &&
      other.mode == mode &&
      other.range == range &&
      other.exposure == exposure &&
      other.createdAt == createdAt;

  @override
  int get hashCode =>
      Object.hash(target, radius, hardness, mode, range, exposure, createdAt);
}
