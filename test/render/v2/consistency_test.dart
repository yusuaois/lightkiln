// 新管线的「预览与导出一致」（§3.1.6 ①②③，阈值按 §3.5.10）。Windows / Android 设备上也跑：
//   flutter run test/render/v2/consistency_test.dart -d windows
//   flutter run test/render/v2/consistency_test.dart -d <android 设备>
//
// ① 结构：同一份文档在 viewport / export / thumbnail / histogram / colorPicker / aiInput 下的清单除 LOD
//    外完全相同；真正执行的节点与清单相同；截断点只截掉末尾。缺一个 shader 时整次渲染以
//    ShaderNotReady 失败（不跳过 pass）。①②③ 都带上两份恢复历史画面的样例文档（historyRestoreDocs）。
// ② 同 LOD：同一份源图（含去马赛克质量）、同一文档、同一 LOD，export 与 viewport 的 8-bit 像素
//    |Δ| ≤ 1 的占比 ≥ 99.99%、max |Δ| ≤ 2。渲染节点只用 none / low 采样（architecture test），
//    所以 Android（Impeller）上也应当成立（S8 里只有 FilterQuality.high 的裁剪 pass 不满足）。
// ③ 跨 LOD：viewport 在 LOD k（1..3）的结果 vs export L0 按 2^k 盒式降采样。关掉颗粒、锐化、
//    降噪时：亮度 PSNR ≥ 38 dB；ΔE00 均值 ≤ 1.0、p99 ≤ 5.0；相位相关的位移 ≤ 0.25 个 LOD 像素
//    （裁剪框只在 L0 取整，§3.5.10 第 1 条）。打开它们时比统计量：降噪的噪声量 ±20%、边缘陡度 ±10%；
//    锐化（半径按 LOD 缩放）、颗粒（L0 噪声场的足迹平均）的噪声量和边缘陡度 ±10%。

import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/render/graph/shader_registry.dart';
import 'package:e4pix/render/graph/v2/doc_executor.dart';
import 'package:e4pix/render/graph/v2/doc_graph.dart';
import 'package:e4pix/render/graph/v2/doc_purposes.dart';

import '../../helpers/doc_v2_samples.dart';
import '../../helpers/image_metrics.dart';
import '../../helpers/render_helpers.dart';

const int kW = 768, kH = 512;

Future<Rgba8> readback(ui.Image image) async {
  final bd = await image.toByteData(format: ui.ImageByteFormat.rawStraightRgba);
  return Rgba8(bd!.buffer.asUint8List(), image.width, image.height);
}

(double, int) sameLod(Rgba8 a, Rgba8 b) {
  expect((a.w, a.h), (b.w, b.h));
  var ok = 0, maxD = 0;
  final n = a.w * a.h;
  for (var i = 0; i < n; i++) {
    var d = 0;
    for (var c = 0; c < 4; c++) {
      d = math.max(d, (a.px[i * 4 + c] - b.px[i * 4 + c]).abs());
    }
    if (d <= 1) ok++;
    maxD = math.max(maxD, d);
  }
  return (ok / n, maxD);
}

