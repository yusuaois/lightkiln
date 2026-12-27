import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';

import '../core/geometry/raster_frame.dart';
import 'dither.dart';
import 'graph/intermediate_format.dart';
import 'graph/shader_registry.dart';
import 'graph/v2/named_uniforms.dart';
import 'graph/v2/passes.dart';
import 'source_pixels.dart';
import 'tiles/region_assembler.dart';
import 'tiles/tile_id.dart';

/// 源图金字塔（阶段 6 子步骤 g）。
///
/// 全尺寸（第 0 层）的像素在内存里（[SourcePixels]），不是一整张纹理；第 m 层是 ceil(W / 2^m) × ceil(H / 2^m)，
/// 由上一层 2×2 平均得到（[pyramidDown]）。同一层不管是整张算还是分块算、从全尺寸算还是从更细的一层接着算，
/// 像素逐位相同——所以界面上拿着的缩小图可以直接当渲染的源图，需要更细的层时再从全尺寸取。

/// 从全尺寸的像素算更粗的层级时每次上传的块的边长。2 的幂：逐级减半时 2×2 的格子不跨块
const int kSourceBlock = 2048;

/// 金字塔的层级怎么缩小：false = 直接平均 sRGB 编码值，true = 在线性光里平均（shader 审计 Q11）。
///
/// 取 false：界面把画面缩放到屏幕（Flutter 的图像缩放）和多数看图软件都在编码值上做，层级在线性光里缩小的话，
/// 放大倍率跨过一层时高反差的细节亮度会跳一下（树冠与天空的交界处 4.5–11.6% 的值差 2 级以上），而线性光的
/// 好处平时基本看不出来。**等显示的缩放也改成线性光时再打开**（03-architecture §3.5.27）。
const bool kPyramidLinearLight = false;

/// 测试用：覆盖 [kPyramidLinearLight]（null = 不覆盖）。它进渲染缓存的键（`CanonicalSource.identity`）
bool? debugPyramidLinear;

/// 这一刻层级是不是在线性光里缩小
bool get pyramidLinearNow => debugPyramidLinear ?? kPyramidLinearLight;

/// 把一层 2×2 缩小成下一层（`core/pyramid_down.frag`）。
///
/// [input] 是上一层 [layer]（默认就是 [input] 那么大）里 [inRect] 那一块；画下一层里 [outRect] 那一块（默认整层）。
/// 下一层是 ceil(W / 2) × ceil(H / 2)，像素 (i, j) ↔ 上一层的 [2i, 2i + 2) × [2j, 2j + 2)（边上只平均层内的纹素）。
/// [inRect] 要包住 [outRect] 对应的那些纹素。整层画和分块画的同一个像素逐位相同（shader 按层的像素下标取纹素，
/// 量化时的抖动也只由层的像素下标决定，见 `dither.dart`）。
/// [linear]：在线性光里平均还是直接平均编码值，默认 [pyramidLinearNow]
Future<ui.Image> pyramidDown(
  ShaderRegistry shaders,
  ui.Image input, {
  TileRect? inRect,
  TileRect? layer,
  TileRect? outRect,
  bool? linear,
}) {
  final inR = inRect ?? layer ?? TileRect(0, 0, input.width, input.height);
  final prev = layer ?? inR;
  assert(prev.left == 0 && prev.top == 0, '层的原点是 (0, 0)');
  assert(input.height == inR.height);
  final next = TileRect(0, 0, (prev.width + 1) ~/ 2, (prev.height + 1) ~/ 2);
  final out = outRect ?? next;
  assert(next.contains(out), '$out 不在下一层 $next 之内');
  assert(
    inR.contains(TileRect(out.left * 2, out.top * 2, out.right * 2, out.bottom * 2).intersect(prev)),
    '输入 $inR 没有包住 $out 要读的纹素',
  );
  final u = NamedUniforms.of(shaders, ShaderId.pyramidDown, wide: isWide(input, inR.width));
  u.vec4('uInRect', inR.left.toDouble(), inR.top.toDouble(), inR.width.toDouble(), inR.height.toDouble());
  u.vec4('uValidRect', 0, 0, prev.width.toDouble(), prev.height.toDouble());
  u.float('uLinear', (linear ?? pyramidLinearNow) ? 1.0 : 0.0);
  bindDither(u, DitherSalt.pyramid);
  u.sampler('uImage', input);
  u.debugExpectAll(shaderUniformNames[ShaderId.pyramidDown]!);
  return passToRect(u, out);
}

