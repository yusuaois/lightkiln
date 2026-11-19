// 水印 / 边框按块合成（阶段 6 子步骤 f）。设备上也跑（设备套件的 export 组）。
//
// 整幅图在 CPU 缓冲里，画布逐块画：每块录制同一组绘制命令（画布平移），原图只上传这一块用到的那部分。
// - 块怎么分结果都一样，只差取整：主机（软件光栅）上最多 1 级、不到 0.1% 的像素（原图的一部分当纹理时取样
//   坐标的浮点末位不同）；Windows 的 GPU 后端上约 1% 的像素差 1 级（带圆角的阴影每块各算一遍），文字被块的边界
//   切到时紧挨边界的一两行差到 2 级。判据取两者都容得下的：最多 2 级、不到 3% 的像素；
// - 块的边界不穿过圆角，只有含圆角的块用圆角矩形裁剪：被画布边界切开的曲线在 Skia 的软件光栅上会差零点几个
//   像素（弧上的抗锯齿像素差十几到几十级）；GPU 后端按画布的范围选裁剪的实现，原图直边上那一行抗锯齿像素
//   会差几十级。这两种情况下判据都会不过；
// - 画布超过最大纹理边长也能合成；取消、失败时释放缓冲；
// - 走 `Exporter.exportDocument`：输出就是「渲染结果 → 合成」的画布。
// 与改动前（整幅 ui.Image 一次画完）的差别是一次性量的，记在 docs/plan/06-stage6-plan.md「6f 的结果」：纯色背景
// 最多差 1 级；模糊背景差 1–2 级（缩略图改成在 CPU 上按块平均）。

import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart' show Color;
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/models/watermark_config.dart';
import 'package:e4pix/render/export/export_pixels.dart';
import 'package:e4pix/render/export/exporter.dart';
import 'package:e4pix/render/export/watermark_exporter.dart';
import 'package:e4pix/render/gpu_limits.dart';
import 'package:e4pix/render/graph/shader_registry.dart';

import '../../helpers/doc_v2_samples.dart';
import '../../helpers/render_helpers.dart';

const _exif = ExifMode.custom;

const _cases = <String, WatermarkConfig>{
  '默认（模糊背景，原图 0.85）': WatermarkConfig(enabled: true, exifMode: _exif, customExifText: 'e4pix 50mm f/1.8 1/250s ISO 100'),
  '纯色，原图 1.0': WatermarkConfig(
    enabled: true,
    backgroundType: BackgroundType.solidColor,
    backgroundColor: Color(0xFFF2F2F2),
    imageScale: 1.0,
    exifMode: _exif,
    customExifText: 'e4pix',
  ),
  '纯色，原图 0.5，方形画布，叠加，大圆角 + 阴影': WatermarkConfig(
    enabled: true,
    backgroundType: BackgroundType.solidColor,
    imageScale: 0.5,
    canvasAspectRatio: CanvasAspectRatio.square,
    infoPlacement: InfoPlacement.overlayBottomRight,
    exifMode: _exif,
    customExifText: 'overlay text',
    cornerRadius: 40,
    shadowIntensity: 1.0,
  ),
  '模糊背景，原图 1.0，无圆角无阴影': WatermarkConfig(enabled: true, imageScale: 1.0, cornerRadius: 0, shadowIntensity: 0, showExif: false),
};

