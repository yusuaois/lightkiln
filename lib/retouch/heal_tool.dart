import 'dart:math' as math;
import 'dart:ui' as ui;

import '../core/document/document.dart';
import '../core/geometry/raster_frame.dart';
import '../core/geometry/vec.dart';
import '../core/registry/retouch_tools.dart';
import '../render/graph/shader_registry.dart';
import '../render/graph/v2/named_uniforms.dart';
import '../render/graph/v2/passes.dart';
import '../render/tiles/tile_id.dart';
import 'retouch_runtime.dart';

/// 色度限幅 k（sRGB 编码值的单位）：源相对它外一圈的膜的偏差里，色度部分的长度上限（§3.5.16）
const double kHealChromaLimit = 0.03;

/// 修复 / 污点修复（§3.1.8，颜色模型 §3.5.16）：`out = mix(T, M_T + D′, cov·opacity)`（见
/// `assets/shaders/retouch/heal.frag`）。M_T、M_S 是目标、源各自外一圈的颜色向笔画内部的膜插值，
/// D = S − M_S 是源相对它自己外一圈的偏差，D′ 把 D 的色度部分限幅到 [kHealChromaLimit]。
/// 也就是 PS 修复画笔（泊松融合）的「源的纹理 + 边界颜色匹配」，只是源里大块的异色只带亮度过来，
/// 不出现 v1 修复画笔那种整块的红 / 青伪色（S8 G1）；整笔一次，不逐 dab、不做射线填充，也没有
/// 污点修复的放射状条纹（S8 G2）。
///
/// 膜用推拉金字塔求：笔画外一圈的预乘 (X·w, w) 逐级盒式缩小（预乘值的平均就是按 w 加权的平均），
/// 每缩小一级把权重饱和到 min(1, 4w)（块里有已知像素就算已知，颜色 = 已知像素的平均）；最粗一层
/// 归一化成不透明，再逐级放大、把本层的预乘值 srcOver 叠上去。不饱和时权重被逐级平均稀释，长笔画
/// 内部的颜色几乎都来自很粗的层，也就是外包框里大范围的平均（5c 手测 C4 的灰色涂抹）。
/// 两张膜（X = T、X = S）各求一次：中间纹理是 8 位，存不下 T − S 的负值。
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

  @override
  double coverageHalo(Stroke s) => healHalo(s);

  /// 目标外一圈（边界、膜）和平移到源的同一形状（源的边界、源的偏差）
  @override
  TileRect? readPixels(RetouchStroke s, TileRect rect, RasterFrame frame) {
    final o = _offset(s) ?? Vec2.zero;
    final shifted = shiftedReadRect(
      rect,
      Vec2(o.x * frame.width / frame.extent.width, o.y * frame.height / frame.extent.height),
      frame,
    );
    return shifted.expandToInclude(shiftedReadRect(rect, Vec2.zero, frame));
  }

  @override
  bool get splittable => false;

  @override
  bool get hasMembranes => true;

  /// 绑定 `heal.frag` 的两张膜（金字塔的层、拉回到修复 frame 的膜）。各个模式都在纹素中心 1:1 地读它们：
  /// 不滤波（`FilterQuality.none`）
  static void bindMembranes(NamedUniforms u, ui.Image membrane, ui.Image sourceMembrane) {
    u.sampler('uMembrane', membrane);
    u.sampler('uSourceMembrane', sourceMembrane);
  }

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

    // 金字塔的一层有几个像素宽
    int widthOf(ui.Image level) => ctx.wide ? level.width ~/ 2 : level.width;

    NamedUniforms base(double mode, ui.Image membrane, ui.Image sourceMembrane, double auxX, double auxY) {
      final u = NamedUniforms.of(ctx.shaders, ShaderId.retouchHeal, wide: ctx.wide);
      u.vec4('uOffset', o.x, o.y, 1, mode);
      u.vec4('uCovFrame', rect.left, rect.top, rect.width, rect.height);
      final lim = ctx.sourcePixels;
      if (mode == 3 || mode == 5) {
        // 推、宽版的拉：uSrcLimit.xy = 上一层尺寸
        final from = mode == 3 ? membrane : sourceMembrane;
        u.vec4('uSrcLimit', widthOf(from).toDouble(), from.height.toDouble(), 0, 0);
      } else {
        u.vec4('uSrcLimit', lim.left, lim.top, lim.right, lim.bottom);
      }
      u.vec2('uAux', auxX, auxY);
      // 段输入在小数位置：shader 按层的像素下标自己做双线性
      ctx.bindInput(u);
      u.sampler('uCoverage', covImg);
      bindMembranes(u, membrane, sourceMembrane);
      u.debugExpectAll(shaderUniformNames[ShaderId.retouchHeal]!);
      return u;
    }

    final temps = <ui.Image>[];
    // 实时会话量「每一帧都算」的那一种节奏时膜的 pass 也不等提交；平时（[RetouchPaintContext.deferred] 为 false）
    // 照常一个 pass 等一次
    final deferred = ctx.deferred;
    // 推到第几层就够了：笔画（含抗锯齿边）里最大的正方形边长 ≤ (R + 2)·√2，块边长 2^j 超过它时
    // 每个块都含有笔画外的像素（frame 里笔画外的像素都是已知的）
    final rCanvas = s.stroke.radius * math.max(ctx.scaleX, 1e-9);
    final topLevel = (math.log(math.max(2.0, (rCanvas + 2) * math.sqrt2)) / math.ln2).ceil() + 1;

    /// 外一圈（模式 0：目标；模式 4：源）的膜，修复 frame 大小、不透明
    Future<ui.Image> membrane(double boundaryMode) async {
      // ① 边界：(X·w, w)
      final levels = <ui.Image>[
        await passToImage(base(boundaryMode, covImg, covImg, 0, 0), w, h, deferred: deferred),
      ];
      temps.add(levels.first);
      // ② 推：逐级 2×2 盒式缩小并把权重饱和到 min(1, 4w)（一个 pass），到 ≤ 2×2，或者到块已经
      //    比笔画宽（[topLevel]：那一层每个块都含有笔画外的像素，饱和后处处已知，更粗的层不影响结果）
      while ((widthOf(levels.last) > 2 || levels.last.height > 2) && levels.length <= topLevel) {
        final l = levels.last;
        final nw = math.max(1, (widthOf(l) + 1) ~/ 2), nh = math.max(1, (l.height + 1) ~/ 2);
        final next = await passToImage(
          base(3, l, covImg, nw.toDouble(), nh.toDouble()),
          nw,
          nh,
          deferred: deferred,
        );
        temps.add(next);
        levels.add(next);
      }
      // ③ 最粗一层归一化成不透明
      final top = levels.last;
      var filled = await passToImage(
        base(1, top, covImg, widthOf(top).toDouble(), top.height.toDouble()),
        widthOf(top),
        top.height,
        deferred: deferred,
      );
      // ④ 拉：上一层（不透明）正好放大 2 倍作底（与推的 2×2 块对齐；奇数边多出的一行 / 一列在画布
      //    外），再把本层的预乘值 srcOver 叠上去
      for (var i = levels.length - 2; i >= 0; i--) {
        final l = levels[i];
        final coarse = filled;
        if (ctx.wide) {
          final lw = widthOf(l), lh = l.height;
          filled = await passToImage(base(5, l, coarse, lw.toDouble(), lh.toDouble()), lw, lh, deferred: deferred);
          coarse.dispose();
          continue;
        }
        filled = await drawToImage(l.width, l.height, deferred: deferred, (c) {
          c.drawImageRect(
            coarse,
            ui.Rect.fromLTWH(0, 0, coarse.width.toDouble(), coarse.height.toDouble()),
            ui.Rect.fromLTWH(0, 0, 2.0 * coarse.width, 2.0 * coarse.height),
            ui.Paint()..filterQuality = ui.FilterQuality.low,
          );
          c.drawImage(l, ui.Offset.zero, ui.Paint());
        });
        coarse.dispose();
      }
      return filled;
    }

    try {
      // 两张膜只取决于段输入：执行器按键缓存（ctx.membranes），缺的时候才求
      Future<List<ui.Image>> compute() async {
        final mt = await membrane(0);
        try {
          return [mt, await membrane(4)];
        } catch (_) {
          mt.dispose();
          rethrow;
        }
      }

      final pair = await (ctx.membranes?.call(s, compute) ?? compute());
      ctx.keepAlive.addAll(pair);
      final mt = pair[0], ms = pair[1];
      // ⑤ 应用：画到段画布上
      await ctx.draw(base(2, mt, ms, kHealChromaLimit, 0), covImg, rect);
    } finally {
      for (final t in temps) {
        t.dispose();
      }
    }
  }
}