/// 源图 [width]×[height] 要缩放成 [toWidth]×[toHeight] 时先逐级减半到第几层：两条边都还不小于要的最粗一层
int pyramidLevelAbove(int width, int height, int toWidth, int toHeight) {
  var m = 0;
  var w = width, h = height;
  while ((w + 1) ~/ 2 >= toWidth && (h + 1) ~/ 2 >= toHeight && (w > toWidth || h > toHeight)) {
    w = (w + 1) ~/ 2;
    h = (h + 1) ~/ 2;
    m++;
  }
  return m;
}

/// 把 [layer] 双线性缩放到 [size] 那么大时，画 [out] 那一块要读 [layer] 里的哪一块（四个邻居，多留 1 个像素）
TileRect scaleLevelReads(TileRect out, {required TileRect layer, required TileRect size}) {
  int at(int i, int from, int to) => (pixelCenter(i) * from / to - pixelCenter(0)).floor();
  return TileRect(
    at(out.left, layer.width, size.width) - 1,
    at(out.top, layer.height, size.height) - 1,
    at(out.right - 1, layer.width, size.width) + 3,
    at(out.bottom - 1, layer.height, size.height) + 3,
  ).intersect(layer);
}

/// 把一层 [layer] 双线性缩放到 [size] 那么大（`core/scale_level.frag`，两个矩形的原点都是 (0, 0)），画其中 [out]
/// 那一块（默认整层）。[input] 是 [layer] 里 [inRect] 那一块（默认整层），要包住 [scaleLevelReads]。
/// 整层画和分块画的同一个像素逐位相同
Future<ui.Image> scaleLevel(
  ShaderRegistry shaders,
  ui.Image input, {
  required TileRect layer,
  required TileRect size,
  TileRect? inRect,
  TileRect? out,
}) {
  final inR = inRect ?? layer, rect = out ?? size;
  assert(input.height == inR.height);
  assert(size.contains(rect), '$rect 不在 $size 之内');
  assert(inR.contains(scaleLevelReads(rect, layer: layer, size: size)), '输入 $inR 没有包住 $rect 要读的像素');
  final u = NamedUniforms.of(shaders, ShaderId.scaleLevel, wide: isWide(input, inR.width));
  u.vec4('uInRect', inR.left.toDouble(), inR.top.toDouble(), inR.width.toDouble(), inR.height.toDouble());
  u.vec4('uSizes', layer.width.toDouble(), layer.height.toDouble(), size.width.toDouble(), size.height.toDouble());
  u.sampler('uImage', input);
  u.debugExpectAll(shaderUniformNames[ShaderId.scaleLevel]!);
  return passToRect(u, rect);
}

/// 第 [m] 层的尺寸
({int width, int height}) pyramidLevelSize(int width, int height, int m) {
  var w = width, h = height;
  for (var i = 0; i < m; i++) {
    w = (w + 1) ~/ 2;
    h = (h + 1) ~/ 2;
  }
  return (width: math.max(1, w), height: math.max(1, h));
}

/// 长边不超过 [maxEdge] 的最细一层的层号（[maxEdge] ≤ 0 时为 0）
int pyramidLevelFor(int width, int height, int maxEdge) {
  if (maxEdge <= 0) return 0;
  var m = 0;
  while (m < 16) {
    final s = pyramidLevelSize(width, height, m);
    if (math.max(s.width, s.height) <= maxEdge) break;
    m++;
  }
  return m;
}

