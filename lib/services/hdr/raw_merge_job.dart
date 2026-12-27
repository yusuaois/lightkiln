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
import '../debug/file_facts.dart';
import '../debug/task_log.dart';
import '../image/raw_full_decode.dart';
import '../sr/sr_service.dart';
import 'gray_level.dart';
import 'hdr_merge_job.dart';
import 'image_alignment_service.dart';

/// The photos cannot be merged: kind, camera, size or mosaic pattern differ.
class RawMergeMismatchException implements Exception {
  const RawMergeMismatchException();
  @override
  String toString() => 'RAW merge: the photos differ in camera, size or sensor layout';
}

/// Not enough disk space for the temporary files and the result. The merge was not started.
class RawMergeNotEnoughDiskException implements Exception {
  const RawMergeNotEnoughDiskException({required this.dir, required this.requiredBytes, required this.availableBytes});
  final String dir;
  final int requiredBytes, availableBytes;
  @override
  String toString() =>
      'RAW merge: not enough disk space in $dir (needs ${requiredBytes >> 20} MB, ${availableBytes >> 20} MB free)';
}

/// Strength of deghosting.
enum RawMergeDeghost { off, low, medium, high }

/// The merged file and the native result (histogram, exposures, moved fraction).
typedef RawMergeOutput = ({File file, RawMergeResult result});

/// Estimates the matrix of each photo to the reference. `levels[i]` holds the reduced levels
/// `[fine, coarse]` of photo i. Null for photos that cannot be aligned.
typedef RawMergeAlign =
    Future<List<List<double>?>> Function(List<List<GrayLevel>> levels, int reference, int width, int height);

