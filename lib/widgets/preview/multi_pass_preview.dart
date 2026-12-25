import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/document/document.dart';
import '../../render/gpu_warmup.dart';
import '../../render/graph/shader_registry.dart';
import '../../render/graph/v2/doc_executor.dart';
import '../../render/graph/v2/doc_lod.dart';
import '../../render/graph/v2/doc_purposes.dart';
import '../../state/providers.dart';
import '../../utils/shader_pass_util.dart';

/// 离屏整图预览：按 [purpose] 经新管线的执行器（[DocRenderExecutor]）渲染整图。裁剪编辑、左右对比、水印预览用；
/// 主预览不在这里（`ViewportRenderNotifier` + `ViewportBaseLayer`，阶段 6 子步骤 h）。
///
/// 输出 LOD 让长边不超过预览质量档位的边长（拖动中用更小的边长，[wholeImageLod]）。
/// 渲染失败（缺 shader、某个节点出错）时继续显示上一帧，不显示缺 pass 的结果
class MultiPassPreview extends ConsumerStatefulWidget {
  final ShaderRegistry shaders;

  /// 源图（预览代理或全尺寸 S0），覆盖规范空间 `[0, W]×[0, H]`
  final ui.Image sourceImage;
  final EditDocument document;

  /// [DocPurpose.viewport]、[DocPurpose.cropEditor] 或 [DocPurpose.compareBefore]
  final DocPurpose purpose;
  final int idleMaxEdge;
  final int draggingMaxEdge;

