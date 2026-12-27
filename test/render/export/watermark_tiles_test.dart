// 水印 / 边框按块合成（阶段 6 子步骤 f）。设备上也跑（设备套件的 export 组）。
//
// 整幅图在 CPU 缓冲里，画布逐块画：每块录制同一组绘制命令（画布平移），原图只上传这一块用到的那部分。
// - 块怎么分结果都一样，只差取整：主机（软件光栅）上最多 1 级、不到 0.1% 的像素（原图的一部分当纹理时取样
//   坐标的浮点末位不同）；Windows 的 GPU 后端上约 1% 的像素差 1 级（带圆角的阴影每块各算一遍），文字被块的边界
//   切到时紧挨边界的一两行差到 2 级。判据取两者都容得下的：最多 2 级、不到 3% 的像素；
// - 块的边界不穿过圆角，只有含圆角的块用圆角矩形裁剪：被画布边界切开的曲线在 Skia 的软件光栅上会差零点几个
//   像素（弧上的抗锯齿像素差十几到几十级）；GPU 后端按画布的范围选裁剪的实现，原图直边上那一行抗锯齿像素
//   会差几十级。这两种情况下判据都会不过；
// - 原图在画布上的位置对齐整像素（阶段 6 子步骤 f 之后的小项 A）：原图缩放 1.0 时照片区域与输入（也就是不带
//   水印的导出）逐位相同；其他缩放下四条直边落在像素边界上，没有半透明的边；
// - 画布超过最大纹理边长也能合成；取消、失败时释放缓冲；
// - 走 `Exporter.exportDocument`：输出就是「渲染结果 → 合成」的画布。
// 与改动前（整幅 ui.Image 一次画完）的差别是一次性量的，记在 docs/plan/06-stage6-plan.md「6f 的结果」：纯色背景
// 最多差 1 级；模糊背景差 1–2 级（缩略图改成在 CPU 上按块平均）。

