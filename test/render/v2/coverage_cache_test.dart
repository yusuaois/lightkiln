// 画笔覆盖率的跨次缓存（CoverageCache，5c 的过渡措施）：
// ① 光栅化器从前 k 笔的结果接着画（base），与从头画逐字节相同；
// ② 缓存只补画需要的笔画：没变 0 笔，末尾加一笔 1 笔，撤销从锚点补画（< 16 笔），中间改了一笔 /
//    换了 frame 从头画；每一步的结果都与从头画逐字节相同；
// ③ 执行器（cacheAcrossRenders）里画一笔只补画这一笔，结果与不带缓存的执行器相同。
// 设备上（Impeller）同样的判据在 test/device/render_v2_device_suite.dart 的 cache 组
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/geometry/raster_frame.dart';
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/render/graph/shader_registry.dart';
import 'package:e4pix/render/graph/v2/coverage_cache.dart';
import 'package:e4pix/render/graph/v2/doc_executor.dart';
import 'package:e4pix/render/graph/v2/doc_purposes.dart';
import 'package:e4pix/render/raster/stroke_rasterizer.dart';

import '../../helpers/doc_v2_samples.dart';
import '../../helpers/render_helpers.dart';

const int kW = 384, kH = 256;

Future<Uint8List> _pixels(ui.Image image) async {
  final bd = await image.toByteData(format: ui.ImageByteFormat.rawStraightRgba);
  return bd!.buffer.asUint8List();
}

/// 固定种子的随机笔画：随机游走，软硬、流量、不透明度、擦除都有
List<Stroke> randomStrokes(int n, {int seed = 7, String prefix = 's'}) {
  final rnd = math.Random(seed);
  return [
    for (var i = 0; i < n; i++)
      () {
        var x = rnd.nextDouble() * kW, y = rnd.nextDouble() * kH;
        final pts = <Vec2>[];
        for (var k = 0, m = 3 + rnd.nextInt(40); k < m; k++) {
          pts.add(Vec2(x, y));
          x = (x + (rnd.nextDouble() - 0.5) * 30).clamp(0, kW.toDouble());
          y = (y + (rnd.nextDouble() - 0.5) * 30).clamp(0, kH.toDouble());
        }
        return strokeOf(
          '${prefix}_$i',
          pts,
          radius: 4 + rnd.nextDouble() * 24,
          hardness: rnd.nextDouble(),
          flow: rnd.nextBool() ? 1 : 0.2 + rnd.nextDouble() * 0.7,
          opacity: rnd.nextInt(4) == 0 ? 0.5 : 1,
          mode: rnd.nextInt(5) == 0 ? StrokeMode.erase : StrokeMode.paint,
        );
      }(),
  ];
}

