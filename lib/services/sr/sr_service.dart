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

/// Super-resolution was cancelled: `isCancelled` of [SrService.upscaleFull] returned true.
class SrCancelledException implements Exception {
  const SrCancelledException();
  @override
  String toString() => 'SrCancelledException';
}

/// Super-resolution did not finish: the model failed to load, inference failed or the isolate
/// exited.
class SrFailedException implements Exception {
  final String reason;
  const SrFailedException(this.reason);
  @override
  String toString() => 'Super resolution failed: $reason';
}

/// Super-resolution needs more memory than the system can give now. It was not started, or the
/// system might kill the process.
class SrInsufficientMemoryException extends SrFailedException {
  /// Estimated need ([SrService.estimateFullBytes]).
  final int requiredBytes;

  /// Memory available now ([SystemMemory.availableBytes]).
  final int availableBytes;

  /// Left for the system and the rest of the app.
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

/// Entry point of the isolate for whole images.
///
/// It must check [SrIsolateParams.cancelled] before every tile and, when set, free everything and
/// exit without a result. It sends the result only after freeing its own native objects. Progress
/// is a double: 0.0 at the start, then the fraction done after each tile.
typedef SrIsolateEntry = void Function(SrIsolateParams params);

/// 2× super-resolution with a Real-ESRGAN ONNX model. `appendDefaultProviders()` of onnxruntime_v2
/// picks the hardware.
class SrService {
  static final instance = SrService._(_isolateUpscale);
  SrService._(this._entry)
    : _forTesting = false,
      _fakeLoad = null,
      _exitGrace = const Duration(seconds: 10),
      _availableMemory = SystemMemory.availableBytes,
      _memoryReserve = Platform.isAndroid ? kSrMemoryReserveAndroid : kSrMemoryReserveDesktop;

  /// For tests: whole images run [entry] in the isolate, without the ONNX model.
  ///
  /// [availableMemory] replaces the system query (without it there is no memory check),
  /// [memoryReserve] is the amount to leave free, [exitGrace] the time for the isolate to exit
  /// after a cancel, and [load] replaces loading the model.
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

  /// Longest wait after a kill, which cannot interrupt a native call: a stuck one must not block
  /// later requests forever.
  static const _killGrace = Duration(seconds: 5);

  /// Memory per input pixel in bytes for a whole image, all in its isolate:
  /// - the input sent to the isolate: 4
  /// - the float accumulation buffer at twice the size (4 channels × 4 bytes × 4 output pixels): 64
  /// - the weights (4 bytes × 4 output pixels): 16
  /// - the normalized 8-bit output (4 bytes × 4 output pixels): 16
  /// - the copy made when sending the output back: 16
  ///
  /// The last two exist together with the others, since the accumulation buffer is still held.
  static const int kSrBytesPerInputPixel = 4 + 64 + 16 + 16 + 16;

  /// The part independent of the size: the model sent to the isolate (about 70 MB), the parsed
  /// weights of the ONNX session, and intermediate results of a tile.
  static const int kSrFixedBytes = 400 << 20;

  /// Memory to leave available for the system and the rest of the app.
  ///
  /// Android kills processes when memory gets low, so 2 GB; the estimate includes neither heap
  /// fragmentation nor what other apps take meanwhile. A desktop does not kill but swaps until the
  /// machine stalls, so 1 GB.
  static const int kSrMemoryReserveAndroid = 2 << 30;
  static const int kSrMemoryReserveDesktop = 1 << 30;

  final SrIsolateEntry _entry;
  final bool _forTesting;
  final Future<bool> Function()? _fakeLoad;
  final int? Function() _availableMemory;
  final int _memoryReserve;

  /// Time for the isolate to clean up and exit before it is killed.
  final Duration _exitGrace;
  OrtSession? _session;
  String? _inputName;
  Uint8List? _modelBytes;

  /// The model is ready; the last load failed; the load in progress.
  bool _loaded = false, _failed = false;
  Future<bool>? _loading;

  /// Completes when the last request for a whole image, waiting ones included, has ended. A new one
  /// queues behind it.
  Future<void> _queueTail = Future.value();

