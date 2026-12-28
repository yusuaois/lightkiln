import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'raw_bridge.dart';
import 'raw_merge_bindings.dart';

/// `LIGHTKILN_ERR_MERGE_*` (native/raw_bridge/include/lightkiln_raw.h).
const int kRawErrMergeKind = -1006;
const int kRawErrMergeMismatch = -1007;
const int kRawErrMergeIo = -1008;
const int kRawErrMergeArgument = -1009;

/// Largest number of photos in one merge (`LIGHTKILN_MERGE_MAX_FRAMES`).
const int kRawMergeMaxFrames = 9;

/// Kind of a photo (`LIGHTKILN_MERGE_KIND_*`). Only the first three can be merged.
enum RawMergeKind {
  mosaic(0),
  mono(1),
  linear(2),
  fourColor(10),
  layered(11),
  diagonal(12),
  downsized(13),
  nonSquare(14),
  float(15);

  const RawMergeKind(this.code);
  final int code;

  static RawMergeKind of(int code) => values.firstWhere((k) => k.code == code, orElse: () => fourColor);
}

/// Stages of the progress (`LIGHTKILN_MERGE_STAGE_*`).
const int kRawMergeStageUnpack = 1;
const int kRawMergeStageDevelop = 2;
const int kRawMergeStageStore = 3;
const int kRawMergeStagePrepare = 4;
const int kRawMergeStageMerge = 5;
const int kRawMergeStageFinish = 6;

/// Reports the progress of the native merge. [stage] is a `kRawMergeStage*`; stages without finer
/// progress have a [total] of 0.
typedef RawMergeStage = void Function(int stage, int done, int total);

/// Properties of a photo, for its visible area before orientation.
class RawMergeInfo {
  const RawMergeInfo({
    required this.kind,
    required this.width,
    required this.height,
    required this.flip,
    required this.pattern,
    required this.make,
    required this.model,
    this.lens = '',
    this.iso = 0,
    this.shutter = 0,
    this.aperture = 0,
    this.focalLength = 0,
    this.timestamp = 0,
  });

  final RawMergeKind kind;
  final int width, height;

  /// LibRaw flip (0 / 3 / 5 / 6).
  final int flip;

  /// Fingerprint of the mosaic pattern, only for comparing.
  final int pattern;
  final String make, model, lens;
  final double iso, shutter, aperture, focalLength;
  final int timestamp;

  /// Whether this photo can be merged with [other].
  bool matches(RawMergeInfo other) =>
      kind == other.kind &&
      width == other.width &&
      height == other.height &&
      pattern == other.pattern &&
      make == other.make &&
      model == other.model;

  @override
  String toString() =>
      '$make $model, ${kind.name}, ${width}x$height, ${shutter.toStringAsPrecision(3)} s, '
      'ISO ${iso.toStringAsFixed(0)}, f/${aperture.toStringAsFixed(1)}';
}

/// Error of the native merge. [code] is a `kRawErrMerge*`, a `kRawErr*` or a LibRaw code.
class RawMergeException implements Exception {
  const RawMergeException(this.code, this.message);
  final int code;
  final String message;
  @override
  String toString() => 'RAW merge failed ($code): $message';
}

/// Thrown for a kind of photo that cannot be merged.
class RawMergeUnsupportedException extends RawMergeException {
  const RawMergeUnsupportedException(this.kind, String message, {this.path}) : super(kRawErrMergeKind, message);
  final RawMergeKind kind;

  /// The photo in question, set only when a merge job throws.
  final String? path;
}

/// A decoded photo: full-size linear values in a temporary file, reduced levels in native memory.
///
/// Give it to [RawMergeNative.free] when done.
class RawMergeFrame {
  const RawMergeFrame(this.address, this.info);
  final int address;
  final RawMergeInfo info;
}

/// Reference photo and exposure of each photo relative to it.
///
/// [measured] tells whether the ratio to the next shorter photo was measured from pixels.
class RawMergePlan {
  const RawMergePlan({required this.reference, required this.exposure, required this.measured});
  final int reference;
  final List<double> exposure;
  final List<bool> measured;
}

