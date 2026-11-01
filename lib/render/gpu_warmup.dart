import 'dart:ui' as ui;

import 'package:flutter/widgets.dart';

import '../brushes/brush_manifest.dart';
import '../core/models/adjustment_params.dart';
import '../core/models/lens_correction_params.dart';
import '../core/models/local_adjustment.dart';
import '../core/models/local_params.dart';
import '../core/models/mask_shape.dart';
import '../core/models/perspective_params.dart';
import 'graph/purpose_table.dart';
import 'graph/render_executor.dart';
import 'graph/render_graph.dart';
import 'graph/shader_registry.dart';

/// 让某种节点出现在渲染图里的最小文档（develop 总在图里）
AdjustmentParams? _docWith(NodeKind kind) => switch (kind) {
  NodeKind.develop => AdjustmentParams.neutral,
  NodeKind.denoise => const AdjustmentParams(denoiseLuma: 10, denoiseColor: 10),
  NodeKind.lensCorrect => const AdjustmentParams(
    lensCorrection: LensCorrectionParams(
      distortionEnabled: true,
      distortionK1: 0.01,
      vignettingEnabled: true,
      vignettingK1: 0.1,
    ),
  ),
  NodeKind.perspective => const AdjustmentParams(
    perspective: PerspectiveParams(topLeftX: 0.01),
  ),
  NodeKind.localMask => const AdjustmentParams(
    locals: [
      LocalAdjustment(
        id: 'warmup',
        name: 'warmup',
        mask: LinearGradientMask(startX: 0, startY: 0, endX: 1, endY: 1),
        params: LocalParams(exposure: 0.1),
      ),
    ],
  ),
  NodeKind.sharpen => const AdjustmentParams(sharpenAmount: 10),
  // 源图和裁剪没有 shader；像素画笔按画笔各自预热
  NodeKind.source || NodeKind.crop || NodeKind.pixelBrushes => null,
};

/// 按节点类型构建有序预热任务：每种带 shader 的节点在 64×64 上真实执行一次
/// （走执行器，与真实渲染同一条代码）；像素画笔逐支调用自己的 warmup（128 个 dab 的批次）
///
/// shader 没加载成功的节点跳过（真正渲染时会以 [ShaderNotReady] 失败）
List<(String, Future<void> Function())> buildWarmupTasks({
  required ShaderRegistry shaders,
  required ui.Image sample,
  required int targetWidth,
  required int targetHeight,
}) {
  final tasks = <(String, Future<void> Function())>[];
  for (final kind in NodeKind.values) {
    final doc = _docWith(kind);
    if (doc == null) continue;
    tasks.add((
      kind.name,
      () async {
        final r = await RenderExecutor.renderOnce(
          shaders,
          RenderRequest(
            document: doc,
            purpose: Purpose.thumbnail,
            source: sample,
            lod: const RenderLod.size(64, 64),
          ),
        );
        r.dispose();
      },
    ));
  }
  for (final m in brushManifests) {
    final id = ShaderId(m.shaderAsset);
    if (!shaders.has(id)) continue;
    tasks.add((
      m.id,
      () async {
        final layer = m.layerFactory(shaders[id]);
        try {
          await layer.warmup(sample, targetWidth, targetHeight);
        } finally {
          layer.dispose();
        }
      },
    ));
  }
  return tasks;
}

/// Session 级守卫——整个 app 生命周期内只预热一次
bool _warmupDone = false;
bool _warmupRunning = false;

/// 递归 addPostFrameCallback 链——每帧执行一个任务，与 UI 光栅化错开
/// [devClone] 在链完成或提前终止时由内部 dispose
void runWarmupChain(
  List<(String, Future<void> Function())> tasks,
  ui.Image devClone, {
  required bool Function() isMounted,
  void Function()? onComplete,
}) {
  if (_warmupDone || _warmupRunning) {
    devClone.dispose();
    onComplete?.call();
    return;
  }
  _warmupRunning = true;
  _step(tasks, 0, devClone, isMounted: isMounted, onComplete: onComplete);
}

void _step(
  List<(String, Future<void> Function())> tasks,
  int index,
  ui.Image devClone, {
  required bool Function() isMounted,
  void Function()? onComplete,
}) {
  if (!isMounted()) {
    devClone.dispose();
    _warmupRunning = false;
    onComplete?.call();
    return;
  }
  WidgetsBinding.instance.addPostFrameCallback((_) async {
    if (!isMounted()) {
      devClone.dispose();
      _warmupRunning = false;
      onComplete?.call();
      return;
    }
    if (index >= tasks.length) {
      devClone.dispose();
      _warmupDone = true;
      _warmupRunning = false;
      onComplete?.call();
      return;
    }
    final (name, task) = tasks[index];
    try {
      debugPrint('[Warmup] $name (${index + 1}/${tasks.length})');
      await task();
    } catch (e) {
      debugPrint('[Warmup] $name failed: $e');
    }
    _step(
      tasks,
      index + 1,
      devClone,
      isMounted: isMounted,
      onComplete: onComplete,
    );
  });
}