void main() {
  late ShaderRegistry shaders;
  late StrokeRasterizer raster;
  const frame = RasterFrame(ui.Rect.fromLTWH(0, 0, kW * 1.0, kH * 1.0), kW, kH);

  setUpAll(() async {
    shaders = await loadShaderRegistry();
    raster = StrokeRasterizer(shaders);
  });

  Future<Uint8List> fresh(List<Stroke> strokes, [RasterFrame? f]) async {
    final img = await raster.rasterize(f ?? frame, strokes);
    try {
      return await _pixels(img);
    } finally {
      img.dispose();
    }
  }

  test('① 从前 k 笔的结果接着画 = 从头画（逐字节）', () async {
    final strokes = randomStrokes(30);
    final all = await fresh(strokes);
    for (final k in [1, 7, 16, 29]) {
      final head = await raster.rasterize(frame, strokes.sublist(0, k));
      final rest = await raster.rasterize(frame, strokes.sublist(k), base: head);
      expect(await _pixels(rest), all, reason: 'k = $k');
      head.dispose();
      rest.dispose();
    }
  });

  test('② 只补画需要的笔画，结果与从头画相同', () async {
    final cache = CoverageCache();
    addTearDown(cache.clear);
    final all = randomStrokes(45);

    Future<int> step(List<Stroke> strokes, {RasterFrame? f, String key = 'cov:l:c'}) async {
      final img = await cache.rasterize(
        key,
        f ?? frame,
        strokes,
        (s, base) => raster.rasterize(f ?? frame, s, base: base),
      );
      expect(await _pixels(img), await fresh(strokes, f), reason: '${strokes.length} 笔');
      img.dispose();
      return cache.lastDrawn;
    }

    expect(await step(all.sublist(0, 40)), 40, reason: '第一次从头画（途中存锚点 32）');
    expect(await step(all.sublist(0, 40)), 0, reason: '没变');
    expect(await step(all.sublist(0, 41)), 1, reason: '画一笔');
    expect(await step(all.sublist(0, 38)), 6, reason: '撤销三步：从锚点 32 补画');
    expect(await step(all.sublist(0, 37)), 5);
    expect(await step(all.sublist(0, 38)), 0, reason: '重做：38 笔的结果还在');
    expect(await step(all.sublist(0, 39)), 1, reason: '重做');
    expect(await step(all.sublist(0, 31)), 31, reason: '比锚点还短、最近的项都更长：从头画（途中存锚点 16）');
    expect(await step(all.sublist(0, 30)), 14, reason: '从锚点 16 补画');

    // 中间某一笔换了（对象不同）：锚点 16 之前没变，从 16 补画
    final edited = [...all.sublist(0, 30)]..[20] = randomStrokes(1, seed: 99, prefix: 'x').single;
    expect(await step(edited), 14);
    // 第 3 笔换了：没有可用的前缀
    final early = [...all.sublist(0, 30)]..[3] = randomStrokes(1, seed: 98, prefix: 'y').single;
    expect(await step(early), 30);

    // 换了 frame（另一个 LOD）：不用别的 frame 的项
    final half = RasterFrame(frame.extent, kW ~/ 2, kH ~/ 2);
    expect(await step(all.sublist(0, 30), f: half), 30);
    // 别的组件
    expect(await step(all.sublist(0, 30), key: 'cov:l:other'), 30);

    // 每个组件最多 2 个最近项 + 2 个锚点
    expect(cache.length, lessThanOrEqualTo(2 * 4));
    cache.retainOnly({'cov:l:c'});
    expect(cache.length, lessThanOrEqualTo(4));
    cache.clear();
    expect(cache.length, 0);
  });

  test('预算紧时：同一次渲染里后画的组件不把先画的挤掉；先丢锚点', () async {
    const entry = kW * kH * 4;
    // 三个组件的最新项刚好放得下，锚点放不下
    final cache = CoverageCache(budgetBytes: 3 * entry);
    addTearDown(cache.clear);
    final strokes = {for (final k in ['a', 'b', 'c']) k: randomStrokes(20, seed: k.codeUnitAt(0), prefix: k)};

    Future<List<int>> render() async {
      cache.beginRender();
      final drawn = <int>[];
      for (final e in strokes.entries) {
        final img = await cache.rasterize(
          'cov:${e.key}',
          frame,
          e.value,
          (s, base) => raster.rasterize(frame, s, base: base),
        );
        img.dispose();
        drawn.add(cache.lastDrawn);
      }
      return drawn;
    }

    expect(await render(), [20, 20, 20]);
    expect(await render(), [0, 0, 0], reason: '三个组件的结果都还在');
    expect(cache.length, 3, reason: '锚点（16 笔）被丢掉了');

    // 超过两倍预算：这次渲染用到的也丢，内存不再涨（退化成从头画）
    final tight = CoverageCache(budgetBytes: entry ~/ 2);
    addTearDown(tight.clear);
    tight.beginRender();
    for (final e in strokes.entries) {
      final img = await tight.rasterize('cov:${e.key}', frame, e.value, (s, base) => raster.rasterize(frame, s, base: base));
      img.dispose();
      expect(tight.length, 1);
    }
  });

  test('③ 执行器：画一笔只补画这一笔，结果与不带缓存的执行器相同', () async {
    final image = await photoLikeSource(kW, kH);
    addTearDown(image.dispose);
    final source = CanonicalSource(image, sourceOf(kW, kH));
    final strokes = randomStrokes(20);
    EditDocument docWith(List<Stroke> s) => EditDocument(
      source: sourceOf(kW, kH),
      locals: [
        localOf('l_a', [BrushComponent(id: const NodeId('c_a'), strokes: s)], const {'exposure': 1.2}),
      ],
    );
    DocRenderRequest req(EditDocument d) =>
        DocRenderRequest(document: d, purpose: DocPurpose.viewport, source: source, outputLod: 0);

    final ex = DocRenderExecutor(shaders, cacheAcrossRenders: true);
    addTearDown(ex.dispose);
    for (final (doc, drawn) in [
      (docWith(strokes.sublist(0, 19)), 19),
      (docWith(strokes), 1), // 画一笔
      (docWith(strokes.sublist(0, 19)), 0), // 撤销：19 笔的结果还在
      (docWith(strokes.sublist(0, 17)), 1), // 再撤销两步：从锚点 16 补画
    ]) {
      final a = await ex.render(req(doc));
      expect(ex.debugCoverageCache.lastDrawn, drawn);
      final b = await DocRenderExecutor(shaders).render(req(doc));
      expect(await _pixels(a.image), await _pixels(b.image));
      a.dispose();
      b.dispose();
    }
  });
}
