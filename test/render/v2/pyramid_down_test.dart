// 金字塔的 2×2 缩小（core/pyramid_down.frag，阶段 6 子步骤 g）：源图金字塔的层级、「降噪之后再缩小」的预览底图
// 都用它逐级减半。平时直接平均 sRGB 编码值（kPyramidLinearLight = false：与界面缩放画面的方式一致）；线性光的
// 做法留着（uLinear = 1），两种都测。
// ① 黑白相间：编码值上平均是 128；线性光里是 50% 的光（sRGB 编码值约 188）。默认是前一种；
// ② 与 Dart 侧逐像素的参考最多差 1 级；纯色不变；
// ③ 奇数宽 / 高：输出是 ceil(W / 2) × ceil(H / 2)，最后一列 / 行只平均层内的纹素；
// ④ 画一块区域 ≡ 整层在那里的像素（逐位）；输入只给一块（带它在层里的矩形）也一样。
import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/render/graph/shader_registry.dart';
import 'package:e4pix/render/source_pyramid.dart';
import 'package:e4pix/render/tiles/region_assembler.dart';
import 'package:e4pix/render/tiles/tile_id.dart';

import '../../helpers/render_helpers.dart';

Future<ui.Image> _image(Uint8List rgba, int w, int h) {
  final c = Completer<ui.Image>();
  ui.decodeImageFromPixels(rgba, w, h, ui.PixelFormat.rgba8888, c.complete);
  return c.future;
}

Future<Uint8List> _pixels(ui.Image image) async {
  final bd = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
  return bd!.buffer.asUint8List();
}

double _toLinear(int v) {
  final c = v / 255.0;
  return c <= 0.04045 ? c / 12.92 : math.pow((c + 0.055) / 1.055, 2.4).toDouble();
}

int _toSrgb(double l) {
  final s = l <= 0.0031308 ? l * 12.92 : 1.055 * math.pow(l, 1 / 2.4) - 0.055;
  return (s.clamp(0.0, 1.0) * 255).round();
}

/// Dart 侧的参考：输出像素 (i, j) = 输入 [2i, 2i + 2) × [2j, 2j + 2) 里落在图内的像素的平均
/// （[linear]：在线性光里；否则直接平均编码值）
Uint8List _reference(Uint8List src, int w, int h, {required bool linear}) {
  final ow = (w + 1) ~/ 2, oh = (h + 1) ~/ 2;
  final out = Uint8List(ow * oh * 4);
  for (var j = 0; j < oh; j++) {
    for (var i = 0; i < ow; i++) {
      for (var c = 0; c < 3; c++) {
        var sum = 0.0;
        var n = 0;
        for (var dy = 0; dy < 2; dy++) {
          for (var dx = 0; dx < 2; dx++) {
            final x = 2 * i + dx, y = 2 * j + dy;
            if (x >= w || y >= h) continue;
            final v = src[(y * w + x) * 4 + c];
            sum += linear ? _toLinear(v) : v.toDouble();
            n++;
          }
        }
        out[(j * ow + i) * 4 + c] = linear ? _toSrgb(sum / n) : (sum / n).round();
      }
      out[(j * ow + i) * 4 + 3] = 255;
    }
  }
  return out;
}

