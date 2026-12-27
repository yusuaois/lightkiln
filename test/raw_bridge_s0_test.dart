// The S0 width and height of lightkiln_read_metadata equal the output size of a full-size decode.
//
// Needs the compiled native library and sample files, so environment variables enable it, and it is
// skipped without them:
//   LIGHTKILN_RAW_LIB      path of the lightkiln_raw library (Windows:
//                      build/windows/x64/runner/<configuration>/lightkiln_raw.dll)
//   LIGHTKILN_RAW_SAMPLES  folder with RAW samples (at least upright photos with flip 5 and 6, a D1X
//                      with non-square pixels, and a Fuji SuperCCD)
//
// Binds the library directly through dart:ffi, since RawBridge finds the library by its platform
// name, which fails in tests.
//
// An Android device cannot get environment variables, so --dart-define with the same names also
// works. The library name is liblightkiln_raw.so, packaged with the app:
//   flutter run test/raw_bridge_s0_test.dart -d <device>
//   --dart-define=LIGHTKILN_RAW_LIB=liblightkiln_raw.so
//   --dart-define=LIGHTKILN_RAW_SAMPLES=/sdcard/Android/data/com.lightkiln.lightkiln.debug/files/s0

import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'package:lightkiln/native/raw_bridge_bindings.dart';

void main() {
  String? env(String name, String defined) =>
      Platform.environment[name] ?? (defined.isEmpty ? null : defined);
  final lib = env('LIGHTKILN_RAW_LIB', const String.fromEnvironment('LIGHTKILN_RAW_LIB'));
  final samples = env(
    'LIGHTKILN_RAW_SAMPLES',
    const String.fromEnvironment('LIGHTKILN_RAW_SAMPLES'),
  );
  final skip = lib == null || samples == null
      ? 'runs only with LIGHTKILN_RAW_LIB and LIGHTKILN_RAW_SAMPLES set (needs the native library and samples)'
      : null;

  const rawExt = {'.rw2', '.arw', '.cr2', '.cr3', '.nef', '.dng', '.orf', '.raf', '.rwl', '.pef'};

  test('every sample: the S0 of read_metadata is the size of the decoded output, and flip is the LibRaw bit field (0 / 3 / 5 / 6)', () {
    final b = RawBridgeBindings(DynamicLibrary.open(lib!));
    final files = Directory(samples!)
        .listSync()
        .whereType<File>()
        .where((f) => rawExt.contains(p.extension(f.path).toLowerCase()))
        .toList()
      ..sort((a, b) => a.path.compareTo(b.path));
    expect(files, isNotEmpty);
    final report = <String>[];
    for (final f in files) {
      final path = f.path.toNativeUtf8();
      try {
        final m = b.readMetadata(path);
        final d = b.decodePreview(path);
        try {
          expect(m.ref.errorCode, 0, reason: f.path);
          expect(d.ref.errorCode, 0, reason: f.path);
          final name = p.basename(f.path);
          report.add(
            '$name: sizes ${m.ref.width}×${m.ref.height}, flip ${m.ref.orientation},'
            ' S0 ${m.ref.s0Width}×${m.ref.s0Height}, decoded ${d.ref.width}×${d.ref.height}',
          );
          expect((m.ref.s0Width, m.ref.s0Height), (d.ref.width, d.ref.height), reason: name);
          // The result of the decode has the same S0.
          expect((d.ref.s0Width, d.ref.s0Height), (d.ref.width, d.ref.height), reason: name);
          expect(const {0, 3, 5, 6}, contains(m.ref.orientation), reason: name);
          // When flip contains a transposition (bit 2), the width and height of S0 are swapped
          // against the visible sensor area. Non-square pixels and Fuji are separate cases.
          if (m.ref.orientation & 4 != 0) {
            expect(m.ref.s0Width < m.ref.s0Height, m.ref.width > m.ref.height, reason: name);
          }
        } finally {
          b.freeResult(m);
          b.freeResult(d);
        }
      } finally {
        malloc.free(path);
      }
    }
    // ignore: avoid_print
    print(report.join('\n'));
  }, skip: skip, timeout: const Timeout(Duration(minutes: 10)));
}
