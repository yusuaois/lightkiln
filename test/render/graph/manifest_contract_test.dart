// 清单契约（阶段 4 验收，§3.1.6「为什么不可能漏 pass」④、§3.2.5）
//
// 1. 同一份文档在 6 种 full 用途（viewport / export / histogram / colorPicker / thumbnail /
//    aiInput）下的清单除 LOD、区域外完全相同：既按计划比，也按真实执行（真实 shader）比；
// 2. 渲染图只由文档决定：同一文档两次构建相同；改一个参数只改对应节点的 fp；
// 3. 截断只能截掉末尾：guide 用途是 viewport 清单（对派生文档）的前缀；
// 4. 渲染「另一份文档」的用途（裁剪编辑、对比原图、历史快照）按用途表派生；
// 5. 导出清单记录导出阶段，且与预览清单结构相同（导出器里还有 debug 断言）。

import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'package:e4pix/core/models/adjustment_params.dart';
import 'package:e4pix/render/export/exporter.dart';
import 'package:e4pix/render/graph/graph_builder.dart';
import 'package:e4pix/render/graph/pass_manifest.dart';
import 'package:e4pix/render/graph/purpose_table.dart';
import 'package:e4pix/render/graph/render_executor.dart';
import 'package:e4pix/render/graph/render_graph.dart';
import 'package:e4pix/render/graph/shader_registry.dart';

import '../../helpers/render_helpers.dart';
import 'graph_fixtures.dart';

const _fullPurposes = [
  Purpose.viewport,
  Purpose.export,
  Purpose.histogram,
  Purpose.colorPicker,
  Purpose.thumbnail,
  Purpose.aiInput,
];

/// 各用途在真实调用里的 LOD 不同：这里也给不同的 LOD，清单只能在 LOD 上不同
const _lods = {
  Purpose.viewport: (96, 64),
  Purpose.export: (192, 128),
  Purpose.histogram: (64, 43),
  Purpose.colorPicker: (128, 85),
  Purpose.thumbnail: (60, 40),
  Purpose.aiInput: (192, 128),
};

