import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/document/document.dart';
import '../core/models/adjustment_params.dart';
import '../core/models/rgb_curves.dart';
import '../core/models/v1_document_interop.dart';
import 'cache/lut_texture_cache.dart';
import 'graph/shader_registry.dart';
import 'graph/v2/doc_executor.dart';
import 'graph/v2/doc_purposes.dart';
import '../services/lut/lut_library.dart';
import '../state/document/document_state.dart';
import '../state/image/image_state.dart';
import '../state/render/render_scheduler.dart';
import '../state/render/render_state.dart';
import '../utils/debouncer.dart';
import '../utils/monotonic.dart';

/// 缩略图渲染的统一状态
@immutable
class ThumbnailRenderState {
  final Map<String, ui.Image> thumbs;
  final Set<String> rendering;
  const ThumbnailRenderState({
    this.thumbs = const {},
    this.rendering = const {},
  });

  ThumbnailRenderState copyWith({
    Map<String, ui.Image>? thumbs,
    Set<String>? rendering,
  }) => ThumbnailRenderState(
    thumbs: thumbs ?? this.thumbs,
    rendering: rendering ?? this.rendering,
  );
}

/// 通用缩略图渲染服务
///
/// key 命名空间：`lut:name` / `preset:id` / `history:id`
class ThumbnailRenderer extends Notifier<ThumbnailRenderState> {
  bool _disposed = false;
  int? _lastSourceKey;
  int _gen = 0;

  // LUT 队列
  final _lutQueue = <_LutTask>[];
  bool _lutRunning = false;

  // 依赖未就绪时的暂存请求
  final _pendingLuts = <String, LutEntry>{};

  // 预设批量防抖；一批排成队，一张接一张画
  final _presetDebouncer = Debouncer();
  final _pendingPresets = <String, DevelopParams>{};
  final _presetQueue = <_PresetTask>[];
  bool _presetRunning = false;

  // 每个预设上一次要的是哪一份调色：照片自己留着的那几项变了，要的就不一样了
  final _presetAsked = <String, DevelopParams>{};

  // 新管线的执行器，随 shader 注册表重建。LUT / 预设的色卡各是一份派生文档，只画一次，不进缓存
  DocRenderExecutor? _executor;

  DocRenderExecutor _executorFor(ShaderRegistry shaders) {
    final e = _executor;
    if (e != null && identical(e.shaders, shaders)) return e;
    return _executor = DocRenderExecutor(shaders);
  }

  // 全管线缩略图（历史记录）用这张图的渲染缓存：与直方图同一层（长边 ≥ 240 / 256 的最粗一层通常是同一个
  // LOD），当前文档的那一张直接从缓存取，别的历史记录也用得上修饰层、warp、蒙版的检查点
  DocRenderExecutor? _fullExecutor;

  DocRenderExecutor _fullExecutorFor(ShaderRegistry shaders) {
    final e = _fullExecutor;
    if (e != null && identical(e.shaders, shaders)) return e;
    return _fullExecutor = DocRenderExecutor(shaders, cache: ref.read(renderCacheProvider));
  }

  // 全管线缩略图排队，一张一张画
  final _fullQueue = <_FullTask>[];
  bool _fullRunning = false;

  /// 上一张全管线缩略图画完的时刻（单调时钟，[monotonicNow]；还没有画过时为 null）。不按系统时间记：系统时间
  /// 往回调之后，一张一张来的缩略图要等「[fullThumbInterval] + 调回去的那么久」才画（阶段 6 审查的收尾）
  Duration? _lastFull;

  /// 提交后一张一张来的全管线缩略图（历史面板开着时每次提交多一条记录）最多多久画一张
  static const fullThumbInterval = Duration(seconds: 1);

