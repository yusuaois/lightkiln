import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/geometry/vec.dart';
import '../../render/hi_res/hi_res_tiles.dart';
import '../../render/tiles/tile_id.dart';
import '../../state/providers.dart';

/// Tile layer: draws the rendered tiles of [viewportRenderProvider], which are finer than the base,
/// on top of the base.
///
/// `ViewportRenderNotifier` renders the tiles. This layer owns no images and only draws what is in
/// the state: evicted tiles leave the state first and are disposed after the frame, so it never
/// draws a disposed image.
class HiResTileGridLayer extends ConsumerWidget {
  final Size displaySize;
  const HiResTileGridLayer({super.key, required this.displaySize});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final tiles = ref.watch(viewportRenderProvider.select((s) => s.tiles));
    // Live picture during a stroke: complete images of the tiles that the stroke has changed, drawn
    // over the old ones.
    final live = ref.watch(viewportRenderProvider.select((s) => s.liveTiles));
    final src = ref.watch(hiResSourceProvider);
    final pixels = ref.watch(pixelZoomProvider);
    if (src == null || (tiles.isEmpty && live.isEmpty)) return const SizedBox.shrink();
    // Tiles are placed by the output geometry of this document. A change of geometry evicts all
    // tiles and rebuilds this.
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

/// Paints all tiles at once, coarse levels first and finer ones over them, then those of [live] in
/// the same way.
class _HiResTilePainter extends CustomPainter {
  final Map<TileId, ui.Image> tiles;
  final Map<TileId, ui.Image> live;
  final Size2i outputSize;
  final Size displaySize;

  /// See [pixelZoomProvider].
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
    // No antialiasing: where a boundary is not on a pixel, two neighbors would each cover a part
    // and let the base show through.
    final nearest = Paint()
      ..filterQuality = FilterQuality.none
      ..isAntiAlias = false;
    final ids = tiles.keys.toList()..sort((a, b) => b.lod.compareTo(a.lod));
    final layers = <int, TileLayer>{};
    canvas.save();
    // Level sizes are rounded up, so the last tiles on the right and bottom may extend a little
    // beyond the image.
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
      // A live image covers its whole tile, so the old one need not be drawn.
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
