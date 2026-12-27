// The tile layer draws only the tiles that are in the state now, never an evicted and disposed
// image. ViewportRenderNotifier renders the tiles and evicts them by taking them out of the state
// first and disposing them after the frame. The layer draws [ViewportRenderState.tiles].
//
// Uses the real HiResTileGridLayer with a stand-in for the tile map that follows the same rule and
// renders nothing.

import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/render/tiles/tile_id.dart';
import 'package:lightkiln/state/providers.dart';
import 'package:lightkiln/widgets/preview/hi_res_tile_grid_layer.dart';

const _display = Size(400, 300);

class _Source extends HiResSourceNotifier {
  static ui.Image? image;
  @override
  ui.Image? build() => image;
}

/// Stand-in for the tile map. Evicts and replaces like ViewportRenderNotifier: out of the state
/// first, disposed after the frame.
class _Tiles extends ViewportRenderNotifier {
  static Map<TileId, ui.Image> initial = const {};
  @override
  ViewportRenderState build() => ViewportRenderState(tiles: initial, complete: true);

  void replace(Map<TileId, ui.Image> tiles) {
    final old = state.tiles.values.toList();
    state = ViewportRenderState(tiles: tiles, complete: true);
    SchedulerBinding.instance.addPostFrameCallback((_) {
      for (final img in old) {
        img.dispose();
      }
    });
  }
}

Future<ui.Image> _image(int w, int h, int value) {
  final c = Completer<ui.Image>();
  ui.decodeImageFromPixels(
    Uint8List(w * h * 4)..fillRange(0, w * h * 4, value),
    w,
    h,
    ui.PixelFormat.rgba8888,
    c.complete,
  );
  return c.future;
}

const _t00 = TileId(TileSpace.output, 0, 0, 0);
const _t10 = TileId(TileSpace.output, 0, 1, 0);

void main() {
  late ProviderContainer c;
  late ui.Image source;
  final layerKey = GlobalKey();

  Future<void> pumpLayer(WidgetTester tester) async {
    // A 1600×1200 output has 4×3 tiles of the test size.
    TileLayer.debugTileEdge = 400;
    TileLayer.debugSingleTileMaxEdge = 512;
    addTearDown(() {
      TileLayer.debugTileEdge = null;
      TileLayer.debugSingleTileMaxEdge = null;
    });
    source = (await tester.runAsync(() => _image(16, 12, 255)))!;
    _Source.image = source;
    _Tiles.initial = {
      _t00: (await tester.runAsync(() => _image(400, 400, 255)))!,
    };
    c = ProviderContainer(
      overrides: [
        hiResSourceProvider.overrideWith(_Source.new),
        viewportRenderProvider.overrideWith(_Tiles.new),
        // The tile layer places tiles by the output size of the document. Without a document it
        // draws nothing.
        renderDocumentProvider.overrideWith(
          (ref) => const EditDocument(source: SourceInfo(1600, 1200)),
        ),
      ],
    );
    c.read(zoomScaleProvider.notifier).set(2);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: c,
        child: MaterialApp(
          home: Align(
            alignment: Alignment.topLeft,
            child: RepaintBoundary(
              key: layerKey,
              child: const SizedBox(
                width: 400,
                height: 300,
                child: HiResTileGridLayer(displaySize: _display),
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// Pixels drawn by the tile layer (400×300, RGBA).
  Future<Uint8List> shot(WidgetTester tester) async {
    final boundary = tester.renderObject<RenderRepaintBoundary>(find.byKey(layerKey));
    final bytes = await tester.runAsync(() async {
      final img = await boundary.toImage();
      final bd = await img.toByteData(format: ui.ImageByteFormat.rawRgba);
      img.dispose();
      return bd!.buffer.asUint8List();
    });
    return bytes!;
  }

  int alphaAt(Uint8List px, int x, int y) => px[(y * 400 + x) * 4 + 3];

  _Tiles tiles() => c.read(viewportRenderProvider.notifier) as _Tiles;

  final painted = find.descendant(
    of: find.byType(HiResTileGridLayer),
    matching: find.byType(CustomPaint),
  );

  tearDown(() {
    c.dispose();
    source.dispose();
  });

  testWidgets('a tile is drawn at its place in the output (1600 px shown as 400 px, so a tile of 400 px covers 100 px)', (tester) async {
    await pumpLayer(tester);
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(painted, findsOneWidget);
    final px = await shot(tester);
    expect(alphaAt(px, 50, 50), 255, reason: 'tile (0, 0) covers [0, 100)² on screen');
    expect(alphaAt(px, 150, 50), 0, reason: 'the tile to the right is not there yet');
    expect(alphaAt(px, 50, 150), 0);
  });

  testWidgets('an evicted and disposed tile is not drawn', (tester) async {
    await pumpLayer(tester);
    tiles().replace(const {}); // Parameters or source changed: all evicted.
    await tester.pump(); // Build without tiles, then dispose the old images after the frame.
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(painted, findsNothing, reason: 'draws nothing without tiles');
  });

  testWidgets('a new tile that arrives after an eviction is drawn', (tester) async {
    await pumpLayer(tester);
    tiles().replace(const {});
    await tester.pump();
    final next = (await tester.runAsync(() => _image(400, 400, 255)))!;
    tiles().replace({_t10: next});
    await tester.pump();
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(painted, findsOneWidget);
    final px = await shot(tester);
    expect(alphaAt(px, 150, 50), 255, reason: 'new tile (1, 0) at [100, 200) × [0, 100)');
    expect(alphaAt(px, 50, 50), 0, reason: 'the evicted tile is no longer drawn');
  });
}
