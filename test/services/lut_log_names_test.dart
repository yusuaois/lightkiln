// LUT names are chosen by the user. Every log line that mentions one includes the file extension,
// so that the problem report can recognize and remove it.
import 'dart:io';
import 'dart:ui' as ui;

import 'package:lightkiln/render/cache/lut_texture_cache.dart';
import 'package:lightkiln/render/graph/shader_registry.dart';
import 'package:lightkiln/render/thumbnail_renderer.dart';
import 'package:lightkiln/services/feedback/log_redactor.dart';
import 'package:lightkiln/services/lut/lut_library.dart';
import 'package:lightkiln/state/providers.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show MethodChannel;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

/// The open photo.
class _Photo extends ImageNotifier {
  _Photo(this.image);
  final ui.Image image;

  @override
  Future<DecodedImageState?> build() async => DecodedImageState(
    path: 'a.jpg',
    uiImage: image,
    width: image.width,
    height: image.height,
    bitsPerChannel: 8,
    decodeTime: Duration.zero,
    convertTime: Duration.zero,
  );
}

class _NoEdits extends DocumentNotifier {
  @override
  DocumentState build() => const DocumentState();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late List<String> lines;
  late DebugPrintCallback print;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('lightkiln_lut_log_');
    lines = [];
    print = debugPrint;
    debugPrint = (message, {wrapWidth}) => lines.add(message ?? '');
  });

  tearDown(() async {
    debugPrint = print;
    await dir.delete(recursive: true);
  });

  void expectNoName() {
    expect(lines, hasLength(1));
    expect(lines.single, contains('Client Wang'));
    expect(LogRedactor().apply(lines.single), isNot(contains('Wang')));
  }

  for (final ext in ['cube', 'vlt']) {
    test('deleting a .$ext', () async {
      final file = File(p.join(dir.path, 'Client Wang warm.$ext'))..writeAsStringSync('x');
      await LutLibrary.delete(LutEntry(filePath: file.path, name: 'Client Wang warm', ext: ext));
      expectNoName();
    });

    test('an unreadable .$ext', () async {
      const channel = MethodChannel('plugins.flutter.io/path_provider');
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (_) async => dir.path);
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      File(p.join(dir.path, 'luts', 'Client Wang warm.$ext'))
        ..createSync(recursive: true)
        ..writeAsStringSync('not a LUT');

      expect(await LutTextureCache.instance.load('Client Wang warm'), isNull);
      expectNoName();
    });
  }

  test('a thumbnail of a .cube that cannot be drawn', () async {
    const channel = MethodChannel('plugins.flutter.io/path_provider');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (_) async => dir.path);
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final file = File(p.join(dir.path, 'luts', 'Client Wang warm.cube'))
      ..createSync(recursive: true)
      ..writeAsStringSync(['LUT_3D_SIZE 2', for (var i = 0; i < 8; i++) '${i & 1} ${i >> 1 & 1} ${i >> 2}'].join('\n'));
    addTearDown(LutTextureCache.instance.clear);
    final image = await createTestImage(width: 8, height: 8);
    addTearDown(image.dispose);
    // Without any shader nothing can be drawn. The container is not disposed: ThumbnailRenderer reads state in
    // onDispose, which Riverpod forbids in debug mode.
    final container = ProviderContainer(
      overrides: [
        imageNotifierProvider.overrideWith(() => _Photo(image)),
        documentProvider.overrideWith(_NoEdits.new),
        shaderRegistryProvider.overrideWith((ref) async => ShaderRegistry.of(const {})),
      ],
    );
    await container.read(imageNotifierProvider.future);
    await container.read(shaderRegistryProvider.future);
    container
        .read(thumbnailRendererProvider.notifier)
        .requestWithLut(LutEntry(filePath: file.path, name: 'Client Wang warm', ext: 'cube'));
    for (var i = 0; i < 300 && lines.isEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(lines.single, startsWith('[Thumbnail] '));
    expectNoName();
  });

  test('a LUT that is not installed: once, without its name', () async {
    const channel = MethodChannel('plugins.flutter.io/path_provider');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (_) async => dir.path);
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    for (var i = 0; i < 2; i++) {
      expect(await LutTextureCache.instance.load('Client Wang cold'), isNull);
    }
    expect(lines, ['[LutTextureCache] a LUT that the edits use is not installed']);
  });

  test('the line about an import: the name of a .vlt is removed too', () {
    final out = LogRedactor().apply('[LutLibrary] Imported: "Client Wang warm.vlt" -> "Client Wang warm_1.vlt"');
    expect(out, '[LutLibrary] Imported: "<file 1>.vlt" -> "<file 2>.vlt"');
  });
}
