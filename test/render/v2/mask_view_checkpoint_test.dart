// 蒙版显示的 beforeMask 检查点（5c 手测 B2：拖渐变手柄时红色蒙版明显延迟）：
// maskView 渲染到要看的局部调整的蒙版组合为止，前面要跑源图、修饰、几何、调色和前面所有局部调整。
// 拖这一项的手柄、改它的组件时这些都没变，DocRenderExecutor(cacheAcrossRenders) 直接取用上一次的
// 结果，只重算这一项自己的蒙版节点。
// 判据：用上检查点的结果与不带缓存的执行器逐字节相同、清单相同（截断点仍是 full 的前缀）；
// 改了前面的局部调整、调色、几何、LOD、源图，或换看另一个局部调整时不用旧的检查点。
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/render/graph/shader_registry.dart';
import 'package:e4pix/render/graph/v2/doc_executor.dart';
import 'package:e4pix/render/graph/v2/doc_purposes.dart';

import '../../helpers/doc_v2_samples.dart';
import '../../helpers/render_helpers.dart';

const int kW = 768, kH = 512;

Future<Uint8List> _pixels(ui.Image image) async {
  final bd = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
  return bd!.buffer.asUint8List();
}

void main() {
  late ShaderRegistry shaders;
  late ui.Image image;
  late CanonicalSource source;
  // 有修饰、降噪、几何、多个局部调整
  final base = sampleDocs(kW, kH)['everything']!;
  const target = NodeId('l_target');

  EditDocument withTarget(EditDocument d, {Vec2 end = const Vec2(400, 300), bool range = true}) => d.copyWith(
    locals: [
      ...d.locals.where((l) => l.id != target),
      localOf(target.value, [
        LinearGradientComponent(id: const NodeId('c_lin'), start: const Vec2(100, 80), end: end),
        if (range)
          const LuminanceRangeComponent(
            id: NodeId('c_lum'),
            op: MaskOp.intersect,
            curve: LumPresetCurve(LumPreset.highlights),
          ),
      ], const {'exposure': 0.8}),
    ],
  );

  setUpAll(() async {
    shaders = await loadShaderRegistry();
    image = await photoLikeSource(kW, kH);
    source = CanonicalSource(image, sourceOf(kW, kH));
  });
  tearDownAll(() => image.dispose());

  DocRenderRequest req(EditDocument d, {int lod = 1, NodeId local = target, CanonicalSource? src}) =>
      DocRenderRequest(
        document: d,
        purpose: DocPurpose.maskView,
        maskLocal: local,
        source: src ?? source,
        outputLod: lod,
      );

  final cachedTime = Stopwatch(), freshTime = Stopwatch();

  Future<void> expectSameAsFresh(DocRenderExecutor cached, EditDocument d, {int lod = 1, NodeId local = target, CanonicalSource? src}) async {
    cachedTime.start();
    final a = await cached.render(req(d, lod: lod, local: local, src: src));
    cachedTime.stop();
    freshTime.start();
    final b = await DocRenderExecutor(shaders).render(req(d, lod: lod, local: local, src: src));
    freshTime.stop();
    try {
      expect(a.manifest.nodes, b.manifest.nodes);
      expect(await _pixels(a.image), await _pixels(b.image));
    } finally {
      a.dispose();
      b.dispose();
    }
  }

  test('拖这一项的手柄：只重算它自己的蒙版节点，结果与从头渲染逐字节相同', () async {
    final ex = DocRenderExecutor(shaders, cacheAcrossRenders: true);
    addTearDown(ex.dispose);
    final doc = withTarget(base);
    expect(doc.locals.length, greaterThan(2), reason: '前面要有别的局部调整');
    await expectSameAsFresh(ex, doc);
    expect(ex.debugBeforeMaskHits, 0);

    cachedTime.reset();
    freshTime.reset();
    for (var i = 1; i <= 5; i++) {
      await expectSameAsFresh(ex, withTarget(base, end: Vec2(400.0 + 20 * i, 300.0 - 10 * i)));
    }
    expect(ex.debugBeforeMaskHits, 5);
    // flutter_tester（CPU 上的 Skia），只看相对量
    // ignore: avoid_print
    print('maskView 拖手柄 5 次：用检查点 ${cachedTime.elapsedMilliseconds} ms，从头渲染 ${freshTime.elapsedMilliseconds} ms');

    // 去掉这一项的明亮度范围组件：前面的节点没变，照样用上
    await expectSameAsFresh(ex, withTarget(base, range: false));
    await expectSameAsFresh(ex, withTarget(base, range: false, end: const Vec2(500, 200)));
    expect(ex.debugBeforeMaskHits, 7);
  });

  test('前面的局部调整、调色、几何、LOD、源图、换看别的局部调整：不用旧的检查点', () async {
    final ex = DocRenderExecutor(shaders, cacheAcrossRenders: true);
    addTearDown(ex.dispose);
    final doc = withTarget(base);
    await expectSameAsFresh(ex, doc);

    final first = doc.locals.first;
    final earlierChanged = doc.updateLocal(first.id, (l) => l.copyWith(amount: l.amount * 0.5));
    await expectSameAsFresh(ex, earlierChanged);
    expect(ex.debugBeforeMaskHits, 0, reason: '前面的局部调整变了');

    final graded = earlierChanged.copyWith(
      develop: earlierChanged.develop.copyWith(exposure: earlierChanged.develop.exposure + 0.5),
    );
    await expectSameAsFresh(ex, graded);
    expect(ex.debugBeforeMaskHits, 0, reason: '调色变了');

    await expectSameAsFresh(ex, graded, lod: 2);
    expect(ex.debugBeforeMaskHits, 0, reason: 'LOD 变了');

    await expectSameAsFresh(ex, graded, lod: 2, local: first.id);
    expect(ex.debugBeforeMaskHits, 0, reason: '看的是另一个局部调整');

    final other = await photoLikeSource(kW, kH, seed: 9);
    addTearDown(other.dispose);
    await expectSameAsFresh(ex, graded, lod: 2, local: first.id, src: CanonicalSource(other, sourceOf(kW, kH)));
    expect(ex.debugBeforeMaskHits, 0, reason: '源图变了');

    // 对照：什么都没变时确实会用上
    await expectSameAsFresh(ex, graded, lod: 2, local: first.id, src: CanonicalSource(other, sourceOf(kW, kH)));
    expect(ex.debugBeforeMaskHits, 1);
  });
}
