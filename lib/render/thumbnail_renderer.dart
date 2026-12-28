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
import '../services/debug/document_facts.dart';
import '../services/debug/error_log.dart';
import '../services/debug/file_facts.dart';
import '../services/lut/lut_library.dart';
import '../state/document/document_state.dart';
import '../state/image/image_state.dart';
import '../state/render/render_scheduler.dart';
import '../state/render/render_state.dart';
import '../utils/debouncer.dart';
import '../utils/monotonic.dart';

/// State of all thumbnails.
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

/// Renders thumbnails.
///
/// Key namespaces: `lut:name`, `preset:id` and `history:id`.
class ThumbnailRenderer extends Notifier<ThumbnailRenderState> {
  bool _disposed = false;
  int? _lastSourceKey;
  int _gen = 0;

  // LUT queue.
  final _lutQueue = <_LutTask>[];
  bool _lutRunning = false;

  // Requests waiting for something that is not ready.
  final _pendingLuts = <String, LutEntry>{};

  // Preset requests are debounced into batches and drawn one after the other.
  final _presetDebouncer = Debouncer();
  final _pendingPresets = <String, DevelopParams>{};
  final _presetQueue = <_PresetTask>[];
  bool _presetRunning = false;

  // Develop parameters last requested for each preset. They change with the settings that a preset
  // leaves to the photo.
  final _presetAsked = <String, DevelopParams>{};

  // Executor for LUT and preset thumbnails, recreated with the shader registry. Each thumbnail is a
  // derived document drawn once and not cached.
  DocRenderExecutor? _executor;

  DocRenderExecutor _executorFor(ShaderRegistry shaders) {
    final e = _executor;
    if (e != null && identical(e.shaders, shaders)) return e;
    return _executor = DocRenderExecutor(shaders);
  }

  // Executor for full thumbnails (history), which uses the render cache of this photo. Thumbnails
  // and the histogram usually share an LOD, so the current document comes from the cache, and other
  // history entries can use its retouch, warp and mask checkpoints.
  DocRenderExecutor? _fullExecutor;

  DocRenderExecutor _fullExecutorFor(ShaderRegistry shaders) {
    final e = _fullExecutor;
    if (e != null && identical(e.shaders, shaders)) return e;
    return _fullExecutor = DocRenderExecutor(shaders, cache: ref.read(renderCacheProvider));
  }

  // Full thumbnails are queued and drawn one after the other.
  final _fullQueue = <_FullTask>[];
  bool _fullRunning = false;

  /// When the last full thumbnail was done, on the monotonic clock ([monotonicNow]), or null.
  /// System time could be set back and delay the next one.
  Duration? _lastFull;

  /// Minimum interval between full thumbnails that arrive one by one, as after each commit while
  /// the history panel is open.
  static const fullThumbInterval = Duration(seconds: 1);