  /// Microseconds per pixel of inference, from the last whole image, also a cancelled one.
  final pace = ValueNotifier<double?>(null);

  bool get available => _loaded;

  /// Loads the model once, also for concurrent calls.
  ///
  /// After a failure it returns false right away and tries again only with [retry], because the
  /// preview asks on every change.
  Future<bool> ensureLoaded({bool retry = false}) async {
    if (_loaded) return true;
    if (_failed && _loading == null && !retry) return false;
    return _loading ??= (_fakeLoad ?? _load)().then((ok) {
      _loading = null;
      _failed = !ok;
      return _loaded = ok;
    });
  }

  /// Loads the model with the providers chosen by `appendDefaultProviders()`.
  Future<bool> _load() async {
    OrtSessionOptions? options;
    try {
      OrtEnv.instance.init();

      final providers = OrtEnv.instance.availableProviders();
      debugPrint('[SrService] Available providers: $providers');

      final rawAsset = await rootBundle.load(_modelAsset);
      _modelBytes = rawAsset.buffer.asUint8List();
      debugPrint(
        '[SrService] Model: ${(_modelBytes!.length / 1024 / 1024).toStringAsFixed(1)}MB',
      );

      options = OrtSessionOptions();

      options.appendDefaultProviders();
      debugPrint('[SrService] Providers configured via appendDefaultProviders');

      options.setIntraOpNumThreads(4);

      _session = OrtSession.fromBuffer(_modelBytes!, options);
      _inputName = _session!.inputNames.first;

      debugPrint('[SrService] Session ready. inputs=${_session!.inputNames}');

      // No test inference here: on some Android devices the CPU kernels of onnxruntime use
      // unsupported ARM instructions (SIGILL). Errors are caught in upscaleRegion and upscaleFull.
      return true;
    } catch (e) {
      debugPrint('[SrService] Load failed: $e');
      _session = null;
      return false;
    } finally {
      options?.release();
    }
  }

  /// Upscales a small region for the preview.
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

  /// Runs one tile ([nchw], [w]×[h]) and returns a copy of the first output, null without outputs.
  ///
  /// Input and output are native memory without a finalizer and would stay until the process ends,
  /// so they are released here.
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

  /// Estimated peak memory in bytes of the isolate for a photo of [width]×[height], without the
  /// input held by the caller.
  ///
  /// Proportional to the pixels ([kSrBytesPerInputPixel]) plus the fixed [kSrFixedBytes]: about 3
  /// GB for 24 megapixels and 7 GB for 61.
  static int estimateFullBytes(int width, int height) => width * height * kSrBytesPerInputPixel + kSrFixedBytes;

  /// Tiles along one side, each with [_overlap] more on both ends.
  static List<(int, int)> _spans(int size) => [
    for (var at = 0; at < size; at += _tileSize - _overlap * 2)
      (math.max(at - _overlap, 0), math.min(math.max(at - _overlap, 0) + _tileSize, size)),
  ];

  /// Pixels of inference for a photo of [width]×[height], counting overlaps repeatedly. Times
  /// [pace] gives the duration.
  static int inferredPixels(int width, int height) {
    int along(int size) => _spans(size).fold(0, (sum, span) => sum + span.$2 - span.$1);
    return along(width) * along(height);
  }

  /// Measures [pace]: waits for a running request, or else upscales one tile. On failure [pace]
  /// stays as it is.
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

  /// Checks the memory before upscaling a photo of [width]×[height].
  ///
  /// Throws [SrInsufficientMemoryException] when the estimate ([estimateFullBytes]) plus the
  /// reserve exceeds the memory available now. Does nothing where that is unknown. [upscaleFull]
  /// calls it before starting the isolate, and the export calls it before decoding, to fail early.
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

