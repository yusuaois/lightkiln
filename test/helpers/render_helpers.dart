// 测试共用：加载真实的 shader 注册表，经 RenderExecutor 渲染
import 'dart:ui' as ui;

import 'package:e4pix/core/models/adjustment_params.dart';
import 'package:e4pix/render/graph/purpose_table.dart';
import 'package:e4pix/render/graph/render_executor.dart';
import 'package:e4pix/render/graph/shader_registry.dart';

/// 全部节点的 shader（flutter_tester 能加载并执行 FragmentProgram，见 S1）
Future<ShaderRegistry> loadShaderRegistry() async {
  final r = await ShaderRegistry.load(ShaderId.all);
  if (r.failures.isNotEmpty) {
    throw StateError('shader 加载失败：${r.failures}');
  }
  return r;
}

/// 按 [purpose] 渲染 [source]，工作尺寸 [width]×[height]（几何之前）
///
/// 不由调用方决定 LOD 的用途（导出、AI 输入……）走测试钩子 `debugLodOverride`
Future<RenderResult> renderAt(
  ShaderRegistry shaders,
  ui.Image source,
  AdjustmentParams params, {
  required int width,
  required int height,
  Purpose purpose = Purpose.viewport,
  bool keepComposed = false,
}) {
  final lod = RenderLod.size(width, height);
  final byCaller = purpose.spec.lod is LodByCaller;
  return RenderExecutor.renderOnce(
    shaders,
    RenderRequest(
      document: params,
      purpose: purpose,
      source: source,
      lod: byCaller ? lod : null,
      debugLodOverride: byCaller ? null : lod,
      keepComposed: keepComposed,
    ),
  );
}
