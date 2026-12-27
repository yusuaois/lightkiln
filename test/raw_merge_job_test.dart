// 一次 RAW 合成（假的原生层）：不该开始的不开始，次序对，随时能取消，怎么结束都不留临时文件和半个结果

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'package:e4pix/native/raw_bridge.dart';
import 'package:e4pix/native/raw_merge.dart';
import 'package:e4pix/services/hdr/gray_level.dart';
import 'package:e4pix/services/hdr/hdr_merge_job.dart';
import 'package:e4pix/services/hdr/raw_merge_job.dart';
import 'package:e4pix/services/sr/sr_service.dart';

const _w = 6000, _h = 4000;

class _Cancel implements RawMergeCancel {
  final requested = Completer<void>();
  bool disposed = false;

  @override
  void cancel() {
    if (!requested.isCompleted) requested.complete();
  }

  @override
  void dispose() => disposed = true;
}

/// 假的原生层：记下每一次调用；解码真的建一个临时文件、[free] 真的删；[held] 里的那一步要等放行（取消时以
/// [RawDecodeCancelled] 结束，和真的一样）
class _Native implements RawMergeNative {
  final log = <String>[];
  final infos = <String, RawMergeInfo>{};
  final fails = <String, Exception>{};
  final held = <String, Completer<void>>{};
  final alive = <int, String>{};
  final cancels = <_Cancel>[];
  final gains = <double>[];

  /// 合成那一步开始时，临时文件夹里记着结果写到哪里的小文件（名字 → 内容）
  final notes = <String, String>{};
  List<List<double>?>? matrices;
  int? freeTemp, freeOutput;
  var exposure = const [4.0, 1.0, 0.25];
  int _next = 1;

  static RawMergeInfo info({
    int width = _w,
    int height = _h,
    String model = 'X',
    RawMergeKind kind = RawMergeKind.mosaic,
  }) => RawMergeInfo(kind: kind, width: width, height: height, flip: 0, pattern: 7, make: 'E4pix', model: model);

  Future<void> _step(String key, RawMergeCancel? cancel) async {
    log.add(key);
    final requested = (cancel as _Cancel?)?.requested;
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
    cancels.add(_Cancel());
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
      onProgress?.call(kRawMergeStageStore, _h, _h);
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
      onProgress?.call(kRawMergeStageMerge, _h ~/ 2, _h);
      await _step('run ${p.basename(outputPath)} deghost $deghost', cancel);
    } catch (_) {
      File(outputPath).deleteSync();
      rethrow;
    }
    return RawMergeResult(
      reference: 1,
      exposure: exposure.sublist(0, frames.length),
      measured: [for (final _ in frames) true],
      histogram: List.filled(194, 1),
      movedShare: 0.02,
      deghostDropped: false,
      baselineExposure: 2,
    );
  }

  /// 小文件里写的东西。Windows 上锁着的文件别的句柄读不了：只说得出它锁着、有多长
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