  @override
  ThumbnailRenderState build() {
    // ref.listen does not report the initial value. If the image is ready, set _lastSourceKey here;
    // otherwise the sourceKey checks in _processLutQueue and _renderPreset would discard every
    // result.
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

  // ---- Public API ----

  /// Requests a LUT thumbnail (serial queue).
  void requestWithLut(LutEntry entry) {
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
      ),
    );
    if (!_lutRunning) _processLutQueue();
  }

  /// Requests a preset thumbnail: how the preset looks on the current photo. [apply] is `applyTo`
  /// of the preset, which keeps settings such as exposure and white balance that it does not
  /// contain.
  ///
  /// Renders only global develop ([swatchDevelop]). Does nothing when the request has not changed
  /// or during a drag. Requests are debounced into batches.
  void request(String id, AdjustmentParams Function(AdjustmentParams current) apply) {
    final document = ref.read(documentProvider);
    if (_disposed || document.inTransaction) return;
    // The document is already the next photo but the image is still the previous one: wait for the
    // image.
    final shown = ref.read(imageNotifierProvider).value?.path;
    if (shown != null && document.path != null && shown != document.path) return;
    final develop = swatchDevelop(apply(document.doc?.v1Global ?? AdjustmentParams.neutral).toDevelop());
    final key = 'preset:$id';
    if (_presetAsked[key] == develop) return;
    _presetAsked[key] = develop;
    // The queued request is outdated.
    _presetQueue.removeWhere((t) => t.key == key);
    _pendingPresets[key] = develop;
    _presetDebouncer.run(const Duration(milliseconds: 100), () {
      _renderPresetBatch(Map.of(_pendingPresets));
    });
  }

  /// Requests a full thumbnail: the same render graph as the preview, at the coarsest level with a
  /// long edge of at least 240 ([DocPurpose.thumbnail]). The key is `namespace:id`, with a
  /// [namespace] such as `history`.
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

  /// Draws the queued full thumbnails. A batch, as when the history panel opens, is drawn without
  /// pauses. Single ones after that are limited to one per [fullThumbInterval], so that they do not
  /// compete with the preview and tiles for the GPU.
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
            continue; // while waiting, more may have arrived or the photo may have changed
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

  // LUT rendering.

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
        task.source,
        task.develop,
        lutNameA: task.entry.name,
      );
      if (_disposed || task.sourceKey != _lastSourceKey || gen != _gen) {
        result?.dispose();
        return;
      }
      if (result != null) _commit(task.key, result);
    } catch (e, st) {
      if (!_disposed && task.sourceKey == _lastSourceKey) {
        debugPrint('[Thumbnail] ${logName(task.entry.filePath)} failed: ${describeError(e, st)}');
      }
    } finally {
      state = state.copyWith(rendering: {...state.rendering}..remove(task.key));
      safe.dispose();
    }
  }

  // Preset rendering.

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

  /// Draws the queued preset thumbnails one by one and lets a frame through before each. A new
  /// photo redraws the whole batch, which would otherwise compete with the preview for the GPU. It
  /// also clears the queue and discards the one being drawn.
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
      // The source may have been disposed: drop this thumbnail and go on with the rest.
      safe = t.source.clone();
      final result = await _renderSwatch(t.shaders, safe, t.source, t.develop);
      if (stale()) {
        result?.dispose();
      } else if (result != null) {
        _commit(t.key, result);
      }
    } catch (e, st) {
      if (!stale()) debugPrint('[Thumbnail] preset failed: ${describeError(e, st)}');
    } finally {
      // An outdated task leaves the state alone: a new photo has already cleared it, and the same
      // key may be queued again.
      if (!stale()) state = state.copyWith(rendering: {...state.rendering}..remove(t.key));
      safe?.dispose();
    }
  }

  // Full rendering.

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
    // Background lane: waits for visible tiles and whole previews.
    final ticket = ref.read(renderSchedulerProvider).begin(RenderLane.background);
    try {
      await ticket.turn();
      if (_disposed || sourceKey != _lastSourceKey) return;
      final result = await _fullExecutorFor(shaders).render(
        DocRenderRequest(
          document: document,
          purpose: DocPurpose.thumbnail,
          // This handle is a clone of the preview source. Count it as the same source, so that the
          // cache matches.
          source: CanonicalSource(safe, document.source, identityOf: source),
          // History thumbnails are evicted first. The current document shares its entry with the
          // histogram and is not affected.
          transient: true,
          pause: ticket.pause,
        ),
      );
      if (_disposed || sourceKey != _lastSourceKey) {
        result.dispose();
        return;
      }
      _commit(key, result.image);
    } catch (e, st) {
      if (!_disposed && sourceKey == _lastSourceKey) {
        debugPrint('[Thumbnail] failed: ${describeFailedRender(e, st, document)}');
      }
    } finally {
      ticket.end();
      if (!_disposed) state = state.copyWith(rendering: {...state.rendering}..remove(key));
      safe.dispose();
    }
  }

  /// Removes all thumbnails with the given prefix.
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

  // LUT and preset thumbnails.

  /// Returns the document that shows a style on this photo.
  ///
  /// Keeps only global develop, without LUT B, geometry, local adjustments, retouch, denoise and
  /// sharpen, which do not show at this size. Presets (without [lutNameA]) keep their curves, LUTs
  /// do not.
  static EditDocument swatchDocument(
    SourceInfo source,
    DevelopParams develop, {
    String lutNameA = '',
  }) => EditDocument(source: source, develop: swatchDevelop(develop, lutNameA: lutNameA));

  /// Returns the develop parameters of [swatchDocument].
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

  /// Draws a LUT or preset thumbnail from [safe], a clone of the preview source [source]. The
  /// pixels of wide-range photos are attached to [source].
  Future<ui.Image?> _renderSwatch(
    ShaderRegistry shaders,
    ui.Image safe,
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
        source: CanonicalSource(safe, doc.source, identityOf: source),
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

  // ---- Retrying waiting requests ----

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

  // ---- Source changes ----

  int _sourceKey(ui.Image src) => identityHashCode(src);

  void _onSourceChanged() {
    final image = ref.read(imageNotifierProvider).value;
    if (image == null) return;
    final key = _sourceKey(image.uiImage);
    if (key == _lastSourceKey) return;
    // First call: record the key and keep the waiting requests.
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
  const _LutTask({
    required this.key,
    required this.entry,
    required this.source,
    required this.develop,
    required this.shaders,
    required this.sourceKey,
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
