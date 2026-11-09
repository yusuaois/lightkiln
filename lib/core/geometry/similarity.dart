import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import 'vec.dart';

/// 雅可比的极分解 J = Q · P 中的相似部分：各向同性缩放 [scale] + 最近的正交矩阵 [q]
///
/// [q] 可能含镜像（det J < 0 时）。径向渐变在输出空间求值时用它换算半径和角度
@immutable
final class Similarity {
  /// √|det J|
  final double scale;

  /// 最近的正交矩阵（旋转，或旋转 · diag(1, −1)）
  final Mat2 q;

  const Similarity(this.scale, this.q);

  factory Similarity.fromJacobian(Mat2 j) {
    final s = math.sqrt(j.det.abs());
    if (j.det >= 0) {
      final t = math.atan2(j.c - j.b, j.a + j.d);
      final c = math.cos(t), n = math.sin(t);
      return Similarity(s, Mat2(c, -n, n, c));
    }
    // J · diag(1, −1) 的 det > 0，取它的旋转部分再乘回 diag(1, −1)
    final t = math.atan2(j.c + j.b, j.a - j.d);
    final c = math.cos(t), n = math.sin(t);
    return Similarity(s, Mat2(c, n, n, -c));
  }

  bool get mirrored => q.det < 0;

  /// 方向角 [theta]（弧度）经过 Q 之后的角度
  double mapAngle(double theta) {
    final v = q.transform(Vec2(math.cos(theta), math.sin(theta)));
    return math.atan2(v.y, v.x);
  }

  /// [mapAngle] 的逆：经过 Q⁻¹ = Qᵀ（Q 是正交矩阵）。在输出空间拖径向渐变的手柄时，用它把角度换回 C
  double unmapAngle(double theta) {
    final c = math.cos(theta), s = math.sin(theta);
    // Qᵀ · (c, s)
    final x = q.a * c + q.c * s, y = q.b * c + q.d * s;
    return math.atan2(y, x);
  }
}
