import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'raw_bridge.dart';
import 'raw_merge_bindings.dart';

/// `E4PIX_ERR_MERGE_*`（native/raw_bridge/include/e4pix_raw.h）
const int kRawErrMergeKind = -1006;
const int kRawErrMergeMismatch = -1007;
const int kRawErrMergeIo = -1008;
const int kRawErrMergeArgument = -1009;

/// 一次最多合几张（`E4PIX_MERGE_MAX_FRAMES`）
const int kRawMergeMaxFrames = 9;

/// 照片的种类（`E4PIX_MERGE_KIND_*`）：前三种收，后面的不收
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

/// 进度里的各步（`E4PIX_MERGE_STAGE_*`）
const int kRawMergeStageUnpack = 1;
const int kRawMergeStageDevelop = 2;
const int kRawMergeStageStore = 3;
const int kRawMergeStagePrepare = 4;
const int kRawMergeStageMerge = 5;
const int kRawMergeStageFinish = 6;

/// 原生那边现在做到哪里：[stage] 是 `kRawMergeStage*`；[total] 是 0 的那几步没有细的进度
typedef RawMergeStage = void Function(int stage, int done, int total);

/// 一张照片的情况（没有转过的可见区）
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

  /// LibRaw 的 flip（0 / 3 / 5 / 6）
  final int flip;

  /// 马赛克排列的指纹，只用来比是不是一样
  final int pattern;
  final String make, model, lens;
  final double iso, shutter, aperture, focalLength;
  final int timestamp;

  /// 能不能和 [other] 放在一起合
  bool matches(RawMergeInfo other) =>
      kind == other.kind &&
      width == other.width &&
      height == other.height &&
      pattern == other.pattern &&
      make == other.make &&
      model == other.model;
}

/// 原生那边报的错。[code] 是 `kRawErrMerge*`、`kRawErr*` 或者 LibRaw 的错误码
class RawMergeException implements Exception {
  const RawMergeException(this.code, this.message);
  final int code;
  final String message;
  @override
  String toString() => 'RAW merge failed ($code): $message';
}

/// 这一种照片不收
class RawMergeUnsupportedException extends RawMergeException {
  const RawMergeUnsupportedException(this.kind, String message, {this.path}) : super(kRawErrMergeKind, message);
  final RawMergeKind kind;

  /// 是哪一张；任务抛出来的才带
  final String? path;
}

/// 解好的一张：全尺寸的线性值在临时文件里，小图在原生内存里。用完交给 [RawMergeNative.free]
class RawMergeFrame {
  const RawMergeFrame(this.address, this.info);
  final int address;
  final RawMergeInfo info;
}

/// 谁是参考张、各张相对它的曝光。[measured]：这一张和比它短的那张之间的比是不是用像素量出来的
class RawMergePlan {
  const RawMergePlan({required this.reference, required this.exposure, required this.measured});
  final int reference;
  final List<double> exposure;
  final List<bool> measured;
}

/// 对齐用的一级灰度小图：8 位，sRGB 编码，没有转过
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

  /// 结果亮度的直方图（194 格）：第 0 格是 log2 亮度 < −16 的，之后每档 8 格、共 24 档，最后一格是 ≥ 8 的。
  /// 亮度 = 白平衡之后的 (R + 2G + B) / 4，参考张的满量程 = 1
  final List<int> histogram;

  /// 判成「动了」的占多少
  final double movedShare;

  /// 大半都判成动了（多半是没对齐）：没有去重影，按没动合的
  final bool deghostDropped;
  final double baselineExposure;
}

/// 一次合成用的取消令牌
abstract interface class RawMergeCancel {
  /// 请求取消：正在跑的和之后的调用都以 [RawDecodeCancelled] 结束
  void cancel();

  /// 用它的调用都返回之后才能放
  void dispose();
}

/// 原生层。`RawMergeJob` 只经过它（测试里换成假的）
abstract interface class RawMergeNative {
  RawMergeCancel newCancel();

  /// 只读文件头。不收的种类抛 [RawMergeUnsupportedException]
  Future<RawMergeInfo> probe(String path);

  /// 解一张，全尺寸的线性值写进 [tempPath]（新建，[free] 时删）
  Future<RawMergeFrame> decode(
    String path,
    String tempPath, {
    required RawMergeCancel cancel,
    RawMergeStage? onProgress,
  });

  Future<RawMergePlan> plan(List<RawMergeFrame> frames);

  /// 两级灰度小图 `[细, 粗]`：线性亮度 × [gain]，削到 1，sRGB 编码
  Future<List<RawMergeGray>> gray(RawMergeFrame frame, double gain);

  /// 合成，写进 [outputPath]（新建；失败、取消时已经删掉）。[matrices]：每一张 → 参考张的 3×3（行优先，全尺寸、
  /// 没有转过的像素下标），null 的照原样合。[deghost]：0 关，1–3 低中高
  Future<RawMergeResult> run(
    List<RawMergeFrame> frames, {
    required List<List<double>?> matrices,
    required int deghost,
    required int threads,
    required String outputPath,
    required RawMergeCancel cancel,
    RawMergeStage? onProgress,
  });

  /// 放掉一张，删掉它的临时文件
  void free(RawMergeFrame frame);

  /// [dir] 所在的盘还能写多少字节；量不出来回 null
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

/// 真的原生层。耗时的调用各在一个临时的 isolate 里（一次同步的原生调用），进度由这边定时去读
class RawMergeFfi implements RawMergeNative {
  /// [libraryPath]：库的路径；null 用应用自己带的那个
  const RawMergeFfi({this.libraryPath});
  final String? libraryPath;

  /// 多久读一次进度
  static const _poll = Duration(milliseconds: 100);

  // 每个 isolate 各有一份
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

  /// 给 [body] 一块进度结构，跑的时候定时读给 [onProgress]
  static Future<T> _watched<T>(RawMergeStage? onProgress, Future<T> Function(int progress) body) async {
    final progress = calloc<E4pixMergeProgress>();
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

  static RawMergeInfo _info(E4pixMergeInfo i) => RawMergeInfo(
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
    final info = calloc<E4pixMergeInfo>();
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
    final info = calloc<E4pixMergeInfo>();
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
    final plan = calloc<E4pixMergePlan>();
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
    final result = calloc<E4pixMergeResult>();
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