import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart' show BoxShadow, Color, Colors;
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/models/watermark_config.dart';
import 'package:e4pix/render/export/export_pixels.dart';
import 'package:e4pix/render/export/exporter.dart';
import 'package:e4pix/render/export/watermark_exporter.dart';
import 'package:e4pix/render/gpu_limits.dart';
import 'package:e4pix/render/graph/shader_registry.dart';
import 'package:e4pix/render/watermark_geometry.dart';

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

  group('原图对齐整像素', () {
    // 边框宽取小数：参考布局换算过来的原图位置不是整数（改动前就画在那个小数位置上，整幅原图被重采样）
    const plain = WatermarkConfig(
      enabled: true,
      backgroundType: BackgroundType.solidColor,
      backgroundColor: Color(0xFF00C000),
      borderWidth: 37.3,
      imageScale: 1.0,
      cornerRadius: 0,
      shadowIntensity: 0,
      showExif: false,
    );
    final oneToOne = <String, WatermarkConfig>{
      '纯色背景': plain,
      '纯色背景 + 阴影 + EXIF 在下': plain.copyWith(
        shadowIntensity: 1.0,
        showExif: true,
        exifMode: _exif,
        customExifText: 'aligned',
      ),
      '模糊背景 + 方形画布 + EXIF 在上': plain.copyWith(
        backgroundType: BackgroundType.blurredOriginal,
        canvasAspectRatio: CanvasAspectRatio.square,
        infoPlacement: InfoPlacement.above,
        showExif: true,
        exifMode: _exif,
        customExifText: 'aligned',
        borderWidth: 61.7,
      ),
      '圆角 40 + 阴影': plain.copyWith(cornerRadius: 40, shadowIntensity: 0.6),
    };

    test('imagePlacement：整像素、在画布内；缩放 1.0 时宽高就是原图的宽高，其他缩放是四舍五入', () {
      var fractional = 0, total = 0;
      for (final (w, h) in [(1536, 1024), (1000, 1500), (1537, 1023), (6024, 4016), (9504, 6336)]) {
        for (final scale in [1.0, 0.85, 0.637, 0.5]) {
          for (final base in oneToOne.values) {
            final config = base.copyWith(imageScale: scale);
            final layout = WatermarkExporter.debugLayout(width: w, height: h, config: config, metadata: null);
            final r = layout.image;
            final what = '$w×$h × $scale：$r，画布 ${layout.canvasWidth}×${layout.canvasHeight}';
            expect(r.left >= 0 && r.top >= 0, isTrue, reason: what);
            expect(r.right <= layout.canvasWidth && r.bottom <= layout.canvasHeight, isTrue, reason: what);
            expect((r.width, r.height), ((w * scale).round(), (h * scale).round()), reason: what);
            // 参考布局给的位置（小数）与取整后的位置最多差半个像素
            final g = WatermarkGeometry.compute(
              imageAspectRatio: w / h,
              config: config,
              hasLogo: false,
              showExif: config.showExif,
            );
            final x = g.imageRect.left * g.exportScale(w), y = g.imageRect.top * g.exportScale(w);
            expect((r.left - x).abs() <= 0.5 && (r.top - y).abs() <= 0.5, isTrue, reason: '$what，参考位置 ($x, $y)');
            total++;
            if ((x - x.roundToDouble()).abs() > 0.05 || (y - y.roundToDouble()).abs() > 0.05) fractional++;
          }
        }
      }
      expect(fractional, greaterThan(total ~/ 2), reason: '这些用例里参考位置应当大多是小数，否则测不到对齐');
    });

    for (final size in [(1536, 1024), (1000, 1500), (1537, 1023)]) {
      for (final e in oneToOne.entries) {
        test('缩放 1.0：照片区域与输入逐位相同 ${size.$1}×${size.$2} ${e.key}', () async {
          final (w, h) = size;
          final px = await photo(w, h);
          addTearDown(px.dispose);
          final layout = WatermarkExporter.debugLayout(width: w, height: h, config: e.value, metadata: null);
          final r = layout.image;
          expect((r.width, r.height), (w, h));
          // 圆角：四个角上半径见方的一块里有弧上的抗锯齿像素，不比
          final corner = e.value.cornerRadius <= 0
              ? 0
              : (e.value.cornerRadius * w / (WatermarkGeometry.kBaseWidth - 2 * e.value.borderWidth)).ceil() + 2;
          // 一整块；块的边界穿过照片
          for (final edge in [1 << 20, 193]) {
            WatermarkExporter.debugTileEdge = edge;
            final out = await WatermarkExporter.composite(image: px, config: e.value, metadata: null);
            try {
              expect((out.width, out.height), (layout.canvasWidth, layout.canvasHeight));
              final got = out.readRect(r), want = px.bytes;
              var bad = 0, first = '';
              for (var y = 0; y < h; y++) {
                final cornerRow = y < corner || y >= h - corner;
                for (var x = 0; x < w; x++) {
                  if (cornerRow && (x < corner || x >= w - corner)) continue;
                  final i = (y * w + x) * 4;
                  if (got[i] != want[i] ||
                      got[i + 1] != want[i + 1] ||
                      got[i + 2] != want[i + 2] ||
                      got[i + 3] != want[i + 3]) {
                    if (bad++ == 0) first = '($x, $y)：${got.sublist(i, i + 4)} ≠ ${want.sublist(i, i + 4)}';
                  }
                }
              }
              expect(bad, 0, reason: '边长 $edge：$bad 个像素不同，第一个 $first');
            } finally {
              out.dispose();
            }
          }
        });
      }
    }

    for (final scale in [0.85, 0.637, 0.5]) {
      test('缩放 $scale：直边落在像素边界上，没有半透明的边', () async {
        // 纯色的照片放在纯色的背景上：画布上每个像素要么是照片的颜色、要么是背景色，没有混出来的中间色
        const w = 1537, h = 1023;
        const photoColor = [200, 30, 50, 255], bgColor = [0, 192, 0, 255];
        final px = ExportPixels.allocate(w, h);
        addTearDown(px.dispose);
        final bytes = px.bytes;
        for (var i = 0; i < bytes.length; i += 4) {
          bytes.setRange(i, i + 4, photoColor);
        }
        final config = plain.copyWith(imageScale: scale);
        final layout = WatermarkExporter.debugLayout(width: w, height: h, config: config, metadata: null);
        final r = layout.image;
        for (final edge in [1 << 20, 193]) {
          WatermarkExporter.debugTileEdge = edge;
          final out = await WatermarkExporter.composite(image: px, config: config, metadata: null);
          try {
            final got = out.bytes;
            var bad = 0, first = '';
            for (var y = 0; y < out.height; y++) {
              for (var x = 0; x < out.width; x++) {
                final inside = x >= r.left && x < r.right && y >= r.top && y < r.bottom;
                final want = inside ? photoColor : bgColor;
                // 照片里面：重采样一张纯色的图，各后端的权重之和不一定正好是 1，容 1 级；背景是纯色填充，必须相等
                final tol = inside ? 1 : 0;
                final i = (y * out.width + x) * 4;
                for (var c = 0; c < 4; c++) {
                  if ((got[i + c] - want[c]).abs() > tol) {
                    if (bad++ == 0) first = '($x, $y)：${got.sublist(i, i + 4)}，应当是 $want（照片在 $r）';
                    break;
                  }
                }
              }
            }
            expect(bad, 0, reason: '边长 $edge：$bad 个像素既不是照片的颜色也不是背景色，第一个 $first');
          } finally {
            out.dispose();
          }
        }
      });
    }
  });

  test('阴影和预览里那个组件画的一样深、一样宽', () async {
    const w = 800, h = 600;
    const config = WatermarkConfig(
      enabled: true,
      backgroundType: BackgroundType.solidColor,
      backgroundColor: Color(0xFFFFFFFF),
      borderWidth: 100,
      imageScale: 1.0,
      cornerRadius: 0,
      shadowIntensity: 1.0,
      showExif: false,
    );
    final px = ExportPixels.allocate(w, h);
    addTearDown(px.dispose);
    final out = await WatermarkExporter.composite(image: px, config: config, metadata: null);
    addTearDown(out.dispose);
    final layout = WatermarkExporter.debugLayout(width: w, height: h, config: config, metadata: null);
    final g = WatermarkGeometry.compute(imageAspectRatio: w / h, config: config, hasLogo: false, showExif: false);
    final scale = g.exportScale(w);

    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder)..drawColor(const Color(0xFFFFFFFF), ui.BlendMode.src);
    final shadow = BoxShadow(
      color: Colors.black.withValues(alpha: 0.6),
      blurRadius: g.shadowBlur,
      offset: Offset(0, g.shadowOffsetY),
    ).scale(scale);
    // 测试里 toPaint 不带模糊（debugDisableShadows）
    final paint = shadow.toPaint()..maskFilter = ui.MaskFilter.blur(ui.BlurStyle.normal, shadow.blurSigma);
    canvas.drawRect(layout.image.toRect().shift(shadow.offset), paint);
    final image = await recorder.endRecording().toImage(out.width, out.height);
    addTearDown(image.dispose);
    final want = (await image.toByteData(format: ui.ImageByteFormat.rawRgba))!.buffer.asUint8List();

    // 照片下边正中往下一列：阴影从最深到没有
    final r = layout.image;
    final x = r.left + r.width ~/ 2;
    for (var y = r.bottom; y < out.height; y++) {
      final i = (y * out.width + x) * 4;
      expect(out.bytes[i], closeTo(want[i], 2), reason: 'y = $y');
    }
    expect(want[(r.bottom * out.width + x) * 4], lessThan(180));
  });

  test('又细又长的照片：模糊背景的缩略图至少一个像素', () async {
    final px = ExportPixels.allocate(4000, 2);
    addTearDown(px.dispose);
    final out = await WatermarkExporter.composite(
      image: px,
      config: const WatermarkConfig(enabled: true, showExif: false),
      metadata: null,
    );
    addTearDown(out.dispose);
    expect(out.width, greaterThan(4000 ~/ 2));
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

    test('原图缩放 1.0：照片区域与不带水印的导出逐位相同', () async {
      Exporter.debugBlockEdge = 150;
      WatermarkExporter.debugTileEdge = 160;
      const aligned = WatermarkConfig(
        enabled: true,
        backgroundType: BackgroundType.solidColor,
        backgroundColor: Color(0xFF303030),
        borderWidth: 37.3,
        imageScale: 1.0,
        cornerRadius: 0,
        exifMode: _exif,
        customExifText: 'aligned',
      );
      Future<(Uint8List, int, int)> exported(String name, WatermarkConfig? watermark) async {
        final f = await Exporter.exportDocument(
          inputPath: input,
          outputDir: tmp.path,
          filenameTemplate: name,
          seq: 0,
          format: ExportFormat.png,
          shaders: shaders,
          document: doc,
          writeExif: false,
          watermarkConfig: watermark,
        );
        final codec = await ui.instantiateImageCodec(f.readAsBytesSync());
        final image = (await codec.getNextFrame()).image;
        try {
          final bd = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
          return (Uint8List.fromList(bd!.buffer.asUint8List()), image.width, image.height);
        } finally {
          image.dispose();
          codec.dispose();
        }
      }

      final (bare, bw, bh) = await exported('bare', null);
      expect((bw, bh), (iw, ih));
      final (framed, fw, fh) = await exported('framed', aligned);
      final layout = WatermarkExporter.debugLayout(width: iw, height: ih, config: aligned, metadata: null);
      expect((fw, fh), (layout.canvasWidth, layout.canvasHeight));
      final r = layout.image;
      expect((r.width, r.height), (iw, ih));
      for (var y = 0; y < ih; y++) {
        final a = (y * iw) * 4, b = ((r.top + y) * fw + r.left) * 4;
        expect(
          Uint8List.sublistView(framed, b, b + iw * 4),
          Uint8List.sublistView(bare, a, a + iw * 4),
          reason: '第 $y 行',
        );
      }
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
