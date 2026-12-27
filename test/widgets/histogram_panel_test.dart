// The live histogram. A photo that cannot be opened has none, although the image provider then
// still has the previous photo as its value.

import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/render/graph/shader_registry.dart';
import 'package:lightkiln/state/providers.dart';
import 'package:lightkiln/widgets/develop/histogram_panel.dart';

import '../helpers/render_helpers.dart';

class _Photo extends ImageNotifier {
  @override
  Future<DecodedImageState?> build() async => null;

  void fail() => state = AsyncError(Exception('Invalid image data'), StackTrace.empty);
}

void main() {
  testWidgets('a photo that cannot be opened: the histogram is empty', (tester) async {
    late ShaderRegistry shaders;
    late ui.Image image;
    await tester.runAsync(() async {
      shaders = await loadShaderRegistry();
      final done = Completer<ui.Image>();
      ui.decodeImageFromPixels(Uint8List(16 * 16 * 4)..fillRange(0, 16 * 16 * 4, 200), 16, 16, ui.PixelFormat.rgba8888, done.complete);
      image = await done.future;
    });
    addTearDown(image.dispose);
    var computed = false;
    LiveHistogramPanel.debugOnComputed = (_) => computed = true;
    addTearDown(() => LiveHistogramPanel.debugOnComputed = null);
    final photo = _Photo();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [imageNotifierProvider.overrideWith(() => photo)],
        child: MaterialApp(
          home: LiveHistogramPanel(
            shaders: shaders,
            sourceImage: image,
            params: const EditDocument(source: SourceInfo(16, 16)),
          ),
        ),
      ),
    );
    for (var i = 0; i < 300 && !computed; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump(const Duration(milliseconds: 20));
    }
    await tester.pump();
    int pixels() {
      final paint = find.descendant(of: find.byType(LiveHistogramPanel), matching: find.byType(CustomPaint));
      final dynamic painter = tester.widget<CustomPaint>(paint.first).painter;
      return (painter.h as Histogram).totalPixels;
    }

    expect(pixels(), greaterThan(0));
    photo.fail();
    await tester.pump();
    expect(pixels(), 0);
  });
}
