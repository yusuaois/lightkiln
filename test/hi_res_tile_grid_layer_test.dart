// 超清 tile 层只画状态里现有的 tile，不碰已经逐出（释放）的图（S8 报告 B2 的回归）
//
// 以前 tile 层自己从整层的图里切瓦片，防抖回调里用到了已经释放的层级图（PLK110 上：
// `Canvas.drawImageRect called with non-genuine Image`）。阶段 6 子步骤 c 起 tile 由
// 预览区的调度（阶段 6 子步骤 h 起是 ViewportRenderNotifier）渲染，tile 层只画 [ViewportRenderState.tiles]；逐出时
// 先从状态里拿掉、帧之后才释放。
//
// 真实的 HiResTileGridLayer；tile 表用一个按 ViewportRenderNotifier 的约定逐出 / 释放的替身（不跑渲染）。

import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/render/tiles/tile_id.dart';
import 'package:e4pix/state/providers.dart';
import 'package:e4pix/widgets/preview/hi_res_tile_grid_layer.dart';

const _display = Size(400, 300);

class _Source extends HiResSourceNotifier {
  static ui.Image? image;
  @override
  ui.Image? build() => image;
}

/// tile 表的替身：逐出、替换都与 ViewportRenderNotifier 一样「先拿掉，帧之后释放」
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
    // 1600×1200 的输出在测试的 tile 尺寸下分成 4×3 个 tile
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
        // tile 层按文档的输出尺寸摆放 tile（没有文档时不画）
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

  /// tile 层画出来的像素（400×300，RGBA）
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

  testWidgets('正常：tile 画在它在输出里的位置（1600 px 宽的输出显示成 400 px，tile 400 px → 100 px）', (tester) async {
    await pumpLayer(tester);
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(painted, findsOneWidget);
    final px = await shot(tester);
    expect(alphaAt(px, 50, 50), 255, reason: 'tile (0, 0) 盖住显示的 [0, 100)²');
    expect(alphaAt(px, 150, 50), 0, reason: '右边那个 tile 还没有');
    expect(alphaAt(px, 50, 150), 0);
  });

  testWidgets('tile 被逐出、图已释放：不再画它', (tester) async {
    await pumpLayer(tester);
    tiles().replace(const {}); // 参数或源图变了：全部逐出
    await tester.pump(); // build（没有 tile），帧之后释放旧图
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(painted, findsNothing, reason: '没有 tile 时不画');
  });

  testWidgets('逐出之后新 tile 到了：画新的', (tester) async {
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
    expect(alphaAt(px, 150, 50), 255, reason: '新 tile (1, 0) 在 [100, 200) × [0, 100)');
    expect(alphaAt(px, 50, 50), 0, reason: '逐出的 tile 不再画');
  });
}