  @override
  ThumbnailRenderState build() {
    // ref.listen 不触发初始值：若 image 已就绪则手动初始化 _lastSourceKey，
    // 否则 _processLutQueue / _renderPreset 的 sourceKey 检查会丢弃所有渲染结果
    final initial = ref.read(imageNotifierProvider).value;
    if (initial != null && _lastSourceKey == null) {
      _lastSourceKey = _sourceKey(initial.uiImage);
    }

    ref.listen(imageNotifierProvider, (prev, next) {
      _onSourceChanged();
      if (next.hasValue && prev is AsyncLoading) _retryPending();
    });

    ref.listen(shaderRegistryProvider, (prev, next) {
      if (next.hasValue && prev is AsyncLoading) _retryPending();
    });
    ref.onDispose(() {
      _disposed = true;
      _presetDebouncer.dispose();
      for (final img in state.thumbs.values) {
        try {
          img.dispose();
        } catch (_) {}
      }
      _executor = null;
      _fullExecutor = null;
      _fullQueue.clear();
      _presetQueue.clear();
    });
    return const ThumbnailRenderState();
  }

  // ── 公开 API ──

  /// 带 LUT 纹理的缩略图（默认 60×40，串行队列）
  void requestWithLut(LutEntry entry, {int w = 60, int h = 40}) {
    final key = 'lut:${entry.name}';
    if (_disposed ||
        state.thumbs.containsKey(key) ||
        state.rendering.contains(key)) {
      return;
    }
    final image = ref.read(imageNotifierProvider).value;
    final shaders = ref.read(shaderRegistryProvider).value;
    if (image == null || shaders == null) {
      _pendingLuts[key] = entry;
      return;
    }

    state = state.copyWith(rendering: {...state.rendering, key});
    _lutQueue.add(
      _LutTask(
        key: key,
        entry: entry,
        source: image.uiImage,
        develop: ref.read(documentProvider).doc?.develop ?? DevelopParams.neutral,
        shaders: shaders,
        sourceKey: _sourceKey(image.uiImage),
        w: w,
        h: h,
      ),
    );
    if (!_lutRunning) _processLutQueue();
  }

  /// 预设缩略图：这个预设套到现在这张照片上的样子（[apply] 是预设的 `applyTo`：它没写的曝光、白平衡留着照片的），
  /// 只渲染全局调色（见 [swatchDevelop]）。要的和上一次一样时不重画，拖动中不画；首帧防抖批量触发
  void request(String id, AdjustmentParams Function(AdjustmentParams current) apply) {
    final document = ref.read(documentProvider);
    if (_disposed || document.inTransaction) return;
    // 文档已经换成下一张的、图还是上一张：等图到了再要
    final shown = ref.read(imageNotifierProvider).value?.path;
    if (shown != null && document.path != null && shown != document.path) return;
    final develop = swatchDevelop(apply(document.doc?.v1Global ?? AdjustmentParams.neutral).toDevelop());
    final key = 'preset:$id';
    if (_presetAsked[key] == develop) return;
    _presetAsked[key] = develop;
    // 还排着队的是旧的一份
    _presetQueue.removeWhere((t) => t.key == key);
    _pendingPresets[key] = develop;
    _presetDebouncer.run(const Duration(milliseconds: 100), () {
      _renderPresetBatch(Map.of(_pendingPresets));
    });
  }

  /// 全管线缩略图（[DocPurpose.thumbnail]，与预览同一张渲染图，长边 ≥ 240 的最粗一层）
  ///
  /// [namespace] = 键前缀（如 `history`），[id] = 唯一标识符，key 格式 `namespace:id`
  void requestFull(String namespace, String id, EditDocument document) {
    final key = '$namespace:$id';
    if (_disposed ||
        state.thumbs.containsKey(key) ||
        state.rendering.contains(key)) {
      return;
    }
    final image = ref.read(imageNotifierProvider).value;
    if (image == null) return;
    state = state.copyWith(rendering: {...state.rendering, key});
    _fullQueue.add(_FullTask(key, document, image.uiImage, _sourceKey(image.uiImage)));
    _pumpFull();
  }

