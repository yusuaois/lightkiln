import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/document/document.dart';
import '../../render/cache/lut_texture_cache.dart';
import '../../render/gpu_warmup.dart';
import '../../render/graph/shader_registry.dart';
import '../../render/tiles/tile_cache.dart';
import '../providers.dart';
import 'texture_notifier.dart';

/// Shaders of all nodes ([ShaderId.all]). When one fails to load, only renders that use it fail,
/// with [ShaderNotReady].
final shaderRegistryProvider = FutureProvider<ShaderRegistry>((ref) {
  // All rendering gets its shaders here, so install the hook that requests a frame before the first
  // render: released textures are only reclaimed in the next frame.
  installGpuFrameHook();
  return ShaderRegistry.load(ShaderId.all);
});

/// Render cache of the current photo, shared by the executors of the preview, tiles, histogram,
/// mask display, color picker and history thumbnails, and keyed by content.
///
/// Cleared when the source changes. Its entries would never hit again, so this only frees the
/// memory early.
final renderCacheProvider = Provider<TileCache>((ref) {
  final cache = TileCache();
  ref.listen(imageNotifierProvider.select((s) => s.value?.uiImage), (prev, next) {
    if (!identical(prev, next)) cache.clear();
  });
  ref.onDispose(cache.clear);
  return cache;
});

/// Loads all shader files into memory at startup without creating GPU pipelines. Watch it early in
/// [E4pixApp.build].
///
/// The GPU warm-up runs when idle after the first photo ([runWarmupChain]).
final shaderWarmupProvider = FutureProvider<void>((ref) async {
  await ref.watch(shaderRegistryProvider.future);
});

/// Counts frames of the base and the crop editor, but not of the original in a comparison.
///
/// Performance scripts wait for a frame with it. To tell whether a commit is on screen, use
/// [lastRenderedDocumentProvider].
class RenderedPreviewGenerationNotifier extends Notifier<int> {
  @override
  int build() => 0;
  void increment() => state++;
}

final renderedPreviewGenerationProvider =
    NotifierProvider<RenderedPreviewGenerationNotifier, int>(
      RenderedPreviewGenerationNotifier.new,
    );

/// Document of the last base render (`DocPurpose.viewport`), updated together with
/// developOutputProvider.
///
/// Overlays use it to see that the frame with a commit is there before they clear their temporary
/// preview.
class LastRenderedDocumentNotifier extends Notifier<EditDocument?> {
  @override
  EditDocument? build() => null;
  void set(EditDocument? v) => state = v;
}

final lastRenderedDocumentProvider =
    NotifierProvider<LastRenderedDocumentNotifier, EditDocument?>(
      LastRenderedDocumentNotifier.new,
    );

/// Output of the last base render (output space, preview level), used by the overlays of the
/// retouch tools while painting.
///
/// [TextureNotifier] owns the texture: [update] releases the old one a frame later, so callers have
/// nothing to dispose.
class DevelopOutputNotifier extends Notifier<ui.Image?> with TextureNotifier {
  ui.Image? _held;

  @override
  ui.Image? build() {
    // Release the last one too.
    ref.onDispose(() {
      try {
        _held?.dispose();
      } catch (_) {}
      _held = null;
    });
    return null;
  }

  void update(ui.Image? newImage) {
    _held = newImage;
    updateTexture(newImage);
  }
}

final developOutputProvider =
    NotifierProvider<DevelopOutputNotifier, ui.Image?>(
      DevelopOutputNotifier.new,
    );

// 1Hz ticker
final tickerProvider = StreamProvider<int>((ref) async* {
  int i = 0;
  while (true) {
    yield i++;
    await Future.delayed(const Duration(seconds: 1));
  }
});

// LUT
@immutable
class LutState {
  final ui.Image? textureA;
  final int sizeA;
  final String? nameA;
  final ui.Image? textureB;
  final int sizeB;
  final String? nameB;

  const LutState({
    this.textureA,
    this.sizeA = 0,
    this.nameA,
    this.textureB,
    this.sizeB = 0,
    this.nameB,
  });

  LutState copyWith({
    ui.Image? textureA,
    int? sizeA,
    String? nameA,
    ui.Image? textureB,
    int? sizeB,
    String? nameB,
    bool clearA = false,
    bool clearB = false,
  }) => LutState(
    textureA: clearA ? null : (textureA ?? this.textureA),
    sizeA: clearA ? 0 : (sizeA ?? this.sizeA),
    nameA: clearA ? null : (nameA ?? this.nameA),
    textureB: clearB ? null : (textureB ?? this.textureB),
    sizeB: clearB ? 0 : (sizeB ?? this.sizeB),
    nameB: clearB ? null : (nameB ?? this.nameB),
  );
}

class LutNotifier extends Notifier<LutState> {
  int _gen = 0;
  final _cache = LutTextureCache.instance;

  @override
  LutState build() {
    final nameA = ref.watch(
      documentProvider.select((s) => s.doc?.develop.lutNameA ?? ''),
    );
    final nameB = ref.watch(
      documentProvider.select((s) => s.doc?.develop.lutNameB ?? ''),
    );

    // Preloaded before the photo changes: a cache hit is applied synchronously, so nothing
    // flickers. Otherwise load and update later.
    final cachedA = nameA.isEmpty ? null : _cache.peek(nameA);
    final cachedB = nameB.isEmpty ? null : _cache.peek(nameB);

    final allHit =
        (nameA.isEmpty || cachedA != null) &&
        (nameB.isEmpty || cachedB != null);

    if (!allHit) {
      _loadAsync(nameA, nameB);
    }

    return LutState(
      textureA: cachedA?.texture,
      sizeA: cachedA?.size ?? 0,
      nameA: nameA.isEmpty ? null : nameA,
      textureB: cachedB?.texture,
      sizeB: cachedB?.size ?? 0,
      nameB: nameB.isEmpty ? null : nameB,
    );
  }

  Future<void> _loadAsync(String nameA, String nameB) async {
    final gen = ++_gen;
    final texA = nameA.isEmpty ? null : await _cache.load(nameA);
    if (gen != _gen) return;
    final texB = nameB.isEmpty ? null : await _cache.load(nameB);
    if (gen != _gen) return;

    state = LutState(
      textureA: texA?.texture,
      sizeA: texA?.size ?? 0,
      nameA: nameA.isEmpty ? null : nameA,
      textureB: texB?.texture,
      sizeB: texB?.size ?? 0,
      nameB: nameB.isEmpty ? null : nameB,
    );
  }
}

final lutNotifierProvider = NotifierProvider<LutNotifier, LutState>(
  LutNotifier.new,
);
