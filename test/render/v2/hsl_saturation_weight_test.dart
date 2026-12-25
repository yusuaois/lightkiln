// HSL 三项调整都乘以权重 smoothstep(0.02, 0.20, s) · smoothstep(0, 0.12, 彩度)：
// - 按饱和度 s：灰色的色相没有意义，低饱和像素的色相是噪声，s ≤ 0.02 的像素三项都不动
// - 按彩度（最大通道减最小通道）：s 在接近白、接近黑时会冲到 1，差一两级就拿到全部调整，相邻的像素会断开
// s ≥ 0.20、彩度 ≥ 0.12 的像素拿到全部调整。

import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/models/hsl_bands.dart';
import 'package:e4pix/render/graph/shader_registry.dart';
import 'package:e4pix/render/graph/v2/doc_executor.dart';
import 'package:e4pix/render/graph/v2/doc_purposes.dart';

import '../../helpers/image_metrics.dart';
import '../../helpers/m2_helpers.dart';
import '../../helpers/render_helpers.dart';

const _w = 256, _h = 6;

/// 第 0 行：灰阶 0..255；第 1 行：饱和度 1 % 的暖灰（s ≈ 0.01，在权重 0 区）；
/// 第 2 行：纯红 → 暗红；第 3 行：饱和度 50 % 的红；第 4 行：白 → 很淡的蓝；第 5 行：黑 → 很深的蓝
Uint8List _pixels() {
  final px = Uint8List(_w * _h * 4);
  for (var x = 0; x < _w; x++) {
    void put(int y, int r, int g, int b) {
      final i = (y * _w + x) * 4;
      px[i] = r;
      px[i + 1] = g;
      px[i + 2] = b;
      px[i + 3] = 255;
    }

    put(0, x, x, x);
    final v = 40 + x * 180 ~/ 255;
    put(1, v + 1, v, v);
    put(2, 64 + x * 191 ~/ 255, 0, 0);
    put(3, 128 + x ~/ 4, 64 + x ~/ 8, 64 + x ~/ 8);
    put(4, 255 - 48 * x ~/ 255, 255 - 24 * x ~/ 255, 255);
    put(5, 24 * x ~/ 255, 24 * x ~/ 255, 48 * x ~/ 255);
  }
  return px;
}

Future<ui.Image> _image(Uint8List px) {
  final done = Completer<ui.Image>();
  ui.decodeImageFromPixels(px, _w, _h, ui.PixelFormat.rgba8888, done.complete);
  return done.future;
}

void main() {
  late ShaderRegistry shaders;
  late ui.Image source;
  const info = SourceInfo(_w, _h);

  setUpAll(() async {
    shaders = await loadShaderRegistry();
    source = await _image(_pixels());
  });

  tearDownAll(() => source.dispose());

  Future<Rgba8> render(HslBands hsl) async {
    final r = await DocRenderExecutor(shaders).render(
      DocRenderRequest(
        document: EditDocument(source: info, develop: DevelopParams(hsl: hsl)),
        purpose: DocPurpose.viewport,
        source: CanonicalSource(source, info),
        outputLod: 0,
      ),
    );
    final out = await readback(r.image);
    r.dispose();
    return out;
  }

  int rowMaxDelta(Rgba8 a, Rgba8 b, int y) {
    var m = 0;
    for (var x = 0; x < _w; x++) {
      for (var c = 0; c < 3; c++) {
        final i = (y * _w + x) * 4 + c;
        m = (a.px[i] - b.px[i]).abs() > m ? (a.px[i] - b.px[i]).abs() : m;
      }
    }
    return m;
  }

  test('灰色和饱和度 ≤ 0.02 的像素不受 HSL 影响（以前红色明度 −100 把中灰压到 51）', () async {
    final neutral = await render(HslBands.neutral);
    const all = <double>[-100, -100, -100, -100, -100, -100, -100, -100];
    const allUp = <double>[100, 100, 100, 100, 100, 100, 100, 100];
    for (final hsl in [
      const HslBands(lums: all),
      const HslBands(lums: allUp),
      const HslBands(hues: allUp, sats: allUp, lums: all),
      HslBands.neutral.setLum(0, -100),
    ]) {
      final out = await render(hsl);
      expect(rowMaxDelta(out, neutral, 0), 0, reason: '灰阶：$hsl');
      expect(rowMaxDelta(out, neutral, 1), 0, reason: '饱和度 1 % 的暖灰：$hsl');
    }
  });

  test('饱和色照常调整（红色明度 −100 压暗纯红，+100 提亮；饱和度 −100 去色）', () async {
    final neutral = await render(HslBands.neutral);
    final down = await render(HslBands.neutral.setLum(0, -100));
    final up = await render(HslBands.neutral.setLum(0, 100));
    final desat = await render(HslBands.neutral.setSat(0, -100));
    var darker = 0, brighter = 0;
    for (var x = 0; x < _w; x++) {
      final i = (2 * _w + x) * 4;
      if (down.px[i] < neutral.px[i] - 20) darker++;
      final sum = up.px[i] + up.px[i + 1] + up.px[i + 2];
      if (sum > neutral.px[i] + neutral.px[i + 1] + neutral.px[i + 2] + 20) brighter++;
      final j = (3 * _w + x) * 4;
      expect((desat.px[j] - desat.px[j + 1]).abs(), lessThanOrEqualTo(2), reason: '饱和度 −100 后应当是灰色（x = $x）');
    }
    expect(darker, _w, reason: '纯红一行全部明显变暗');
    expect(brighter, _w, reason: '纯红一行全部明显变亮');
  });

  /// 第 [y] 行相邻两个像素的三个通道里差得最多的
  int largestStep(Rgba8 a, int y) {
    var m = 0;
    for (var x = 1; x < _w; x++) {
      for (var c = 0; c < 3; c++) {
        final i = (y * _w + x) * 4 + c;
        final d = (a.px[i] - a.px[i - 4]).abs();
        if (d > m) m = d;
      }
    }
    return m;
  }

  test('接近白、接近黑的地方，调整跟着彩度渐渐加上去（蓝色明度）', () async {
    for (final (y, lum) in [(4, -60.0), (4, -100.0), (5, 60.0), (5, 100.0)]) {
      final out = await render(HslBands.neutral.setLum(5, lum));
      expect(largestStep(out, y), lessThanOrEqualTo(10), reason: '${y == 4 ? '白 → 淡蓝' : '黑 → 深蓝'}，蓝色明度 $lum');
    }
  });

  test('很淡、但彩度够的颜色照常调（淡蓝，蓝色明度 −60）', () async {
    final out = await render(HslBands.neutral.setLum(5, -60));
    const i = (4 * _w + _w - 1) * 4;
    for (final (c, want) in [161, 208, 255].indexed) {
      expect(out.px[i + c], closeTo(want, 1), reason: '通道 $c');
    }
  });
}
