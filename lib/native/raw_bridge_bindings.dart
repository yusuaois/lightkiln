// ignore_for_file: camel_case_types
import 'dart:ffi';
import 'package:ffi/ffi.dart';

// The field order must match the C header.
final class LightkilnDecodeResult extends Struct {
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

  /// LibRaw flip bit field (0 / 3 / 5 / 6), not an EXIF value.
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

  // Coefficients of the chromatic aberration correction.
  @Float()
  external double caRed;
  @Float()
  external double caBlue;

  // Lens data from the maker notes.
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

  // Size of the canonical grid: a full decode, oriented. Appended at the end as in lightkiln_raw.h.
  // Update the library and the bindings together, or the struct is read out of bounds.
  @Int32()
  external int s0Width;
  @Int32()
  external int s0Height;

  /// 1 for a linear DNG with a wide range. [pixels] then has the wide format of
  /// `lightkiln_decode_rgba8` (see lightkiln_raw.h).
  @Int32()
  external int wide;

  /// What the file is, for logs.
  @Array(384)
  external Array<Uint8> descriptionBytes;
}

// ============================================================================
// Function signatures (C side / Dart side)
// ============================================================================
typedef DecodeC = Pointer<LightkilnDecodeResult> Function(Pointer<Utf8>);
typedef DecodeDart = Pointer<LightkilnDecodeResult> Function(Pointer<Utf8>);

typedef DecodeRgba8C = Pointer<LightkilnDecodeResult> Function(Pointer<Utf8>, Int32, Pointer<Uint8>, Pointer<Void>);
typedef DecodeRgba8Dart = Pointer<LightkilnDecodeResult> Function(Pointer<Utf8>, int, Pointer<Uint8>, Pointer<Void>);

typedef CancelNewC = Pointer<Void> Function();
typedef CancelNewDart = Pointer<Void> Function();
typedef CancelOpC = Void Function(Pointer<Void>);
typedef CancelOpDart = void Function(Pointer<Void>);

typedef FreeC = Void Function(Pointer<LightkilnDecodeResult>);
typedef FreeDart = void Function(Pointer<LightkilnDecodeResult>);

typedef VersionC = Pointer<Utf8> Function();
typedef VersionDart = Pointer<Utf8> Function();

typedef SetCaCorrectionC = Void Function(Int32, Float, Float);
typedef SetCaCorrectionDart = void Function(int, double, double);

class RawBridgeBindings {
  final DynamicLibrary _lib;

  late final DecodeDart extractThumb = _lib.lookupFunction<DecodeC, DecodeDart>(
    'lightkiln_extract_thumb',
  );
  late final DecodeDart decodePreviewFast = _lib
      .lookupFunction<DecodeC, DecodeDart>('lightkiln_decode_preview_fast');
  late final DecodeDart decodePreview = _lib
      .lookupFunction<DecodeC, DecodeDart>('lightkiln_decode_preview');
  late final DecodeDart decodeFull = _lib.lookupFunction<DecodeC, DecodeDart>(
    'lightkiln_decode_full',
  );
  late final DecodeDart readMetadata = _lib.lookupFunction<DecodeC, DecodeDart>(
    'lightkiln_read_metadata',
  );
  late final DecodeRgba8Dart decodeRgba8 = _lib.lookupFunction<DecodeRgba8C, DecodeRgba8Dart>(
    'lightkiln_decode_rgba8',
  );

  /// Creates, triggers and frees a cancel token (`LightkilnCancel`).
  late final CancelNewDart cancelNew = _lib.lookupFunction<CancelNewC, CancelNewDart>('lightkiln_cancel_new');
  late final CancelOpDart cancelRequest = _lib.lookupFunction<CancelOpC, CancelOpDart>('lightkiln_cancel_request');
  late final CancelOpDart cancelFree = _lib.lookupFunction<CancelOpC, CancelOpDart>('lightkiln_cancel_free');

  /// Address of `lightkiln_free_pixels`, which frees pixel buffers taken from a result. Works with
  /// `NativeFinalizer`.
  late final Pointer<NativeFinalizerFunction> freePixels = _lib.lookup<NativeFinalizerFunction>(
    'lightkiln_free_pixels',
  );
  late final FreeDart freeResult = _lib.lookupFunction<FreeC, FreeDart>(
    'lightkiln_free_result',
  );
  late final VersionDart version = _lib.lookupFunction<VersionC, VersionDart>(
    'lightkiln_libraw_version',
  );
  late final SetCaCorrectionDart setCaCorrection = _lib
      .lookupFunction<SetCaCorrectionC, SetCaCorrectionDart>(
        'lightkiln_set_ca_correction',
      );
  late final DecodeDart readLensMetadata = _lib
      .lookupFunction<DecodeC, DecodeDart>('lightkiln_read_lens_metadata');

  RawBridgeBindings(this._lib);
}
