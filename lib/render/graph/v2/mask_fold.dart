import 'dart:math' as math;
import 'dart:ui' as ui;

import '../../../core/document/document.dart';
import '../../../core/geometry/geometry_chain.dart';
import '../../tiles/tile_id.dart';
import 'named_uniforms.dart';

/// 蒙版折叠的 Dart 侧（阶段 6 子步骤 i，shader 审计 P2）：`mask_compose.frag` 和 `local_apply.frag` 里逐字相同的
/// `foldMask`（architecture test 核对）在一个 pass 里把一个局部调整的组件按顺序折叠成覆盖率——
/// c 从 0 开始，逐个组件 c ← op(c, o·x)，最后反相、乘数量。x 的来源：
/// - 画笔 / 栅格组件：warp 到输出空间的覆盖率（一张纹理）；
/// - 线性 / 径向渐变：按像素的 L0 输出位置求值；
/// - 明亮度范围：读调色之后的图。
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

  /// [texture] 为 null 时 x 的来源：[kLinear]、[kRadial]、[kRange]（shader 里 `uCompOp[i].z` 的值）
  final double source;

  /// `uCompA[i]` / `uCompB[i]`
  final (double, double, double, double) a, b;

  const MaskFoldItem.texture(ui.Image this.texture, {this.op = MaskOp.add, this.opacity = 1})
    : source = 0,
      a = _zero,
      b = _zero;

  const MaskFoldItem.analytic(this.op, this.opacity, this.source, this.a, [this.b = _zero]) : texture = null;

  static const double kLinear = 3, kRadial = 4, kRange = 5;
  static const _zero = (0.0, 0.0, 0.0, 0.0);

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
      final LumCustomCurve cc => (3.0, cc.lo, cc.hi, cc.feather),
    };
    return MaskFoldItem.analytic(c.op, c.opacity, kRange, a);
  }

  /// 这一项的 x 在 L0 输出空间的矩形 [l0] 上是不是处处为 0。**只许保守**：答 true 时 shader 在这个矩形的每个
  /// 像素上算出来的必须恰好是 0（执行器据此整个跳过这个局部调整，跳过的结果要与不跳过逐位相同）；拿不准就答 false。
  /// 带纹理的项、明亮度范围这里不判断（false）
  bool isZeroOn(ui.Rect l0) {
    if (texture != null) return false;
    if (source == kLinear) {
      // x = smoothstep(0, 1, t)，t = dot(p − s, dir) / ‖dir‖² 对 p 是仿射的：四个角上的最大值 ≤ 0 时处处为 0。
      // shader 用 float32 算，留千分之一的余量
      final dx = a.$3 - a.$1, dy = a.$4 - a.$2;
      final lenSq = dx * dx + dy * dy;
      if (lenSq < 1e-12) return true;
      var tMax = double.negativeInfinity;
      for (final (x, y) in [(l0.left, l0.top), (l0.right, l0.top), (l0.left, l0.bottom), (l0.right, l0.bottom)]) {
        tMax = math.max(tMax, ((x - a.$1) * dx + (y - a.$2) * dy) / lenSq);
      }
      return tMax <= -1e-3;
    }
    if (source == kRadial) {
      // 反相的径向渐变在椭圆外是 1
      if (b.$4 > 0.5) return false;
      // 椭圆（旋转 θ）的轴对齐外包，再让开 1 个 L0 像素 + 千分之一的半径：矩形与它不相交时 d > 1，x = 0
      // （b 里是 cos(−θ)、sin(−θ)；下面只用它们的平方）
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

/// 绑定折叠的 uniform 和 sampler（`uOutput`、`uMask`、`uCompOp/A/B`、`uCov0..2`、`uDeveloped`）。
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
  }
  assert(textures.length <= kMaskFoldTextures, '一个 pass 最多 $kMaskFoldTextures 个带纹理的组件');
  // 这个矩形左上角的 L0 位置
  u.vec4('uOutput', rect.left * lodScale, rect.top * lodScale, lodScale, 0);
  u.vec4('uMask', items.length.toDouble(), amount.clamp(0.0, 1.0), invert ? 1 : 0, 0);
  u.vec4Array('uCompOp', ops);
  u.vec4Array('uCompA', a);
  u.vec4Array('uCompB', b);
  for (var i = 0; i < kMaskFoldTextures; i++) {
    u.sampler('uCov$i', i < textures.length ? textures[i] : placeholder);
  }
  u.sampler('uDeveloped', developed ?? placeholder);
}
