import 'dart:async';
import 'dart:ffi';
import 'dart:io' show Platform;
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:onnxruntime_v2/onnxruntime_v2.dart';

import '../../utils/system_memory.dart';
import '../debug/debug_log_service.dart';

/// 全图超分被取消（[SrService.upscaleFull] 的 isCancelled 返回 true）
class SrCancelledException implements Exception {
  const SrCancelledException();
  @override
  String toString() => 'SrCancelledException';
}

/// 全图超分没有完成：模型加载失败、推理出错、isolate 意外退出
class SrFailedException implements Exception {
  final String reason;
  const SrFailedException(this.reason);
  @override
  String toString() => 'Super resolution failed: $reason';
}

/// 全图超分要的内存超过系统此刻能给的：没有开始（不让系统因为内存不足杀掉进程）
class SrInsufficientMemoryException extends SrFailedException {
  /// 估算的需要量（[SrService.estimateFullBytes]）
  final int requiredBytes;

  /// 系统此刻的可用内存（[SystemMemory.availableBytes]）
  final int availableBytes;

  /// 要给系统和 app 的其余部分留着的量
  final int reserveBytes;

  SrInsufficientMemoryException({
    required this.requiredBytes,
    required this.availableBytes,
    required this.reserveBytes,
  }) : super(
         'not enough memory (needs about ${_gb(requiredBytes)} GB, '
         '${_gb(availableBytes)} GB available, ${_gb(reserveBytes)} GB kept in reserve)',
       );

  static String _gb(int bytes) => (bytes / (1 << 30)).toStringAsFixed(1);
}

/// 全图超分 isolate 的入口。约定：每算一块之前看一次 [SrIsolateParams.cancelled]，要停就放干净、不发结果、退出；
/// 自己建的原生对象都放掉了，才把结果发回去。开始算时发 0.0，每算完一块发算完了几成（double）
typedef SrIsolateEntry = void Function(SrIsolateParams params);

/// 超分辨率推理服务
///
/// 使用 Real-ESRGAN ONNX 模型进行 2x 超分辨率
/// 通过 onnxruntime_v2 的 appendDefaultProviders() 自动选择最佳硬件
class SrService {
  static final instance = SrService._(_isolateUpscale);
  SrService._(this._entry)
    : _forTesting = false,
      _fakeLoad = null,
      _exitGrace = const Duration(seconds: 10),
      _availableMemory = SystemMemory.availableBytes,
      _memoryReserve = Platform.isAndroid ? kSrMemoryReserveAndroid : kSrMemoryReserveDesktop;

  /// 测试用：全图超分的 isolate 跑 [entry]，不加载 ONNX 模型。[availableMemory] 代替读系统的可用内存
  /// （不给 = 读不到，不做内存检查），[memoryReserve] 是要留着的量，[exitGrace] 是取消之后等 isolate 自己退出的时间，
  /// [load] 代替加载模型
  @visibleForTesting
  SrService.forTesting(
    this._entry, {
    int? Function()? availableMemory,
    int memoryReserve = 0,
    Duration exitGrace = const Duration(milliseconds: 300),
    Future<bool> Function()? load,
  }) : _forTesting = true,
      _fakeLoad = load,
      _exitGrace = exitGrace,
      _availableMemory = availableMemory ?? _unknownMemory,
      _memoryReserve = memoryReserve;

  static int? _unknownMemory() => null;

  static const _modelAsset = 'assets/models/RealESRGAN_x2.onnx';
  static const int _tileSize = 128;
  static const int _overlap = 8;
  static const _pollInterval = Duration(milliseconds: 200);

  /// kill 之后最多再等这么久。kill 打断不了原生调用：卡住一次，后面的超分不能一直排着
  static const _killGrace = Duration(seconds: 5);