/// A reduced gray level for the alignment: 8 bits, sRGB-encoded, not oriented.
typedef RawMergeGray = ({Uint8List data, int width, int height});

class RawMergeResult {
  const RawMergeResult({
    required this.reference,
    required this.exposure,
    required this.measured,
    required this.histogram,
    required this.movedShare,
    required this.deghostDropped,
    required this.baselineExposure,
  });
  final int reference;
  final List<double> exposure;
  final List<bool> measured;

  /// Histogram of the merged luminance in 194 bins.
  ///
  /// Bin 0 is log2 luminance < −16, then 24 stops of 8 bins each, and the last bin is ≥ 8.
  /// Luminance is (R + 2G + B) / 4 after white balance, 1 = full scale of the reference.
  final List<int> histogram;

  /// Fraction of the photo that counts as moved.
  final double movedShare;

  /// Whether deghosting was dropped because most of the photo counted as moved, usually from a
  /// failed alignment.
  final bool deghostDropped;
  final double baselineExposure;
}

/// Cancel token of one merge.
abstract interface class RawMergeCancel {
  /// Requests the cancel. Running and later calls throw [RawDecodeCancelled].
  void cancel();

  /// Frees the token. Call it only after all calls that use it have returned.
  void dispose();
}

/// The native layer. `RawMergeJob` uses only this interface, which tests replace.
abstract interface class RawMergeNative {
  RawMergeCancel newCancel();

  /// Reads only the header. Throws [RawMergeUnsupportedException] for kinds that cannot be merged.
  Future<RawMergeInfo> probe(String path);

  /// Decodes a photo and writes its full-size linear values to the new file [tempPath], which
  /// [free] deletes.
  Future<RawMergeFrame> decode(
    String path,
    String tempPath, {
    required RawMergeCancel cancel,
    RawMergeStage? onProgress,
  });

  Future<RawMergePlan> plan(List<RawMergeFrame> frames);

  /// The reduced gray levels `[fine, coarse]`: linear luminance × [gain], clipped to 1,
  /// sRGB-encoded.
  Future<List<RawMergeGray>> gray(RawMergeFrame frame, double gain);

  /// Merges into the new file [outputPath], which is deleted on failure and cancel.
  ///
  /// [matrices] map each photo to the reference: 3×3, row-major, full-size pixel indices before
  /// orientation; null merges a photo as it is. [deghost]: 0 is off, 1–3 low to high.
  Future<RawMergeResult> run(
    List<RawMergeFrame> frames, {
    required List<List<double>?> matrices,
    required int deghost,
    required int threads,
    required String outputPath,
    required RawMergeCancel cancel,
    RawMergeStage? onProgress,
  });

  /// Frees a photo and deletes its temporary file.
  void free(RawMergeFrame frame);

  /// Free bytes on the drive of [dir], or null when unknown.
  int? freeSpace(String dir);
}

class _Cancel implements RawMergeCancel {
  _Cancel(this._bindings) : _token = _bindings.cancelNew();
  final RawMergeBindings _bindings;
  Pointer<Void> _token;

  int get address => _token.address;

  @override
  void cancel() {
    if (_token != nullptr) _bindings.cancelRequest(_token);
  }

  @override
  void dispose() {
    if (_token == nullptr) return;
    _bindings.cancelFree(_token);
    _token = nullptr;
  }
}

/// The real native layer. Each long call runs in a temporary isolate, and its progress is polled
/// from here.
class RawMergeFfi implements RawMergeNative {
  /// [libraryPath] is the library to open, null for the one of the app.
  const RawMergeFfi({this.libraryPath});
  final String? libraryPath;

  /// Interval at which the progress is read.
  static const _poll = Duration(milliseconds: 100);

  // One per isolate.
  static final _loaded = <String?, RawMergeBindings>{};
  static RawMergeBindings _bindings(String? path) =>
      _loaded[path] ??= RawMergeBindings(path == null ? RawBridge.openLibrary() : DynamicLibrary.open(path));

