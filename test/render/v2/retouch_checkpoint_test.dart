// 整图预览的 retouched 检查点（DocRenderExecutor(cacheAcrossRenders: true)，5c 的过渡措施，阶段 6 由
// TileKey 缓存取代）：再次渲染时源图 → 降噪 → 修饰层与上一次相同就直接取用。
// 判据：用上检查点的结果与不带缓存的执行器逐字节相同，清单照样列出全部节点；改了修饰笔画、降噪、
// LOD、源图，或 clearCache 之后不用旧的检查点。
//
// 源图的规范层（阶段 6 子步骤 c）：按（源图身份, 尺寸）记住，检查点用不上时（改了降噪、修饰笔画）不再
// 从全尺寸的源图缩小一遍；规范层只有源图一个节点时不做检查点。结果同样与从头渲染逐字节相同。
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/render/graph/shader_registry.dart';
import 'package:e4pix/render/graph/v2/doc_executor.dart';
import 'package:e4pix/render/graph/v2/doc_purposes.dart';

import '../../helpers/doc_v2_samples.dart';
import '../../helpers/render_helpers.dart';

const int kW = 768, kH = 512;

Future<Uint8List> _pixels(ui.Image image) async {
  final bd = await image.toByteData(format: ui.ImageByteFormat.rawStraightRgba);
  return bd!.buffer.asUint8List();
}

