// Native decoding errors as Dart exceptions. An unsupported compression
// (E4PIX_ERR_UNSUPPORTED_COMPRESSION = -1003) becomes RawUnsupportedCompressionException with the
// name of the compression, any other error code RawDecodeException.
//
// No built native library is needed: the structs are allocated in Dart and filled as the native
// side does. test/device/raw_decode_device_suite.dart checks real files with the native library.

import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/native/raw_bridge.dart';
import 'package:e4pix/native/raw_bridge_bindings.dart';

/// What set_error leaves on the native side: an error code and a message ending in 0.
Pointer<E4pixDecodeResult> _failed(int code, String message) {
  final ptr = calloc<E4pixDecodeResult>();
  ptr.ref.errorCode = code;
  final units = message.codeUnits;
  for (var i = 0; i < units.length; i++) {
    ptr.ref.errorMessageBytes[i] = units[i];
  }
  return ptr;
}

void main() {
  test('错误码 -1003：RawUnsupportedCompressionException，带压缩格式的名字', () {
    const name = 'JPEG XL mosaic DNG';
    final ptr = _failed(kRawErrUnsupportedCompression, name);
    addTearDown(() => calloc.free(ptr));
    expect(kRawErrUnsupportedCompression, -1003, reason: '与 e4pix_raw.h 的 E4PIX_ERR_UNSUPPORTED_COMPRESSION 相同');
    expect(
      () => RawBridge.debugConvertResult(ptr.ref),
      throwsA(
        isA<RawUnsupportedCompressionException>()
            .having((e) => e.compression, 'compression', name)
            .having((e) => e.code, 'code', -1003)
            .having((e) => e.toString(), 'toString', 'Unsupported RAW compression: $name')
            // It is also a RawDecodeException, for callers that catch only the base class.
            .having((e) => e, '基类', isA<RawDecodeException>()),
      ),
    );
  });

  test('其余的错误码：RawDecodeException，不是不支持的压缩格式', () {
    // LIBRAW_FILE_UNSUPPORTED (-2): not a RAW file, or one LibRaw does not know.
    final ptr = _failed(-2, 'Unsupported file format or not RAW file');
    addTearDown(() => calloc.free(ptr));
    expect(
      () => RawBridge.debugConvertResult(ptr.ref),
      throwsA(
        isA<RawDecodeException>()
            .having((e) => e, '不是子类', isNot(isA<RawUnsupportedCompressionException>()))
            .having((e) => e.code, 'code', -2)
            .having((e) => e.message, 'message', 'Unsupported file format or not RAW file'),
      ),
    );
    expect(RawDecodeException.of(-100009, 'x'), isNot(isA<RawUnsupportedCompressionException>()));
    expect(RawDecodeException.of(-1003, 'JPEG XL mosaic DNG'), isA<RawUnsupportedCompressionException>());
  });

  test('照片里写坏的数：快门、光圈、焦距不是有限的数、拍摄时间在 9999 年以后，都当作没有写', () {
    RawMetadata read({double value = 0, int timestamp = 0}) {
      final ptr = calloc<E4pixDecodeResult>();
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

  test('取消：错误码与原生源码相同；8 位的入口在每一步之后查取消，并且把 LibRaw 登记到令牌上', () {
    final header = File('native/raw_bridge/include/e4pix_raw.h').readAsStringSync();
    final m = RegExp(r'#define\s+E4PIX_ERR_CANCELLED\s+\((-?\d+)\)').firstMatch(header);
    expect(m, isNotNull);
    expect(int.parse(m!.group(1)!), kRawErrCancelled);
    expect(kRawErrCancelled, isNot(kRawErrUnsupportedCompression));
    final source = File('native/raw_bridge/src/e4pix_raw.cpp').readAsStringSync();
    final a = source.indexOf('E4pixDecodeResult *decode_rgba8_internal(');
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

  test('原生源码里的错误码与 Dart 的常量相同；解出像素的入口都先查压缩格式', () {
    final header = File('native/raw_bridge/include/e4pix_raw.h').readAsStringSync();
    final m = RegExp(r'#define\s+E4PIX_ERR_UNSUPPORTED_COMPRESSION\s+\((-?\d+)\)').firstMatch(header);
    expect(m, isNotNull);
    expect(int.parse(m!.group(1)!), kRawErrUnsupportedCompression);
    final source = File('native/raw_bridge/src/e4pix_raw.cpp').readAsStringSync();
    // decode_internal (shared by preview_fast, preview and full), decode_rgba8_internal (direct
    // 8-bit output) and read_lens_metadata each check once before unpack.
    expect('if (reject_unsupported_compression(raw, result))'.allMatches(source).length, 3);
    expect('raw.unpack()'.allMatches(source).length, 3, reason: '多了一个调 unpack 的入口时，它也要先查压缩格式');
    // The entry that reads RAW files for a merge checks when opening them (open_and_check), before
    // unpack.
    final merge = File('native/raw_bridge/src/merge_job.cpp').readAsStringSync();
    expect('raw.unpack()'.allMatches(merge).length, 1);
    final check = merge.indexOf('fail(info, E4PIX_ERR_UNSUPPORTED_COMPRESSION, name);');
    final open = merge.indexOf('if (!open_and_check(raw, path, stream, info))', check);
    expect(check, greaterThan(0));
    expect(open, greaterThan(check));
    expect(merge.indexOf('raw.unpack()'), greaterThan(open));
  });
}
