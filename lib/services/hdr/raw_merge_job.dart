import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;

import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../../core/constants/hdr_constants.dart';
import '../../native/raw_bridge.dart';
import '../../native/raw_merge.dart';
import '../../persistence/codec_v2/sidecar_v2_io.dart';
import '../../persistence/new_file.dart';
import '../../utils/system_memory.dart';
import '../image/raw_full_decode.dart';
import '../sr/sr_service.dart';
import 'gray_level.dart';
import 'hdr_merge_job.dart';
import 'image_alignment_service.dart';

/// 这几张不能放在一起合：种类、机身、尺寸、马赛克的排列有不一样的
class RawMergeMismatchException implements Exception {
  const RawMergeMismatchException();
  @override
  String toString() => 'RAW merge: the photos differ in camera, size or sensor layout';
}

/// 盘上的地方不够放临时文件和结果：没有开始
class RawMergeNotEnoughDiskException implements Exception {
  const RawMergeNotEnoughDiskException({required this.dir, required this.requiredBytes, required this.availableBytes});
  final String dir;
  final int requiredBytes, availableBytes;
  @override
  String toString() =>
      'RAW merge: not enough disk space in $dir (needs ${requiredBytes >> 20} MB, ${availableBytes >> 20} MB free)';
}

/// 去重影的强度
enum RawMergeDeghost { off, low, medium, high }

/// 合成好的文件和原生那边回的数（直方图、各张的曝光、动了的占多少）
typedef RawMergeOutput = ({File file, RawMergeResult result});

/// 估计每一张 → 参考张的矩阵。`levels[i]` 是第 i 张的 `[细, 粗]` 两级小图；没有对上的回 null
typedef RawMergeAlign =
    Future<List<List<double>?>> Function(List<List<GrayLevel>> levels, int reference, int width, int height);

/// 一次 RAW 合成：先看每一张的种类、尺寸、机身，算内存和盘上的地方，一张一张解（全尺寸的线性值放临时文件），
/// 对齐，合成成一个宽范围的 DNG，存到第一张旁边。曝光都一样的、有没能对齐的，停下来问一句要不要继续。
///
/// 像素都在原生那边：取消时原生的调用在下一个检查点结束；怎么结束都把解好的几张放掉、临时文件删掉
class RawMergeJob implements MergeJob<RawMergeOutput> {
  RawMergeJob(
    this.paths, {
    this.deghost = RawMergeDeghost.medium,
    RawMergeNative native = const RawMergeFfi(),
    RawMergeAlign align = alignInIsolate,
    int? Function() availableMemory = SystemMemory.availableBytes,
    Future<Directory> Function() tempDir = getTemporaryDirectory,
    int? threads,
  }) : assert(paths.length >= 2 && paths.length <= kRawMergeMaxFrames),
       _native = native,
       _align = align,
       _availableMemory = availableMemory,
       _tempDir = tempDir,
       _threads = threads ?? math.min(Platform.numberOfProcessors, 8);

  /// 2–[kRawMergeMaxFrames] 张；第一张决定存到哪里、叫什么
  final List<String> paths;
  final RawMergeDeghost deghost;
  final RawMergeNative _native;
  final RawMergeAlign _align;
  final int? Function() _availableMemory;
  final Future<Directory> Function() _tempDir;
  final int _threads;

  @override
  final ValueNotifier<HdrMergeProgress> progress = ValueNotifier((
    value: 0,
    text: tr('hdrMergeProgress'),
    cancellable: true,
    asks: false,
  ));

  bool _cancelled = false;
  RawMergeCancel? _cancel;
  Completer<bool>? _answer;

  /// 应用的临时文件夹里放这些临时文件的子文件夹，和它们名字的开头
  static const kTempFolder = 'raw_merge', kTempPrefix = 'e4pix-merge-';

  /// 「结果写到哪里了」那个小文件名字的结尾；结果写完之前用的名字的结尾（留着图片的扩展名：Android 的相册
  /// 文件夹里建不了别的）
  static const kNoteSuffix = 'out.txt', kPartSuffix = '.part.dng';

  /// 结果占的名字 [claimed] 在写完之前用的名字
  static String partPath(String claimed) => '${p.withoutExtension(claimed)}$kPartSuffix';

  /// 正在跑的几次合成各自的临时文件名（开头的那一段）
  static final _running = <String>{};

  /// 解一张的峰值（每个像素的字节）；一张解好之后留在内存里的小图（每个像素的字节，再加对齐用的两级灰度）；
  /// 临时文件（每张每个像素的字节）；结果最大（每个像素的字节：3 个半精度，压不动的时候）
  static const kBytesDecode = 16, kGrayBytes = 12 << 20, kBytesTemp = 6, kBytesOutput = 6;
  static const kBytesSmall = 0.75;

