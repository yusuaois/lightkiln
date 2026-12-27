// A RAW merge from start to end with the real native library: the sizes of the bound structs match,
// and decoding, aligning, merging, renaming and cleaning up all work.
//
// Needs the compiled native library and a set of bracketed RAW files, so environment variables
// enable it, and it is skipped without them:
//   LIGHTKILN_RAW_LIB        path of the lightkiln_raw library
//   LIGHTKILN_MERGE_SAMPLES  folder with one bracketed set; every RAW and DNG in it is merged
//   LIGHTKILN_MERGE_KEEP     optional, path where a copy of the merged file is kept
//
// Without real photos, the test program of native/raw_bridge can make a set: `merge_job_test write
// <folder>`. For such a set, `merge_job_test verify <path of the kept copy>` checks the result
// against the ground truth, which matches only when the alignment matrices were applied correctly.
//
// An Android device cannot get environment variables; use --dart-define with the same names.

import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'package:lightkiln/core/geometry/source_info.dart';
import 'package:lightkiln/native/raw_bridge.dart';
import 'package:lightkiln/native/raw_bridge_bindings.dart';
import 'package:lightkiln/native/raw_merge.dart';
import 'package:lightkiln/native/raw_merge_bindings.dart';
import 'package:lightkiln/services/hdr/raw_merge_job.dart';

void main() {
  String? env(String name, String defined) => Platform.environment[name] ?? (defined.isEmpty ? null : defined);
  final lib = env('LIGHTKILN_RAW_LIB', const String.fromEnvironment('LIGHTKILN_RAW_LIB'));
  final samples = env('LIGHTKILN_MERGE_SAMPLES', const String.fromEnvironment('LIGHTKILN_MERGE_SAMPLES'));
  final keep = env('LIGHTKILN_MERGE_KEEP', const String.fromEnvironment('LIGHTKILN_MERGE_KEEP'));
  final skip = lib == null || samples == null ? 'runs only with LIGHTKILN_RAW_LIB and LIGHTKILN_MERGE_SAMPLES set (needs the native library and a set of photos)' : null;

  const rawExt = {'.rw2', '.arw', '.cr2', '.cr3', '.nef', '.dng', '.orf', '.raf', '.rwl', '.pef'};
  late Directory dir;
  late List<String> paths;

  setUp(() {
    if (skip != null) return;
    // Merge a copy in a temp folder, since the result is saved next to the first photo.
    dir = Directory.systemTemp.createTempSync('lightkiln_raw_merge_native_');
    final photos = Directory(p.join(dir.path, 'photos'))..createSync();
    paths = [
      for (final f in Directory(samples!).listSync().whereType<File>())
        if (rawExt.contains(p.extension(f.path).toLowerCase()))
          f.copySync(p.join(photos.path, p.basename(f.path))).path,
    ]..sort();
  });
  tearDown(() {
    if (skip == null) dir.deleteSync(recursive: true);
  });

  List<String> temps() {
    final temp = Directory(p.join(dir.path, 'tmp', RawMergeJob.kTempFolder));
    return temp.existsSync() ? [for (final e in temp.listSync()) p.basename(e.path)] : [];
  }

  RawMergeJob job() => RawMergeJob(
    paths,
    native: RawMergeFfi(libraryPath: lib),
    availableMemory: () => null,
    tempDir: () async => Directory(p.join(dir.path, 'tmp')),
  );

  test('struct sizes are the same as in the library', () {
    // The constructor throws when they differ.
    RawMergeBindings(DynamicLibrary.open(lib!));
  }, skip: skip);

  test(
    'merging a set: the result is next to the first photo, and the temp files are gone',
    () async {
      expect(paths.length, inInclusiveRange(2, kRawMergeMaxFrames));
      final native = RawMergeFfi(libraryPath: lib);
      final first = await native.probe(paths.first);
      expect(native.freeSpace(dir.path), greaterThan(0));

      final j = job();
      var asked = false;
      final values = <double>[];
      j.progress.addListener(() {
        values.add(j.progress.value.value);
        // The synthetic set has few corners to match: when alignment fails, merge the photos as
        // they are.
        if (j.progress.value.asks && !asked) {
          asked = true;
          j.goOn();
        }
      });
      final output = await j.run();
      expect(output, isNotNull);
      final result = output!.result;
      expect(p.basename(output.file.path), '${p.basenameWithoutExtension(paths.first)}_HDR.dng');
      expect(output.file.lengthSync(), greaterThan(first.width * first.height ~/ 4));
      expect(result.reference, inInclusiveRange(0, paths.length - 1));
      expect(result.exposure[result.reference], 1);
      expect(result.exposure.every((t) => t > 0 && t.isFinite), isTrue);
      expect(result.histogram.fold<int>(0, (a, b) => a + b), greaterThan(0));
      expect(result.baselineExposure, greaterThanOrEqualTo(0));
      expect(values.last, 1);
      expect(temps(), isEmpty);
      expect(Directory(p.dirname(paths.first)).listSync().where((e) => e.path.contains('.part.')), isEmpty);
      if (keep != null) output.file.copySync(keep);
      // It reads back as a wide-range image: 8 bytes per pixel, sized as the upright picture.
      final raw = RawBridgeBindings(DynamicLibrary.open(lib!));
      final path = output.file.path.toNativeUtf8();
      final table = malloc<Uint8>(65536);
      final decoded = raw.decodeRgba8(path, 0, table, nullptr);
      try {
        final meta = RawBridge.debugConvertResult(decoded.ref).metadata;
        expect(meta.wide, isTrue);
        final source = meta.rawSourceInfo(librawVersion: '1', demosaic: Demosaic.ahd)!;
        expect(source.wide, isTrue);
        expect((source.width, source.height), (decoded.ref.width, decoded.ref.height));
        expect(decoded.ref.pixelsSize, source.width * source.height * 8);
      } finally {
        raw.freeResult(decoded);
        malloc.free(table);
        malloc.free(path);
      }
      // The result is a floating point DNG, which the merge itself does not accept again.
      await expectLater(
        native.probe(output.file.path),
        throwsA(isA<RawMergeUnsupportedException>().having((e) => e.kind, 'kind', RawMergeKind.float)),
      );
      // ignore: avoid_print
      print(
        '${paths.length} frames ${first.width}x${first.height}: reference ${result.reference}, exposures ${result.exposure}, '
        'measured ${result.measured}, asked $asked, moved ${result.movedShare}, ${output.file.lengthSync()} bytes',
      );
    },
    skip: skip,
    timeout: const Timeout(Duration(minutes: 10)),
  );

  test('canceled right at the start: nothing is left', () async {
    final j = job();
    final result = j.run();
    expect(j.cancel(), isTrue);
    expect(await result, isNull);
    expect(temps(), isEmpty);
    expect(Directory(p.dirname(paths.first)).listSync().length, paths.length);
  }, skip: skip);
}