void main() {
  late ShaderRegistry shaders;
  late ui.Image image;
  late CanonicalSource source;
  // 有仿制、修复、污点修复、历史画笔，还有局部调整和降噪
  final doc = sampleDocs(kW, kH)['everything']!;

  setUpAll(() async {
    shaders = await loadShaderRegistry();
    image = await photoLikeSource(kW, kH);
    source = CanonicalSource(image, sourceOf(kW, kH));
  });

  tearDownAll(() => image.dispose());

  DocRenderRequest req(EditDocument d, {int lod = 1, CanonicalSource? src}) => DocRenderRequest(
    document: d,
    purpose: DocPurpose.viewport,
    source: src ?? source,
    outputLod: lod,
  );

  /// [cached] 渲染 [d]，与新的、不带缓存的执行器比：逐字节相同、清单相同
  Future<void> expectSameAsFresh(DocRenderExecutor cached, EditDocument d, {int lod = 1, CanonicalSource? src}) async {
    final a = await cached.render(req(d, lod: lod, src: src));
    final b = await DocRenderExecutor(shaders).render(req(d, lod: lod, src: src));
    try {
      expect(a.manifest.nodes, b.manifest.nodes);
      expect(await _pixels(a.image), await _pixels(b.image));
    } finally {
      a.dispose();
      b.dispose();
    }
  }

  test('改调色、局部调整：用检查点，结果与从头渲染逐字节相同', () async {
    expect(doc.retouchStrokes, isNotEmpty);
    final ex = DocRenderExecutor(shaders, cacheAcrossRenders: true);
    addTearDown(ex.dispose);
    await expectSameAsFresh(ex, doc);
    expect(ex.debugRetouchedHits, 0);

    final graded = doc.copyWith(develop: doc.develop.copyWith(exposure: doc.develop.exposure + 0.7));
    await expectSameAsFresh(ex, graded);
    expect(ex.debugRetouchedHits, 1);

    final fewerLocals = graded.copyWith(locals: graded.locals.skip(1).toList());
    await expectSameAsFresh(ex, fewerLocals);
    expect(ex.debugRetouchedHits, 2);
  });

  test('改修饰笔画、降噪、LOD、源图，或 clearCache 之后：不用旧的检查点', () async {
    final ex = DocRenderExecutor(shaders, cacheAcrossRenders: true);
    addTearDown(ex.dispose);
    await expectSameAsFresh(ex, doc);

    final first = doc.retouchStrokes.first;
    final lessRetouch = doc.removeRetouchStrokesWhere((s) => identical(s, first));
    await expectSameAsFresh(ex, lessRetouch);
    expect(ex.debugRetouchedHits, 0, reason: '修饰笔画变了');

    final denoised = lessRetouch.copyWith(
      develop: lessRetouch.develop.copyWith(denoiseLuma: lessRetouch.develop.denoiseLuma + 20),
    );
    await expectSameAsFresh(ex, denoised);
    expect(ex.debugRetouchedHits, 0, reason: '降噪变了');

    // 规范层不同的输出 LOD（相邻 LOD 可能读同一层规范图，那时复用是对的）
    final chain = denoised.chain;
    final lod = [2, 3, 4].firstWhere((k) => chain.warpSourceLodFor(k) != chain.warpSourceLodFor(1));
    await expectSameAsFresh(ex, denoised, lod: lod);
    expect(ex.debugRetouchedHits, 0, reason: 'LOD 变了（读的规范层不同）');

    final other = await photoLikeSource(kW, kH, seed: 9);
    addTearDown(other.dispose);
    await expectSameAsFresh(ex, denoised, lod: lod, src: CanonicalSource(other, sourceOf(kW, kH)));
    expect(ex.debugRetouchedHits, 0, reason: '源图变了');

    ex.clearCache();
    await expectSameAsFresh(ex, denoised, lod: lod, src: CanonicalSource(other, sourceOf(kW, kH)));
    expect(ex.debugRetouchedHits, 0, reason: 'clearCache 之后');

    // 对照：什么都没变时确实会用上
    await expectSameAsFresh(ex, denoised, lod: lod, src: CanonicalSource(other, sourceOf(kW, kH)));
    expect(ex.debugRetouchedHits, 1);
  });

  test('源图的规范层记住：改降噪、修饰笔画时不再从源图缩小；只有源图时不做检查点', () async {
    final ex = DocRenderExecutor(shaders, cacheAcrossRenders: true);
    addTearDown(ex.dispose);
    // 选一个规范层比源图小的输出 LOD（要缩小）
    const lod = 3;
    expect(doc.chain.warpSourceLodFor(lod), greaterThan(0));
    await expectSameAsFresh(ex, doc, lod: lod);
    expect(ex.debugSourceLevelHits, 0);

    final denoised = doc.copyWith(develop: doc.develop.copyWith(denoiseLuma: doc.develop.denoiseLuma + 20));
    await expectSameAsFresh(ex, denoised, lod: lod);
    expect(ex.debugRetouchedHits, 0, reason: '降噪变了，检查点用不上');
    expect(ex.debugSourceLevelHits, 1, reason: '源图的这一层不用再缩小');

    final first = denoised.retouchStrokes.first;
    await expectSameAsFresh(ex, denoised.removeRetouchStrokesWhere((s) => identical(s, first)), lod: lod);
    expect(ex.debugSourceLevelHits, 2);

    // 没有修饰层、没有降噪：规范层就是源图的那一层，每次从记住的层取，不做检查点
    final plain = sampleDocs(kW, kH)['locals']!;
    expect(plain.chain.warpSourceLodFor(lod), isNot(doc.chain.warpSourceLodFor(lod)), reason: '不插值的文档读的是另一层');
    await expectSameAsFresh(ex, plain, lod: lod);
    await expectSameAsFresh(ex, plain, lod: lod);
    expect(ex.debugRetouchedHits, 0);
    expect(ex.debugSourceLevelHits, 3, reason: '另一层：第一次要缩小，第二次取用');

    // 换源图：旧图的层不再用
    final other = await photoLikeSource(kW, kH, seed: 9);
    addTearDown(other.dispose);
    await expectSameAsFresh(ex, plain, lod: lod, src: CanonicalSource(other, sourceOf(kW, kH)));
    expect(ex.debugSourceLevelHits, 3);
    await expectSameAsFresh(ex, plain, lod: lod, src: CanonicalSource(other, sourceOf(kW, kH)));
    expect(ex.debugSourceLevelHits, 4);
  });
}