  const MultiPassPreview({
    super.key,
    required this.shaders,
    required this.sourceImage,
    required this.document,
    this.purpose = DocPurpose.viewport,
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

  /// 用这张图的渲染缓存（[renderCacheProvider]，与超清、直方图、蒙版显示共用）：调色、画一笔、撤销时
  /// 不用从头算
  late DocRenderExecutor _executor = DocRenderExecutor(widget.shaders, cache: ref.read(renderCacheProvider));

  /// 主预览：overlay 从它取输出图（修饰工具的涂抹示意）
  bool get _publishes => widget.purpose == DocPurpose.viewport;

  /// 渲染代数（「这一帧出来了」）：主预览和裁剪编辑都发；对比原图不发
  bool get _countsFrames => widget.purpose != DocPurpose.compareBefore;

  @override
  void initState() {
    super.initState();
    _runRender();
  }

  @override
  void didUpdateWidget(MultiPassPreview old) {
    super.didUpdateWidget(old);
    if (old.shaders != widget.shaders) {
      _executor = DocRenderExecutor(widget.shaders, cache: ref.read(renderCacheProvider));
    }
    if (old.sourceImage != widget.sourceImage) {
      // 换图后旧图的缓存由 renderCacheProvider 清掉（键里有源图身份，本来也不会再命中）
      _hasWarmedUp = false;
      if (_publishes) ref.read(developOutputProvider.notifier).update(null);
    }
    if (old.sourceImage != widget.sourceImage ||
        old.shaders != widget.shaders ||
        old.purpose != widget.purpose ||
        old.idleMaxEdge != widget.idleMaxEdge ||
        old.draggingMaxEdge != widget.draggingMaxEdge ||
        !identical(old.document, widget.document)) {
      _runRender();
    }
  }

  @override
  void dispose() {
    _rendered?.dispose();
    super.dispose();
  }

  Future<void> _runRender() async {
    if (_isRendering) {
      _pendingRender = true;
      return;
    }
    _isRendering = true;
    _pendingRender = false;

    // 与别的渲染的先后由调度器定（整图预览这一档：让可见的 tile 先画）
    final ticket = ref.read(renderSchedulerProvider).begin(RenderLane.preview);
    try {
      final gen = ++_generation;
      final src = widget.sourceImage;
      final doc = widget.document;

      final isDragging = ref.read(isUserDraggingSliderProvider);
      final maxEdge = isDragging ? widget.draggingMaxEdge : widget.idleMaxEdge;
      // 还什么都没有显示（刚打开这张图）：先出一帧「拖动途中」的画面，再换成正式的。带降噪的文档的正式渲染要先在
      // 全尺寸上降噪（执行器的 denoiseMode），手机上要等一两秒
      final draft = !isDragging && _rendered == null;

      final result = await _executor.render(
        DocRenderRequest(
          document: doc,
          purpose: widget.purpose,
          source: CanonicalSource(src, doc.source),
          outputLod: wholeImageLod(doc, widget.purpose, maxEdge),
          // 拖动途中的结果下一步就过时：在缓存里最先淘汰
          transient: isDragging || draft,
          // 正式的渲染可以很久（全尺寸降噪）：有新的修改在等就让位，算好的部分留在缓存里
          isCancelled: isDragging || draft ? null : () => _pendingRender || !mounted,
          pause: ticket.pause,
        ),
      );
      if (draft) _pendingRender = true;

      if (gen != _generation || !mounted) {
        result.dispose();
        return;
      }
      final old = _rendered;
      setState(() => _rendered = result.image);
      old?.dispose();
      if (_countsFrames && !_publishes) {
        ref.read(renderedPreviewGenerationProvider.notifier).increment();
      }
      if (!_publishes) return;

      // overlay（修饰工具的涂抹预览）从显示中的输出图取内容
      ref.read(developOutputProvider.notifier).update(result.image.clone());
      ref.read(lastRenderedDocumentProvider.notifier).set(doc);

      // 递增渲染代数，通知 overlay / 超清 / 性能脚本「这一帧已经出来了」
      ref.read(renderedPreviewGenerationProvider.notifier).increment();

      // 首次渲染后趁空闲按节点类型预热（内容不重要，只需一张纹理作 sampler）
      if (!_hasWarmedUp) {
        _hasWarmedUp = true;
        _runWarmup(result.image);
      }
      // 这张图第一帧正式的画面出来了：趁空闲把源图细一层的层级算好
      if (!draft && !isDragging && !identical(_levelWarmedFor, src)) {
        _levelWarmedFor = src;
        unawaited(_prewarmSourceLevel(src, doc));
      }
    } on DocRenderCancelled {
      // 让位给新的修改：下面的 finally 接着画
    } on DisposedImageException {
      // 纹理已 dispose，跳过本帧，等待下次渲染
      debugPrint('[MultiPassPreview] Skipped render: source image disposed');
    } catch (e, st) {
      // 缺 shader 或某个节点失败：保留上一帧，不显示缺 pass 的结果
      debugPrint('[MultiPassPreview] Render failed, keeping last frame: $e');
      debugPrint('$st');
    } finally {
      ticket.end();
      _isRendering = false;
      if (_pendingRender && mounted) {
        _pendingRender = false;
        _runRender();
      }
    }
  }

  /// 已经为哪张源图预热过细一层的层级（RAW 后台换成 AHD 时源图换了，再来一次）
  ui.Image? _levelWarmedFor;

  /// 源图比缩小图细一层的层级预先算好放进渲染缓存（[DocRenderExecutor.prewarmFinerLevel]）：文档第一次要
  /// 重采样（旋转、拉直……）时的整图预览、放大到 50% 上下的超清都读它，不预热的话那一次要等它从全尺寸的像素
  /// 缩小出来。换了图、或者这个预览不在了就停
  Future<void> _prewarmSourceLevel(ui.Image src, EditDocument doc) async {
    try {
      await _executor.prewarmFinerLevel(
        CanonicalSource(src, doc.source),
        isCancelled: () => !mounted || !identical(widget.sourceImage, src),
      );
    } on DocRenderCancelled {
      // 换图了
    } catch (e) {
      // 只是预热：失败了用到时照常现算
      debugPrint('[MultiPassPreview] source level prewarm failed: $e');
    }
  }

  void _runWarmup(ui.Image sample) {
    if (!mounted) return;

    ui.Image clone;
    try {
      clone = sample.clone();
    } catch (_) {
      return;
    }

    final tasks = buildWarmupTasks(shaders: widget.shaders, sample: clone);
    if (tasks.isEmpty) {
      clone.dispose();
      return;
    }
    unawaited(
      runWarmupChain(
        tasks,
        clone,
        isMounted: () => mounted,
        idle: () => ref.read(renderSchedulerProvider).idleFor(RenderScheduler.kIdleBeforePrefetch),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    ref.listen(isUserDraggingSliderProvider, (prev, next) {
      // 拖动结束：按静止时的 LOD 重算
      if (prev == true && next == false) _runRender();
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
