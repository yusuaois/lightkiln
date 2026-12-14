// `geometry_warp.frag` 的取样对 Dart 里的参照（设备套件的 alignment 组）：输出像素足迹里每轴 uTaps 个点（1 或 2）的循环、
// 每个点在输入层上的双线性插值、点的平均。别的测试只量了位置（对齐矩阵、crop 契约）或者比同一台设备上的两次渲染；
// 2304FPN6DC 的 GPU 编译器会把一种合法的循环算错、不报错（docs/plan/spikes/S13.md），同一台设备上两条路错得一样时比不出来。
//
// 走产品的绑定（`runGeometryWarp`），抖动关掉；参照按 shader 逐句用 double 算，uniform 先舍入成 float32。几何是拉直 + 透视
// （矩阵有第三行，要除以 w），没有镜头；输入是逐纹素的随机值，取样点、点数、权重任何一处不对，都有大量像素差出几十级
// （每条用例另算一个「点数不对」的参照，确认它与真参照差得开）。
//   图像模式：shader 自己量化到 8 位，输出离取整之前的参照不超过 0.5 + [_eps] 级；
//   覆盖率模式：GPU 把浮点输出转成 8 位（开发机的 Windows GPU 在小数到 0.6225 时仍可能舍掉），余量再加 [_unormSlack]。
// 每条打印一行 `WARPREF|{json}`。

import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/geometry/geometry_chain.dart';
import 'package:e4pix/core/geometry/raster_frame.dart';
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/render/dither.dart';
import 'package:e4pix/render/graph/shader_registry.dart';
import 'package:e4pix/render/graph/v2/doc_executor.dart';
import 'package:e4pix/render/graph/v2/warp_pass.dart';

import '../../helpers/render_helpers.dart';

/// float32 的运算与 double 的参照之间的余量（级）
const double _eps = 0.02;

/// GPU 把浮点输出转成 8 位时在取整边界两侧的余量（级）
const double _unormSlack = 0.13;

double _f32(double v) => (Float32List(1)..[0] = v)[0];

Future<ui.Image> _toImage(Uint8List rgba, int w, int h) {
  final done = Completer<ui.Image>();
  ui.decodeImageFromPixels(rgba, w, h, ui.PixelFormat.rgba8888, done.complete);
  return done.future;
}

Future<Uint8List> _bytes(ui.Image image) async {
  final bd = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
  return bd!.buffer.asUint8List();
}

/// `geometry_warp.frag` 在没有镜头、没有色差和暗角时的 Dart 版（逐句对应；输入纹理就是整层）
final class _WarpRef {
  final List<double> m;
  final double frameLeft, frameTop, scaleX, scaleY, clampW, clampH;
  final int texW, texH;
  final Uint8List tex;

  _WarpRef(WarpGeometry g, RasterFrame layer, this.tex, int srcW, int srcH)
    : m = [for (final v in g.toLensCorrected) _f32(v)],
      frameLeft = _f32(layer.extent.left),
      frameTop = _f32(layer.extent.top),
      scaleX = warpSourceScale(layer).$1,
      scaleY = warpSourceScale(layer).$2,
      clampW = srcW.toDouble(),
      clampH = srcH.toDouble(),
      texW = layer.width,
      texH = layer.height {
    expect(g.lensIdentity, isTrue);
  }

  double _t(int x, int y, int c) => tex[(y * texW + x) * 4 + c] / 255.0;

  /// `sampleLayer`：C 坐标 (cx, cy) 处通道 [c] 的双线性插值
  double sample(double cx, double cy, int c) {
    final tw = math.max(texW, 1).toDouble(), th = math.max(texH, 1).toDouble();
    final px = ((cx - frameLeft) * scaleX).clamp(0.5, tw - 0.5), py = ((cy - frameTop) * scaleY).clamp(0.5, th - 0.5);
    final ux = px - 0.5, uy = py - 0.5;
    final x0 = ux.floor(), y0 = uy.floor();
    final fx = ux - x0, fy = uy - y0;
    final x1 = math.min(x0 + 1, texW - 1), y1 = math.min(y0 + 1, texH - 1);
    double mix(double a, double b, double t) => a + (b - a) * t;
    return mix(mix(_t(x0, y0, c), _t(x1, y0, c), fx), mix(_t(x0, y1, c), _t(x1, y1, c), fx), fy);
  }

  /// 输出层像素 (x, y) 在通道 [c] 上取整之前的值（0..1）。[taps]：每轴的点数；[coverage]：覆盖率模式（读 alpha，不钳到源图）
  double value(int x, int y, int c, {required int taps, required bool coverage}) {
    final invN = taps == 2 ? 0.5 : 1.0;
    var sum = 0.0;
    for (var a = 0; a < taps; a++) {
      for (var b = 0; b < taps; b++) {
        final px = x + 0.5 + (a + 0.5) * invN - 0.5, py = y + 0.5 + (b + 0.5) * invN - 0.5;
        final w = m[6] * px + m[7] * py + m[8];
        final ws = math.max(w, 1e-6);
        final cx = (m[0] * px + m[1] * py + m[2]) / ws, cy = (m[3] * px + m[4] * py + m[5]) / ws;
        if (coverage) {
          if (w > 0) sum += sample(cx, cy, 3).clamp(0.0, 1.0);
        } else {
          sum += sample(cx.clamp(0.0, clampW), cy.clamp(0.0, clampH), c).clamp(0.0, 1.0);
        }
      }
    }
    return (sum * invN * invN).clamp(0.0, 1.0);
  }
}