void main() {
  late ShaderRegistry shaders;
  late ui.Image image;
  late ui.Image noisyImage;
  late CanonicalSource source;
  final docs = sampleDocs(kW, kH);
  // 加上带恢复历史画面的两份
  final all = {...docs, ...historyRestoreDocs(kW, kH)};

  setUpAll(() async {
    shaders = await loadShaderRegistry();
    image = await photoLikeSource(kW, kH);
    noisyImage = await photoLikeSource(kW, kH, sensorNoise: 8);
    source = CanonicalSource(image, sourceOf(kW, kH));
    // 样例文档里带 refine 的那一份按打开的边缘感知来测（产品里关着）
    DocGraphBuilder.debugEdgeRefine = true;
  });

  tearDownAll(() {
    image.dispose();
    noisyImage.dispose();
    DocGraphBuilder.debugEdgeRefine = false;
  });

  Future<DocRenderResult> render(
    EditDocument doc,
    DocPurpose purpose, {
    int? lod,
    int? debugLod,
    NodeId? mask,
    ShaderRegistry? registry,
    CanonicalSource? src,
  }) => DocRenderExecutor(registry ?? shaders).render(
    DocRenderRequest(
      document: doc,
      purpose: purpose,
      source: src ?? source,
      outputLod: lod,
      debugOutputLod: debugLod,
      maskLocal: mask,
    ),
  );

  group('① 结构', () {
    const fullPurposes = [
      DocPurpose.viewport,
      DocPurpose.export,
      DocPurpose.thumbnail,
      DocPurpose.histogram,
      DocPurpose.colorPicker,
      DocPurpose.aiInput,
    ];

    test('同一份文档在 6 种 full 用途下的清单除 LOD 外完全相同', () {
      for (final e in all.entries) {
        final base = DocRenderExecutor.plan(e.value, DocPurpose.viewport);
        for (final p in fullPurposes) {
          expect(DocRenderExecutor.plan(e.value, p).sameGraphAs(base), isTrue, reason: '${e.key} / $p');
        }
      }
    });

    test('每种节点都出现在某份文档里', () {
      final kinds = {
        for (final d in docs.values)
          for (final n in DocRenderExecutor.plan(d, DocPurpose.viewport).nodes) n.kind,
      };
      // 样例文档里没有恢复历史画面：另加一个
      expect(kinds, DocNodeKind.values.toSet().difference({DocNodeKind.historyApply}));
      final everything = docs['everything']!;
      final restore = LocalAdjustment(
        id: const NodeId('l_restore'),
        components: everything.locals.firstWhere((l) => l.components.isNotEmpty).components,
        effect: HistoryRestoreEffect(everything.snapshots.keys.first),
      );
      final plan = DocRenderExecutor.plan(everything.copyWith(locals: [...everything.locals, restore]), DocPurpose.viewport);
      expect(plan.nodes.map((n) => n.kind), contains(DocNodeKind.historyApply));
    });

    test('真正执行的节点 = 清单；各用途渲染出的清单相同', () async {
      for (final name in ['everything', 'denoise', 'sharpen', 'restore', 'nested']) {
        final doc = all[name]!;
        final v = await render(doc, DocPurpose.viewport, lod: 2);
        final x = await render(doc, DocPurpose.export, debugLod: 2);
        final hst = await render(doc, DocPurpose.histogram);
        expect(v.manifest.sameGraphAs(DocRenderExecutor.plan(doc, DocPurpose.viewport)), isTrue);
        expect(x.manifest.sameGraphAs(v.manifest), isTrue, reason: name);
        expect(hst.manifest.sameGraphAs(v.manifest), isTrue, reason: name);
        expect(hst.manifest.outputLod, greaterThan(0));
        for (final r in [v, x, hst]) {
          r.dispose();
        }
      }
    });

    test('截断点只截掉末尾：maskView、samGuide 的节点是 full 的前缀', () {
      final doc = docs['everything']!;
      final full = DocRenderExecutor.plan(doc, DocPurpose.viewport).nodes;
      for (final l in doc.locals) {
        final m = DocRenderExecutor.plan(doc, DocPurpose.maskView, maskLocal: l.id).nodes;
        expect(full.sublist(0, m.length), m, reason: l.id.value);
        expect(m.last.kind, DocNodeKind.maskCompose);
      }
      final g = DocRenderExecutor.plan(doc, DocPurpose.samGuide).nodes;
      expect(full.sublist(0, g.length), g);
      expect(g.last.kind, DocNodeKind.retouchSegment);
      expect(g.any((n) => n.kind == DocNodeKind.geometryWarp), isFalse);
      // 恢复历史画面的蒙版显示同样只截掉末尾
      for (final name in ['restore', 'nested']) {
        final d = all[name]!;
        final f = DocRenderExecutor.plan(d, DocPurpose.viewport).nodes;
        for (final l in d.locals) {
          final m = DocRenderExecutor.plan(d, DocPurpose.maskView, maskLocal: l.id).nodes;
          expect(f.sublist(0, m.length), m, reason: '$name / ${l.id.value}');
          expect(m.last.kind, DocNodeKind.maskCompose);
        }
      }
    });

    test('缺 shader 时以 ShaderNotReady 失败，不跳过 pass', () async {
      for (final id in [ShaderId.geometryWarp, ShaderId.dabCoverage, ShaderId.localApply, ShaderId.retouchHeal]) {
        await expectLater(
          render(docs['everything']!, DocPurpose.viewport, lod: 2, registry: shaders.without({id})),
          throwsA(isA<ShaderNotReady>()),
          reason: id.asset,
        );
      }
      // 用不到的 shader 缺失不影响
      final r = await render(docs['neutral']!, DocPurpose.viewport, lod: 2, registry: shaders.without({ShaderId.retouchHeal}));
      r.dispose();
    });

    test('源图身份含去马赛克质量（§3.5.10）：PPG 与 AHD 是两份源图', () {
      final ahd = CanonicalSource(image, sourceOf(kW, kH));
      final ppg = CanonicalSource(
        image,
        sourceOf(kW, kH).copyWith(decoder: const SourceDecoder.libraw('0.22.0', Demosaic.ppg)),
      );
      expect(ahd.identity, isNot(ppg.identity));
    });
  });

  group('② 同 LOD：export ≡ viewport', () {
    for (final name in all.keys) {
      test(name, () async {
        for (final k in [0, 2]) {
          final v = await render(all[name]!, DocPurpose.viewport, lod: k);
          final x = await render(all[name]!, DocPurpose.export, debugLod: k);
          final (ratio, maxD) = sameLod(await readback(v.image), await readback(x.image));
          v.dispose();
          x.dispose();
          expect(ratio, greaterThanOrEqualTo(0.9999), reason: '$name LOD $k：占比 $ratio');
          expect(maxD, lessThanOrEqualTo(2), reason: '$name LOD $k：max |Δ| $maxD');
        }
      }, timeout: const Timeout(Duration(minutes: 5)));
    }
  });

  group('③ 跨 LOD', () {
    Future<(Rgba8, List<Rgba8>)> ladder(EditDocument doc, {CanonicalSource? src}) async {
      final l0 = await render(doc, DocPurpose.export, src: src);
      final ref = await readback(l0.image);
      l0.dispose();
      final out = <Rgba8>[];
      for (final k in [1, 2, 3]) {
        final r = await render(doc, DocPurpose.viewport, lod: k, src: src);
        out.add(await readback(r.image));
        r.dispose();
      }
      return (ref, out);
    }

    /// LOD k 的结果与 L0 盒式降采样裁到公共尺寸（LOD k 是 ceil，降采样是 floor）
    (Rgba8, Rgba8) pair(Rgba8 ref, Rgba8 lod, int k) {
      final down = boxDownsample(ref, 1 << k);
      final w = math.min(down.w, lod.w), h = math.min(down.h, lod.h);
      return (down.crop(0, 0, w, h), lod.crop(0, 0, w, h));
    }

    // 带恢复历史画面的两份开着锐化（快照里还有降噪），在这张源图上同样满足这几条
    for (final name in [...crossLodDocs, 'restore', 'nested']) {
      test('$name：PSNR ≥ 38 dB，ΔE00 均值 ≤ 1.0、p99 ≤ 5.0，位移 ≤ 0.25 LOD 像素', () async {
        final (ref, lods) = await ladder(all[name]!);
        for (var i = 0; i < lods.length; i++) {
          final k = i + 1;
          final (a, b) = pair(ref, lods[i], k);
          final psnr = psnrLuma(a, b);
          final de = deltaE00Stats(a, b);
          final s = phaseCorrelation(a, b);
          final shift = math.max(s.dx.abs(), s.dy.abs());
          // ignore: avoid_print
          print('③ $name k=$k：PSNR ${psnr.toStringAsFixed(1)}，ΔE00 ${de.mean.toStringAsFixed(2)} / '
              '${de.p99.toStringAsFixed(2)}，位移 ${shift.toStringAsFixed(3)}');
          expect(psnr, greaterThanOrEqualTo(38), reason: '$name k=$k PSNR $psnr');
          expect(de.mean, lessThanOrEqualTo(1.0), reason: '$name k=$k ΔE00 均值 ${de.mean}');
          expect(de.p99, lessThanOrEqualTo(5.0), reason: '$name k=$k ΔE00 p99 ${de.p99}');
          expect(shift, lessThanOrEqualTo(0.25), reason: '$name k=$k 位移 $shift');
        }
      }, timeout: const Timeout(Duration(minutes: 5)));
    }

    for (final (name, noiseTol, edgeTol) in [('denoise', 0.20, 0.10), ('sharpen', 0.10, 0.10), ('grain', 0.10, 0.10)]) {
      test('$name：噪声量 ±${(noiseTol * 100).round()}%、边缘陡度 ±${(edgeTol * 100).round()}%', () async {
        // 降噪在有逐像素噪声的源图上量（S8 用真实 RAW）；带限的纹理在粗 LOD 下本来就会被当成噪声
        final src = name == 'denoise' ? CanonicalSource(noisyImage, sourceOf(kW, kH)) : null;
        final (ref, lods) = await ladder(docs[name]!, src: src);
        for (var i = 0; i < lods.length; i++) {
          final k = i + 1;
          final (a, b) = pair(ref, lods[i], k);
          final noise = highPassStd(b) / highPassStd(a);
          final edge = edgeSteepness(b) / edgeSteepness(a);
          // ignore: avoid_print
          print('③ $name k=$k：噪声量比 ${noise.toStringAsFixed(3)}，边缘陡度比 ${edge.toStringAsFixed(3)}');
          expect((noise - 1).abs(), lessThanOrEqualTo(noiseTol), reason: '$name k=$k 噪声量比 $noise');
          expect((edge - 1).abs(), lessThanOrEqualTo(edgeTol), reason: '$name k=$k 边缘陡度比 $edge');
        }
      }, timeout: const Timeout(Duration(minutes: 5)));
    }
  });
}