  /// 合成 [count] 张 [width]×[height] 的图大约要多少内存（字节）：「解最后一张的时候」和「合成的时候」里大的那个。
  /// 合成时每个线程手里有一条 256 行的带，每个像素 8 + 4 × 张数 个字节，再加 64 MB
  static int estimateBytes(int width, int height, int count, int threads) {
    final pixels = width * height;
    final small = (pixels * kBytesSmall).ceil() + kGrayBytes;
    final decoding = pixels * kBytesDecode + (count - 1) * small;
    final merging = count * small + threads * 256 * width * (8 + 4 * count) + (64 << 20);
    return math.max(decoding, merging);
  }

  /// 拍摄信息里的曝光（快门 × ISO ÷ 光圈²）最多和最少的差不到这么多倍：当作一样。相机的一档最细是 1/3 EV（1.26 倍）
  static const kSameExposure = 1.2;

  /// 照拍摄信息看，这几张的曝光是不是都一样；有一张不知道快门或 ISO 的不算
  static bool sameExposure(List<RawMergeInfo> infos) {
    final exposures = [for (final i in infos) i.shutter * i.iso / (i.aperture > 0 ? i.aperture * i.aperture : 1)];
    final least = exposures.reduce(math.min);
    return least > 0 && exposures.reduce(math.max) < least * kSameExposure;
  }

  /// 清掉以前没来得及删的临时文件（应用崩溃、被系统杀掉留下的）：只删 [kTempFolder] 里名字以 [kTempPrefix] 开头、
  /// 又不属于正在跑的合成的；其中记着结果写到哪里的小文件，先照它把照片旁边没写完的结果收拾掉。
  /// 每次合成开始前自己会调；应用启动时也可以调
  static Future<void> clearLeftovers({Future<Directory> Function() tempDir = getTemporaryDirectory}) async {
    try {
      final dir = Directory(p.join((await tempDir()).path, kTempFolder));
      if (!await dir.exists()) return;
      await for (final entry in dir.list()) {
        final name = p.basename(entry.path);
        if (entry is! File || !name.startsWith(kTempPrefix) || _running.any(name.startsWith)) continue;
        try {
          if (name.endsWith(kNoteSuffix) && !await _clearOutput(entry)) continue;
          await entry.delete();
        } catch (e) {
          debugPrint('[RawMerge] Could not delete $name: $e');
        }
      }
    } catch (e) {
      debugPrint('[RawMerge] Could not clear leftover files: $e');
    }
  }

  /// 照 [note] 记的两行（结果占的名字、写完之前用的名字）收拾：写了一半的删掉；占着的名字还是空的才删，
  /// 有内容的是改过名的成品，不动。两行没写全的不认。另一个还开着的应用锁着它（它正在写）时回 false，什么都不动
  static Future<bool> _clearOutput(File note) async {
    final held = await note.open(mode: FileMode.append);
    try {
      try {
        await held.lock();
      } on FileSystemException {
        return false;
      }
      await held.setPosition(0);
      final lines = utf8.decode(await held.read(await held.length()), allowMalformed: true).split('\n');
      if (lines.length != 3 || lines[2].isNotEmpty || lines[1] != partPath(lines[0])) return true;
      final claimed = File(lines[0]), part = File(lines[1]);
      if (await part.exists()) await part.delete();
      if (await claimed.exists() && await claimed.length() == 0) await claimed.delete();
      return true;
    } finally {
      await held.close();
    }
  }

  /// 开始写结果之前记下它占的名字和写完之前用的名字，开着并锁住，写完（或者失败、取消）再删：应用在这中间
  /// 被杀掉的话，下一次靠它收拾（[clearLeftovers]）。记不下来不拦合成
  static Future<RandomAccessFile?> _leaveNote(File note, String claimed, String part) async {
    RandomAccessFile? held;
    try {
      held = await note.open(mode: FileMode.write);
      await held.lock();
      await held.writeString('$claimed\n$part\n');
      await held.flush();
      return held;
    } catch (e) {
      debugPrint('[RawMerge] Could not note where the output goes: $e');
      await _dropNote(note, held);
      return null;
    }
  }

  static Future<void> _dropNote(File note, RandomAccessFile? held) async {
    try {
      await held?.close();
      if (await note.exists()) await note.delete();
    } catch (e) {
      debugPrint('[RawMerge] Could not delete ${p.basename(note.path)}: $e');
    }
  }

