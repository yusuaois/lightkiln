// `history_apply.frag`（恢复历史画面的 pass）对 Dart 里独立算出的参照（设备套件的 mask 组）：蒙版的折叠（与
// local_apply.frag 逐字相同的一段：画笔 / 栅格的覆盖率、线性 / 径向渐变、明亮度范围、颜色范围；加 / 减 / 交、不透明度、数量、
// 反相）、mix(in, snap, c)、量化到 8 位。参照在测试里按 mask_compose.frag 文件头写的定义逐句用 double 算，不是两次
// 渲染互比：2304FPN6DC 的 GPU 编译器会把一种合法的循环算错、不报错，同一台设备上两次渲染错得一样时比不出来。
//
// 判据。这个 pass 以 quantize8Near 结束，写出的是恰好的 8 位值，不受 GPU 把浮点转成 8 位时取整的影响：
// - 抖动关着：输出离取整之前的参照 v·255（v = mix(in, snap, c)）不超过 0.5 + [_floatSlack] 级（变化不到 1/8 级时输出
//   输入，也在这个界限之内）；
// - 抖动开着：不超过 0.5 + [_ditherAmp] + [_floatSlack] 级（抖动的幅度见 lib/render/dither.dart）；
// - 蒙版为 0 的像素逐位等于输入，为 1 的像素逐位等于快照（抖动开着、关着都一样）；
// - 只折叠前面几个组件的参照与真参照差得开（否则这一条量不出循环少跑几次）。
// 每条打印一行 `HISTREF|{json}`。组件多到要分组折叠（maskFoldGroups）时，前几组的中间结果由 mask_compose.frag 画，
// 这里不测。
//   主机：fvm flutter test test/render/v2/history_apply_reference_test.dart
//   设备：flutter run test/device/render_v2_device_suite.dart -d <android 设备> --dart-define=SUITE=mask
import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/color/color_distance.dart';
import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/render/dither.dart';
import 'package:e4pix/render/graph/shader_registry.dart';
import 'package:e4pix/render/graph/v2/mask_fold.dart';
import 'package:e4pix/render/graph/v2/named_uniforms.dart';
import 'package:e4pix/render/graph/v2/passes.dart';
import 'package:e4pix/render/tiles/tile_id.dart';

import '../../helpers/range_mask_reference.dart';
import '../../helpers/render_helpers.dart';

/// 浮点运算的余量（级）：shader 里蒙版和 mix 用 float32 算，参照用 double
const double _floatSlack = 0.02;

/// 抖动的幅度（级）：±(0.5 − 1/64)
const double _ditherAmp = 0.5 - 1 / 64;

/// 画布尺寸（边长是奇数：纹素中心不落在 2 的幂上）
const int _w = 67, _h = 45;

Future<ui.Image> _toImage(Uint8List rgba) {
  final done = Completer<ui.Image>();
  ui.decodeImageFromPixels(rgba, _w, _h, ui.PixelFormat.rgba8888, done.complete);
  return done.future;
}

Future<Uint8List> _bytes(ui.Image image) async {
  final bd = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
  return bd!.buffer.asUint8List();
}

/// 不透明的随机颜色
Uint8List _randomRgb(int seed) {
  final r = math.Random(seed);
  final px = Uint8List(_w * _h * 4);
  for (var i = 0; i < px.length; i += 4) {
    for (var c = 0; c < 3; c++) {
      px[i + c] = r.nextInt(256);
    }
    px[i + 3] = 255;
  }
  return px;
}

/// 覆盖率：大约 [zeros] 的像素是 0、[ones] 的像素是 255，其余随机
Uint8List _coverage(int seed, {double zeros = 0.25, double ones = 0.25}) {
  final r = math.Random(seed);
  return Uint8List.fromList([
    for (var i = 0; i < _w * _h; i++)
      switch (r.nextDouble()) {
        final u when u < zeros => 0,
        final u when u < zeros + ones => 255,
        _ => r.nextInt(256),
      },
  ]);
}

