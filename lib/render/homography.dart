import 'dart:typed_data';

import '../core/geometry/geometry_chain.dart';
import '../core/models/geometry_adapter.dart';
import '../core/models/perspective_params.dart';

/// 逆向映射：从目标正方形反查到源四边形（用于 shader 像素逆映射）
///
/// 返回 Float32List(9)，GLSL mat3 列主序。求解器在几何模块
/// （`lib/core/geometry/perspective_stage.dart` 的 [solveHomography]），
/// 与 [GeometryChain] 的透视段同源
Float32List computeInverseHomography8x8({required PerspectiveParams params}) =>
    PerspectiveStage(params.geometry, 1, 1).shaderMatrix();

// ── 缓存 ──────────────────────────────────────────────────────────

/// 逆单应性矩阵缓存
///
/// 矩阵仅随 perspectiveParams 变化，帧间重复计算纯属浪费
class PerspectiveMatrixCache {
  int _lastHash = 0;
  Float32List? _cached;

  /// 获取逆单应性矩阵（用于 shader 的 uInvHomography）
  Float32List get(PerspectiveParams params, int imgW, int imgH) {
    final newHash = Object.hash(
      params.topLeftX,
      params.topLeftY,
      params.topRightX,
      params.topRightY,
      params.bottomRightX,
      params.bottomRightY,
      params.bottomLeftX,
      params.bottomLeftY,
      imgW,
      imgH,
    );
    if (newHash == _lastHash && _cached != null) {
      return _cached!;
    }
    _lastHash = newHash;
    _cached = computeInverseHomography8x8(params: params);
    return _cached!;
  }

  void invalidate() {
    _lastHash = 0;
    _cached = null;
  }
}