  /// 默认的对齐：在单独的 isolate 里跑 [ImageAlignmentService.estimate]
  static Future<List<List<double>?>> alignInIsolate(
    List<List<GrayLevel>> levels,
    int reference,
    int width,
    int height,
  ) => Isolate.run(
    () => ImageAlignmentService.estimate(levels: levels, reference: reference, width: width, height: height),
  );

  /// 回答「继续」：接着做，没能对齐的照原样合。没有在问时什么都不做
  @override
  void goOn() {
    final answer = _answer;
    _answer = null;
    answer?.complete(true);
  }

  /// 开始改名之前随时可以取消：[run] 以 null 结束，不留文件。来不及了（在存、跑完了）回 false
  @override
  bool cancel() {
    if (!progress.value.cancellable) return false;
    _cancelled = true;
    _cancel?.cancel();
    final answer = _answer;
    _answer = null;
    answer?.complete(false);
    return true;
  }

  /// 跑完回存下来的文件和结果；取消了回 null。失败时抛 [RawMergeUnsupportedException]（有不收的种类）、
  /// [RawMergeMismatchException]、[HdrNotEnoughMemoryException]、[RawMergeNotEnoughDiskException]、
  /// [HdrDecodeException]（某一张打不开、解不出），或者合成、存盘里的错
  @override
  Future<RawMergeOutput?> run() async {
    final frames = <RawMergeFrame>[];
    final cancel = _cancel = _native.newCancel();
    // 取消在拿到令牌之前就来了
    if (_cancelled) cancel.cancel();
    final stamp = '$kTempPrefix$pid-${DateTime.now().microsecondsSinceEpoch}-';
    _running.add(stamp);
    try {
      return await _run(frames, cancel, stamp);
    } on RawDecodeCancelled {
      return null;
    } catch (_) {
      if (_cancelled) return null;
      rethrow;
    } finally {
      for (final frame in frames) {
        _native.free(frame);
      }
      _running.remove(stamp);
      _cancel = null;
      cancel.dispose();
    }
  }

  Future<RawMergeOutput?> _run(List<RawMergeFrame> frames, RawMergeCancel cancel, String stamp) async {
    final n = paths.length;
    debugPrint('[RawMerge] Merging $n photos');

    // 不解码就知道的：不收的、放不到一起的、内存和盘不够的、存不下结果的，不开始
    final infos = <RawMergeInfo>[];
    for (final path in paths) {
      infos.add(await _guard(path, () => _native.probe(path)));
      if (_cancelled) return null;
      if (!infos.last.matches(infos.first)) throw const RawMergeMismatchException();
    }
    final width = infos.first.width, height = infos.first.height;
    _ensureMemory(width, height);
    // 结果存在第一张旁边，那里要建得了文件（写保护的卡、只读的网络盘）
    await NewFile.create(dir: p.dirname(paths.first), base: stamp, extension: 'dng', write: (file) => file.delete());
    await clearLeftovers(tempDir: _tempDir);
    final temp = Directory(p.join((await _tempDir()).path, kTempFolder));
    await temp.create(recursive: true);
    final outputDir = p.dirname(paths.first);
    _ensureDisk(temp.path, outputDir, width * height);
    if (sameExposure(infos) && !await _ask(0, 'hdrMergeSameExposure')) return null;

    for (final (i, path) in paths.indexed) {
      void report(double part) =>
          _report(kProgressDecodeEnd * (i + part) / n, 'hdrMergeDecoding', args: ['${i + 1}', '$n']);
      report(0);
      final frame = await _guard(
        path,
        () => RawDecodeSlot.instance.run(
          () => _native.decode(
            path,
            p.join(temp.path, '$stamp$i.tmp'),
            cancel: cancel,
            onProgress: (stage, done, total) {
              if (_cancelled) return;
              report(switch (stage) {
                kRawMergeStageDevelop => 0.3,
                kRawMergeStageStore => 0.8 + 0.2 * (total > 0 ? done / total : 0),
                _ => 0,
              });
            },
          ),
          preemptsIdle: true,
        ),
      );
      frames.add(frame);
      if (_cancelled) return null;
      debugPrint('[RawMerge] Decoded ${i + 1}/$n: ${frame.info.width}x${frame.info.height}');
    }

    _report(kProgressDecodeEnd, 'hdrAlignConverting');
    final plan = await _native.plan(frames);
    if (_cancelled) return null;
    final levels = <List<GrayLevel>>[];
    for (final (i, frame) in frames.indexed) {
      final gray = await _native.gray(frame, 1 / plan.exposure[i]);
      if (_cancelled) return null;
      levels.add([for (final level in gray) _level(level, width, height)]);
    }
    final matrices = await _align(levels, plan.reference, width, height);
    levels.clear();
    if (_cancelled) return null;
    final unaligned = matrices.where((m) => m == null).length;
    debugPrint('[RawMerge] Reference ${plan.reference + 1}, exposures ${plan.exposure}, $unaligned not aligned');
    for (final (i, m) in matrices.indexed) {
      if (m != null && i != plan.reference) debugPrint('[RawMerge] ${i + 1} -> reference: $m');
    }
    if (unaligned > 0 && !await _ask(kProgressAlignEnd, 'hdrMergeUnaligned', args: ['$unaligned'])) return null;

    _report(kProgressAlignEnd, 'hdrMergeFusing');
    RawMergeResult? result;
    final note = File(p.join(temp.path, '$stamp$kNoteSuffix'));
    RandomAccessFile? held;
    final File file;
    try {
      file = await NewFile.create(
        dir: outputDir,
        base: '${p.basenameWithoutExtension(paths.first)}_HDR',
        extension: 'dng',
        isTaken: (path) => File(SidecarV2Io.sidecarPath(path)).exists(),
        write: (file) async {
          // 先写到旁边的临时名字，写完、刷到盘上之后再换成占好的名字
          final part = File(partPath(file.path));
          held = await _leaveNote(note, file.path, part.path);
          try {
            result = await _native.run(
              frames,
              matrices: matrices,
              deghost: deghost.index,
              threads: _threads,
              outputPath: part.path,
              cancel: cancel,
              onProgress: (stage, done, total) {
                if (_cancelled || stage != kRawMergeStageMerge || total <= 0) return;
                _report(kProgressAlignEnd + (kProgressFusionEnd - kProgressAlignEnd) * done / total, 'hdrMergeFusing');
              },
            );
            if (_cancelled) throw const RawDecodeCancelled();
            _report(kProgressSaveStart, 'hdrMergeSaving', cancellable: false);
            await part.rename(file.path);
          } catch (_) {
            try {
              if (await part.exists()) await part.delete();
            } catch (_) {}
            rethrow;
          }
        },
      );
    } finally {
      // 到这里占着的名字已经是成品，或者已经删掉了
      await _dropNote(note, held);
    }
    debugPrint('[RawMerge] Saved ${file.path}');
    _report(1, 'hdrMergeComplete', cancellable: false);
    return (file: file, result: result!);
  }

