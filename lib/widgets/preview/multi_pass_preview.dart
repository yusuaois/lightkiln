import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../brushes/brush_manifest.dart';
import '../../core/models/adjustment_params.dart';
import '../../render/gpu_warmup.dart';
import '../../render/graph/purpose_table.dart';
import '../../render/graph/render_executor.dart';
import '../../render/graph/shader_registry.dart';
import '../../state/providers.dart';
import '../../utils/shader_pass_util.dart';

/// 离屏多 pass 预览：按 [purpose] 经 [RenderExecutor] 渲染整图
///
/// 渲染失败（缺 shader、某个 pass 出错）时继续显示上一帧，不显示缺 pass 的结果
class MultiPassPreview extends ConsumerStatefulWidget {
  final ShaderRegistry shaders;
  final ui.Image sourceImage;
  final AdjustmentParams params;

  /// [Purpose.viewport]、[Purpose.cropEditor] 或 [Purpose.compareBefore]
  final Purpose purpose;
  final int idleMaxEdge;
  final int draggingMaxEdge;

  const MultiPassPreview({
    super.key,
    required this.shaders,
    required this.sourceImage,
    required this.params,
    this.purpose = Purpose.viewport,
    this.idleMaxEdge = 2400,
    this.draggingMaxEdge = 800,
  });

  @override
  ConsumerState<MultiPassPreview> createState() => _MultiPassPreviewState();
}

class _MultiPassPreviewState extends ConsumerState<MultiPassPreview> {
  ui.Image? _rendered;
  int _generation = 0;

  bool _isRendering = false;
  bool _pendingRender = false;

  bool _hasWarmedUp = false;

  late RenderExecutor _executor = RenderExecutor(widget.shaders);

  /// 对比原图只显示，不更新 overlay 用的 develop 输出、画笔 hash 和渲染代数
  bool get _publishes => widget.purpose != Purpose.compareBefore;

  @override
  void initState() {
    super.initState();
    _runRender();
  }

  @override
  void didUpdateWidget(MultiPassPreview old) {
    super.didUpdateWidget(old);
    if (old.shaders != widget.shaders) {
      _executor.dispose();
      _executor = RenderExecutor(widget.shaders);
    }
    if (old.sourceImage != widget.sourceImage) {
      _executor.invalidateBrushLayers();
      _hasWarmedUp = false;
      if (_publishes) ref.read(developOutputProvider.notifier).update(null);
    }
    if (old.sourceImage != widget.sourceImage ||
        old.shaders != widget.shaders ||
        old.purpose != widget.purpose ||
        old.idleMaxEdge != widget.idleMaxEdge ||
        old.draggingMaxEdge != widget.draggingMaxEdge ||
        old.params != widget.params) {
      _runRender();
    }
  }

  @override
  void dispose() {
    _rendered?.dispose();
    _executor.dispose();
    super.dispose();
  }

  Future<void> _runRender() async {
    if (_isRendering) {
      _pendingRender = true;
      return;
    }
    _isRendering = true;
    _pendingRender = false;

    try {
      final gen = ++_generation;
      final src = widget.sourceImage;

      final isDragging = ref.read(isUserDraggingSliderProvider);
      final maxEdge = isDragging ? widget.draggingMaxEdge : widget.idleMaxEdge;

      // 若 widget.params 与 provider 不一致，listener 已先于 widget 重建触发
      // 跳过此帧等 didUpdateWidget
      if (brushManifests.any((m) {
        return (widget.params.brushMarks[m.id]?.length ?? 0) !=
            (ref.read(debouncedParamsProvider).brushMarks[m.id]?.length ?? 0);
      })) {
        _isRendering = false;
        return;
      }

      final result = await _executor.render(
        RenderRequest(
          document: widget.params,
          purpose: widget.purpose,
          source: src,
          lod: RenderLod.maxEdge(maxEdge),
          interactive: isDragging,
          keepComposed: _publishes,
        ),
      );

      if (gen != _generation || !mounted) {
        result.dispose();
        return;
      }
      final old = _rendered;
      setState(() => _rendered = result.image);
      old?.dispose();
      final composed = result.composed;
      if (!_publishes) return;

      // overlay 按画笔 id 订阅，hash 匹配时清除 committed preview
      ref
          .read(renderedBrushHashesProvider.notifier)
          .set(_executor.brushMarksHashes(widget.params));

      // 更新像素画笔合成之后的图，供 overlay 做笔画预览
      ref.read(developOutputProvider.notifier).update(composed);

      // 递增渲染代数，通知 preview_area 刷新 develop 输出
      ref.read(renderedPreviewGenerationProvider.notifier).increment();

      // 首次渲染后按节点类型后台预热（内容不重要，只需一张纹理作 sampler）
      if (!_hasWarmedUp) {
        _hasWarmedUp = true;
        final rendered = result.image;
        _runWarmup(composed ?? rendered, rendered.width, rendered.height);
      }
    } on DisposedImageException {
      // 纹理已 dispose，跳过本帧，等待下次渲染
      debugPrint('[MultiPassPreview] Skipped render: source image disposed');
    } catch (e, st) {
      // 缺 shader 或某个 pass 失败：保留上一帧，不显示缺 pass 的结果
      debugPrint('[MultiPassPreview] Render failed, keeping last frame: $e');
      debugPrint('$st');
    } finally {
      _isRendering = false;
      if (_pendingRender && mounted) {
        _pendingRender = false;
        _runRender();
      }
    }
  }

  void _runWarmup(ui.Image sample, int tw, int th) {
    if (!mounted) return;

    ui.Image clone;
    try {
      clone = sample.clone();
    } catch (_) {
      return;
    }

    final tasks = buildWarmupTasks(
      shaders: widget.shaders,
      sample: clone,
      targetWidth: math.max(1, tw),
      targetHeight: math.max(1, th),
    );
    if (tasks.isEmpty) {
      clone.dispose();
      return;
    }
    runWarmupChain(tasks, clone, isMounted: () => mounted);
  }

  @override
  Widget build(BuildContext context) {
    ref.listen(debouncedParamsProvider, (prev, next) {
      if (prev != next) _runRender();
    });
    ref.listen(isUserDraggingSliderProvider, (prev, next) {
      if (prev == true && next == false) {
        // 拖动结束：失效画笔增量缓存再重算
        _executor.invalidateBrushLayers();
        _runRender();
      }
    });
    // 任意画笔 marks 清零时：失效画笔缓存 + 置空 developOutput
    ref.listen(currentParamsNotifierProvider, (prev, next) {
      if (prev == null) return;
      final cleared = brushManifests.any((m) {
        return (next.brushMarks[m.id]?.length ?? 0) == 0 &&
            (prev.brushMarks[m.id]?.length ?? 0) > 0;
      });
      if (cleared) {
        _executor.invalidateBrushLayers();
        if (_publishes) ref.read(developOutputProvider.notifier).update(null);
      }
    });

    if (_rendered == null) {
      return const Center(
        child: SizedBox(
          width: 24,
          height: 24,
          child: CircularProgressIndicator(strokeWidth: 2),
        ),
      );
    }
    return SizedBox.expand(
      child: RawImage(image: _rendered, fit: BoxFit.fill),
    );
  }
}
