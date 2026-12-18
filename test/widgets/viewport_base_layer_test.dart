// ViewportBaseLayer 的挂上 / 卸下要成对（阶段 6 审查的收尾，第 14 项 a）
//
// 这个 widget 告诉 ViewportRenderNotifier「主预览在画面上」：initState 里挂上（build 期间不能改 provider，挪到
// 微任务里），dispose 时卸下。它在挂上的微任务执行之前就被卸载时（同一帧里建了又拆），微任务发现已经卸载、
// 不挂；原来 dispose 仍然卸一次——卸掉的是别的 ViewportBaseLayer 挂的那一次，主预览在画面上却不再画基层。
//
// 还没有整图时不放会动的东西（有一处在动就每帧重画整个界面），整图来了画它。

import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/state/providers.dart';
import 'package:e4pix/widgets/preview/viewport_base_layer.dart';

class _Counting extends ViewportRenderNotifier {
  int attached = 0, detached = 0;

  @override
  ViewportRenderState build() => const ViewportRenderState();

  @override
  void attachBase() => attached++;

  @override
  void detachBase() => detached++;

  void show(ui.Image? base) => state = ViewportRenderState(base: base);
}

void main() {
  late _Counting n;

  Widget host(bool show) => ProviderScope(
    overrides: [viewportRenderProvider.overrideWith(() => n = _Counting())],
    child: MaterialApp(home: show ? const ViewportBaseLayer() : const SizedBox.shrink()),
  );

  testWidgets('平常：挂一次、卸一次', (tester) async {
    await tester.pumpWidget(host(true));
    await tester.pump();
    expect((n.attached, n.detached), (1, 0));
    await tester.pumpWidget(host(false));
    await tester.pump();
    expect((n.attached, n.detached), (1, 1));
  });

  testWidgets('挂上的微任务还没执行就被卸载：不挂，也不卸', (tester) async {
    // 两帧连着走、中间不让微任务执行：第一帧建出 ViewportBaseLayer（挂上排在微任务里），第二帧把它拆掉
    final binding = tester.binding;
    binding.attachRootWidget(binding.wrapWithDefaultView(host(true)));
    binding.handleBeginFrame(null);
    binding.handleDrawFrame();
    binding.attachRootWidget(binding.wrapWithDefaultView(host(false)));
    binding.handleBeginFrame(null);
    binding.handleDrawFrame();
    await tester.pump();
    await tester.pump();
    expect(n.attached, 0, reason: '已经卸载了：不挂');
    expect(n.detached, 0, reason: '没有挂过：不能卸（卸掉的会是别人挂的那一次）');
  });

  testWidgets('没有整图时留空、不放进度条；整图来了画它', (tester) async {
    await tester.pumpWidget(host(true));
    await tester.pump();
    expect(find.byWidgetPredicate((w) => w is ProgressIndicator), findsNothing);
    expect(find.byType(RawImage), findsNothing);

    final rec = ui.PictureRecorder();
    Canvas(rec).drawRect(const Rect.fromLTWH(0, 0, 4, 4), Paint()..color = Colors.white);
    final pic = rec.endRecording();
    final img = pic.toImageSync(4, 4);
    pic.dispose();
    n.show(img);
    await tester.pump();
    expect(tester.widget<RawImage>(find.byType(RawImage)).image, same(img));

    await tester.pumpWidget(host(false));
    await tester.pump();
    img.dispose();
  });
}