  /// Upscales a whole image in an isolate of its own.
  ///
  /// Input and output are 8-bit RGBA in memory, row by row, because the result may exceed the
  /// largest texture. [rgba] is copied when sent, so the caller may release its own after the
  /// return.
  ///
  /// Only one runs at a time; others wait until its isolate has exited. When [isCancelled] returns
  /// true, waiting or running, it throws [SrCancelledException] after asking the isolate to clean
  /// up and exit. It is killed only after [_exitGrace], which leaks its native memory. Throws
  /// [SrInsufficientMemoryException] before starting when memory is short ([ensureMemoryFor]), and
  /// [SrFailedException] on any other failure. The next request can run in every case.
  Future<SrIsolateResult> upscaleFull({
    required Uint8List rgba,
    required int width,
    required int height,
    void Function(double progress)? onProgress,
    bool Function()? isCancelled,
  }) async {
    final previous = _queueTail;
    final done = Completer<void>();
    // When this request is cancelled while waiting, later ones must still wait for `previous`.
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

  /// Waits for [future] and checks [isCancelled] every [_pollInterval]. Returns true when
  /// completed, false when cancelled.
  Future<bool> _untilDone(Future<void> future, bool Function()? isCancelled) async {
    var finished = false;
    final tracked = future.then((_) => finished = true);
    while (!finished) {
      if (isCancelled?.call() ?? false) return false;
      await Future.any([tracked, Future<void>.delayed(_pollInterval)]);
    }
    return true;
  }

  /// Whether [future] completes within [limit].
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
    // The model is loaded and the previous request has ended, so the memory available now is what
    // this one can use.
    ensureMemoryFor(srcW, srcH);
    debugPrint(
      '[SrService] upscaleFull: ${srcW}x$srcH → ${srcW * 2}x${srcH * 2}',
    );

    final sw = Stopwatch()..start();
    // Result, errors and exit of the isolate (also after a kill) arrive at this port, so the wait
    // always ends. The exit is null and comes after everything the isolate sent.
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
      // Finished only when it has really exited: the next request checks the memory before it
      // starts.
      if (await _within(exited.future, _exitGrace)) {
        calloc.free(cancel);
      } else {
        // Do not free `cancel`: native code may still be running and read it on return.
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
        // Error caught by the isolate.
        debugPrint('[SrService] upscaleFull failed: $error');
        throw SrFailedException(error);
      case [final error, _]:
        // Uncaught error in the isolate (onError).
        debugPrint('[SrService] upscaleFull failed: $error');
        throw SrFailedException('$error');
      default:
        // onExit: the isolate ended without a result (killed or crashed).
        debugPrint('[SrService] SR isolate exited without a result');
        throw const SrFailedException('worker exited without a result');
    }
  }

  // ---- Helpers ----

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

// ---- Isolate messages ----

/// Input of the isolate for whole images. It sends an [SrIsolateResult] to [sendPort], or a String
/// on failure.
class SrIsolateParams {
  final SendPort sendPort;
  final Uint8List modelBytes;
  final Uint8List srcBytes;
  final int srcW;
  final int srcH;

  /// Address of the byte the main isolate sets to 1 to stop it.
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

  /// Whether the request was cancelled.
  bool get cancelled => Pointer<Uint8>.fromAddress(cancelAddress).value != 0;
}

/// Entry point of the isolate: sends the result, or nothing when cancelled.
Future<void> _isolateUpscale(SrIsolateParams p) async {
  DebugLogService.setupIsolateLogging(logFilePath: p.logFilePath);
  Object? reply;
  try {
    reply = await _upscaleTiles(p);
  } catch (e) {
    debugPrint('[SrService:isolate] Failed: $e');
    reply = '$e';
  }
  // The session has been released by now.
  if (reply != null) p.sendPort.send(reply);
}

/// Upscales tile by tile and blends them. Null when cancelled.
///
/// Session and run options are released only in this finally block, because releasing them twice
/// crashes.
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
    // Accumulate as floats: truncating to 8 bits in between leaves dark seams.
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

        // The model needs even sizes, so pad tiles at the edges.
        final padW = tw.isOdd ? tw + 1 : tw;
        final padH = th.isOdd ? th + 1 : th;

        // Copy the tile, padded with zeros.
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

        final flat = SrService._infer(session, runOptions, inputName, input, padW, padH);
        if (flat != null) {
          // Output size of the tile without padding.
          final oTw = tw * 2;
          final oTh = th * 2;
          // Size of the model output, with padding.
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
              // Read from the padded output and skip the padding.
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

    // Normalize and convert to 8 bits.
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

/// Output of the isolate for whole images, RGBA8.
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
