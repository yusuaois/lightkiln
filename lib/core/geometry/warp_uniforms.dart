part of 'geometry_chain.dart';

/// `assets/shaders/core/geometry_warp.frag` 的几何 uniform（§3.1.3「给 shader」）
///
/// 唯一的几何逆在 shader 里只做两件事：用 [toLensCorrected]（3×3 齐次矩阵）把输出 LOD 像素
/// 映射到镜头校正后的空间（L0 像素），再按 [GeometryChain] 同一个多项式做镜头逆（牛顿，结果
/// 钳在 [rMono]），得到 C 的 L0 像素坐标。所有数都由同一份几何参数推出，shader 里没有第二份
/// 几何定义。
///
/// 输出 LOD k 的像素 i 覆盖 L0 的 `[i·2^k, (i+1)·2^k)`。裁剪框的整数平移只在 L0 上取整
/// （[CropStage]），LOD k 等于「L0 的整数偏移 / 2^k」，可以是小数（§3.5.10）
@immutable
final class WarpGeometry {
  /// 输出 LOD 像素（绘制坐标）→ 镜头校正后的 L0 像素，齐次，行主序 m[0..8]。
  /// 定义域内 w > 0
  final Float64List toLensCorrected;

  /// 镜头段是否为恒等（是时 shader 跳过镜头逆）
  final bool lensIdentity;

  /// 光心（L0 像素）
  final Vec2 lensCenter;

  /// 半对角线（L0 像素）
  final double lensRadius;
  final double k1, k2, k3, k4, k5;

  /// 单调区上限（半对角线归一化）。输出半径超过 [fAtMono] 的点没有原像
  final double rMono;
  final double fAtMono;

  /// 输出 LOD 的缩放：1 个输出 LOD 像素 = [lodScale] 个 L0 像素（2^k）
  final double lodScale;

  /// 输出 LOD k 下的像素尺寸：`ceil(L0 输出尺寸 / 2^k)`
  final Size2i outputSize;

  const WarpGeometry._({
    required this.toLensCorrected,
    required this.lensIdentity,
    required this.lensCenter,
    required this.lensRadius,
    required this.k1,
    required this.k2,
    required this.k3,
    required this.k4,
    required this.k5,
    required this.rMono,
    required this.fAtMono,
    required this.lodScale,
    required this.outputSize,
  });

  /// 与 shader 相同的算法在 Dart 里求一个输出 LOD 像素位置（绘制坐标）对应的 C 点。
  /// [iterations] 与 shader 的牛顿次数一致时，结果与 shader 只差 float32 舍入。
  /// 没有原像时返回 null（透视 w ≤ 0，或镜头折叠区之外）
  Vec2? canonicalOf(Vec2 q, {int iterations = kWarpNewtonIterations}) {
    final m = toLensCorrected;
    final w = m[6] * q.x + m[7] * q.y + m[8];
    if (!(w > 0)) return null;
    final x = Vec2(
      (m[0] * q.x + m[1] * q.y + m[2]) / w,
      (m[3] * q.x + m[4] * q.y + m[5]) / w,
    );
    if (lensIdentity) return x;
    final d = x - lensCenter;
    final rOut = d.length / lensRadius;
    if (rOut == 0) return x;
    if (rOut > fAtMono) return null;
    final poly = LensPoly._(k1, k2, k3, k4, k5, rMono);
    var rho = (rOut / math.max(poly.g(rOut), 1e-3)).clamp(0.0, rMono);
    for (var i = 0; i < iterations; i++) {
      final df = math.max(poly.df(rho), 1e-6);
      rho = (rho - (poly.f(rho) - rOut) / df).clamp(0.0, rMono);
    }
    return lensCenter + d * (rho / rOut);
  }
}

/// geometry_warp.frag 的牛顿迭代次数。shader 里的常量 `NEWTON_ITERATIONS` 必须与它相同
/// （architecture test 核对）。
///
/// §3.1.3 定的初值是 4、契约测试决定是否加到 6。实测（`test/geometry/warp_contract_test.dart`
/// 的「牛顿次数」组，初值 ρ₀ = r/g(r)）：k1 ≤ −0.15 的强桶形在 24MP / 61MP 上，4 次时单调区内
/// 条件良好（f′ ≥ 0.05）的点偏差 2–5 px；6 次时这些点 ≤ 3e-5 px，但折叠边附近的输出残差
/// 在 61MP、k1 = −0.2 下是 8e-3 px（贴着 0.01 的上限）；8 次时两项都在 1e-10 量级。取 8
const kWarpNewtonIterations = 8;

extension GeometryChainWarp on GeometryChain {
  /// 输出 LOD [outputLod] 的 geometry_warp uniform。[outputOrigin] 是这次绘制区域左上角
  /// 在 L0 输出空间里的位置（整图时为 0；阶段 6 的 tile 用）
  WarpGeometry warpGeometry({required int outputLod, Vec2 outputOrigin = Vec2.zero}) {
    assert(outputLod >= 0);
    final s = math.pow(2, outputLod).toDouble();
    final out = outputSize;
    final size = Size2i(
      math.max(1, (out.width / s).ceil()),
      math.max(1, (out.height / s).ceil()),
    );
    // q（LOD 像素）→ L0 输出：o = s·q + origin；K⁻¹：+ 裁剪框的整数偏移；
    // O⁻¹：Linv·(x − outCenter) + inCenter。三者合成一个仿射 A
    final li = orient._linearInv;
    final base = outputOrigin + crop.offset - orient.outCenter;
    final t = li.transform(base) + orient.inCenter;
    final a = Mat3(
      Float64List.fromList([
        s * li.a, s * li.b, t.x, //
        s * li.c, s * li.d, t.y,
        0, 0, 1,
      ]),
    );
    // H⁻¹：输出像素 → 输入像素（与 PerspectiveStage.inv 同一个矩阵）
    final m = perspective.isIdentity ? a : perspective._inv * a;
    final poly = lens.poly;
    return WarpGeometry._(
      toLensCorrected: Float64List.fromList(m.m),
      lensIdentity: lens.isIdentity,
      lensCenter: lens.center,
      lensRadius: lens.radius,
      k1: poly.k1,
      k2: poly.k2,
      k3: poly.k3,
      k4: poly.k4,
      k5: poly.k5,
      rMono: poly.rMono,
      fAtMono: poly.fAtMono,
      lodScale: s,
      outputSize: size,
    );
  }
}
