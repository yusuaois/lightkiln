import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import '../../../core/color/color_distance.dart';
import '../../../core/document/document.dart';
import '../../../core/geometry/geometry_chain.dart';
import '../../tiles/tile_id.dart';
import 'named_uniforms.dart';

/// 蒙版折叠的 Dart 侧（阶段 6 子步骤 i，shader 审计 P2）：`mask_compose.frag` 和 `local_apply.frag` 里逐字相同的
/// `foldMask`（architecture test 核对）在一个 pass 里把一个局部调整的组件按顺序折叠成覆盖率——
/// c 从 0 开始，逐个组件 c ← op(c, o·x)，最后反相、乘数量。x 的来源：
/// - 画笔 / 栅格组件：warp 到输出空间的覆盖率（一张纹理）；
/// - 线性 / 径向渐变：按像素的 L0 输出位置求值；
/// - 明亮度范围、颜色范围：读调色之后的图。
///
/// 出效果时折叠在 `local_apply` 里当场做（一个局部调整一个 pass，没有「组合好的蒙版」这张 8 位的中间图）；
/// 显示蒙版（`Tap.mask`）时由 `mask_compose` 把同样的折叠画成一张图。

/// 一个 pass 里最多折叠几个组件（shader 里的 `MASK_COMPONENTS`，architecture test 核对）
const int kMaskFoldComponents = 8;

/// 其中最多几个带纹理的（shader 里的 `uCov0..2`）
const int kMaskFoldTextures = 3;

/// 折叠里的一项
final class MaskFoldItem {
  final MaskOp op;
  final double opacity;

  /// 带纹理的项：已经在输出空间的覆盖率（读 alpha）——画笔 / 栅格组件，或者前面几组折叠出来的中间结果
  final ui.Image? texture;

  /// [texture] 为 null 时 x 的来源：[kLinear]、[kRadial]、[kRange]、[kColor]（shader 里 `uCompOp[i].z` 的值）
  final double source;

  /// `uCompA[i]` / `uCompB[i]`
  final (double, double, double, double) a, b;

  /// 颜色范围的四个颜色：`uColorX[i]`、`uColorU[i]`、`uColorV[i]`、`uColorR[i]`。别的来源都是 0
  final (double, double, double, double) colorX, colorU, colorV, colorR;

  const MaskFoldItem.texture(ui.Image this.texture, {this.op = MaskOp.add, this.opacity = 1})
    : source = 0,
      a = _zero,
      b = _zero,
      colorX = _zero,
      colorU = _zero,
      colorV = _zero,
      colorR = _zero;

  const MaskFoldItem.analytic(
    this.op,
    this.opacity,
    this.source,
    this.a, [
    this.b = _zero,
    this.colorX = _zero,
    this.colorU = _zero,
    this.colorV = _zero,
    this.colorR = _zero,
  ]) : texture = null;

  static const double kLinear = 3, kRadial = 4, kRange = 5, kColor = 6;
  static const _zero = (0.0, 0.0, 0.0, 0.0);

  /// 舍入到 float32：uniform 交给 shader 时就是这样舍入的
  static final _f32Buf = Float32List(1);
  static double _f32(double x) {
    _f32Buf[0] = x;
    return _f32Buf[0];
  }

  /// 线性 / 径向渐变：锚点由 [chain] 前向映射到 L0 输出像素（D2）。锚点映射不到输出（地平线以外）时：
  /// 线性渐变 x = 0（shader 里 ‖e − s‖² → 0），径向渐变整幅都在椭圆外
  factory MaskFoldItem.gradient(MaskComponent c, GeometryChain chain) {
    switch (c) {
      case LinearGradientComponent():
        final s = chain.toOutput(c.start), e = chain.toOutput(c.end);
        final a = s != null && e != null ? (s.x, s.y, e.x, e.y) : _zero;
        return MaskFoldItem.analytic(c.op, c.opacity, kLinear, a);
      case RadialGradientComponent():
        final ctr = chain.toOutput(c.center);
        final sim = chain.similarityAt(c.center);
        if (ctr != null && sim != null) {
          // 把像素转进椭圆的局部坐标要转 −θ：cos / sin 在这里算好（shader 里每个像素、每个 pass 都要用）
          final angle = -sim.mapAngle(c.rotation);
          return MaskFoldItem.analytic(
            c.op,
            c.opacity,
            kRadial,
            (ctr.x, ctr.y, sim.scale * c.rx, sim.scale * c.ry),
            (math.cos(angle), math.sin(angle), c.feather, c.inverted ? 1.0 : 0.0),
          );
        }
        return MaskFoldItem.analytic(
          c.op,
          c.opacity,
          kRadial,
          (-1e9, -1e9, 1.0, 1.0),
          (1.0, 0.0, c.feather, c.inverted ? 1.0 : 0.0),
        );
      default:
        throw ArgumentError('不是渐变组件：${c.runtimeType}');
    }
  }

