import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:ui' as ui;

import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/foundation.dart';

import '../../core/constants/hdr_constants.dart';
import '../../core/constants/raw_formats.dart';
import '../../native/raw_merge.dart' show RawMergeKind, RawMergeUnsupportedException;
import '../../utils/system_memory.dart';
import '../debug/debug_log_service.dart';
import '../debug/file_facts.dart';
import '../debug/task_log.dart';
import '../image/image_loader.dart';
import '../image/raw_full_decode.dart';
import '../image/source_probe.dart';
import '../sr/sr_service.dart';
import 'hdr_isolate.dart';
import 'hdr_result.dart';

/// The photos to merge differ in size.
class HdrSizeMismatchException implements Exception {
  const HdrSizeMismatchException();
  @override
  String toString() => 'HDR merge: the images differ in size';
}

/// The merge needs more memory than the system can give now. It was not started, or the system
/// might kill the process.
class HdrNotEnoughMemoryException implements Exception {
  /// Estimated need, without [reserveBytes].
  final int requiredBytes;
  final int availableBytes;

  /// Left for the system and the rest of the app.
  final int reserveBytes;
  const HdrNotEnoughMemoryException({
    required this.requiredBytes,
    required this.availableBytes,
    required this.reserveBytes,
  });
  @override
  String toString() =>
      'HDR merge: not enough memory (needs ${requiredBytes >> 20} MB, $availableBytes bytes available, '
      '${reserveBytes >> 20} MB kept in reserve)';
}

/// [path] could not be decoded.
class HdrDecodeException implements Exception {
  final String path;
  final Object cause;
  const HdrDecodeException(this.path, this.cause);
  @override
  String toString() => 'HDR merge: failed to decode $path: $cause';
}

/// A decoded photo, 8-bit RGBA, row by row.
typedef HdrSource = ({Uint8List rgba, int width, int height});

/// Starts decoding a photo. `cancel` means that nobody wants the result: stop as early as possible,
/// with any outcome.
typedef HdrDecode = ({Future<HdrSource> result, void Function() cancel}) Function(String path);

/// State of a merge.
///
/// `value` is 0–1. `cancellable` is false once saving has started. `asks` means that photos could
/// not be aligned and the job waits for an answer to `text`: [HdrMergeJob.goOn] continues, cancel
/// stops.
typedef HdrMergeProgress = ({double value, String text, bool cancellable, bool asks});

/// A merge with progress, cancel and questions, which returns a [T]. The progress dialog
/// (`runHdrMerge`) knows only this interface.
abstract interface class MergeJob<T> {
  ValueListenable<HdrMergeProgress> get progress;

  /// Returns the result, or null when cancelled. Throws on failure.
  Future<T?> run();

  /// Answers a question ([HdrMergeProgress] with `asks`) with "continue". Does nothing without one.
  void goOn();

  /// Stops the job: [run] returns null and leaves no file. Returns false when it is too late.
  bool cancel();
}

/// Tells [log] how far a merge is. [key] is the text shown.
void logMergeProgress(TaskLog log, double value, String key) => log
  ..stage(switch (key) {
    'hdrMergeDecoding' => 'decode',
    'hdrAlignConverting' => 'align',
    'hdrMergeFusing' => 'merge',
    'hdrMergeSaving' || 'hdrMergeComplete' => 'save',
    _ => 'waiting for an answer',
  })
  ..detail = '${(value * 100).round()}%';

/// An HDR merge: checks size and memory, decodes photo by photo, aligns and fuses in an isolate,
/// and saves next to the first photo.
///
/// All pixels are in the Dart heap, so killing the isolate on cancel or timeout frees them.
class HdrMergeJob implements MergeJob<File> {
  HdrMergeJob(
    this.paths, {
    HdrDecode decode = decodeSource,
    void Function(HdrIsolateParams) entry = hdrFuseIsolate,
    Duration timeout = const Duration(minutes: 10),
    int? Function() availableMemory = SystemMemory.availableBytes,
  }) : _decode = decode,
       _entry = entry,
       _timeout = timeout,
       _availableMemory = availableMemory;

  /// At least two. The first decides the folder and the name.
  final List<String> paths;
  final HdrDecode _decode;
  final void Function(HdrIsolateParams) _entry;
  final Duration _timeout;
  final int? Function() _availableMemory;