  /// 全管线缩略图排队画。一次来一批的（打开历史面板）连着画；之后一张一张来的（面板开着时每次提交一条）
  /// 节流到 [fullThumbInterval] 一张：缩略图不该和预览、超清抢 GPU
  Future<void> _pumpFull() async {
    if (_fullRunning) return;
    _fullRunning = true;
    try {
      var burst = false;
      while (_fullQueue.isNotEmpty && !_disposed) {
        if (_fullQueue.length > 1) burst = true;
        if (!burst) {
          final last = _lastFull;
          final wait = last == null ? Duration.zero : fullThumbInterval - (monotonicNow() - last);
          if (wait > Duration.zero) {
            await Future<void>.delayed(wait);
            continue; // 等的时候可能又来了几张，或者换了图
          }
        }
        final t = _fullQueue.removeAt(0);
        await _renderFull(t.key, t.document, t.source, t.sourceKey);
        _lastFull = monotonicNow();
      }
    } finally {
      _fullRunning = false;
    }
  }

  // LUT 渲染

  void _processLutQueue() {
    if (_lutRunning || _lutQueue.isEmpty) return;
    _lutRunning = true;
    final gen = _gen;
    Future.doWhile(() async {
      if (_disposed || gen != _gen || _lutQueue.isEmpty) return false;
      final task = _lutQueue.removeAt(0);
      if (task.sourceKey != _lastSourceKey) {
        state = state.copyWith(
          rendering: {...state.rendering}..remove(task.key),
        );
        return _lutQueue.isNotEmpty;
      }
      await _renderLut(task, gen);
      return _lutQueue.isNotEmpty;
    }).whenComplete(() => _lutRunning = false);
  }

  Future<void> _renderLut(_LutTask task, int gen) async {
    await Future.delayed(const Duration(milliseconds: 50));
    if (_disposed || task.sourceKey != _lastSourceKey || gen != _gen) {
      state = state.copyWith(rendering: {...state.rendering}..remove(task.key));
      return;
    }
    final safe = task.source.clone();
    try {
      final lutTex = await LutTextureCache.instance.load(task.entry.name);
      if (_disposed ||
          task.sourceKey != _lastSourceKey ||
          gen != _gen ||
          lutTex == null) {
        state = state.copyWith(
          rendering: {...state.rendering}..remove(task.key),
        );
        return;
      }
      final result = await _renderSwatch(
        task.shaders,
        safe,
        task.develop,
        lutNameA: task.entry.name,
      );
      if (_disposed || task.sourceKey != _lastSourceKey || gen != _gen) {
        result?.dispose();
        return;
      }
      if (result != null) _commit(task.key, result);
    } catch (_) {
    } finally {
      state = state.copyWith(rendering: {...state.rendering}..remove(task.key));
      safe.dispose();
    }
  }

  // 预设渲染

  void _renderPresetBatch(Map<String, DevelopParams> batch) {
    final image = ref.read(imageNotifierProvider).value;
    final shaders = ref.read(shaderRegistryProvider).value;
    if (_disposed || image == null || shaders == null) return;
    final sourceKey = _sourceKey(image.uiImage);
    state = state.copyWith(rendering: {...state.rendering, ...batch.keys});
    _pendingPresets.removeWhere((k, _) => batch.containsKey(k));
    _presetQueue.addAll([
      for (final MapEntry(:key, :value) in batch.entries) _PresetTask(key, value, image.uiImage, shaders, sourceKey),
    ]);
    _pumpPresets();
  }

  /// 预设缩略图排队，一张接一张画，每张之前让出一帧：换照片时整批重画，一次全发出去会和预览抢 GPU。
  /// 换照片时队列清空，正在画的那一张丢掉
  Future<void> _pumpPresets() async {
    if (_presetRunning) return;
    _presetRunning = true;
    try {
      while (_presetQueue.isNotEmpty && !_disposed) {
        await Future<void>.delayed(const Duration(milliseconds: 16));
        if (_disposed || _presetQueue.isEmpty) break;
        await _renderPreset(_presetQueue.removeAt(0));
      }
    } finally {
      _presetRunning = false;
    }
  }