  /// 全图超分每个**输入**像素占的内存（字节），都在超分的 isolate 里：
  /// - 发给 isolate 的那份输入：4；
  /// - 2 倍宽高的浮点累加缓冲（4 通道 × 4 字节 × 4 个输出像素）：64；
  /// - 权重图（4 字节 × 4 个输出像素）：16；
  /// - 归一化后的 8 位输出（4 字节 × 4 个输出像素）：16；
  /// - 把输出发回主 isolate 时的那份拷贝：16。
  /// 最后两项与前面的同时存在（归一化、发送时累加缓冲还没有释放）
  static const int kSrBytesPerInputPixel = 4 + 64 + 16 + 16 + 16;

  /// 与图像尺寸无关的部分：发给 isolate 的模型（约 70 MB）、ONNX 会话解析出的权重、推理一个小块的中间结果
  static const int kSrFixedBytes = 400 << 20;

  /// 超分期间要给系统和 app 的其余部分留着的可用内存。
  ///
  /// Android：2 GB。可用内存被压得很低时系统直接杀进程（2304FPN6DC 上低于约 1 GB 时连 system_server 都会被
  /// 重启），设备测试里「不被杀」的判据是不低于 1.8 GB（`tool/perf/android_watchdog.ps1`）；这里比它再多留
  /// 一点，因为估算不含 Dart 堆的碎片和别的 app 在这期间多用的量。
  /// 桌面：1 GB。超过可用物理内存时不会被杀，但会大量换页，整台机器卡住
  static const int kSrMemoryReserveAndroid = 2 << 30;
  static const int kSrMemoryReserveDesktop = 1 << 30;

  final SrIsolateEntry _entry;
  final bool _forTesting;
  final Future<bool> Function()? _fakeLoad;
  final int? Function() _availableMemory;
  final int _memoryReserve;

  /// 等 isolate 自己放干净、退出的时间，过了就 kill
  final Duration _exitGrace;
  OrtSession? _session;
  String? _inputName;
  Uint8List? _modelBytes;

  /// 模型能用了；上次没加载成；正在加载的那一次
  bool _loaded = false, _failed = false;
  Future<bool>? _loading;

  /// 最后一个全图超分请求（包括排队中的）结束时完成。新请求排在它后面
  Future<void> _queueTail = Future.value();

  /// 推理一个像素要几微秒：最近一次全图超分（半路取消的也算）量到的
  final pace = ValueNotifier<double?>(null);

  bool get available => _loaded;

  /// 加载模型，同时要几次只加载一次。上次没加载成时直接返回 false，[retry] 时才再试：预览每动一下都会来要
  Future<bool> ensureLoaded({bool retry = false}) async {
    if (_loaded) return true;
    if (_failed && _loading == null && !retry) return false;
    return _loading ??= (_fakeLoad ?? _load)().then((ok) {
      _loading = null;
      _failed = !ok;
      return _loaded = ok;
    });
  }

  /// appendDefaultProviders() 自动选择最佳硬件
  Future<bool> _load() async {
    OrtSessionOptions? options;
    try {
      OrtEnv.instance.init();

      // ① 检查可用的 provider 列表
      final providers = OrtEnv.instance.availableProviders();
      debugPrint('[SrService] Available providers: $providers');

      final rawAsset = await rootBundle.load(_modelAsset);
      _modelBytes = rawAsset.buffer.asUint8List();
      debugPrint(
        '[SrService] Model: ${(_modelBytes!.length / 1024 / 1024).toStringAsFixed(1)}MB',
      );

      options = OrtSessionOptions();

      // ② 自动选择最佳 provider
      options.appendDefaultProviders();
      debugPrint('[SrService] Providers configured via appendDefaultProviders');

      options.setIntraOpNumThreads(4);

      _session = OrtSession.fromBuffer(_modelBytes!, options);
      _inputName = _session!.inputNames.first;

      debugPrint('[SrService] Session ready. inputs=${_session!.inputNames}');

      // 注意：此处跳过 test inference，因为部分 Android 设备上
      // onnxruntime CPU 内核使用了不支持的 ARM 指令集（SIGILL）
      // 实际推理在 upscaleRegion/upscaleFull 中执行，出错会被 try-catch 捕获
      return true;
    } catch (e) {
      debugPrint('[SrService] Load failed: $e');
      _session = null;
      return false;
    } finally {
      options?.release();
    }
  }

