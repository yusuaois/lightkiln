// Run state of full-image super-resolution. After a cancel, a failure or an unexpected exit of the
// isolate, the next one really runs. Only one runs at a time, and later requests wait in a queue
// instead of being skipped.
//
// A cancel first asks the isolate to free everything and exit, since a kill does not return native
// memory, and kills it only after a grace period. The next one starts only when it has really
// exited.
//
// Uses the real Isolate.spawn and kill. Only the inference inside is faked, so ONNX is not needed,
// and the source width selects its behavior. The last group uses the real Exporter.exportDocument
// (the export entry point of the app, for standard photos).
//
// Memory guard: the memory needed is estimated before the start. When it exceeds what the system
// has available, minus a reserve, the run ends with SrInsufficientMemoryException without starting
// an isolate. The export then fails instead of saving an image without super-resolution. The tests
// set the available memory; see test/utils/system_memory_test.dart for reading the real one. Also
// runs on devices, in the sr group of the device suite.

import 'dart:async';
import 'dart:ffi' hide Size;
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:ffi/ffi.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/models/watermark_config.dart';
import 'package:lightkiln/render/export/export_pixels.dart';
import 'package:lightkiln/render/export/exporter.dart';
import 'package:lightkiln/render/graph/shader_registry.dart';
import 'package:lightkiln/services/sr/sr_service.dart';

import 'helpers/render_helpers.dart';

const _hang = 1; // takes forever (blocks the isolate synchronously, like real inference)
const _throws = 2; // inference throws an uncaught exception
const _quick = 3; // returns a result of twice the size at once
const _slow = 4; // returns the result after about 600 ms
const _dies = 5; // the isolate exits without a result (as if killed or crashed)
const _reports = 6; // catches the error and sends back its description, like the real entry point
const _never = 7; // must not start: the fake inference does not know this width, so the isolate exits without sending anything, which is another failure
const _stops = 8; // computes until canceled, then exits at once
const _stopsLate = 9; // computes until canceled, then exits 400 ms later
const _lingers = 10; // returns the result at once and exits 400 ms later
const _stays = 11; // returns the result at once and never exits
const _counts = 12; // computes four tiles of 50 ms each and reports each one
const _stopsHalf = 13; // computes two of four tiles, then waits for the cancel
const _loads = 14; // loads for 1 s, then computes one tile in 50 ms
const _tile = 112; // the small tile that measures the speed, done at once

/// An image [behavior] wide and 2 high whose first 8 bytes are the address of [exitFlag]. Fake
/// inferences that exit late write 1 there before exiting.
Uint8List _marked(int behavior, Pointer<Uint8> exitFlag) {
  final rgba = Uint8List(behavior * 2 * 4);
  ByteData.sublistView(rgba).setInt64(0, exitFlag.address);
  return rgba;
}

void _fakeEntry(SrIsolateParams p) {
  void busyFor(Duration d) {
    final sw = Stopwatch()..start();
    while (sw.elapsed < d) {}
  }

  void reply() => p.sendPort.send(
    SrIsolateResult(
      bytes: Uint8List(p.srcW * 2 * p.srcH * 2 * 4)..fillRange(0, 4, 255),
      width: p.srcW * 2,
      height: p.srcH * 2,
    ),
  );

  void untilCancelled() {
    while (!p.cancelled) {
      sleep(const Duration(milliseconds: 20)); // one tile
    }
  }

  void exitLate() {
    busyFor(const Duration(milliseconds: 400));
    Pointer<Uint8>.fromAddress(ByteData.sublistView(p.srcBytes).getInt64(0)).value = 1;
  }

  switch (p.srcW) {
    case _stops:
      untilCancelled();
    case _stopsLate:
      untilCancelled();
      exitLate();
    case _lingers:
      reply();
      exitLate();
    case _stays:
      reply();
      ReceivePort();
    case _hang:
      busyFor(const Duration(seconds: 60));
      reply();
    case _throws:
      throw StateError('boom');
    case _quick:
      reply();
    case _slow:
      busyFor(const Duration(milliseconds: 600));
      reply();
    case _counts || _stopsHalf:
      p.sendPort.send(0.0);
      for (var i = 1; i <= 4; i++) {
        busyFor(const Duration(milliseconds: 50));
        p.sendPort.send(i / 4);
        if (i == 2 && p.srcW == _stopsHalf) return untilCancelled();
      }
      reply();
    case _loads:
      busyFor(const Duration(seconds: 1));
      p.sendPort.send(0.0);
      busyFor(const Duration(milliseconds: 50));
      p.sendPort.send(1.0);
      reply();
    case _tile:
      p.sendPort.send(0.0);
      p.sendPort.send(1.0);
      reply();
    case _dies:
      Isolate.current.kill(priority: Isolate.immediate);
    case _reports:
      p.sendPort.send('inference failed');
  }
}

