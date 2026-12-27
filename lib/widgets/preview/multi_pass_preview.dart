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
import '../../services/debug/document_facts.dart';
import '../../services/debug/error_log.dart';
import '../../state/providers.dart';
import '../../utils/shader_pass_util.dart';

/// Renders the whole image offscreen for [purpose] with [DocRenderExecutor]. Used for cropping,
/// split comparison and the watermark preview. The main preview uses `ViewportRenderNotifier` and
/// `ViewportBaseLayer` instead.
///
/// The output level keeps the long edge within the limit of the preview quality, which is smaller
/// during a drag ([wholeImageLod]). When a render fails (missing shader, failed node), the last
/// frame stays.
class MultiPassPreview extends ConsumerStatefulWidget {
  final ShaderRegistry shaders;

  /// Source image (preview proxy or full-size S0), covering `[0, W]×[0, H]` of canonical space.
  final ui.Image sourceImage;
  final EditDocument document;

  /// [DocPurpose.viewport], [DocPurpose.cropEditor] or [DocPurpose.compareBefore].
  final DocPurpose purpose;
  final int idleMaxEdge;
  final int draggingMaxEdge;

  /// Shown until the first frame.
  final Widget placeholder;

  const MultiPassPreview({
    super.key,
    required this.shaders,
    required this.sourceImage,
    required this.document,
    this.purpose = DocPurpose.viewport,
    this.idleMaxEdge = 2400,
    this.draggingMaxEdge = 800,
    this.placeholder = const Center(
      child: SizedBox.square(dimension: 24, child: CircularProgressIndicator(strokeWidth: 2)),
    ),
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

  /// Shares the render cache of the photo ([renderCacheProvider]) with tiles, histogram and masks,
  /// so that edits, strokes and undo do not render everything again.
  late DocRenderExecutor _executor = DocRenderExecutor(widget.shaders, cache: ref.read(renderCacheProvider));

  /// Main preview: overlays take its output image.
  bool get _publishes => widget.purpose == DocPurpose.viewport;

  /// Whether it advances the render generation ("this frame is ready"). The main preview and
  /// cropping do, the original in a comparison does not.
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
      // renderCacheProvider clears the cache of the old image. Its keys contain the identity of the
      // source, so nothing old can be hit.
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
    final doc = widget.document;

    // The scheduler orders it among other renders, after the visible tiles.
    final ticket = ref.read(renderSchedulerProvider).begin(RenderLane.preview);
    try {
      final gen = ++_generation;
      final src = widget.sourceImage;

      final isDragging = ref.read(isUserDraggingSliderProvider);
      final maxEdge = isDragging ? widget.draggingMaxEdge : widget.idleMaxEdge;
      // Nothing on screen yet: show a quick frame as in a drag first. The final render of a
      // document with denoise starts at full size, which takes seconds on a phone.
      final draft = !isDragging && _rendered == null;

      final result = await _executor.render(
        DocRenderRequest(
          document: doc,
          purpose: widget.purpose,
          source: CanonicalSource(src, doc.source),
          outputLod: wholeImageLod(doc, widget.purpose, maxEdge),
          // Obsolete with the next step: evicted first.
          transient: isDragging || draft,
          // A final render can take long (denoise at full size): yield to new changes. Finished
          // parts stay in the cache.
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

      // Retouch overlays take their preview from the displayed output.
      ref.read(developOutputProvider.notifier).update(result.image.clone());
      ref.read(lastRenderedDocumentProvider.notifier).set(doc);

      // Tell overlays, tiles and performance scripts that this frame is ready.
      ref.read(renderedPreviewGenerationProvider.notifier).increment();

      // After the first render, warm up node by node when idle. Any texture will do as sampler.
      if (!_hasWarmedUp) {
        _hasWarmedUp = true;
        _runWarmup(result.image, wide: CanonicalSource(src, doc.source).wide);
      }
      // The first real frame of this photo is done: compute the next finer level of the source
      // while idle.
      if (!draft && !isDragging && !identical(_levelWarmedFor, src)) {
        _levelWarmedFor = src;
        unawaited(_prewarmSourceLevel(src, doc));
      }
    } on DocRenderCancelled {
      // Yielded to a new change, which the finally block handles.
    } on DisposedImageException {
      // The texture is gone: skip this frame.
      debugPrint('[MultiPassPreview] Skipped render: source image disposed');
    } catch (e, st) {
      // A missing shader or failed node: keep the last frame instead of showing an incomplete one.
      debugPrint('[MultiPassPreview] Render failed, keeping last frame: ${describeFailedRender(e, st, doc)}');
    } finally {
      ticket.end();
      _isRendering = false;
      if (_pendingRender && mounted) {
        _pendingRender = false;
        _runRender();
      }
    }
  }

  /// Source for which the finer level is already prepared. Runs again when the source changes, as
  /// when a RAW file is replaced by its AHD decode.
  ui.Image? _levelWarmedFor;

  /// Computes the next finer level of the source into the render cache
  /// ([DocRenderExecutor.prewarmFinerLevel]). Previews that resample for the first time (rotate,
  /// straighten) and tiles near 50% zoom read it, and would otherwise wait while it is reduced from
  /// full size. Stops when the photo changes or this widget is gone.
  Future<void> _prewarmSourceLevel(ui.Image src, EditDocument doc) async {
    try {
      await _executor.prewarmFinerLevel(
        CanonicalSource(src, doc.source),
        isCancelled: () => !mounted || !identical(widget.sourceImage, src),
      );
    } on DocRenderCancelled {
      // The photo changed.
    } catch (e, st) {
      // Only a warm-up: computed on demand after a failure.
      debugPrint('[MultiPassPreview] source level prewarm failed: ${describeError(e, st)}');
    }
  }

  void _runWarmup(ui.Image sample, {required bool wide}) {
    if (!mounted) return;

    ui.Image clone;
    try {
      clone = sample.clone();
    } catch (_) {
      return;
    }

    final tasks = buildWarmupTasks(shaders: widget.shaders, sample: clone, wide: wide);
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
        wide: wide,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    ref.listen(isUserDraggingSliderProvider, (prev, next) {
      // The drag has ended: render again at the idle level.
      if (prev == true && next == false) _runRender();
    });

    if (_rendered == null) return widget.placeholder;
    return SizedBox.expand(
      child: RawImage(image: _rendered, fit: BoxFit.fill),
    );
  }
}