  /// 预览推理（小区域）
  Future<ui.Image?> upscaleRegion({
    required Uint8List rgbaBytes,
    required int width,
    required int height,
  }) async {
    if (!await ensureLoaded()) return null;
    OrtRunOptions? options;
    try {
      options = OrtRunOptions();
      final out = _infer(_session!, options, _inputName!, _rgbaToNchw(rgbaBytes, width, height), width, height);
      if (out == null) return null;
      return _rgbaToUiImage(_nchwToRgba(out, width * 2, height * 2), width * 2, height * 2);
    } catch (e) {
      debugPrint('[SrService] upscaleRegion failed: $e');
      return null;
    } finally {
      options?.release();
    }
  }

  /// 推理一块（[nchw]，[w]×[h]），取出第一个输出的数据；没有输出时为 null。
  /// 输入、输出占的是原生内存，包里没有终结器，不 release 就一直占到进程结束。取出来的是拷贝，所以在这里就放掉
  static Float64List? _infer(OrtSession session, OrtRunOptions options, String inputName, Float32List nchw, int w, int h) {
    final input = OrtValueTensor.createTensorWithDataList(nchw, [1, 3, h, w]);
    var outputs = const <OrtValue?>[];
    try {
      outputs = session.run(options, {inputName: input});
      final first = outputs.isEmpty ? null : outputs.first;
      return first == null ? null : _flatten(first.value);
    } finally {
      for (final v in outputs) {
        v?.release();
      }
      input.release();
    }
  }

  /// 全图超分一张 [width]×[height] 的图大约要多少内存（字节）：超分的 isolate 运行期间的峰值，不含调用方
  /// 手里的那份输入。与像素数成正比（2400 万像素约 3 GB，6100 万像素约 7 GB）：isolate 里是整幅的浮点
  /// 累加缓冲（[kSrBytesPerInputPixel]），再加与尺寸无关的 [kSrFixedBytes]
  static int estimateFullBytes(int width, int height) => width * height * kSrBytesPerInputPixel + kSrFixedBytes;

  /// 全图超分时一边切成哪几段：每段前后各多带 [_overlap]
  static List<(int, int)> _spans(int size) => [
    for (var at = 0; at < size; at += _tileSize - _overlap * 2)
      (math.max(at - _overlap, 0), math.min(math.max(at - _overlap, 0) + _tileSize, size)),
  ];

  /// 全图超分一张 [width]×[height] 的图要推理多少像素（几块重叠的地方重复算）：乘上 [pace] 就是要多久
  static int inferredPixels(int width, int height) {
    int along(int size) => _spans(size).fold(0, (sum, span) => sum + span.$2 - span.$1);
    return along(width) * along(height);
  }

  /// 量出 [pace]：前面有在算的就等它量好，没有才超分一小块。没做成时 [pace] 不变
  Future<void> measure() async {
    await _queueTail;
    if (pace.value != null) return;
    const side = _tileSize - _overlap * 2;
    try {
      await upscaleFull(rgba: Uint8List(side * side * 4), width: side, height: side);
    } on SrFailedException catch (e) {
      debugPrint('[SrService] measure failed: $e');
    }
  }

