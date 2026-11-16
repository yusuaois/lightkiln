import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/geometry/vec.dart';
import '../../render/hi_res/hi_res_tiles.dart';
import '../../render/tiles/tile_id.dart';
import '../../state/providers.dart';

/// 超清 tile 覆盖层：把 [hiResRenderProvider] 里已渲染的 tile 画在整图预览之上。
///
/// tile 由 `HiResRenderNotifier` 按视口渲染（阶段 6 子步骤 c；之前这里从整层的图里切瓦片）。
/// 这里不持有图：只画状态里现有的 tile，状态换了就重画。逐出的 tile 先从状态里拿掉、帧之后才释放
/// （`HiResRenderNotifier` 的约定），所以画的总是没释放的图
class HiResTileGridLayer extends ConsumerWidget {
  final Size displaySize;
  const HiResTileGridLayer({super.key, required this.displaySize});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final tiles = ref.watch(hiResRenderProvider).tiles;
    final src = ref.watch(hiResSourceProvider);
    final zoom = ref.watch(zoomScaleProvider);
    if (src == null || tiles.isEmpty || zoom < kHiResZoomThreshold) {
      return const SizedBox.shrink();
    }
    // tile 是按这份文档渲染的（文档一变 tile 就全部逐出，这里跟着重建）
    final doc = ref.read(debouncedDocumentProvider);
    if (doc == null) return const SizedBox.shrink();

    return SizedBox.expand(
      child: CustomPaint(
        painter: _HiResTilePainter(
          tiles: tiles,
          outputSize: doc.chain.outputSize,
          displaySize: displaySize,
        ),
      ),
    );
  }
}

/// 一次 paint 画完全部 tile：粗的层级先画、细的盖在上面
class _HiResTilePainter extends CustomPainter {
  final Map<TileId, ui.Image> tiles;
  final Size2i outputSize;
  final Size displaySize;

  const _HiResTilePainter({
    required this.tiles,
    required this.outputSize,
    required this.displaySize,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final full = Size(outputSize.width.toDouble(), outputSize.height.toDouble());
    final paint = Paint()..filterQuality = FilterQuality.medium;
    final ids = tiles.keys.toList()..sort((a, b) => b.lod.compareTo(a.lod));
    final layers = <int, TileLayer>{};
    canvas.save();
    // 层的尺寸向上取整，最右 / 最下的 tile 可以略微伸出图像
    canvas.clipRect(Offset.zero & displaySize);
    for (final id in ids) {
      final img = tiles[id]!;
      final layer = layers[id.lod] ??= TileLayer.output(outputSize, id.lod);
      canvas.drawImageRect(
        img,
        Offset.zero & Size(img.width.toDouble(), img.height.toDouble()),
        tileDisplayRect(layer: layer, id: id, fullOutSize: full, displaySize: displaySize),
        paint,
      );
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant _HiResTilePainter old) =>
      !identical(old.tiles, tiles) || old.outputSize != outputSize || old.displaySize != displaySize;
}
