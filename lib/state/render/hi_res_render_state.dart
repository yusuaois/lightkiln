import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/document/document.dart';
import '../../render/graph/shader_registry.dart';
import '../../render/graph/v2/doc_executor.dart';
import '../../render/graph/v2/doc_purposes.dart';
import '../../render/hi_res/hi_res_pyramid.dart';
import '../../render/hi_res/hi_res_tiles.dart';
import '../../render/tiles/tile_id.dart';
import '../../utils/debouncer.dart';
import '../providers.dart';

@immutable
class HiResRenderState {
  /// 已渲染的 tile（输出空间；`TileId.lod` = 金字塔层级，0 = 全尺寸）。都是用当前的源图和文档
  /// 渲染的：输入一变全部逐出
  final Map<TileId, ui.Image> tiles;

  /// 当前缩放对应的层级下，视口里可见的 tile 都已渲染（性能脚本的「可见区域已经清晰」）
  final bool complete;

  const HiResRenderState({this.tiles = const {}, this.complete = false});

  /// 有 tile 的层级
  Set<int> get levels => {for (final t in tiles.keys) t.lod};
}

/// 超清的 tile 占用上限（标称字节，8 位 RGBA）。超过时先丢视口外、最久没用的。
/// Android 上离屏图实际占标称的 2 倍（S3）
int get _tileBudgetBytes =>
    defaultTargetPlatform == TargetPlatform.android ? 96 << 20 : 256 << 20;

/// 超清执行器的覆盖率缓存预算（可见区域的画笔覆盖率）
int get _coverageBudgetBytes =>
    defaultTargetPlatform == TargetPlatform.android ? 96 << 20 : 192 << 20;

/// 超清执行器的修饰层补丁、修复的膜的预算（标称字节；Android 上实际占 2 倍）
int get _patchBudgetBytes =>
    defaultTargetPlatform == TargetPlatform.android ? 64 << 20 : 192 << 20;
int get _membraneBudgetBytes =>
    defaultTargetPlatform == TargetPlatform.android ? 16 << 20 : 64 << 20;

/// 超清按需渲染：按 zoom 所需的层级，**只渲染视口里看得见的 tile**（阶段 6 子步骤 c；之前是把
/// 这一层整层渲染出来再切）。平移后补渲染新露出来的 tile，已有的留着。
///
/// 执行器带跨次缓存：修饰层的笔画补丁、修复的膜、可见区域的画笔覆盖率留着（规范层不整层保留，只算可见的
/// tile 要读的那一块），平移、改调色、画一笔局部画笔之后不用重算已有的修饰笔画，覆盖率只补画新的一笔。
///
/// 文档或源图一变，已渲染的 tile 全部逐出（退回下面的整图预览，再重新变清楚；「新 tile 就绪才
/// 替换」在子步骤 h）。不写 developOutputProvider / renderedPreviewGenerationProvider
class HiResRenderNotifier extends Notifier<HiResRenderState> {
  int _gen = 0;
  bool _rendering = false;
  bool _pending = false;
  bool _disposed = false;

  /// [state] 里的 tile 都是用这张源图和这份参数渲染的（输入一变就全部逐出）
  ui.Image? _renderedSource;
  EditDocument? _renderedParams;
  final _settle = Debouncer();

  DocRenderExecutor? _executor;
  ShaderRegistry? _executorShaders;

  /// tile 最近一次可见是第几次调度（淘汰时先丢最久没用的）
  final _lastUse = <TileId, int>{};
  int _clock = 0;

  @override
  HiResRenderState build() {
    ref.listen(hiResActiveProvider, (prev, next) {
      if (next && prev != true) _triggerRender();
      if (!next && prev == true) _evict(immediate: false);
    });
    ref.listen(hiResSourceProvider, (_, _) {
      _invalidate();
      // 源图身份变了，旧图的检查点和覆盖率不再有用
      _executor?.clearCache();
      _triggerRender();
    });
    ref.listen(zoomScaleProvider, (prev, next) {
      if (prev != next && ref.read(hiResActiveProvider)) _triggerRender();
    });
    // 平移：补渲染新露出来的 tile
    ref.listen(viewportTransformProvider, (_, _) {
      if (ref.read(hiResActiveProvider)) _triggerRender();
    });
    ref.listen(hiResViewportSizeProvider, (prev, next) {
      if (prev != next && ref.read(hiResActiveProvider)) _triggerRender();
    });
    ref.listen(hiResDisplaySizeProvider, (prev, next) {
      if (prev != next && ref.read(hiResActiveProvider)) _triggerRender();
    });
    ref.listen(isUserDraggingSliderProvider, (prev, next) {
      if (prev == true && next == false) _triggerRender();
    });
    ref.listen(debouncedDocumentProvider, (prev, next) {
      if (identical(next, prev)) return;
      // 不在超清时也要逐出：缩回阈值以下后 tile 还会保留 2 s，期间改了参数再放大会复用旧的
      _invalidate();
      if (ref.read(hiResActiveProvider)) _triggerRender();
    });
    ref.onDispose(() {
      _disposed = true;
      _settle.dispose();
      _disposeTiles(state.tiles);
      _executor?.dispose();
    });
    return const HiResRenderState();
  }

  /// 渲染输入（源图或参数）变了：进行中的渲染作废（结果到手后丢弃），已渲染的 tile 全部逐出。
  /// 以前参数在渲染途中变化时，渲染结束仍把旧参数的结果存进去，之后一直被当成当前结果复用
  void _invalidate() {
    _gen++;
    if (state.tiles.isNotEmpty) _evict(immediate: true);
  }

