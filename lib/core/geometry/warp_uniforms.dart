part of 'geometry_chain.dart';

/// `assets/shaders/core/geometry_warp.frag` 的几何 uniform（§3.1.3「给 shader」）
///
/// 唯一的几何逆在 shader 里只做两件事：用 [toLensCorrected]（3×3 齐次矩阵）把输出 LOD 像素
/// 映射到镜头校正后的空间（L0 像素），再按 [GeometryChain] 同一个多项式做镜头逆（牛顿，结果
/// 钳在 [rMono]），得到 C 的 L0 像素坐标。所有数都由同一份几何参数推出，shader 里没有第二份
/// 几何定义。
///
/// 畸变的缩放在矩阵里已经除掉：shader 看到的镜头空间没有乘过缩放（[LensStage.fwd] 去掉 s），
/// 解方程、折叠区、暗角的半径都在那里算。[GeoSpace.lensCorrected] 是乘过缩放的那个空间
///
/// 输出 LOD k 的像素 i 覆盖 L0 的 `[i·2^k, (i+1)·2^k)`。裁剪框的整数平移只在 L0 上取整
/// （[CropStage]），LOD k 等于「L0 的整数偏移 / 2^k」，可以是小数（§3.5.10）
@immutable
final class WarpGeometry {
  /// 输出 LOD 像素（绘制坐标）→ 镜头校正后、没有乘缩放的 L0 像素，齐次，行主序 m[0..8]。
  /// 定义域内 w > 0
  final Float64List toLensCorrected;

