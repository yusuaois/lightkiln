// `heal.frag` 推的那一步（模式 3）的 2×2 循环对 Dart 里的参照（设备套件的 retouch 组）：上一层对应的 2×2 个纹素的预乘值
// 求平均（奇数边的最后一列 / 行钳到边上、重复读一次），平均的权重 a < 0.5 / 255 时输出 0，否则输出 (c·a', a')，
// c = rgb / a，a' = min(1, 4a)。别的修复测试量的是性质；2304FPN6DC 的 GPU 编译器会把一种合法的循环算错、不报错
// （docs/plan/spikes/S13.md），同一台设备上两次渲染错得一样时比不出来。
//
// 绑定照 `HealToolRuntime.paint` 里推的那一步，膜用产品的同一个绑定（`HealToolRuntime.bindMembranes`：不滤波，取样点都在
// 纹素中心，取到的恰好是纹素；双线性在 2304FPN6DC 上对边长为奇数的层在纹素中心取到的不恰好是纹素）。参照从**读回的**上一层
// （GPU 上存的预乘字节）按 shader 逐句用 double 算。输入是随机的预乘颜色，透明度取 0、16、64、128、200、255（没有落在 0.5 / 255 门槛附近的平均）。
// 输出由 GPU 转成 8 位（开发机的 Windows GPU 在小数到 0.6225 时仍可能舍掉）：判据是离取整之前的参照不超过
// 0.5 + [_unormSlack] 级；另算「只取左上角那一个纹素」的参照，确认它与真参照差得开。每条打印一行 `HEALREF|{json}`。

import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/render/graph/shader_registry.dart';
import 'package:e4pix/render/graph/v2/named_uniforms.dart';
import 'package:e4pix/render/graph/v2/passes.dart';
import 'package:e4pix/retouch/heal_tool.dart';

import '../../helpers/render_helpers.dart';

/// GPU 把浮点输出转成 8 位时在取整边界两侧的余量（级），加上浮点运算的余量
const double _unormSlack = 0.13 + 0.02;

Future<ui.Image> _toImage(Uint8List rgba, int w, int h) {
  final done = Completer<ui.Image>();
  ui.decodeImageFromPixels(rgba, w, h, ui.PixelFormat.rgba8888, done.complete);
  return done.future;
}

Future<Uint8List> _bytes(ui.Image image) async {
  final bd = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
  return bd!.buffer.asUint8List();
}

/// 模式 3 的参照：上一层 [fine]（预乘字节，[fw]×[fh]）推到下一层的像素 (x, y)，四个通道（0..1，预乘）。
/// [onlyFirst]：只取左上角那一个纹素（看循环少做几次能不能被发现）
List<double> _push(Uint8List fine, int fw, int fh, int x, int y, {bool onlyFirst = false}) {
  final m = List<double>.filled(4, 0);
  for (var dy = 0; dy < 2; dy++) {
    for (var dx = 0; dx < 2; dx++) {
      final tx = math.min(2 * x + dx, fw - 1), ty = math.min(2 * y + dy, fh - 1);
      final (sx, sy) = onlyFirst ? (math.min(2 * x, fw - 1), math.min(2 * y, fh - 1)) : (tx, ty);
      for (var c = 0; c < 4; c++) {
        m[c] += fine[(sy * fw + sx) * 4 + c] / 255.0;
      }
    }
  }
  for (var c = 0; c < 4; c++) {
    m[c] *= 0.25;
  }
  if (m[3] < 0.5 / 255.0) return const [0, 0, 0, 0];
  final a2 = math.min(1.0, 4.0 * m[3]);
  final inv = 1 / math.max(m[3], 1 / 255.0);
  return [for (var c = 0; c < 3; c++) (m[c] * inv).clamp(0.0, 1.0) * a2, a2];
}

void main() {
  late ShaderRegistry shaders;
  setUpAll(() async => shaders = await loadShaderRegistry());

  /// 随机的预乘颜色：rgb ≤ a
  Uint8List level(int w, int h, int seed) {
    const alphas = [0, 0, 16, 64, 128, 200, 255, 255];
    final r = math.Random(seed);
    final px = Uint8List(w * h * 4);
    for (var i = 0; i < px.length; i += 4) {
      final a = alphas[r.nextInt(alphas.length)];
      for (var c = 0; c < 3; c++) {
        px[i + c] = a == 0 ? 0 : r.nextInt(a + 1);
      }
      px[i + 3] = a;
    }
    return px;
  }

  for (final (fw, fh) in const [(101, 77), (96, 64)]) {
    test('推：上一层 $fw×$fh → ${(fw + 1) ~/ 2}×${(fh + 1) ~/ 2}', () async {
      final input = await _toImage(level(fw, fh, fw * 1000 + fh), fw, fh);
      late final Uint8List fine, got;
      final nw = (fw + 1) ~/ 2, nh = (fh + 1) ~/ 2;
      try {
        fine = await _bytes(input);
        final u = NamedUniforms.of(shaders, ShaderId.retouchHeal);
        u.vec4('uOffset', 0, 0, 1, 3);
        u.vec4('uCovFrame', 0, 0, fw.toDouble(), fh.toDouble());
        u.vec4('uSrcLimit', fw.toDouble(), fh.toDouble(), 0, 0);
        u.vec4('uInRect', 0, 0, fw.toDouble(), fh.toDouble());
        u.vec4('uValidRect', 0, 0, fw.toDouble(), fh.toDouble());
        u.vec2('uAux', nw.toDouble(), nh.toDouble());
        u.sampler('uInput', input);
        u.sampler('uCoverage', input);
        HealToolRuntime.bindMembranes(u, input, input);
        u.debugExpectAll(shaderUniformNames[ShaderId.retouchHeal]!);
        final out = await passToImage(u, nw, nh);
        try {
          got = await _bytes(out);
        } finally {
          out.dispose();
        }
      } finally {
        input.dispose();
      }

      var farthest = 0.0, values = 0, offRounded = 0, apart = 0, empty = 0;
      String? first;
      for (var y = 0; y < nh; y++) {
        for (var x = 0; x < nw; x++) {
          final want = _push(fine, fw, fh, x, y);
          final alt = _push(fine, fw, fh, x, y, onlyFirst: true);
          if (want[3] == 0) empty++;
          for (var c = 0; c < 4; c++) {
            final v = want[c] * 255.0;
            final gv = got[(y * nw + x) * 4 + c];
            final d = (gv - v).abs();
            values++;
            if (d > farthest) farthest = d;
            if (gv != (v + 0.5).floor()) offRounded++;
            if (d > 0.5 + _unormSlack) first ??= '($x, $y) 通道 $c：输出 $gv，参照 ${v.toStringAsFixed(3)}';
            if ((alt[c] - want[c]).abs() * 255.0 > 2) apart++;
          }
        }
      }
      // ignore: avoid_print
      print('HEALREF|${jsonEncode({
        'fine': '$fw×$fh',
        'values': values,
        'emptyPixels': empty,
        'offRounded': offRounded,
        'farthest': double.parse(farthest.toStringAsFixed(4)),
        'onePointApart': apart,
      })}');
      expect(empty, greaterThan(0), reason: '要有平均的权重为 0 的像素（输出 0 那一支）');
      expect(apart, greaterThan(values ~/ 4), reason: '只取一个纹素的参照应当与真参照差得开（否则这一条量不出循环的错）');
      expect(first, isNull, reason: '输出离取整之前的参照超过 ${(0.5 + _unormSlack).toStringAsFixed(2)} 级：$first');
    });
  }
}