  @override
  RawMergeCancel newCancel() => _Cancel(_bindings(libraryPath));

  @override
  Future<RawMergeInfo> probe(String path) {
    final lib = libraryPath;
    return Isolate.run(() => _probe(lib, path));
  }

  @override
  Future<RawMergeFrame> decode(
    String path,
    String tempPath, {
    required RawMergeCancel cancel,
    RawMergeStage? onProgress,
  }) {
    final lib = libraryPath, token = (cancel as _Cancel).address;
    return _watched(onProgress, (progress) => Isolate.run(() => _decode(lib, path, tempPath, token, progress)));
  }

  @override
  Future<RawMergePlan> plan(List<RawMergeFrame> frames) {
    final lib = libraryPath, addresses = [for (final f in frames) f.address];
    return Isolate.run(() => _plan(lib, addresses));
  }

  @override
  Future<List<RawMergeGray>> gray(RawMergeFrame frame, double gain) {
    final lib = libraryPath, address = frame.address;
    return Isolate.run(() => _gray(lib, address, gain));
  }

  @override
  Future<RawMergeResult> run(
    List<RawMergeFrame> frames, {
    required List<List<double>?> matrices,
    required int deghost,
    required int threads,
    required String outputPath,
    required RawMergeCancel cancel,
    RawMergeStage? onProgress,
  }) {
    final lib = libraryPath, token = (cancel as _Cancel).address;
    final addresses = [for (final f in frames) f.address];
    const identity = [1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0];
    final flat = Float64List.fromList([for (final m in matrices) ...(m ?? identity)]);
    return _watched(
      onProgress,
      (progress) => Isolate.run(() => _run(lib, addresses, flat, deghost, threads, outputPath, token, progress)),
    );
  }

  @override
  void free(RawMergeFrame frame) => _bindings(libraryPath).frameFree(Pointer.fromAddress(frame.address));

  @override
  int? freeSpace(String dir) {
    final native = dir.toNativeUtf8();
    try {
      final bytes = _bindings(libraryPath).freeSpace(native);
      return bytes < 0 ? null : bytes;
    } finally {
      calloc.free(native);
    }
  }

  /// Gives [body] a progress struct and reports it to [onProgress] at intervals while it runs.
  static Future<T> _watched<T>(RawMergeStage? onProgress, Future<T> Function(int progress) body) async {
    final progress = calloc<LightkilnMergeProgress>();
    final timer = onProgress == null
        ? null
        : Timer.periodic(_poll, (_) => onProgress(progress.ref.stage, progress.ref.done, progress.ref.total));
    try {
      return await body(progress.address);
    } finally {
      timer?.cancel();
      calloc.free(progress);
    }
  }

  static String _text(Array<Uint8> bytes, int length) {
    final codes = <int>[];
    for (var i = 0; i < length && bytes[i] != 0; i++) {
      codes.add(bytes[i]);
    }
    return utf8.decode(codes, allowMalformed: true);
  }

  static Exception _error(int code, String message, [int kind = 0]) => switch (code) {
    kRawErrCancelled => const RawDecodeCancelled(),
    kRawErrMergeKind => RawMergeUnsupportedException(RawMergeKind.of(kind), message),
    _ => RawMergeException(code, message),
  };

  static RawMergeInfo _info(LightkilnMergeInfo i) => RawMergeInfo(
    kind: RawMergeKind.of(i.kind),
    width: i.width,
    height: i.height,
    flip: i.flip,
    pattern: i.pattern,
    make: _text(i.make, 64),
    model: _text(i.model, 64),
    lens: _text(i.lens, 128),
    iso: i.iso,
    shutter: i.shutter,
    aperture: i.aperture,
    focalLength: i.focalLength,
    timestamp: i.timestamp,
  );

  static RawMergeInfo _probe(String? lib, String path) {
    final b = _bindings(lib);
    final native = path.toNativeUtf8();
    final info = calloc<LightkilnMergeInfo>();
    try {
      final code = b.probe(native, info);
      if (code != 0) throw _error(code, _text(info.ref.errorMessage, 256), info.ref.kind);
      return _info(info.ref);
    } finally {
      calloc.free(info);
      calloc.free(native);
    }
  }

