import 'graph/v2/named_uniforms.dart';

/// 8 位量化的抖动（shader 里是 `quantize8`，写图像的各个 shader 里逐字相同）。
///
/// 渲染图的中间结果都是 8 位的。降噪把起抖动作用的噪声去掉之后，平滑的渐变被量化成一级一级的台阶，后面的曝光 /
/// 曲线再把台阶放大（+2 EV 时一级变成 2–4 级）：色带。写 8 位**图像**的 pass（降噪的最后一步、层级的 2×2 缩小、
/// `geometry_warp` 的图像模式、调色、局部调整）在 shader 里自己量化，取整时加一个 ±(0.5 − 1/64) 级里均匀分布的
/// 抖动（随机取整）：
/// - 一片像素的均值不随量化变（v 落在两级之间时取上一级的概率 ≈ 它离下一级的距离），所以台阶不再出现；
/// - 每个像素与四舍五入最多差 1 级；
/// - 正好在某一级上的值不动；调色、局部调整、降噪里，变化不到 1/8 级的通道原样输出输入（`quantize8Near`）：
///   这个 pass 没有改动的像素一位都不变，不依赖浮点的精度。没有编辑过的图一个像素都不变；
/// - 三个通道用同一个抖动值：灰的像素仍然是灰的。
///
/// 抖动的值只由「层里的像素下标 + pass 的盐」决定，所以同一个像素画整层还是画一个 tile、第一次画还是从缓存里
/// 接着画，结果逐位相同；预览（tile）和导出（块）在同一层上也逐位相同。不同的 pass 用不同的盐：同一个像素前后
/// 两次量化用同一个抖动值的话，后一次的取整方向与前一次相关，均值就偏了。
///
/// **调色和局部调整这一串里，最后一个 pass 不抖动（四舍五入）**：抖动是为了后面的运算放大这一次量化的台阶时
/// 不出色带，最后一次量化后面没有这样的运算。所以只调色、没有降噪 / 重采样 / 局部调整的文档，输出与不加抖动
/// 逐位相同；带降噪的文档多出来的只是降噪那一步的抖动（被后面的曝光放大的那部分，色带就是靠它消掉的）。
/// 每个 pass 都抖动的话，导出的 PNG 在带降噪的文档上大 5–11%（24MP 的两张图：常用调色 +0.6–2.2%，带降噪
/// +4.6–10.5%）；现在的做法是 0 和 +1.8–4.9%（`docs/plan/06-stage6-plan.md`「6i 的结果」）。
/// 规范空间的 pass（降噪、层级缩小）和 warp 总是抖动：它们的结果按内容进缓存、被各种文档共用，不能随「后面有没有
/// 调色」变（否则先降噪、再动曝光的那一下要把降噪重算一遍）。
///
/// 不抖动的：覆盖率 / 蒙版（后面没有放大它们的运算）、锐化（最后一步）、修饰工具、16 位拆成两个字节存的中间图。
const bool kDither8 = true;

/// 测试、对比用：关掉抖动（shader 里改成四舍五入）。它进渲染缓存的键（`DocRenderExecutor` 的盐、
/// `CanonicalSource.identity`），开着和关着算出来的东西不会混在一个缓存里
bool debugDisableDither = false;

/// 这一刻量化时加不加抖动
bool get ditherNow => kDither8 && !debugDisableDither;

/// 测量用：true = 调色 / 局部调整这一串里最后一个 pass 也抖动（每个写图像的 pass 都抖动；文件大小的对比用）。
/// 它进渲染缓存的键
bool debugDitherLastPass = false;

/// 各个 pass 的盐（小整数；shader 里它是哈希的第三个坐标）
abstract final class DitherSalt {
  static const double denoise = 1;
  static const double pyramid = 2;
  static const double warp = 3;
  static const double develop = 4;

  /// 第 [index] 个生效的局部调整（渲染图里 `LocalApply` / `HistoryApply` 节点合在一起的次序）
  static double local(int index) => 16.0 + index;
}

/// 绑定 `uDither`。[originX] / [originY]：这次绘制的画布原点在层里的像素下标——画布已经平移到层坐标的 pass
/// （降噪、层级缩小、warp）是 0；画布从 0 开始、画的是层里一个矩形的 pass（调色、局部调整）是矩形的左上角
void bindDither(NamedUniforms u, double salt, {int originX = 0, int originY = 0, bool enabled = true}) {
  u.vec4('uDither', originX.toDouble(), originY.toDouble(), ditherNow && enabled ? 1 : 0, salt);
}