  /// 畸变的多项式是否为恒等（是时 shader 跳过镜头逆）。缩放在矩阵里，不算在内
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
    final s = shaderSample(q, iterations: iterations);
    return s.valid ? s.c : null;
  }

  /// shader 的 `toCanonical` 逐行照搬：输出 LOD 像素位置 [q] 算出的 C 点，以及它有没有原像。
  /// 没有原像时 shader 仍然给出一个点（图像模式拿它钳边后取样）：透视 w ≤ 0 按 w = 1e-6 求值，
  /// 镜头折叠区之外径向钳到 [rMono]
  ({Vec2 c, bool valid}) shaderSample(Vec2 q, {int iterations = kWarpNewtonIterations}) {
    final m = toLensCorrected;
    final w = m[6] * q.x + m[7] * q.y + m[8];
    var valid = w > 0;
    final ws = math.max(w, 1e-6);
    final x = Vec2(
      (m[0] * q.x + m[1] * q.y + m[2]) / ws,
      (m[3] * q.x + m[4] * q.y + m[5]) / ws,
    );
    if (lensIdentity) return (c: x, valid: valid);
    final d = x - lensCenter;
    final len = d.length;
    if (!(len > 1e-9)) return (c: x, valid: valid);
    final rOut = len / math.max(lensRadius, 1e-6);
    final poly = LensPoly._(k1, k2, k3, k4, k5, rMono);
    double rho;
    if (rOut > fAtMono) {
      valid = false;
      rho = rMono;
    } else {
      rho = (rOut / math.max(poly.g(rOut), 1e-3)).clamp(0.0, rMono);
      for (var i = 0; i < iterations; i++) {
        final df = math.max(poly.df(rho), 1e-6);
        rho = (rho - (poly.f(rho) - rOut) / df).clamp(0.0, rMono);
      }
    }
    return (c: lensCenter + d * (rho / rOut), valid: valid);
  }

  /// 画输出 LOD 像素矩形 [rect]（绘制坐标，像素 i 覆盖 [i, i+1)）时，shader 算出的 C 坐标的保守外包
  /// （G 通道，TCA 之前、钳边之前）。矩形按面积算，所以超采样的取样点（都在各自像素的足迹里）也在内。
  ///
  /// 做法：在矩形上取 `(n + 1)²` 个点，用 [canonicalOf]（与 shader 同一套算法）求值，取外包，再按
  /// 相邻三点的二阶差分外扩：一维上两个取样点之间函数偏离端点的量不超过 `h²·max|f″| / 8`，二阶差分
  /// 约等于 `h²·f″`，这里外扩 2 倍的二阶差分（两个轴各算一份），余量 8 倍以上。仿射映射（只有方向 /
  /// 裁剪 / 拉直）时二阶差分是 0，外包就是四个角。
  ///
  /// 有取样点没有原像（透视 w ≤ 0、镜头折叠区之外）时返回 null：那些像素在图像模式下钳到别处、
  /// 靠近它们的地方坐标变化很快，外包没有意义；调用方读整层
  Rect? sampledBounds(Rect rect, {int n = 16}) {
    assert(n >= 2);
    final cols = n + 1;
    final xs = Float64List(cols * cols), ys = Float64List(cols * cols);
    for (var j = 0; j <= n; j++) {
      for (var i = 0; i <= n; i++) {
        final c = canonicalOf(
          Vec2(rect.left + rect.width * i / n, rect.top + rect.height * j / n),
        );
        if (c == null || !c.isFinite) return null;
        xs[j * cols + i] = c.x;
        ys[j * cols + i] = c.y;
      }
    }
    var minX = double.infinity, minY = double.infinity;
    var maxX = double.negativeInfinity, maxY = double.negativeInfinity;
    var d2 = 0.0;
    for (var j = 0; j <= n; j++) {
      for (var i = 0; i <= n; i++) {
        final k = j * cols + i;
        minX = math.min(minX, xs[k]);
        maxX = math.max(maxX, xs[k]);
        minY = math.min(minY, ys[k]);
        maxY = math.max(maxY, ys[k]);
        if (i > 0 && i < n) {
          d2 = math.max(d2, (xs[k - 1] - 2 * xs[k] + xs[k + 1]).abs());
          d2 = math.max(d2, (ys[k - 1] - 2 * ys[k] + ys[k + 1]).abs());
        }
        if (j > 0 && j < n) {
          d2 = math.max(d2, (xs[k - cols] - 2 * xs[k] + xs[k + cols]).abs());
          d2 = math.max(d2, (ys[k - cols] - 2 * ys[k] + ys[k + cols]).abs());
        }
      }
    }
    final slack = 2 * d2 + 1e-3;
    return Rect.fromLTRB(minX - slack, minY - slack, maxX + slack, maxY + slack);
  }

  /// 画输出 LOD 像素矩形 [rect] 时，shader 的双线性插值会读到输入层 [layer] 的哪些纹素：
  /// 整数的像素矩形 `[left, right) × [top, bottom)`（层的像素下标），已裁到层内。没有保守的外包
  /// （[sampledBounds] 为 null）时返回 null，调用方把整层交给 shader。
  ///
  /// 与 shader 的顺序相同：C 坐标 →（图像模式）TCA 的 R / B 通道按 [caRed] / [caBlue] 绕光心缩放 →
  /// 钳到 [clampTo]（图像模式：源图矩形；覆盖率模式不钳）→ 层的像素坐标 → 钳到纹素中心之间 → 读
  /// `floor(u)`、`floor(u) + 1` 两个纹素（u = 以纹素中心为整数的坐标）。最后每边再留 1 个纹素：
  /// shader 用 float32 算坐标，与这里差在末位，恰好压在整数上时会读到隔壁
  Rect? sampledTexels(
    Rect rect,
    RasterFrame layer, {
    Rect? clampTo,
    double caRed = 1,
    double caBlue = 1,
  }) {
    final g = sampledBounds(rect);
    if (g == null) return null;
    var b = g;
    for (final k in [caRed, caBlue]) {
      if (k == 1) continue;
      final x0 = lensCenter.x + (b.left - lensCenter.x) * k;
      final x1 = lensCenter.x + (b.right - lensCenter.x) * k;
      final y0 = lensCenter.y + (b.top - lensCenter.y) * k;
      final y1 = lensCenter.y + (b.bottom - lensCenter.y) * k;
      b = b.expandToInclude(
        Rect.fromLTRB(math.min(x0, x1), math.min(y0, y1), math.max(x0, x1), math.max(y0, y1)),
      );
    }
    if (clampTo != null) {
      b = Rect.fromLTRB(
        b.left.clamp(clampTo.left, clampTo.right),
        b.top.clamp(clampTo.top, clampTo.bottom),
        b.right.clamp(clampTo.left, clampTo.right),
        b.bottom.clamp(clampTo.top, clampTo.bottom),
      );
    }
    final w = layer.width, h = layer.height;
    int index(double u, int size) => u.clamp(0.0, size - 1.0).floor();
    final i0 = index(layer.sampleIndexX(b.left), w), i1 = index(layer.sampleIndexX(b.right), w) + 1;
    final j0 = index(layer.sampleIndexY(b.top), h), j1 = index(layer.sampleIndexY(b.bottom), h) + 1;
    return Rect.fromLTRB(
      math.max(0, i0 - 1).toDouble(),
      math.max(0, j0 - 1).toDouble(),
      math.min(w, i1 + 2).toDouble(),
      math.min(h, j1 + 2).toDouble(),
    );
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
  /// 输出 LOD [outputLod] 的 geometry_warp uniform。[outputOrigin] 是绘制坐标原点在 L0 输出空间里的
  /// 位置（整层时为 0）。
  ///
  /// 渲染 tile 时**不用** [outputOrigin]：把原点乘进矩阵会改变 float32 的舍入，同一个像素在 tile 里和在
  /// 整层里算出的 C 坐标差在末位。执行器保持矩阵不变、把画布平移到 tile 的左上角
  /// （`runGeometryWarp` 的 `outputRect`，阶段 6 子步骤 c）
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
    var m = perspective.isIdentity ? a : perspective._inv * a;
    if (lens.scale != 1) m = lens._unscale * m;
    final poly = lens.poly;
    return WarpGeometry._(
      toLensCorrected: Float64List.fromList(m.m),
      lensIdentity: poly.isIdentity,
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
