// 原生侧的解码错误 → Dart 的异常：不支持的压缩格式（E4PIX_ERR_UNSUPPORTED_COMPRESSION = -1003）是
// RawUnsupportedCompressionException，带压缩格式的名字；其余的错误码仍是 RawDecodeException。
//
// 这里不需要编译好的原生库：结构体在 Dart 里分配、按原生侧的写法填。真实文件（Nikon Z 8 / Z 9 的高效压缩）
// 走原生库的检查在 test/device/raw_decode_device_suite.dart。

import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/native/raw_bridge.dart';
import 'package:e4pix/native/raw_bridge_bindings.dart';

/// 原生侧 set_error 的结果：错误码 + 以 0 结尾的说明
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
    const name = 'Nikon High Efficiency (HE / HE*)';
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
            // 也是 RawDecodeException：只认基类的调用方照样接得住
            .having((e) => e, '基类', isA<RawDecodeException>()),
      ),
    );
  });

  test('其余的错误码：RawDecodeException，不是不支持的压缩格式', () {
    // LIBRAW_FILE_UNSUPPORTED（-2）：不是 RAW、或者 LibRaw 根本不认识的文件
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
    expect(RawDecodeException.of(-1003, 'JPEG XL DNG'), isA<RawUnsupportedCompressionException>());
  });

  test('原生源码里的错误码与 Dart 的常量相同；解出像素的入口都先查压缩格式', () {
    final header = File('native/raw_bridge/include/e4pix_raw.h').readAsStringSync();
    final m = RegExp(r'#define\s+E4PIX_ERR_UNSUPPORTED_COMPRESSION\s+\((-?\d+)\)').firstMatch(header);
    expect(m, isNotNull);
    expect(int.parse(m!.group(1)!), kRawErrUnsupportedCompression);
    final source = File('native/raw_bridge/src/e4pix_raw.cpp').readAsStringSync();
    // decode_internal（preview_fast / preview / full 共用）和 read_lens_metadata：各在 unpack 之前查一次
    expect('if (reject_unsupported_compression(raw, result))'.allMatches(source).length, 2);
    expect('raw.unpack()'.allMatches(source).length, 2, reason: '多了一个调 unpack 的入口时，它也要先查压缩格式');
  });
}
