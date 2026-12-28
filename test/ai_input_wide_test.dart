// The picture that is sent with an AI request is the photo as the preview shows it, also for a wide-range photo, whose
// full-size pixels are attached to the image of the UI.

import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/render/graph/shader_registry.dart';
import 'package:lightkiln/render/source_pixels.dart';
import 'package:lightkiln/services/ai/ai_input_renderer.dart';

import 'helpers/render_helpers.dart';
import 'helpers/wide_samples.dart';

const _w = 96, _h = 64;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late ShaderRegistry shaders;
  late Directory dir;

  setUpAll(() async => shaders = await loadShaderRegistry());
  setUp(() {
    dir = Directory.systemTemp.createTempSync('ai_input_');
    const paths = MethodChannel('plugins.flutter.io/path_provider');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(paths, (_) async => dir.path);
    addTearDown(() {
      messenger.setMockMethodCallHandler(paths, null);
      dir.deleteSync(recursive: true);
    });
  });

  for (final (name, source) in [
    ('edits made on the wide-range photo', wideSourceOf(_w, _h)),
    ('edits made on a standard photo of the same size', const SourceInfo(_w, _h)),
  ]) {
    test('wide-range photo, $name: areas brighter than white show detail when exposure is lowered', () async {
      final image = await wideShown(
        shaders,
        wideBytes(_w, _h, (x, y) => x < _w ~/ 2 ? (2, 2, 2) : (1.3, 1.3, 1.3)),
        _w,
        _h,
      );
      addTearDown(() {
        SourcePixels.of(image)?.release();
        image.dispose();
      });
      final doc = EditDocument.original(source);
      final path = await AIInputRenderer.renderToTempFile(
        shaders,
        sourceImage: image,
        params: doc.copyWith(develop: doc.develop.copyWith(exposure: -2.5)),
      );
      final sent = img.decodeJpg(File(path).readAsBytesSync())!;
      final left = sent.getPixel(_w ~/ 4, _h ~/ 2).g, right = sent.getPixel(_w * 3 ~/ 4, _h ~/ 2).g;
      expect(left, greaterThan(right + 40));
    });
  }
}
