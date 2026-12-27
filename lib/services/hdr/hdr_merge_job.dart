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
import '../image/image_loader.dart';
import '../image/raw_full_decode.dart';
import '../image/source_probe.dart';
import '../sr/sr_service.dart';
import 'hdr_isolate.dart';
import 'hdr_result.dart';

/// 要合成的图尺寸不一样
class HdrSizeMismatchException implements Exception {
  const HdrSizeMismatchException();
  @override
  String toString() => 'HDR merge: the images differ in size';
}

/// 合成要的内存超过系统此刻能给的：没有开始（不让系统因为内存不足杀掉进程）
class HdrNotEnoughMemoryException implements Exception {
  /// 估算的需要量，不含 [reserveBytes]
  final int requiredBytes;
  final int availableBytes;

  /// 给系统和应用的其余部分留着的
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

/// [path] 解码失败
class HdrDecodeException implements Exception {
  final String path;
  final Object cause;
  const HdrDecodeException(this.path, this.cause);
  @override
  String toString() => 'HDR merge: failed to decode $path: $cause';
}

/// 解码好的一张：8 位 RGBA，行优先
typedef HdrSource = ({Uint8List rgba, int width, int height});

/// 开始解码 [path]。[cancel]：结果没有人要了，能早点停就早点停（怎么结束都行）
typedef HdrDecode = ({Future<HdrSource> result, void Function() cancel}) Function(String path);

/// 进行到哪里。[value]：0–1；[cancellable]：还能不能取消（开始存了就停不下来）；[asks]：有照片没能对齐，停下来等回答，
/// [text] 是问的话（[HdrMergeJob.goOn] 是继续，不继续就取消）
typedef HdrMergeProgress = ({double value, String text, bool cancellable, bool asks});

/// 一次能看进度、能取消、中间会问的合成；跑完回 [T]。进度对话框（`runHdrMerge`）只认它
abstract interface class MergeJob<T> {
  ValueListenable<HdrMergeProgress> get progress;

  /// 跑完回结果，取消了回 null，失败时抛错
  Future<T?> run();

  /// 回答「继续」（[HdrMergeProgress] 的 asks）。没有在问时什么都不做
  void goOn();

  /// 不要了：[run] 以 null 结束，不留文件。来不及了回 false
  bool cancel();
}

/// 一次 HDR 合成：先看尺寸和内存，一张一张解码，在单独的 isolate 里对齐、融合，存到第一张旁边。
///
/// 像素都在 Dart 堆里：取消、超时时把 isolate kill 掉就还了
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

  /// 至少两张；第一张决定存到哪里、叫什么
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

  bool _cancelled = false;
  void Function()? _cancelDecode;
  void Function()? _goOn;
  Isolate? _worker;
  final _workerExited = Completer<void>();

  /// 工作的 isolate 退出了
  @visibleForTesting
  Future<void> get workerExited => _workerExited.future;

  /// 每个像素要的字节：每张源图 [kBytesPerSource]，再加 [kBytesOnce]。是融合时的峰值再往上放一点，改了融合的写法要重新量。
  /// 解码要的不另加：那时还没有开始融合，已经解好的加上正在解的一张到不了这么多
  static const kBytesPerSource = 14, kBytesOnce = 30;

  /// 合成 [count] 张 [pixels] 个像素的图大约要多少内存（字节）
  static int estimateBytes(int pixels, int count) => pixels * (kBytesPerSource * count + kBytesOnce);

  /// 回答「继续」：没能对齐的照原样融合。没有在问时什么都不做
  @override
  void goOn() {
    final answer = _goOn;
    _goOn = null;
    answer?.call();
  }

  /// 开始存结果之前随时可以取消：[run] 以 null 结束，不留文件。来不及了（在存、跑完了）回 false
  @override
  bool cancel() {
    if (!progress.value.cancellable) return false;
    _cancelled = true;
    _goOn = null;
    _cancelDecode?.call();
    _worker?.kill(priority: Isolate.immediate);
    return true;
  }

  /// 跑完回存下来的文件；取消了回 null。失败时抛 [HdrSizeMismatchException]、[HdrNotEnoughMemoryException]、
  /// [RawMergeUnsupportedException]（有一张是合成出来的 DNG）、[HdrDecodeException]，或者对齐、融合、存盘里的错
  @override
  Future<File?> run() async {
    try {
      return await _run();
    } catch (_) {
      if (_cancelled) return null;
      rethrow;
    }
  }

  Future<File?> _run() async {
    debugPrint('[HDR] Merging ${paths.length} images');
    // 不解码就知道的尺寸：不一样的、内存不够的，不开始
    ({int width, int height})? size;
    for (final path in paths) {
      // 知道的不 await：它是同步完成的，后面抛的错会赶在 [run] 接住之前，再当成没有接住的报一遍
      final info = SourceProbe.peek(path) ?? await SourceProbe.of(path);
      if (_cancelled) return null;
      // 已经是合成出来的：这里的融合要的是 8 位图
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
      debugPrint('[HDR] Decoded ${i + 1}/${paths.length}: ${image.width}x${image.height}');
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
    debugPrint('[HDR] Saved ${file.path}');
    _report(1, 'hdrMergeComplete', cancellable: false);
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

  /// 在单独的 isolate 里对齐、融合。它发回来的：进度（double）、[HdrUnaligned]、结果、错误（String），没有接住的错误
  /// （List），退出（null，在所有别的之后）
  Future<HdrFusionResult> _fuse(List<Uint8List> images, int width, int height) async {
    final port = ReceivePort();
    final replied = Completer<Object?>();
    var aligning = true;
    // 太久没有结果就停掉。等人回答的时间不算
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
    // 那边拿到的是拷过去的一份，这边的放掉
    images.clear();
    // 正在开的时候取消了：那时还没有可以 kill 的
    if (_cancelled) worker.kill(priority: Isolate.immediate);
    if (!progress.value.asks) startTimer();
    final Object? message;
    try {
      message = await replied.future;
    } on TimeoutException {
      debugPrint('[HDR] Timed out');
      worker.kill(priority: Isolate.immediate);
      rethrow;
    } finally {
      timer?.cancel();
    }
    if (message is HdrFusionResult) return message;
    throw Exception(message is List ? '${message.first}' : message ?? 'the worker exited without a result');
  }

  void _report(double value, String key, {List<String>? args, bool cancellable = true, bool asks = false}) =>
      progress.value = (value: value, text: tr(key, args: args), cancellable: cancellable, asks: asks);

  /// 解码 [path]。RAW 用导出的那一种（AHD，8 位 sRGB），也经过全进程的解码名额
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
      // 拷出来：底下的缓冲跟着图一起没
      return (rgba: Uint8List.fromList(data.buffer.asUint8List()), width: image.width, height: image.height);
    } finally {
      image.dispose();
    }
  }
}
