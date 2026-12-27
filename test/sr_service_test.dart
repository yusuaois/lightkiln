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

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/models/watermark_config.dart';
import 'package:e4pix/render/export/export_pixels.dart';
import 'package:e4pix/render/export/exporter.dart';
import 'package:e4pix/render/graph/shader_registry.dart';
import 'package:e4pix/services/sr/sr_service.dart';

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

  test('运行中取消：kill isolate，之后再超分会真的执行', () async {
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

  test('取消：isolate 看到记号自己退出，不用等到 kill', () async {
    // A very long grace period: a kill would take a minute.
    sr = SrService.forTesting(_fakeEntry, exitGrace: const Duration(minutes: 1));
    var cancel = false;
    Timer(const Duration(milliseconds: 300), () => cancel = true);
    final sw = Stopwatch()..start();
    await expectLater(run(_stops, isCancelled: () => cancel), throwsA(isA<SrCancelledException>()));
    expect(sw.elapsed, lessThan(const Duration(seconds: 5)));
  });

  test('前一个的 isolate 真的退出了，下一次才查内存、才开始', () async {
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
      expect(seen, [0, 1], reason: '行为 $behavior');
    }
  });

  test('给了结果却一直不退出：过了等的时间 kill 掉，结果照用', () async {
    expect((await run(_stays)).width, _stays * 2);
    expect((await run(_quick)).width, _quick * 2);
  });

  test('算到几成一路说出来；量到推理一个像素要多久，半路取消的也算', () async {
    expect(sr.pace.value, isNull);
    await run(_quick);
    expect(sr.pace.value, isNull, reason: '没有报过进度');

    final progress = <double>[];
    final rgba = Uint8List(_counts * 2 * 4);
    await sr.upscaleFull(rgba: rgba, width: _counts, height: 2, onProgress: progress.add);
    expect(progress, [0, 0.25, 0.5, 0.75, 1]);
    // Four tiles take at least 200 ms, longer on a slow machine.
    final whole = sr.pace.value!;
    expect(whole, greaterThanOrEqualTo(195000 / (_counts * 2)));
    await run(_quick);
    expect(sr.pace.value, whole, reason: '这一次没有报过进度，上一次量到的留着');

    var cancel = false;
    Timer(const Duration(milliseconds: 600), () => cancel = true);
    await expectLater(run(_stopsHalf, isCancelled: () => cancel), throwsA(isA<SrCancelledException>()));
    expect(sr.pace.value, isNot(whole));
    expect(sr.pace.value, greaterThanOrEqualTo(95000 / (_stopsHalf * 2 / 2)));
  });

  test('加载模型的时间不算在里面', () async {
    await run(_loads);
    expect(sr.pace.value! * SrService.inferredPixels(_loads, 2), inInclusiveRange(45000, 900000));
  });

  test('要推理的像素：一块以内就是图的大小，大图连重叠的部分', () {
    expect(SrService.inferredPixels(112, 112), 112 * 112);
    // 0–128, 104–130.
    expect(SrService.inferredPixels(130, 1), 128 + 26);
    final ratio = SrService.inferredPixels(6000, 4000) / (6000 * 4000);
    expect(ratio, closeTo((128 / 112) * (128 / 112), 0.01));
  });

  test('要量的时候前面还有一张在算：用那一张量到的，不再量一块', () async {
    final photo = sr.upscaleFull(rgba: Uint8List(_counts * 2 * 4), width: _counts, height: 2);
    final measuring = sr.measure();
    await photo;
    final pace = sr.pace.value;
    expect(pace, isNotNull);
    await measuring;
    expect(sr.pace.value, pace);
  });

  test('量一块：不成时不抛，之后照常', () async {
    final broken = SrService.forTesting(_fakeEntry, availableMemory: () => 0);
    await broken.measure();
    expect(broken.pace.value, isNull);
  });

  test('推理出错、自己报告错误、isolate 意外退出：都报失败，之后照样执行', () async {
    for (final behavior in [_throws, _reports, _dies]) {
      await expectLater(
        run(behavior),
        throwsA(isA<SrFailedException>()),
        reason: '行为 $behavior',
      );
      final out = await run(_quick);
      expect(out.width, _quick * 2, reason: '行为 $behavior 之后');
    }
  });

  test('有一个在跑时，新的请求排队等它结束，不会跳过', () async {
    final finished = <int>[];
    final slow = run(_slow).then((img) => finished.add(img.width));
    await Future<void>.delayed(const Duration(milliseconds: 50));
    final quick = run(_quick).then((img) => finished.add(img.width));
    await Future.wait([slow, quick]);
    expect(finished, [_slow * 2, _quick * 2]);
  });

  test('排队中取消：只结束自己，不影响正在跑的，后面的请求仍然排在正在跑的之后', () async {
    final finished = <String>[];
    final slow = run(_slow).then((_) => finished.add('slow'));
    await Future<void>.delayed(const Duration(milliseconds: 50));
    var cancel = false;
    final cancelled = run(_quick, isCancelled: () => cancel).then(
      (_) => finished.add('cancelled 的请求不该完成'),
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

  test('加载模型：同时要几次只加载一次；没加载成时不再试，要求重试才试', () async {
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
    expect(await Future.wait(again), [true, true], reason: '正在重试时来要的等这一次');
    expect(sr.available, isTrue);
    expect(await sr.ensureLoaded(retry: true), isTrue);
    expect(loads, hasLength(2));
  });

  group('内存保护', () {
    const gb = 1 << 30;

    Future<SrIsolateResult> runOn(SrService service, int behavior) =>
        service.upscaleFull(rgba: Uint8List(behavior * 2 * 4), width: behavior, height: 2);

    test('estimateFullBytes：与像素数成正比，2400 万像素约 3 GB、6100 万像素约 7 GB', () {
      expect(SrService.estimateFullBytes(0, 0), SrService.kSrFixedBytes);
      final mp24 = SrService.estimateFullBytes(6000, 4000);
      expect(mp24, 6000 * 4000 * SrService.kSrBytesPerInputPixel + SrService.kSrFixedBytes);
      expect(mp24 / gb, inInclusiveRange(2.8, 3.2));
      expect(SrService.estimateFullBytes(9504, 6336) / gb, inInclusiveRange(6.6, 7.2));
      // Per input pixel: input 4 + float accumulation 64 + weights 16 + output 16 + copy when
      // sending back 16.
      expect(SrService.kSrBytesPerInputPixel, 116);
    });

    test('内存不够：抛 SrInsufficientMemoryException（也是 SrFailedException），不启动 isolate；够了之后照常执行', () async {
      var available = SrService.estimateFullBytes(_hang, 2) - 1;
      final service = SrService.forTesting(_fakeEntry, availableMemory: () => available);
      final sw = Stopwatch()..start();
      // The fake inference _hang would block the isolate for 60 s, so an immediate failure shows
      // that it did not start.
      await expectLater(
        runOn(service, _hang),
        throwsA(
          isA<SrInsufficientMemoryException>()
              .having((e) => e, '也是 SrFailedException', isA<SrFailedException>())
              .having((e) => e.requiredBytes, 'requiredBytes', SrService.estimateFullBytes(_hang, 2))
              .having((e) => e.availableBytes, 'availableBytes', available)
              .having((e) => e.toString(), '说明', contains('not enough memory')),
        ),
      );
      expect(sw.elapsed, lessThan(const Duration(seconds: 3)));

      available = SrService.estimateFullBytes(_quick, 2);
      final out = await runOn(service, _quick);
      expect([out.width, out.height], [_quick * 2, 4]);
    });

    test('要留着的量算在里面：可用内存要 ≥ 估算 + 留着的量', () async {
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

    test('读不到可用内存（没有实现的平台）：不拦', () async {
      final service = SrService.forTesting(_fakeEntry, availableMemory: () => null, memoryReserve: 2 * gb);
      expect((await runOn(service, _quick)).width, _quick * 2);
      service.ensureMemoryFor(100000, 100000);
    });

    test('排队的请求轮到它时才检查：等待期间内存变得不够，就在轮到时失败，不影响正在跑的', () async {
      var available = 1 << 40;
      final service = SrService.forTesting(_fakeEntry, availableMemory: () => available);
      final finished = <String>[];
      final slow = runOn(service, _slow).then((_) => finished.add('slow'));
      await Future<void>.delayed(const Duration(milliseconds: 50));
      final queued = runOn(service, _never).then(
        (_) => finished.add('排队的请求不该完成'),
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

  group('导出', () {
    late ShaderRegistry shaders;
    late Directory tmp;

    setUpAll(() async {
      shaders = await loadShaderRegistry();
      tmp = Directory.systemTemp.createTempSync('e4pix_export_sr_');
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

    test('超分中取消导出，再次导出时超分真的执行（输出是 2 倍尺寸）', () async {
      var cancel = false;
      Timer(const Duration(milliseconds: 500), () => cancel = true);
      await expectLater(
        export(_hang, isCancelled: () => cancel),
        throwsA(isA<ExportCancelledException>()),
      );
      expect(await export(_quick), [_quick * 2, 4]);
    });

    test('超分失败时导出任务失败，不导出没有超分的图', () async {
      await expectLater(export(_reports), throwsA(isA<SrFailedException>()));
      expect(File(p.join(tmp.path, 'out_$_reports.png')).existsSync(), isFalse);
    });

    test('超分的内存不够：导出在解码之前就失败，不写文件', () async {
      sr = SrService.forTesting(_fakeEntry, availableMemory: () => 0);
      final before = ExportPixels.debugLiveCount;
      final stages = <String>[];
      await expectLater(
        export(_never, onProgress: (_, stage) => stages.add(stage)),
        throwsA(isA<SrInsufficientMemoryException>()),
      );
      expect(stages, isEmpty, reason: '还没有开始解码');
      expect(File(p.join(tmp.path, 'out_$_never.png')).existsSync(), isFalse);
      expect(ExportPixels.debugLiveCount, before);
    });

    test('解码前够、渲染完不够：导出失败，不导出没有超分的图，缓冲已释放', () async {
      var checks = 0;
      sr = SrService.forTesting(_fakeEntry, availableMemory: () => ++checks == 1 ? 1 << 40 : 0);
      final before = ExportPixels.debugLiveCount;
      final stages = <String>[];
      await expectLater(
        export(_never, onProgress: (_, stage) => stages.add(stage)),
        throwsA(isA<SrInsufficientMemoryException>()),
      );
      expect(checks, 2, reason: '解码之前查一次，超分开始之前再查一次');
      expect(stages, contains('exportSuperRes'), reason: '走到了超分这一步');
      expect(File(p.join(tmp.path, 'out_$_never.png')).existsSync(), isFalse);
      expect(ExportPixels.debugLiveCount, before);
    });

    test('超分之后还要加边框：进度只往前走', () async {
      final seen = <double>[];
      await export(
        _counts,
        watermark: const WatermarkConfig(enabled: true, backgroundType: BackgroundType.solidColor, showExif: false),
        onProgress: (fraction, _) => seen.add(fraction),
      );
      expect(seen, [...seen]..sort());
    });

    test('开了超分、内存够：照常导出 2 倍的图', () async {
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