Future<ui.Image> _image(int width) async {
  final rec = ui.PictureRecorder();
  ui.Canvas(rec).drawRect(
    ui.Rect.fromLTWH(0, 0, width.toDouble(), 2),
    ui.Paint()..color = const ui.Color(0xFF808080),
  );
  final pic = rec.endRecording();
  final img = await pic.toImage(width, 2);
  pic.dispose();
  return img;
}

void main() {
  late SrService sr;

  setUp(() => sr = SrService.forTesting(_fakeEntry));

  /// Super-resolution of an image [behavior] wide and 2 high (RGBA on the CPU, as the export passes
  /// it).
  Future<SrIsolateResult> run(int behavior, {bool Function()? isCancelled}) => sr.upscaleFull(
    rgba: Uint8List(behavior * 2 * 4)..fillRange(0, behavior * 2 * 4, 128),
    width: behavior,
    height: 2,
    isCancelled: isCancelled,
  );

  test('canceled while running: kills the isolate, and the next one really runs', () async {
    var cancel = false;
    Timer(const Duration(milliseconds: 300), () => cancel = true);
    final sw = Stopwatch()..start();
    await expectLater(
      run(_hang, isCancelled: () => cancel),
      throwsA(isA<SrCancelledException>()),
    );
    expect(sw.elapsed, lessThan(const Duration(seconds: 5)));

    final out = await run(_quick);
    expect([out.width, out.height], [_quick * 2, 4]);
  });

  test('cancel: the isolate sees the flag and exits on its own, without waiting for the kill', () async {
    // A very long grace period: a kill would take a minute.
    sr = SrService.forTesting(_fakeEntry, exitGrace: const Duration(minutes: 1));
    var cancel = false;
    Timer(const Duration(milliseconds: 300), () => cancel = true);
    final sw = Stopwatch()..start();
    await expectLater(run(_stops, isCancelled: () => cancel), throwsA(isA<SrCancelledException>()));
    expect(sw.elapsed, lessThan(const Duration(seconds: 5)));
  });

  test('the next one checks the memory and starts only when the previous isolate has really exited', () async {
    final exited = calloc<Uint8>();
    addTearDown(() => calloc.free(exited));
    for (final behavior in [_stopsLate, _lingers]) {
      exited.value = 0;
      final seen = <int>[];
      final service = SrService.forTesting(
        _fakeEntry,
        exitGrace: const Duration(minutes: 1),
        availableMemory: () {
          seen.add(exited.value);
          return 1 << 40;
        },
      );
      var cancel = false;
      if (behavior == _stopsLate) Timer(const Duration(milliseconds: 300), () => cancel = true);
      final first = service.upscaleFull(
        rgba: _marked(behavior, exited),
        width: behavior,
        height: 2,
        isCancelled: () => cancel,
      );
      final next = service.upscaleFull(rgba: Uint8List(_quick * 2 * 4), width: _quick, height: 2);
      if (behavior == _stopsLate) {
        await expectLater(first, throwsA(isA<SrCancelledException>()));
      } else {
        expect((await first).width, behavior * 2);
      }
      expect((await next).width, _quick * 2);
      expect(seen, [0, 1], reason: 'behavior $behavior');
    }
  });

  test('returned a result but never exits: killed after the grace period, and the result is used', () async {
    expect((await run(_stays)).width, _stays * 2);
    expect((await run(_quick)).width, _quick * 2);
  });

  test('reports progress along the way and measures the inference time per pixel, also for a run that is canceled halfway', () async {
    expect(sr.pace.value, isNull);
    await run(_quick);
    expect(sr.pace.value, isNull, reason: 'no progress was reported');

    final progress = <double>[];
    final rgba = Uint8List(_counts * 2 * 4);
    await sr.upscaleFull(rgba: rgba, width: _counts, height: 2, onProgress: progress.add);
    expect(progress, [0, 0.25, 0.5, 0.75, 1]);
    // Four tiles take 200 ms or more. A busy machine can handle the first report late, so only half is certain.
    final whole = sr.pace.value!;
    expect(whole, greaterThan(100000 / (_counts * 2)));
    await run(_quick);
    expect(sr.pace.value, whole, reason: 'this run reported no progress, so the earlier measurement stays');

    var cancel = false;
    Timer(const Duration(milliseconds: 600), () => cancel = true);
    await expectLater(run(_stopsHalf, isCancelled: () => cancel), throwsA(isA<SrCancelledException>()));
    expect(sr.pace.value, isNot(whole));
    expect(sr.pace.value, greaterThan(50000 / (_stopsHalf * 2 / 2)));
  });

  test('the time to load the model does not count', () async {
    await run(_loads);
    expect(sr.pace.value! * SrService.inferredPixels(_loads, 2), inInclusiveRange(45000, 900000));
  });

  test('pixels to infer: the image size within one tile, and including the overlaps for a large image', () {
    expect(SrService.inferredPixels(112, 112), 112 * 112);
    // 0–128, 104–130.
    expect(SrService.inferredPixels(130, 1), 128 + 26);
    final ratio = SrService.inferredPixels(6000, 4000) / (6000 * 4000);
    expect(ratio, closeTo((128 / 112) * (128 / 112), 0.01));
  });

  test('another image is still running when the speed is needed: its measurement is used, and no tile is measured', () async {
    final photo = sr.upscaleFull(rgba: Uint8List(_counts * 2 * 4), width: _counts, height: 2);
    final measuring = sr.measure();
    await photo;
    final pace = sr.pace.value;
    expect(pace, isNotNull);
    await measuring;
    expect(sr.pace.value, pace);
  });

  test('measuring a tile: a failure does not throw, and everything works afterwards', () async {
    final broken = SrService.forTesting(_fakeEntry, availableMemory: () => 0);
    await broken.measure();
    expect(broken.pace.value, isNull);
  });

  test('an inference error, an error it reports itself, an unexpected exit of the isolate: all are failures, and the next one runs as usual', () async {
    for (final behavior in [_throws, _reports, _dies]) {
      await expectLater(
        run(behavior),
        throwsA(isA<SrFailedException>()),
        reason: 'behavior $behavior',
      );
      final out = await run(_quick);
      expect(out.width, _quick * 2, reason: 'after behavior $behavior');
    }
  });

  test('while one is running, a new request waits for its end and is not skipped', () async {
    final finished = <int>[];
    final slow = run(_slow).then((img) => finished.add(img.width));
    await Future<void>.delayed(const Duration(milliseconds: 50));
    final quick = run(_quick).then((img) => finished.add(img.width));
    await Future.wait([slow, quick]);
    expect(finished, [_slow * 2, _quick * 2]);
  });

  test('canceled in the queue: ends only itself, does not affect the running one, and later requests still wait for the running one', () async {
    final finished = <String>[];
    final slow = run(_slow).then((_) => finished.add('slow'));
    await Future<void>.delayed(const Duration(milliseconds: 50));
    var cancel = false;
    final cancelled = run(_quick, isCancelled: () => cancel).then(
      (_) => finished.add('a canceled request must not complete'),
      onError: (Object e) {
        expect(e, isA<SrCancelledException>());
        finished.add('cancelled');
      },
    );
    final after = run(_quick).then((_) => finished.add('after'));
    cancel = true;
    await Future.wait([slow, cancelled, after]);
    expect(finished, ['cancelled', 'slow', 'after']);
  });

  test('loading the model: several requests at once load it only once; a failed load is not repeated unless a retry is asked for', () async {
    final loads = <Completer<bool>>[];
    final sr = SrService.forTesting(_fakeEntry, load: () => (loads..add(Completer())).last.future);
    final both = [sr.ensureLoaded(), sr.ensureLoaded(retry: true)];
    await pumpEventQueue();
    loads.single.complete(false);
    expect(await Future.wait(both), [false, false]);
    expect(await sr.ensureLoaded(), isFalse);
    expect(sr.available, isFalse);
    expect(loads, hasLength(1));

    final again = [sr.ensureLoaded(retry: true), sr.ensureLoaded()];
    await pumpEventQueue();
    loads.last.complete(true);
    expect(await Future.wait(again), [true, true], reason: 'requests during a retry wait for it');
    expect(sr.available, isTrue);
    expect(await sr.ensureLoaded(retry: true), isTrue);
    expect(loads, hasLength(2));
  });

  test('a tile with an odd side repeats its last pixel: black there would darken the edge of the photo', () {
    // The last three columns of a 5×3 image.
    final rgba = Uint8List.fromList([
      for (var i = 0; i < 5 * 3; i++) ...[i, 100 + i, 200 + i, 255],
    ]);
    const pixels = [2, 3, 4, 4, 7, 8, 9, 9, 12, 13, 14, 14, 12, 13, 14, 14];
    expect(SrService.tileInput(rgba, 5, 2, 0, 3, 3), [
      for (final channel in const [0, 100, 200])
        for (final i in pixels) closeTo((channel + i) / 255, 1e-6),
    ]);
  });

  group('memory guard', () {
    const gb = 1 << 30;

    Future<SrIsolateResult> runOn(SrService service, int behavior) =>
        service.upscaleFull(rgba: Uint8List(behavior * 2 * 4), width: behavior, height: 2);

    test('estimateFullBytes: proportional to the pixels, about 3 GB for 24 megapixels and 7 GB for 61 megapixels', () {
      expect(SrService.estimateFullBytes(0, 0), SrService.kSrFixedBytes);
      final mp24 = SrService.estimateFullBytes(6000, 4000);
      expect(mp24, 6000 * 4000 * SrService.kSrBytesPerInputPixel + SrService.kSrFixedBytes);
      expect(mp24 / gb, inInclusiveRange(2.8, 3.2));
      expect(SrService.estimateFullBytes(9504, 6336) / gb, inInclusiveRange(6.6, 7.2));
      // Per input pixel: input 4 + float accumulation 64 + weights 16 + output 16 + copy when
      // sending back 16.
      expect(SrService.kSrBytesPerInputPixel, 116);
    });

    test('not enough memory: throws SrInsufficientMemoryException (also an SrFailedException) without starting an isolate, and runs as usual once there is enough', () async {
      var available = SrService.estimateFullBytes(_hang, 2) - 1;
      final service = SrService.forTesting(_fakeEntry, availableMemory: () => available);
      final sw = Stopwatch()..start();
      // The fake inference _hang would block the isolate for 60 s, so an immediate failure shows
      // that it did not start.
      await expectLater(
        runOn(service, _hang),
        throwsA(
          isA<SrInsufficientMemoryException>()
              .having((e) => e, 'is an SrFailedException too', isA<SrFailedException>())
              .having((e) => e.requiredBytes, 'requiredBytes', SrService.estimateFullBytes(_hang, 2))
              .having((e) => e.availableBytes, 'availableBytes', available)
              .having((e) => e.toString(), 'description', contains('not enough memory')),
        ),
      );
      expect(sw.elapsed, lessThan(const Duration(seconds: 3)));

      available = SrService.estimateFullBytes(_quick, 2);
      final out = await runOn(service, _quick);
      expect([out.width, out.height], [_quick * 2, 4]);
    });

    test('the reserve counts: available memory must be at least the estimate plus the reserve', () async {
      var available = 0;
      final service = SrService.forTesting(_fakeEntry, availableMemory: () => available, memoryReserve: 2 * gb);
      final need = SrService.estimateFullBytes(_quick, 2);
      available = need + 2 * gb - 1;
      await expectLater(
        runOn(service, _quick),
        throwsA(isA<SrInsufficientMemoryException>().having((e) => e.reserveBytes, 'reserveBytes', 2 * gb)),
      );
      available = need + 2 * gb;
      expect((await runOn(service, _quick)).width, _quick * 2);
    });

    test('available memory is unknown (platform without support): not blocked', () async {
      final service = SrService.forTesting(_fakeEntry, availableMemory: () => null, memoryReserve: 2 * gb);
      expect((await runOn(service, _quick)).width, _quick * 2);
      service.ensureMemoryFor(100000, 100000);
    });

    test('a queued request is checked when its turn comes: if memory has run short by then it fails, without affecting the running one', () async {
      var available = 1 << 40;
      final service = SrService.forTesting(_fakeEntry, availableMemory: () => available);
      final finished = <String>[];
      final slow = runOn(service, _slow).then((_) => finished.add('slow'));
      await Future<void>.delayed(const Duration(milliseconds: 50));
      final queued = runOn(service, _never).then(
        (_) => finished.add('the queued request must not complete'),
        onError: (Object e) {
          expect(e, isA<SrInsufficientMemoryException>());
          finished.add('refused');
        },
      );
      available = 0;
      await Future.wait([slow, queued]);
      expect(finished, ['slow', 'refused']);
      available = 1 << 40;
      expect((await runOn(service, _quick)).width, _quick * 2);
    });
  });

  group('export', () {
    late ShaderRegistry shaders;
    late Directory tmp;

    setUpAll(() async {
      shaders = await loadShaderRegistry();
      tmp = Directory.systemTemp.createTempSync('lightkiln_export_sr_');
    });

    tearDownAll(() => tmp.deleteSync(recursive: true));

    /// Exports a PNG [behavior] wide and 2 high with super-resolution and returns the size of the
    /// exported image.
    Future<List<int>> export(
      int behavior, {
      CancelCheck? isCancelled,
      ExportProgress? onProgress,
      WatermarkConfig? watermark,
    }) async {
      final input = p.join(tmp.path, 'in_$behavior.png');
      final img = await _image(behavior);
      final png = await img.toByteData(format: ui.ImageByteFormat.png);
      File(input).writeAsBytesSync(png!.buffer.asUint8List());
      final f = await Exporter.exportDocument(
        inputPath: input,
        outputDir: tmp.path,
        filenameTemplate: 'out_$behavior',
        seq: 0,
        format: ExportFormat.png,
        shaders: shaders,
        document: EditDocument(source: SourceInfo(behavior, 2), output: const OutputParams(srEnabled: true)),
        writeExif: false,
        watermarkConfig: watermark,
        isCancelled: isCancelled,
        onProgress: onProgress,
        srService: sr,
      );
      final codec = await ui.instantiateImageCodec(f.readAsBytesSync());
      final out = (await codec.getNextFrame()).image;
      return [out.width, out.height];
    }

    test('export canceled during super-resolution: the next export really runs it (output is twice the size)', () async {
      var cancel = false;
      Timer(const Duration(milliseconds: 500), () => cancel = true);
      await expectLater(
        export(_hang, isCancelled: () => cancel),
        throwsA(isA<ExportCancelledException>()),
      );
      expect(await export(_quick), [_quick * 2, 4]);
    });

    test('when super-resolution fails the export job fails instead of saving an image without it', () async {
      await expectLater(export(_reports), throwsA(isA<SrFailedException>()));
      expect(File(p.join(tmp.path, 'out_$_reports.png')).existsSync(), isFalse);
    });

    test('not enough memory for super-resolution: the export fails before decoding and writes no file', () async {
      sr = SrService.forTesting(_fakeEntry, availableMemory: () => 0);
      final before = ExportPixels.debugLiveCount;
      final stages = <String>[];
      await expectLater(
        export(_never, onProgress: (_, stage) => stages.add(stage)),
        throwsA(isA<SrInsufficientMemoryException>()),
      );
      expect(stages, isEmpty, reason: 'decoding has not started');
      expect(File(p.join(tmp.path, 'out_$_never.png')).existsSync(), isFalse);
      expect(ExportPixels.debugLiveCount, before);
    });

    test('enough before decoding but not after rendering: the export fails instead of saving an image without super-resolution, and the buffers are released', () async {
      var checks = 0;
      sr = SrService.forTesting(_fakeEntry, availableMemory: () => ++checks == 1 ? 1 << 40 : 0);
      final before = ExportPixels.debugLiveCount;
      final stages = <String>[];
      await expectLater(
        export(_never, onProgress: (_, stage) => stages.add(stage)),
        throwsA(isA<SrInsufficientMemoryException>()),
      );
      expect(checks, 2, reason: 'checked once before decoding and again before super-resolution starts');
      expect(stages, contains('exportSuperRes'), reason: 'reached the super-resolution step');
      expect(File(p.join(tmp.path, 'out_$_never.png')).existsSync(), isFalse);
      expect(ExportPixels.debugLiveCount, before);
    });

    test('adding a border after super-resolution: progress only goes forward', () async {
      final seen = <double>[];
      await export(
        _counts,
        watermark: const WatermarkConfig(enabled: true, backgroundType: BackgroundType.solidColor, showExif: false),
        onProgress: (fraction, _) => seen.add(fraction),
      );
      expect(seen, [...seen]..sort());
    });

    test('super-resolution on with enough memory: exports the image at twice the size', () async {
      var checks = 0;
      sr = SrService.forTesting(
        _fakeEntry,
        availableMemory: () {
          checks++;
          return SrService.estimateFullBytes(_quick, 2);
        },
      );
      expect(await export(_quick), [_quick * 2, 4]);
      expect(checks, 2);
    });
  });
}
