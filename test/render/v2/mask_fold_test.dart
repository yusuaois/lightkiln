// 局部调整的 pass 合并（阶段 6 子步骤 i，shader 审计 P2；`lib/render/graph/v2/mask_fold.dart`）。设备上也跑
// （设备套件的 mask 组）：
//   flutter run test/device/render_v2_device_suite.dart -d <android 设备> --dart-define=SUITE=mask
//
// 一个局部调整的蒙版不再是一张图：它的组件在 local_apply 里当场折叠（渐变按位置求值、明亮度范围读调色之后的图、
// 画笔 / 栅格读各自 warp 到输出空间的覆盖率），一个局部调整一个 pass。
//
// ① pass 数：三个渐变局部调整 = warp + 调色 + 3 个 local_apply（节点仍是 12 个）；带画笔、栅格、明亮度范围的各一例；
// ② 折叠 ≡ 逐个组件的定义：混合各种组件、运算、不透明度、数量、反相的蒙版（蒙版显示）与「每个组件单独渲染、
//    在测试里按定义折叠」最多差 2 级；效果里用的覆盖率与蒙版显示一致；
// ③ 组件多到一个 pass 放不下（5 个画笔 + 6 个渐变）：分组折叠，结果仍与定义一致；tile ≡ 整图；
// ④ 蒙版处处为 0 的 tile 上这个局部调整不执行：画笔只在笔画碰到的 tile 上跑，渐变只在渐变之内的 tile 上跑；
//    这些 tile 与整层渲染（那里跳不过）逐位相同；
// ⑤ 缓存：改数量 / 反相 / 组件的运算和不透明度 / 渐变的手柄 / 明亮度范围，带纹理的组件不重新 warp；结果 ≡ 冷渲染；
// ⑥ maskFoldGroups 的分组规则；MaskFoldItem.isZeroOn 是保守的（答「处处为 0」的矩形里渲染出来的蒙版确实全是 0）；
// ⑦ 明亮度范围自己定两端：蒙版对 Dart 里另算的参照；三档 ≡ 各自对应的那条自定义曲线；上端到 1 没有上限，
//    羽化是 0 时两端都算在内。
import 'dart:async';
import 'dart:io' show Platform;
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/geometry/geometry_chain.dart';
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/render/graph/intermediate_format.dart';
import 'package:e4pix/render/graph/shader_registry.dart';
import 'package:e4pix/render/graph/v2/doc_executor.dart';
import 'package:e4pix/render/graph/v2/doc_graph.dart';
import 'package:e4pix/render/graph/v2/doc_purposes.dart';
import 'package:e4pix/render/graph/v2/mask_fold.dart';
import 'package:e4pix/render/tiles/tile_cache.dart';
import 'package:e4pix/render/tiles/tile_id.dart';

import '../../helpers/doc_v2_samples.dart';
import '../../helpers/range_mask_reference.dart';
import '../../helpers/render_helpers.dart';

const int kW = 480, kH = 320;

Future<Uint8List> _bytes(ui.Image image) async {
  final bd = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
  return bd!.buffer.asUint8List();
}

/// 蒙版折叠的定义（mask_compose.frag 文件头）
double _fold(List<(MaskOp, double, double)> items, double amount, bool invert) {
  var c = 0.0;
  for (final (op, o, x0) in items) {
    final x = x0 * o;
    c = switch (op) {
      MaskOp.add => c + (1 - c) * x,
      MaskOp.subtract => c * (1 - x),
      MaskOp.intersect => c * (1 - o + x),
    };
  }
  if (invert) c = 1 - c;
  return (c * amount).clamp(0.0, 1.0);
}

// ── shader 的 float32 模拟（mask_compose.frag / local_apply.frag 的 linearMask、radialMask）──
// shader 里 highp float 是 32 位；这里每一步运算之后都舍入到 float32（Dart 的 double 算 24 位 × 24 位的乘积是精确的）。

final _f32Buf = Float32List(1);
double _f32(double x) {
  _f32Buf[0] = x;
  return _f32Buf[0];
}

/// linearMask 算出来的 t（smoothstep 之前；x = 0 ⇔ t ≤ 0）。[mode]：0 = 逐项乘、再加；1 = 乘加合成一个 fma；
/// 2 = 编译器把 dot(p − s, dir) 改写成 dot(p, dir) − dot(s, dir)
double _linearT(MaskFoldItem it, double px, double py, int mode) {
  final s0 = _f32(it.a.$1), s1 = _f32(it.a.$2), e0 = _f32(it.a.$3), e1 = _f32(it.a.$4);
  final d0 = _f32(e0 - s0), d1 = _f32(e1 - s1);
  final lenSq = mode == 1 ? _f32(d0 * d0 + _f32(d1 * d1)) : _f32(_f32(d0 * d0) + _f32(d1 * d1));
  if (lenSq < 1e-12) return 0;
  final double num;
  if (mode == 2) {
    num = _f32(_f32(_f32(px * d0) + _f32(py * d1)) - _f32(_f32(s0 * d0) + _f32(s1 * d1)));
  } else {
    final q0 = _f32(px - s0), q1 = _f32(py - s1);
    num = mode == 1 ? _f32(q0 * d0 + _f32(q1 * d1)) : _f32(_f32(q0 * d0) + _f32(q1 * d1));
  }
  return _f32(num / lenSq);
}

/// [rect] 离线性渐变 t = 0 那条线多远（像素；负 = 整个矩形在 t < 0 的一侧）。用 shader 的 float32 锚点和方向，
/// 算术是精确的（双精度）
double _linearMarginPx(MaskFoldItem it, ui.Rect rect) {
  final s0 = _f32(it.a.$1), s1 = _f32(it.a.$2);
  final d0 = _f32(_f32(it.a.$3) - s0), d1 = _f32(_f32(it.a.$4) - s1);
  final len = math.sqrt(d0 * d0 + d1 * d1);
  var worst = double.negativeInfinity;
  for (final (x, y) in [(rect.left, rect.top), (rect.right, rect.top), (rect.left, rect.bottom), (rect.right, rect.bottom)]) {
    worst = math.max(worst, ((x - s0) * d0 + (y - s1) * d1) / len);
  }
  return worst;
}

/// radialMask 的输出
double _radialX(MaskFoldItem it, double px, double py) {
  final lx0 = _f32(px - _f32(it.a.$1)), ly0 = _f32(py - _f32(it.a.$2));
  final bx = _f32(it.b.$1), by = _f32(it.b.$2);
  final lx = _f32(_f32(bx * lx0) - _f32(by * ly0)), ly = _f32(_f32(by * lx0) + _f32(bx * ly0));
  final rx = math.max(_f32(it.a.$3), _f32(1e-3)), ry = math.max(_f32(it.a.$4), _f32(1e-3));
  final d = _f32(_f32(_f32(lx * lx) / _f32(rx * rx)) + _f32(_f32(ly * ly) / _f32(ry * ry)));
  final feather = _f32(it.b.$3).clamp(0.0, 1.0);
  final double inside;
  if (feather < 1e-6) {
    inside = 1.0 < d ? 0 : 1; // step(d, 1.0)
  } else {
    final e0 = _f32(1 - feather);
    final t = _f32(_f32(d - e0) / _f32(1 - e0)).clamp(0.0, 1.0);
    inside = _f32(1 - _f32(_f32(t * t) * _f32(3 - _f32(2 * t))));
  }
  return it.b.$4 > 0.5 ? 1 - inside : inside;
}

/// 一张平的灰图
Future<ui.Image> _flatGray(int w, int h, int level) {
  final px = Uint8List(w * h * 4);
  for (var i = 0; i < px.length; i += 4) {
    px[i] = px[i + 1] = px[i + 2] = level;
    px[i + 3] = 255;
  }
  final c = Completer<ui.Image>();
  ui.decodeImageFromPixels(px, w, h, ui.PixelFormat.rgba8888, c.complete);
  return c.future;
}

