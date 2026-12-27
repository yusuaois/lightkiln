// Similarity.unmapAngle is the inverse of mapAngle, mirroring included. It converts the angle back
// to C when a radial gradient handle is dragged in output space.
import 'dart:math' as math;

import 'package:lightkiln/core/geometry/similarity.dart';
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:flutter_test/flutter_test.dart';

double _wrap(double a) => math.atan2(math.sin(a), math.cos(a));

void main() {
  test('unmapAngle(mapAngle(θ)) = θ for rotated, mirrored and anisotropic Jacobians', () {
    final js = [
      Mat2.identity,
      const Mat2(0, -1, 1, 0), // 90°
      const Mat2(-1, 0, 0, 1), // Horizontal mirror.
      const Mat2(1.3, 0.4, -0.2, 0.7),
      const Mat2(0.5, 1.2, 0.9, -0.3), // det < 0
    ];
    for (final j in js) {
      final s = Similarity.fromJacobian(j);
      for (var t = -3.0; t <= 3.0; t += 0.37) {
        expect(_wrap(s.unmapAngle(s.mapAngle(t)) - t), closeTo(0, 1e-9), reason: '$j θ=$t');
        expect(_wrap(s.mapAngle(s.unmapAngle(t)) - t), closeTo(0, 1e-9), reason: '$j θ=$t');
      }
    }
  });
}