  /// 打不开、解不出的、不收的那一张记上是哪一张；取消原样抛
  Future<T> _guard<T>(String path, Future<T> Function() body) async {
    try {
      return await body();
    } on RawDecodeCancelled {
      rethrow;
    } on RawMergeUnsupportedException catch (e) {
      throw RawMergeUnsupportedException(e.kind, e.message, path: path);
    } catch (e) {
      throw HdrDecodeException(path, e);
    }
  }

  static GrayLevel _level(RawMergeGray gray, int width, int height) {
    final data = Float32List(gray.data.length);
    for (var i = 0; i < data.length; i++) {
      data[i] = gray.data[i] / 255;
    }
    return GrayLevel(data, gray.width, gray.height, width / gray.width, height / gray.height);
  }

  void _ensureMemory(int width, int height) {
    final available = _availableMemory();
    if (available == null) return;
    final required = estimateBytes(width, height, paths.length, _threads);
    final reserve = Platform.isAndroid ? SrService.kSrMemoryReserveAndroid : SrService.kSrMemoryReserveDesktop;
    if (required + reserve > available) {
      throw HdrNotEnoughMemoryException(requiredBytes: required, availableBytes: available, reserveBytes: reserve);
    }
  }

  /// 临时文件和结果各自够不够；两个文件夹剩的地方一样多时当作同一个盘，要够放两样
  void _ensureDisk(String tempDir, String outputDir, int pixels) {
    final forTemp = pixels * kBytesTemp * paths.length, forOutput = pixels * kBytesOutput;
    final inTemp = _native.freeSpace(tempDir), inOutput = _native.freeSpace(outputDir);
    final together = inTemp != null && inTemp == inOutput;
    void need(String dir, int? free, int bytes) {
      if (free != null && free < bytes) {
        throw RawMergeNotEnoughDiskException(dir: dir, requiredBytes: bytes, availableBytes: free);
      }
    }

    need(tempDir, inTemp, together ? forTemp + forOutput : forTemp);
    need(outputDir, inOutput, forOutput);
  }

  /// 停下来问一句，等 [goOn] 或 [cancel]；取消了回 false
  Future<bool> _ask(double value, String key, {List<String>? args}) {
    final answer = _answer = Completer<bool>();
    _report(value, key, args: args, asks: true);
    return answer.future;
  }

  void _report(double value, String key, {List<String>? args, bool cancellable = true, bool asks = false}) =>
      progress.value = (value: value, text: tr(key, args: args), cancellable: cancellable, asks: asks);
}