  Future<void> _renderPreset(_PresetTask t) async {
    bool stale() => _disposed || t.sourceKey != _lastSourceKey;
    if (stale()) return;
    ui.Image? safe;
    try {
      // 源图可能已经释放：这一张放掉，后面的照常画
      safe = t.source.clone();
      final result = await _renderSwatch(t.shaders, safe, t.develop);
      if (stale()) {
        result?.dispose();
      } else if (result != null) {
        _commit(t.key, result);
      }
    } catch (_) {
    } finally {
      // 过时的不碰状态：换照片时已经整个清掉，同一个键可能又排上了
      if (!stale()) state = state.copyWith(rendering: {...state.rendering}..remove(t.key));
      safe?.dispose();
    }
  }

  // 全管线渲染

  Future<void> _renderFull(
    String key,
    EditDocument document,
    ui.Image source,
    int sourceKey,
  ) async {
    await Future.delayed(const Duration(milliseconds: 16));
    if (_disposed || sourceKey != _lastSourceKey) {
      if (!_disposed) state = state.copyWith(rendering: {...state.rendering}..remove(key));
      return;
    }

    final shaders = ref.read(shaderRegistryProvider).value;
    if (shaders == null) {
      state = state.copyWith(rendering: {...state.rendering}..remove(key));
      return;
    }

    final safe = source.clone();
    // 后台一档：可见的 tile、整图预览在画的时候等它们画完（阶段 6 子步骤 h）
    final ticket = ref.read(renderSchedulerProvider).begin(RenderLane.background);
    try {
      await ticket.turn();
      if (_disposed || sourceKey != _lastSourceKey) return;
      final result = await _fullExecutorFor(shaders).render(
        DocRenderRequest(
          document: document,
          purpose: DocPurpose.thumbnail,
          // 这个句柄是预览那张源图的 clone：算同一份源图，缓存才对得上
          source: CanonicalSource(safe, document.source, identityOf: source),
          // 历史记录的缩略图：缓存里最先淘汰（当前文档的那一张与直方图是同一个条目，不受影响）
          transient: true,
          pause: ticket.pause,
        ),
      );
      if (_disposed || sourceKey != _lastSourceKey) {
        result.dispose();
        return;
      }
      _commit(key, result.image);
    } catch (_) {
    } finally {
      ticket.end();
      if (!_disposed) state = state.copyWith(rendering: {...state.rendering}..remove(key));
      safe.dispose();
    }
  }

  /// 移除指定前缀的所有缩略图
  void removeNamespace(String prefix) {
    final toRemove = state.thumbs.keys
        .where((k) => k.startsWith('$prefix:'))
        .toList();
    if (toRemove.isEmpty) return;
    final newThumbs = Map<String, ui.Image>.from(state.thumbs);
    for (final key in toRemove) {
      newThumbs.remove(key)?.dispose();
    }
    _presetAsked.removeWhere((k, _) => k.startsWith('$prefix:'));
    state = ThumbnailRenderState(
      thumbs: newThumbs,
      rendering: {...state.rendering}
        ..removeWhere((k) => k.startsWith('$prefix:')),
    );
  }

  // LUT / 预设缩略图

  /// 「这个风格在这张图上什么样」：只保留全局调色（develop），去掉 LUT B、几何、局部调整、修饰、
  /// 降噪和锐化（这么小看不出）。预设的（没有 [lutNameA]）带着它的曲线，LUT 的不带。
  /// 渲染这份派生文档的完整渲染图（只剩 develop）
  static EditDocument swatchDocument(
    SourceInfo source,
    DevelopParams develop, {
    String lutNameA = '',
  }) => EditDocument(source: source, develop: swatchDevelop(develop, lutNameA: lutNameA));

