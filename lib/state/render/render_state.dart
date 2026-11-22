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

/// 全部节点的 shader（[ShaderId.all]）。某个加载失败时，只有用到它的渲染以
/// [ShaderNotReady] 失败，其余照常
final shaderRegistryProvider = FutureProvider<ShaderRegistry>((ref) {
  // 渲染都从这里拿 shader：在第一次渲染之前装好「请求出一帧」的钩子（已释放的纹理到下一帧才回收）
  installGpuFrameHook();
  return ShaderRegistry.load(ShaderId.all);
});

/// 当前这张图的渲染缓存（阶段 6 子步骤 g）：预览、超清、直方图、蒙版显示、取色器、历史缩略图的执行器共用
/// 一份，按内容键存取（同一份文档在同一 LOD 下的结果，谁先算出来别人都能用）。
///
/// 换源图时清空。键里有源图身份，旧图的条目本来就不会再命中，清空只是把内存马上还回去
final renderCacheProvider = Provider<TileCache>((ref) {
  final cache = TileCache();
  ref.listen(imageNotifierProvider.select((s) => s.value?.uiImage), (prev, next) {
    if (!identical(prev, next)) cache.clear();
  });
  ref.onDispose(cache.clear);
  return cache;
});

/// 启动时预加载所有 shader 文件到内存（CPU 侧），不执行 GPU PSO 创建
/// GPU 预热由 [MultiPassPreview] 在首次渲染后按节点类型逐帧触发
/// 应在 [E4pixApp.build] 中尽早 watch
final shaderWarmupProvider = FutureProvider<void>((ref) async {
  await ref.watch(shaderRegistryProvider.future);
});

/// 整图预览渲染完成计数器：主预览或裁剪编辑每出一帧 +1（对比原图不计）。
/// 性能脚本用它等「这一帧出来了」；overlay 判断提交是否已上屏用 [lastRenderedDocumentProvider]
class RenderedPreviewGenerationNotifier extends Notifier<int> {
  @override
  int build() => 0;
  void increment() => state++;
}

final renderedPreviewGenerationProvider =
    NotifierProvider<RenderedPreviewGenerationNotifier, int>(
      RenderedPreviewGenerationNotifier.new,
    );

/// 最后一次主预览（`DocPurpose.viewport`）渲染的文档，与 developOutputProvider 同时更新。
/// overlay 用它判断「包含这次提交的那一帧是否已经出来」，再清掉自己的临时预览
class LastRenderedDocumentNotifier extends Notifier<EditDocument?> {
  @override
  EditDocument? build() => null;
  void set(EditDocument? v) => state = v;
}

final lastRenderedDocumentProvider =
    NotifierProvider<LastRenderedDocumentNotifier, EditDocument?>(
      LastRenderedDocumentNotifier.new,
    );

/// 最近一次整图预览的输出（输出空间，预览 LOD）
/// 修饰工具的 overlay 用它做涂抹中的临时预览
///
/// 通过 [TextureNotifier] mixin 集中管理旧纹理的 dispose：
/// [update] 自动延迟一帧释放旧图，避免 GPU 并发冲突
/// 调用方无需手动管理生命周期
class DevelopOutputNotifier extends Notifier<ui.Image?> with TextureNotifier {
  ui.Image? _held;

  @override
  ui.Image? build() {
    // 最后那一张也要放掉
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

    // 缓存命中则同步构造（切图前已预加载，命中即不闪）；未命中则异步加载后更新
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
