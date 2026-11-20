import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/document/document.dart';
import '../../core/geometry/view_transform.dart';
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
  /// 正在显示的 tile（输出空间；`TileId.lod` = 金字塔层级，0 = 全尺寸）。可见的 tile 里可以有还没换成
  /// 当前文档内容的（旧的留到新的就绪再换，见 [HiResRenderNotifier]）
  final Map<TileId, ui.Image> tiles;

  /// 当前缩放对应的层级下，视口里可见的 tile 都已经是当前文档、当前源图的内容
  /// （性能脚本的「可见区域已经清晰」）
  final bool complete;

  const HiResRenderState({this.tiles = const {}, this.complete = false});

  /// 有 tile 的层级
  Set<int> get levels => {for (final t in tiles.keys) t.lod};
}

/// 超清按需渲染：按 zoom 所需的层级，**只渲染视口里看得见的 tile**。
///
/// tile 的身份是内容键（`TileKeyer`：键相同 ⇒ 像素相同），渲染结果放在这张图的渲染缓存里
/// （[renderCacheProvider]，按预算淘汰、先淘汰离视口远的）。所以（阶段 6 子步骤 g）：
/// - **文档变了不逐出**：只重画键变了的 tile（画一笔只有它碰到的 tile），旧的 tile 留在画面上，新的一批
///   全部就绪后一起换上去，不再先退回下面模糊的整图预览。拖滑块途中也照这样跟着画（一批画完再取最新的
///   文档，不半途而废）；
/// - **平移**回看过的地方、撤销 / 重做、改了又改回来：直接从缓存取，不动 GPU；平移时先补缓存里有的，
///   停下 200 ms 后再画没有的；
/// - 这里只留着正在显示的 tile（可见的，以及等着被替换的），别的都在缓存里。
///
/// 输出的几何变了（裁剪、旋转……）时 tile 的位置对不上新的画面，这时才全部逐出。画面上有内容过时的 tile、
/// 又没有人会来替换它们的时候也马上逐出（不在超清状态时文档变了、带着过时的 tile 退出超清、这一批画失败了）：
/// 旧内容不能一直盖在预览上。
/// 不写 developOutputProvider / renderedPreviewGenerationProvider
class HiResRenderNotifier extends Notifier<HiResRenderState> {
  /// 视口或源图变了就加一：进行中的一批在交出一个 tile 之后让位
  int _viewGen = 0;

  /// 文档变了就加一
  int _docGen = 0;
  bool _rendering = false;
  bool _pending = false;
  bool _filling = false;
  bool _fillAgain = false;
  bool _disposed = false;
  final _settle = Debouncer();

  DocRenderExecutor? _executor;
  ShaderRegistry? _executorShaders;

  /// [state] 里每个 tile 的内容键
  final _keys = <TileId, int>{};

  /// [state] 里的 tile 是按这份文档的输出几何摆的
  EditDocument? _shownDoc;

  /// [state] 里可能有内容不是当前文档 / 源图的 tile（等着被替换）
  bool _contentStale = false;

  /// 正在画的一批（[_schedule]）：结束时完成
  Completer<void>? _batch;

  /// 性能脚本用来关掉「整图预览让超清先画」作对照
  @visibleForTesting
  static bool debugPreviewYields = true;

  /// 可见区域此刻全被 tile 盖住（当前内容的，或者等着被替换的旧 tile），而且正在画一批：这一批结束时完成；
  /// 否则为 null。整图预览这时被 tile 挡着看不见，让它等这一批画完再画——两边同时画是在抢同一个 GPU，
  /// 看得见的那一个反而晚出来
  Future<void>? get coveringBatch {
    final batch = _batch;
    if (batch == null || !debugPreviewYields) return null;
    final t = _target();
    if (t == null || t.visible.isEmpty || !t.visible.every(state.tiles.containsKey)) return null;
    return batch.future;
  }

  /// 上一次文档变化时是不是在看原图（按住对比）
  bool _wasComparing = false;

  bool _comparing() =>
      ref.read(compareBypassProvider) || ref.read(compareViewModeProvider) == CompareViewMode.hold;

