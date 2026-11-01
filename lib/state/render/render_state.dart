import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../render/cache/lut_texture_cache.dart';
import '../../render/graph/shader_registry.dart';
import '../providers.dart';
import 'texture_notifier.dart';

/// 全部节点的 shader（[ShaderId.all]）。某个加载失败时，只有用到它的渲染以
/// [ShaderNotReady] 失败，其余照常
final shaderRegistryProvider = FutureProvider<ShaderRegistry>(
  (ref) => ShaderRegistry.load(ShaderId.all),
);

/// 启动时预加载所有 shader 文件到内存（CPU 侧），不执行 GPU PSO 创建
/// GPU 预热由 [MultiPassPreview] 在首次渲染后按节点类型逐帧触发
/// 应在 [E4pixApp.build] 中尽早 watch
final shaderWarmupProvider = FutureProvider<void>((ref) async {
  await ref.watch(shaderRegistryProvider.future);
});

/// 管道渲染完成计数器每次 full-pipeline 渲染产出新帧 +1
/// spot removal overlay 用它感知"已提交的笔画已管线合成完毕"，然后清除本地预览
class RenderedPreviewGenerationNotifier extends Notifier<int> {
  @override
  int build() => 0;
  void increment() => state++;
}

final renderedPreviewGenerationProvider =
    NotifierProvider<RenderedPreviewGenerationNotifier, int>(
      RenderedPreviewGenerationNotifier.new,
    );

/// 最后一次渲染完成时各画笔 marks 的哈希，按 [BrushLayerProvider.id] 索引
///
/// overlay 用此信号判断"包含本次描边的渲染是否已完成"——
/// 只有 hash 匹配时才清除 committed preview，避免被无关渲染误触发
///
/// 新画笔无需在此注册——[multi_pass_preview] 遍历活跃 provider
/// 自动收集所有 hash
class RenderedBrushHashesNotifier extends Notifier<Map<String, int>> {
  @override
  Map<String, int> build() => const <String, int>{};
  void set(Map<String, int> v) => state = v;
}

final renderedBrushHashesProvider =
    NotifierProvider<RenderedBrushHashesNotifier, Map<String, int>>(
      RenderedBrushHashesNotifier.new,
    );

/// Develop pass 输出快照（spot removal 激活时非空）
/// spot removal overlay 用它做笔画预览，替代原始未处理源图
///
/// 通过 [TextureNotifier] mixin 集中管理旧纹理的 dispose：
/// [update] 自动延迟一帧释放旧图，避免 GPU 并发冲突
/// 调用方无需手动管理生命周期
class DevelopOutputNotifier extends Notifier<ui.Image?> with TextureNotifier {
  @override
  ui.Image? build() => null;

  void update(ui.Image? newImage) => updateTexture(newImage);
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
      currentParamsNotifierProvider.select((p) => p.lutNameA),
    );
    final nameB = ref.watch(
      currentParamsNotifierProvider.select((p) => p.lutNameB),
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
