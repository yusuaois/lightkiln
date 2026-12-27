// Native decoding errors as Dart exceptions. An unsupported compression
// (LIGHTKILN_ERR_UNSUPPORTED_COMPRESSION = -1003) becomes RawUnsupportedCompressionException with the
// name of the compression, any other error code RawDecodeException.
//
// No built native library is needed: the structs are allocated in Dart and filled as the native
// side does. test/device/raw_decode_device_suite.dart checks real files with the native library.

import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'package:lightkiln/native/raw_bridge.dart';
import 'package:lightkiln/native/raw_bridge_bindings.dart';

import '../helpers/log_lines.dart';
import '../helpers/temp_dir.dart';

/// What set_error leaves on the native side: an error code and a message ending in 0.
Pointer<LightkilnDecodeResult> _failed(int code, String message) {
  final ptr = calloc<LightkilnDecodeResult>();
  ptr.ref.errorCode = code;
  final units = message.codeUnits;
  for (var i = 0; i < units.length; i++) {
    ptr.ref.errorMessageBytes[i] = units[i];
  }
  return ptr;
}

void main() {
  test('error code -1003: RawUnsupportedCompressionException with the name of the compression', () {
    const name = 'JPEG XL mosaic DNG';
    final ptr = _failed(kRawErrUnsupportedCompression, name);
    addTearDown(() => calloc.free(ptr));
    expect(kRawErrUnsupportedCompression, -1003, reason: 'same as LIGHTKILN_ERR_UNSUPPORTED_COMPRESSION in lightkiln_raw.h');
    expect(
      () => RawBridge.debugConvertResult(ptr.ref),
      throwsA(
        isA<RawUnsupportedCompressionException>()
            .having((e) => e.compression, 'compression', name)
            .having((e) => e.code, 'code', -1003)
            .having((e) => e.toString(), 'toString', 'Unsupported RAW compression: $name')
            // It is also a RawDecodeException, for callers that catch only the base class.
            .having((e) => e, 'base class', isA<RawDecodeException>()),
      ),
    );
  });

  test('other error codes: RawDecodeException, not unsupported compression', () {
    // LIBRAW_FILE_UNSUPPORTED (-2): not a RAW file, or one LibRaw does not know.
    final ptr = _failed(-2, 'Unsupported file format or not RAW file');
    addTearDown(() => calloc.free(ptr));
    expect(
      () => RawBridge.debugConvertResult(ptr.ref),
      throwsA(
        isA<RawDecodeException>()
            .having((e) => e, 'not the subclass', isNot(isA<RawUnsupportedCompressionException>()))
            .having((e) => e.code, 'code', -2)
            .having((e) => e.message, 'message', 'Unsupported file format or not RAW file'),
      ),
    );
    expect(RawDecodeException.of(-100009, 'x'), isNot(isA<RawUnsupportedCompressionException>()));
    expect(RawDecodeException.of(-1003, 'JPEG XL mosaic DNG'), isA<RawUnsupportedCompressionException>());
  });

  test('invalid numbers in a photo count as absent: non-finite shutter, aperture or focal length, or a time after the year 9999', () {
    RawMetadata read({double value = 0, int timestamp = 0}) {
      final ptr = calloc<LightkilnDecodeResult>();
      addTearDown(() => calloc.free(ptr));
      ptr.ref
        ..shutter = value
        ..aperture = value
        ..focalLength = value
        ..minFocal = value
        ..maxFocal = value
        ..timestamp = timestamp;
      return RawBridge.debugConvertResult(ptr.ref).metadata;
    }

    for (final value in [double.nan, double.infinity, double.negativeInfinity, -1.0]) {
      final m = read(value: value);
      expect((m.shutter, m.aperture, m.focalLength, m.minFocal, m.maxFocal), (0, 0, 0, 0, 0), reason: '$value');
      expect(m.shutterDisplay, '—', reason: '$value');
    }
    expect(read(value: 1 / 250).shutterDisplay, '1/250');
    for (final timestamp in [-1, 0, 253402300800, 9000000000000, 0x7FFFFFFFFFFFFFFF]) {
      expect(read(timestamp: timestamp).timestamp, isNull, reason: '$timestamp');
    }
    expect(read(timestamp: 1700000000).timestamp, DateTime.utc(2023, 11, 14, 22, 13, 20));
  });

  test('a decode is logged with what the file is, or with why it failed and how the file starts', () async {
    final dir = Directory.systemTemp.createTempSync('lightkiln_decode_log_');
    addTearDown(() => deleteTempDir(dir));
    final path = (File(p.join(dir.path, 'My photo.ARW'))..writeAsStringSync('<html>')).path;
    Future<List<String>> decode(int code, String message, String description) => logLines(() {
      final ptr = _failed(code, message);
      addTearDown(() => calloc.free(ptr));
      for (final (i, unit) in description.codeUnits.indexed) {
        ptr.ref.descriptionBytes[i] = unit;
      }
      RawBridge.logDecode(path, 'ppg')(ptr.ref);
    });

    const camera = 'Sony ILCE-7M4, sony_arw2_load_raw(), 14 bit';
    expect(await decode(0, '', 'Sony ILCE-7M4,\n sony_arw2_load_raw(), 14 bit'), [
      matches(r'^\[RawBridge\] decoded "My photo.ARW", ppg, \d+ ms: ' + RegExp.escape(camera) + r'$'),
    ]);
    expect((await decode(-100009, 'Input/output error', camera)).last, endsWith(' ms: Input/output error (-100009), $camera, 6 B, starts with 3C 68 74 6D 6C 3E'));
    expect((await decode(-2, 'Unsupported file format', '')).last, endsWith(' ms: Unsupported file format (-2), 6 B, starts with 3C 68 74 6D 6C 3E'));
    expect(await decode(kRawErrCancelled, 'Cancelled', camera), isEmpty);
  });

  test('cancel: the error code matches the native source, and the 8-bit entry checks for a cancel after every step and registers LibRaw with the token', () {
    final header = File('native/raw_bridge/include/lightkiln_raw.h').readAsStringSync();
    final m = RegExp(r'#define\s+LIGHTKILN_ERR_CANCELLED\s+\((-?\d+)\)').firstMatch(header);
    expect(m, isNotNull);
    expect(int.parse(m!.group(1)!), kRawErrCancelled);
    expect(kRawErrCancelled, isNot(kRawErrUnsupportedCompression));
    final source = File('native/raw_bridge/src/lightkiln_raw.cpp').readAsStringSync();
    final a = source.indexOf('LightkilnDecodeResult *decode_rgba8_internal(');
    final b = source.indexOf('extern "C"', a);
    expect(a, greaterThan(0));
    final body = source.substring(a, b);
    // The scope of the token is declared after LibRaw, so it is destroyed first. It connects both
    // the progress callback and setCancelFlag.
    expect(body.indexOf('LibRaw raw;'), lessThan(body.indexOf('CancelScope scope(cancel, raw);')));
    final scope = File('native/raw_bridge/src/raw_internal.h').readAsStringSync();
    expect(scope, contains('raw.set_progress_handler(cancel_progress_cb, c);'));
    expect(source, contains('cancel->raw->setCancelFlag();'));
    // One check each after unpack, dcraw_process and copy_mem_image, and one in the loop that
    // converts to 8 bits.
    expect('scope.requested()'.allMatches(body).length, greaterThanOrEqualTo(4));
    // A canceled decode hands over no pixels: result->pixels is not assigned before any cancel
    // exit.
    expect(body.indexOf('result->pixels = buf'), greaterThan(body.lastIndexOf('scope.requested()')));
  });

  test('the error codes in the native source match the Dart constants, and every entry that decodes pixels checks the compression first', () {
    final header = File('native/raw_bridge/include/lightkiln_raw.h').readAsStringSync();
    final m = RegExp(r'#define\s+LIGHTKILN_ERR_UNSUPPORTED_COMPRESSION\s+\((-?\d+)\)').firstMatch(header);
    expect(m, isNotNull);
    expect(int.parse(m!.group(1)!), kRawErrUnsupportedCompression);
    final source = File('native/raw_bridge/src/lightkiln_raw.cpp').readAsStringSync();
    // decode_internal (shared by preview_fast, preview and full), decode_rgba8_internal (direct
    // 8-bit output) and read_lens_metadata each check once before unpack.
    expect('if (reject_unsupported_compression(raw, result))'.allMatches(source).length, 3);
    expect('raw.unpack()'.allMatches(source).length, 3, reason: 'a new entry that calls unpack has to check the compression first too');
    // The entry that reads RAW files for a merge checks when opening them (open_and_check), before
    // unpack.
    final merge = File('native/raw_bridge/src/merge_job.cpp').readAsStringSync();
    expect('raw.unpack()'.allMatches(merge).length, 1);
    final check = merge.indexOf('fail(info, LIGHTKILN_ERR_UNSUPPORTED_COMPRESSION, name);');
    final open = merge.indexOf('if (!open_and_check(raw, path, stream, info))', check);
    expect(check, greaterThan(0));
    expect(open, greaterThan(check));
    expect(merge.indexOf('raw.unpack()'), greaterThan(open));
  });
}
