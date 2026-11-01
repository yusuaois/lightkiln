import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';

import '../../brushes/brush_manifest.dart';
import '../../brushes/shared/stamp/stamp_mark.dart';
import '../../core/geometry/geometry_chain.dart';
import '../../core/models/adjustment_params.dart';
import '../../core/models/crop_params.dart';
import '../../core/models/lens_correction_params.dart';
import '../../core/models/local_adjustment.dart';
import '../../core/models/mask_shape.dart';
import '../../core/models/perspective_params.dart';
import '../../utils/shader_pass_util.dart';
import '../brush/brush_layer_provider.dart';
import '../brush/brush_rasterizer.dart';
import '../cache/mask_cache.dart';
import '../crop_transform.dart';
import '../develop_uniforms.dart';
import '../homography.dart';
import 'intermediate_format.dart';
import 'purpose_table.dart';
import 'shader_registry.dart';

part 'nodes/source_node.dart';
part 'nodes/denoise_node.dart';
part 'nodes/lens_correct_node.dart';
part 'nodes/develop_node.dart';
part 'nodes/pixel_brush_node.dart';
part 'nodes/perspective_node.dart';
part 'nodes/crop_node.dart';
part 'nodes/local_mask_node.dart';
part 'nodes/sharpen_node.dart';

/// 节点类型。阶段 4 的节点内部包装现有的 pass，顺序也与旧管线相同：
/// 源 → 降噪 → 镜头 → develop → 像素画笔 → 透视 → 裁剪 → 局部调整 → 锐化
enum NodeKind {
  source,
  denoise,
  lensCorrect,
  develop,
  pixelBrushes,
  perspective,
  crop,
  localMask,
  sharpen,
}

/// 渲染图里的一个节点。是否出现只由文档决定（[GraphBuilder]）
sealed class RenderNode {
  const RenderNode();

  /// 在一份文档里唯一
  String get id;
  NodeKind get kind;

  /// 参数指纹：同一进程内，参数相同则相同
  int get fp;

  /// 这个节点需要的 shader；执行前全部检查，缺一个整次渲染就失败
  Set<ShaderId> get shaders;

  /// 执行。返回新图（调用方持有），或原样返回 [input]（不产生新图）。失败一律抛出
  Future<ui.Image> run(NodeContext ctx, ui.Image input);
}

/// 只从文档构建的渲染图（线性链）
@immutable
final class RenderGraph {
  final AdjustmentParams doc;
  final List<RenderNode> nodes;

  /// [Tap.composed] 截到第几个节点（不含）
  final int composedEnd;

  const RenderGraph(this.doc, this.nodes, this.composedEnd);

  List<RenderNode> nodesFor(Tap tap) => switch (tap) {
    Tap.full => nodes,
    Tap.composed => nodes.sublist(0, composedEnd),
  };

  int get fp =>
      Object.hashAll(nodes.map((n) => Object.hash(n.kind, n.id, n.fp)));

  bool has(NodeKind kind) => nodes.any((n) => n.kind == kind);

  Set<ShaderId> shadersFor(Tap tap) => {
    for (final n in nodesFor(tap)) ...n.shaders,
  };
}

/// 渲染需要、但不属于文档参数本身的资源：按文档里的 LUT 名、曲线解析出的纹理
@immutable
class RenderResources {
  final ui.Image? lutA;
  final int lutSizeA;
  final ui.Image? lutB;
  final int lutSizeB;
  final ui.Image? curve;

  const RenderResources({
    this.lutA,
    this.lutSizeA = 0,
    this.lutB,
    this.lutSizeB = 0,
    this.curve,
  });

  static const none = RenderResources();

  int get identity => Object.hash(
    identityHashCode(lutA),
    lutSizeA,
    identityHashCode(lutB),
    lutSizeB,
    identityHashCode(curve),
  );
}

/// 执行器跨次复用的缓存（[CachePolicy.shared]）
class RenderCaches {
  final develop = DevelopPassCache();
  final brushMasks = BrushMaskCache();
  final perspective = PerspectiveMatrixCache();

  /// 像素画笔图层：保留增量缓存，按画笔 id
  final brushLayers = <String, BrushLayerProvider>{};

  /// 源图变化等：让像素画笔的增量缓存失效
  void invalidateBrushLayers() {
    for (final p in brushLayers.values) {
      p.invalidate();
    }
  }

  void dispose() {
    develop.dispose();
    brushMasks.dispose();
    for (final p in brushLayers.values) {
      p.dispose();
    }
    brushLayers.clear();
  }
}

/// 一次渲染的执行上下文
final class NodeContext {
  final ShaderRegistry shaders;

  /// 原始源图（不是本节点的输入）
  final ui.Image source;

  /// 几何之前的工作尺寸
  final int workWidth;
  final int workHeight;
  final RenderResources resources;

  /// null = 不读写缓存（[CachePolicy.none]）
  final RenderCaches? caches;

  /// 交互中（拖滑块）：autoMask 允许沿用旧 guide
  final bool interactive;

  /// 这次渲染实际执行的几何（在工作尺寸上）：baseRaster 按它逐像素逆映射
  final GeometryChain geometry;

  /// 文档里有局部调整时才缓存 develop 结果（与旧管线相同）
  final bool cacheDevelop;

  /// 已执行节点的累计键（源图身份 + 工作尺寸 + 资源 + 各节点 fp）
  int chainKey;

  /// autoMask 的 guide（进入局部调整阶段时读回）
  Future<_AutoMaskGuide>? _guide;

  /// 不缓存时本次新建的画笔图层，渲染结束后释放
  final _oneShotLayers = <String, BrushLayerProvider>{};

  NodeContext({
    required this.shaders,
    required this.source,
    required this.workWidth,
    required this.workHeight,
    required this.resources,
    required this.caches,
    required this.interactive,
    required this.geometry,
    required this.cacheDevelop,
    required this.chainKey,
  });

  /// 进入局部调整阶段：文档里有 autoMask 笔画时，先从 [input]（裁剪之后、第一个局部调整
  /// 之前）读回 guide。之后 [input] 会被释放，所以在这里读
  Future<void> enterMaskStage(ui.Image input, {required bool needGuide}) async {
    if (needGuide) await (_guide = LocalMaskNode._readGuide(input, chainKey));
  }

  BrushLayerProvider brushLayer(String brushId) {
    final layers = caches?.brushLayers ?? _oneShotLayers;
    return layers.putIfAbsent(brushId, () {
      final m = brushManifests.firstWhere((m) => m.id == brushId);
      return m.layerFactory(shaders[ShaderId.brush(brushId)]);
    });
  }

  /// 释放本次渲染新建的临时资源
  void disposeTemporaries() {
    for (final p in _oneShotLayers.values) {
      p.dispose();
    }
    _oneShotLayers.clear();
  }
}
