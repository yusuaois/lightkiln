// ignore_for_file: camel_case_types
import 'dart:ffi';

import 'package:ffi/ffi.dart';

// Merging bracketed RAW files (e4pix_merge_* in native/raw_bridge/include/e4pix_raw.h). The members
// of the four structs are in the order of the C header, aligned to 8 bytes without gaps. The
// constructor of [RawMergeBindings] compares their sizes with the library.

/// Properties of a photo. 560 bytes.
final class E4pixMergeInfo extends Struct {
  @Int64()
  external int timestamp;
  @Int32()
  external int errorCode;
  @Int32()
  external int kind;
  @Int32()
  external int width;
  @Int32()
  external int height;
  @Int32()
  external int flip;
  @Uint32()
  external int pattern;
  @Float()
  external double iso;
  @Float()
  external double shutter;
  @Float()
  external double aperture;
  @Float()
  external double focalLength;
  @Array(64)
  external Array<Uint8> make;
  @Array(64)
  external Array<Uint8> model;
  @Array(128)
  external Array<Uint8> lens;
  @Array(256)
  external Array<Uint8> errorMessage;
}

/// Progress, written by the native side and read here at any time. 16 bytes.
final class E4pixMergeProgress extends Struct {
  @Int32()
  external int stage;
  @Int32()
  external int done;
  @Int32()
  external int total;
  @Int32()
  external int reserved;
}

/// Reference photo and exposures. 376 bytes.
final class E4pixMergePlan extends Struct {
  @Array(9)
  external Array<Double> exposure;
  @Array(9)
  external Array<Int32> measured;
  @Int32()
  external int reference;
  @Int32()
  external int errorCode;
  @Int32()
  external int reserved;
  @Array(256)
  external Array<Uint8> errorMessage;
}

/// Result of a merge. 1944 bytes.
final class E4pixMergeResult extends Struct {
  @Array(194)
  external Array<Uint64> histogram;
  @Array(9)
  external Array<Double> exposure;
  @Double()
  external double movedShare;
  @Double()
  external double baselineExposure;
  @Array(9)
  external Array<Int32> measured;
  @Int32()
  external int reference;
  @Int32()
  external int deghostDropped;
  @Int32()
  external int errorCode;
  @Array(256)
  external Array<Uint8> errorMessage;
}

typedef MergeSizeofC = Int32 Function(Int32);
typedef MergeSizeofDart = int Function(int);
typedef MergeFreeSpaceC = Int64 Function(Pointer<Utf8>);
typedef MergeFreeSpaceDart = int Function(Pointer<Utf8>);
typedef MergeProbeC = Int32 Function(Pointer<Utf8>, Pointer<E4pixMergeInfo>);
typedef MergeProbeDart = int Function(Pointer<Utf8>, Pointer<E4pixMergeInfo>);
typedef MergeDecodeC =
    Pointer<Void> Function(
      Pointer<Utf8>,
      Pointer<Utf8>,
      Pointer<Void>,
      Pointer<E4pixMergeProgress>,
      Pointer<E4pixMergeInfo>,
    );
typedef MergeFrameFreeC = Void Function(Pointer<Void>);
typedef MergeFrameFreeDart = void Function(Pointer<Void>);
typedef MergeGraySizeC = Int32 Function(Pointer<Void>, Int32, Pointer<Int32>, Pointer<Int32>);
typedef MergeGraySizeDart = int Function(Pointer<Void>, int, Pointer<Int32>, Pointer<Int32>);
typedef MergeGrayC = Int32 Function(Pointer<Void>, Int32, Float, Pointer<Uint8>);
typedef MergeGrayDart = int Function(Pointer<Void>, int, double, Pointer<Uint8>);
typedef MergePlanC = Int32 Function(Pointer<Pointer<Void>>, Int32, Pointer<E4pixMergePlan>);
typedef MergePlanDart = int Function(Pointer<Pointer<Void>>, int, Pointer<E4pixMergePlan>);
typedef MergeRunC =
    Int32 Function(
      Pointer<Pointer<Void>>,
      Int32,
      Pointer<Double>,
      Int32,
      Int32,
      Pointer<Utf8>,
      Pointer<Void>,
      Pointer<E4pixMergeProgress>,
      Pointer<E4pixMergeResult>,
    );
typedef MergeRunDart =
    int Function(
      Pointer<Pointer<Void>>,
      int,
      Pointer<Double>,
      int,
      int,
      Pointer<Utf8>,
      Pointer<Void>,
      Pointer<E4pixMergeProgress>,
      Pointer<E4pixMergeResult>,
    );
typedef MergeCancelNewC = Pointer<Void> Function();
typedef MergeCancelOpC = Void Function(Pointer<Void>);
typedef MergeCancelOpDart = void Function(Pointer<Void>);

class RawMergeBindings {
  /// Throws [StateError] when the struct sizes differ from the library, since using it would access
  /// memory out of bounds.
  RawMergeBindings(this._lib) {
    final sizes = [
      sizeOf<E4pixMergeInfo>(),
      sizeOf<E4pixMergeProgress>(),
      sizeOf<E4pixMergePlan>(),
      sizeOf<E4pixMergeResult>(),
    ];
    for (final (i, size) in sizes.indexed) {
      final native = structSize(i);
      if (native != size) {
        throw StateError('e4pix_raw: merge struct $i is $native bytes in the library, $size in the bindings');
      }
    }
  }

  final DynamicLibrary _lib;

  late final MergeSizeofDart structSize = _lib.lookupFunction<MergeSizeofC, MergeSizeofDart>('e4pix_merge_sizeof');
  late final MergeFreeSpaceDart freeSpace = _lib.lookupFunction<MergeFreeSpaceC, MergeFreeSpaceDart>(
    'e4pix_free_space',
  );
  late final MergeProbeDart probe = _lib.lookupFunction<MergeProbeC, MergeProbeDart>('e4pix_merge_probe');
  late final decode = _lib.lookupFunction<MergeDecodeC, MergeDecodeC>('e4pix_merge_decode');
  late final MergeFrameFreeDart frameFree = _lib.lookupFunction<MergeFrameFreeC, MergeFrameFreeDart>(
    'e4pix_merge_frame_free',
  );
  late final MergeGraySizeDart graySize = _lib.lookupFunction<MergeGraySizeC, MergeGraySizeDart>(
    'e4pix_merge_gray_size',
  );
  late final MergeGrayDart gray = _lib.lookupFunction<MergeGrayC, MergeGrayDart>('e4pix_merge_gray');
  late final MergePlanDart plan = _lib.lookupFunction<MergePlanC, MergePlanDart>('e4pix_merge_plan');
  late final MergeRunDart run = _lib.lookupFunction<MergeRunC, MergeRunDart>('e4pix_merge_run');

  /// Cancel token (`E4pixCancel`). All calls of one merge get the same one.
  late final cancelNew = _lib.lookupFunction<MergeCancelNewC, MergeCancelNewC>('e4pix_cancel_new');
  late final MergeCancelOpDart cancelRequest = _lib.lookupFunction<MergeCancelOpC, MergeCancelOpDart>(
    'e4pix_cancel_request',
  );
  late final MergeCancelOpDart cancelFree = _lib.lookupFunction<MergeCancelOpC, MergeCancelOpDart>('e4pix_cancel_free');
}
