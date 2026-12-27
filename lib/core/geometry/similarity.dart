import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import 'vec.dart';

/// Similarity part of the polar decomposition J = Q · P: isotropic [scale] and the nearest
/// orthogonal matrix [q].
///
/// [q] may include a reflection (det J < 0). Radial gradients use it to convert radii and angles to
/// output space.
@immutable
final class Similarity {
  /// √|det J|
  final double scale;

  /// Nearest orthogonal matrix: a rotation, or a rotation · diag(1, −1).
  final Mat2 q;

  const Similarity(this.scale, this.q);

  factory Similarity.fromJacobian(Mat2 j) {
    final s = math.sqrt(j.det.abs());
    if (j.det >= 0) {
      final t = math.atan2(j.c - j.b, j.a + j.d);
      final c = math.cos(t), n = math.sin(t);
      return Similarity(s, Mat2(c, -n, n, c));
    }
    // det(J · diag(1, −1)) > 0: take its rotation, then multiply by diag(1, −1) again.
    final t = math.atan2(j.c + j.b, j.a - j.d);
    final c = math.cos(t), n = math.sin(t);
    return Similarity(s, Mat2(c, n, n, -c));
  }

  bool get mirrored => q.det < 0;

  /// Direction [theta] in radians after Q.
  double mapAngle(double theta) {
    final v = q.transform(Vec2(math.cos(theta), math.sin(theta)));
    return math.atan2(v.y, v.x);
  }

  /// Inverse of [mapAngle], through Q⁻¹ = Qᵀ. Converts an angle dragged in output space back to
  /// canonical space.
  double unmapAngle(double theta) {
    final c = math.cos(theta), s = math.sin(theta);
    // Qᵀ · (c, s)
    final x = q.a * c + q.c * s, y = q.b * c + q.d * s;
    return math.atan2(y, x);
  }
}