void main() {
  late ShaderRegistry shaders;
  setUpAll(() async => shaders = await loadShaderRegistry());
  tearDown(() => debugDisableDither = false);

  const w = 151, h = 111;
  const info = SourceInfo(w, h);
  final chain = GeometryChain.of(
    info,
    const GeometryParams(
      perspective: PerspectiveGeometry([Vec2(0.03, 0.02), Vec2(0.98, 0.0), Vec2(1.0, 0.97), Vec2(0.0, 1.0)]),
      orient: OrientGeometry(straighten: 7),
    ),
  );

  /// 层 [layer] 的随机纹素：图像是不透明的随机颜色，覆盖率是预乘白色的随机值
  Uint8List texels(RasterFrame layer, {required bool coverage, required int seed}) {
    final r = math.Random(seed);
    final px = Uint8List(layer.width * layer.height * 4);
    for (var i = 0; i < px.length; i += 4) {
      if (coverage) {
        final a = r.nextInt(256);
        px[i] = px[i + 1] = px[i + 2] = px[i + 3] = a;
      } else {
        px[i] = r.nextInt(256);
        px[i + 1] = r.nextInt(256);
        px[i + 2] = r.nextInt(256);
        px[i + 3] = 255;
      }
    }
    return px;
  }

  final cases = [
    (name: '图像，每轴 1 个点，第 0 层 → 输出 L0', lod: 0, level: 0, supersample: false, mode: WarpMode.image),
    (name: '图像，每轴 2 个点，第 0 层 → 输出 L1', lod: 1, level: 0, supersample: true, mode: WarpMode.image),
    (name: '图像，每轴 2 个点，第 1 层（uSrcScale = 0.5）→ 输出 L1', lod: 1, level: 1, supersample: true, mode: WarpMode.image),
    (name: '覆盖率，每轴 2 个点，第 0 层 → 输出 L0', lod: 0, level: 0, supersample: true, mode: WarpMode.coverage),
    (name: '覆盖率，每轴 1 个点，第 1 层 → 输出 L1', lod: 1, level: 1, supersample: false, mode: WarpMode.coverage),
  ];
  for (final (i, c) in cases.indexed) {
    test(c.name, () async {
      debugDisableDither = true;
      final coverage = c.mode == WarpMode.coverage;
      final layer = DocRenderExecutor.levelFrame(info, c.level);
      final input = await _toImage(texels(layer, coverage: coverage, seed: 20261214 + i), layer.width, layer.height);
      late final Uint8List got;
      late final Uint8List tex;
      try {
        tex = await _bytes(input);
        final out = await runGeometryWarp(
          shaders: shaders,
          chain: chain,
          outputLod: c.lod,
          input: input,
          inputLayer: layer,
          mode: c.mode,
          supersample: c.supersample,
        );
        try {
          got = await _bytes(out);
          final g = chain.warpGeometry(outputLod: c.lod);
          expect((out.width, out.height), (g.outputSize.width, g.outputSize.height));
        } finally {
          out.dispose();
        }
      } finally {
        input.dispose();
      }
      final g = chain.warpGeometry(outputLod: c.lod);
      final ref = _WarpRef(g, layer, tex, w, h);
      final ow = g.outputSize.width, oh = g.outputSize.height;
      final taps = c.supersample ? 2 : 1;
      final channels = coverage ? const [3] : const [0, 1, 2];
      final limit = 0.5 + _eps + (coverage ? _unormSlack : 0);
      var farthest = 0.0, offRounded = 0, values = 0, wrongTapsApart = 0;
      String? first;
      for (var y = 0; y < oh; y++) {
        for (var x = 0; x < ow; x++) {
          for (final ch in channels) {
            final v = ref.value(x, y, ch, taps: taps, coverage: coverage) * 255.0;
            final gv = got[(y * ow + x) * 4 + ch];
            final d = (gv - v).abs();
            values++;
            if (d > farthest) farthest = d;
            if (gv != (v + 0.5).floor()) offRounded++;
            if (d > limit) first ??= '($x, $y) 通道 $ch：输出 $gv，参照 ${v.toStringAsFixed(3)}';
            final alt = ref.value(x, y, ch, taps: 3 - taps, coverage: coverage) * 255.0;
            if ((alt - v).abs() > 2) wrongTapsApart++;
          }
        }
      }
      // ignore: avoid_print
      print('WARPREF|${jsonEncode({
        'case': c.name,
        'values': values,
        'offRounded': offRounded,
        'farthest': double.parse(farthest.toStringAsFixed(4)),
        'wrongTapsApart': wrongTapsApart,
      })}');
      expect(wrongTapsApart, greaterThan(values ~/ 4), reason: '点数换成 ${3 - taps} 的参照应当与真参照差得开（否则这一条量不出循环的错）');
      expect(first, isNull, reason: '输出离取整之前的参照超过 ${limit.toStringAsFixed(2)} 级：$first');
    });
  }
}