  static RawMergeFrame _decode(String? lib, String path, String tempPath, int cancel, int progress) {
    final b = _bindings(lib);
    final native = path.toNativeUtf8(), temp = tempPath.toNativeUtf8();
    final info = calloc<LightkilnMergeInfo>();
    try {
      final frame = b.decode(native, temp, Pointer.fromAddress(cancel), Pointer.fromAddress(progress), info);
      if (frame == nullptr) throw _error(info.ref.errorCode, _text(info.ref.errorMessage, 256), info.ref.kind);
      return RawMergeFrame(frame.address, _info(info.ref));
    } finally {
      calloc.free(info);
      calloc.free(temp);
      calloc.free(native);
    }
  }

  static Pointer<Pointer<Void>> _pointers(List<int> addresses) {
    final frames = calloc<Pointer<Void>>(addresses.length);
    for (final (i, a) in addresses.indexed) {
      frames[i] = Pointer.fromAddress(a);
    }
    return frames;
  }

  static RawMergePlan _plan(String? lib, List<int> addresses) {
    final b = _bindings(lib);
    final frames = _pointers(addresses);
    final plan = calloc<LightkilnMergePlan>();
    try {
      final code = b.plan(frames, addresses.length, plan);
      if (code != 0) throw _error(code, _text(plan.ref.errorMessage, 256));
      return RawMergePlan(
        reference: plan.ref.reference,
        exposure: [for (var i = 0; i < addresses.length; i++) plan.ref.exposure[i]],
        measured: [for (var i = 0; i < addresses.length; i++) plan.ref.measured[i] != 0],
      );
    } finally {
      calloc.free(plan);
      calloc.free(frames);
    }
  }

  static List<RawMergeGray> _gray(String? lib, int address, double gain) {
    final b = _bindings(lib);
    final frame = Pointer<Void>.fromAddress(address);
    final size = calloc<Int32>(2);
    try {
      final out = <RawMergeGray>[];
      for (var level = 0; level < 2; level++) {
        var code = b.graySize(frame, level, size, size + 1);
        if (code != 0) throw _error(code, 'gray size');
        final width = size[0], height = size[1];
        final pixels = calloc<Uint8>(width * height);
        try {
          code = b.gray(frame, level, gain, pixels);
          if (code != 0) throw _error(code, 'gray');
          out.add((data: Uint8List.fromList(pixels.asTypedList(width * height)), width: width, height: height));
        } finally {
          calloc.free(pixels);
        }
      }
      return out;
    } finally {
      calloc.free(size);
    }
  }

  static RawMergeResult _run(
    String? lib,
    List<int> addresses,
    Float64List matrices,
    int deghost,
    int threads,
    String outputPath,
    int cancel,
    int progress,
  ) {
    final b = _bindings(lib);
    final n = addresses.length;
    final frames = _pointers(addresses);
    final flat = calloc<Double>(matrices.length);
    flat.asTypedList(matrices.length).setAll(0, matrices);
    final output = outputPath.toNativeUtf8();
    final result = calloc<LightkilnMergeResult>();
    try {
      final code = b.run(
        frames,
        n,
        flat,
        deghost,
        threads,
        output,
        Pointer.fromAddress(cancel),
        Pointer.fromAddress(progress),
        result,
      );
      final r = result.ref;
      if (code != 0) throw _error(code, _text(r.errorMessage, 256));
      return RawMergeResult(
        reference: r.reference,
        exposure: [for (var i = 0; i < n; i++) r.exposure[i]],
        measured: [for (var i = 0; i < n; i++) r.measured[i] != 0],
        histogram: [for (var i = 0; i < 194; i++) r.histogram[i]],
        movedShare: r.movedShare,
        deghostDropped: r.deghostDropped != 0,
        baselineExposure: r.baselineExposure,
      );
    } finally {
      calloc.free(result);
      calloc.free(output);
      calloc.free(flat);
      calloc.free(frames);
    }
  }
}