  /// 延迟触发渲染：交互（缩放/平移/拖滑块）停止 200ms 后才真正渲染，
  /// 避免 GPU 管线渲染与交互帧竞争导致掉帧。
  void _triggerRender() {
    _settle.run(const Duration(milliseconds: 200), _schedule);
  }

  DocRenderExecutor _executorFor(ShaderRegistry shaders) {
    if (!identical(shaders, _executorShaders)) {
      _executor?.dispose();
      _executor = DocRenderExecutor(
        shaders,
        cacheAcrossRenders: true,
        coverageBudgetBytes: _coverageBudgetBytes,
        patchBudgetBytes: _patchBudgetBytes,
        membraneBudgetBytes: _membraneBudgetBytes,
      );
      _executorShaders = shaders;
    }
    return _executor!;
  }

  Future<void> _schedule() async {
    if (_rendering) {
      // 进行中的渲染在交出下一个 tile 之后让位（isCancelled），然后按最新的视口重排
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
    final layer = DocRenderExecutor.outputLayer(params, DocPurpose.viewport, targetLevel);
    final visible = visibleTiles(
      layer: layer,
      fullOutSize: fullOutSize,
      displaySize: displaySize,
      viewportSize: ref.read(hiResViewportSizeProvider),
      viewerMatrix: ref.read(viewportTransformProvider),
    );

    // state 里只放同一份输入的结果
    final sameInputs = identical(src, _renderedSource) && identical(params, _renderedParams);
    if (!sameInputs && state.tiles.isNotEmpty) _evict(immediate: true);

    final stamp = ++_clock;
    for (final t in visible) {
      _lastUse[t] = stamp;
    }
    final missing = [
      for (final t in visible)
        if (!state.tiles.containsKey(t)) t,
    ];
    if (missing.isEmpty) {
      if (visible.isNotEmpty && !state.complete) {
        state = HiResRenderState(tiles: state.tiles, complete: true);
      }
      return;
    }

    final shaders = ref.read(shaderRegistryProvider).value;
    if (shaders == null) return; // shader 未就绪，下次触发再试

    _rendering = true;
    _pending = false;
    final gen = ++_gen;
    if (state.complete) state = HiResRenderState(tiles: state.tiles);
    final keep = visible.toSet();
    var delivered = 0;
    try {
      // 与预览同一张渲染图，输出 LOD = 金字塔层级；只画看得见、还没有的 tile
      await _executorFor(shaders).renderTiles(
        DocRenderRequest(
          document: params,
          purpose: DocPurpose.viewport,
          source: CanonicalSource(src, params.source),
          outputLod: targetLevel,
          // 输入变了（_invalidate）就放弃：画完也是过时的，还挡住预览的 pass。
          // 视口变了（_pending）：交出过 tile 之后让位，按新的视口重排（规范层那时已经在检查点里）
          isCancelled: () => _disposed || gen != _gen || (_pending && delivered > 0),
        ),
        missing,
        (id, image) {
          if (_disposed || gen != _gen) {
            image.dispose();
            return;
          }
          delivered++;
          final tiles = Map<TileId, ui.Image>.from(state.tiles);
          final old = tiles[id];
          tiles[id] = image;
          if (old != null) _disposeLater(old);
          _lastUse[id] = stamp;
          _trim(tiles, keep);
          _renderedSource = src;
          _renderedParams = params;
          state = HiResRenderState(tiles: tiles);
        },
      );
      if (!_disposed && gen == _gen && !_pending) {
        state = HiResRenderState(tiles: state.tiles, complete: true);
      }
    } on DocRenderCancelled {
      // 输入或视口变了：finally 里按最新的状态重排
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

  /// 超过预算时丢 tile：不丢 [keep]（这次调度可见的），其余最久没用的先丢
  void _trim(Map<TileId, ui.Image> tiles, Set<TileId> keep) {
    int bytes() => tiles.values.fold(0, (a, img) => a + img.width * img.height * 4);
    var total = bytes();
    if (total <= _tileBudgetBytes) return;
    final candidates = [
      for (final t in tiles.keys)
        if (!keep.contains(t)) t,
    ]..sort((a, b) => (_lastUse[a] ?? 0).compareTo(_lastUse[b] ?? 0));
    for (final t in candidates) {
      if (total <= _tileBudgetBytes) break;
      final img = tiles.remove(t)!;
      total -= img.width * img.height * 4;
      _lastUse.remove(t);
      _disposeLater(img);
    }
  }

  void _evict({required bool immediate}) {
    if (immediate) {
      _disposeTiles(state.tiles);
      _clearTiles();
      return;
    }
    final tiles = state.tiles;
    // 缩回低阈值后延迟逐出（2s 宽限，避免来回缩放反复重渲）
    Future.delayed(const Duration(seconds: 2), () {
      if (_disposed) return;
      if (!ref.read(hiResActiveProvider) && identical(state.tiles, tiles)) {
        _disposeTiles(state.tiles);
        _clearTiles();
        // 不在超清了：修饰层的补丁、膜、覆盖率、源图层级也放掉
        _executor?.clearCache();
      }
    });
  }

  void _clearTiles() {
    state = const HiResRenderState();
    _renderedSource = null;
    _renderedParams = null;
    _lastUse.clear();
  }

  void _disposeTiles(Map<TileId, ui.Image> tiles) {
    for (final img in tiles.values) {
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
