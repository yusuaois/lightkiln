// Attaching and detaching of ViewportBaseLayer come in pairs.
//
// This widget tells ViewportRenderNotifier that the main preview is on screen. It attaches in
// initState, through a microtask because providers must not change during a build, and detaches in
// dispose. When it is unmounted before that microtask runs (built and removed in the same frame),
// the microtask finds it unmounted and does not attach. Dispose must not detach then: it would undo
// the attach of another ViewportBaseLayer, and the main preview would be on screen without its base
// layer being drawn.
//
// Without a whole image it shows nothing that moves, since any animation repaints the whole UI in
// every frame. It draws the whole image once there is one.

import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/state/providers.dart';
import 'package:lightkiln/widgets/preview/viewport_base_layer.dart';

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

  testWidgets('normally: attaches once and detaches once', (tester) async {
    await tester.pumpWidget(host(true));
    await tester.pump();
    expect((n.attached, n.detached), (1, 0));
    await tester.pumpWidget(host(false));
    await tester.pump();
    expect((n.attached, n.detached), (1, 1));
  });

  testWidgets('unmounted before the attaching microtask runs: neither attaches nor detaches', (tester) async {
    // Two frames in a row without running microtasks between them: the first builds
    // ViewportBaseLayer, whose attach waits in a microtask, and the second removes it.
    final binding = tester.binding;
    binding.attachRootWidget(binding.wrapWithDefaultView(host(true)));
    binding.handleBeginFrame(null);
    binding.handleDrawFrame();
    binding.attachRootWidget(binding.wrapWithDefaultView(host(false)));
    binding.handleBeginFrame(null);
    binding.handleDrawFrame();
    await tester.pump();
    await tester.pump();
    expect(n.attached, 0, reason: 'unmounted: does not attach');
    expect(n.detached, 0, reason: 'never attached: must not detach (it would undo the attach of another one)');
  });

  testWidgets('empty without a whole image, with no progress indicator; draws the whole image once there is one', (tester) async {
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