void main() {
  late ShaderRegistry shaders;
  setUpAll(() async => shaders = await loadShaderRegistry());

  Uint8List noise(int w, int h, int seed) {
    final rnd = math.Random(seed);
    final px = Uint8List(w * h * 4);
    for (var i = 0; i < w * h; i++) {
      px[i * 4] = rnd.nextInt(256);
      px[i * 4 + 1] = rnd.nextInt(256);
      px[i * 4 + 2] = rnd.nextInt(256);
      px[i * 4 + 3] = 255;
    }
    return px;
  }

  test('① 黑白相间：编码值上平均是 128（默认），线性光里是 50% 的光（约 188）', () async {
    const w = 16, h = 8;
    final px = Uint8List(w * h * 4);
    for (var y = 0; y < h; y++) {
      for (var x = 0; x < w; x++) {
        final v = (x + y).isEven ? 255 : 0;
        px.setRange((y * w + x) * 4, (y * w + x) * 4 + 4, [v, v, v, 255]);
      }
    }
    final src = await _image(px, w, h);
    expect(kPyramidLinearLight, isFalse, reason: '显示的缩放改成线性光之前，层级在编码值上平均（§3.5.27）');
    final enc = await pyramidDown(shaders, src);
    expect((enc.width, enc.height), (8, 4));
    final e = await _pixels(enc);
    for (var i = 0; i < e.length; i += 4) {
      expect(e[i], inInclusiveRange(127, 128));
      expect(e[i + 1], e[i]);
      expect(e[i + 3], 255);
    }
    final explicit = await pyramidDown(shaders, src, linear: false);
    expect(await _pixels(explicit), e, reason: '默认 ≡ linear: false');
    final lin = await pyramidDown(shaders, src, linear: true);
    final o = await _pixels(lin);
    for (var i = 0; i < o.length; i += 4) {
      expect(o[i], inInclusiveRange(187, 189));
      expect(o[i + 1], o[i]);
      expect(o[i + 3], 255);
    }
    // 测试用的开关覆盖默认值
    debugPyramidLinear = true;
    addTearDown(() => debugPyramidLinear = null);
    final viaSwitch = await pyramidDown(shaders, src);
    expect(await _pixels(viaSwitch), o);
    for (final i in [enc, explicit, lin, viaSwitch, src]) {
      i.dispose();
    }
  });

  test('② 与 Dart 的参考最多差 1 级；纯色不变', () async {
    const w = 64, h = 48;
    final px = noise(w, h, 3);
    final src = await _image(px, w, h);
    for (final linear in [false, true]) {
      final out = await pyramidDown(shaders, src, linear: linear);
      final o = await _pixels(out), ref = _reference(px, w, h, linear: linear);
      var maxDiff = 0;
      for (var i = 0; i < o.length; i++) {
        maxDiff = math.max(maxDiff, (o[i] - ref[i]).abs());
      }
      expect(maxDiff, lessThanOrEqualTo(1), reason: 'linear = $linear');
      out.dispose();
    }
    src.dispose();

    for (final v in [0, 1, 17, 128, 200, 254, 255]) {
      final flat = Uint8List(20 * 12 * 4);
      for (var i = 0; i < flat.length; i += 4) {
        flat.setRange(i, i + 4, [v, 255 - v, (v * 7) % 256, 255]);
      }
      final s = await _image(flat, 20, 12);
      for (final linear in [false, true]) {
        final d = await pyramidDown(shaders, s, linear: linear);
        final dp = await _pixels(d);
        for (var i = 0; i < dp.length; i += 4) {
          expect(dp.sublist(i, i + 4), [v, 255 - v, (v * 7) % 256, 255], reason: 'v = $v，linear = $linear');
        }
        d.dispose();
      }
      s.dispose();
    }
  });

  test('③ 奇数宽 / 高：ceil(W / 2) × ceil(H / 2)，边上只平均层内的纹素', () async {
    const w = 37, h = 23;
    final px = noise(w, h, 5);
    final src = await _image(px, w, h);
    for (final linear in [false, true]) {
      final out = await pyramidDown(shaders, src, linear: linear);
      expect((out.width, out.height), (19, 12));
      final o = await _pixels(out), ref = _reference(px, w, h, linear: linear);
      for (var i = 0; i < o.length; i++) {
        expect((o[i] - ref[i]).abs(), lessThanOrEqualTo(1), reason: '第 $i 个字节，linear = $linear');
      }
      // 最后一行最后一列只有一个纹素：必须原样（不把边上的纹素重复算进去、也不和层外的东西平均）
      final corner = (11 * 19 + 18) * 4, s = ((h - 1) * w + (w - 1)) * 4;
      expect(o.sublist(corner, corner + 3), px.sublist(s, s + 3), reason: '角上只有一个纹素，linear = $linear');
      out.dispose();
    }
    src.dispose();
  });

  test('④ 画一块区域 ≡ 整层在那里的像素；输入只给一块也一样（逐位）', () async {
    const w = 101, h = 77;
    final px = noise(w, h, 9);
    final src = await _image(px, w, h);
    const prev = TileRect(0, 0, w, h);
    for (final linear in [false, true]) {
      final whole = await pyramidDown(shaders, src, linear: linear);
      final wp = await _pixels(whole);
      final ow = whole.width;

      Future<void> expectRegion(TileRect out, {TileRect? input}) async {
        // 输入：整层，或者只有 [input] 那一块（包住 out 对应的 2×2）
        final inRect = input ?? prev;
        final part = input == null ? src.clone() : await cropRegion(src, prev, input);
        final r = await pyramidDown(shaders, part, inRect: inRect, layer: prev, outRect: out, linear: linear);
        expect((r.width, r.height), (out.width, out.height));
        final rp = await _pixels(r);
        for (var y = 0; y < out.height; y++) {
          for (var x = 0; x < out.width; x++) {
            final a = ((out.top + y) * ow + out.left + x) * 4, b = (y * out.width + x) * 4;
            expect(rp.sublist(b, b + 4), wp.sublist(a, a + 4), reason: '$out ($x, $y)，输入 $inRect，linear = $linear');
          }
        }
        part.dispose();
        r.dispose();
      }

      await expectRegion(const TileRect(0, 0, 20, 10));
      await expectRegion(const TileRect(13, 7, 51, 39));
      await expectRegion(const TileRect(30, 20, 51, 39)); // 含右下角（奇数边）
      await expectRegion(const TileRect(13, 7, 30, 20), input: const TileRect(26, 14, 60, 40));
      await expectRegion(const TileRect(40, 30, 51, 39), input: const TileRect(80, 60, w, h));
      whole.dispose();
    }
    src.dispose();
  });
}