  /// 明亮度范围
  factory MaskFoldItem.range(LuminanceRangeComponent c) {
    final a = switch (c.curve) {
      LumPresetCurve(preset: LumPreset.shadows) => (0.0, 0.0, 0.0, 0.0),
      LumPresetCurve(preset: LumPreset.midtones) => (1.0, 0.0, 0.0, 0.0),
      LumPresetCurve(preset: LumPreset.highlights) => (2.0, 0.0, 0.0, 0.0),
      final LumCustomCurve cc => _customRange(cc),
    };
    return MaskFoldItem.analytic(c.op, c.opacity, kRange, a);
  }

  /// 自定义曲线交给 shader 的 (3, lo, hi, 羽化)。上端到 1 就是没有上限：交 2，纯白也在里面。
  /// 羽化是 0 时 shader 取的是 lo ≤ 亮度 < hi：两端各让出一点，正好落在两端上的灰也算在内，不看各家 GPU 怎么舍入
  static (double, double, double, double) _customRange(LumCustomCurve c) {
    final hard = c.feather < _hardEdge;
    return (3.0, hard ? c.lo - _edgeSlack : c.lo, c.hi >= 1 ? 2.0 : (hard ? c.hi + _edgeSlack : c.hi), c.feather);
  }

  /// 羽化小于它时 shader 把过渡换成一刀切（`rangeEdgeUp`）
  static const double _hardEdge = 1e-6;

  /// 一刀切时两端让出的量：比 8 位的一级（1/255）小得多
  static const double _edgeSlack = 1e-4;

  /// 颜色范围。至少要有一个颜色（没有颜色的不进图）；不够四个时用第一个补满，shader 里不用知道有几个。
  /// 除法都在这里做完：交过去的是 1 / 羽化、1 / max(X, [kColorFollowFloor])
  factory MaskFoldItem.color(ColorRangeComponent c) {
    final m = c.metric;
    final band = colorRangeBand(m, c.range);
    final f = [for (final s in c.samples) colorFeature(m, s[0], s[1], s[2])];
    (double, double, double, double) four(double Function(ColorFeature) of) => (
      of(f[0]),
      of(f.length > 1 ? f[1] : f[0]),
      of(f.length > 2 ? f[2] : f[0]),
      of(f.length > 3 ? f[3] : f[0]),
    );
    return MaskFoldItem.analytic(
      c.op,
      c.opacity,
      kColor,
      (band.threshold, 1 / band.feather, m.lumaWeight, m.follow),
      (
        switch (m) {
          ColorMetric.srgb => 0,
          ColorMetric.ycc => 1,
        },
        0,
        0,
        0,
      ),
      four((s) => s.x),
      four((s) => s.u),
      four((s) => s.v),
      four((s) => 1 / math.max(s.x, kColorFollowFloor)),
    );
  }

  /// 明亮度范围看的亮度：编码值的加权和，各通道先收进 0–1（和 shader 的 `rangeMask` 一样）
  static double luminance(double r, double g, double b) =>
      0.2126 * r.clamp(0.0, 1.0) + 0.7152 * g.clamp(0.0, 1.0) + 0.0722 * b.clamp(0.0, 1.0);