/// 一个组件：带纹理的（[coverage]，每个像素一个字节）、解析的（[MaskFoldItem] 的 source、a、b），或颜色范围（[color]）
final class _Comp {
  final MaskOp op;
  final double opacity;
  final Uint8List? coverage;
  final double source;
  final (double, double, double, double) a, b;
  final ColorRangeComponent? color;

  const _Comp.texture(Uint8List this.coverage, {this.op = MaskOp.add, this.opacity = 1})
    : source = 0,
      a = (0, 0, 0, 0),
      b = (0, 0, 0, 0),
      color = null;

  const _Comp.analytic(this.op, this.opacity, this.source, this.a, [this.b = (0, 0, 0, 0)])
    : coverage = null,
      color = null;

  _Comp.color(ColorRangeComponent this.color)
    : op = color.op,
      opacity = color.opacity,
      coverage = null,
      source = MaskFoldItem.kColor,
      a = (0, 0, 0, 0),
      b = (0, 0, 0, 0);

  /// 折叠之前的 x（mask_compose.frag 的 linearMask / radialMask / rangeMask；带纹理的读 .a）。[px]、[py]：L0 输出位置
  double x(int i, int j, double px, double py, Uint8List developed) {
    if (coverage case final cov?) return cov[j * _w + i] / 255;
    if (color case final c?) {
      final k = (j * _w + i) * 4;
      final p = colorFeature(c.metric, developed[k] / 255, developed[k + 1] / 255, developed[k + 2] / 255);
      var d = double.infinity;
      for (final s in c.samples) {
        d = math.min(d, colorDistance(c.metric, p, colorFeature(c.metric, s[0], s[1], s[2])));
      }
      return colorRangeSelect(d, colorRangeBand(c.metric, c.range));
    }
    if (source == MaskFoldItem.kLinear) {
      final dx = a.$3 - a.$1, dy = a.$4 - a.$2;
      final lenSq = dx * dx + dy * dy;
      if (lenSq < 1e-12) return 0;
      return glslSmoothstep(0, 1, ((px - a.$1) * dx + (py - a.$2) * dy) / lenSq);
    }
    if (source == MaskFoldItem.kRadial) {
      final lx0 = px - a.$1, ly0 = py - a.$2;
      final lx = b.$1 * lx0 - b.$2 * ly0, ly = b.$2 * lx0 + b.$1 * ly0;
      final rx = math.max(a.$3, 1e-3), ry = math.max(a.$4, 1e-3);
      final d = lx * lx / (rx * rx) + ly * ly / (ry * ry);
      final feather = b.$3.clamp(0.0, 1.0);
      final inside = feather < 1e-6 ? glslStep(d, 1) : 1 - glslSmoothstep(1 - feather, 1, d);
      return b.$4 > 0.5 ? 1 - inside : inside;
    }
    final k = (j * _w + i) * 4;
    final lum = 0.2126 * developed[k] / 255 + 0.7152 * developed[k + 1] / 255 + 0.0722 * developed[k + 2] / 255;
    return rangeMaskOf(a, lum);
  }
}

/// 一次绘制的设置：组件、数量、反相、LOD（2^[k]）、矩形在输出层里的原点
final class _Setup {
  final List<_Comp> comps;
  final double amount;
  final bool invert;
  final int k, ox, oy;
  const _Setup(this.comps, {this.amount = 1, this.invert = false, this.k = 0, this.ox = 0, this.oy = 0});

