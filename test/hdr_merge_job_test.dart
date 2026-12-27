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

import 'package:e4pix/core/geometry/source_info.dart';
import 'package:e4pix/native/raw_bridge.dart';
import 'package:e4pix/render/source_pixels.dart';
import 'package:e4pix/services/hdr/hdr_fusion_service.dart';
import 'package:e4pix/services/hdr/hdr_isolate.dart';
import 'package:e4pix/services/hdr/hdr_merge_job.dart';
import 'package:e4pix/services/hdr/image_alignment_service.dart';
import 'package:e4pix/services/image/image_loader.dart';
import 'package:e4pix/services/image/raw_full_decode.dart';
import 'package:e4pix/services/image/source_probe.dart';
import 'package:e4pix/services/sr/sr_service.dart';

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
    dir = Directory.systemTemp.createTempSync('e4pix_hdr_job_');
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

  group('开始之前', () {
    test('尺寸不一样：不解码', () async {
      SourceProbe.debugOverride = (path) async => SourceInfo(p.basename(path) == 'b.jpg' ? 9 : _w, _h);
      await expectLater(job(['a.jpg', 'b.jpg', 'c.jpg']).run(), throwsA(isA<HdrSizeMismatchException>()));
      expect(decoder.started, isEmpty);
      expect(files(), isEmpty);
    });

    test('尺寸早就知道的（打开过的照片）：只抛这一次，不另外冒出没有接住的错误', () async {
      SourceProbe.remember(at('a.jpg'), const SourceInfo(_w, _h));
      SourceProbe.remember(at('b.jpg'), const SourceInfo(_h, _w));
      await expectLater(job(['a.jpg', 'b.jpg']).run(), throwsA(isA<HdrSizeMismatchException>()));
      await pumpEventQueue();
    });

    test('探测不出尺寸：解出来不一样时也用同一个说明', () async {
      decoder.sizes['b.jpg'] = (_h, _w);
      await expectLater(job(['a.jpg', 'b.jpg', 'c.jpg']).run(), throwsA(isA<HdrSizeMismatchException>()));
      expect(decoder.started, ['a.jpg', 'b.jpg']);
    });

    test('内存不够：不解码，说清楚要多少', () async {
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
                .having((e) => e.requiredBytes, '要的', need)
                .having((e) => e.reserveBytes, '留着的', SrService.kSrMemoryReserveDesktop)
                .having((e) => e.availableBytes, '现在有的', need + SrService.kSrMemoryReserveDesktop - 1),
          ),
        );
        expect(decoder.started, isEmpty);
      }
    });

    test('探测不出尺寸：第一张解出来就查内存', () async {
      await expectLater(
        job(['a.jpg', 'b.jpg'], availableMemory: () => SrService.kSrMemoryReserveDesktop).run(),
        throwsA(isA<HdrNotEnoughMemoryException>()),
      );
      expect(decoder.started, ['a.jpg']);
    });

    test('刚好够：照常合成', () async {
      SourceProbe.debugOverride = (_) async => const SourceInfo(_w, _h);
      final need = HdrMergeJob.estimateBytes(_w * _h, 2) + SrService.kSrMemoryReserveDesktop;
      final file = await job(['a.jpg', 'b.jpg'], availableMemory: () => need).run();
      expect(p.basename(file!.path), 'a_HDR.jpg');
      expect(files(), ['a_HDR.jpg']);
    });
  });

  group('取消', () {
    test('探测尺寸的时候', () async {
      final gate = Completer<SourceInfo?>();
      SourceProbe.debugOverride = (_) => gate.future;
      final merge = job(['a.jpg', 'b.jpg']);
      final run = merge.run();
      expect(merge.cancel(), isTrue);
      gate.complete(null);
      expect(await run, isNull);
      expect(decoder.started, isEmpty);
    });

    test('正在解码：叫停这一张，解完了也丢掉，不接着解', () async {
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

    test('正在合成：isolate 停掉', () async {
      final merge = job(['a.jpg', 'b.jpg'], entry: _forever);
      final run = merge.run();
      await until(merge, (progress) => progress.value > 0.305);
      expect(merge.cancel(), isTrue);
      expect(await run, isNull);
      await merge.workerExited;
      expect(files(), isEmpty);
    });

    test('正在开 isolate：开出来就停掉', () async {
      final merge = job(['a.jpg', 'b.jpg'], entry: _forever);
      final run = merge.run();
      await until(merge, (progress) => progress.value == 0.3);
      expect(merge.cancel(), isTrue);
      expect(await run, isNull);
      await merge.workerExited;
    });

    test('开始存了：取消不了，照常存完', () async {
      final merge = job(['a.jpg', 'b.jpg']);
      final run = merge.run();
      await until(merge, (progress) => !progress.cancellable);
      expect(merge.cancel(), isFalse);
      expect(p.basename((await run)!.path), 'a_HDR.jpg');
      expect(merge.cancel(), isFalse);
    });
  });

  group('有没能对齐的：停下来问', () {
    test('继续：照原样接着融合。等的时间不算在里面', () async {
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

    test('不继续：不留文件，isolate 停掉；之后再点继续也没有用', () async {
      final merge = job(['a.jpg', 'b.jpg'], entry: _asks);
      final run = merge.run();
      await until(merge, (progress) => progress.asks);
      expect(merge.cancel(), isTrue);
      merge.goOn();
      expect(await run, isNull);
      await merge.workerExited;
      expect(files(), isEmpty);
    });

    test('继续之后还是太久：照样报失败', () async {
      final merge = job(['a.jpg', 'b.jpg'], entry: _asksForever, timeout: const Duration(milliseconds: 300));
      final run = merge.run();
      await until(merge, (progress) => progress.asks);
      merge.goOn();
      await expectLater(run, throwsA(isA<TimeoutException>()));
      await merge.workerExited;
    });
  });

  group('失败', () {
    test('太久没有合成完：报失败，isolate 停掉', () async {
      final merge = job(['a.jpg', 'b.jpg'], entry: _forever, timeout: const Duration(milliseconds: 300));
      await expectLater(merge.run(), throwsA(isA<TimeoutException>()));
      await merge.workerExited;
      expect(files(), isEmpty);
    });

    test('合成里出错、没有接住的错、没给结果就退出', () async {
      for (final (entry, says) in [(_reportsError, 'fusion broke'), (_throws, 'boom'), (_silent, 'without a result')]) {
        final merge = job(['a.jpg', 'b.jpg'], entry: entry);
        await expectLater(merge.run(), throwsA(predicate((e) => '$e'.contains(says), says)));
        await merge.workerExited;
      }
      expect(files(), isEmpty);
    });

    test('有一张解不了：带着是哪一张', () async {
      final reason = RawUnsupportedCompressionException('JPEG XL');
      decoder.fails['b.arw'] = reason;
      await expectLater(
        job(['a.arw', 'b.arw', 'c.arw']).run(),
        throwsA(
          isA<HdrDecodeException>()
              .having((e) => p.basename(e.path), '哪一张', 'b.arw')
              .having((e) => e.cause, '原因', same(reason)),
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

    test('跑完：像素拷出来就放掉', () async {
      decodesNative();
      final file = await raws().run();
      expect(p.basename(file!.path), 'a_HDR.png');
      expect(img.decodePng(file.readAsBytesSync())!.getPixel(3, 2).r, 60);
      expect(SourcePixels.debugLiveCount, live);
    });

    test('后一张失败', () async {
      decodesNative(fails: true);
      await expectLater(raws().run(), throwsA(isA<HdrDecodeException>()));
      expect(SourcePixels.debugLiveCount, live);
    });

    test('解着后一张时取消', () async {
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

  group('真的合成', () {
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

    test('和直接对齐、融合得到的一样', () async {
      const w = 64, h = 48;
      final images = [for (final gain in [1.0, 0.5, 1.5]) texture(w, h, gain: gain)];
      final aligned = ImageAlignmentService.align(images: [...images], width: w, height: h);
      final expected = HdrFusionService.fuse(aligned.images, aligned.width, aligned.height);
      final result = await merged(write(images, w, h));
      expect((result.width, result.height), (aligned.width, aligned.height));
      expect(result.getBytes(order: img.ChannelOrder.rgba), expected);
    });

    test('手持拍的一组，对齐之后裁小了：照裁过的尺寸存', () async {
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