  /// 超分一张 [width]×[height] 的图之前检查内存：估算的需要量（[estimateFullBytes]）加上要留着的量超过系统
  /// 此刻的可用内存时抛 [SrInsufficientMemoryException]。读不到可用内存的平台不拦。
  ///
  /// [upscaleFull] 在启动 isolate 之前自己会调用；导出在解码之前也调一次（`Exporter.exportDocument`），
  /// 明显不够时不必先花时间解码、渲染
  void ensureMemoryFor(int width, int height) {
    final available = _availableMemory();
    if (available == null) return;
    final required = estimateFullBytes(width, height);
    if (required + _memoryReserve > available) {
      final e = SrInsufficientMemoryException(
        requiredBytes: required,
        availableBytes: available,
        reserveBytes: _memoryReserve,
      );
      debugPrint('[SrService] ${width}x$height: $e');
      throw e;
    }
  }

  /// 全图超分，在单独的 isolate 里跑。输入、输出都是 CPU 上的 8 位 RGBA（行优先）：导出的整幅图不是纹理
  /// （阶段 6 子步骤 f），2 倍之后的尺寸也可以超过 GPU 的最大纹理边长。[rgba] 在发给 isolate 时拷贝一份，
  /// 返回之后调用方就可以释放自己的那份。
  ///
  /// 同一时间只跑一个：前面还有请求时排队等它的 isolate 退出，不会跳过。
  /// [isCancelled] 返回 true 时（排队中或运行中）结束本次请求，抛 [SrCancelledException]：先请它自己的 isolate
  /// 放干净、退出，[_exitGrace] 之内没有退出才 kill（kill 时手上的原生内存就不还了）。
  /// 没能完成时抛 [SrFailedException]。
  /// 轮到它时先检查内存（[ensureMemoryFor]）：不够就抛 [SrInsufficientMemoryException]（也是
  /// [SrFailedException]），不启动 isolate。
  /// 无论哪种结局，下一个请求都能正常执行
  Future<SrIsolateResult> upscaleFull({
    required Uint8List rgba,
    required int width,
    required int height,
    void Function(double progress)? onProgress,
    bool Function()? isCancelled,
  }) async {
    final previous = _queueTail;
    final done = Completer<void>();
    // 本请求排队中被取消时，后面的请求仍要等 previous 结束
    _queueTail = Future.wait([previous, done.future]);
    try {
      if (!await _untilDone(previous, isCancelled)) {
        debugPrint('[SrService] upscaleFull cancelled while queued');
        throw const SrCancelledException();
      }
      return await _runFull(rgba, width, height, onProgress, isCancelled);
    } finally {
      done.complete();
    }
  }

  /// 等 [future] 完成，期间每 [_pollInterval] 检查一次 [isCancelled]。
  /// 完成返回 true，被取消返回 false
  Future<bool> _untilDone(Future<void> future, bool Function()? isCancelled) async {
    var finished = false;
    final tracked = future.then((_) => finished = true);
    while (!finished) {
      if (isCancelled?.call() ?? false) return false;
      await Future.any([tracked, Future<void>.delayed(_pollInterval)]);
    }
    return true;
  }

  /// [future] 在 [limit] 之内完成没有
  static Future<bool> _within(Future<void> future, Duration limit) =>
      future.then((_) => true).timeout(limit, onTimeout: () => false);