  @override
  final ValueNotifier<HdrMergeProgress> progress = ValueNotifier((
    value: 0,
    text: tr('hdrMergeProgress'),
    cancellable: true,
    asks: false,
  ));

  late final _log = TaskLog('[HDR] merge', paths.map(logName).join(', '));
  bool _cancelled = false;
  void Function()? _cancelDecode;
  void Function()? _goOn;
  Isolate? _worker;
  final _workerExited = Completer<void>();

  /// Completes when the worker isolate has exited.
  @visibleForTesting
  Future<void> get workerExited => _workerExited.future;

  /// Bytes per pixel: [kBytesPerSource] for each photo plus [kBytesOnce].
  ///
  /// A little above the peak of the fusion, so measure again after changing it. Decoding needs
  /// less, since the fusion has not started by then.
  static const kBytesPerSource = 14, kBytesOnce = 30;

  /// Estimated memory in bytes for merging [count] photos of [pixels] pixels.
  static int estimateBytes(int pixels, int count) => pixels * (kBytesPerSource * count + kBytesOnce);

  /// Continues: photos that could not be aligned are fused as they are. Does nothing when not
  /// asked.
  @override
  void goOn() {
    final answer = _goOn;
    _goOn = null;
    answer?.call();
  }

  /// Cancels at any time before saving starts: [run] returns null and leaves no file. Returns false
  /// when it is too late.
  @override
  bool cancel() {
    if (!progress.value.cancellable) return false;
    _cancelled = true;
    _goOn = null;
    _cancelDecode?.call();
    _worker?.kill(priority: Isolate.immediate);
    return true;
  }

  /// Returns the saved file, or null when cancelled.
  ///
  /// Throws [HdrSizeMismatchException], [HdrNotEnoughMemoryException],
  /// [RawMergeUnsupportedException] (one of them is a merged DNG), [HdrDecodeException], or an
  /// error of the alignment, fusion or save.
  @override
  Future<File?> run() async {
    try {
      final file = await _run();
      file == null ? _log.cancelled() : _log.done();
      return file;
    } catch (e, stack) {
      if (_cancelled) {
        _log.cancelled();
        return null;
      }
      _log.failed(e, stack);
      rethrow;
    }
  }

  Future<File?> _run() async {
    _log.stage('check');
    // Checks that need no decoding: do not start with different sizes or too little memory.
    ({int width, int height})? size;
    for (final path in paths) {
      // Do not await a known size: it completes synchronously, and an error thrown later would come
      // before [run] can catch it and be reported as uncaught too.
      final info = SourceProbe.peek(path) ?? await SourceProbe.of(path);
      if (_cancelled) return null;
      // Merged already: this fusion works on 8-bit images.
      if (info != null && info.wide) {
        throw RawMergeUnsupportedException(RawMergeKind.float, 'already merged', path: path);
      }
      if (info != null) size = _sameSize(size, info.width, info.height);
    }
    if (size != null) _ensureMemory(size.width * size.height);

    final images = <Uint8List>[];
    for (final (i, path) in paths.indexed) {
      _report(kProgressDecodeEnd * i / paths.length, 'hdrMergeDecoding', args: ['${i + 1}', '${paths.length}']);
      final HdrSource image;
      try {
        final job = _decode(path);
        _cancelDecode = job.cancel;
        image = await job.result;
      } catch (e) {
        throw HdrDecodeException(path, e);
      } finally {
        _cancelDecode = null;
      }
      if (_cancelled) return null;
      final known = size != null;
      size = _sameSize(size, image.width, image.height);
      if (!known) _ensureMemory(image.width * image.height);
      images.add(image.rgba);
    }

    _report(kProgressDecodeEnd, 'hdrMergeFusing');
    final fused = await _fuse(images, size!.width, size.height);
    if (_cancelled) return null;
    _report(kProgressSaveStart, 'hdrMergeSaving', cancellable: false);
    final file = await saveHdrResult(
      firstSource: paths.first,
      rgba: fused.rgba,
      width: fused.width,
      height: fused.height,
    );
    _report(1, 'hdrMergeComplete', cancellable: false);
    _log.detail = '${logName(file.path)}, ${fused.width}x${fused.height}';
    return file;
  }

  static ({int width, int height}) _sameSize(({int width, int height})? size, int width, int height) {
    if (size != null && (size.width != width || size.height != height)) throw const HdrSizeMismatchException();
    return (width: width, height: height);
  }

