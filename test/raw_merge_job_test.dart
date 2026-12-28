// One RAW merge with a fake native layer: it does not start when it should not, runs in the right
// order, can be canceled at any time, and never leaves temp files or half a result.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'package:lightkiln/native/raw_merge.dart';
import 'package:lightkiln/services/hdr/gray_level.dart';
import 'package:lightkiln/services/hdr/hdr_merge_job.dart';
import 'package:lightkiln/services/hdr/raw_merge_job.dart';
import 'package:lightkiln/services/sr/sr_service.dart';

import 'helpers/fake_raw_merge.dart';
import 'helpers/log_lines.dart';

const _w = kFakeRawWidth, _h = kFakeRawHeight;

void main() {
  late Directory dir;
  late FakeRawMergeNative native;
  var aligned = <List<double>?>[];
  var alignCalls = 0;
  const identity = [1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0];
  const shifted = [1.0, 0.0, 3.0, 0.0, 1.0, -2.0, 0.0, 0.0, 1.0];

  setUp(() {
    dir = Directory.systemTemp.createTempSync('lightkiln_raw_merge_');
    Directory(p.join(dir.path, 'photos')).createSync();
    native = FakeRawMergeNative();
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

  /// Waits until the progress satisfies [test].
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

  /// Waits until the fake native layer reaches step [key].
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

  test('order: check all, decode one by one, choose the reference, align, merge, release; the result is saved next to the first photo', () async {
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
    // The small gray images are evened out by 1 ÷ exposure.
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
    // While the result is written, the temp folder records the name it reserved and the name used
    // until it is finished.
    final photo = p.join(dir.path, 'photos', 'a_HDR');
    expect(native.notes.keys.single, startsWith(RawMergeJob.kTempPrefix));
    final text = '$photo.dng\n$photo.part.dng\n';
    final locked = FakeRawMergeNative.lockedNote(utf8.encode(text).length);
    expect(native.notes.values.single, Platform.isWindows ? locked : text);
    // Progress only goes forward, up to 1. A finished job can no longer be canceled.
    expect(values, orderedEquals([...values]..sort()));
    expect(j.progress.value.value, 1);
    expect(j.progress.value.cancellable, isFalse);
    expect(j.cancel(), isFalse);
  });

  test('the log has every photo, the steps and the result', () async {
    native.infos['a.dng'] = FakeRawMergeNative.info(iso: 100, shutter: 1 / 30, aperture: 5.6);
    final lines = await logLines(() => job(['a.dng', 'b.dng']).run());
    expect(
      [
        for (final line in lines)
          line
              .replaceAll(RegExp(r', \d+ MB used(, \d+ MB free)?'), '')
              .replaceAll(RegExp(r'\d+ ms'), '0 ms')
              .replaceAll(RegExp(r'\d+\.\d s \('), '0 s ('),
      ],
      [
        '[RawMerge] merge started: "a.dng", "b.dng", deghosting medium',
        '[RawMerge] "a.dng": Lightkiln X, mosaic, 6000x4000, 0.0333 s, ISO 100, f/5.6',
        startsWith('[RawMerge] "b.dng": '),
        startsWith('[RawMerge] Reference'),
        startsWith('[RawMerge] 1 -> reference'),
        matches(
          RegExp(
            r'^\[RawMerge\] merge done in 0 s \(check 0 ms, decode 0 ms, align 0 ms, merge 0 ms, save 0 ms\), '
            r'"a_HDR\.dng", \d+% moved$',
          ),
        ),
      ],
    );
  });

  test('exposure values that the file has as no number are logged as they are, and the photos are merged', () async {
    for (final name in ['a.dng', 'b.dng']) {
      native.infos[name] = FakeRawMergeNative.info(iso: double.nan, shutter: double.infinity, aperture: double.nan);
    }
    late final RawMergeOutput? output;
    final lines = await logLines(() async => output = await job(['a.dng', 'b.dng']).run());
    expect(lines, contains('[RawMerge] "a.dng": Lightkiln X, mosaic, 6000x4000, Infinity s, ISO NaN, f/NaN'));
    expect(p.basename(output!.file.path), 'a_HDR.dng');
  });

  test('a name in use moves on to the next one; an edit file of that name next to it counts as in use too', () async {
    File(p.join(dir.path, 'photos', 'a_HDR.dng')).writeAsBytesSync([0]);
    final output = await job(['a.dng', 'b.dng'], deghost: RawMergeDeghost.off).run();
    expect(p.basename(output!.file.path), 'a_HDR_1.dng');
    expect(native.log, contains('run a_HDR_1.part.dng deghost 0'));
    expect(File(p.join(dir.path, 'photos', 'a_HDR.dng')).readAsBytesSync(), [0]);
    expect(photos(), ['a_HDR.dng', 'a_HDR_1.dng']);
  });

  group('before the start', () {
    test('an unsupported kind: nothing is decoded, and the error names the kind and the photo', () async {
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

    test('a photo that cannot be opened: the error names it', () async {
      native.fails['probe b.dng'] = const RawMergeException(-100009, 'Input/output error');
      await expectLater(
        job(['a.dng', 'b.dng']).run(),
        throwsA(isA<HdrDecodeException>().having((e) => p.basename(e.path), 'path', 'b.dng')),
      );
      expectNothingLeft();
    });

    for (final (name, other) in [
      ('size', FakeRawMergeNative.info(width: _w - 2)),
      ('camera', FakeRawMergeNative.info(model: 'Y')),
      ('kind', FakeRawMergeNative.info(kind: RawMergeKind.mono)),
    ]) {
      test('$name differs: nothing is decoded', () async {
        native.infos['c.dng'] = other;
        await expectLater(job(['a.dng', 'b.dng', 'c.dng']).run(), throwsA(isA<RawMergeMismatchException>()));
        expect(native.log.where((l) => l.startsWith('decode')), isEmpty);
        expectNothingLeft();
      });
    }

    test('not enough memory: nothing is decoded; with enough it runs as usual', () async {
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
      native = FakeRawMergeNative();
      expect(await job(['a.dng', 'b.dng', 'c.dng'], availableMemory: () => required + reserve).run(), isNotNull);
    });

    test('memory estimate: the larger of the peak while decoding one photo plus the small images of those already decoded, and the peak while merging', () {
      const pixels = _w * _h;
      const small = pixels * 3 ~/ 4 + (12 << 20);
      // Few photos: the peak is while decoding.
      expect(RawMergeJob.estimateBytes(_w, _h, 3, 4), pixels * 16 + 2 * small);
      // Many threads: the peak is while merging.
      expect(RawMergeJob.estimateBytes(_w, _h, 9, 64), 9 * small + 64 * 256 * _w * (8 + 4 * 9) + (64 << 20));
      expect(RawMergeJob.estimateBytes(_w, _h, 5, 4) - RawMergeJob.estimateBytes(_w, _h, 4, 4), small);
    });

    test('no room on the disk for the temp files: nothing is decoded, and the error says how much is needed and how much there is', () async {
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

    test('no room on the disk for the result; with equal free space in both places they count as one disk, which must hold both', () async {
      const output = _w * _h * 6, temp = _w * _h * 6 * 2;
      native.freeTemp = 1 << 40;
      native.freeOutput = output - 1;
      await expectLater(
        job(['a.dng', 'b.dng']).run(),
        throwsA(isA<RawMergeNotEnoughDiskException>().having((e) => p.basename(e.dir), 'dir', 'photos')),
      );
      native = FakeRawMergeNative()
        ..freeTemp = temp + output - 1
        ..freeOutput = temp + output - 1;
      await expectLater(
        job(['a.dng', 'b.dng']).run(),
        throwsA(isA<RawMergeNotEnoughDiskException>().having((e) => e.requiredBytes, 'required', temp + output)),
      );
      native = FakeRawMergeNative()
        ..freeTemp = temp + output
        ..freeOutput = temp + output;
      expect(await job(['a.dng', 'b.dng']).run(), isNotNull);
    });

    test('no files can be created in the folder of the photos: nothing is decoded', () async {
      final photos = Directory(p.join(dir.path, 'photos'))..deleteSync();
      await expectLater(job(['a.dng', 'b.dng']).run(), throwsA(isA<FileSystemException>()));
      expect(native.log, ['probe a.dng', 'probe b.dng']);
      photos.createSync();
      expectNothingLeft();
    });

    test('temp files left by an earlier run are removed first: only those with the prefix in the own folder', () async {
      final temp = Directory(p.join(dir.path, 'tmp', RawMergeJob.kTempFolder))..createSync(recursive: true);
      File(p.join(temp.path, '${RawMergeJob.kTempPrefix}1-2-0.tmp')).writeAsBytesSync([1]);
      File(p.join(temp.path, 'something-else.bin')).writeAsBytesSync([1]);
      File(p.join(dir.path, 'tmp', '${RawMergeJob.kTempPrefix}outside.tmp')).writeAsBytesSync([1]);
      expect(await job(['a.dng', 'b.dng']).run(), isNotNull);
      expect(temps(), ['something-else.bin']);
      expect(File(p.join(dir.path, 'tmp', '${RawMergeJob.kTempPrefix}outside.tmp')).existsSync(), isTrue);
    });
  });

  group('left next to the photos when the app was killed while writing the result', () {
    late Directory temp;
    late String photo;
    File note(String name) => File(p.join(temp.path, '${RawMergeJob.kTempPrefix}77-1-$name'));
    setUp(() {
      temp = Directory(p.join(dir.path, 'tmp', RawMergeJob.kTempFolder))..createSync(recursive: true);
      photo = p.join(dir.path, 'photos', 'a_HDR');
    });

    test('a reserved empty name and a half written file: both are deleted before the next start, and the name is free again', () async {
      File('$photo.dng').createSync();
      File('$photo.part.dng').writeAsBytesSync([5, 5]);
      note(RawMergeJob.kNoteSuffix).writeAsStringSync('$photo.dng\n$photo.part.dng\n');
      final output = await job(['a.dng', 'b.dng']).run();
      expect(p.basename(output!.file.path), 'a_HDR.dng');
      expect(output.file.readAsBytesSync(), [9, 9, 9, 9]);
      expect(photos(), ['a_HDR.dng']);
      expect(temps(), isEmpty);
    });

    test('an already renamed file is finished: it stays, and only the small note is deleted', () async {
      File('$photo.dng').writeAsBytesSync([7, 7, 7]);
      note(RawMergeJob.kNoteSuffix).writeAsStringSync('$photo.dng\n$photo.part.dng\n');
      await RawMergeJob.clearLeftovers(tempDir: () async => Directory(p.join(dir.path, 'tmp')));
      expect(File('$photo.dng').readAsBytesSync(), [7, 7, 7]);
      expect(photos(), ['a_HDR.dng']);
      expect(temps(), isEmpty);
      // Merging again takes the next name.
      final output = await job(['a.dng', 'b.dng']).run();
      expect(p.basename(output!.file.path), 'a_HDR_1.dng');
      expect(File('$photo.dng').readAsBytesSync(), [7, 7, 7]);
    });

    test('incomplete or mismatching notes: nothing next to the photos is touched', () async {
      File('$photo.dng').createSync();
      File('$photo.part.dng').writeAsBytesSync([5, 5]);
      File(p.join(dir.path, 'photos', 'keep.dng')).createSync();
      // The second line is incomplete; the name used until it is finished does not derive from the
      // reserved one; there are not two lines.
      note('a${RawMergeJob.kNoteSuffix}').writeAsStringSync('$photo.dng\n$photo.part.dn');
      note('b${RawMergeJob.kNoteSuffix}').writeAsStringSync('$photo.dng\n${p.join(dir.path, 'photos', 'keep.dng')}\n');
      note('c${RawMergeJob.kNoteSuffix}').writeAsStringSync('$photo.dng\n');
      await RawMergeJob.clearLeftovers(tempDir: () async => Directory(p.join(dir.path, 'tmp')));
      expect(photos(), ['a_HDR.dng', 'a_HDR.part.dng', 'keep.dng']);
      expect(temps(), isEmpty);
    });

    test('the job that is running is not touched', () async {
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

  group('errors', () {
    test('one photo fails halfway through decoding: those already decoded are released, and the error names it', () async {
      native.fails['decode b.dng'] = const RawMergeException(-4, 'Corrupted data');
      await expectLater(
        job(['a.dng', 'b.dng', 'c.dng']).run(),
        throwsA(isA<HdrDecodeException>().having((e) => p.basename(e.path), 'path', 'b.dng')),
      );
      expect(native.log, containsAllInOrder(['decode a.dng', 'decode b.dng', 'free 1']));
      expect(native.log, isNot(contains('decode c.dng')));
      expectNothingLeft();
    });

    test('the merge fails: the reserved name and the half written result are deleted', () async {
      native.fails['run a_HDR.part.dng deghost 2'] = const RawMergeException(kRawErrMergeIo, 'Cannot write');
      await expectLater(
        job(['a.dng', 'b.dng']).run(),
        throwsA(isA<RawMergeException>().having((e) => e.code, 'code', kRawErrMergeIo)),
      );
      expectNothingLeft();
    });
  });

  group('cancel', () {
    test('while decoding: the native call stops, and the rest is not decoded', () async {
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

    test('canceled before the start', () async {
      final j = job(['a.dng', 'b.dng']);
      expect(j.cancel(), isTrue);
      expect(await j.run(), isNull);
      expect(native.log.where((l) => l.startsWith('decode')), isEmpty);
      expectNothingLeft();
    });

    test('while merging', () async {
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

  group('alignment failed', () {
    test('asks, and merges the photos as they are when the answer is to go on', () async {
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

    test('not going on: canceled, nothing is left', () async {
      aligned = [null, identity];
      final j = job(['a.dng', 'b.dng']);
      final result = j.run();
      await until(j, (v) => v.asks);
      expect(j.cancel(), isTrue);
      expect(await result, isNull);
      expect(native.log.where((l) => l.startsWith('run')), isEmpty);
      expectNothingLeft();
    });

    test('"go on" does nothing when nothing is asked', () async {
      final j = job(['a.dng', 'b.dng']);
      j.goOn();
      expect(await j.run(), isNotNull);
    });
  });

  group('all exposures are the same', () {
    // 1/100 s f/2.8 and 1/50 s f/4 differ by 2 %.
    void same() {
      native.infos['a.dng'] = FakeRawMergeNative.info(iso: 100, shutter: 1 / 100, aperture: 2.8);
      native.infos['b.dng'] = FakeRawMergeNative.info(iso: 100, shutter: 1 / 50, aperture: 4);
    }

    test('asks before decoding, and merges as usual when the answer is to go on', () async {
      same();
      final j = job(['a.dng', 'b.dng']);
      final result = j.run();
      await until(j, (v) => v.asks);
      expect(j.progress.value.text, 'hdrMergeSameExposure');
      expect(j.progress.value.cancellable, isTrue);
      expect(native.log, ['probe a.dng', 'probe b.dng']);
      j.goOn();
      expect(await result, isNotNull);
      expect(photos(), ['a_HDR.dng']);
    });

    test('not going on: nothing is decoded, nothing is left', () async {
      same();
      final j = job(['a.dng', 'b.dng']);
      final result = j.run();
      await until(j, (v) => v.asks);
      expect(j.cancel(), isTrue);
      expect(await result, isNull);
      expect(native.log, ['probe a.dng', 'probe b.dng']);
      expectNothingLeft();
    });

    test('cannot be merged either: only says so, without asking', () async {
      same();
      native.freeTemp = 0;
      final j = job(['a.dng', 'b.dng']);
      j.progress.addListener(() => expect(j.progress.value.asks, isFalse));
      await expectLater(j.run(), throwsA(isA<RawMergeNotEnoughDiskException>()));
    });

    test('a difference of 1/3 EV is not the same, and an unknown exposure does not count as the same', () {
      RawMergeInfo info(double shutter, {double iso = 100, double aperture = 8}) =>
          FakeRawMergeNative.info(iso: iso, shutter: shutter, aperture: aperture);
      expect(RawMergeJob.sameExposure([info(1 / 100), info(1 / 100), info(1 / 100)]), isTrue);
      expect(RawMergeJob.sameExposure([info(1 / 100), info(1 / 200, iso: 200)]), isTrue);
      expect(RawMergeJob.sameExposure([info(1 / 100), info(1 / 125)]), isFalse);
      expect(RawMergeJob.sameExposure([info(1 / 100), info(1 / 100), info(1 / 400)]), isFalse);
      expect(RawMergeJob.sameExposure([info(1 / 100, aperture: 0), info(1 / 100, aperture: 0)]), isTrue);
      expect(RawMergeJob.sameExposure([info(0), info(0)]), isFalse);
      expect(RawMergeJob.sameExposure([info(1 / 100), info(1 / 100, iso: 0)]), isFalse);
    });
  });

  test('photos fit together only when kind, size, camera and mosaic layout are all the same', () {
    final a = FakeRawMergeNative.info();
    expect(a.matches(FakeRawMergeNative.info()), isTrue);
    expect(a.matches(FakeRawMergeNative.info(height: _h - 2)), isFalse);
    expect(
      a.matches(
        const RawMergeInfo(
          kind: RawMergeKind.mosaic,
          width: _w,
          height: _h,
          flip: 6,
          pattern: 7,
          make: 'Lightkiln',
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
          make: 'Lightkiln',
          model: 'X',
        ),
      ),
      isFalse,
    );
    expect(RawMergeKind.of(13), RawMergeKind.downsized);
    expect(RawMergeKind.of(99), RawMergeKind.fourColor);
  });
}