  Future<SrIsolateResult> _runFull(
    Uint8List srcBytes,
    int srcW,
    int srcH,
    void Function(double progress)? onProgress,
    bool Function()? isCancelled,
  ) async {
    final Uint8List modelBytes;
    if (_forTesting) {
      modelBytes = Uint8List(0);
    } else if (await ensureLoaded()) {
      modelBytes = _modelBytes!;
    } else {
      throw const SrFailedException('model not loaded');
    }

    if (srcBytes.length != srcW * srcH * 4) {
      throw const SrFailedException('pixel buffer does not match the image size');
    }
    // 模型已经加载、前一个请求已经结束：此刻的可用内存就是这次超分能用的
    ensureMemoryFor(srcW, srcH);
    debugPrint(
      '[SrService] upscaleFull: ${srcW}x$srcH → ${srcW * 2}x${srcH * 2}',
    );

    final sw = Stopwatch()..start();
    // 结果、isolate 里的错误、isolate 退出（包括被 kill）都送到这个端口，所以等待一定会结束。
    // 退出的那一条是 null，在它发的所有消息之后
    final port = ReceivePort();
    Object? message;
    final replied = Completer<void>(), exited = Completer<void>();
    final computing = Stopwatch();
    double? measured;
    port.listen((m) {
      if (m is double) {
        computing.start();
        if (m > 0) measured = computing.elapsedMicroseconds / (m * inferredPixels(srcW, srcH));
        onProgress?.call(m);
        return;
      }
      message ??= m;
      if (!replied.isCompleted) replied.complete();
      if (m == null) exited.complete();
    });
    final cancel = calloc<Uint8>();
    final isolate = await Isolate.spawn(
      _entry,
      SrIsolateParams(
        sendPort: port.sendPort,
        modelBytes: modelBytes,
        srcBytes: srcBytes,
        srcW: srcW,
        srcH: srcH,
        cancelAddress: cancel.address,
        logFilePath: DebugLogService.instance.logFilePath,
      ),
      onExit: port.sendPort,
      onError: port.sendPort,
    );
    var cancelled = true;
    try {
      cancelled = !await _untilDone(replied.future, isCancelled);
    } finally {
      if (cancelled) cancel.value = 1;
      // 等它真的退出才算结束：排在后面的那一次开始之前要查内存
      if (await _within(exited.future, _exitGrace)) {
        calloc.free(cancel);
      } else {
        // [cancel] 不放：它可能还在原生代码里，回来还会看
        debugPrint('[SrService] SR isolate did not exit in time, killing it');
        isolate.kill(priority: Isolate.immediate);
        await _within(exited.future, _killGrace);
      }
      port.close();
      pace.value = measured ?? pace.value;
    }
    if (cancelled) {
      debugPrint('[SrService] upscaleFull cancelled');
      throw const SrCancelledException();
    }

    switch (message) {
      case final SrIsolateResult result:
        final secs = (sw.elapsedMilliseconds / 1000).toStringAsFixed(1);
        debugPrint('[SrService] Done in ${secs}s');
        return result;
      case final String error:
        // isolate 自己捕获的错误
        debugPrint('[SrService] upscaleFull failed: $error');
        throw SrFailedException(error);
      case [final error, _]:
        // isolate 里未捕获的错误（onError）
        debugPrint('[SrService] upscaleFull failed: $error');
        throw SrFailedException('$error');
      default:
        // onExit：isolate 没有给结果就退出了（被 kill、崩溃）
        debugPrint('[SrService] SR isolate exited without a result');
        throw const SrFailedException('worker exited without a result');
    }
  }

  // ── 辅助方法 ──

  static Float32List _rgbaToNchw(Uint8List rgba, int w, int h) {
    final nchw = Float32List(3 * h * w);
    final plane = h * w;
    for (int y = 0; y < h; y++) {
      for (int x = 0; x < w; x++) {
        final s = (y * w + x) * 4;
        final d = y * w + x;
        nchw[d] = rgba[s] / 255.0;
        nchw[plane + d] = rgba[s + 1] / 255.0;
        nchw[plane * 2 + d] = rgba[s + 2] / 255.0;
      }
    }
    return nchw;
  }

  static Uint8List _nchwToRgba(dynamic data, int w, int h) {
    final rgba = Uint8List(w * h * 4);
    final plane = h * w;
    final flat = _flatten(data);
    for (int i = 0; i < plane; i++) {
      final r = flat[i].clamp(0.0, 1.0) * 255;
      final g = flat[plane + i].clamp(0.0, 1.0) * 255;
      final b = flat[plane * 2 + i].clamp(0.0, 1.0) * 255;
      final o = i * 4;
      rgba[o] = r.round();
      rgba[o + 1] = g.round();
      rgba[o + 2] = b.round();
      rgba[o + 3] = 255;
    }
    return rgba;
  }