  @override
  HiResRenderState build() {
    ref.listen(hiResActiveProvider, (prev, next) {
      if (next && prev != true) _triggerRender();
      if (!next && prev == true) {
        // 正在画的一批让位（它的结果不再换上去）
        _viewGen++;
        // 留 2 s 再放（来回缩放时不闪）。有内容过时的 tile 时不留——不会再有人替换它们
        _contentStale ? _evictNow() : _evictLater();
      }
    });
    // 换了一张图：画面上的 tile 是上一张图的，不能留
    ref.listen(activeFilePathProvider, (prev, next) {
      if (prev != next) _evictNow();
    });
    ref.listen(hiResSourceProvider, (_, next) {
      _viewGen++;
      if (next == null) {
        _evictNow();
        return;
      }
      // 同一张图换了源图（例如换成质量更高的解码结果）：源图身份在键里，旧的 tile 的键都对不上了，
      // 照「文档变了」处理（留着，新的就绪再换）
      if (!ref.read(hiResActiveProvider)) {
        _evictNow();
        return;
      }
      _markContentStale();
      _triggerRender();
    });
    ref.listen(zoomScaleProvider, (prev, next) {
      if (prev != next && ref.read(hiResActiveProvider)) _onViewChanged();
    });
    // 平移：补渲染新露出来的 tile
    ref.listen(viewportTransformProvider, (_, _) {
      if (ref.read(hiResActiveProvider)) _onViewChanged();
    });
    ref.listen(hiResViewportSizeProvider, (prev, next) {
      if (prev != next && ref.read(hiResActiveProvider)) _onViewChanged();
    });
    ref.listen(hiResDisplaySizeProvider, (prev, next) {
      if (prev != next && ref.read(hiResActiveProvider)) _onViewChanged();
    });
    ref.listen(debouncedDocumentProvider, (prev, next) {
      if (identical(next, prev)) return;
      _docGen++;
      // 输出的几何变了：tile 的位置对不上新的画面，不能留着。按住对比原图 / 松开：要马上看到另一份
      // 文档，不能让这一份的 tile 盖在上面等新的画出来
      final shown = _shownDoc;
      final comparing = _comparing();
      // 不在超清状态（缩回去之后的宽限期里）：没有人会来替换这些 tile
      if (next == null ||
          (shown != null && next.chain != shown.chain) ||
          comparing != _wasComparing ||
          !ref.read(hiResActiveProvider)) {
        _evictNow();
      } else {
        _markContentStale();
      }
      _wasComparing = comparing;
      // 不等去抖：旧的 tile 还在画面上，尽快换成新的（拖滑块途中也画）
      if (ref.read(hiResActiveProvider)) _schedule();
    });
    ref.onDispose(() {
      _disposed = true;
      _settle.dispose();
      _disposeTiles(state.tiles.values);
    });
    return const HiResRenderState();
  }

  void _markStale() {
    if (state.complete) state = HiResRenderState(tiles: state.tiles);
  }

  /// 文档 / 源图变了：画面上的 tile 可能不是当前内容了（留着，新的一批就绪再换）
  void _markContentStale() {
    if (state.tiles.isNotEmpty) _contentStale = true;
    _markStale();
  }

  /// 视口变了：先把缓存里有的补上（不动 GPU），停下 200 ms 后再画没有的——画新 tile 的 pass 会和
  /// 平移 / 缩放的帧抢 GPU
  void _onViewChanged() {
    _viewGen++;
    // 新露出来的 tile 还没有：可见区域不再是「都清晰」
    if (state.complete) {
      final t = _target();
      if (t == null || !t.visible.every(state.tiles.containsKey)) _markStale();
    }
    _fillFromCache();
    _triggerRender();
  }

  void _triggerRender() {
    _settle.run(const Duration(milliseconds: 200), _schedule);
  }

  DocRenderExecutor _executorFor(ShaderRegistry shaders) {
    if (!identical(shaders, _executorShaders)) {
      _executor = DocRenderExecutor(shaders, cache: ref.read(renderCacheProvider));
      _executorShaders = shaders;
    }
    return _executor!;
  }