(int differing, int maxDiff) _diff(Uint8List a, Uint8List b) {
  expect(a.length, b.length);
  var n = 0, max = 0;
  for (var i = 0; i < a.length; i += 4) {
    var m = 0;
    for (var c = 0; c < 4; c++) {
      m = math.max(m, (a[i + c] - b[i + c]).abs());
    }
    if (m > 0) n++;
    max = math.max(max, m);
  }
  return (n, max);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() {
    WatermarkExporter.debugTileEdge = null;
    GpuLimits.debugMaxTextureSize = null;
    Exporter.debugBlockEdge = null;
  });

  Future<ExportPixels> photo(int w, int h) async {
    final src = await photoLikeSource(w, h, sensorNoise: 4);
    try {
      final bd = await src.toByteData(format: ui.ImageByteFormat.rawRgba);
      return ExportPixels.copyOf(bd!.buffer.asUint8List(), w, h);
    } finally {
      src.dispose();
    }
  }

  group('块怎么分结果都一样', () {
    for (final size in [(1536, 1024), (1000, 1500)]) {
      for (final e in _cases.entries) {
        test('${size.$1}×${size.$2} ${e.key}', () async {
          final px = await photo(size.$1, size.$2);
          addTearDown(px.dispose);
          Future<(Uint8List, int, int)> run(int edge) async {
            WatermarkExporter.debugTileEdge = edge;
            final out = await WatermarkExporter.composite(image: px, config: e.value, metadata: null);
            try {
              return (Uint8List.fromList(out.bytes), out.width, out.height);
            } finally {
              out.dispose();
            }
          }

          final (ref, w, h) = await run(1 << 20);
          expect(w, greaterThan(size.$1 ~/ 2));
          for (final edge in [256, 193]) {
            final (b, bw, bh) = await run(edge);
            expect((bw, bh), (w, h));
            final (n, max) = _diff(ref, b);
            expect(max, lessThanOrEqualTo(2), reason: '边长 $edge：$n 个像素不同，最大差 $max 级');
            expect(n / (w * h), lessThan(0.03), reason: '边长 $edge：$n 个像素不同');
          }
        });
      }
    }
  });

  test('tileCuts：盖满、每块不超过边长（圆角那一段除外）、没有边界落在圆角里', () {
    for (final (size, edge, lo, hi, r) in [
      (1599, 256, 146.3, 1451.9, 21.9),
      (1061, 256, 146.3, 914.3, 73.1),
      (7100, 2048, 512.4, 6536.4, 76.8),
      (941, 193, 220.2, 720.2, 47.6),
      (300, 64, 10.0, 290.0, 200.0), // 半径比图的一半还大：两个圆角连成一段
      (500, 128, 0.0, 500.0, 30.0), // 没有边框
      (500, 128, 20.0, 480.0, 0.0), // 没有圆角
    ]) {
      final cuts = WatermarkExporter.tileCuts(size, edge, lo, hi, r);
      expect(cuts.first, 0);
      expect(cuts.last, size);
      for (var i = 1; i < cuts.length; i++) {
        expect(cuts[i], greaterThan(cuts[i - 1]));
      }
      final boxes = r > 0.5 ? [(lo, lo + r), (hi - r, hi)] : const <(double, double)>[];
      for (final c in cuts) {
        for (final (a, b) in boxes) {
          expect(c > a && c < b, isFalse, reason: '$size / $edge：边界 $c 落在圆角 [$a, $b] 里（$cuts）');
        }
      }
      for (var i = 1; i < cuts.length; i++) {
        final p0 = cuts[i - 1], p1 = cuts[i];
        final holdsCorner = boxes.any((b) => b.$1 >= p0 - 2 && b.$2 <= p1 + 2);
        if (!holdsCorner) expect(p1 - p0, lessThanOrEqualTo(edge), reason: '$size / $edge：$cuts');
      }
    }
  });

  test('画布超过最大纹理边长也能合成，结果与不设上限时相同（只差取整）', () async {
    final px = await photo(1536, 1024);
    addTearDown(px.dispose);
    const config = WatermarkConfig(enabled: true, exifMode: _exif, customExifText: 'limit');
    final ref = await WatermarkExporter.composite(image: px, config: config, metadata: null);
    addTearDown(ref.dispose);
    GpuLimits.debugMaxTextureSize = 600;
    final out = await WatermarkExporter.composite(image: px, config: config, metadata: null);
    addTearDown(out.dispose);
    expect(math.max(out.width, out.height), greaterThan(600));
    expect((out.width, out.height), (ref.width, ref.height));
    expect(_diff(ref.bytes, out.bytes).$2, lessThanOrEqualTo(2));
  });

  test('取消：抛 WatermarkCancelled，画布已释放', () async {
    final px = await photo(900, 600);
    addTearDown(px.dispose);
    WatermarkExporter.debugTileEdge = 128;
    final before = ExportPixels.debugLiveCount;
    var calls = 0;
    await expectLater(
      WatermarkExporter.composite(
        image: px,
        config: _cases.values.first,
        metadata: null,
        isCancelled: () => ++calls > 5,
      ),
      throwsA(isA<WatermarkCancelled>()),
    );
    expect(ExportPixels.debugLiveCount, before);
  });

  group('Exporter.exportDocument 带水印', () {
    late ShaderRegistry shaders;
    late Directory tmp;
    late String input;
    const iw = 600, ih = 400;
    const doc = EditDocument(source: SourceInfo(iw, ih), develop: DevelopParams(exposure: 0.3));
    const config = WatermarkConfig(
      enabled: true,
      backgroundType: BackgroundType.solidColor,
      backgroundColor: Color(0xFF303030),
      exifMode: _exif,
      customExifText: 'exported',
    );

    setUpAll(() async {
      shaders = await loadShaderRegistry();
      tmp = Directory.systemTemp.createTempSync('e4pix_export_wm_');
      input = p.join(tmp.path, 'in.png');
      final src = await photoLikeSource(iw, ih, sensorNoise: 3);
      final png = await src.toByteData(format: ui.ImageByteFormat.png);
      File(input).writeAsBytesSync(png!.buffer.asUint8List());
      src.dispose();
    });

    tearDownAll(() => tmp.deleteSync(recursive: true));

    Future<File> export(String name, {WatermarkCompositor? compositor, CancelCheck? isCancelled}) =>
        Exporter.exportDocument(
          inputPath: input,
          outputDir: tmp.path,
          filenameTemplate: name,
          seq: 0,
          usedNames: {},
          format: ExportFormat.png,
          shaders: shaders,
          document: doc,
          writeExif: false,
          watermarkConfig: config,
          watermarkCompositor: compositor,
          isCancelled: isCancelled,
        );

    test('输出 = 渲染结果经过合成的画布（清单带 watermark 阶段）', () async {
      Exporter.debugBlockEdge = 150;
      WatermarkExporter.debugTileEdge = 160;
      ExportPixels? seen;
      Uint8List? expected;
      final f = await export(
        'wm',
        compositor: ({required image, required config, required metadata, isCancelled}) async {
          seen = image;
          expect((image.width, image.height), (iw, ih));
          final out = await WatermarkExporter.composite(image: image, config: config, metadata: metadata);
          expected = Uint8List.fromList(out.bytes);
          return out;
        },
      );
      expect(seen!.isDisposed, isTrue, reason: '合成之后渲染结果的缓冲应当已经释放');
      final codec = await ui.instantiateImageCodec(f.readAsBytesSync());
      final out = (await codec.getNextFrame()).image;
      addTearDown(out.dispose);
      expect(out.width, greaterThan(iw));
      final bytes = (await out.toByteData(format: ui.ImageByteFormat.rawRgba))!.buffer.asUint8List();
      expect(bytes, expected);
    });

    test('合成失败：导出失败，不写出没有水印的图，缓冲已释放', () async {
      final before = ExportPixels.debugLiveCount;
      await expectLater(
        export('wm_failed', compositor: ({required image, required config, required metadata, isCancelled}) async {
          throw StateError('compose failed');
        }),
        throwsStateError,
      );
      expect(File(p.join(tmp.path, 'wm_failed.png')).existsSync(), isFalse);
      expect(ExportPixels.debugLiveCount, before);
    });

    test('合成中取消：ExportCancelledException，不写文件，缓冲已释放', () async {
      WatermarkExporter.debugTileEdge = 64;
      final before = ExportPixels.debugLiveCount;
      var inWatermark = false, calls = 0;
      await expectLater(
        export(
          'wm_cancelled',
          compositor: ({required image, required config, required metadata, isCancelled}) {
            inWatermark = true;
            return WatermarkExporter.composite(image: image, config: config, metadata: metadata, isCancelled: isCancelled);
          },
          isCancelled: () => inWatermark && ++calls > 3,
        ),
        throwsA(isA<ExportCancelledException>()),
      );
      expect(File(p.join(tmp.path, 'wm_cancelled.png')).existsSync(), isFalse);
      expect(ExportPixels.debugLiveCount, before);
    });
  });
}
