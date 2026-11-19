// 全图超分的运行状态：取消、失败、isolate 意外退出之后，下一次超分都会真的执行；
// 同一时间只跑一个，后来的请求排队等待，不会被跳过。
//
// 走真实的 Isolate.spawn / kill；只把 isolate 里的推理换成假的（不需要 ONNX）。
// 假推理按源图宽度决定行为。最后一组走真实的 Exporter.exportDocument（app 的导出入口，标准图片路径）。

import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/render/export/exporter.dart';
import 'package:e4pix/render/graph/shader_registry.dart';
import 'package:e4pix/services/sr/sr_service.dart';

import 'helpers/render_helpers.dart';

const _hang = 1; // 很久都跑不完（同步占住 isolate，和真实推理一样）
const _throws = 2; // 推理抛出未捕获的异常
const _quick = 3; // 立即返回 2 倍尺寸的结果
const _slow = 4; // 约 600ms 后返回结果
const _dies = 5; // isolate 没给结果就退出（模拟被 kill、崩溃）
const _reports = 6; // 自己捕获错误、发回错误描述（和真实入口一样）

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

  switch (p.srcW) {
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

  /// 超分一张宽 [behavior]、高 2 的图（CPU 上的 RGBA，与导出给它的一样）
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

  group('导出', () {
    late ShaderRegistry shaders;
    late Directory tmp;

    setUpAll(() async {
      shaders = await loadShaderRegistry();
      tmp = Directory.systemTemp.createTempSync('e4pix_export_sr_');
    });

    tearDownAll(() => tmp.deleteSync(recursive: true));

    /// 导出一张宽 [behavior]、高 2 的 PNG（开超分），返回导出图的尺寸
    Future<List<int>> export(int behavior, {CancelCheck? isCancelled}) async {
      final input = p.join(tmp.path, 'in_$behavior.png');
      final img = await _image(behavior);
      final png = await img.toByteData(format: ui.ImageByteFormat.png);
      File(input).writeAsBytesSync(png!.buffer.asUint8List());
      final f = await Exporter.exportDocument(
        inputPath: input,
        outputDir: tmp.path,
        filenameTemplate: 'out_$behavior',
        seq: 0,
        usedNames: {},
        format: ExportFormat.png,
        shaders: shaders,
        document: EditDocument(source: SourceInfo(behavior, 2), output: const OutputParams(srEnabled: true)),
        writeExif: false,
        isCancelled: isCancelled,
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
  });
}