  static Float64List _flatten(dynamic data) {
    if (data is Float32List) {
      return Float64List.fromList(data.map((e) => e.toDouble()).toList());
    }
    if (data is Float64List) return data;
    if (data is List<double>) return Float64List.fromList(data);
    final out = <double>[];
    _flattenRecursive(data, out);
    return Float64List.fromList(out);
  }

  static void _flattenRecursive(dynamic data, List<double> out) {
    if (data is List) {
      for (final item in data) {
        _flattenRecursive(item, out);
      }
    } else {
      out.add((data as num).toDouble());
    }
  }

  static Future<ui.Image> _rgbaToUiImage(Uint8List rgba, int w, int h) async {
    final c = Completer<ui.Image>();
    ui.decodeImageFromPixels(rgba, w, h, ui.PixelFormat.rgba8888, c.complete);
    return c.future;
  }
}

// ── Isolate 通信 ──

/// 全图超分 isolate 的输入。isolate 通过 [sendPort] 发回一个 [SrIsolateResult]，
/// 失败时发回错误描述（String）
class SrIsolateParams {
  final SendPort sendPort;
  final Uint8List modelBytes;
  final Uint8List srcBytes;
  final int srcW;
  final int srcH;

  /// 主 isolate 要它停时写 1 的那个字节的地址
  final int cancelAddress;
  final String? logFilePath;
  const SrIsolateParams({
    required this.sendPort,
    required this.modelBytes,
    required this.srcBytes,
    required this.srcW,
    required this.srcH,
    required this.cancelAddress,
    this.logFilePath,
  });

  /// 请求被取消了
  bool get cancelled => Pointer<Uint8>.fromAddress(cancelAddress).value != 0;
}

/// Isolate 入口：接收参数，处理完后通过 SendPort 发回结果；被取消时什么都不发
Future<void> _isolateUpscale(SrIsolateParams p) async {
  DebugLogService.setupIsolateLogging(logFilePath: p.logFilePath);
  Object? reply;
  try {
    reply = await _upscaleTiles(p);
  } catch (e) {
    debugPrint('[SrService:isolate] Failed: $e');
    reply = '$e';
  }
  // 会话在这之前已经放掉
  if (reply != null) p.sendPort.send(reply);
}

