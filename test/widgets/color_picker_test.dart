// Color readout: when the photo changes during a computation, it computes once more, so the readout
// is that of the final state.
import 'dart:ui' as ui;

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/render/graph/shader_registry.dart';
import 'package:lightkiln/state/providers.dart';
import 'package:lightkiln/widgets/preview/color_picker_overlay.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/render_helpers.dart';

void main() {
  testWidgets('fast drag: the readout follows to the end', (tester) async {
    late ShaderRegistry shaders;
    late ui.Image photo;
    await tester.runAsync(() async {
      shaders = await loadShaderRegistry();
      final recorder = ui.PictureRecorder();
      Canvas(recorder).drawPaint(Paint()..color = const Color(0xFF404040));
      photo = await recorder.endRecording().toImage(60, 40);
    });
    addTearDown(photo.dispose);
    final c = ProviderContainer();
    addTearDown(c.dispose);
    c.listen(pickedColorProvider, (_, _) {});

    Future<void> show(double exposure) => tester.pumpWidget(
      UncontrolledProviderScope(
        container: c,
        child: MaterialApp(
          home: Center(
            child: SizedBox(
              width: 60,
              height: 40,
              child: ColorPickerOverlay(
                shaders: shaders,
                sourceImage: photo,
                params: EditDocument(source: const SourceInfo(60, 40), develop: DevelopParams(exposure: exposure)),
                displaySize: const Size(60, 40),
              ),
            ),
          ),
        ),
      ),
    );
    Future<int> red() async {
      for (var i = 0; i < 20; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
        await tester.pump();
      }
      return c.read(pickedColorProvider)!.r;
    }

    await show(0);
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer();
    addTearDown(mouse.removePointer);
    await mouse.moveTo(tester.getCenter(find.byType(ColorPickerOverlay)));
    final dark = await red();
    for (final exposure in [0.5, 1.0, 2.0]) {
      await show(exposure);
    }
    final fast = await red();
    await show(2.0);
    expect(fast, await red());
    expect(fast, greaterThan(dark + 50));
    await tester.pumpWidget(const SizedBox());
  });
}
