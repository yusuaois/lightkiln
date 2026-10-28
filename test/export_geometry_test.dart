// 回归测试：导出的镜头 / 透视几何（阶段 1 手测第 5 项）
//
// 用真实的 Exporter.exportFullRes（标准图片路径）导出一张合成图：
//   1. 开 / 关畸变、开 / 关透视，导出结果必须不同（pass 确实执行）；
//   2. 导出与预览（同一管线、同分辨率）的特征点位置一致；
//   3. 透视超出原图的区域：导出与预览一致，钳到边缘且不透明（以前 alpha = 0，
//      PNG 变透明、JPEG 变白，预览却显示钳边条纹）；
//   4. 参数需要镜头 / 透视 pass 而 program 为 null 时，导出报错而不是静默跳过。

import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'package:e4pix/core/models/adjustment_params.dart';
import 'package:e4pix/core/models/crop_params.dart';
import 'package:e4pix/core/models/lens_correction_params.dart';
import 'package:e4pix/core/models/perspective_params.dart';
import 'package:e4pix/render/export/exporter.dart';
import 'package:e4pix/render/full_pipeline_renderer.dart';
import 'package:e4pix/render/pass_config.dart';

const _w = 600, _h = 400;
const _gray = 128;

/// 灰底 + 三个纯色圆点（红、绿、蓝），点在非对称位置，旋转 / 翻转后也能区分
Future<ui.Image> _markerImage() async {
  final rec = ui.PictureRecorder();
  final c = ui.Canvas(rec);
  c.drawRect(
    const ui.Rect.fromLTWH(0, 0, _w * 1.0, _h * 1.0),
    ui.Paint()..color = const ui.Color.fromARGB(255, _gray, _gray, _gray),
  );
  void dot(double nx, double ny, ui.Color col) => c.drawCircle(
    ui.Offset(nx * _w, ny * _h),
    _w * 0.012,
    ui.Paint()..color = col,
  );
  dot(0.2, 0.2, const ui.Color(0xFFFF0000));
  dot(0.8, 0.25, const ui.Color(0xFF00FF00));
  dot(0.25, 0.8, const ui.Color(0xFF0000FF));
  final pic = rec.endRecording();
  final img = await pic.toImage(_w, _h);
  pic.dispose();
  return img;
}

class _Rgba {
  final Uint8List px;
  final int w, h;
  _Rgba(this.px, this.w, this.h);

  List<int> at(int x, int y) {
    final o = (y * w + x) * 4;
    return px.sublist(o, o + 4);
  }

  /// 某通道主导的像素质心（像素坐标）；找不到返回 null
  ui.Offset? centroid(int ch) {
    double sx = 0, sy = 0;
    int n = 0;
    for (int y = 0; y < h; y++) {
      for (int x = 0; x < w; x++) {
        final o = (y * w + x) * 4;
        bool others = true;
        for (int k = 0; k < 3; k++) {
          if (k != ch && px[o + k] >= 80) others = false;
        }
        if (px[o + ch] > 180 && others) {
          sx += x + 0.5;
          sy += y + 0.5;
          n++;
        }
      }
    }
    return n == 0 ? null : ui.Offset(sx / n, sy / n);
  }

  /// RGB 任一通道差超过 [threshold] 的像素数
  int changedPixels(_Rgba o, {int threshold = 30}) {
    expect(o.w, w);
    expect(o.h, h);
    int n = 0;
    for (int i = 0; i < px.length; i += 4) {
      for (int k = 0; k < 3; k++) {
        if ((px[i + k] - o.px[i + k]).abs() > threshold) {
          n++;
          break;
        }
      }
    }
    return n;
  }

  double meanAbsDiff(_Rgba o) {
    expect(o.w, w);
    expect(o.h, h);
    double s = 0;
    for (int i = 0; i < px.length; i += 4) {
      for (int k = 0; k < 3; k++) {
        s += (px[i + k] - o.px[i + k]).abs();
      }
    }
    return s / (w * h * 3);
  }
}