  /// [swatchDocument] 里的那份调色
  static DevelopParams swatchDevelop(DevelopParams develop, {String lutNameA = ''}) => develop.copyWith(
    lutNameA: lutNameA,
    lutIntensityA: lutNameA.isEmpty ? 0.0 : 1.0,
    lutNameB: '',
    lutIntensityB: 0.0,
    curves: lutNameA.isEmpty ? develop.curves : RgbCurves.identity,
    sharpenAmount: 0,
    denoiseLuma: 0,
    denoiseColor: 0,
  );

  Future<ui.Image?> _renderSwatch(
    ShaderRegistry shaders,
    ui.Image source,
    DevelopParams develop, {
    String lutNameA = '',
  }) async {
    final grid =
        ref.read(documentProvider).doc?.source ??
        SourceInfo(source.width, source.height);
    final doc = swatchDocument(grid, develop, lutNameA: lutNameA);
    final result = await _executorFor(shaders).render(
      DocRenderRequest(
        document: doc,
        purpose: DocPurpose.thumbnail,
        source: CanonicalSource(source, doc.source),
      ),
    );
    return result.image;
  }

  void _commit(String key, ui.Image img) {
    final old = state.thumbs[key];
    state = ThumbnailRenderState(
      thumbs: {...state.thumbs, key: img},
      rendering: {...state.rendering}..remove(key),
    );
    old?.dispose();
  }

  // ── 重试暂存请求 ──

  void _retryPending() {
    for (final entry in Map.of(_pendingLuts).entries) {
      _pendingLuts.remove(entry.key);
      requestWithLut(entry.value);
    }
    if (_pendingPresets.isNotEmpty) {
      _presetDebouncer.run(const Duration(milliseconds: 100), () {
        _renderPresetBatch(Map.of(_pendingPresets));
      });
    }
  }

  // ── 源图变更 ──

  int _sourceKey(ui.Image src) => identityHashCode(src);

  void _onSourceChanged() {
    final image = ref.read(imageNotifierProvider).value;
    if (image == null) return;
    final key = _sourceKey(image.uiImage);
    if (key == _lastSourceKey) return;
    // 首次初始化：仅记录 key，不清除暂存请求
    if (_lastSourceKey == null) {
      _lastSourceKey = key;
      return;
    }
    _lastSourceKey = key;
    _gen++;
    _fullQueue.clear();
    _lutQueue.clear();
    _lutRunning = false;
    _pendingLuts.clear();
    _presetDebouncer.cancel();
    _pendingPresets.clear();
    _presetQueue.clear();
    _presetAsked.clear();

    SchedulerBinding.instance.addPostFrameCallback((_) {
      if (_disposed) return;
      final old = Map<String, ui.Image>.from(state.thumbs);
      state = const ThumbnailRenderState();
      Future.delayed(const Duration(milliseconds: 300), () {
        for (final img in old.values) {
          try {
            img.dispose();
          } catch (_) {}
        }
      });
    });
  }
}

final thumbnailRendererProvider =
    NotifierProvider<ThumbnailRenderer, ThumbnailRenderState>(
      ThumbnailRenderer.new,
    );

class _FullTask {
  final String key;
  final EditDocument document;
  final ui.Image source;
  final int sourceKey;
  const _FullTask(this.key, this.document, this.source, this.sourceKey);
}

class _LutTask {
  final String key;
  final LutEntry entry;
  final ui.Image source;
  final DevelopParams develop;
  final ShaderRegistry shaders;
  final int sourceKey;
  final int w;
  final int h;
  const _LutTask({
    required this.key,
    required this.entry,
    required this.source,
    required this.develop,
    required this.shaders,
    required this.sourceKey,
    required this.w,
    required this.h,
  });
}

class _PresetTask {
  final String key;
  final DevelopParams develop;
  final ui.Image source;
  final ShaderRegistry shaders;
  final int sourceKey;
  const _PresetTask(this.key, this.develop, this.source, this.shaders, this.sourceKey);
}