/// 测试用：给了 `blockLevel0` 的调用 m = 0 时是不是分块上传再拼（null = 按后端：[detachIsFree] 时分块）
@visibleForTesting
bool? debugBlockLevel0;

/// 全尺寸的像素 [px] 的第 [m] 层（调用方释放）：逐块（[block]）上传、逐级减半、拼起来。[region]：只要这一层里
/// 的这一块（层的像素矩形；默认整层）——只上传它对应的那部分像素，结果与整层在那里的像素逐位相同。
///
/// 结果另存成独立的图（不带着各块的纹理：否则上传过的全尺寸纹理跟着这张图一直留在显存里）。[m] = 0 时直接上传
/// （超过最大纹理边长时抛 `TextureTooLarge`）；[blockLevel0] 时（污点修复搜索用的源图那一层）超过一块的也分块上传
/// 再拼（拼是逐字节的拷贝，结果相同），只在另存不花钱的后端（Impeller，[detachIsFree]）上——整张 2400 万像素一次
/// 上传时，像素的那几份拷贝把界面线程连着占住 60–80 ms（手机上量到两次），分块之后每次不到一块的量，块之间还能
/// 让路。
///
/// 块之间：[checkCancelled]（抛异常来取消）、[checkpoint]（渲染的检查点：更高的一档在算时在这里等）
Future<ui.Image> pyramidLevelFromPixels(
  ShaderRegistry shaders,
  SourcePixels px,
  int m, {
  int block = kSourceBlock,
  void Function()? checkCancelled,
  Future<void> Function()? checkpoint,
  bool blockLevel0 = false,
  TileRect? region,
}) async {
  final size = pyramidLevelSize(px.width, px.height, m);
  final out = region ?? TileRect(0, 0, size.width, size.height);
  assert(TileRect(0, 0, size.width, size.height).contains(out), '$out 不在第 $m 层之内');
  if (px.wide) await shaders.loadWide();
  if (m <= 0 &&
      (!blockLevel0 || !(debugBlockLevel0 ?? detachIsFree) || (out.width <= block && out.height <= block))) {
    return px.upload(out);
  }
  assert(block % (1 << math.max(0, m)) == 0, '块的边长要是 2^$m 的倍数（2×2 的格子不跨块）');
  // 全尺寸上对应的矩形：边是 2^m 的倍数（或者图的边），每一块逐级减半后正好是 [out] 里的一块整像素矩形
  final r0 = TileRect(
    out.left << m,
    out.top << m,
    math.min(out.right << m, px.width),
    math.min(out.bottom << m, px.height),
  );
  final parts = <(ui.Image, TileRect)>[];
  try {
    for (var by = r0.top - r0.top % block; by < r0.bottom; by += block) {
      for (var bx = r0.left - r0.left % block; bx < r0.right; bx += block) {
        checkCancelled?.call();
        if (parts.isNotEmpty && checkpoint != null) {
          await checkpoint();
          checkCancelled?.call();
        }
        var rect = TileRect(
          math.max(bx, r0.left),
          math.max(by, r0.top),
          math.min(bx + block, r0.right),
          math.min(by + block, r0.bottom),
        );
        var img = await px.upload(rect);
        var lw = px.width, lh = px.height;
        try {
          for (var i = 0; i < m; i++) {
            final next = TileRect(rect.left ~/ 2, rect.top ~/ 2, (rect.right + 1) ~/ 2, (rect.bottom + 1) ~/ 2);
            final down = await pyramidDown(
              shaders,
              img,
              inRect: rect,
              layer: TileRect(0, 0, lw, lh),
              outRect: next,
            );
            img.dispose();
            img = down;
            rect = next;
            lw = (lw + 1) ~/ 2;
            lh = (lh + 1) ~/ 2;
          }
        } catch (_) {
          img.dispose();
          rethrow;
        }
        parts.add((img, rect));
      }
    }
    return await detachImage(await assembleRegion(out, parts));
  } finally {
    for (final p in parts) {
      p.$1.dispose();
    }
  }
}
