// Pictures that cannot be rendered, come out blank or come late: the log says why, and with which edits.

import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/render/graph/v2/doc_executor.dart';
import 'package:lightkiln/state/providers.dart';
import 'package:lightkiln/utils/monotonic.dart';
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
  setUp(() => ViewportRenderNotifier.debugWarmup = false);
  tearDown(() => ViewportRenderNotifier.debugWarmup = true);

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

  test(
    'a preview that is finished long after an edit or a new source image: how long it took, and the edits',
    () async {
      final image = await _photo(128), next = await _photo(90);
      addTearDown(image.dispose);
      addTearDown(next.dispose);
      final h = await ViewportHarness.create(image: image, display: const Size(96, 64));
      addTearDown(h.dispose);
      DocRenderExecutor.debugStepDelay = () => Future<void>.delayed(const Duration(milliseconds: 10));
      addTearDown(() => DocRenderExecutor.debugStepDelay = null);
      // A millisecond counts as a second.
      final watch = Stopwatch()..start();
      debugMonotonicNow = () => watch.elapsed * 1000;
      addTearDown(() => debugMonotonicNow = null);
      for (final change in [() => h.setDoc(_exposed(0.5)), () => h.setImage(next)]) {
        final lines = await logLines(() async {
          change();
          await h.quiet();
        });
        expect(lines.where((line) => line.startsWith('[ViewportRender]')), [
          matches(
            RegExp(
              r'^\[ViewportRender\] the picture was finished \d+\.\d s after the last change, edits: exposure 0\.50$',
            ),
          ),
        ]);
      }
    },
  );

  test('an edit while the main preview is hidden, as in the crop editor, is not late when the preview returns', () async {
    final image = await _photo(128);
    addTearDown(image.dispose);
    final h = await ViewportHarness.create(image: image, display: const Size(96, 64));
    addTearDown(h.dispose);
    final watch = Stopwatch()..start();
    var waited = Duration.zero;
    debugMonotonicNow = () => watch.elapsed + waited;
    addTearDown(() => debugMonotonicNow = null);
    h.setDoc(_exposed(0));
    await h.quiet();

    /// The seconds in the line about a late picture, 0 without one. They include the time that the test itself needs.
    Future<double> secondsLate(double exposure, {Duration render = Duration.zero}) async {
      final lines = await logLines(() async {
        h.notifier.detachBase();
        h.setDoc(_exposed(exposure));
        await h.quiet();
        waited += const Duration(seconds: 1000);
        h.notifier.attachBase();
        waited += render;
        await h.quiet();
      });
      expect(h.state.baseDoc?.develop.exposure, exposure);
      final late = RegExp(r'the picture was finished ([\d.]+) s after the last change').firstMatch(lines.join('\n'));
      return double.parse(late?[1] ?? '0');
    }

    expect(await secondsLate(0.5), lessThan(1000));
    expect(await secondsLate(1, render: const Duration(seconds: 3000)), inInclusiveRange(3000, 3999));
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
