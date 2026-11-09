// Similarity.unmapAngle 是 mapAngle 的逆（含镜像）：在输出空间拖径向渐变的手柄、把角度换回 C 时用
import 'dart:math' as math;

import 'package:e4pix/core/geometry/similarity.dart';
import 'package:e4pix/core/geometry/vec.dart';
import 'package:flutter_test/flutter_test.dart';

double _wrap(double a) => math.atan2(math.sin(a), math.cos(a));

void main() {
  test('unmapAngle(mapAngle(θ)) = θ：旋转、镜像、各向异性的雅可比', () {
    final js = [
      Mat2.identity,
      const Mat2(0, -1, 1, 0), // 90°
      const Mat2(-1, 0, 0, 1), // 水平镜像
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