  /// 这一项的 x 在 L0 输出空间的矩形 [l0] 上是不是处处为 0。**只许保守**：答 true 时 shader 在这个矩形的每个
  /// 像素上算出来的必须恰好是 0（执行器据此整个跳过这个局部调整，跳过的结果要与不跳过逐位相同）；拿不准就答 false。
  /// 带纹理的项、明亮度范围、颜色范围这里不判断（false）
  bool isZeroOn(ui.Rect l0) {
    if (texture != null) return false;
    if (source == kLinear) {
      // shader（linearMask）里 s、e 是 float32 的 uniform，dir = e − s、‖dir‖²、t = dot(p − s, dir) / ‖dir‖² 都用
      // float32 算，x = smoothstep(0, 1, t)。x 恰好为 0 ⇔ 算出来的 t ≤ 0 ⇔ 算出来的 dot ≤ 0（‖dir‖² > 0，
      // 除法不改变符号）。
      //
      // **必须用 shader 的 float32 锚点和方向来判断**，不能用双精度的：坐标 4096–8192 的 float32 间隔是 2⁻¹¹ px，
      // dir 的每个分量因此差到半个间隔，方向差 2⁻¹² / ‖dir‖ 弧度，t = 0 那条线在离起点 D 像素处偏
      // D·2⁻¹² / ‖dir‖ 像素——2 px 长的渐变、离起点 4000 px：半个像素以上（9504 px 宽的图上间隔再大一倍）。
      // 原来按双精度的锚点、留 t 上千分之一的余量（2 px 长的渐变上是 0.002 px），很短的渐变在离起点几千像素的
      // tile 上被判成处处为 0，而 shader 在那里不是 0（阶段 6 审查的收尾，第 3 项）。
      final sx = _f32(a.$1), sy = _f32(a.$2);
      final dx = _f32(_f32(a.$3) - sx), dy = _f32(_f32(a.$4) - sy);
      final lenSq = dx * dx + dy * dy;
      // 两个手柄重合：shader 里 ‖dir‖² < 1e-12 时 x = 0。那边的 ‖dir‖² 是 float32 算的，与这里的差不到
      // 百万分之一；离阈值一倍以内的不判断
      if (lenSq < 0.5e-12) return true;
      if (lenSq < 2e-12) return false;
      // N(p) = (p − s)·dir 对 p 是仿射的：矩形（像素中心都在里面）上的最大值在四个角上。
      // shader 算出来的 dot 与 N 的差不超过 E = 2⁻¹⁹ · Σᵢ |dirᵢ|·(|pᵢ| + |sᵢ|)：一次减法、两次乘法、一次加法
      // 各差不到 1 ulp（2⁻²³ 的相对误差；不假定舍入方式，也不假定乘加有没有合成 fma），合起来不到 2⁻²¹，再留四倍；
      // 用 |p| + |s| 而不是 |p − s|，编译器把它改写成 p·dir − s·dir 时也在内。E 同样在角上取最大。
      // 只在 max N ≤ −E 时答「处处为 0」。E 换成像素是 2⁻¹⁹·(|p| + |s|) 上下：9504 px 宽的图上不到 0.04 px
      var nMax = double.negativeInfinity, eMax = 0.0;
      for (final (x, y) in [(l0.left, l0.top), (l0.right, l0.top), (l0.left, l0.bottom), (l0.right, l0.bottom)]) {
        nMax = math.max(nMax, (x - sx) * dx + (y - sy) * dy);
        eMax = math.max(eMax, dx.abs() * (x.abs() + sx.abs()) + dy.abs() * (y.abs() + sy.abs()));
      }
      return nMax <= -eMax / (1 << 19);
    }
    if (source == kRadial) {
      // 反相的径向渐变在椭圆外是 1
      if (b.$4 > 0.5) return false;
      // 椭圆（旋转 θ）的轴对齐外包，再让开 1 个 L0 像素 + 千分之一的半径：矩形与它不相交时 d > 1，x = 0
      // （b 里是 cos(−θ)、sin(−θ)；下面只用它们的平方）。shader 的 float32 在这里差的是：中心、cos / sin 的
      // 舍入（位置上不到 0.01 px）和 d 的相对误差（百万分之一上下），都远小于让开的 1 px + 千分之一
      // （矩形在外包之外 m 像素时 d ≥ (1 + m / 半轴)² ≥ 1.002）；`mask_fold_test ⑥` 用 float32 的模拟核对
      final rx = math.max(a.$3, 1e-3), ry = math.max(a.$4, 1e-3);
      final cs = b.$1, sn = b.$2;
      final margin = 1 + 1e-3 * math.max(rx, ry);
      final ex = math.sqrt(rx * rx * cs * cs + ry * ry * sn * sn) + margin;
      final ey = math.sqrt(rx * rx * sn * sn + ry * ry * cs * cs) + margin;
      return l0.right <= a.$1 - ex || l0.left >= a.$1 + ex || l0.bottom <= a.$2 - ey || l0.top >= a.$2 + ey;
    }
    return false;
  }
}

