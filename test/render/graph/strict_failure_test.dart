// 「不可能漏 pass」的负向测试（阶段 4 验收，§3.5.6、§3.5.7、S1）
//
// 1. 人为从注册表里删掉一个 program：渲染以 ShaderNotReady 失败（预览和导出都是），
//    不输出缺 pass 的结果；文档用不到它时照常渲染；
// 2. 任何节点执行失败整次渲染失败（以前局部调整、裁剪、画笔 pass 失败只打日志、跳过）；
// 3. 导出时水印合成失败让任务失败，不导出没有水印的图（§3.5.7）；
// 4. uniform：注册表给出的 shader 已把全部 float uniform 写 0，声明的个数与 program 一致（S1）。

import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'package:e4pix/core/models/adjustment_params.dart';
import 'package:e4pix/core/models/local_adjustment.dart';
import 'package:e4pix/core/models/local_params.dart';
import 'package:e4pix/core/models/mask_shape.dart';
import 'package:e4pix/core/models/watermark_config.dart';
import 'package:e4pix/render/export/exporter.dart';
import 'package:e4pix/render/graph/graph_builder.dart';
import 'package:e4pix/render/graph/purpose_table.dart';
import 'package:e4pix/render/graph/shader_registry.dart';

import '../../helpers/render_helpers.dart';
import 'graph_fixtures.dart';

void main() {
  late ShaderRegistry shaders;
  late ui.Image source;
  late Directory tmp;
  late String input;
  final docs = graphDocuments();

  setUpAll(() async {
    shaders = await loadShaderRegistry();
    source = await makeSource();
    tmp = Directory.systemTemp.createTempSync('e4pix_strict_');
    input = p.join(tmp.path, 'src.png');
    final png = await source.toByteData(format: ui.ImageByteFormat.png);
    File(input).writeAsBytesSync(png!.buffer.asUint8List());
  });

  tearDownAll(() {
    source.dispose();
    tmp.deleteSync(recursive: true);
  });

  Future<File> export(
    AdjustmentParams d, {
    ShaderRegistry? registry,
    WatermarkConfig? watermark,
    WatermarkCompositor? compositor,
    String name = 'out',
  }) => Exporter.exportFullRes(
    inputPath: input,
    outputDir: tmp.path,
    filenameTemplate: name,
    seq: 0,
    usedNames: {},
    format: ExportFormat.png,
    shaders: registry ?? shaders,
    params: d,
    writeExif: false,
    watermarkConfig: watermark,
    watermarkCompositor: compositor,
  );

  group('缺 program：以 ShaderNotReady 失败', () {
    // 每个 shader 找一份用到它的文档
    final usedBy = <ShaderId, String>{};
    for (final e in docs.entries) {
      for (final id in GraphBuilder.build(e.value).shadersFor(Tap.full)) {
        usedBy.putIfAbsent(id, () => e.key);
      }
    }

    test('核心节点的 shader 都被覆盖', () {
      expect(
        usedBy.keys.toSet(),
        containsAll({
          ShaderId.develop,
          ShaderId.denoise,
          ShaderId.lensCorrect,
          ShaderId.perspective,
          ShaderId.localMask,
          ShaderId.sharpen,
          ShaderId.brush('spot_removal'),
          ShaderId.brush('dodge_burn'),
        }),
      );
    });

    for (final e in usedBy.entries) {
      test('${e.key.asset} 缺失（${e.value}）', () async {
        final without = shaders.without({e.key});
        final doc = docs[e.value]!;
        for (final purpose in [Purpose.viewport, Purpose.histogram, Purpose.export]) {
          await expectLater(
            renderAt(without, source, doc, width: 96, height: 64, purpose: purpose),
            throwsA(
              isA<ShaderNotReady>().having((x) => x.missing, 'missing', [e.key]),
            ),
            reason: '$purpose',
          );
        }
        await expectLater(
          export(doc, registry: without),
          throwsA(isA<ShaderNotReady>()),
        );
      });
    }

    test('文档用不到的 shader 缺失时照常渲染', () async {
      final without = shaders.without({
        ShaderId.denoise,
        ShaderId.lensCorrect,
        ShaderId.perspective,
        ShaderId.sharpen,
        ShaderId.localMask,
        for (final id in ShaderId.all)
          if (id.asset.contains('/brushes/')) id,
      });
      final r = await renderAt(without, source, docs['develop']!, width: 96, height: 64);
      expect(r.image.width, 96);
      r.dispose();
      final f = await export(docs['develop']!, registry: without, name: 'ok');
      expect(f.existsSync(), isTrue);
    });
  });

  group('节点执行失败：整次渲染失败', () {
    // 栅格尺寸声明比数据大：光栅化时越界。以前这个局部调整被跳过，其余照常输出
    final broken = AdjustmentParams(
      locals: [
        LocalAdjustment(
          id: 'broken',
          name: 'broken',
          mask: BrushMask(
            baseRaster: Uint8List(16),
            baseW: 64,
            baseH: 40,
            baseExtent: const [0, 0, kSrcW, kSrcH],
            baseGuideSpace: RasterGuideSpace.source,
          ),
          params: const LocalParams(exposure: 1),
        ),
      ],
    );

    test('预览渲染失败（调用方保留上一帧），不输出缺这个局部调整的图', () async {
      await expectLater(
        renderAt(shaders, source, broken, width: 96, height: 64),
        throwsA(anything),
      );
    });

    test('导出任务失败，不写文件', () async {
      await expectLater(export(broken, name: 'broken'), throwsA(anything));
      expect(File(p.join(tmp.path, 'broken.png')).existsSync(), isFalse);
    });
  });

  group('导出：水印合成失败让任务失败（§3.5.7）', () {
    Future<ui.Image> failing({
      required ui.Image fullResImage,
      required WatermarkConfig config,
      required Object? metadata,
    }) async => throw StateError('watermark failed');

    test('不导出没有水印的图', () async {
      await expectLater(
        export(
          AdjustmentParams.neutral,
          watermark: const WatermarkConfig(enabled: true),
          compositor: failing,
          name: 'wm',
        ),
        throwsA(isA<StateError>()),
      );
      expect(File(p.join(tmp.path, 'wm.png')).existsSync(), isFalse);
    });
  });

  group('uniform（S1：引擎的 uniform 缓冲不清零）', () {
    test('注册表给出的 shader：声明的 float 个数与 program 一致，已整块写 0', () {
      // newShader 在 debug 下断言个数正好；个数不对会抛 AssertionError / RangeError
      for (final id in ShaderId.all) {
        expect(() => shaders.shader(id), returnsNormally, reason: id.asset);
      }
    });

    test('声明的个数与 program 不一致时断言失败（反例）', () {
      // 把 develop（55 个 float）登记成 denoise（声明 4 个）
      final wrong = ShaderRegistry.of({ShaderId.denoise: shaders[ShaderId.develop]});
      expect(() => wrong.shader(ShaderId.denoise), throwsA(isA<AssertionError>()));
    });
  });
}
