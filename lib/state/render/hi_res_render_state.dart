import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/document/document.dart';
import '../../render/graph/v2/doc_executor.dart';
import '../../render/graph/v2/doc_purposes.dart';
import '../../render/hi_res/hi_res_pyramid.dart';
import '../../utils/debouncer.dart';
import '../providers.dart';

@immutable
class HiResRenderState {
  /// 各层级渲染出的裁剪后输出（key = 层级，0 = 全尺寸）
  final Map<int, ui.Image> levels;
  const HiResRenderState({this.levels = const {}});
}

/// 超清按需分辨率渲染：按 zoom 所需层级跑管线（target = src ~/ 2^k），缓存各层级
///
/// 不写 developOutputProvider / renderedPreviewGenerationProvider
class HiResRenderNotifier extends Notifier<HiResRenderState> {
  int _gen = 0;
  bool _rendering = false;
  bool _pending = false;
  bool _disposed = false;

  /// [state] 里的层级都是用这张源图和这份参数渲染的（输入一变就全部逐出）
  ui.Image? _renderedSource;
  EditDocument? _renderedParams;
  final _settle = Debouncer();

  @override
  HiResRenderState build() {
    ref.listen(hiResActiveProvider, (prev, next) {
      if (next && prev != true) _triggerRender();
      if (!next && prev == true) _evict(immediate: false);
    });
    ref.listen(hiResSourceProvider, (_, _) {
      _invalidate();
      _triggerRender();
    });
    ref.listen(zoomScaleProvider, (prev, next) {
      if (prev != next && ref.read(hiResActiveProvider)) _triggerRender();
    });
    ref.listen(isUserDraggingSliderProvider, (prev, next) {
      if (prev == true && next == false) _triggerRender();
    });
    ref.listen(debouncedDocumentProvider, (prev, next) {
      if (identical(next, prev)) return;
      // 不在超清时也要逐出：缩回阈值以下后层级还会保留 2 s，期间改了参数再放大会复用旧层级
      _invalidate();
      if (ref.read(hiResActiveProvider)) _triggerRender();
    });
    ref.onDispose(() {
      _disposed = true;
      _settle.dispose();
      _disposeLevels(state.levels);
    });
    return const HiResRenderState();
  }

  /// 渲染输入（源图或参数）变了：进行中的渲染作废（结果到手后丢弃），已渲染的层级全部逐出。
  /// 以前参数在渲染途中变化时，渲染结束仍把旧参数的结果存进去，之后一直被当成当前结果复用
  void _invalidate() {
    _gen++;
    if (state.levels.isNotEmpty) _evict(immediate: true);
  }

  /// 延迟触发渲染：交互（缩放/平移/拖滑块）停止 200ms 后才真正渲染，
  /// 避免全尺寸 GPU 管线渲染与交互帧竞争导致掉帧。
  void _triggerRender() {
    _settle.run(const Duration(milliseconds: 200), _schedule);
  }

  Future<void> _schedule() async {
    if (_rendering) {
      _pending = true;
      return;
    }
    if (!ref.read(hiResActiveProvider)) return;
    if (ref.read(isUserDraggingSliderProvider)) return;
    final src = ref.read(hiResSourceProvider);
    if (src == null) return;
    final displaySize = ref.read(hiResDisplaySizeProvider);
    if (displaySize == null) return;

    final params = ref.read(debouncedDocumentProvider);
    if (params == null) return;
    final zoom = ref.read(zoomScaleProvider);
    final dpr = ui.PlatformDispatcher.instance.views.first.devicePixelRatio;
    final out = params.chain.outputSize;
    final fullOutSize = ui.Size(out.width.toDouble(), out.height.toDouble());
    final targetLevel = selectPyramidLevel(
      zoom: zoom,
      devicePixelRatio: dpr,
      displaySize: displaySize,
      fullOutSize: fullOutSize,
    );

    // 该层级已按当前源图和参数渲染过 → 复用
    if (state.levels.containsKey(targetLevel) &&
        identical(src, _renderedSource) &&
        identical(params, _renderedParams)) {
      return;
    }

    final shaders = ref.read(shaderRegistryProvider).value;
    if (shaders == null) return; // shader 未就绪，下次触发再试

    _rendering = true;
    _pending = false;
    final gen = ++_gen;
    try {
      // 与预览同一张渲染图，输出 LOD = 金字塔层级（每次从头算，阶段 6 才有缓存）
      final result = await DocRenderExecutor(shaders).render(
        DocRenderRequest(
          document: params,
          purpose: DocPurpose.viewport,
          source: CanonicalSource(src, params.source),
          outputLod: targetLevel,
          // 输入变了（_invalidate）就放弃：L0 一次要好几秒，画完也是过时的，还挡住预览的 pass
          isCancelled: () => _disposed || gen != _gen,
        ),
      );
      if (_disposed || gen != _gen) {
        result.dispose();
        return;
      }

      // 层级表里只放同一份输入的结果
      final sameInputs =
          identical(src, _renderedSource) && identical(params, _renderedParams);
      if (!sameInputs) _disposeLevels(state.levels);
      final levels = sameInputs
          ? Map<int, ui.Image>.from(state.levels)
          : <int, ui.Image>{};
      final old = levels[targetLevel];
      levels[targetLevel] = result.image;
      if (old != null) _disposeLater(old);
      state = HiResRenderState(levels: levels);
      _renderedSource = src;
      _renderedParams = params;
    } on DocRenderCancelled {
      // 输入变了：finally 里按最新的输入重排
    } catch (e) {
      debugPrint('[HiResRender] failed: $e');
    } finally {
      _rendering = false;
      if (_pending && !_disposed) {
        _pending = false;
        _schedule();
      }
    }
  }

  void _evict({required bool immediate}) {
    if (immediate) {
      _disposeLevels(state.levels);
      _clearLevels();
      return;
    }
    final levels = state.levels;
    if (levels.isEmpty) return;
    // 缩回低阈值后延迟逐出（2s 宽限，避免来回缩放反复重渲）
    Future.delayed(const Duration(seconds: 2), () {
      if (_disposed) return;
      if (!ref.read(hiResActiveProvider) && identical(state.levels, levels)) {
        _disposeLevels(state.levels);
        _clearLevels();
      }
    });
  }

  void _clearLevels() {
    state = const HiResRenderState();
    _renderedSource = null;
    _renderedParams = null;
  }

  void _disposeLevels(Map<int, ui.Image> levels) {
    for (final img in levels.values) {
      _disposeLater(img);
    }
  }

  void _disposeLater(ui.Image img) {
    SchedulerBinding.instance.addPostFrameCallback((_) {
      try {
        img.dispose();
      } catch (_) {}
    });
  }
}

final hiResRenderProvider =
    NotifierProvider<HiResRenderNotifier, HiResRenderState>(
      HiResRenderNotifier.new,
    );