/// 切成小块推理、拼起来；被取消时为 null。会话和运行选项只在这里的 finally 放（放两次会闪退）
Future<SrIsolateResult?> _upscaleTiles(SrIsolateParams p) async {
  OrtEnv.instance.init();
  final options = OrtSessionOptions();
  final OrtSession session;
  try {
    options.appendDefaultProviders();
    options.setIntraOpNumThreads(4);
    session = OrtSession.fromBuffer(p.modelBytes, options);
  } finally {
    options.release();
  }
  final runOptions = OrtRunOptions();
  try {
    final inputName = session.inputNames.first;

    final srcW = p.srcW;
    final srcH = p.srcH;
    const overlap = SrService._overlap;
    final srcBytes = p.srcBytes;

    final columns = SrService._spans(srcW);
    final rows = SrService._spans(srcH);
    final totalTiles = columns.length * rows.length;
    final outW = srcW * 2;
    final outH = srcH * 2;
    // 用 Float32 累加，避免 Uint8 中间值截断导致接缝暗带
    final outAccum = Float32List(outW * outH * 4);
    final weightMap = Float32List(outW * outH);

    debugPrint('[SrService:isolate] $totalTiles tiles');

    p.sendPort.send(0.0);
    int processed = 0;
    for (final (y0, y1) in rows) {
      for (final (x0, x1) in columns) {
        if (p.cancelled) {
          debugPrint('[SrService:isolate] Cancelled at $processed/$totalTiles');
          return null;
        }
        final tw = x1 - x0;
        final th = y1 - y0;

        // 模型要求输入尺寸为偶数，边缘 tile 需要 padding
        final padW = tw.isOdd ? tw + 1 : tw;
        final padH = th.isOdd ? th + 1 : th;

        // 提取 tile（padding 区域填零）
        final tileBytes = Uint8List(padW * padH * 4);
        for (int y = 0; y < th; y++) {
          final srcOff = ((y0 + y) * srcW + x0) * 4;
          final dstOff = y * padW * 4;
          tileBytes.setRange(dstOff, dstOff + tw * 4, srcBytes, srcOff);
        }

        // RGBA → NCHW
        final input = Float32List(3 * padH * padW);
        final plane = padH * padW;
        for (int y = 0; y < padH; y++) {
          for (int x = 0; x < padW; x++) {
            final s = (y * padW + x) * 4;
            final d = y * padW + x;
            input[d] = tileBytes[s] / 255.0;
            input[plane + d] = tileBytes[s + 1] / 255.0;
            input[plane * 2 + d] = tileBytes[s + 2] / 255.0;
          }
        }

        // 推理（使用 padding 后的尺寸）
        final flat = SrService._infer(session, runOptions, inputName, input, padW, padH);
        if (flat != null) {
          // 输出尺寸基于实际 tile 大小（不含 padding）
          final oTw = tw * 2;
          final oTh = th * 2;
          // 模型输出基于 padding 后的尺寸
          final oPadW = padW * 2;
          final oPadH = padH * 2;
          final oPlanePad = oPadH * oPadW;
          final overlapPx = overlap * 2;
          for (int y = 0; y < oTh; y++) {
            for (int x = 0; x < oTw; x++) {
              double w = 1.0;
              if (overlapPx > 0) {
                final dx = x < oTw - x ? x : oTw - 1 - x;
                final dy = y < oTh - y ? y : oTh - 1 - y;
                final edge = dx < dy ? dx : dy;
                if (edge < overlapPx) w = (edge + 1) / (overlapPx + 1);
              }
              final outIdx = ((y0 * 2 + y) * outW + (x0 * 2 + x)) * 4;
              // 从 padded 输出中读取（跳过 padding 区域）
              final srcIdx = y * oPadW + x;
              for (int c = 0; c < 3; c++) {
                final v = flat[oPlanePad * c + srcIdx].clamp(0.0, 1.0) * 255;
                outAccum[outIdx + c] += v * w;
              }
              outAccum[outIdx + 3] = 255;
              weightMap[(y0 * 2 + y) * outW + (x0 * 2 + x)] += w;
            }
          }
        }

        processed++;
        p.sendPort.send(processed / totalTiles);
        if (processed % 100 == 0 || processed == totalTiles) {
          debugPrint(
            '[SrService:isolate] $processed/$totalTiles '
            '(${(processed / totalTiles * 100).round()}%)',
          );
        }
      }
    }

    // 归一化并转为 Uint8List
    final outBytes = Uint8List(outW * outH * 4);
    for (int i = 0; i < outW * outH; i++) {
      final idx = i * 4;
      if (weightMap[i] > 0) {
        final invW = 1.0 / weightMap[i];
        for (int c = 0; c < 3; c++) {
          outBytes[idx + c] = (outAccum[idx + c] * invW).round().clamp(0, 255);
        }
      }
      outBytes[idx + 3] = 255;
    }

    debugPrint('[SrService:isolate] Complete ${outW}x$outH');
    return SrIsolateResult(bytes: outBytes, width: outW, height: outH);
  } finally {
    runOptions.release();
    await session.release();
  }
}

/// 全图超分 isolate 的输出：RGBA8
class SrIsolateResult {
  final Uint8List bytes;
  final int width;
  final int height;
  const SrIsolateResult({
    required this.bytes,
    required this.width,
    required this.height,
  });
}
