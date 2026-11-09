import 'dart:math' as math;
import 'dart:ui' as ui;

import '../core/document/document.dart';
import '../core/geometry/vec.dart';
import '../core/registry/retouch_tools.dart';
import '../render/graph/shader_registry.dart';
import '../render/graph/v2/named_uniforms.dart';
import '../render/graph/v2/passes.dart';
import 'retouch_runtime.dart';

/// 修复 / 污点修复（§3.1.8）：`out = mix(T, M + detail, cov·opacity)`（见
/// `assets/shaders/retouch/heal.frag`）。颜色来自目标周围一圈的膜插值 M，源只贡献亮度细节，
/// 所以不会出现 v1 修复画笔的红 / 青伪色（S8 G1）；整笔一次，不逐 dab、不做射线填充，也没有
/// 污点修复的放射状条纹（S8 G2）。
///
/// 膜用推拉金字塔求：笔画外一圈的预乘 (T·w, w) 逐级盒式缩小（预乘值的平均就是按 w 加权的平均），
/// 每缩小一级把权重饱和到 min(1, 4w)（块里有已知像素就算已知，颜色 = 已知像素的平均）；最粗一层
/// 归一化成不透明，再逐级放大、把本层的预乘值 srcOver 叠上去。不饱和时权重被逐级平均稀释，长笔画
/// 内部的颜色几乎都来自很粗的层，也就是外包框里大范围的平均（5c 手测 C4 的灰色涂抹）。
///
/// 污点修复与修复的渲染相同，区别只在取样偏移：污点修复的偏移在提交时自动选定并写回
/// （`spot_heal_search.dart`），还没选定（v1 迁移来的 pending）时执行器先解析
final class HealToolRuntime extends RetouchToolRuntime {
  @override
  final String toolId;

  const HealToolRuntime({required this.toolId});

  @override
  Set<ShaderId> get shaders => const {ShaderId.retouchHeal, ShaderId.dabCoverage};

  Vec2? _offset(RetouchStroke s) => switch (s.data) {
    final OffsetToolData d => d.offset,
    final SpotHealData d => d.offset,
    _ => null,
  };

  @override
  bool canRender(RetouchStroke s, EditDocument doc) => _offset(s) != null;

  @override
  ui.Rect? readFootprint(RetouchStroke s) {
    final o = _offset(s) ?? Vec2.zero;
    final target = retouchTargetBounds(s).inflate(healHalo(s.stroke));
    return target.expandToInclude(target.shift(ui.Offset(o.x, o.y))).inflate(2);
  }

  /// 源亮度细节的低通尺度：源窗口缩小 2^b（盒式金字塔），再双线性放大
  static int _detailLevels(double radiusPx) =>
      math.max(1, (math.log(math.max(2.0, 0.5 * radiusPx)) / math.ln2).floor());

  @override
  Future<void> paint(RetouchPaintContext ctx, RetouchStroke s) async {
    final off = _offset(s);
    if (off == null) return;
    final cov = await ctx.coverage(s.stroke, halo: healHalo(s.stroke));
    if (cov == null) return;
    final (covImg, rect) = cov;
    ctx.keepAlive.add(covImg);
    final o = ctx.offsetToPixels(off);
    final w = rect.width.round(), h = rect.height.round();

    NamedUniforms base(double mode, ui.Image membrane, ui.Image sourceLow, double auxW, double auxH) {
      final u = NamedUniforms.of(ctx.shaders, ShaderId.retouchHeal);
      u.vec4('uOffset', o.x, o.y, 1, mode);
      u.vec4('uCovFrame', rect.left, rect.top, rect.width, rect.height);
      final lim = ctx.sourcePixels;
      u.vec4('uSrcLimit', lim.left, lim.top, lim.right, lim.bottom);
      u.vec2('uInSize', ctx.input.width.toDouble(), ctx.input.height.toDouble());
      u.vec2('uAux', auxW, auxH);
      u.sampler('uInput', ctx.input, filterQuality: ui.FilterQuality.low);
      u.sampler('uCoverage', covImg);
      u.sampler('uMembrane', membrane, filterQuality: ui.FilterQuality.low);
      u.sampler('uSourceLow', sourceLow, filterQuality: ui.FilterQuality.low);
      u.debugExpectAll(shaderUniformNames[ShaderId.retouchHeal]!);
      return u;
    }

    final temps = <ui.Image>[];
    try {
      // ① 边界：(T·w, w)
      final levels = <ui.Image>[
        await shaderToImage(base(0, covImg, covImg, 0, 0).shader, w, h),
      ];
      temps.add(levels.first);
      // ② 推：逐级盒式缩小到 ≤ 2×2，每级把权重饱和到 min(1, 4w)
      while (levels.last.width > 2 || levels.last.height > 2) {
        final l = levels.last;
        final half = await resizeImage(
          l,
          math.max(1, (l.width + 1) ~/ 2),
          math.max(1, (l.height + 1) ~/ 2),
        );
        final next = await shaderToImage(
          base(3, half, covImg, half.width.toDouble(), half.height.toDouble()).shader,
          half.width,
          half.height,
        );
        half.dispose();
        temps.add(next);
        levels.add(next);
      }
      // ③ 最粗一层归一化成不透明
      final top = levels.last;
      var filled = await shaderToImage(
        base(1, top, covImg, top.width.toDouble(), top.height.toDouble()).shader,
        top.width,
        top.height,
      );
      // ④ 拉：放大上一层（不透明）作底，再把本层的预乘值 srcOver 叠上去
      for (var i = levels.length - 2; i >= 0; i--) {
        final l = levels[i];
        final coarse = filled;
        filled = await drawToImage(l.width, l.height, (c) {
          c.drawImageRect(
            coarse,
            ui.Rect.fromLTWH(0, 0, coarse.width.toDouble(), coarse.height.toDouble()),
            ui.Rect.fromLTWH(0, 0, l.width.toDouble(), l.height.toDouble()),
            ui.Paint()..filterQuality = ui.FilterQuality.low,
          );
          c.drawImage(l, ui.Offset.zero, ui.Paint());
        });
        coarse.dispose();
      }
      ctx.keepAlive.add(filled);

      // ⑤ 源窗口的低通：把源（目标 + 偏移）裁成与修复 frame 同尺寸，再盒式缩小 2^b
      final window = await drawToImage(w, h, (c) {
        c.translate(-(rect.left + o.x), -(rect.top + o.y));
        c.drawImage(ctx.input, ui.Offset.zero, ui.Paint()..filterQuality = ui.FilterQuality.low);
      });
      var low = window;
      final b = _detailLevels(s.stroke.radius * ctx.scaleX);
      for (var i = 0; i < b && (low.width > 1 || low.height > 1); i++) {
        final next = await resizeImage(
          low,
          math.max(1, (low.width + 1) ~/ 2),
          math.max(1, (low.height + 1) ~/ 2),
        );
        low.dispose();
        low = next;
      }
      ctx.keepAlive.add(low);

      // ⑥ 应用：画到段画布上
      final a = base(2, filled, low, w.toDouble(), h.toDouble());
      ctx.canvas.drawRect(rect, ui.Paint()..shader = a.shader);
    } finally {
      for (final t in temps) {
        t.dispose();
      }
    }
  }
}
