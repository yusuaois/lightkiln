// Fake native layer for the RAW merge.
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import 'package:lightkiln/native/raw_bridge.dart';
import 'package:lightkiln/native/raw_merge.dart';
import 'package:lightkiln/services/hdr/raw_merge_job.dart';

const kFakeRawWidth = 6000, kFakeRawHeight = 4000;

class FakeRawMergeCancel implements RawMergeCancel {
  final requested = Completer<void>();
  bool disposed = false;

  @override
  void cancel() {
    if (!requested.isCompleted) requested.complete();
  }

  @override
  void dispose() => disposed = true;
}

/// Fake native layer that records every call.
///
/// Decoding creates a real temporary file and [free] deletes it. A step listed in [held] waits to
/// be released; when cancelled it ends with [RawDecodeCancelled], like the real one.
class FakeRawMergeNative implements RawMergeNative {
  final log = <String>[];
  final infos = <String, RawMergeInfo>{};
  final fails = <String, Exception>{};
  final held = <String, Completer<void>>{};
  final alive = <int, String>{};
  final cancels = <FakeRawMergeCancel>[];
  final gains = <double>[];

  /// Small files in the temporary folder that record where the result is written, as they are when
  /// the merge step starts (name → content).
  final notes = <String, String>{};
  List<List<double>?>? matrices;
  int? freeTemp, freeOutput;
  var exposure = const [4.0, 1.0, 0.25];

  /// Values of the merge result.
  var histogram = List.filled(194, 1);
  var deghostDropped = false;
  double baselineExposure = 2;
  int _next = 1;

  static RawMergeInfo info({
    int width = kFakeRawWidth,
    int height = kFakeRawHeight,
    String model = 'X',
    RawMergeKind kind = RawMergeKind.mosaic,
    double iso = 0,
    double shutter = 0,
    double aperture = 0,
  }) => RawMergeInfo(
    kind: kind,
    width: width,
    height: height,
    flip: 0,
    pattern: 7,
    make: 'Lightkiln',
    model: model,
    iso: iso,
    shutter: shutter,
    aperture: aperture,
  );

  Future<void> _step(String key, RawMergeCancel? cancel) async {
    log.add(key);
    final requested = (cancel as FakeRawMergeCancel?)?.requested;
    if (requested != null && requested.isCompleted) throw const RawDecodeCancelled();
    final hold = held[key];
    if (hold != null) {
      await Future.any([hold.future, if (requested != null) requested.future]);
      if (requested != null && requested.isCompleted) throw const RawDecodeCancelled();
    }
    if (fails[key] case final error?) throw error;
  }

  @override
  RawMergeCancel newCancel() {
    cancels.add(FakeRawMergeCancel());
    return cancels.last;
  }

  @override
  Future<RawMergeInfo> probe(String path) async {
    final name = p.basename(path);
    await _step('probe $name', null);
    return infos[name] ?? info();
  }

  @override
  Future<RawMergeFrame> decode(
    String path,
    String tempPath, {
    required RawMergeCancel cancel,
    RawMergeStage? onProgress,
  }) async {
    final name = p.basename(path);
    File(tempPath).writeAsBytesSync([1, 2, 3]);
    try {
      onProgress?.call(kRawMergeStageDevelop, 0, 0);
      await _step('decode $name', cancel);
      onProgress?.call(kRawMergeStageStore, kFakeRawHeight, kFakeRawHeight);
    } catch (_) {
      File(tempPath).deleteSync();
      rethrow;
    }
    alive[_next] = tempPath;
    return RawMergeFrame(_next++, infos[name] ?? info());
  }

  @override
  Future<RawMergePlan> plan(List<RawMergeFrame> frames) async {
    await _step('plan', null);
    return RawMergePlan(
      reference: 1,
      exposure: exposure.sublist(0, frames.length),
      measured: [for (final _ in frames) true],
    );
  }

  @override
  Future<List<RawMergeGray>> gray(RawMergeFrame frame, double gain) async {
    log.add('gray ${frame.address}');
    gains.add(gain);
    return [
      (data: Uint8List(24 * 16)..fillRange(0, 24 * 16, 128), width: 24, height: 16),
      (data: Uint8List(6 * 4)..fillRange(0, 6 * 4, 128), width: 6, height: 4),
    ];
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
  }) async {
    this.matrices = matrices;
    for (final entry in File(alive.values.first).parent.listSync()) {
      final name = p.basename(entry.path);
      if (name.endsWith(RawMergeJob.kNoteSuffix)) notes[name] = _noteText(entry as File);
    }
    File(outputPath).writeAsBytesSync([9, 9, 9, 9]);
    try {
      onProgress?.call(kRawMergeStageMerge, kFakeRawHeight ~/ 2, kFakeRawHeight);
      await _step('run ${p.basename(outputPath)} deghost $deghost', cancel);
    } catch (_) {
      File(outputPath).deleteSync();
      rethrow;
    }
    return RawMergeResult(
      reference: 1,
      exposure: exposure.sublist(0, frames.length),
      measured: [for (final _ in frames) true],
      histogram: histogram,
      movedShare: 0.02,
      deghostDropped: deghostDropped,
      baselineExposure: baselineExposure,
    );
  }

  /// Content of the small file. On Windows another handle cannot read a locked file, so only the
  /// fact that it is locked and its length are reported.
  static String _noteText(File note) {
    try {
      return note.readAsStringSync();
    } on FileSystemException {
      return lockedNote(note.lengthSync());
    }
  }

  static String lockedNote(int bytes) => 'locked, $bytes bytes';

  @override
  void free(RawMergeFrame frame) {
    log.add('free ${frame.address}');
    File(alive.remove(frame.address)!).deleteSync();
  }

  @override
  int? freeSpace(String dir) => p.basename(dir) == RawMergeJob.kTempFolder ? freeTemp : freeOutput;
}
