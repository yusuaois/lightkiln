part of 'geometry_chain.dart';

/// O 段：透视校正后的空间（W×H）→ oriented 空间（W_o×H_o，奇数个 90° 时宽高互换）
///
/// `x''' = T(c_o) · Rot(q·90° + straighten) · Flip(flipH, flipV) · T(−c) · x''`，
/// 逐项对应 Canvas 的 `translate(c_o) → rotate → scale(flip) → translate(−c)`，
/// 旋转按 Skia 约定（y 向下时顺时针）
final class OrientStage extends GeoStage {
  final Vec2 inCenter;
  final Vec2 outCenter;

  /// Rot · Flip
  final Mat2 linear;
  final Mat2 _linearInv;

  @override
  final bool isIdentity;

  OrientStage._(
    this.inCenter,
    this.outCenter,
    this.linear,
    this._linearInv,
    this.isIdentity,
  );

  factory OrientStage(OrientGeometry o, double w, double h) {
    final q = o.quarterTurns % 4;
    final c = Vec2(w / 2, h / 2);
    final co = q.isOdd ? Vec2(h / 2, w / 2) : c;
    // 90° 的整数倍用精确值（与 Skia 把 sin / cos 贴零的做法一致）
    double cs, sn;
    if (o.straighten == 0) {
      const table = [(1.0, 0.0), (0.0, 1.0), (-1.0, 0.0), (0.0, -1.0)];
      (cs, sn) = table[q];
    } else {
      final t = q * math.pi / 2 + o.straighten * math.pi / 180;
      cs = math.cos(t);
      sn = math.sin(t);
    }
    final fx = o.flipH ? -1.0 : 1.0, fy = o.flipV ? -1.0 : 1.0;
    final lin = Mat2(cs * fx, -sn * fy, sn * fx, cs * fy);
    return OrientStage._(c, co, lin, lin.inverse()!, o.isIdentity);
  }

  @override
  Vec2? fwd(Vec2 p) => linear.transform(p - inCenter) + outCenter;

  @override
  Vec2? inv(Vec2 q) => _linearInv.transform(q - outCenter) + inCenter;

  @override
  Mat2 jac(Vec2 p) => linear;
}

/// K 段：oriented 空间 → 输出空间。只做整像素平移，平移和输出尺寸的取整规则只在这里定义
///
/// 平移 `(round(bx·W_o), round(by·H_o))`，输出尺寸 `(round(bw·W_o), round(bh·H_o))`：
/// 左 / 上边缘的误差 ≤ 0.5 px，右 / 下边缘两次取整叠加 ≤ 1 px。
/// 平移取整是为了不插值：只有方向 / 翻转 / 90° 旋转时，像素中心映射到像素中心，
/// 裁剪后与原图一样清晰（小数平移会让整张图多一次插值，1 px 细节明显变软）。
/// 以前 `_cropRect` 把非整数宽的源矩形拉伸到取整后的目标上，多出一个 ≈0.9996 的缩放
final class CropStage extends GeoStage {
  final Vec2 offset;
  final Size2i outputSize;

  @override
  final bool isIdentity;

  CropStage._(this.offset, this.outputSize, this.isIdentity);

  /// 宽高按不超过 1 算：坏文件里的数可以大得离谱，输出不能比裁剪前还大
  factory CropStage(CropBox b, double wo, double ho) => CropStage._(
    Vec2((b.x * wo).roundToDouble(), (b.y * ho).roundToDouble()),
    Size2i(
      math.max(1, (math.min(b.width, 1.0) * wo).round()),
      math.max(1, (math.min(b.height, 1.0) * ho).round()),
    ),
    b.isFull,
  );

  @override
  Vec2? fwd(Vec2 p) => p - offset;

  @override
  Vec2? inv(Vec2 q) => q + offset;

  @override
  Mat2 jac(Vec2 p) => Mat2.identity;
}