  /// 这一刻要显示什么：文档、源图、层级、可见的 tile
  ({EditDocument doc, ui.Image src, int level, List<TileId> visible, ui.Rect? focus})? _target() {
    if (!ref.read(hiResActiveProvider)) return null;
    final src = ref.read(hiResSourceProvider);
    final displaySize = ref.read(hiResDisplaySizeProvider);
    final doc = ref.read(debouncedDocumentProvider);
    if (src == null || displaySize == null || doc == null) return null;
    final zoom = ref.read(zoomScaleProvider);
    final dpr = ui.PlatformDispatcher.instance.views.first.devicePixelRatio;
    final out = doc.chain.outputSize;
    final fullOutSize = ui.Size(out.width.toDouble(), out.height.toDouble());
    final level = selectPyramidLevel(
      zoom: zoom,
      devicePixelRatio: dpr,
      displaySize: displaySize,
      fullOutSize: fullOutSize,
    );
    final layer = DocRenderExecutor.outputLayer(doc, DocPurpose.viewport, level);
    final viewportSize = ref.read(hiResViewportSizeProvider);
    final viewerMatrix = ref.read(viewportTransformProvider);
    final visible = visibleTiles(
      layer: layer,
      fullOutSize: fullOutSize,
      displaySize: displaySize,
      viewportSize: viewportSize,
      viewerMatrix: viewerMatrix,
    );
    final focus = ViewTransform(
      outputSize: fullOutSize,
      displaySize: displaySize,
      viewerMatrix: viewerMatrix,
      viewportSize: viewportSize,
    ).visibleOutputRect();
    return (doc: doc, src: src, level: level, visible: visible, focus: focus);
  }

  /// 把可见的、缓存里已经有的 tile 立刻补上（平移回看过的地方）。不画新的
  Future<void> _fillFromCache() async {
    if (_filling) {
      _fillAgain = true;
      return;
    }
    final t = _target();
    final shaders = ref.read(shaderRegistryProvider).value;
    if (t == null || shaders == null) return;
    // 都已经在画面上、而且没有等着被替换的：没有可补的
    if (state.complete && t.visible.every(state.tiles.containsKey)) return;
    _filling = true;
    _fillAgain = false;
    final viewGen = _viewGen, docGen = _docGen;
    final fresh = <TileId, ui.Image>{};
    final keys = <TileId, int>{};
    try {
      await _executorFor(shaders).renderTiles(
        DocRenderRequest(
          document: t.doc,
          purpose: DocPurpose.viewport,
          source: CanonicalSource(t.src, t.doc.source),
          outputLod: t.level,
        ),
        t.visible,
        (id, image) => fresh[id] = image,
        want: (id, key) {
          keys[id] = key;
          return _keys[id] != key || !state.tiles.containsKey(id);
        },
        cacheOnly: true,
      );
      if (_disposed || viewGen != _viewGen || docGen != _docGen) {
        _disposeTiles(fresh.values);
        return;
      }
      // 只填空位：等着被替换的旧 tile 由渲染的那一批一起换（不然同一屏里新旧参差）
      final add = <TileId, ui.Image>{};
      for (final e in fresh.entries) {
        if (state.tiles.containsKey(e.key)) {
          _disposeLater(e.value);
        } else {
          add[e.key] = e.value;
        }
      }
      if (add.isNotEmpty) _show(t.doc, add, keys);
      // 可见的都补齐了（平移回看过的地方）：已经清晰，不用等去抖之后的那一批来确认
      _settleOn(t.doc, t.visible, keys);
    } on DocRenderCancelled {
      _disposeTiles(fresh.values);
    } catch (e) {
      _disposeTiles(fresh.values);
      debugPrint('[HiResRender] cache fill failed: $e');
    } finally {
      _filling = false;
      if (_fillAgain && !_disposed) _fillFromCache();
    }
  }

