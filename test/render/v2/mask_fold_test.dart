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
// ⑥ maskFoldGroups 的分组规则；MaskFoldItem.isZeroOn 是保守的（答「处处为 0」的矩形里渲染出来的蒙版确实全是 0）。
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

  DocRenderRequest request(EditDocument doc, {NodeId? mask}) => DocRenderRequest(
    document: doc,
    purpose: mask == null ? DocPurpose.viewport : DocPurpose.maskView,
    maskLocal: mask,
    source: source,
    outputLod: 0,
  );

  Future<Uint8List> render(EditDocument doc, {NodeId? mask, DocRenderExecutor? executor}) async {
    final r = await (executor ?? DocRenderExecutor(shaders)).render(request(doc, mask: mask));
    try {
      return await _bytes(r.image);
    } finally {
      r.dispose();
    }
  }

  Future<Map<TileId, Uint8List>> tiles(DocRenderExecutor ex, EditDocument doc, {NodeId? mask}) async {
    final layer = DocRenderExecutor.outputLayer(doc, DocPurpose.viewport, 0);
    final images = <TileId, ui.Image>{};
    try {
      await ex.renderTiles(request(doc, mask: mask), layer.tiles, (id, img) => images[id] = img);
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
    }) => localOf(
      'l',
      [
        brush('b', const [Vec2(60, 80), Vec2(300, 160), Vec2(420, 260)], op: brushOp, opacity: brushOpacity, radius: 70),
        halfRaster('ras', info).copyWith(op: MaskOp.add, opacity: 0.5),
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
  });

  // 让 GeometryChain 的 import 有用：有几何时渐变的锚点前向映射到输出空间，折叠照样成立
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