/// A RAW merge: checks kind, size, camera, memory and disk space, decodes photo by photo (full-size
/// linear values go to temporary files), aligns, and merges to a DNG with a wide range next to the
/// first photo.
///
/// Asks before it goes on when all exposures are equal or photos cannot be aligned. The pixels are
/// on the native side, and a cancel takes effect at its next checkpoint. However it ends, the
/// photos are freed and temporary files deleted.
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

  /// 2 to [kRawMergeMaxFrames] photos. The first decides the folder and the name.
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

  late final _log = TaskLog('[RawMerge] merge', [...paths.map(logName), 'deghosting ${deghost.name}'].join(', '));
  bool _cancelled = false;
  RawMergeCancel? _cancel;
  Completer<bool>? _answer;

  /// Subfolder of the temporary folder, and prefix of the file names in it.
  static const kTempFolder = 'raw_merge', kTempPrefix = 'lightkiln-merge-';

  /// Suffix of the note that records where the result goes, and of the result while it is being
  /// written. The latter keeps an image extension, because Android media folders refuse others.
  static const kNoteSuffix = 'out.txt', kPartSuffix = '.part.dng';

  /// Name used for the result [claimed] until it is complete.
  static String partPath(String claimed) => '${p.withoutExtension(claimed)}$kPartSuffix';

  /// Prefixes of the temporary files of running merges.
  static final _running = <String>{};

  /// Bytes per pixel: peak while decoding a photo; reduced photo kept in memory (plus the gray
  /// levels for the alignment); temporary file per photo; largest possible result (three half
  /// floats, incompressible).
  static const kBytesDecode = 16, kGrayBytes = 12 << 20, kBytesTemp = 6, kBytesOutput = 6;
  static const kBytesSmall = 0.75;

  /// Estimated memory in bytes for merging [count] photos of [width]×[height]: the larger of
  /// decoding the last photo and merging.
  ///
  /// While merging, each thread holds a band of 256 rows with 8 + 4 × count bytes per pixel, plus
  /// 64 MB in total.
  static int estimateBytes(int width, int height, int count, int threads) {
    final pixels = width * height;
    final small = (pixels * kBytesSmall).ceil() + kGrayBytes;
    final decoding = pixels * kBytesDecode + (count - 1) * small;
    final merging = count * small + threads * 256 * width * (8 + 4 * count) + (64 << 20);
    return math.max(decoding, merging);
  }

  /// Exposures (shutter × ISO ÷ aperture²) within this ratio count as equal. The smallest camera
  /// step is 1/3 EV, a ratio of 1.26.
  static const kSameExposure = 1.2;

  /// Whether the metadata shows equal exposures. False when shutter or ISO of a photo is unknown.
  static bool sameExposure(List<RawMergeInfo> infos) {
    final exposures = [for (final i in infos) i.shutter * i.iso / (i.aperture > 0 ? i.aperture * i.aperture : 1)];
    final least = exposures.reduce(math.min);
    return least > 0 && exposures.reduce(math.max) < least * kSameExposure;
  }

  /// Deletes temporary files left by a crash or kill.
  ///
  /// Only files in [kTempFolder] with the prefix [kTempPrefix] that belong to no running merge. A
  /// note among them also leads to an unfinished result next to the photos. Runs before every
  /// merge, and can run at startup.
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

  /// Cleans up by the two names in [note]: the claimed name and the one used while writing.
  ///
  /// Deletes a partial file, and the claimed one only while it is empty, because with content it is
  /// a finished result. Ignores an incomplete note. Returns false and does nothing when another
  /// running app holds the lock.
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

  /// Records the claimed name and the one used while writing, before the result is written.
  ///
  /// The file stays open and locked until the write ends, and is then deleted. If the app is killed
  /// in between, [clearLeftovers] uses it. A failure does not stop the merge.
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

  /// Default alignment: runs [ImageAlignmentService.estimate] in an isolate.
  static Future<List<List<double>?>> alignInIsolate(
    List<List<GrayLevel>> levels,
    int reference,
    int width,
    int height,
  ) => Isolate.run(
    () => ImageAlignmentService.estimate(levels: levels, reference: reference, width: width, height: height),
  );

  /// Continues: photos that could not be aligned are merged as they are. Does nothing when not
  /// asked.
  @override
  void goOn() {
    final answer = _answer;
    _answer = null;
    answer?.complete(true);
  }

  /// Cancels at any time before the final rename: [run] returns null and leaves no file. Returns
  /// false when it is too late.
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

  /// Returns the saved file and the result, or null when cancelled.
  ///
  /// Throws [RawMergeUnsupportedException], [RawMergeMismatchException],
  /// [HdrNotEnoughMemoryException], [RawMergeNotEnoughDiskException], [HdrDecodeException] for a
  /// photo that cannot be opened or decoded, or an error of the merge or save.
  @override
  Future<RawMergeOutput?> run() async {
    final frames = <RawMergeFrame>[];
    final cancel = _cancel = _native.newCancel();
    // Cancelled before the token existed.
    if (_cancelled) cancel.cancel();
    final stamp = '$kTempPrefix$pid-${DateTime.now().microsecondsSinceEpoch}-';
    _running.add(stamp);
    try {
      final output = await _run(frames, cancel, stamp);
      output == null ? _log.cancelled() : _log.done();
      return output;
    } catch (e, stack) {
      if (_cancelled || e is RawDecodeCancelled) {
        _log.cancelled();
        return null;
      }
      _log.failed(e, stack);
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
    _log.stage('check');

    // Checks that need no decoding: unsupported or different photos, too little memory or disk
    // space, no place for the result.
    final infos = <RawMergeInfo>[];
    for (final path in paths) {
      infos.add(await _guard(path, () => _native.probe(path)));
      if (_cancelled) return null;
      debugPrint('[RawMerge] ${logName(path)}: ${infos.last}');
      if (!infos.last.matches(infos.first)) throw const RawMergeMismatchException();
    }
    final width = infos.first.width, height = infos.first.height;
    _ensureMemory(width, height);
    // The result goes next to the first photo, so files must be allowed there (write-protected
    // cards, read-only shares).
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
        isTaken: SidecarV2Io.exists,
        write: (file) async {
          // Write under a temporary name, flush to disk, then rename to the claimed one.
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
      // By now the claimed name is a finished file or was deleted.
      await _dropNote(note, held);
    }
    _report(1, 'hdrMergeComplete', cancellable: false);
    _log.detail =
        '${logName(file.path)}, ${(result!.movedShare * 100).round()}% moved'
        '${result!.deghostDropped ? ', deghosting left out' : ''}';
    return (file: file, result: result!);
  }

  /// Adds the path to errors of a photo that cannot be opened, decoded or merged. A cancel passes
  /// through.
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

  /// Checks the space for temporary files and the result.
  ///
  /// Two folders with the same free space count as one drive that must hold both.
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

  /// Asks and waits for [goOn] or [cancel]. Returns false when cancelled.
  Future<bool> _ask(double value, String key, {List<String>? args}) {
    final answer = _answer = Completer<bool>();
    _report(value, key, args: args, asks: true);
    return answer.future;
  }

  void _report(double value, String key, {List<String>? args, bool cancellable = true, bool asks = false}) {
    logMergeProgress(_log, value, key);
    progress.value = (value: value, text: tr(key, args: args), cancellable: cancellable, asks: asks);
  }
}
