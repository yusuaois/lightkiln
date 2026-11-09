// 超清瓦片层的防抖回调不能用已经释放的层级图（S8 报告 B2）
//
// 瓦片层在 build 里起一个 100 ms 的防抖，回调里从当前层级图切瓦片。这 100 ms 内
// HiResRenderNotifier 可能因为参数 / 源图变化逐出全部层级（先从 state 拿掉，帧之后
// 释放）；逐出后的那次 build 层级为空、提前返回，不会重新起防抖，旧回调照常执行，
// 拿已释放的图 drawImageRect（PLK110 上：`Canvas.drawImageRect called with
// non-genuine Image`）。
//
// 真实的 HiResTileGridLayer；层级表用一个按 HiResRenderNotifier 的约定逐出 / 释放的
// 替身（不跑渲染）。

import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/state/providers.dart';
import 'package:e4pix/widgets/preview/hi_res_tile_grid_layer.dart';

const _display = Size(400, 300);

class _Source extends HiResSourceNotifier {
  static ui.Image? image;
  @override
  ui.Image? build() => image;
}

/// 层级表的替身：逐出、替换都与 HiResRenderNotifier 一样「先拿掉，帧之后释放」
class _Levels extends HiResRenderNotifier {
  static Map<int, ui.Image> initial = const {};
  @override
  HiResRenderState build() => HiResRenderState(levels: initial);

  void replace(Map<int, ui.Image> levels) {
    final old = state.levels.values.toList();
    state = HiResRenderState(levels: levels);
    SchedulerBinding.instance.addPostFrameCallback((_) {
      for (final img in old) {
        img.dispose();
      }
    });
  }
}

Future<ui.Image> _image(int w, int h) {
  final c = Completer<ui.Image>();
  ui.decodeImageFromPixels(
    Uint8List(w * h * 4)..fillRange(0, w * h * 4, 200),
    w,
    h,
    ui.PixelFormat.rgba8888,
    c.complete,
  );
  return c.future;
}

/// 瓦片层当前缓存的瓦片（painter 的 `tiles`）
Map<Object?, ui.Image> _tiles(WidgetTester tester) {
  final paint = tester.widget<CustomPaint>(
    find.descendant(
      of: find.byType(HiResTileGridLayer),
      matching: find.byType(CustomPaint),
    ),
  );
  return ((paint.painter as dynamic).tiles as Map).cast<Object?, ui.Image>();
}

void main() {
  late ProviderContainer c;
  late ui.Image source;

  Future<void> pumpLayer(WidgetTester tester) async {
    source = (await tester.runAsync(() => _image(1600, 1200)))!;
    _Source.image = source;
    final level = (await tester.runAsync(() => _image(800, 600)))!;
    _Levels.initial = {1: level};
    c = ProviderContainer(
      overrides: [
        hiResSourceProvider.overrideWith(_Source.new),
        hiResRenderProvider.overrideWith(_Levels.new),
        // 瓦片层按文档的输出尺寸切瓦片（没有文档时不画）
        renderDocumentProvider.overrideWith(
          (ref) => const EditDocument(source: SourceInfo(1600, 1200)),
        ),
      ],
    );
    c.read(zoomScaleProvider.notifier).set(2);
    c
        .read(viewportTransformProvider.notifier)
        .set(Matrix4.diagonal3Values(2, 2, 1));
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: c,
        child: const MaterialApp(
          home: Align(
            alignment: Alignment.topLeft,
            child: SizedBox(
              width: 400,
              height: 300,
              child: HiResTileGridLayer(
                displaySize: _display,
                viewportSize: _display,
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// 跑完 100 ms 防抖，再等瓦片的 toImage 完成
  Future<void> extract(WidgetTester tester) async {
    await tester.pump(const Duration(milliseconds: 150));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 200)),
    );
    await tester.pump();
  }

  _Levels levels() => c.read(hiResRenderProvider.notifier) as _Levels;

  tearDown(() {
    c.dispose();
    source.dispose();
  });

  testWidgets('正常：防抖之后从层级图切出可见瓦片', (tester) async {
    await pumpLayer(tester);
    await extract(tester);
    expect(tester.takeException(), isNull);
    expect(_tiles(tester), isNotEmpty);
  });

  testWidgets('防抖期间层级被逐出、图已释放：回调不再用它', (tester) async {
    await pumpLayer(tester);
    levels().replace(const {}); // 参数或源图变了：全部逐出
    await tester.pump(); // build（层级为空），帧之后释放旧图
    await extract(tester);
    expect(tester.takeException(), isNull);
    expect(
      find.descendant(
        of: find.byType(HiResTileGridLayer),
        matching: find.byType(CustomPaint),
      ),
      findsNothing,
      reason: '没有层级时不画',
    );
  });

  testWidgets('逐出之后新层级到了：从新图切瓦片', (tester) async {
    await pumpLayer(tester);
    levels().replace(const {});
    await tester.pump();
    final next = (await tester.runAsync(() => _image(800, 600)))!;
    levels().replace({1: next});
    await tester.pump();
    await extract(tester);
    expect(tester.takeException(), isNull);
    expect(_tiles(tester), isNotEmpty);
  });
}
