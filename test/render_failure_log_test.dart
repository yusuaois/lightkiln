// Pictures that cannot be rendered, or come out blank: the log says why, and with which edits.

import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/render/graph/v2/doc_executor.dart';
import 'package:lightkiln/widgets/develop/histogram_panel.dart';

import 'helpers/log_lines.dart';
import 'helpers/render_helpers.dart';
import 'helpers/viewport_harness.dart';

const _w = 96, _h = 64;

Future<ui.Image> _photo(int gray) {
  final pixels = Uint8List(_w * _h * 4)..fillRange(0, _w * _h * 4, gray);
  for (var i = 3; i < pixels.length; i += 4) {
    pixels[i] = 255;
  }
  final done = Completer<ui.Image>();
  ui.decodeImageFromPixels(pixels, _w, _h, ui.PixelFormat.rgba8888, done.complete);
  return done.future;
}

EditDocument _exposed(double exposure) => EditDocument(
  source: const SourceInfo(_w, _h),
  develop: DevelopParams(exposure: exposure),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('a preview that fails: the error, the edits and the stack trace in one entry', () async {
    final image = await _photo(128);
    addTearDown(image.dispose);
    final h = await ViewportHarness.create(image: image, display: const Size(96, 64));
    addTearDown(h.dispose);
    DocRenderExecutor.debugStepDelay = () => throw StateError('lost device');
    addTearDown(() => DocRenderExecutor.debugStepDelay = null);
    final lines = await logLines(() async {
      h.setDoc(_exposed(0.5));
      await h.quiet();
    });
    expect(
      lines,
      contains(
        matches(
          RegExp(
            r'^\[ViewportRender\] (base failed, keeping last frame|tiles failed): Bad state: lost device\n'
            r'edits: exposure 0\.50\n'
            r'#0 .*doc_executor\.dart',
            dotAll: true,
          ),
        ),
      ),
    );
  });

  testWidgets('a picture that becomes completely black or white is logged with the edits', (tester) async {
    final shaders = (await tester.runAsync(loadShaderRegistry))!;
    final gray = (await tester.runAsync(() => _photo(100)))!, dark = (await tester.runAsync(() => _photo(2)))!;
    addTearDown(gray.dispose);
    addTearDown(dark.dispose);
    addTearDown(() => LiveHistogramPanel.debugOnComputed = null);
    final lines = await logLines(() async {
      double? shown;
      LiveHistogramPanel.debugOnComputed = (doc) => shown = doc.develop.exposure;
      for (final (image, exposure) in [(gray, 0.0), (dark, -5.0), (dark, -5.5), (gray, 1.0), (gray, 5.0)]) {
        await tester.pumpWidget(
          ProviderScope(
            child: MaterialApp(
              home: LiveHistogramPanel(shaders: shaders, sourceImage: image, params: _exposed(exposure)),
            ),
          ),
        );
        for (var i = 0; shown != exposure && i < 400; i++) {
          await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
          await tester.pump(const Duration(milliseconds: 60));
        }
      }
    });
    expect(lines.where((line) => line.startsWith('[Histogram]')), [
      '[Histogram] the whole picture is black, edits: exposure -5.00',
      '[Histogram] the whole picture is white, edits: exposure 5.00',
    ]);
  });
}
