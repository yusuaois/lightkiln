// Opening, thumbnail and export of a wide-range photo (`SourceInfo.wide`), with a fake native
// decoder.
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/native/raw_bridge.dart';
import 'package:lightkiln/native/raw_merge.dart';
import 'package:lightkiln/render/cache/decoded_image_cache.dart';
import 'package:lightkiln/render/export/exporter.dart';
import 'package:lightkiln/render/graph/v2/doc_executor.dart';
import 'package:lightkiln/render/graph/v2/doc_purposes.dart';
import 'package:lightkiln/render/source_pixels.dart';
import 'package:lightkiln/services/hdr/hdr_merge_job.dart';
import 'package:lightkiln/services/image/raw_full_decode.dart';
import 'package:lightkiln/services/image/source_probe.dart';
import 'package:lightkiln/state/providers.dart';

import 'helpers/render_helpers.dart';
import 'helpers/wide_samples.dart';

const int _w = 96, _h = 64;

/// Horizontal ramp from black to 4 times white.
Uint8List _ramp() => wideBytes(_w, _h, (x, y) {
  final v = x / (_w - 1) * 1.8;
  return (v, v, v);
});

/// The edits name another decoder with the same size and orientation.
const _otherDecoder = SourceInfo(
  _w,
  _h,
  orientation: SourceOrientation.libraw(0),
  decoder: SourceDecoder.libraw('0.22.0', Demosaic.ahd),
);

const _metadata = RawMetadata(
  iso: 0,
  shutter: 0,
  aperture: 0,
  focalLength: 0,
  cameraMake: '',
  cameraModel: '',
  lensModel: '',
  timestamp: null,
  cameraWhiteBalance: [1, 1, 1, 1],
  librawFlip: 0,
  s0Width: _w,
  s0Height: _h,
  wide: true,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final decodes = <(String, bool)>[];
  const develop = DevelopParams(exposure: -2);

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    decodes.clear();
    SourceProbe.debugClear();
    RawFullDecoder.debugDecode = (path, {required ahd}) {
      decodes.add((p.basename(path), ahd));
      return (
        result: Future.value((pixels: SourcePixels.copyOf(_ramp(), _w, _h, wide: true), metadata: _metadata)),
        cancel: () {},
      );
    };
  });
  tearDown(() {
    RawFullDecoder.debugDecode = null;
    SourceProbe.debugOverride = null;
    SourceProbe.debugClear();
  });

  test('opening: holds the 8-bit image with the wide level and the pixels attached; does not enter the decode cache and does not decode a finer one; everything is released when the photo changes', () async {
    final c = ProviderContainer();
    addTearDown(c.dispose);
    c.listen(imageNotifierProvider, (_, _) {});
    final shaders = await c.read(shaderRegistryProvider.future);
    final live = SourcePixels.debugLiveCount;
    final wasAhd = upgradeRawToAhd;
    addTearDown(() => upgradeRawToAhd = wasAhd);
    upgradeRawToAhd = true;

    Future<DecodedImageState> open(String name) async {
      await c.read(activeFilePathProvider.notifier).set('C:/fake/$name.DNG');
      final sw = Stopwatch()..start();
      while (c.read(imageNotifierProvider).value?.path != 'C:/fake/$name.DNG') {
        if (sw.elapsed > const Duration(seconds: 5)) fail('not opened: ${c.read(imageNotifierProvider)}');
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      return c.read(imageNotifierProvider).value!;
    }

    final a = await open('a');
    expect((a.uiImage.width, a.uiImage.height), (_w, _h));
    expect(a.pixels!.wide, isTrue);
    expect((a.pixels!.level!.width, a.pixels!.level!.height), (_w * 2, _h));
    expect(identical(SourcePixels.of(a.uiImage), a.pixels), isTrue);
    final info = a.metadata!.rawSourceInfo(librawVersion: '0.22.0', demosaic: a.demosaic!)!;
    expect(info.wide, isTrue);
    expect(DecodedImageCache.instance.get(a.path), isNull);

    // Render with the opened image: content above white is still there.
    final r = await DocRenderExecutor(shaders).render(
      DocRenderRequest(
        document: EditDocument(source: info, develop: develop),
        purpose: DocPurpose.viewport,
        source: CanonicalSource(a.uiImage, info),
        outputLod: 0,
      ),
    );
    final px = await bytesOf(r.image);
    r.dispose();
    int at(int x) => px[x * 4];
    expect(at(_w - 1), greaterThan(at(_w - 16)));
    expect(at(_w - 16), greaterThan(at(_w - 32)));

    await Future<void>.delayed(kAhdUpgradeDelay + const Duration(milliseconds: 300));
    expect(decodes, [('a.DNG', false)]);

    final b = await open('b');
    expect(a.pixels!.isFreed, isTrue);
    expect(b.pixels!.isFreed, isFalse);
    // Switching back decodes it again.
    await open('a');
    expect(decodes.map((d) => d.$1), ['a.DNG', 'b.DNG', 'a.DNG']);
    await c.read(activeFilePathProvider.notifier).set(null);
    await c.read(imageNotifierProvider.future);
    expect(SourcePixels.debugLiveCount, live);
  });

  for (final (name, recorded) in [('', wideSourceOf(_w, _h)), (' (the edits name another decoder)', _otherDecoder)]) {
    test('export$name renders from the wide pixels, and content above white can be recovered', () async {
      final shaders = await loadShaderRegistry();
      final dir = await Directory.systemTemp.createTemp('lightkiln_wide_export_');
      addTearDown(() async {
        try {
          await dir.delete(recursive: true);
        } on FileSystemException catch (_) {}
      });
      final file = await Exporter.exportDocument(
        inputPath: 'C:/fake/a.DNG',
        outputDir: dir.path,
        filenameTemplate: 'out',
        seq: 0,
        format: ExportFormat.png,
        shaders: shaders,
        document: EditDocument(source: recorded, develop: develop),
        writeExif: false,
      );
      final out = img.decodePng(await file.readAsBytes())!;
      expect((out.width, out.height), (_w, _h));
      final want = await DocRenderExecutor(shaders).render(
        DocRenderRequest(
          document: EditDocument(source: wideSourceOf(_w, _h), develop: develop),
          purpose: DocPurpose.export,
          source: wideSource(_ramp(), _w, _h),
        ),
      );
      expect(listEquals(out.convert(numChannels: 4).toUint8List(), await bytesOf(want.image)), isTrue);
      want.dispose();
    });
  }

  test('one among ordinary photos for an HDR merge: does not start, and names it', () async {
    SourceProbe.debugOverride = (path) async => path.contains('merged') ? wideSourceOf(_w, _h) : null;
    await expectLater(
      HdrMergeJob(const ['C:/fake/a.NEF', 'C:/fake/merged.DNG'], availableMemory: () => null).run(),
      throwsA(
        isA<RawMergeUnsupportedException>()
            .having((e) => e.kind, 'kind', RawMergeKind.float)
            .having((e) => e.path, 'path', 'C:/fake/merged.DNG'),
      ),
    );
    expect(decodes, isEmpty);
  });
}