void main() {
  late ShaderRegistry shaders;
  late ui.Image source;
  final docs = graphDocuments();

  setUpAll(() async {
    shaders = await loadShaderRegistry();
    source = await makeSource();
  });

  tearDownAll(() => source.dispose());

  test('每种节点都被测试文档覆盖', () {
    final kinds = {
      for (final d in docs.values) ...GraphBuilder.build(d).nodes.map((n) => n.kind),
    };
    expect(kinds, NodeKind.values.toSet());
  });

  group('同一文档在 6 种 full 用途下清单一致', () {
    for (final e in docs.entries) {
      test('计划：${e.key}', () {
        final ref = RenderExecutor.plan(e.value, Purpose.viewport);
        for (final purpose in _fullPurposes) {
          final m = RenderExecutor.plan(e.value, purpose);
          expect(m.tap, Tap.full, reason: '$purpose');
          expect(m.sameGraphAs(ref), isTrue, reason: '$purpose: $m vs $ref');
        }
      });

      test('真实执行：${e.key}', () async {
        PassManifest? ref;
        for (final purpose in _fullPurposes) {
          final (w, h) = _lods[purpose]!;
          final r = await renderAt(
            shaders,
            source,
            e.value,
            width: w,
            height: h,
            purpose: purpose,
          );
          final m = r.manifest;
          r.dispose();
          expect(m.purpose, purpose);
          expect(m.lod, (width: w, height: h), reason: '$purpose');
          ref ??= m;
          expect(m.sameGraphAs(ref), isTrue, reason: '$purpose: $m vs $ref');
        }
        // 执行的节点就是渲染图里的节点：一个都没跳过
        expect(
          ref!.nodes.map((n) => n.kind).toList(),
          GraphBuilder.build(e.value).nodes.map((n) => n.kind).toList(),
        );
      });
    }
  });

  group('渲染图只由文档决定', () {
    test('同一文档两次构建完全相同', () {
      for (final d in docs.values) {
        expect(GraphBuilder.build(d).fp, GraphBuilder.build(d).fp);
      }
    });

    test('改一个参数只改对应节点的 fp', () {
      final base = docs['everything']!;
      Map<NodeKind, int> fps(AdjustmentParams d) => {
        for (final n in GraphBuilder.build(d).nodes)
          if (n.kind != NodeKind.localMask) n.kind: n.fp,
      };
      final before = fps(base);
      final cases = {
        NodeKind.denoise: base.copyWith(denoiseLuma: 41),
        NodeKind.develop: base.copyWith(exposure: 0.41),
        NodeKind.sharpen: base.copyWith(sharpenAmount: 51),
        NodeKind.crop: base.copyWith(crop: base.crop.copyWith(straighten: 4)),
      };
      for (final c in cases.entries) {
        final after = fps(c.value);
        for (final k in before.keys) {
          expect(
            after[k] != before[k],
            k == c.key,
            reason: '改 ${c.key} 时 $k 的 fp ${after[k] != before[k] ? '变了' : '没变'}',
          );
        }
      }
    });

    test('参数为中性时对应节点不出现', () {
      final kinds = GraphBuilder.build(AdjustmentParams.neutral).nodes.map((n) => n.kind);
      expect(kinds, [NodeKind.source, NodeKind.develop]);
    });
  });

  group('截断与派生文档', () {
    test('guide 用途：有像素画笔时是 viewport 清单的前缀，截在画笔合成之后', () {
      final doc = docs['everything']!;
      final full = RenderExecutor.plan(doc, Purpose.viewport);
      for (final purpose in [Purpose.samGuide, Purpose.smartRegionGuide]) {
        final g = RenderExecutor.plan(doc, purpose);
        expect(g.tap, Tap.composed);
        expect(g.nodes, full.nodes.sublist(0, g.nodes.length));
        expect(g.nodes.last.kind, NodeKind.pixelBrushes);
        expect(purpose.spec.space(doc).name, 'lensCorrected');
      }
    });

    test('guide 用途：没有像素画笔时只做 develop，在 C 中', () {
      final doc = docs['everything']!.copyWith(brushMarks: const {});
      final g = RenderExecutor.plan(doc, Purpose.samGuide);
      expect(g.nodes.map((n) => n.kind), [NodeKind.source, NodeKind.develop]);
      expect(Purpose.samGuide.spec.space(doc).name, 'canonical');
    });

    test('裁剪编辑：去掉裁剪节点，其余与 viewport 相同', () {
      final doc = docs['everything']!;
      final v = RenderExecutor.plan(doc, Purpose.viewport).nodes;
      final c = RenderExecutor.plan(doc, Purpose.cropEditor).nodes;
      expect(c, [
        for (final n in v)
          if (n.kind != NodeKind.crop) n,
      ]);
    });

    test('对比原图：渲染未编辑的原图', () {
      final c = RenderExecutor.plan(docs['everything']!, Purpose.compareBefore);
      expect(c.nodes.map((n) => n.kind), [NodeKind.source, NodeKind.develop]);
      expect(
        c.sameGraphAs(RenderExecutor.plan(AdjustmentParams.neutral, Purpose.viewport)),
        isTrue,
      );
    });

    test('历史快照：完整管线，只是不裁剪', () {
      final doc = docs['everything']!;
      final h = RenderExecutor.plan(doc, Purpose.historySnapshot);
      expect(h.tap, Tap.full);
      expect(h.nodes.map((n) => n.kind), isNot(contains(NodeKind.crop)));
      expect(
        h.nodes.map((n) => n.kind).toSet(),
        RenderExecutor.plan(doc, Purpose.viewport).nodes.map((n) => n.kind).toSet()
          ..remove(NodeKind.crop),
      );
    });
  });

  test('导出清单记录导出阶段，结构与预览相同', () async {
    final tmp = Directory.systemTemp.createTempSync('e4pix_manifest_');
    addTearDown(() => tmp.deleteSync(recursive: true));
    final input = p.join(tmp.path, 'src.png');
    final png = await source.toByteData(format: ui.ImageByteFormat.png);
    File(input).writeAsBytesSync(png!.buffer.asUint8List());

    final doc = docs['everything']!;
    PassManifest? manifest;
    await Exporter.exportFullRes(
      inputPath: input,
      outputDir: tmp.path,
      filenameTemplate: 'out',
      seq: 0,
      usedNames: {},
      format: ExportFormat.jpeg,
      shaders: shaders,
      params: doc,
      writeExif: false,
      onManifest: (m) => manifest = m,
    );
    expect(manifest!.purpose, Purpose.export);
    expect(manifest!.outputStages, ['encode:jpg']);
    expect(manifest!.lod, (width: kSrcW, height: kSrcH));
    expect(manifest!.sameGraphAs(RenderExecutor.plan(doc, Purpose.viewport)), isTrue);
  });
}
