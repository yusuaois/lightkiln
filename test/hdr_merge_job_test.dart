// One HDR merge: does not start when it should not, can be canceled at any time, stops the isolate
// on cancel and timeout, and frees the native memory of all RAW files.

import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;

import 'package:lightkiln/core/geometry/source_info.dart';
import 'package:lightkiln/native/raw_bridge.dart';
import 'package:lightkiln/render/source_pixels.dart';
import 'package:lightkiln/services/hdr/hdr_fusion_service.dart';
import 'package:lightkiln/services/hdr/hdr_isolate.dart';
import 'package:lightkiln/services/hdr/hdr_merge_job.dart';
import 'package:lightkiln/services/hdr/image_alignment_service.dart';
import 'package:lightkiln/services/image/image_loader.dart';
import 'package:lightkiln/services/image/raw_full_decode.dart';
import 'package:lightkiln/services/image/source_probe.dart';
import 'package:lightkiln/services/sr/sr_service.dart';

import 'helpers/log_lines.dart';

const _w = 8, _h = 4;

/// An opaque gray image.
Uint8List _gray(int w, int h, int v) =>
    Uint8List.fromList([for (var i = 0; i < w * h; i++) ...[v, v, v, 255]]);

/// Fake decoder: every photo is a gray image of [_w]×[_h] or the size in [sizes]. Photos in [held]
/// wait until released.
class _Decoder {
  final started = <String>[], cancelled = <String>[];
  final sizes = <String, (int, int)>{};
  final held = <String, Completer<void>>{};
  final fails = <String, Object>{};

  ({Future<HdrSource> result, void Function() cancel}) call(String path) {
    final name = p.basename(path);
    started.add(name);
    return (result: _decode(name), cancel: () => cancelled.add(name));
  }

  Future<HdrSource> _decode(String name) async {
    await held[name]?.future;
    if (fails[name] case final error?) throw error;
    final (w, h) = sizes[name] ?? (_w, _h);
    return (rgba: _gray(w, h, 128), width: w, height: h);
  }
}

/// Fake alignment and fusion: returns the first photo.
void _echo(HdrIsolateParams p) =>
    p.sendPort.send(HdrFusionResult(rgba: p.images.first, width: p.width, height: p.height));

/// Reports that it has started, then never finishes.
void _forever(HdrIsolateParams p) {
  p.progressPort!.send(0.31);
  while (true) {}
}

/// Two photos could not be aligned: asks, and goes on after the answer.
Future<void> _asks(HdrIsolateParams p) async {
  final answer = ReceivePort();
  p.sendPort.send(HdrUnaligned(2, answer.sendPort));
  await answer.first;
  p.progressPort!.send(0.6);
  _echo(p);
}

/// Asks, then never finishes.
Future<void> _asksForever(HdrIsolateParams p) async {
  final answer = ReceivePort();
  p.sendPort.send(HdrUnaligned(1, answer.sendPort));
  await answer.first;
  while (true) {}
}

void _reportsError(HdrIsolateParams p) => p.sendPort.send('fusion broke');
void _throws(HdrIsolateParams p) => throw StateError('boom');
void _silent(HdrIsolateParams p) {}

