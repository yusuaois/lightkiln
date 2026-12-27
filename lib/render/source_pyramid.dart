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

/// The source pyramid.
///
/// Full-size pixels (level 0) stay in memory ([SourcePixels]) and are not a texture. Level m has
/// ceil(W / 2^m) × ceil(H / 2^m) pixels and is the 2×2 average of the level before ([pyramidDown]).
/// Its pixels are bit-identical whether computed whole or in blocks, from full size or from a finer
/// level. A reduced image held by the UI can therefore serve as render source, and finer levels
/// come from the full size.

/// Edge of the blocks uploaded when computing coarser levels from full size. A power of 2, so that
/// 2×2 groups never cross blocks.
const int kSourceBlock = 2048;

/// Whether pyramid levels are averaged in linear light (true) or as sRGB encoded values (false).
///
/// False, because the display scales images as encoded values. With linear light, high-contrast
/// detail would jump in brightness when zooming across a level. Change it only together with the
/// display scaling.
const bool kPyramidLinearLight = false;

/// For tests: overrides [kPyramidLinearLight] when not null. Part of the cache keys
/// (`CanonicalSource.identity`).
bool? debugPyramidLinear;

/// Whether levels are currently reduced in linear light.
bool get pyramidLinearNow => debugPyramidLinear ?? kPyramidLinearLight;

/// Reduces a level 2×2 to the next one (`core/pyramid_down.frag`).
///
/// [input] is the part [inRect] of the level [layer], by default all of it. Draws [outRect] of the
/// next level, by default all of it, for which [inRect] must contain all texels read. The next
/// level has ceil(W / 2) × ceil(H / 2) pixels, and pixel (i, j) averages [2i, 2i + 2) × [2j, 2j +
/// 2) inside the layer.
///
/// Whole and block-wise results are bit-identical: texels and dither depend only on the pixel index
/// in the layer (`dither.dart`). [linear] selects linear light or encoded values, by default
/// [pyramidLinearNow].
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
  assert(prev.left == 0 && prev.top == 0, 'the origin of a layer is (0, 0)');
  assert(input.height == inR.height);
  final next = TileRect(0, 0, (prev.width + 1) ~/ 2, (prev.height + 1) ~/ 2);
  final out = outRect ?? next;
  assert(next.contains(out), '$out is outside the next level $next');
  assert(
    inR.contains(TileRect(out.left * 2, out.top * 2, out.right * 2, out.bottom * 2).intersect(prev)),
    'input $inR does not contain the texels that $out reads',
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

/// Returns the level to reach by halving before scaling [width]×[height] to [toWidth]×[toHeight]:
/// the coarsest whose edges are both not smaller than the target.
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

/// Returns the part of [layer] needed to draw [out] when scaling it bilinearly to [size]: the four
/// neighbors and 1 extra pixel.
TileRect scaleLevelReads(TileRect out, {required TileRect layer, required TileRect size}) {
  int at(int i, int from, int to) => (pixelCenter(i) * from / to - pixelCenter(0)).floor();
  return TileRect(
    at(out.left, layer.width, size.width) - 1,
    at(out.top, layer.height, size.height) - 1,
    at(out.right - 1, layer.width, size.width) + 3,
    at(out.bottom - 1, layer.height, size.height) + 3,
  ).intersect(layer);
}

/// Scales [layer] bilinearly to [size] (`core/scale_level.frag`, both with origin (0, 0)) and draws
/// its part [out], by default all of it. [input] is the part [inRect] of [layer], by default all of
/// it, and must contain [scaleLevelReads]. Whole and block-wise results are bit-identical.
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
  assert(size.contains(rect), '$rect is outside $size');
  assert(inR.contains(scaleLevelReads(rect, layer: layer, size: size)), 'input $inR does not contain the pixels that $rect reads');
  final u = NamedUniforms.of(shaders, ShaderId.scaleLevel, wide: isWide(input, inR.width));
  u.vec4('uInRect', inR.left.toDouble(), inR.top.toDouble(), inR.width.toDouble(), inR.height.toDouble());
  u.vec4('uSizes', layer.width.toDouble(), layer.height.toDouble(), size.width.toDouble(), size.height.toDouble());
  u.sampler('uImage', input);
  u.debugExpectAll(shaderUniformNames[ShaderId.scaleLevel]!);
  return passToRect(u, rect);
}

/// Returns the size of level [m].
({int width, int height}) pyramidLevelSize(int width, int height, int m) {
  var w = width, h = height;
  for (var i = 0; i < m; i++) {
    w = (w + 1) ~/ 2;
    h = (h + 1) ~/ 2;
  }
  return (width: math.max(1, w), height: math.max(1, h));
}

/// Returns the finest level whose long edge is at most [maxEdge], or 0 for [maxEdge] ≤ 0.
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

/// For tests: whether calls with `blockLevel0` upload level 0 in blocks and assemble them. Null
/// follows the backend: in blocks when [detachIsFree].
@visibleForTesting
bool? debugBlockLevel0;

/// Returns level [m] of the full-size pixels [px]: uploads block by block, halves and assembles.
/// The caller disposes it.
///
/// [region] limits it to a pixel rectangle of the level. Only the matching source pixels are
/// uploaded, with a result bit-identical to that part of the whole level.
///
/// The result is detached, because it would otherwise keep all uploaded full-size textures in GPU
/// memory. Level 0 is uploaded directly and throws `TextureTooLarge` above the texture size limit.
/// With [blockLevel0], for the spot heal search, it is uploaded in blocks and assembled where
/// detaching is free ([detachIsFree]): a single large upload would block the UI thread, while
/// blocks allow yielding in between.
///
/// Between blocks it calls [checkCancelled], which throws to cancel, and [checkpoint], which waits
/// while a higher lane is active.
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
  assert(TileRect(0, 0, size.width, size.height).contains(out), '$out is outside level $m');
  if (px.wide) await shaders.loadWide();
  if (m <= 0 &&
      (!blockLevel0 || !(debugBlockLevel0 ?? detachIsFree) || (out.width <= block && out.height <= block))) {
    return px.upload(out);
  }
  assert(block % (1 << math.max(0, m)) == 0, 'the block edge must be a multiple of 2^$m so that 2×2 groups do not cross blocks');
  // Matching full-size rectangle. Its edges are multiples of 2^m or image edges, so each halved
  // block is a whole-pixel rectangle of [out].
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
