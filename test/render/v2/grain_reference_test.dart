// `develop.frag` 的颗粒在输出 LOD k ≥ 1 上的循环（设备套件的 develop 组）：一个输出像素是它在 L0 上的足迹里 n×n 个点
// （n = min(2^k, 4)）的平均。2304FPN6DC 的 GPU 编译器会把一种合法的循环算错、不报错（docs/plan/spikes/S13.md），同一台
// 设备上两次渲染错得一样时比不出来。
//
// 颗粒是噪声（sin 的哈希，设备之间本来就不同），Dart 里算不出同样的值；这里核对循环的点数、位置和权重：k = 1、2 时这些点
// 正好是足迹里 L0 像素的中心，所以 LOD k 的结果 = 同一台设备上 L0 的结果（不进循环的那条路）在足迹里的平均。走产品路径
// （执行器）：平灰的源图、只开颗粒、抖动关掉，格子够大（盒式平均的修正系数是 1）。L0 每个像素取整差 0.5 级以内，平均之后
// 再取整，判据是差不超过 1 + [_eps] 级；另算「只取足迹左上角那一个 L0 像素」的参照，确认它与真参照差得开。
// 每条打印一行 `GRAINREF|{json}`。
//
// 后一组：饱和度 −100 的照片加不加颗粒都是 R = G = B，颗粒的强弱和不减饱和度时的亮度一样。

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/models/grain_params.dart';
import 'package:e4pix/render/dither.dart';
import 'package:e4pix/render/graph/shader_registry.dart';
import 'package:e4pix/render/graph/v2/doc_executor.dart';
import 'package:e4pix/render/graph/v2/doc_purposes.dart';

import '../../helpers/render_helpers.dart';

/// 浮点运算的余量（级）
const double _eps = 0.05;

Future<ui.Image> _toImage(Uint8List rgba, int w, int h) {
  final done = Completer<ui.Image>();
  ui.decodeImageFromPixels(rgba, w, h, ui.PixelFormat.rgba8888, done.complete);
  return done.future;
}

Future<Uint8List> _bytes(ui.Image image) async {
  final bd = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
  return bd!.buffer.asUint8List();
}

