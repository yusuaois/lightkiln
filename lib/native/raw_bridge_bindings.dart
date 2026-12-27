// ignore_for_file: camel_case_types
import 'dart:ffi';
import 'package:ffi/ffi.dart';

// E4pixDecodeResult 结构体 — 字段顺序须与 C 头文件完全一致
final class E4pixDecodeResult extends Struct {
  @Int32()
  external int errorCode;

  @Array(256)
  external Array<Uint8> errorMessageBytes;

  @Int32()
  external int width;
  @Int32()
  external int height;
  @Int32()
  external int channels;
  @Int32()
  external int bitsPerChannel;

  external Pointer<Uint8> pixels;

  @Size()
  external int pixelsSize;

  /// LibRaw flip 位域（0 / 3 / 5 / 6），不是 EXIF 1-8
  @Int32()
  external int orientation;
  @Int32()
  external int iso;
  @Float()
  external double shutter;
  @Float()
  external double aperture;
  @Float()
  external double focalLength;

  @Array(64)
  external Array<Uint8> cameraMakeBytes;
  @Array(64)
  external Array<Uint8> cameraModelBytes;
  @Array(128)
  external Array<Uint8> lensModelBytes;

  @Int64()
  external int timestamp;

  @Array(4)
  external Array<Float> camMul;

  // CA 校正系数
  @Float()
  external double caRed;
  @Float()
  external double caBlue;

  // 镜头元数据（makernotes）
  @Array(32)
  external Array<Uint8> lensMountBytes;
  @Array(16)
  external Array<Uint8> lensFormatBytes;
  @Array(32)
  external Array<Uint8> cameraMountBytes;
  @Array(16)
  external Array<Uint8> focalTypeBytes;
  @Float()
  external double minFocal;
  @Float()
  external double maxFocal;
  @Float()
  external double minFocusDistance;
  @Float()
  external double maxAperture;
  @Float()
  external double minAperture;
  @Array(128)
  external Array<Uint8> lensMakeBytes;

  @Int32()
  external int isEmbeddedThumb;
  @Int32()
  external int thumbFormat;

  // 规范空间 C 的网格（S0）：非 half-size 解码、按 flip 摆正后的输出尺寸。
  // 追加在末尾，与 e4pix_raw.h 的顺序一致（旧 DLL + 新绑定会读越界：两边必须同时更新）
  @Int32()
  external int s0Width;
  @Int32()
  external int s0Height;

  /// 1 = 宽范围的线性 DNG；[pixels] 是「宽图」（格式见 e4pix_raw.h 的 `e4pix_decode_rgba8`）
  @Int32()
  external int wide;
}

// ============================================================================
// Function signatures (C side / Dart side)
// ============================================================================
typedef DecodeC = Pointer<E4pixDecodeResult> Function(Pointer<Utf8>);
typedef DecodeDart = Pointer<E4pixDecodeResult> Function(Pointer<Utf8>);

typedef DecodeRgba8C = Pointer<E4pixDecodeResult> Function(Pointer<Utf8>, Int32, Pointer<Uint8>, Pointer<Void>);
typedef DecodeRgba8Dart = Pointer<E4pixDecodeResult> Function(Pointer<Utf8>, int, Pointer<Uint8>, Pointer<Void>);

typedef CancelNewC = Pointer<Void> Function();
typedef CancelNewDart = Pointer<Void> Function();
typedef CancelOpC = Void Function(Pointer<Void>);
typedef CancelOpDart = void Function(Pointer<Void>);

typedef FreeC = Void Function(Pointer<E4pixDecodeResult>);
typedef FreeDart = void Function(Pointer<E4pixDecodeResult>);

typedef VersionC = Pointer<Utf8> Function();
typedef VersionDart = Pointer<Utf8> Function();

typedef SetCaCorrectionC = Void Function(Int32, Float, Float);
typedef SetCaCorrectionDart = void Function(int, double, double);

class RawBridgeBindings {
  final DynamicLibrary _lib;

  late final DecodeDart extractThumb = _lib.lookupFunction<DecodeC, DecodeDart>(
    'e4pix_extract_thumb',
  );
  late final DecodeDart decodePreviewFast = _lib
      .lookupFunction<DecodeC, DecodeDart>('e4pix_decode_preview_fast');
  late final DecodeDart decodePreview = _lib
      .lookupFunction<DecodeC, DecodeDart>('e4pix_decode_preview');
  late final DecodeDart decodeFull = _lib.lookupFunction<DecodeC, DecodeDart>(
    'e4pix_decode_full',
  );
  late final DecodeDart readMetadata = _lib.lookupFunction<DecodeC, DecodeDart>(
    'e4pix_read_metadata',
  );
  late final DecodeRgba8Dart decodeRgba8 = _lib.lookupFunction<DecodeRgba8C, DecodeRgba8Dart>(
    'e4pix_decode_rgba8',
  );

  /// 取消令牌（`E4pixCancel`）：新建、请求取消、释放
  late final CancelNewDart cancelNew = _lib.lookupFunction<CancelNewC, CancelNewDart>('e4pix_cancel_new');
  late final CancelOpDart cancelRequest = _lib.lookupFunction<CancelOpC, CancelOpDart>('e4pix_cancel_request');
  late final CancelOpDart cancelFree = _lib.lookupFunction<CancelOpC, CancelOpDart>('e4pix_cancel_free');

  /// `e4pix_free_pixels` 的地址：从解码结果里交出来的像素缓冲用它释放（可以给 `NativeFinalizer`）
  late final Pointer<NativeFinalizerFunction> freePixels = _lib.lookup<NativeFinalizerFunction>(
    'e4pix_free_pixels',
  );
  late final FreeDart freeResult = _lib.lookupFunction<FreeC, FreeDart>(
    'e4pix_free_result',
  );
  late final VersionDart version = _lib.lookupFunction<VersionC, VersionDart>(
    'e4pix_libraw_version',
  );
  late final SetCaCorrectionDart setCaCorrection = _lib
      .lookupFunction<SetCaCorrectionC, SetCaCorrectionDart>(
        'e4pix_set_ca_correction',
      );
  late final DecodeDart readLensMetadata = _lib
      .lookupFunction<DecodeC, DecodeDart>('e4pix_read_lens_metadata');

  RawBridgeBindings(this._lib);
}