/// 把一个局部调整的组件按顺序分成几组，每组一个 pass 折叠得完：一组最多 [kMaskFoldComponents] 项、其中最多
/// [kMaskFoldTextures] 项带纹理；第二组起，前一组的结果作为第一项（带纹理）进来，所以它只剩 7 项、2 张纹理的位置。
/// 一个局部调整通常只有 1–3 个组件：一组
List<List<MaskComponent>> maskFoldGroups(List<MaskComponent> components) {
  bool textured(MaskComponent c) => c is BrushComponent || c is RasterComponent;
  final groups = <List<MaskComponent>>[];
  var current = <MaskComponent>[];
  var items = 0, textures = 0;
  for (final c in components) {
    final t = textured(c) ? 1 : 0;
    if (items + 1 > kMaskFoldComponents || textures + t > kMaskFoldTextures) {
      groups.add(current);
      current = [];
      // 前一组的中间结果占一项、一张纹理
      items = 1;
      textures = 1;
    }
    current.add(c);
    items++;
    textures += t;
  }
  groups.add(current);
  return groups;
}

/// 绑定折叠的 uniform 和 sampler（`uOutput`、`uMask`、`uCompOp/A/B`、`uColorX/U/V/R`、`uCov0..2`、`uDeveloped`）。
/// [rect]：这次绘制的矩形（输出层 LOD 像素），[lodScale] = 2^k；[placeholder]：不用的 sampler 绑它（不读）。
/// 中间结果的 pass 传 `amount: 1, invert: false`
void bindMaskFold(
  NamedUniforms u, {
  required List<MaskFoldItem> items,
  required TileRect rect,
  required double lodScale,
  required double amount,
  required bool invert,
  required ui.Image placeholder,
  ui.Image? developed,
}) {
  assert(items.length <= kMaskFoldComponents, '一个 pass 最多折叠 $kMaskFoldComponents 个组件');
  final ops = <double>[], a = <double>[], b = <double>[];
  final colorX = <double>[], colorU = <double>[], colorV = <double>[], colorR = <double>[];
  final textures = <ui.Image>[];
  for (final it in items) {
    final double source;
    if (it.texture case final t?) {
      source = textures.length.toDouble();
      textures.add(t);
    } else {
      source = it.source;
    }
    ops.addAll([
      switch (it.op) {
        MaskOp.add => 0.0,
        MaskOp.subtract => 1.0,
        MaskOp.intersect => 2.0,
      },
      it.opacity.clamp(0.0, 1.0),
      source,
      0.0,
    ]);
    a.addAll([it.a.$1, it.a.$2, it.a.$3, it.a.$4]);
    b.addAll([it.b.$1, it.b.$2, it.b.$3, it.b.$4]);
    colorX.addAll([it.colorX.$1, it.colorX.$2, it.colorX.$3, it.colorX.$4]);
    colorU.addAll([it.colorU.$1, it.colorU.$2, it.colorU.$3, it.colorU.$4]);
    colorV.addAll([it.colorV.$1, it.colorV.$2, it.colorV.$3, it.colorV.$4]);
    colorR.addAll([it.colorR.$1, it.colorR.$2, it.colorR.$3, it.colorR.$4]);
  }
  assert(textures.length <= kMaskFoldTextures, '一个 pass 最多 $kMaskFoldTextures 个带纹理的组件');
  // 这个矩形左上角的 L0 位置
  u.vec4('uOutput', rect.left * lodScale, rect.top * lodScale, lodScale, 0);
  u.vec4('uMask', items.length.toDouble(), amount.clamp(0.0, 1.0), invert ? 1 : 0, 0);
  u.vec4Array('uCompOp', ops);
  u.vec4Array('uCompA', a);
  u.vec4Array('uCompB', b);
  u.vec4Array('uColorX', colorX);
  u.vec4Array('uColorU', colorU);
  u.vec4Array('uColorV', colorV);
  u.vec4Array('uColorR', colorR);
  for (var i = 0; i < kMaskFoldTextures; i++) {
    u.sampler('uCov$i', i < textures.length ? textures[i] : placeholder);
  }
  u.sampler('uDeveloped', developed ?? placeholder);
}