Future<_Rgba> _decodeFile(File f) async {
  final codec = await ui.instantiateImageCodec(await f.readAsBytes());
  final img = (await codec.getNextFrame()).image;
  final bd = await img.toByteData(format: ui.ImageByteFormat.rawRgba);
  final r = _Rgba(bd!.buffer.asUint8List(), img.width, img.height);
  img.dispose();
  return r;
}

void main() {
  late ui.FragmentProgram develop, mask, persp, lens;
  late Directory tmp;
  late String inputPath;
  late ui.Image source;

  setUpAll(() async {
    develop = await ui.FragmentProgram.fromAsset('assets/shaders/develop.frag');
    mask = await ui.FragmentProgram.fromAsset(
      'assets/shaders/develop_mask.frag',
    );
    persp = await ui.FragmentProgram.fromAsset(
      'assets/shaders/perspective.frag',
    );
    lens = await ui.FragmentProgram.fromAsset(
      'assets/shaders/lens_correct.frag',
    );
    tmp = Directory.systemTemp.createTempSync('e4pix_export_geometry_');
    inputPath = p.join(tmp.path, 'marker.png');
    final img = await _markerImage();
    final png = await img.toByteData(format: ui.ImageByteFormat.png);
    img.dispose();
    File(inputPath).writeAsBytesSync(png!.buffer.asUint8List());
    // 预览侧用同一个文件解码，输入与导出完全相同
    final codec = await ui.instantiateImageCodec(
      File(inputPath).readAsBytesSync(),
    );
    source = (await codec.getNextFrame()).image;
  });

  tearDownAll(() {
    source.dispose();
    tmp.deleteSync(recursive: true);
  });

  int seq = 0;
  Future<_Rgba> export(
    AdjustmentParams params, {
    ExportFormat format = ExportFormat.png,
    bool withLens = true,
    bool withPerspective = true,
  }) async {
    final f = await Exporter.exportFullRes(
      inputPath: inputPath,
      outputDir: tmp.path,
      filenameTemplate: 'out_${seq++}',
      seq: seq,
      usedNames: {},
      format: format,
      shaderProgram: develop,
      maskProgram: mask,
      params: params,
      perspectiveProgram: withPerspective ? persp : null,
      lensCorrectProgram: withLens ? lens : null,
      writeExif: false,
    );
    return _decodeFile(f);
  }

  /// 预览：同一管线、同分辨率（MultiPassPreview 的调用方式）
  Future<_Rgba> preview(AdjustmentParams params) async {
    final res = await FullPipelineRenderer.render(
      developProgram: develop,
      maskProgram: mask,
      perspectiveProgram: persp,
      lensCorrectProgram: lens,
      sourceImage: source,
      params: params,
      targetWidth: source.width,
      targetHeight: source.height,
    );
    final img = res.finalImage;
    final bd = await img.toByteData(format: ui.ImageByteFormat.rawRgba);
    final r = _Rgba(bd!.buffer.asUint8List(), img.width, img.height);
    res.developOutput?.dispose();
    img.dispose();
    return r;
  }

  const neutral = AdjustmentParams();
  final distortion = neutral.copyWith(
    lensCorrection: const LensCorrectionParams(
      distortionEnabled: true,
      distortionK1: 0.5,
      distortionK2: 0.5,
      distortionK3: 0.5,
    ),
  );
  // 旧版本「水平 / 垂直」滑块生成的「按轴缩放」四角（现在的滑块是梯形）。已保存的
  // 这种四角必须照原样渲染，所以这里直接写四角，不经过滑块
  PerspectiveParams axisScale({double h = 0, double v = 0}) {
    final hOff = h / 60 * 0.5, vOff = v / 60 * 0.5;
    return PerspectiveParams(
      topLeftX: -hOff,
      topRightX: hOff,
      bottomLeftX: -hOff,
      bottomRightX: hOff,
      topLeftY: -vOff,
      topRightY: -vOff,
      bottomLeftY: vOff,
      bottomRightY: vOff,
    );
  }

  final perspective = neutral.copyWith(perspective: axisScale(h: 60));
  final combined = distortion.copyWith(
    perspective: axisScale(h: 30, v: 20),
    crop: const CropParams(
      x: 0.1,
      y: 0.05,
      width: 0.8,
      height: 0.85,
      orientation: 1,
      straighten: 3,
    ),
  );

  group('开 / 关导出结果必须不同', () {
    test('畸变', () async {
      final off = await export(neutral);
      final on = await export(distortion);
      final dOff = off.centroid(0)!, dOn = on.centroid(0)!;
      // K = 0.5 放大画面：(0.2, 0.2) 处的红点应明显外移
      expect(
        (dOn - dOff).distance,
        greaterThan(20),
        reason: '红点 关 $dOff → 开 $dOn',
      );
      expect(on.changedPixels(off), greaterThan(200));
    });

    test('透视', () async {
      final off = await export(neutral);
      final on = await export(perspective);
      final dOff = off.centroid(0)!, dOn = on.centroid(0)!;
      // 水平 +60：源 x ∈ [-0.5, 1.5] → x' = (x + 0.5) / 2，红点 0.2 → 0.35
      expect(dOn.dx / _w, closeTo(0.35, 0.01), reason: '红点 $dOn');
      expect(dOn.dy, closeTo(dOff.dy, 0.5));
      expect(on.changedPixels(off), greaterThan(200));
    });
  });

  group('导出与预览同分辨率几何一致', () {
    for (final (name, params) in [
      ('畸变', distortion),
      ('透视', perspective),
      ('畸变 + 透视 + 旋转 90° + 拉直 + 裁剪', combined),
    ]) {
      test(name, () async {
        final e = await export(params);
        final v = await preview(params);
        expect((e.w, e.h), (v.w, v.h));
        for (final ch in [0, 1, 2]) {
          final ce = e.centroid(ch), cv = v.centroid(ch);
          expect(ce, isNotNull, reason: '导出里找不到通道 $ch 的点');
          expect(cv, isNotNull, reason: '预览里找不到通道 $ch 的点');
          expect(
            (ce! - cv!).distance,
            lessThan(0.5),
            reason: '通道 $ch：导出 $ce，预览 $cv',
          );
        }
        expect(e.meanAbsDiff(v), lessThan(0.5));
      });
    }
  });

  group('透视超出原图的区域：钳到边缘、不透明', () {
    test('PNG 与预览一致', () async {
      final e = await export(perspective);
      final v = await preview(perspective);
      // 左右各 1/4 超出原图；钳到左 / 右边缘列，即灰底
      for (final (x, y) in [(2, _h ~/ 2), (_w - 3, 10), (_w ~/ 8, _h - 3)]) {
        expect(e.at(x, y), v.at(x, y), reason: '($x, $y) 导出 vs 预览');
        expect(e.at(x, y)[3], 255, reason: '($x, $y) 导出应不透明');
        expect(e.at(x, y)[0], closeTo(_gray, 2), reason: '($x, $y) 应钳到灰底');
      }
    });

    test('JPEG 不再变白', () async {
      final e = await export(perspective, format: ExportFormat.jpeg);
      final px = e.at(2, _h ~/ 2);
      expect(px[0], closeTo(_gray, 6), reason: '导出 JPEG 左缘 $px');
    });
  });

  group('缺 program 时导出报错', () {
    test('畸变开启但镜头 program 为 null', () async {
      await expectLater(
        export(distortion, withLens: false),
        throwsA(
          isA<MissingPassProgramException>().having(
            (e) => e.passes,
            'passes',
            ['lensCorrect'],
          ),
        ),
      );
    });

    test('透视开启但透视 program 为 null', () async {
      await expectLater(
        export(perspective, withPerspective: false),
        throwsA(
          isA<MissingPassProgramException>().having(
            (e) => e.passes,
            'passes',
            ['perspective'],
          ),
        ),
      );
    });

    test('参数不需要时 program 为 null 不报错', () async {
      final e = await export(neutral, withLens: false, withPerspective: false);
      expect(e.w, _w);
    });
  });
}