  /// 像素 (i, j) 的蒙版：mask_compose.frag 文件头的定义（c 从 0 开始逐个组件 c ← op(c, o·x)，再反相、乘数量）。
  /// [count]：只折叠前面几个组件
  double fold(int i, int j, Uint8List developed, {int? count}) {
    final s = (1 << k).toDouble();
    final px = (i + 0.5) * s + ox * s, py = (j + 0.5) * s + oy * s;
    var c = 0.0;
    final n = count ?? comps.length;
    for (var m = 0; m < n; m++) {
      final comp = comps[m];
      final o = comp.opacity.clamp(0.0, 1.0);
      final x = comp.x(i, j, px, py, developed).clamp(0.0, 1.0) * o;
      c = switch (comp.op) {
        MaskOp.add => c + (1 - c) * x,
        MaskOp.subtract => c * (1 - x),
        MaskOp.intersect => c * (1 - o + x),
      };
      c = c.clamp(0.0, 1.0);
    }
    if (invert) c = 1 - c;
    return (c * amount.clamp(0.0, 1.0)).clamp(0.0, 1.0);
  }
}

void main() {
  late ShaderRegistry shaders;
  late Uint8List input, snapshot, developed;
  late ui.Image inputImage, snapshotImage, developedImage;
  setUpAll(() async {
    shaders = await loadShaderRegistry();
    input = _randomRgb(11);
    snapshot = _randomRgb(23);
    developed = _randomRgb(37);
    inputImage = await _toImage(input);
    snapshotImage = await _toImage(snapshot);
    developedImage = await _toImage(developed);
  });
  tearDownAll(() {
    inputImage.dispose();
    snapshotImage.dispose();
    developedImage.dispose();
  });

  Future<Uint8List> render(_Setup s, {required bool dither}) async {
    final textures = <ui.Image>[];
    try {
      final items = <MaskFoldItem>[];
      for (final c in s.comps) {
        if (c.coverage case final cov?) {
          final rgba = Uint8List(_w * _h * 4);
          for (var i = 0; i < cov.length; i++) {
            rgba.fillRange(i * 4, i * 4 + 4, cov[i]);
          }
          final img = await _toImage(rgba);
          textures.add(img);
          items.add(MaskFoldItem.texture(img, op: c.op, opacity: c.opacity));
        } else if (c.color case final color?) {
          items.add(MaskFoldItem.color(color));
        } else {
          items.add(MaskFoldItem.analytic(c.op, c.opacity, c.source, c.a, c.b));
        }
      }
      final u = NamedUniforms.of(shaders, ShaderId.historyApply);
      u.vec2('uSize', _w.toDouble(), _h.toDouble());
      bindMaskFold(
        u,
        items: items,
        rect: TileRect(s.ox, s.oy, s.ox + _w, s.oy + _h),
        lodScale: (1 << s.k).toDouble(),
        amount: s.amount,
        invert: s.invert,
        placeholder: inputImage,
        developed: developedImage,
      );
      bindDither(u, DitherSalt.local(0), originX: s.ox, originY: s.oy, enabled: dither);
      u.sampler('uInput', inputImage);
      u.sampler('uSnapshot', snapshotImage);
      u.debugExpectAll(shaderUniformNames[ShaderId.historyApply]!);
      final out = await passToImage(u, _w, _h);
      try {
        return await _bytes(out);
      } finally {
        out.dispose();
      }
    } finally {
      for (final t in textures) {
        t.dispose();
      }
    }
  }

  /// 逐像素对参照；返回统计。[alts]：只折叠前面几个组件的参照，各自与真参照差得开的像素数
  Future<Map<String, Object>> check(String name, _Setup s, {required bool dither, List<int> alts = const []}) async {
    final got = await render(s, dither: dither);
    final bound = 0.5 + (dither ? _ditherAmp : 0) + _floatSlack;
    var farthest = 0.0, zeros = 0, ones = 0, values = 0;
    final apart = List<int>.filled(alts.length, 0);
    String? first;
    for (var j = 0; j < _h; j++) {
      for (var i = 0; i < _w; i++) {
        final c = s.fold(i, j, developed);
        final at = (j * _w + i) * 4;
        if (c == 0) zeros++;
        if (c == 1) ones++;
        final altC = [for (final n in alts) s.fold(i, j, developed, count: n)];
        final altApart = List<bool>.filled(alts.length, false);
        for (var ch = 0; ch < 3; ch++) {
          final inV = input[at + ch] / 255, snapV = snapshot[at + ch] / 255;
          final v = inV * (1 - c) + snapV * c;
          final g = got[at + ch];
          final d = (g - v * 255).abs();
          values++;
          if (d > farthest) farthest = d;
          if (d > bound) first ??= '($i, $j) 通道 $ch：输出 $g，参照 ${(v * 255).toStringAsFixed(3)}（c = ${c.toStringAsFixed(5)}）';
          if (c == 0 && g != input[at + ch]) first ??= '($i, $j) 通道 $ch：蒙版为 0，输出 $g ≠ 输入 ${input[at + ch]}';
          if (c == 1 && g != snapshot[at + ch]) first ??= '($i, $j) 通道 $ch：蒙版为 1，输出 $g ≠ 快照 ${snapshot[at + ch]}';
          for (var a = 0; a < alts.length; a++) {
            final va = inV * (1 - altC[a]) + snapV * altC[a];
            if ((va - v).abs() * 255 > 2) altApart[a] = true;
          }
        }
        if (got[at + 3] != 255) first ??= '($i, $j)：alpha ${got[at + 3]}';
        for (var a = 0; a < alts.length; a++) {
          if (altApart[a]) apart[a]++;
        }
      }
    }
    final stats = <String, Object>{
      'case': name,
      'dither': dither,
      'values': values,
      'farthest': double.parse(farthest.toStringAsFixed(4)),
      'maskZero': zeros,
      'maskOne': ones,
      'altApart': apart,
    };
    // ignore: avoid_print
    print('HISTREF|${jsonEncode(stats)}');
    expect(first, isNull, reason: '$name（抖动${dither ? '开' : '关'}）：$first');
    return stats;
  }

  // 一个画笔组件（相加，不透明度 1）：蒙版就是覆盖率，0 → 输入，255 → 快照；反相时反过来
  final brushOnly = _Setup([_Comp.texture(_coverage(101))]);
  for (final invert in [false, true]) {
    for (final dither in [false, true]) {
      test('画笔覆盖率${invert ? '（反相）' : ''}：0 / 255 处恰好是输入 / 快照，其间是 mix（抖动${dither ? '开' : '关'}）', () async {
        final s = _Setup(brushOnly.comps, invert: invert);
        final stats = await check('brush${invert ? 'Inverted' : ''}', s, dither: dither);
        final pixels = _w * _h;
        expect(stats['maskZero'] as int, greaterThan(pixels ~/ 8), reason: '要有蒙版为 0 的像素');
        expect(stats['maskOne'] as int, greaterThan(pixels ~/ 8), reason: '要有蒙版为 1 的像素');
      });
    }
  }

  // 六个组件（三个带纹理）：加 / 减 / 交、不透明度，线性、径向渐变，明亮度范围；数量、反相
  final mixed = [
    _Comp.texture(_coverage(201), opacity: 0.9),
    const _Comp.analytic(MaskOp.subtract, 0.7, MaskFoldItem.kLinear, (5, 5, 60, 40)),
    _Comp.analytic(MaskOp.intersect, 0.8, MaskFoldItem.kRadial, (33, 22, 25, 15), (math.cos(-0.4), math.sin(-0.4), 0.5, 0)),
    const _Comp.analytic(MaskOp.add, 0.6, MaskFoldItem.kRange, (3, 0.3, 0.7, 0.1)),
    _Comp.texture(_coverage(202, zeros: 0.5, ones: 0)),
    _Comp.texture(_coverage(203, zeros: 0, ones: 0.1), op: MaskOp.intersect, opacity: 0.5),
  ];
  for (final (amount, invert) in const [(1.0, false), (0.6, false), (1.0, true), (0.7, true)]) {
    for (final dither in [false, true]) {
      test('六个组件：数量 $amount${invert ? '，反相' : ''}（抖动${dither ? '开' : '关'}）', () async {
        final s = _Setup(mixed, amount: amount, invert: invert);
        final stats = await check('mixed', s, dither: dither, alts: [1, mixed.length - 1]);
        final apart = stats['altApart'] as List<int>;
        final pixels = _w * _h;
        expect(apart[0], greaterThan(pixels ~/ 4), reason: '只折叠第一个组件的参照应当与真参照差得开');
        expect(apart[1], greaterThan(pixels ~/ 4), reason: '少折叠最后一个组件的参照应当与真参照差得开');
      });
    }
  }

  // 明亮度范围的三种预设（只有它一个组件）
  for (final preset in const [0.0, 1.0, 2.0]) {
    test('明亮度范围：预设 ${preset.toInt()}', () async {
      final s = _Setup([_Comp.analytic(MaskOp.add, 1, MaskFoldItem.kRange, (preset, 0, 0, 0))]);
      await check('range$preset', s, dither: false);
    });
  }

  // 颜色范围（读调色之后的图）：颜色取自那张图上的几个像素；只有它一个，和别的组件叠在一起
  ColorRangeComponent colorRange(ColorMetric metric, {MaskOp op = MaskOp.add, double opacity = 1}) {
    List<double> at(int i) => [for (var c = 0; c < 3; c++) (developed[i * 4 + c] / 255 * 1e4).round() / 1e4];
    return ColorRangeComponent(
      id: const NodeId('col'),
      op: op,
      opacity: opacity,
      samples: [at(100), at(900), at(1700), at(2500)],
      range: 1,
      metric: metric,
    );
  }

  for (final metric in ColorMetric.values) {
    test('颜色范围：${metric.name}', () async {
      final stats = await check('color${metric.name}', _Setup([_Comp.color(colorRange(metric))]), dither: false);
      final pixels = _w * _h;
      expect(stats['maskOne'] as int, greaterThan(pixels ~/ 100), reason: '要有选满的像素');
      expect(stats['maskZero'] as int, greaterThan(pixels ~/ 8), reason: '要有没选上的像素');
      expect(pixels - (stats['maskOne'] as int) - (stats['maskZero'] as int), greaterThan(pixels ~/ 20), reason: '要有过渡的像素');
    });
  }
  for (final dither in [false, true]) {
    test('颜色范围和别的组件叠在一起：数量 0.7，反相（抖动${dither ? '开' : '关'}）', () async {
      final comps = [
        _Comp.texture(_coverage(301), opacity: 0.9),
        _Comp.color(colorRange(ColorMetric.ycc, op: MaskOp.intersect, opacity: 0.8)),
        const _Comp.analytic(MaskOp.add, 0.5, MaskFoldItem.kLinear, (5, 5, 60, 40)),
      ];
      final stats = await check('colorMixed', _Setup(comps, amount: 0.7, invert: true), dither: dither, alts: [1, 2]);
      final apart = stats['altApart'] as List<int>;
      expect(apart[0], greaterThan(_w * _h ~/ 4), reason: '只折叠第一个组件的参照应当与真参照差得开');
      expect(apart[1], greaterThan(_w * _h ~/ 8), reason: '少折叠最后一个组件的参照应当与真参照差得开');
    });
  }

  // LOD 1、矩形不在原点（一个 tile）：解析蒙版的位置 = 像素中心·2 + 原点·2
  for (final dither in [false, true]) {
    test('LOD 1、矩形原点 (64, 32)：渐变按 L0 位置求值（抖动${dither ? '开' : '关'}）', () async {
      final s = _Setup(
        [
          const _Comp.analytic(MaskOp.add, 1, MaskFoldItem.kLinear, (140, 70, 250, 140)),
          _Comp.analytic(MaskOp.add, 0.9, MaskFoldItem.kRadial, (200, 110, 40, 30), (math.cos(0.3), math.sin(0.3), 0.3, 1)),
        ],
        amount: 0.8,
        k: 1,
        ox: 64,
        oy: 32,
      );
      await check('lod1Tile', s, dither: dither, alts: [1]);
    });
  }
}