  Future<void> _schedule() async {
    if (_rendering) {
      // 进行中的一批按它自己的规则结束（isCancelled），然后按最新的状态重排
      _pending = true;
      return;
    }
    final t = _target();
    if (t == null) return;
    ref.read(renderCacheProvider).setFocus(t.focus);
    final shaders = ref.read(shaderRegistryProvider).value;
    if (shaders == null) return; // shader 未就绪，下次触发再试

    _rendering = true;
    _pending = false;
    final batch = _batch = Completer<void>();
    final viewGen = _viewGen, docGen = _docGen;
    final dragging = ref.read(isUserDraggingSliderProvider);
    final visible = t.visible;
    final keys = <TileId, int>{};
    final fresh = <TileId, ui.Image>{};

    // 这一批里有没有「要替换掉画面上旧 tile」的：有就整批就绪后一起换；只是填空位时来一个显示一个
    bool? atomic;
    var rendered = 0;
    try {
      // 与预览同一张渲染图，输出 LOD = 金字塔层级；只画看得见、内容不是当前文档的 tile
      await _executorFor(shaders).renderTiles(
        DocRenderRequest(
          document: t.doc,
          purpose: DocPurpose.viewport,
          source: CanonicalSource(t.src, t.doc.source),
          outputLod: t.level,
          transient: dragging,
          isCancelled: () {
            if (_disposed) return true;
            // 视口、源图变了：画过至少一个 tile 之后让位（画好的已经在缓存里，重排后直接取）
            if (viewGen != _viewGen) return rendered > 0;
            // 文档变了：拖滑块途中的一批画完（否则每一步都被下一步打断，永远换不上去）；
            // 别的修改（画了一笔、撤销……）马上让位，没受影响的 tile 重排后从缓存取
            if (docGen != _docGen) return !dragging;
            return false;
          },
        ),
        visible,
        (id, image) {
          rendered++;
          atomic ??= visible.any((v) => state.tiles.containsKey(v) && _keys[v] != keys[v]);
          if (atomic!) {
            fresh[id] = image;
          } else if (_disposed || viewGen != _viewGen || docGen != _docGen) {
            image.dispose();
          } else {
            _show(t.doc, {id: image}, keys);
          }
        },
        want: (id, key) {
          keys[id] = key;
          return _keys[id] != key || !state.tiles.containsKey(id);
        },
      );
      if (_disposed) {
        _disposeTiles(fresh.values);
        return;
      }
      if (viewGen != _viewGen || (docGen != _docGen && !dragging)) {
        // 画完才发现过时了：都在缓存里，下一批会取到
        _disposeTiles(fresh.values);
        return;
      }
      if (fresh.isNotEmpty) _show(t.doc, fresh, keys);
      if (docGen == _docGen) _settleOn(t.doc, visible, keys);
    } on DocRenderCancelled {
      _disposeTiles(fresh.values);
    } catch (e) {
      _disposeTiles(fresh.values);
      debugPrint('[HiResRender] failed: $e');
      // 画不出来：过时的 tile 不能一直盖在预览上
      if (!_disposed && _contentStale) _evictNow();
    } finally {
      _rendering = false;
      if (identical(_batch, batch)) _batch = null;
      batch.complete();
      if (!_disposed && (_pending || viewGen != _viewGen || docGen != _docGen)) {
        _pending = false;
        _schedule();
      }
    }
  }

  /// 把 [images] 换到画面上（替换同一个 tile 的旧图）
  void _show(EditDocument doc, Map<TileId, ui.Image> images, Map<TileId, int> keys) {
    final tiles = Map<TileId, ui.Image>.from(state.tiles);
    for (final e in images.entries) {
      final old = tiles[e.key];
      tiles[e.key] = e.value;
      _keys[e.key] = keys[e.key]!;
      if (old != null) _disposeLater(old);
    }
    _shownDoc = doc;
    state = HiResRenderState(tiles: tiles);
  }

  /// 一批画完、状态是最新的：可见的 tile 都是当前内容。这时把不再需要的放掉（别的层级的、视口外的——
  /// 它们在缓存里，回来时直接取）
  void _settleOn(EditDocument doc, List<TileId> visible, Map<TileId, int> keys) {
    final keep = visible.toSet();
    final allCurrent = visible.every((v) => state.tiles.containsKey(v) && _keys[v] == keys[v]);
    if (!allCurrent) return;
    final tiles = <TileId, ui.Image>{};
    for (final e in state.tiles.entries) {
      if (keep.contains(e.key)) {
        tiles[e.key] = e.value;
      } else {
        _keys.remove(e.key);
        _disposeLater(e.value);
      }
    }
    _shownDoc = doc;
    _contentStale = false;
    state = HiResRenderState(tiles: tiles, complete: visible.isNotEmpty);
  }

  void _evictNow() {
    _disposeTiles(state.tiles.values);
    _keys.clear();
    _shownDoc = null;
    _contentStale = false;
    if (state.tiles.isNotEmpty || state.complete) state = const HiResRenderState();
  }

  /// 缩回低阈值后延迟放掉画面上的 tile（2 s 宽限，避免来回缩放时闪）。缓存不动：它有自己的预算
  void _evictLater() {
    final tiles = state.tiles;
    Future.delayed(const Duration(seconds: 2), () {
      if (_disposed) return;
      if (!ref.read(hiResActiveProvider) && identical(state.tiles, tiles)) _evictNow();
    });
  }

  void _disposeTiles(Iterable<ui.Image> tiles) {
    for (final img in tiles.toList()) {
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