/// 上面四分之一是一条灰阶（0–255 每一级都有），下面是随机颜色
Uint8List _rampAndColors(int w, int h) {
  final r = math.Random(11);
  final px = Uint8List(w * h * 4);
  for (var y = 0; y < h; y++) {
    for (var x = 0; x < w; x++) {
      final o = (y * w + x) * 4;
      final gray = x * 256 ~/ w;
      for (var c = 0; c < 3; c++) {
        px[o + c] = y < h ~/ 4 ? gray : r.nextInt(256);
      }
      px[o + 3] = 255;
    }
  }
  return px;
}

Future<ui.Image> _imageOf(Uint8List rgba, int w, int h) {
  final c = Completer<ui.Image>();
  ui.decodeImageFromPixels(rgba, w, h, ui.PixelFormat.rgba8888, c.complete);
  return c.future;
}

void main() {
  late ShaderRegistry shaders;
  late ui.Image image;
  late CanonicalSource source;
  final info = sourceOf(kW, kH);
  const cx = kW / 2, cy = kH / 2;

  setUpAll(() async {
    shaders = await loadShaderRegistry();
    image = await photoLikeSource(kW, kH);
    source = CanonicalSource(image, info);
  });
  tearDownAll(() => image.dispose());
  tearDown(() {
    TileLayer.debugTileEdge = null;
    TileLayer.debugSingleTileMaxEdge = null;
  });

  EditDocument docOf(List<LocalAdjustment> locals, {DevelopParams develop = const DevelopParams(exposure: 0.2)}) =>
      EditDocument(source: info, develop: develop, locals: locals);

  DocRenderRequest request(EditDocument doc, {NodeId? mask, CanonicalSource? on}) => DocRenderRequest(
    document: doc,
    purpose: mask == null ? DocPurpose.viewport : DocPurpose.maskView,
    maskLocal: mask,
    source: on ?? source,
    outputLod: 0,
  );

  Future<Uint8List> render(EditDocument doc, {NodeId? mask, DocRenderExecutor? executor, CanonicalSource? on}) async {
    final r = await (executor ?? DocRenderExecutor(shaders)).render(request(doc, mask: mask, on: on));
    try {
      return await _bytes(r.image);
    } finally {
      r.dispose();
    }
  }

  Future<Map<TileId, Uint8List>> tiles(DocRenderExecutor ex, EditDocument doc, {NodeId? mask, CanonicalSource? on}) async {
    final layer = DocRenderExecutor.outputLayer(doc, DocPurpose.viewport, 0);
    final images = <TileId, ui.Image>{};
    try {
      await ex.renderTiles(request(doc, mask: mask, on: on), layer.tiles, (id, img) => images[id] = img);
      return {for (final e in images.entries) e.key: await _bytes(e.value)};
    } finally {
      for (final img in images.values) {
        img.dispose();
      }
    }
  }

  /// tile 与整层渲染 [whole] 不同的像素数
  int differing(Uint8List whole, TileLayer layer, Map<TileId, Uint8List> t) {
    var n = 0;
    for (final e in t.entries) {
      final r = layer.rectOf(e.key);
      for (var y = 0; y < r.height; y++) {
        for (var x = 0; x < r.width; x++) {
          final a = ((r.top + y) * kW + r.left + x) * 4, b = (y * r.width + x) * 4;
          for (var c = 0; c < 4; c++) {
            if (whole[a + c] != e.value[b + c]) {
              n++;
              break;
            }
          }
        }
      }
    }
    return n;
  }

  BrushComponent brush(String id, List<Vec2> pts, {MaskOp op = MaskOp.add, double opacity = 1, double radius = 40}) =>
      BrushComponent(
        id: NodeId(id),
        op: op,
        opacity: opacity,
        strokes: [strokeOf('s_$id', pts, radius: radius, hardness: 0.4)],
      );
  LinearGradientComponent linear(String id, Vec2 s, Vec2 e, {MaskOp op = MaskOp.add, double opacity = 1}) =>
      LinearGradientComponent(id: NodeId(id), op: op, opacity: opacity, start: s, end: e);
  RadialGradientComponent radial(
    String id,
    Vec2 c,
    double rx,
    double ry, {
    MaskOp op = MaskOp.add,
    double opacity = 1,
    double rotation = 0,
    double feather = 0.5,
    bool inverted = false,
  }) => RadialGradientComponent(
    id: NodeId(id),
    op: op,
    opacity: opacity,
    center: c,
    rx: rx,
    ry: ry,
    rotation: rotation,
    feather: feather,
    inverted: inverted,
  );

  group('① pass 数', () {
    Future<int> passes(EditDocument doc) async {
      final before = debugPassCount;
      (await DocRenderExecutor(shaders).render(request(doc))).dispose();
      return debugPassCount - before;
    }

    test('三个渐变局部调整：12 个节点，warp + 调色 + 3 个 local_apply = 5 个 pass（以前 8 个）', () async {
      final doc = docOf([
        localOf('l1', [linear('c1', const Vec2(cx, 40), const Vec2(cx, 200))], {'exposure': 0.5}),
        localOf('l2', [radial('c2', const Vec2(cx, cy), 120, 80)], {'saturation': 30}),
        localOf('l3', [linear('c3', const Vec2(40, cy), const Vec2(300, cy)), radial('c4', const Vec2(100, 100), 90, 90, op: MaskOp.subtract)], {
          'exposure': -0.4,
        }),
      ]);
      final kinds = [for (final n in DocGraphBuilder.build(doc).nodes) n.kind];
      expect(kinds.length, 13, reason: '源图、warp、调色 + 三个局部调整（解析蒙版 ×4、组合 ×3、应用 ×3）');
      expect(kinds.where((k) => k == DocNodeKind.maskCompose).length, 3);
      expect(await passes(doc), 5);
    });

    test('画笔 ∩ 明亮度范围（减淡 / 加深的结构）：笔画的光栅化 + 覆盖率 warp + 1 个 local_apply', () async {
      final only = docOf([
        localOf('l1', [brush('c1', const [Vec2(100, 100), Vec2(380, 220)])], {'exposure': 0.5}),
      ]);
      final withRange = docOf([
        localOf('l1', [
          brush('c1', const [Vec2(100, 100), Vec2(380, 220)]),
          const LuminanceRangeComponent(id: NodeId('c2'), op: MaskOp.intersect, curve: LumPresetCurve(LumPreset.shadows)),
        ], {'exposure': 0.5}),
      ]);
      // 明亮度范围不多出 pass（以前是 range + 多一次组合）
      expect(await passes(withRange), await passes(only));
      final none = docOf(const []);
      // 画笔的局部调整比没有局部调整多：笔画的光栅化（≥ 1）+ 覆盖率 warp + local_apply
      expect(await passes(only) - await passes(none), greaterThanOrEqualTo(3));
    });
  });

  group('② 折叠 ≡ 逐个组件的定义', () {
    // 每个组件：怎么造（运算、不透明度可变）
    final makers = <MaskComponent Function(MaskOp op, double opacity)>[
      (op, o) => brush('b1', const [Vec2(60, 80), Vec2(300, 120), Vec2(420, 260)], op: op, opacity: o, radius: 55),
      (op, o) => linear('g1', const Vec2(cx, 30), const Vec2(cx + 60, 250), op: op, opacity: o),
      (op, o) => radial('r1', const Vec2(cx + 40, cy), 150, 90, op: op, opacity: o, rotation: 0.5, feather: 0.7),
      (op, o) => LuminanceRangeComponent(id: const NodeId('lum'), op: op, opacity: o, curve: const LumPresetCurve(LumPreset.midtones)),
      (op, o) => halfRaster('ras', info).copyWith(op: op, opacity: o),
      (op, o) => radial('r2', const Vec2(120, 220), 100, 100, op: op, opacity: o, inverted: true, feather: 0.3),
    ];
    // (运算, 不透明度) 的几种搭配
    const recipes = <String, List<(MaskOp, double)>>{
      '加 减 交': [(MaskOp.add, 1), (MaskOp.subtract, 0.6), (MaskOp.intersect, 0.8), (MaskOp.add, 0.5), (MaskOp.subtract, 1), (MaskOp.intersect, 0.4)],
      '全加': [(MaskOp.add, 0.7), (MaskOp.add, 0.5), (MaskOp.add, 1), (MaskOp.add, 0.3), (MaskOp.add, 0.9), (MaskOp.add, 0.2)],
      '先加后交': [(MaskOp.add, 1), (MaskOp.intersect, 1), (MaskOp.intersect, 1), (MaskOp.intersect, 0.5), (MaskOp.subtract, 0.5), (MaskOp.add, 0.25)],
    };

    for (final e in recipes.entries) {
      for (final (amount, invert) in const [(1.0, false), (0.6, true)]) {
        test('${e.key}，数量 $amount${invert ? '，反相' : ''}', () async {
          const develop = DevelopParams(exposure: 0.3, contrast: 10);
          // 每个组件单独的覆盖率（单个组件、相加、不透明度 1、数量 1 的蒙版就是它的 x）
          final xs = <Uint8List>[];
          for (final m in makers) {
            final single = docOf([localOf('l_single', [m(MaskOp.add, 1)], {'exposure': 0.5})], develop: develop);
            xs.add(await render(single, mask: const NodeId('l_single')));
          }
          final local = localOf(
            'l_all',
            [for (var i = 0; i < makers.length; i++) makers[i](e.value[i].$1, e.value[i].$2)],
            {'exposure': 0.9},
            amount: amount,
            invert: invert,
          );
          final doc = docOf([local], develop: develop);
          final shown = await render(doc, mask: local.id);
          var worst = 0.0, nonTrivial = 0;
          for (var i = 0; i < kW * kH; i++) {
            final want = 255 * _fold([
              for (var k = 0; k < makers.length; k++) (e.value[k].$1, e.value[k].$2, xs[k][i * 4 + 3] / 255),
            ], amount, invert);
            final got = shown[i * 4 + 3];
            worst = math.max(worst, (got - want).abs());
            if (got > 8 && got < 247) nonTrivial++;
          }
          expect(nonTrivial, greaterThan(kW * kH ~/ 10), reason: '用例要有足够多的过渡像素');
          // 单独渲染的 x 是 8 位的（每个 ±0.5 级），折叠里渐变 / 明亮度范围是浮点的：差在 2 级以内
          expect(worst, lessThanOrEqualTo(2.0), reason: '蒙版与按定义折叠最多差 $worst 级');

          // 效果里用的覆盖率 = 蒙版显示：out = base + (all − base)·c
          final base = await render(docOf(const [], develop: develop));
          final out = await render(doc);
          final all = await render(
            docOf([
              localOf('l_all', [linear('c_all', const Vec2(0, -2000), const Vec2(0, -1000))], {'exposure': 0.9}),
            ], develop: develop),
          );
          var worstC = 0.0, n = 0;
          for (var i = 0; i < kW * kH; i++) {
            var best = 0, ch = 0;
            for (var k = 0; k < 3; k++) {
              final d = (all[i * 4 + k] - base[i * 4 + k]).abs();
              if (d > best) {
                best = d;
                ch = k;
              }
            }
            if (best < 40) continue;
            final implied = (out[i * 4 + ch] - base[i * 4 + ch]) / (all[i * 4 + ch] - base[i * 4 + ch]);
            worstC = math.max(worstC, (implied - shown[i * 4 + 3] / 255).abs());
            n++;
          }
          expect(n, greaterThan(kW * kH ~/ 3));
          expect(worstC, lessThanOrEqualTo(0.04), reason: '效果里的覆盖率与蒙版显示最多差 $worstC');
        });
      }
    }
  });

  group('③ 组件多到一个 pass 放不下', () {
    // 5 个画笔（超过 3 张纹理）+ 6 个渐变（超过 8 项）
    List<MaskComponent Function(MaskOp, double)> makers() => [
      for (var i = 0; i < 5; i++)
        (op, o) => brush('b$i', [Vec2(40.0 + 80 * i, 60), Vec2(90.0 + 80 * i, 260)], op: op, opacity: o, radius: 30),
      for (var i = 0; i < 6; i++)
        (op, o) => radial('r$i', Vec2(60.0 + 70 * i, 100.0 + 20 * i), 70, 50, op: op, opacity: o, feather: 0.6),
    ];
    final ops = [
      for (var i = 0; i < 11; i++) (const [MaskOp.add, MaskOp.add, MaskOp.subtract, MaskOp.intersect][i % 4], 0.5 + 0.05 * i),
    ];
    LocalAdjustment big() => localOf('l_big', [
      for (final (i, m) in makers().indexed) m(i == 0 ? MaskOp.add : ops[i].$1, ops[i].$2),
    ], {'exposure': 0.8}, amount: 0.9);

    test('分组：11 个组件 → 3 组；蒙版与按定义折叠一致', () async {
      final local = big();
      final groups = maskFoldGroups(local.components);
      expect(
        groups.map((g) => g.length).toList(),
        [3, 7, 1],
        reason: '3 个画笔（纹理满了）；中间结果 + 2 个画笔 + 5 个渐变（8 项满了）；中间结果 + 最后一个渐变',
      );
      final xs = <Uint8List>[];
      for (final m in makers()) {
        xs.add(await render(docOf([localOf('l_s', [m(MaskOp.add, 1)], {'exposure': 0.5})]), mask: const NodeId('l_s')));
      }
      final doc = docOf([local]);
      final before = debugPassCount;
      final shown = await render(doc, mask: local.id);
      // warp（图像，蒙版显示时也画）+ 5 次笔画的光栅化 + 5 次覆盖率 warp + 3 组折叠；笔画的光栅化每个组件至少 1 个 pass
      expect(debugPassCount - before, greaterThanOrEqualTo(1 + 5 + 5 + 3));
      var worst = 0.0;
      for (var i = 0; i < kW * kH; i++) {
        final want = 255 * _fold([
          for (var k = 0; k < xs.length; k++) (k == 0 ? MaskOp.add : ops[k].$1, ops[k].$2, xs[k][i * 4 + 3] / 255),
        ], 0.9, false);
        worst = math.max(worst, (shown[i * 4 + 3] - want).abs());
      }
      // 两张中间结果各量化一次
      expect(worst, lessThanOrEqualTo(3.0), reason: '蒙版与按定义折叠最多差 $worst 级');
    });

    test('tile ≡ 整图（效果和蒙版显示）', () async {
      TileLayer.debugTileEdge = 96;
      TileLayer.debugSingleTileMaxEdge = 96;
      final local = big();
      final doc = docOf([local]);
      final layer = DocRenderExecutor.outputLayer(doc, DocPurpose.viewport, 0);
      expect(differing(await render(doc), layer, await tiles(DocRenderExecutor(shaders), doc)), 0);
      expect(differing(await render(doc, mask: local.id), layer, await tiles(DocRenderExecutor(shaders), doc, mask: local.id)), 0);
    });
  });

  group('④ 蒙版处处为 0 的 tile 上不执行', () {
    setUp(() {
      TileLayer.debugTileEdge = 80;
      TileLayer.debugSingleTileMaxEdge = 80;
    });

    Future<void> check(String what, LocalAdjustment local, {required int atMost, int atLeast = 1}) async {
      final doc = docOf([local]);
      final layer = DocRenderExecutor.outputLayer(doc, DocPurpose.viewport, 0);
      final n = layer.tiles.length;
      expect(n, 24);
      final ex = DocRenderExecutor(shaders);
      final t = await tiles(ex, doc);
      final ran = ex.debugRunsOf(DocNodeKind.localApply);
      expect(ran, inInclusiveRange(atLeast, atMost), reason: '$what：$n 个 tile 里 $ran 个跑了 local_apply');
      // 整层渲染跳不过（整层上蒙版不是处处为 0）：跳过的 tile 与它逐位相同
      final whole = DocRenderExecutor(shaders);
      final w = await render(doc, executor: whole);
      expect(whole.debugRunsOf(DocNodeKind.localApply), 1);
      expect(differing(w, layer, t), 0, reason: what);
      // 确实有效果
      final plain = await render(docOf(const []));
      var changed = 0;
      for (var i = 0; i < w.length; i++) {
        if (w[i] != plain[i]) changed++;
      }
      expect(changed, greaterThan(500), reason: '$what：局部调整应当改动了画面');
    }

    test('画笔：只在笔画碰到的 tile 上（左上角的一小笔）', () async {
      await check(
        '画笔',
        localOf('l', [brush('c', const [Vec2(50, 50), Vec2(90, 70)], radius: 25)], {'exposure': 0.8}),
        atMost: 6,
      );
    });
    test('线性渐变：起点一侧的 tile 不跑', () async {
      await check(
        '线性渐变',
        localOf('l', [linear('c', const Vec2(300, cy), const Vec2(420, cy))], {'exposure': 0.8}),
        // 渐变从 x = 300 开始：左边三列（x < 240）处处为 0
        atMost: 12,
        atLeast: 8,
      );
    });
    test('径向渐变：椭圆之外的 tile 不跑', () async {
      await check(
        '径向渐变',
        localOf('l', [radial('c', const Vec2(120, 100), 60, 40, rotation: 0.3)], {'exposure': 0.8}),
        atMost: 9,
      );
    });
    test('相减、相交不会把 0 变成非 0；反相、栅格、明亮度范围不跳过', () async {
      await check(
        '画笔 − 渐变 ∩ 范围',
        localOf('l', [
          brush('c', const [Vec2(50, 50), Vec2(90, 70)], radius: 25),
          linear('g', const Vec2(0, 0), const Vec2(kW * 1.0, 0), op: MaskOp.subtract, opacity: 0.5),
          const LuminanceRangeComponent(id: NodeId('lum'), op: MaskOp.intersect, curve: LumPresetCurve(LumPreset.midtones)),
        ], {'exposure': 0.8}),
        atMost: 6,
      );
      await check(
        '反相的画笔',
        localOf('l', [brush('c', const [Vec2(50, 50), Vec2(90, 70)], radius: 25)], {'exposure': 0.8}, invert: true),
        atLeast: 24,
        atMost: 24,
      );
      await check(
        '栅格',
        localOf('l', [halfRaster('c', info)], {'exposure': 0.8}),
        atLeast: 24,
        atMost: 24,
      );
    });
  });

  test('⑤ 缓存：改数量 / 反相 / 运算 / 不透明度 / 渐变 / 明亮度范围，带纹理的组件不重新 warp；结果 ≡ 冷渲染', () async {
    TileLayer.debugTileEdge = 96;
    TileLayer.debugSingleTileMaxEdge = 96;
    final cache = TileCache(availableMemory: () => null);
    addTearDown(cache.clear);
    final ex = DocRenderExecutor(shaders, cache: cache);

    LocalAdjustment make({
      double amount = 1,
      bool invert = false,
      MaskOp brushOp = MaskOp.add,
      double brushOpacity = 1,
      Vec2 end = const Vec2(cx, 260),
      LumPreset preset = LumPreset.midtones,
      MaskOp rasterOp = MaskOp.add,
      double rasterOpacity = 0.5,
    }) => localOf(
      'l',
      [
        brush('b', const [Vec2(60, 80), Vec2(300, 160), Vec2(420, 260)], op: brushOp, opacity: brushOpacity, radius: 70),
        halfRaster('ras', info).copyWith(op: rasterOp, opacity: rasterOpacity),
        linear('g', const Vec2(cx, 20), end, op: MaskOp.subtract, opacity: 0.7),
        LuminanceRangeComponent(id: const NodeId('lum'), op: MaskOp.intersect, curve: LumPresetCurve(preset)),
      ],
      {'exposure': 0.8},
      amount: amount,
      invert: invert,
    );

    Future<int> step(String what, LocalAdjustment local) async {
      final doc = docOf([local]);
      final layer = DocRenderExecutor.outputLayer(doc, DocPurpose.viewport, 0);
      final w0 = ex.debugRunsOf(DocNodeKind.coverageWarp), s0 = ex.debugStrokesDrawn;
      final t = await tiles(ex, doc);
      expect(differing(await render(doc), layer, t), 0, reason: what);
      expect(ex.debugStrokesDrawn - s0, what == '冷' ? greaterThan(0) : 0, reason: '$what：笔画不重画');
      return ex.debugRunsOf(DocNodeKind.coverageWarp) - w0;
    }

    final n = DocRenderExecutor.outputLayer(docOf(const []), DocPurpose.viewport, 0).tiles.length;
    expect(await step('冷', make()), 2 * n, reason: '画笔 + 栅格，每个 tile 各 warp 一次');
    expect(await step('数量', make(amount: 0.5)), 0);
    expect(await step('反相', make(invert: true)), 0);
    expect(await step('画笔的运算和不透明度', make(brushOp: MaskOp.intersect, brushOpacity: 0.6)), 0);
    // 栅格组件（主体 / 智能选区）也一样：它 warp 到输出空间的覆盖率只由资产和 frame 决定（第 14 项 g：
    // 原来键里是整个组件的指纹，改运算、不透明度让每个 tile 重新 warp 一次）
    expect(await step('栅格的运算和不透明度', make(rasterOp: MaskOp.subtract, rasterOpacity: 0.8)), 0);
    expect(await step('渐变的手柄', make(end: const Vec2(cx + 80, 200))), 0);
    expect(await step('明亮度范围', make(preset: LumPreset.highlights)), 0);
    expect(await step('改回来', make()), 0);
  });

  group('⑥ 分组规则和「处处为 0」的判断', () {
    test('maskFoldGroups', () {
      MaskComponent b(int i) => BrushComponent(id: NodeId('b$i'), strokes: const []);
      MaskComponent g(int i) => LinearGradientComponent(id: NodeId('g$i'), start: const Vec2(0, 0), end: const Vec2(1, 1));
      List<int> sizes(List<MaskComponent> c) => [for (final x in maskFoldGroups(c)) x.length];
      expect(sizes([b(0)]), [1]);
      expect(sizes([b(0), b(1), b(2)]), [3]);
      expect(sizes([b(0), b(1), b(2), b(3)]), [3, 1], reason: '第四张纹理放不下');
      expect(sizes([for (var i = 0; i < 8; i++) g(i)]), [8]);
      expect(sizes([for (var i = 0; i < 9; i++) g(i)]), [8, 1]);
      expect(sizes([for (var i = 0; i < 16; i++) g(i)]), [8, 7, 1], reason: '第二组起中间结果占一项');
      expect(sizes([b(0), b(1), b(2), g(0), b(3), b(4), b(5)]), [4, 2, 1], reason: '第二组起中间结果占一张纹理');
      // 顺序不变
      final c = [b(0), g(0), b(1), b(2), b(3), g(1)];
      expect([for (final x in maskFoldGroups(c)) ...x], c);
    });

    test('isZeroOn 是保守的：答「处处为 0」的矩形里渲染出来的蒙版全是 0', () async {
      final rnd = math.Random(9);
      var zeroRects = 0, checked = 0;
      for (var trial = 0; trial < 24; trial++) {
        final MaskComponent comp;
        if (trial.isEven) {
          final s = Vec2(rnd.nextDouble() * kW, rnd.nextDouble() * kH);
          final a = rnd.nextDouble() * 2 * math.pi, len = 20 + rnd.nextDouble() * 200;
          comp = linear('c', s, Vec2(s.x + len * math.cos(a), s.y + len * math.sin(a)));
        } else {
          comp = radial(
            'c',
            Vec2(rnd.nextDouble() * kW, rnd.nextDouble() * kH),
            10 + rnd.nextDouble() * 150,
            10 + rnd.nextDouble() * 100,
            rotation: rnd.nextDouble() * math.pi,
            feather: rnd.nextDouble(),
          );
        }
        final doc = docOf([localOf('l', [comp], {'exposure': 0.5})]);
        final mask = await render(doc, mask: const NodeId('l'));
        final item = MaskFoldItem.gradient(comp, doc.chain);
        for (var k = 0; k < 40; k++) {
          final x0 = rnd.nextInt(kW - 8), y0 = rnd.nextInt(kH - 8);
          final w = 8 + rnd.nextInt(math.min(120, kW - x0 - 7)), h = 8 + rnd.nextInt(math.min(120, kH - y0 - 7));
          checked++;
          if (!item.isZeroOn(ui.Rect.fromLTWH(x0.toDouble(), y0.toDouble(), w.toDouble(), h.toDouble()))) continue;
          zeroRects++;
          for (var y = y0; y < y0 + h; y++) {
            for (var x = x0; x < x0 + w; x++) {
              if (mask[(y * kW + x) * 4 + 3] != 0) {
                fail('第 $trial 个组件（${comp.runtimeType}）：矩形 ($x0, $y0, $w×$h) 判成处处为 0，($x, $y) 却是 ${mask[(y * kW + x) * 4 + 3]}');
              }
            }
          }
        }
      }
      expect(zeroRects, greaterThan(checked ~/ 10), reason: '判成 0 的矩形太少，量不到东西（$zeroRects / $checked）');
    });

    // ── 大图上很短的渐变（阶段 6 审查的收尾，第 3 项）──
    //
    // shader 里的 highp float 是 32 位：线性渐变的锚点和方向 dir = e − s 都是 float32。6000 px 宽的图上坐标的
    // 一个 ulp 是 0.0005 px，2 px 长的渐变方向因此差万分之二点五弧度，t = 0 那条线在离起点 4000 px 处偏 1 px。
    // 按双精度的锚点判断「处处为 0」（原来的余量是 t 上的 1e-3，2 px 长的渐变上只有 0.002 px）在那里会判错：
    // 这个 tile 被跳过，整层渲染、导出的块在同一批像素上却有效果（渐变的硬边在 tile 的边界上断开）。

    test('线性渐变：对 float32 的 shader 也保守（6000×4000、9504×6336，长 0.5–14 px，离起点上千像素的 tile）', () {
      final rnd = math.Random(11);
      var zero = 0, clear = 0;
      for (final (w, h) in const [(6000, 4000), (9504, 6336)]) {
        for (final len in const [0.5, 1.0, 2.04, 6.0, 14.0]) {
          for (var trial = 0; trial < 300; trial++) {
            // 起点随机；找一个离它 1000 px 以上的 512 网格的角，让 t = 0 那条线从角外 delta 像素处经过
            final sx = rnd.nextDouble() * w, sy = rnd.nextDouble() * h;
            final cx = (rnd.nextInt(w ~/ 512) + 1) * 512.0, cy = (rnd.nextInt(h ~/ 512) + 1) * 512.0;
            final dist = math.sqrt((cx - sx) * (cx - sx) + (cy - sy) * (cy - sy));
            if (dist < 1000) continue;
            final ux = (cx - sx) / dist, uy = (cy - sy) / dist;
            final delta = rnd.nextDouble() * 1.5;
            final phi = (rnd.nextBool() ? 1 : -1) * (math.pi / 2 + math.asin(delta / dist));
            final nx = ux * math.cos(phi) - uy * math.sin(phi), ny = ux * math.sin(phi) + uy * math.cos(phi);
            final it = MaskFoldItem.analytic(
              MaskOp.add,
              1,
              MaskFoldItem.kLinear,
              (sx, sy, sx + len * nx, sy + len * ny),
            );
            for (final (l, t) in [(cx - 512, cy - 512), (cx, cy - 512), (cx - 512, cy), (cx, cy)]) {
              if (l < 0 || t < 0 || l >= w || t >= h) continue;
              final r = math.min(w.toDouble(), l + 512), b = math.min(h.toDouble(), t + 512);
              final rect = ui.Rect.fromLTRB(l, t, r, b);
              final isZero = it.isZeroOn(rect);
              // 不该过度保守：离 t = 0 那条线（shader 的 float32 锚点定的那一条）半个像素以上的矩形仍然判成 0
              if (_linearMarginPx(it, rect) <= -0.5) {
                clear++;
                expect(isZero, isTrue, reason: '$w×$h 长 $len：$rect 离渐变的起始线半个像素以上，应当判成处处为 0');
              }
              if (!isZero) continue;
              zero++;
              // t 对位置是仿射的：最大值在矩形的边上。沿边扫一圈像素，三种求 dot 的方式都要 ≤ 0
              void check(int x, int y) {
                for (var mode = 0; mode < 3; mode++) {
                  final tt = _linearT(it, x + 0.5, y + 0.5, mode);
                  if (tt > 0) {
                    fail(
                      '$w×$h，起点 ($sx, $sy)，长 $len：$rect 判成处处为 0，float32 的 shader（求 dot 的方式 $mode）'
                      '在像素 ($x, $y) 上 t = $tt',
                    );
                  }
                }
              }

              for (var x = l.toInt(); x < r.toInt(); x++) {
                check(x, t.toInt());
                check(x, b.toInt() - 1);
              }
              for (var y = t.toInt(); y < b.toInt(); y++) {
                check(l.toInt(), y);
                check(r.toInt() - 1, y);
              }
            }
          }
        }
      }
      expect(zero, greaterThan(1500), reason: '判成 0 的矩形太少，量不到东西');
      expect(clear, greaterThan(1000));
    });

    test('线性渐变：两个手柄几乎重合（双精度下相距不到 1e-6，float32 下却隔着一个 ulp）', () {
      // 4735.25 可以用 float32 精确表示，下一个 float32 是它 + 2⁻¹¹。起点在两者的中点下面一点、终点在上面一点：
      // 双精度下 ‖e − s‖ = 2e-7（原来按它判成「重合，处处为 0」），shader 里 s、e 却是相邻的两个 float32，
      // dir = (2⁻¹¹, 0)，‖dir‖² = 2.4e-7 ≥ 1e-12：是一条硬边，起点右边处处为 1
      const lo = 4735.25, ulp = 1 / 2048;
      const it = MaskFoldItem.analytic(
        MaskOp.add,
        1,
        MaskFoldItem.kLinear,
        (lo + ulp / 2 - 1e-7, 1670.5, lo + ulp / 2 + 1e-7, 1670.5),
      );
      expect(_f32(it.a.$1), lo);
      expect(_f32(it.a.$3), lo + ulp);
      expect(_linearT(it, 5000.5, 100.5, 0), greaterThan(1), reason: 'shader 在起点右边是 1');
      expect(it.isZeroOn(const ui.Rect.fromLTRB(4864, 0, 5376, 512)), isFalse);
      expect(it.isZeroOn(const ui.Rect.fromLTRB(4608, 1536, 5120, 2048)), isFalse, reason: '硬边穿过这个矩形');
      expect(it.isZeroOn(const ui.Rect.fromLTRB(1024, 0, 1536, 512)), isTrue, reason: '起点左边是 0');

      // 真的重合、或者 float32 下是同一个数：shader 里 ‖dir‖² = 0 → 0，处处为 0
      for (final a in [(lo, 1670.5, lo, 1670.5), (lo + 1e-5, 1670.5, lo + 2e-5, 1670.5)]) {
        final same = MaskFoldItem.analytic(MaskOp.add, 1, MaskFoldItem.kLinear, a);
        for (final rect in const [ui.Rect.fromLTRB(4608, 1536, 5120, 2048), ui.Rect.fromLTRB(0, 0, 6000, 4000)]) {
          expect(same.isZeroOn(rect), isTrue);
        }
        expect(_linearT(same, 5000.5, 100.5, 0), 0);
        expect(_linearT(same, 100.5, 3000.5, 0), 0);
      }
    });

    test('径向渐变：对 float32 的 shader 也保守（大图，半径 0.5–5000 px，各种角度和羽化）', () {
      final rnd = math.Random(12);
      var zero = 0;
      for (final (w, h) in const [(6000, 4000), (9504, 6336)]) {
        for (var trial = 0; trial < 400; trial++) {
          final rx = 0.5 * math.pow(10000, rnd.nextDouble()), ry = 0.5 * math.pow(10000, rnd.nextDouble());
          final cx = rnd.nextDouble() * w, cy = rnd.nextDouble() * h;
          final theta = rnd.nextDouble() * math.pi;
          final feather = trial % 5 == 0 ? 0.0 : rnd.nextDouble();
          final it = MaskFoldItem.analytic(
            MaskOp.add,
            1,
            MaskFoldItem.kRadial,
            (cx, cy, rx.toDouble(), ry.toDouble()),
            (math.cos(-theta), math.sin(-theta), feather, 0),
          );
          // 椭圆的四侧各找「刚好判成处处为 0」的那个 512 的矩形（一个像素一个像素往外挪），看它朝着椭圆的那条边
          for (final (dx, dy) in const [(1, 0), (-1, 0), (0, 1), (0, -1)]) {
            for (var step = 0; step < 12000; step++) {
              final ox = cx.floor() + dx * step - (dx < 0 ? 512 : 0) - (dx == 0 ? 256 : 0);
              final oy = cy.floor() + dy * step - (dy < 0 ? 512 : 0) - (dy == 0 ? 256 : 0);
              final rect = ui.Rect.fromLTWH(ox.toDouble(), oy.toDouble(), 512, 512);
              if (!it.isZeroOn(rect)) continue;
              zero++;
              for (var k = 0; k < 512; k++) {
                // 朝着椭圆的那条边上的像素
                final x = dx == 0 ? ox + k : (dx > 0 ? ox : ox + 511);
                final y = dy == 0 ? oy + k : (dy > 0 ? oy : oy + 511);
                final v = _radialX(it, x + 0.5, y + 0.5);
                if (v != 0) {
                  fail(
                    '$w×$h，中心 ($cx, $cy)，半径 $rx × $ry，角度 $theta，羽化 $feather：$rect 判成处处为 0，'
                    'float32 的 shader 在像素 ($x, $y) 上是 $v',
                  );
                }
              }
              break;
            }
          }
        }
      }
      expect(zero, greaterThan(2000), reason: '判成 0 的矩形太少，量不到东西');
    });

    group('渲染出来的结果：判成 0 而跳过的 tile ≡ 不跳过的渲染 ≡ 导出的块', () {
      // (层宽, 层高, 起点, 终点, tile 的左上角)。原来的判断（双精度的锚点）说这个 tile 处处为 0，float32 的 shader
      // 在里面却不是 0。第一条是审查给的例子，其余的是按同样的办法搜出来的（长 0.5 / 1 / 2.04 / 6 px）；
      // 14 px 长的渐变上判错的像素蒙版值不到 0.003，改不动 8 位的输出，只在上面的 float32 模拟里查
      const cases = <(int, int, Vec2, Vec2, int, int)>[
        (6000, 4000, Vec2(4735.461680738423, 1670.903221350032), Vec2(4735.396701115979, 1672.937882573971), 512, 1024),
        (6000, 4000, Vec2(5059.9675566766155, 930.5684454937016), Vec2(5060.026583309281, 930.0719418616542), 1024, 512),
        (6000, 4000, Vec2(5131.89579337069, 1145.2306267845959), Vec2(5131.510902147639, 1144.307664842575), 512, 3072),
        (6000, 4000, Vec2(5610.386993165366, 3184.5567808746255), Vec2(5610.342011834731, 3186.5962849025436), 512, 2560),
        (9504, 6336, Vec2(6546.372416712641, 1075.6936122016473), Vec2(6546.253014021367, 1075.208078477467), 512, 2560),
        (9504, 6336, Vec2(8437.46644098671, 3046.656023968327), Vec2(8437.70142351819, 3047.6280235618965), 3584, 3584),
        (9504, 6336, Vec2(8765.494088448877, 4186.593898019158), Vec2(8765.375412335781, 4184.557352910357), 1536, 4608),
        (9504, 6336, Vec2(8622.004451758497, 1688.5516855099063), Vec2(8621.670375309124, 1690.5641449320995), 1536, 0),
        (9504, 6336, Vec2(8567.730002025246, 2766.9174516807866), Vec2(8567.037511408862, 2760.9575475921106), 1536, 3584),
        (9504, 6336, Vec2(8691.083605220765, 2676.737241955849), Vec2(8690.985803295536, 2682.7364448015132), 1536, 2048),
      ];

      /// 一个矩形的渲染结果里裁出 [inner]
      Uint8List crop(Uint8List bytes, TileRect outer, TileRect inner) {
        final out = Uint8List(inner.width * inner.height * 4);
        for (var y = 0; y < inner.height; y++) {
          final from = ((inner.top - outer.top + y) * outer.width + inner.left - outer.left) * 4;
          out.setRange(y * inner.width * 4, (y + 1) * inner.width * 4, bytes, from);
        }
        return out;
      }

      Future<Uint8List> region(DocRenderExecutor ex, DocRenderRequest req, TileRect rect) async {
        late Uint8List bytes;
        await ex.renderRegions(req, [
          [rect],
        ], (_, image) async => bytes = await _bytes(image));
        return bytes;
      }

      int differ(Uint8List a, Uint8List b) {
        expect(a.length, b.length);
        var n = 0;
        for (var i = 0; i < a.length; i += 4) {
          if (a[i] != b[i] || a[i + 1] != b[i + 1] || a[i + 2] != b[i + 2] || a[i + 3] != b[i + 3]) n++;
        }
        return n;
      }

      for (final (i, (w, h, s, e, left, top)) in cases.indexed) {
        final len = math.sqrt((e.x - s.x) * (e.x - s.x) + (e.y - s.y) * (e.y - s.y));
        test('$w×$h，长 ${len.toStringAsFixed(2)} px，tile ($left, $top)', () async {
          // 平的灰（128）：没有效果的像素就是 128。源图给金字塔的第 3 层（没有全尺寸的像素时放大它，仍然是平的）
          final big = sourceOf(w, h);
          final flat = await _flatGray((w + 7) ~/ 8, (h + 7) ~/ 8, 128);
          addTearDown(flat.dispose);
          final comp = linear('c', s, e);
          final doc = EditDocument(source: big, locals: [localOf('l', [comp], {'exposure': 2})]);
          DocRenderRequest req(DocPurpose purpose, {NodeId? mask}) => DocRenderRequest(
            document: doc,
            purpose: purpose,
            maskLocal: mask,
            source: CanonicalSource(flat, big),
            // 导出的 LOD 由用途定（全尺寸）
            outputLod: purpose == DocPurpose.export ? null : 0,
          );
          final layer = DocRenderExecutor.outputLayer(doc, DocPurpose.viewport, 0);
          final id = layer.tiles.firstWhere((t) => layer.rectOf(t).left == left && layer.rectOf(t).top == top);
          final rect = layer.rectOf(id);

          // 参照：tile 外扩 64 px 的矩形。t = 0 那条线就在 tile 的角外不到 1 px，这个矩形一定跨过它，local_apply 会跑
          final wide = rect.inflate(64).intersect(layer.bounds);
          expect(MaskFoldItem.gradient(comp, doc.chain).isZeroOn(wide.toRect()), isFalse);
          final refEx = DocRenderExecutor(shaders);
          final ref = crop(await region(refEx, req(DocPurpose.viewport), wide), wide, rect);
          expect(refEx.debugRunsOf(DocNodeKind.localApply), 1);
          var changed = 0;
          for (var p = 0; p < ref.length; p += 4) {
            if (ref[p] != 128) changed++;
          }
          // 6 px 长的那两条里判错的像素蒙版值只有 0.012（+2 EV 下 1.5 级），在别的后端上可能正好不到一级：不强求
          if (len < 2.5) {
            expect(changed, greaterThan(0), reason: '这个 tile 里应当有被渐变改动的像素（不然这个用例量不到东西）');
          }

          // 按 tile 渲染（会跳过判成处处为 0 的局部调整）
          final tileEx = DocRenderExecutor(shaders);
          ui.Image? tileImage;
          await tileEx.renderTiles(req(DocPurpose.viewport), [id], (_, image) => tileImage = image);
          final tile = await _bytes(tileImage!);
          tileImage!.dispose();
          expect(differ(tile, ref), 0, reason: 'tile ≡ 不跳过的渲染（$changed 个像素有效果）');

          // 导出的块（2048 一块均分）
          final block = layer.blocks(2048).firstWhere((b) => b.contains(rect) || b.overlaps(rect));
          final part = block.intersect(rect);
          final exported = crop(await region(DocRenderExecutor(shaders), req(DocPurpose.export), block), block, part);
          expect(differ(exported, crop(ref, rect, part)), 0, reason: '导出的块 ≡ 不跳过的渲染');

          // 蒙版：判成处处为 0 的矩形里渲染出来的蒙版确实全是 0
          for (final r in [rect, block, wide]) {
            if (!MaskFoldItem.gradient(comp, doc.chain).isZeroOn(r.toRect())) continue;
            final mask = await region(DocRenderExecutor(shaders), req(DocPurpose.maskView, mask: const NodeId('l')), r);
            for (var p = 3; p < mask.length; p += 4) {
              if (mask[p] != 0) fail('$r 判成处处为 0，蒙版却有非 0 的像素');
            }
          }

          // 审查给的例子：像素 (512, 1535) 是被改动的；整层渲染（2400 万像素）也一样。手机上不做整层的那一次：
          // 全尺寸的整层渲染要几百 MB 的显存，视口从来不这样用
          if (i == 0) {
            final at = ((1535 - rect.top) * rect.width + 512 - rect.left) * 4;
            expect(ref[at], isNot(128), reason: '像素 (512, 1535) 在渐变里');
          }
          if (i == 0 && !Platform.isAndroid) {
            final whole = await DocRenderExecutor(shaders).render(req(DocPurpose.viewport));
            try {
              final all = await _bytes(whole.image);
              expect(differ(crop(all, layer.bounds, rect), ref), 0, reason: '整层 ≡ 不跳过的渲染');
            } finally {
              whole.dispose();
            }
          }
          // 第一个用例有一次 2400 万像素的整层渲染（软件光栅化）：机器忙的时候超过默认的 30 秒
        }, timeout: const Timeout(Duration(minutes: 3)));
      }
    });
  });

  // 让 GeometryChain 的 import 有用：有几何时渐变的锚点前向映射到输出空间，折叠照样成立
  group('⑦ 明亮度范围：自己定两端', () {
    // 没有调色、没有几何，LOD 0：调色之后的图就是源图
    const plain = DevelopParams();
    late Uint8List chartPx;
    late ui.Image chartImage;
    late CanonicalSource chart;

    setUpAll(() async {
      chartPx = _rampAndColors(kW, kH);
      chartImage = await _imageOf(chartPx, kW, kH);
      chart = CanonicalSource(chartImage, info);
    });
    tearDownAll(() => chartImage.dispose());

    double lumAt(int i) => MaskFoldItem.luminance(chartPx[i * 4] / 255, chartPx[i * 4 + 1] / 255, chartPx[i * 4 + 2] / 255);
    EditDocument rangeDoc(LumCurve curve) => docOf([
      localOf('l_range', [LuminanceRangeComponent(id: const NodeId('lum'), op: MaskOp.add, curve: curve)], {'exposure': 0.9}),
    ], develop: plain);
    Future<Uint8List> maskOf(LumCurve curve) => render(rangeDoc(curve), mask: const NodeId('l_range'), on: chart);

    /// 灰阶里灰度是 [level] 的那些像素的蒙版（都一样才回）
    int onGray(Uint8List shown, int level) {
      final seen = <int>{};
      for (var x = 0; x < kW; x++) {
        if (x * 256 ~/ kW == level) seen.add(shown[(10 * kW + x) * 4 + 3]);
      }
      expect(seen.length, 1, reason: '灰 $level 的蒙版不止一个值：$seen');
      return seen.single;
    }

    test('没有局部调整时，渲染出来的就是源图', () async {
      expect(await render(docOf(const [], develop: plain), on: chart), chartPx);
      final levels = {for (var x = 0; x < kW; x++) chartPx[(10 * kW + x) * 4]};
      expect(levels.length, 256);
    });

    for (final (lo, hi, feather) in const [
      (0.2, 0.7, 0.05),
      (0.5, 0.5, 0.1),
      (0.3, 0.62, 0.0),
      (0.0, 0.4, 0.2),
      (0.6, 1.0, 0.2),
      (0.6, 1.0, 0.0),
      (0.0, 0.4, 0.0),
      (0.0, 1.0, 0.0),
    ]) {
      test('蒙版 ≡ 参照：$lo–$hi，羽化 $feather', () async {
        final shown = await maskOf(LumCustomCurve(lo: lo, hi: hi, feather: feather));
        var worst = 0.0, full = 0, none = 0, between = 0, skipped = 0;
        for (var i = 0; i < kW * kH; i++) {
          final lum = lumAt(i);
          // 一刀切时，亮度贴着那两条线的像素不算
          if (feather < 1e-6 &&
              ((lum - (lo - kHardEdgeSlack)).abs() < 1e-5 || (hi < 1 && (lum - (hi + kHardEdgeSlack)).abs() < 1e-5))) {
            skipped++;
            continue;
          }
          final want = 255 * customRangeOf(lo, hi, feather, lum);
          final got = shown[i * 4 + 3];
          worst = math.max(worst, (got - want).abs());
          if (got == 255) {
            full++;
          } else if (got == 0) {
            none++;
          } else {
            between++;
          }
        }
        // 四舍五入的半级，加上 GPU 把浮点转成 8 位时允许的误差
        expect(worst, lessThanOrEqualTo(0.5 + 0.13), reason: '蒙版与参照最多差 $worst 级');
        // 两端重合时只有正好那一级灰是满的
        expect(full, greaterThan(lo == hi ? 0 : kW * kH ~/ 50), reason: '用例里要有选满的像素');
        if (lo > 0 || hi < 1) expect(none, greaterThan(kW * kH ~/ 50), reason: '用例里要有没选上的像素');
        if (feather >= 0.05) expect(between, greaterThan(kW * kH ~/ 50), reason: '用例里要有过渡的像素');
        expect(skipped, lessThan(kW * kH ~/ 100));
      });
    }

    test('效果里用的覆盖率与蒙版显示一致；tile ≡ 整图', () async {
      const curve = LumCustomCurve(lo: 0.2, hi: 0.7, feather: 0.05);
      final doc = rangeDoc(curve);
      final shown = await maskOf(curve);
      final out = await render(doc, on: chart);
      final all = await render(
        docOf([
          localOf('l_all', [linear('c_all', const Vec2(0, -2000), const Vec2(0, -1000))], {'exposure': 0.9}),
        ], develop: plain),
        on: chart,
      );
      var worst = 0.0, n = 0;
      for (var i = 0; i < kW * kH; i++) {
        var best = 0, ch = 0;
        for (var k = 0; k < 3; k++) {
          final d = (all[i * 4 + k] - chartPx[i * 4 + k]).abs();
          if (d > best) {
            best = d;
            ch = k;
          }
        }
        if (best < 40) continue;
        final implied = (out[i * 4 + ch] - chartPx[i * 4 + ch]) / (all[i * 4 + ch] - chartPx[i * 4 + ch]);
        worst = math.max(worst, (implied - shown[i * 4 + 3] / 255).abs());
        n++;
      }
      expect(n, greaterThan(kW * kH ~/ 3));
      expect(worst, lessThanOrEqualTo(0.04), reason: '效果里的覆盖率与蒙版显示最多差 $worst');

      TileLayer.debugTileEdge = 96;
      TileLayer.debugSingleTileMaxEdge = 96;
      final layer = DocRenderExecutor.outputLayer(doc, DocPurpose.viewport, 0);
      expect(layer.tiles.length, greaterThan(4));
      expect(differing(await render(doc, on: chart), layer, await tiles(DocRenderExecutor(shaders), doc, on: chart)), 0);
      expect(
        differing(
          await render(doc, mask: const NodeId('l_range'), on: chart),
          layer,
          await tiles(DocRenderExecutor(shaders), doc, mask: const NodeId('l_range'), on: chart),
        ),
        0,
      );
    });

    for (final preset in LumPreset.values) {
      test('三档就是三条自定义曲线：${preset.name}', () async {
        final r = LumPresetCurve(preset).range;
        final custom = LumCustomCurve(lo: r.lo, hi: r.hi, feather: r.feather);
        // (差了的像素数, 最多差几级)
        (int, int) diff(Uint8List a, Uint8List b) {
          var n = 0, worst = 0;
          for (var i = 0; i < kW * kH; i++) {
            var d = 0;
            for (var c = 0; c < 4; c++) {
              d = math.max(d, (a[i * 4 + c] - b[i * 4 + c]).abs());
            }
            if (d > 0) n++;
            worst = math.max(worst, d);
          }
          return (n, worst);
        }

        final mask = diff(await maskOf(LumPresetCurve(preset)), await maskOf(custom));
        final effect = diff(
          await render(rangeDoc(LumPresetCurve(preset)), on: chart),
          await render(rangeDoc(custom), on: chart),
        );
        // ignore: avoid_print
        print('LUMRANGE|{"preset":"${preset.name}","mask":[${mask.$1},${mask.$2}],"effect":[${effect.$1},${effect.$2}]}');
        // 算式相等。三档的边界在 shader 里是常量、自定义的是 uniform，编译出来容许差最后一位
        for (final (n, worst) in [mask, effect]) {
          expect(worst, lessThanOrEqualTo(1));
          expect(n, lessThan(kW * kH ~/ 1000));
        }
        // 这条曲线真的选中了一部分
        final shown = await maskOf(custom);
        final (most, least) = switch (preset) {
          LumPreset.shadows => (0, 255),
          LumPreset.midtones => (128, 0),
          LumPreset.highlights => (255, 0),
        };
        expect(onGray(shown, most), greaterThanOrEqualTo(254));
        expect(onGray(shown, least), 0);
      });
    }

    test('羽化是 0：两端都算在内，上端到 1 没有上限', () async {
      Future<Uint8List> hard(double lo, double hi) => maskOf(LumCustomCurve(lo: lo, hi: hi, feather: 0));

      var shown = await hard(0.6, 1);
      expect(onGray(shown, 255), 255, reason: '0.6–1 选得上纯白');
      expect(onGray(shown, 153), 255, reason: '灰 153 正好是 0.6');
      expect(onGray(shown, 152), 0);

      shown = await hard(0, 0.4);
      expect(onGray(shown, 0), 255, reason: '0–0.4 选得上纯黑');
      expect(onGray(shown, 102), 255, reason: '灰 102 正好是 0.4');
      expect(onGray(shown, 103), 0);

      shown = await hard(0.2, 0.4);
      expect(onGray(shown, 51), 255, reason: '灰 51 正好是 0.2');
      expect(onGray(shown, 50), 0);
      expect(onGray(shown, 102), 255);
      expect(onGray(shown, 103), 0);

      shown = await hard(0, 0);
      expect(onGray(shown, 0), 255);
      expect(onGray(shown, 1), 0);
      shown = await hard(1, 1);
      expect(onGray(shown, 255), 255);
      expect(onGray(shown, 254), 0);
      // 整张图里也只有纯黑 / 纯白选得上
      for (final (curveHi, level) in const [(0.0, 0), (1.0, 255)]) {
        final only = await hard(curveHi, curveHi);
        for (var i = 0; i < kW * kH; i++) {
          final isIt = chartPx[i * 4] == level && chartPx[i * 4 + 1] == level && chartPx[i * 4 + 2] == level;
          if (only[i * 4 + 3] != (isIt ? 255 : 0)) fail('像素 $i（${chartPx.sublist(i * 4, i * 4 + 3)}）的蒙版是 ${only[i * 4 + 3]}');
        }
      }
    });

    test('交给 shader 的数：三档照旧是 0 / 1 / 2，自定义的上端到 1 交 2，羽化是 0 时两端各让出一点', () {
      (double, double, double, double) a(LumCurve curve) =>
          MaskFoldItem.range(LuminanceRangeComponent(id: const NodeId('lum'), curve: curve)).a;
      expect(a(const LumPresetCurve(LumPreset.shadows)), (0.0, 0.0, 0.0, 0.0));
      expect(a(const LumPresetCurve(LumPreset.midtones)), (1.0, 0.0, 0.0, 0.0));
      expect(a(const LumPresetCurve(LumPreset.highlights)), (2.0, 0.0, 0.0, 0.0));
      expect(a(const LumCustomCurve(lo: 0.2, hi: 0.7, feather: 0.05)), (3.0, 0.2, 0.7, 0.05));
      expect(a(const LumCustomCurve(lo: 0.6, hi: 1, feather: 0.2)), (3.0, 0.6, 2.0, 0.2));
      expect(a(const LumCustomCurve(lo: 0.2, hi: 0.4, feather: 0)), (3.0, 0.2 - 1e-4, 0.4 + 1e-4, 0.0));
      expect(a(const LumCustomCurve(lo: 1, hi: 1, feather: 0)), (3.0, 1 - 1e-4, 2.0, 0.0));
      expect(const LumPresetCurve(LumPreset.shadows).range, (lo: 0.0, hi: 0.0, feather: 0.75));
      expect(const LumPresetCurve(LumPreset.midtones).range, (lo: 0.5, hi: 0.5, feather: 0.5));
      expect(const LumPresetCurve(LumPreset.highlights).range, (lo: 1.0, hi: 1.0, feather: 0.75));
      expect(const LumCustomCurve(lo: 0.3, hi: 0.6, feather: 0.2).range, (lo: 0.3, hi: 0.6, feather: 0.2));
    });
  });

  test('② 补：旋转 + 裁剪之后，蒙版显示 ≡ 效果里的覆盖率', () async {
    const geometry = DocumentGeometry(
      orient: OrientGeometry(quarterTurns: 1, straighten: 4),
      crop: CropBox(x: 0.1, y: 0.08, width: 0.8, height: 0.84),
    );
    final local = localOf('l', [
      brush('b', const [Vec2(80, 80), Vec2(380, 240)], radius: 60),
      linear('g', const Vec2(cx, 40), const Vec2(cx + 30, 260), op: MaskOp.intersect),
    ], {'exposure': 1.2}, amount: 0.8);
    final doc = docOf([local]).copyWith(geometry: geometry);
    final base = await render(docOf(const []).copyWith(geometry: geometry));
    final out = await render(doc);
    final all = await render(
      docOf([
        localOf('l', [linear('c_all', const Vec2(0, -9000), const Vec2(0, -8000))], {'exposure': 1.2}),
      ]).copyWith(geometry: geometry),
    );
    final shown = await render(doc, mask: local.id);
    var worst = 0.0, n = 0;
    for (var i = 0; i < shown.length ~/ 4; i++) {
      var best = 0, ch = 0;
      for (var k = 0; k < 3; k++) {
        final d = (all[i * 4 + k] - base[i * 4 + k]).abs();
        if (d > best) {
          best = d;
          ch = k;
        }
      }
      if (best < 40) continue;
      final implied = (out[i * 4 + ch] - base[i * 4 + ch]) / (all[i * 4 + ch] - base[i * 4 + ch]);
      worst = math.max(worst, (implied - shown[i * 4 + 3] / 255).abs());
      n++;
    }
    expect(n, greaterThan(shown.length ~/ 16));
    expect(worst, lessThanOrEqualTo(0.04));
  });
}