void main() {
  late Directory dir;
  late _Native native;
  var aligned = <List<double>?>[];
  var alignCalls = 0;
  const identity = [1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0];
  const shifted = [1.0, 0.0, 3.0, 0.0, 1.0, -2.0, 0.0, 0.0, 1.0];

  setUp(() {
    dir = Directory.systemTemp.createTempSync('e4pix_raw_merge_');
    Directory(p.join(dir.path, 'photos')).createSync();
    native = _Native();
    aligned = [shifted, identity, identity];
    alignCalls = 0;
  });
  tearDown(() => dir.deleteSync(recursive: true));

  List<String> photos() =>
      [for (final e in Directory(p.join(dir.path, 'photos')).listSync()) p.basename(e.path)]..sort();
  List<String> temps() {
    final temp = Directory(p.join(dir.path, 'tmp', RawMergeJob.kTempFolder));
    return temp.existsSync() ? ([for (final e in temp.listSync()) p.basename(e.path)]..sort()) : [];
  }

  RawMergeJob job(
    List<String> names, {
    int? Function()? availableMemory,
    RawMergeDeghost deghost = RawMergeDeghost.medium,
  }) => RawMergeJob(
    [for (final name in names) p.join(dir.path, 'photos', name)],
    deghost: deghost,
    native: native,
    align: (levels, reference, width, height) async {
      alignCalls++;
      expect(levels, hasLength(names.length));
      expect(reference, 1);
      expect((width, height), (_w, _h));
      final [GrayLevel fine, GrayLevel coarse] = levels.first;
      expect((fine.width, fine.height, fine.scaleX, fine.scaleY), (24, 16, _w / 24, _h / 16));
      expect((coarse.width, coarse.height), (6, 4));
      expect(fine.data.first, closeTo(128 / 255, 1e-6));
      return aligned.sublist(0, names.length);
    },
    availableMemory: availableMemory ?? () => null,
    tempDir: () async => Directory(p.join(dir.path, 'tmp')),
    threads: 4,
  );

  /// 等到进度满足 [test]
  Future<void> until(RawMergeJob job, bool Function(HdrMergeProgress) test) async {
    if (test(job.progress.value)) return;
    final done = Completer<void>();
    void check() {
      if (!done.isCompleted && test(job.progress.value)) done.complete();
    }

    job.progress.addListener(check);
    await done.future;
    job.progress.removeListener(check);
  }

  /// 等到假的原生层走到 [key] 这一步
  Future<void> reached(String key) async {
    while (!native.log.contains(key)) {
      await Future<void>.delayed(Duration.zero);
    }
  }

  void expectNothingLeft() {
    expect(native.alive, isEmpty);
    expect(temps(), isEmpty);
    expect(photos(), isEmpty);
    expect(native.cancels.single.disposed, isTrue);
  }

  test('次序：先都看一遍，一张一张解，定参考张，对齐，合成，放掉；结果存在第一张旁边', () async {
    final j = job(['a.dng', 'b.dng', 'c.dng']);
    final values = <double>[];
    j.progress.addListener(() => values.add(j.progress.value.value));
    final output = await j.run();
    expect(native.log, [
      'probe a.dng',
      'probe b.dng',
      'probe c.dng',
      'decode a.dng',
      'decode b.dng',
      'decode c.dng',
      'plan',
      'gray 1',
      'gray 2',
      'gray 3',
      'run a_HDR.part.dng deghost 2',
      'free 1',
      'free 2',
      'free 3',
    ]);
    // 灰度小图按 1 ÷ 曝光拉平
    expect(native.gains, [0.25, 1.0, 4.0]);
    expect(alignCalls, 1);
    expect(native.matrices, [shifted, identity, identity]);
    expect(p.basename(output!.file.path), 'a_HDR.dng');
    expect(output.file.readAsBytesSync(), [9, 9, 9, 9]);
    expect(output.result.reference, 1);
    expect(output.result.histogram, hasLength(194));
    expect(photos(), ['a_HDR.dng']);
    expect(temps(), isEmpty);
    expect(native.alive, isEmpty);
    expect(native.cancels.single.disposed, isTrue);
    // 写结果的时候，临时文件夹里记着它占的名字和写完之前用的名字
    final photo = p.join(dir.path, 'photos', 'a_HDR');
    expect(native.notes.keys.single, startsWith(RawMergeJob.kTempPrefix));
    final text = '$photo.dng\n$photo.part.dng\n';
    expect(native.notes.values.single, Platform.isWindows ? _Native.lockedNote(utf8.encode(text).length) : text);
    // 进度只往前走，到 1 为止；跑完了不能再取消
    expect(values, orderedEquals([...values]..sort()));
    expect(j.progress.value.value, 1);
    expect(j.progress.value.cancellable, isFalse);
    expect(j.cancel(), isFalse);
  });

  test('名字被占了往下排；旁边有同名的编辑文件也算占了', () async {
    File(p.join(dir.path, 'photos', 'a_HDR.dng')).writeAsBytesSync([0]);
    final output = await job(['a.dng', 'b.dng'], deghost: RawMergeDeghost.off).run();
    expect(p.basename(output!.file.path), 'a_HDR_1.dng');
    expect(native.log, contains('run a_HDR_1.part.dng deghost 0'));
    expect(File(p.join(dir.path, 'photos', 'a_HDR.dng')).readAsBytesSync(), [0]);
    expect(photos(), ['a_HDR.dng', 'a_HDR_1.dng']);
  });

  group('开始之前', () {
    test('有不收的种类：不解码，说明是哪一种、哪一张', () async {
      native.fails['probe b.dng'] = const RawMergeUnsupportedException(RawMergeKind.downsized, 'downsized');
      await expectLater(
        job(['a.dng', 'b.dng', 'c.dng']).run(),
        throwsA(
          isA<RawMergeUnsupportedException>()
              .having((e) => e.kind, 'kind', RawMergeKind.downsized)
              .having((e) => p.basename(e.path!), 'path', 'b.dng')
              .having((e) => e.message, 'message', 'downsized'),
        ),
      );
      expect(native.log, ['probe a.dng', 'probe b.dng']);
      expectNothingLeft();
    });

    test('打不开的那一张：说是哪一张', () async {
      native.fails['probe b.dng'] = const RawMergeException(-100009, 'Input/output error');
      await expectLater(
        job(['a.dng', 'b.dng']).run(),
        throwsA(isA<HdrDecodeException>().having((e) => p.basename(e.path), 'path', 'b.dng')),
      );
      expectNothingLeft();
    });

    for (final (name, other) in [
      ('尺寸', _Native.info(width: _w - 2)),
      ('机身', _Native.info(model: 'Y')),
      ('种类', _Native.info(kind: RawMergeKind.mono)),
    ]) {
      test('$name不一样：不解码', () async {
        native.infos['c.dng'] = other;
        await expectLater(job(['a.dng', 'b.dng', 'c.dng']).run(), throwsA(isA<RawMergeMismatchException>()));
        expect(native.log.where((l) => l.startsWith('decode')), isEmpty);
        expectNothingLeft();
      });
    }

    test('内存不够：不解码；够的时候照常', () async {
      final required = RawMergeJob.estimateBytes(_w, _h, 3, 4);
      const reserve = SrService.kSrMemoryReserveDesktop;
      await expectLater(
        job(['a.dng', 'b.dng', 'c.dng'], availableMemory: () => required + reserve - 1).run(),
        throwsA(
          isA<HdrNotEnoughMemoryException>()
              .having((e) => e.requiredBytes, 'required', required)
              .having((e) => e.reserveBytes, 'reserve', reserve),
        ),
      );
      expect(native.log.where((l) => l.startsWith('decode')), isEmpty);
      expectNothingLeft();
      native = _Native();
      expect(await job(['a.dng', 'b.dng', 'c.dng'], availableMemory: () => required + reserve).run(), isNotNull);
    });

    test('内存的估计：解一张的峰值加上已经解好的几张的小图，和合成时的，取大的', () {
      const pixels = _w * _h;
      const small = pixels * 3 ~/ 4 + (12 << 20);
      // 张数少：解码时最高
      expect(RawMergeJob.estimateBytes(_w, _h, 3, 4), pixels * 16 + 2 * small);
      // 线程多：合成时最高
      expect(RawMergeJob.estimateBytes(_w, _h, 9, 64), 9 * small + 64 * 256 * _w * (8 + 4 * 9) + (64 << 20));
      expect(RawMergeJob.estimateBytes(_w, _h, 5, 4) - RawMergeJob.estimateBytes(_w, _h, 4, 4), small);
    });

    test('盘上放不下临时文件：不解码，说清楚要多少、有多少', () async {
      const need = _w * _h * 6 * 3;
      native.freeTemp = need - 1;
      native.freeOutput = 1 << 40;
      await expectLater(
        job(['a.dng', 'b.dng', 'c.dng']).run(),
        throwsA(
          isA<RawMergeNotEnoughDiskException>()
              .having((e) => e.requiredBytes, 'required', need)
              .having((e) => e.availableBytes, 'available', need - 1)
              .having((e) => p.basename(e.dir), 'dir', RawMergeJob.kTempFolder),
        ),
      );
      expect(native.log.where((l) => l.startsWith('decode')), isEmpty);
      expectNothingLeft();
    });

    test('盘上放不下结果；两处剩的一样多时当作同一个盘，要放得下两样', () async {
      const output = _w * _h * 6, temp = _w * _h * 6 * 2;
      native.freeTemp = 1 << 40;
      native.freeOutput = output - 1;
      await expectLater(
        job(['a.dng', 'b.dng']).run(),
        throwsA(isA<RawMergeNotEnoughDiskException>().having((e) => p.basename(e.dir), 'dir', 'photos')),
      );
      native = _Native()
        ..freeTemp = temp + output - 1
        ..freeOutput = temp + output - 1;
      await expectLater(
        job(['a.dng', 'b.dng']).run(),
        throwsA(isA<RawMergeNotEnoughDiskException>().having((e) => e.requiredBytes, 'required', temp + output)),
      );
      native = _Native()
        ..freeTemp = temp + output
        ..freeOutput = temp + output;
      expect(await job(['a.dng', 'b.dng']).run(), isNotNull);
    });

    test('照片所在的文件夹里建不了文件：不解码', () async {
      final photos = Directory(p.join(dir.path, 'photos'))..deleteSync();
      await expectLater(job(['a.dng', 'b.dng']).run(), throwsA(isA<FileSystemException>()));
      expect(native.log, ['probe a.dng', 'probe b.dng']);
      photos.createSync();
      expectNothingLeft();
    });

    test('上一次留下的临时文件先扫掉：只扫自己的文件夹里带前缀的', () async {
      final temp = Directory(p.join(dir.path, 'tmp', RawMergeJob.kTempFolder))..createSync(recursive: true);
      File(p.join(temp.path, '${RawMergeJob.kTempPrefix}1-2-0.tmp')).writeAsBytesSync([1]);
      File(p.join(temp.path, 'something-else.bin')).writeAsBytesSync([1]);
      File(p.join(dir.path, 'tmp', '${RawMergeJob.kTempPrefix}outside.tmp')).writeAsBytesSync([1]);
      expect(await job(['a.dng', 'b.dng']).run(), isNotNull);
      expect(temps(), ['something-else.bin']);
      expect(File(p.join(dir.path, 'tmp', '${RawMergeJob.kTempPrefix}outside.tmp')).existsSync(), isTrue);
    });
  });

  group('应用在写结果的时候被杀掉，留在照片旁边的', () {
    late Directory temp;
    late String photo;
    File note(String name) => File(p.join(temp.path, '${RawMergeJob.kTempPrefix}77-1-$name'));
    setUp(() {
      temp = Directory(p.join(dir.path, 'tmp', RawMergeJob.kTempFolder))..createSync(recursive: true);
      photo = p.join(dir.path, 'photos', 'a_HDR');
    });

    test('占着的空名字和写了一半的：下一次开始前都删掉，名字不往下排', () async {
      File('$photo.dng').createSync();
      File('$photo.part.dng').writeAsBytesSync([5, 5]);
      note(RawMergeJob.kNoteSuffix).writeAsStringSync('$photo.dng\n$photo.part.dng\n');
      final output = await job(['a.dng', 'b.dng']).run();
      expect(p.basename(output!.file.path), 'a_HDR.dng');
      expect(output.file.readAsBytesSync(), [9, 9, 9, 9]);
      expect(photos(), ['a_HDR.dng']);
      expect(temps(), isEmpty);
    });

    test('已经改过名的是成品：不动，只删掉那个小文件', () async {
      File('$photo.dng').writeAsBytesSync([7, 7, 7]);
      note(RawMergeJob.kNoteSuffix).writeAsStringSync('$photo.dng\n$photo.part.dng\n');
      await RawMergeJob.clearLeftovers(tempDir: () async => Directory(p.join(dir.path, 'tmp')));
      expect(File('$photo.dng').readAsBytesSync(), [7, 7, 7]);
      expect(photos(), ['a_HDR.dng']);
      expect(temps(), isEmpty);
      // 再合一次：排到下一个名字
      final output = await job(['a.dng', 'b.dng']).run();
      expect(p.basename(output!.file.path), 'a_HDR_1.dng');
      expect(File('$photo.dng').readAsBytesSync(), [7, 7, 7]);
    });

    test('没写全的、对不上的小文件：照片旁边什么都不动', () async {
      File('$photo.dng').createSync();
      File('$photo.part.dng').writeAsBytesSync([5, 5]);
      File(p.join(dir.path, 'photos', 'keep.dng')).createSync();
      // 第二行没写完；写完之前用的名字不是照占着的名字来的；不是两行
      note('a${RawMergeJob.kNoteSuffix}').writeAsStringSync('$photo.dng\n$photo.part.dn');
      note('b${RawMergeJob.kNoteSuffix}').writeAsStringSync('$photo.dng\n${p.join(dir.path, 'photos', 'keep.dng')}\n');
      note('c${RawMergeJob.kNoteSuffix}').writeAsStringSync('$photo.dng\n');
      await RawMergeJob.clearLeftovers(tempDir: () async => Directory(p.join(dir.path, 'tmp')));
      expect(photos(), ['a_HDR.dng', 'a_HDR.part.dng', 'keep.dng']);
      expect(temps(), isEmpty);
    });

    test('正在跑的那一次的不动', () async {
      native.held['run a_HDR.part.dng deghost 2'] = Completer();
      final j = job(['a.dng', 'b.dng']);
      final result = j.run();
      await reached('run a_HDR.part.dng deghost 2');
      await RawMergeJob.clearLeftovers(tempDir: () async => Directory(p.join(dir.path, 'tmp')));
      expect(photos(), ['a_HDR.dng', 'a_HDR.part.dng']);
      expect(temps().where((name) => name.endsWith(RawMergeJob.kNoteSuffix)), hasLength(1));
      native.held['run a_HDR.part.dng deghost 2']!.complete();
      expect(await result, isNotNull);
      expect(photos(), ['a_HDR.dng']);
      expect(temps(), isEmpty);
    });
  });

  group('出错', () {
    test('解到一半有一张解不出：前面解好的放掉，说是哪一张', () async {
      native.fails['decode b.dng'] = const RawMergeException(-4, 'Corrupted data');
      await expectLater(
        job(['a.dng', 'b.dng', 'c.dng']).run(),
        throwsA(isA<HdrDecodeException>().having((e) => p.basename(e.path), 'path', 'b.dng')),
      );
      expect(native.log, containsAllInOrder(['decode a.dng', 'decode b.dng', 'free 1']));
      expect(native.log, isNot(contains('decode c.dng')));
      expectNothingLeft();
    });

    test('合成时出错：占着的名字和半个结果都删掉', () async {
      native.fails['run a_HDR.part.dng deghost 2'] = const RawMergeException(kRawErrMergeIo, 'Cannot write');
      await expectLater(
        job(['a.dng', 'b.dng']).run(),
        throwsA(isA<RawMergeException>().having((e) => e.code, 'code', kRawErrMergeIo)),
      );
      expectNothingLeft();
    });
  });

  group('取消', () {
    test('解码的时候：原生的调用停下来，不解后面的', () async {
      native.held['decode b.dng'] = Completer();
      final j = job(['a.dng', 'b.dng', 'c.dng']);
      final result = j.run();
      await reached('decode b.dng');
      expect(j.cancel(), isTrue);
      expect(await result, isNull);
      expect(native.log, isNot(contains('decode c.dng')));
      expect(native.cancels.single.requested.isCompleted, isTrue);
      expectNothingLeft();
    });

    test('开始之前就取消了', () async {
      final j = job(['a.dng', 'b.dng']);
      expect(j.cancel(), isTrue);
      expect(await j.run(), isNull);
      expect(native.log.where((l) => l.startsWith('decode')), isEmpty);
      expectNothingLeft();
    });

    test('合成的时候', () async {
      native.held['run a_HDR.part.dng deghost 2'] = Completer();
      final j = job(['a.dng', 'b.dng']);
      final result = j.run();
      await reached('run a_HDR.part.dng deghost 2');
      expect(photos(), ['a_HDR.dng', 'a_HDR.part.dng']);
      expect(j.cancel(), isTrue);
      expect(await result, isNull);
      expectNothingLeft();
    });
  });

  group('没能对齐', () {
    test('问一句，回答继续就照原样合', () async {
      aligned = [null, identity, null];
      final j = job(['a.dng', 'b.dng', 'c.dng']);
      final result = j.run();
      await until(j, (v) => v.asks);
      expect(j.progress.value.cancellable, isTrue);
      expect(native.log.where((l) => l.startsWith('run')), isEmpty);
      j.goOn();
      final output = await result;
      expect(output, isNotNull);
      expect(native.matrices, [null, identity, null]);
      expect(j.progress.value.asks, isFalse);
      expect(photos(), ['a_HDR.dng']);
    });

    test('不继续：取消，什么都不留', () async {
      aligned = [null, identity];
      final j = job(['a.dng', 'b.dng']);
      final result = j.run();
      await until(j, (v) => v.asks);
      expect(j.cancel(), isTrue);
      expect(await result, isNull);
      expect(native.log.where((l) => l.startsWith('run')), isEmpty);
      expectNothingLeft();
    });

    test('没有在问的时候「继续」什么都不做', () async {
      final j = job(['a.dng', 'b.dng']);
      j.goOn();
      expect(await j.run(), isNotNull);
    });
  });

  test('能不能放在一起：种类、尺寸、机身、马赛克的排列都一样才行', () {
    final a = _Native.info();
    expect(a.matches(_Native.info()), isTrue);
    expect(a.matches(_Native.info(height: _h - 2)), isFalse);
    expect(
      a.matches(
        const RawMergeInfo(
          kind: RawMergeKind.mosaic,
          width: _w,
          height: _h,
          flip: 6,
          pattern: 7,
          make: 'E4pix',
          model: 'X',
        ),
      ),
      isTrue,
    );
    expect(
      a.matches(
        const RawMergeInfo(
          kind: RawMergeKind.mosaic,
          width: _w,
          height: _h,
          flip: 0,
          pattern: 8,
          make: 'E4pix',
          model: 'X',
        ),
      ),
      isFalse,
    );
    expect(RawMergeKind.of(13), RawMergeKind.downsized);
    expect(RawMergeKind.of(99), RawMergeKind.fourColor);
  });
}