void main() {
  late ShaderRegistry shaders;
  late ui.Image flat;
  // 颗粒的参考高度是源图的高度：尺寸 4 时格子 4 × 1.6 × 192 / 1000 ≈ 1.23 个 L0 像素
  const w = 256, h = 192, gray = 128;
  const info = SourceInfo(w, h);
  const doc = EditDocument(source: info, develop: DevelopParams(grain: GrainParams(amount: 50, size: 4)));

  setUpAll(() async {
    shaders = await loadShaderRegistry();
    final px = Uint8List(w * h * 4);
    for (var i = 0; i < px.length; i += 4) {
      px[i] = px[i + 1] = px[i + 2] = gray;
      px[i + 3] = 255;
    }
    flat = await _toImage(px, w, h);
  });
  tearDownAll(() => flat.dispose());
  setUp(() => debugDisableDither = true);
  tearDown(() => debugDisableDither = debugDitherLastPass = false);

  Future<Uint8List> renderAt(int lod) async {
    final r = await DocRenderExecutor(shaders).render(
      DocRenderRequest(document: doc, purpose: DocPurpose.viewport, source: CanonicalSource(flat, info), outputLod: lod),
    );
    try {
      expect((r.image.width, r.image.height), (w >> lod, h >> lod));
      return await _bytes(r.image);
    } finally {
      r.dispose();
    }
  }

  for (final k in [1, 2]) {
    test('LOD $k（每轴 ${k == 1 ? 2 : 4} 个点）≡ 同一台设备上 L0 的结果在足迹里的平均', () async {
      final l0 = await renderAt(0);
      final lk = await renderAt(k);
      final s = 1 << k, kw = w >> k, kh = h >> k;
      var grained = 0;
      for (var i = 0; i < l0.length; i += 4) {
        if (l0[i + 1] != gray) grained++;
      }
      expect(grained, greaterThan(w * h ~/ 2), reason: 'L0 上应当大半的像素有颗粒');

      var farthest = 0.0, values = 0, clipped = 0, apart = 0;
      String? first;
      for (var y = 0; y < kh; y++) {
        for (var x = 0; x < kw; x++) {
          for (var c = 0; c < 3; c++) {
            var sum = 0, edge = false;
            for (var dy = 0; dy < s; dy++) {
              for (var dx = 0; dx < s; dx++) {
                final v = l0[((y * s + dy) * w + x * s + dx) * 4 + c];
                if (v == 0 || v == 255) edge = true;
                sum += v;
              }
            }
            if (edge) {
              clipped++;
              continue;
            }
            values++;
            final mean = sum / (s * s);
            final got = lk[(y * kw + x) * 4 + c];
            final d = (got - mean).abs();
            if (d > farthest) farthest = d;
            if (d > 1 + _eps) first ??= '($x, $y) 通道 $c：输出 $got，L0 足迹的平均 ${mean.toStringAsFixed(3)}';
            if ((l0[((y * s) * w + x * s) * 4 + c] - mean).abs() > 2) apart++;
          }
        }
      }
      // ignore: avoid_print
      print('GRAINREF|${jsonEncode({
        'lod': k,
        'values': values,
        'clipped': clipped,
        'farthest': double.parse(farthest.toStringAsFixed(4)),
        'onePointApart': apart,
      })}');
      expect(clipped, lessThan(values ~/ 100));
      expect(apart, greaterThan(values ~/ 4), reason: '只取一个点的参照应当与真参照差得开（否则这一条量不出循环的错）');
      expect(first, isNull, reason: 'LOD $k 与 L0 足迹的平均差超过 ${(1 + _eps).toStringAsFixed(2)} 级：$first');
    });
  }

  group('饱和度 −100：', () {
    // 六条横带，每条 32 行，亮度从左到右 0–255：灰、很淡的暖灰（通道差 1–3 级）、红、绿、蓝、橙
    late ui.Image bands;
    const grain = GrainParams(amount: 50, size: 4);

    setUpAll(() async {
      final px = Uint8List(w * h * 4);
      for (var y = 0; y < h; y++) {
        for (var x = 0; x < w; x++) {
          final d = 1 + x % 3;
          final (r, g, b) = switch (y ~/ 32) {
            0 => (x, x, x),
            1 => (x, x < d ? 0 : x - d ~/ 2, x < d ? 0 : x - d),
            2 => (x, 0, 0),
            3 => (0, x, 0),
            4 => (0, 0, x),
            _ => (x, x ~/ 2, 0),
          };
          final i = (y * w + x) * 4;
          px[i] = r;
          px[i + 1] = g;
          px[i + 2] = b;
          px[i + 3] = 255;
        }
      }
      bands = await _toImage(px, w, h);
    });
    tearDownAll(() => bands.dispose());

    Future<Uint8List> render({required double saturation, GrainParams grain = GrainParams.neutral, int lod = 0}) async {
      final r = await DocRenderExecutor(shaders).render(
        DocRenderRequest(
          document: EditDocument(source: info, develop: DevelopParams(saturation: saturation, grain: grain)),
          purpose: DocPurpose.viewport,
          source: CanonicalSource(bands, info),
          outputLod: lod,
        ),
      );
      try {
        return await _bytes(r.image);
      } finally {
        r.dispose();
      }
    }

    for (final withGrain in [true, false]) {
      for (final dither in [true, false]) {
        test('${withGrain ? '加颗粒' : '不加颗粒'}、抖动${dither ? '开' : '关'}：每个像素 R = G = B', () async {
          debugDisableDither = !dither;
          // 后面没有局部调整时调色不抖动：让它抖，和后面还有局部调整时一样
          debugDitherLastPass = dither;
          for (final lod in [0, 1, 2]) {
            final out = await render(saturation: -100, grain: withGrain ? grain : GrainParams.neutral, lod: lod);
            var tinted = 0;
            for (var i = 0; i < out.length; i += 4) {
              if (out[i] != out[i + 1] || out[i + 1] != out[i + 2]) tinted++;
            }
            expect(tinted, 0, reason: 'LOD $lod：${out.length ~/ 4} 个像素里三个通道不一样的');
          }
        });
      }
    }

    test('颗粒的强弱和不减饱和度时的亮度一样', () async {
      final color = await render(saturation: 0, grain: grain);
      final mono = await render(saturation: -100, grain: grain);
      final plain = await render(saturation: -100);

      var tinted = 0, grained = 0, compared = 0, farthest = 0.0;
      for (var i = 0; i < mono.length; i += 4) {
        if (mono[i] != plain[i]) grained++;
        if (i >= w * 32 * 4) continue; // 下面的只看灰的那一带
        final (r, g, b) = (color[i], color[i + 1], color[i + 2]);
        if (r != g) tinted++;
        if ([r, g, b].any((v) => v == 0 || v == 255)) continue;
        compared++;
        final d = (mono[i] - (0.2126 * r + 0.7152 * g + 0.0722 * b)).abs();
        if (d > farthest) farthest = d;
      }
      // ignore: avoid_print
      print('GRAINREF|${jsonEncode({
        'tinted': tinted,
        'grained': grained,
        'compared': compared,
        'farthest': double.parse(farthest.toStringAsFixed(4)),
      })}');
      expect(tinted, greaterThan(w * 32 ~/ 4), reason: '不减饱和度时，颗粒在灰的地方应当是彩色的');
      expect(grained, greaterThan(w * h ~/ 2), reason: '减到全灰之后应当还有颗粒');
      expect(compared, greaterThan(w * 32 ~/ 2));
      expect(farthest, lessThanOrEqualTo(1 + _eps));
    });
  });
}