void main() {
  late Directory dir;
  late _Decoder decoder;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('lightkiln_hdr_job_');
    decoder = _Decoder();
    SourceProbe.debugClear();
    SourceProbe.debugOverride = (_) async => null;
  });
  tearDown(() {
    SourceProbe.debugOverride = null;
    RawFullDecoder.debugDecode = null;
    dir.deleteSync(recursive: true);
  });

  String at(String name) => p.join(dir.path, name);
  List<String> files() => [for (final e in dir.listSync()) p.basename(e.path)]..sort();

  HdrMergeJob job(
    List<String> names, {
    void Function(HdrIsolateParams) entry = _echo,
    Duration timeout = const Duration(minutes: 1),
    int? Function()? availableMemory,
  }) => HdrMergeJob(
    [for (final name in names) at(name)],
    decode: decoder.call,
    entry: entry,
    timeout: timeout,
    availableMemory: availableMemory ?? () => null,
  );

  /// Waits until the progress satisfies [test].
  Future<void> until(HdrMergeJob job, bool Function(HdrMergeProgress) test) async {
    if (test(job.progress.value)) return;
    final done = Completer<void>();
    void check() {
      if (!done.isCompleted && test(job.progress.value)) done.complete();
    }

    job.progress.addListener(check);
    await done.future;
    job.progress.removeListener(check);
  }

  group('log', () {
    /// Lines of [merge] without memory and times, which change.
    Future<List<String>> lines(HdrMergeJob merge) async {
      final all = await logLines(() => merge.run().then<void>((_) {}, onError: (_) {}));
      return [
        for (final line in all)
          if (line.startsWith('[HDR]'))
            line
                .replaceAll(RegExp(r', \d+ MB used(, \d+ MB free)?'), '')
                .replaceAll(RegExp(r'\d+ ms'), '0 ms')
                .replaceAll(RegExp(r'\d+\.\d s'), '0 s'),
      ];
    }

    test('names the photos and the result', () async {
      expect(await lines(job(['a.jpg', 'b c.jpg'])), [
        '[HDR] merge started: "a.jpg", "b c.jpg"',
        '[HDR] merge done in 0 s (check 0 ms, decode 0 ms, merge 0 ms, save 0 ms), "a_HDR.jpg", 8x4',
      ]);
    });

    test('a failure has the step and the cause', () async {
      expect(
        (await lines(job(['a.jpg', 'b.jpg'], entry: _reportsError))).last,
        '[HDR] merge failed in merge, 30% after 0 s (check 0 ms, decode 0 ms, merge 0 ms): Exception: fusion broke',
      );
      decoder.fails['b.jpg'] = const FormatException('cut off');
      expect(
        (await lines(job(['a.jpg', 'b.jpg']))).last,
        allOf(startsWith('[HDR] merge failed in decode, 15% after 0 s'), endsWith('b.jpg: FormatException: cut off')),
      );
    });

    test('a merge that is canceled at a question says so', () async {
      final merge = job(['a.jpg', 'b.jpg'], entry: _asks);
      merge.progress.addListener(() {
        if (merge.progress.value.asks) merge.cancel();
      });
      expect((await lines(merge)).last, startsWith('[HDR] merge cancelled in waiting for an answer, 50% after 0 s'));
    });
  });

  group('before the start', () {
    test('different sizes: nothing is decoded', () async {
      SourceProbe.debugOverride = (path) async => SourceInfo(p.basename(path) == 'b.jpg' ? 9 : _w, _h);
      await expectLater(job(['a.jpg', 'b.jpg', 'c.jpg']).run(), throwsA(isA<HdrSizeMismatchException>()));
      expect(decoder.started, isEmpty);
      expect(files(), isEmpty);
    });

    test('sizes known already (photos opened before): only this error, and no second one left unhandled', () async {
      SourceProbe.remember(at('a.jpg'), const SourceInfo(_w, _h));
      SourceProbe.remember(at('b.jpg'), const SourceInfo(_h, _w));
      await expectLater(job(['a.jpg', 'b.jpg']).run(), throwsA(isA<HdrSizeMismatchException>()));
      await pumpEventQueue();
    });

    test('sizes that cannot be probed: the same message when they differ after decoding', () async {
      decoder.sizes['b.jpg'] = (_h, _w);
      await expectLater(job(['a.jpg', 'b.jpg', 'c.jpg']).run(), throwsA(isA<HdrSizeMismatchException>()));
      expect(decoder.started, ['a.jpg', 'b.jpg']);
    });

    test('not enough memory: nothing is decoded, and the message says how much is needed', () async {
      SourceProbe.debugOverride = (_) async => const SourceInfo(6000, 4000);
      const pixels = 6000 * 4000;
      for (final names in [
        ['a.jpg', 'b.jpg', 'c.jpg'],
        ['a.jpg', 'b.arw'],
      ]) {
        final need = pixels * (14 * names.length + 30);
        await expectLater(
          job(names, availableMemory: () => need + SrService.kSrMemoryReserveDesktop - 1).run(),
          throwsA(
            isA<HdrNotEnoughMemoryException>()
                .having((e) => e.requiredBytes, 'required', need)
                .having((e) => e.reserveBytes, 'reserve', SrService.kSrMemoryReserveDesktop)
                .having((e) => e.availableBytes, 'available', need + SrService.kSrMemoryReserveDesktop - 1),
          ),
        );
        expect(decoder.started, isEmpty);
      }
    });

    test('size that cannot be probed: memory is checked after the first photo is decoded', () async {
      await expectLater(
        job(['a.jpg', 'b.jpg'], availableMemory: () => SrService.kSrMemoryReserveDesktop).run(),
        throwsA(isA<HdrNotEnoughMemoryException>()),
      );
      expect(decoder.started, ['a.jpg']);
    });

    test('exactly enough memory merges as usual', () async {
      SourceProbe.debugOverride = (_) async => const SourceInfo(_w, _h);
      final need = HdrMergeJob.estimateBytes(_w * _h, 2) + SrService.kSrMemoryReserveDesktop;
      final file = await job(['a.jpg', 'b.jpg'], availableMemory: () => need).run();
      expect(p.basename(file!.path), 'a_HDR.jpg');
      expect(files(), ['a_HDR.jpg']);
    });
  });

  group('cancel', () {
    test('while probing sizes', () async {
      final gate = Completer<SourceInfo?>();
      SourceProbe.debugOverride = (_) => gate.future;
      final merge = job(['a.jpg', 'b.jpg']);
      final run = merge.run();
      expect(merge.cancel(), isTrue);
      gate.complete(null);
      expect(await run, isNull);
      expect(decoder.started, isEmpty);
    });

    test('while decoding: the current photo is told to stop, its result is dropped and the next one is not started', () async {
      for (final fails in [false, true]) {
        decoder = _Decoder()..held['b.jpg'] = Completer<void>();
        if (fails) decoder.fails['b.jpg'] = const RawDecodeCancelled();
        final merge = job(['a.jpg', 'b.jpg', 'c.jpg']);
        final run = merge.run();
        await until(merge, (progress) => progress.value > 0);
        await pumpEventQueue();
        expect(merge.cancel(), isTrue);
        expect(decoder.cancelled, ['b.jpg']);
        decoder.held['b.jpg']!.complete();
        expect(await run, isNull);
        expect(decoder.started, ['a.jpg', 'b.jpg']);
        expect(files(), isEmpty);
      }
    });

    test('while merging: the isolate is stopped', () async {
      final merge = job(['a.jpg', 'b.jpg'], entry: _forever);
      final run = merge.run();
      await until(merge, (progress) => progress.value > 0.305);
      expect(merge.cancel(), isTrue);
      expect(await run, isNull);
      await merge.workerExited;
      expect(files(), isEmpty);
    });

    test('while starting the isolate: it is stopped once it has started', () async {
      final merge = job(['a.jpg', 'b.jpg'], entry: _forever);
      final run = merge.run();
      await until(merge, (progress) => progress.value == 0.3);
      expect(merge.cancel(), isTrue);
      expect(await run, isNull);
      await merge.workerExited;
    });

    test('once saving has begun it cannot be canceled and finishes', () async {
      final merge = job(['a.jpg', 'b.jpg']);
      final run = merge.run();
      await until(merge, (progress) => !progress.cancellable);
      expect(merge.cancel(), isFalse);
      expect(p.basename((await run)!.path), 'a_HDR.jpg');
      expect(merge.cancel(), isFalse);
    });
  });

  group('unaligned photos: stops to ask', () {
    test('continue: fuses them as they are, and the wait does not count toward the timeout', () async {
      final merge = job(['a.jpg', 'b.jpg', 'c.jpg'], entry: _asks, timeout: const Duration(seconds: 2));
      final run = merge.run();
      await until(merge, (progress) => progress.asks);
      expect(merge.progress.value, (value: 0.5, text: 'hdrMergeUnaligned', cancellable: true, asks: true));
      await Future<void>.delayed(const Duration(milliseconds: 2500));
      expect(merge.progress.value.asks, isTrue);
      expect(files(), isEmpty);

      merge.goOn();
      expect(merge.progress.value, (value: 0.5, text: 'hdrMergeFusing', cancellable: true, asks: false));
      // A second tap does nothing.
      merge.goOn();
      expect(p.basename((await run)!.path), 'a_HDR.jpg');
    });

    test('do not continue: no file, the isolate is stopped, and a later tap on continue does nothing', () async {
      final merge = job(['a.jpg', 'b.jpg'], entry: _asks);
      final run = merge.run();
      await until(merge, (progress) => progress.asks);
      expect(merge.cancel(), isTrue);
      merge.goOn();
      expect(await run, isNull);
      await merge.workerExited;
      expect(files(), isEmpty);
    });

    test('taking too long after continuing still fails', () async {
      final merge = job(['a.jpg', 'b.jpg'], entry: _asksForever, timeout: const Duration(milliseconds: 300));
      final run = merge.run();
      await until(merge, (progress) => progress.asks);
      merge.goOn();
      await expectLater(run, throwsA(isA<TimeoutException>()));
      await merge.workerExited;
    });
  });

  group('failures', () {
    test('a merge that takes too long fails and the isolate is stopped', () async {
      final merge = job(['a.jpg', 'b.jpg'], entry: _forever, timeout: const Duration(milliseconds: 300));
      await expectLater(merge.run(), throwsA(isA<TimeoutException>()));
      await merge.workerExited;
      expect(files(), isEmpty);
    });

    test('an error in the merge, an uncaught error, an exit without a result', () async {
      for (final (entry, says) in [(_reportsError, 'fusion broke'), (_throws, 'boom'), (_silent, 'without a result')]) {
        final merge = job(['a.jpg', 'b.jpg'], entry: entry);
        await expectLater(merge.run(), throwsA(predicate((e) => '$e'.contains(says), says)));
        await merge.workerExited;
      }
      expect(files(), isEmpty);
    });

    test('a photo that cannot be decoded is named', () async {
      final reason = RawUnsupportedCompressionException('JPEG XL');
      decoder.fails['b.arw'] = reason;
      await expectLater(
        job(['a.arw', 'b.arw', 'c.arw']).run(),
        throwsA(
          isA<HdrDecodeException>()
              .having((e) => p.basename(e.path), 'which photo', 'b.arw')
              .having((e) => e.cause, 'cause', same(reason)),
        ),
      );
      expect(decoder.started, ['a.arw', 'b.arw']);
    });
  });

  group('RAW', () {
    late int live;
    setUp(() => live = SourcePixels.debugLiveCount);

    /// Decodes to native memory. The photo in [held] waits until released and ends with
    /// [RawDecodeCancelled] when told to stop. The photo in [fails] fails.
    void decodesNative({Completer<void>? held, bool fails = false}) {
      RawFullDecoder.debugDecode = (path, {required ahd}) {
        expect(ahd, isTrue);
        final second = p.basename(path) == 'b.arw';
        var cancelled = false;
        Future<RawFullDecoded> decode() async {
          if (second && held != null) await held.future;
          if (cancelled) throw const RawDecodeCancelled();
          if (second && fails) throw StateError('broken');
          return (
            pixels: SourcePixels.copyOf(_gray(_w, _h, second ? 200 : 60), _w, _h),
            metadata: ImageLoader.emptyMetadata,
          );
        }

        return (result: decode(), cancel: () => cancelled = true);
      };
    }

    HdrMergeJob raws() => HdrMergeJob([at('a.arw'), at('b.arw')], entry: _echo, availableMemory: () => null);

    test('finished: freed once the pixels are copied out', () async {
      decodesNative();
      final file = await raws().run();
      expect(p.basename(file!.path), 'a_HDR.png');
      expect(img.decodePng(file.readAsBytesSync())!.getPixel(3, 2).r, 60);
      expect(SourcePixels.debugLiveCount, live);
    });

    test('the second photo fails', () async {
      decodesNative(fails: true);
      await expectLater(raws().run(), throwsA(isA<HdrDecodeException>()));
      expect(SourcePixels.debugLiveCount, live);
    });

    test('canceled while decoding the second photo', () async {
      final held = Completer<void>();
      decodesNative(held: held);
      final merge = raws();
      final run = merge.run();
      await until(merge, (progress) => progress.value > 0);
      await pumpEventQueue();
      merge.cancel();
      held.complete();
      expect(await run, isNull);
      expect(SourcePixels.debugLiveCount, live);
    });
  });

  group('real merge', () {
    /// A texture of random small squares: [w]×[h] from ([dx], [dy]), brightness multiplied by
    /// [gain].
    Uint8List texture(int w, int h, {int dx = 0, int dy = 0, double gain = 1}) {
      const margin = 16;
      final random = math.Random(7);
      final tw = w + margin * 2, th = h + margin * 2;
      final gray = Uint8List(tw * th)..fillRange(0, tw * th, 90);
      for (var i = 0; i < tw * th ~/ 160; i++) {
        final x = random.nextInt(tw), y = random.nextInt(th), size = 4 + random.nextInt(14), v = random.nextInt(170);
        for (var yy = y; yy < math.min(th, y + size); yy++) {
          gray.fillRange(yy * tw + x, yy * tw + math.min(tw, x + size), v);
        }
      }
      final out = Uint8List(w * h * 4);
      for (var y = 0; y < h; y++) {
        for (var x = 0; x < w; x++) {
          final v = (gray[(y + margin + dy) * tw + x + margin + dx] * gain).round().clamp(0, 255);
          out.setAll((y * w + x) * 4, [v, v, v, 255]);
        }
      }
      return out;
    }

    List<String> write(List<Uint8List> images, int w, int h) => [
      for (final (i, rgba) in images.indexed)
        (File(at('$i.png'))..writeAsBytesSync(
              img.encodePng(img.Image.fromBytes(width: w, height: h, bytes: rgba.buffer, numChannels: 4)),
            ))
            .path,
    ];

    Future<img.Image> merged(List<String> paths) async {
      SourceProbe.debugOverride = null;
      final file = await HdrMergeJob(paths, availableMemory: () => null).run();
      expect(p.basename(file!.path), '0_HDR.png');
      return img.decodePng(file.readAsBytesSync())!;
    }

    test('the same as calling alignment and fusion directly', () async {
      const w = 64, h = 48;
      final images = [for (final gain in [1.0, 0.5, 1.5]) texture(w, h, gain: gain)];
      final aligned = ImageAlignmentService.align(images: [...images], width: w, height: h);
      final expected = HdrFusionService.fuse(aligned.images, aligned.width, aligned.height);
      final result = await merged(write(images, w, h));
      expect((result.width, result.height), (aligned.width, aligned.height));
      expect(result.getBytes(order: img.ChannelOrder.rgba), expected);
    });

    test('handheld shots are saved at the size left after the crop', () async {
      const w = 640, h = 480;
      final result = await merged(
        write([
          texture(w, h),
          texture(w, h, dx: 3, dy: 2, gain: 0.6),
          texture(w, h, dx: -4, dy: 1, gain: 1.4),
        ], w, h),
      );
      expect(result.width, inInclusiveRange(w - 20, w - 1));
      expect(result.height, inInclusiveRange(h - 20, h - 1));
    });
  });
}
