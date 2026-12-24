import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/geometry/vec.dart';
import '../../render/hi_res/hi_res_tiles.dart';
import '../../render/tiles/tile_id.dart';
import '../../state/providers.dart';

/// tile 覆盖层：把 [viewportRenderProvider] 里已渲染的 tile（比基层细的层）画在基层之上。
///
/// tile 由 `ViewportRenderNotifier` 按视口渲染。这里不持有图：只画状态里现有的 tile，状态换了就重画。
/// 逐出的 tile 先从状态里拿掉、帧之后才释放（`ViewportRenderNotifier` 的约定），所以画的总是没释放的图
class HiResTileGridLayer extends ConsumerWidget {
  final Size displaySize;
  const HiResTileGridLayer({super.key, required this.displaySize});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final tiles = ref.watch(viewportRenderProvider.select((s) => s.tiles));
    // 涂抹中的实时画面（阶段 7b）：这一笔改到的 tile 现在的整张图，画在原来那张的上面
    final live = ref.watch(viewportRenderProvider.select((s) => s.liveTiles));
    final src = ref.watch(hiResSourceProvider);
    final pixels = ref.watch(pixelZoomProvider);
    if (src == null || (tiles.isEmpty && live.isEmpty)) return const SizedBox.shrink();
    // tile 是按这份文档的输出几何摆的（几何一变 tile 就全部逐出，这里跟着重建）
    final doc = ref.read(debouncedDocumentProvider);
    if (doc == null) return const SizedBox.shrink();

    return SizedBox.expand(
      child: CustomPaint(
        painter: _HiResTilePainter(
          tiles: tiles,
          live: live,
          outputSize: doc.chain.outputSize,
          displaySize: displaySize,
          pixels: pixels,
        ),
      ),
    );
  }
}

/// 一次 paint 画完全部 tile：粗的层级先画、细的盖在上面；实时的（[live]）同样的画法、画在最后
class _HiResTilePainter extends CustomPainter {
  final Map<TileId, ui.Image> tiles;
  final Map<TileId, ui.Image> live;
  final Size2i outputSize;
  final Size displaySize;

  /// 见 [pixelZoomProvider]
  final bool pixels;

  const _HiResTilePainter({
    required this.tiles,
    required this.live,
    required this.outputSize,
    required this.displaySize,
    required this.pixels,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final full = Size(outputSize.width.toDouble(), outputSize.height.toDouble());
    final smooth = Paint()..filterQuality = FilterQuality.medium;
    // 不抗锯齿：相邻两张在不落在像素上的边界处各盖一部分的话，会透出下面的基层
    final nearest = Paint()
      ..filterQuality = FilterQuality.none
      ..isAntiAlias = false;
    final ids = tiles.keys.toList()..sort((a, b) => b.lod.compareTo(a.lod));
    final layers = <int, TileLayer>{};
    canvas.save();
    // 层的尺寸向上取整，最右 / 最下的 tile 可以略微伸出图像
    canvas.clipRect(Offset.zero & displaySize);
    void draw(TileId id, ui.Image img) {
      final layer = layers[id.lod] ??= TileLayer.output(outputSize, id.lod);
      canvas.drawImageRect(
        img,
        Offset.zero & Size(img.width.toDouble(), img.height.toDouble()),
        tileDisplayRect(layer: layer, id: id, fullOutSize: full, displaySize: displaySize),
        pixels && id.lod == 0 ? nearest : smooth,
      );
    }

    for (final id in ids) {
      // 这个 tile 有实时的图时只画实时的那一张（它盖满这个 tile）
      if (!live.containsKey(id)) draw(id, tiles[id]!);
    }
    for (final e in live.entries) {
      draw(e.key, e.value);
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant _HiResTilePainter old) =>
      !identical(old.tiles, tiles) ||
      !identical(old.live, live) ||
      old.outputSize != outputSize ||
      old.displaySize != displaySize ||
      old.pixels != pixels;
}
