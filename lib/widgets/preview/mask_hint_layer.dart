import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/geometry/vec.dart';
import '../../render/hi_res/hi_res_tiles.dart';
import '../../render/tiles/tile_id.dart';
import '../../state/providers.dart';
import '../develop/sections/local/mask_tint.dart';

/// 蒙版提示（红色半透明，[kMaskTintFilter]）：把 [viewportRenderProvider] 里的蒙版提示画在 tile 之上、笔迹之下（7d：
/// 蒙版提示由视口渲染，原来是局部调整的 overlay 自己画的整图）。
///
/// 整图那一张（`maskBase`，涂抹中是 `liveMask`）铺满画面，tile（`maskTiles`，涂抹中这一笔改到的换成 `liveMaskTiles`）
/// 盖在上面。蒙版提示是半透明的：**每个像素只由一张图画**——细的 tile 先画，粗的 tile、整图都裁掉已经画过的地方，
/// 两张重叠的话那里的红色会加深一层（换层的那一批到齐之前两层的 tile 会同时在）。裁剪和贴图都不抗锯齿：相邻的
/// tile 在不落在像素上的边界处各盖一部分的话，那一圈像素的透明度叠不满，会出现一道浅色的缝。
///
/// 这里不持有图：只画状态里现有的，状态换了就重画（图的释放由 `ViewportRenderNotifier` 管，帧之后才释放）
class MaskHintLayer extends ConsumerWidget {
  final Size displaySize;
  const MaskHintLayer({super.key, required this.displaySize});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final s = ref.watch(
      viewportRenderProvider.select((s) => (s.maskLocal, s.maskBase, s.maskTiles, s.liveMask, s.liveMaskTiles)),
    );
    final (local, base, tiles, liveBase, liveTiles) = s;
    if (local == null || (base == null && tiles.isEmpty && liveBase == null && liveTiles.isEmpty)) {
      return const SizedBox.shrink();
    }
    final doc = ref.read(debouncedDocumentProvider);
    if (doc == null) return const SizedBox.shrink();
    return IgnorePointer(
      child: SizedBox.expand(
        child: CustomPaint(
          painter: MaskHintPainter(
            base: liveBase ?? base,
            tiles: {...tiles, ...liveTiles},
            outputSize: doc.chain.outputSize,
            displaySize: displaySize,
            pixels: ref.watch(pixelZoomProvider),
          ),
        ),
      ),
    );
  }
}

/// [MaskHintLayer] 的画法（公开给测试）
class MaskHintPainter extends CustomPainter {
  final ui.Image? base;
  final Map<TileId, ui.Image> tiles;
  final Size2i outputSize;
  final Size displaySize;

  /// 见 [pixelZoomProvider]
  final bool pixels;

  const MaskHintPainter({
    required this.base,
    required this.tiles,
    required this.outputSize,
    required this.displaySize,
    this.pixels = false,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final full = Size(outputSize.width.toDouble(), outputSize.height.toDouble());
    Paint tint(FilterQuality q) => Paint()
      ..filterQuality = q
      ..colorFilter = kMaskTintFilter
      ..isAntiAlias = false;
    final smooth = tint(FilterQuality.low), nearest = tint(FilterQuality.none);
    // 细的先画（LOD 小的在前）：粗的一层、整图都要裁掉已经画过的地方
    final ids = tiles.keys.toList()..sort((a, b) => a.lod.compareTo(b.lod));
    final layers = <int, TileLayer>{};
    final drawn = <Rect>[];
    canvas.save();
    canvas.clipRect(Offset.zero & displaySize, doAntiAlias: false);
    void outsideDrawn() {
      for (final r in drawn) {
        canvas.clipRect(r, clipOp: ui.ClipOp.difference, doAntiAlias: false);
      }
    }

    for (final id in ids) {
      final img = tiles[id]!;
      final layer = layers[id.lod] ??= TileLayer.output(outputSize, id.lod);
      final dst = tileDisplayRect(layer: layer, id: id, fullOutSize: full, displaySize: displaySize);
      canvas.save();
      outsideDrawn();
      canvas.drawImageRect(img, Offset.zero & Size(img.width.toDouble(), img.height.toDouble()), dst, pixels && id.lod == 0 ? nearest : smooth);
      canvas.restore();
      drawn.add(dst);
    }
    final b = base;
    if (b != null) {
      canvas.save();
      outsideDrawn();
      final l0 = b.width == outputSize.width && b.height == outputSize.height;
      canvas.drawImageRect(
        b,
        Offset.zero & Size(b.width.toDouble(), b.height.toDouble()),
        Offset.zero & displaySize,
        pixels && l0 ? nearest : smooth,
      );
      canvas.restore();
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant MaskHintPainter old) =>
      !identical(old.base, base) ||
      !_sameTiles(old.tiles, tiles) ||
      old.outputSize != outputSize ||
      old.displaySize != displaySize ||
      old.pixels != pixels;

  static bool _sameTiles(Map<TileId, ui.Image> a, Map<TileId, ui.Image> b) {
    if (a.length != b.length) return false;
    for (final e in a.entries) {
      if (!identical(b[e.key], e.value)) return false;
    }
    return true;
  }
}