  void _ensureMemory(int pixels) {
    final available = _availableMemory();
    if (available == null) return;
    final required = estimateBytes(pixels, paths.length);
    final reserve = Platform.isAndroid ? SrService.kSrMemoryReserveAndroid : SrService.kSrMemoryReserveDesktop;
    if (required + reserve > available) {
      throw HdrNotEnoughMemoryException(requiredBytes: required, availableBytes: available, reserveBytes: reserve);
    }
  }

  /// Aligns and fuses in an isolate.
  ///
  /// It sends the progress (double), [HdrUnaligned], the result, an error (String), an uncaught
  /// error (List), and null on exit, after everything else.
  Future<HdrFusionResult> _fuse(List<Uint8List> images, int width, int height) async {
    final port = ReceivePort();
    final replied = Completer<Object?>();
    var aligning = true;
    // Stops when there is no result for too long. The time spent waiting for an answer does not
    // count.
    Timer? timer;
    void startTimer() {
      timer?.cancel();
      timer = Timer(_timeout, () {
        if (!replied.isCompleted) replied.completeError(TimeoutException('HDR merge', _timeout));
      });
    }

    port.listen((message) {
      if (message is double) {
        if (message < 0) {
          aligning = false;
        } else if (!_cancelled) {
          _report(message, aligning && message < kProgressAlignEnd ? 'hdrAlignConverting' : 'hdrMergeFusing');
        }
        return;
      }
      if (message is HdrUnaligned) {
        if (_cancelled) return;
        timer?.cancel();
        _goOn = () {
          startTimer();
          _report(kProgressAlignEnd, 'hdrMergeFusing');
          message.goOn.send(null);
        };
        _report(kProgressAlignEnd, 'hdrMergeUnaligned', args: ['${message.count}'], asks: true);
        return;
      }
      if (!replied.isCompleted) replied.complete(message);
      if (message == null) {
        port.close();
        _workerExited.complete();
      }
    });
    final worker = _worker = await Isolate.spawn(
      _entry,
      HdrIsolateParams(
        sendPort: port.sendPort,
        images: images,
        width: width,
        height: height,
        progressPort: port.sendPort,
        logFilePath: DebugLogService.instance.logFilePath,
      ),
      onError: port.sendPort,
      onExit: port.sendPort,
    );
    // The isolate has its own copy, so release this one.
    images.clear();
    // Cancelled while the isolate was starting, when there was nothing to kill yet.
    if (_cancelled) worker.kill(priority: Isolate.immediate);
    if (!progress.value.asks) startTimer();
    final Object? message;
    try {
      message = await replied.future;
    } on TimeoutException {
      worker.kill(priority: Isolate.immediate);
      rethrow;
    } finally {
      timer?.cancel();
    }
    if (message is HdrFusionResult) return message;
    throw Exception(message is List ? '${message.first}' : message ?? 'the worker exited without a result');
  }

  void _report(double value, String key, {List<String>? args, bool cancellable = true, bool asks = false}) {
    logMergeProgress(_log, value, key);
    progress.value = (value: value, text: tr(key, args: args), cancellable: cancellable, asks: asks);
  }

  /// Decodes [path]. RAW files as in exports (AHD, 8-bit sRGB), within the process-wide decode
  /// slot.
  static ({Future<HdrSource> result, void Function() cancel}) decodeSource(String path) {
    if (RawFormats.isStandard(path)) return (result: _decodeStandard(path), cancel: () {});
    final job = RawFullDecoder.decode(path, ahd: true, preemptsIdle: true);
    return (result: _copyOut(job), cancel: job.cancel);
  }

  static Future<HdrSource> _copyOut(RawFullDecodeJob job) async {
    final pixels = (await job.result).pixels;
    try {
      return (rgba: Uint8List.fromList(pixels.bytes), width: pixels.width, height: pixels.height);
    } finally {
      pixels.release();
    }
  }

  static Future<HdrSource> _decodeStandard(String path) async {
    final image = (await ImageLoader.decodeFull(path)).$1;
    try {
      final data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
      if (data == null) throw StateError('no pixels');
      // Copy: the buffer goes away with the image.
      return (rgba: Uint8List.fromList(data.buffer.asUint8List()), width: image.width, height: image.height);
    } finally {
      image.dispose();
    }
  }
}
