import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';

import '../../brushes/brush_manifest.dart';
import '../../core/geometry/geometry_chain.dart';
import '../../core/models/adjustment_params.dart';
import '../../core/models/geometry_adapter.dart';
import '../../core/models/rgb_curves.dart';
import '../cache/lut_texture_cache.dart';
import '../curve_baker.dart';
import 'graph_builder.dart';
import 'pass_manifest.dart';
import 'purpose_table.dart';
import 'render_graph.dart';
import 'shader_registry.dart';

/// 渲染分辨率：几何之前的工作尺寸（旧管线在这个尺寸上跑完所有 pass，再裁剪）
sealed class RenderLod {
  const RenderLod();

  /// 指定宽高（会拉伸到这个尺寸，与旧调用方一致）
  const factory RenderLod.size(int width, int height) = _LodSize;

  /// 长边不超过 [maxEdge]，源图更小时不放大
  const factory RenderLod.maxEdge(int maxEdge) = _LodMaxEdge;

  /// 金字塔层级 k：源图尺寸 ~/ 2^k
  const factory RenderLod.level(int level) = _LodLevel;

  ({int width, int height}) resolve(int srcW, int srcH);
}

final class _LodSize extends RenderLod {
  final int width;
  final int height;
  const _LodSize(this.width, this.height);
  @override
  ({int width, int height}) resolve(int srcW, int srcH) =>
      (width: width, height: height);
}

final class _LodMaxEdge extends RenderLod {
  final int maxEdge;
  const _LodMaxEdge(this.maxEdge);
  @override
  ({int width, int height}) resolve(int srcW, int srcH) {
    final longest = math.max(srcW, srcH);
    final scale = longest > maxEdge ? maxEdge / longest : 1.0;
    return (width: (srcW * scale).round(), height: (srcH * scale).round());
  }
}

final class _LodLevel extends RenderLod {
  final int level;
  const _LodLevel(this.level);
  @override
  ({int width, int height}) resolve(int srcW, int srcH) =>
      (width: srcW >> level, height: srcH >> level);
}

@immutable
class RenderRequest {
  /// 当前文档；用途可能渲染由它派生的另一份文档（见 [PurposeSpec.document]）
  final AdjustmentParams document;
  final Purpose purpose;
  final ui.Image source;

  /// 只有 [LodByCaller] 的用途可以给；其余用途由用途表决定
  final RenderLod? lod;

  /// 交互中（拖滑块）：autoMask 允许沿用旧 guide
  final bool interactive;

  /// 另外返回 [Tap.composed] 处的图（预览 overlay 做笔画预览用）。不改变执行哪些节点
  final bool keepComposed;

  /// 测试钩子：给不由调用方决定 LOD 的用途（例如导出）指定 LOD，做同 LOD 像素对比
  final RenderLod? debugLodOverride;

  const RenderRequest({
    required this.document,
    required this.purpose,
    required this.source,
    this.lod,
    this.interactive = false,
    this.keepComposed = false,
    @visibleForTesting this.debugLodOverride,
  });
}

/// 渲染结果：图像都归调用方所有
class RenderResult {
  final ui.Image image;

  /// [RenderRequest.keepComposed] 时的 [Tap.composed] 图
  final ui.Image? composed;
  final PassManifest manifest;

  /// [image] 所在的空间
  final GeoSpace space;

  const RenderResult({
    required this.image,
    required this.composed,
    required this.manifest,
    required this.space,
  });

  void dispose() {
    image.dispose();
    composed?.dispose();
  }
}

/// 渲染执行器：一切渲染都从这里走
///
/// [render] 只接受文档 + 用途；渲染图由 [GraphBuilder] 只从文档构建，shader 只从
/// [ShaderRegistry] 取。缺 program 时以 [ShaderNotReady] 失败；任何节点执行失败整次渲染失败，
/// 不会输出缺了某个 pass 的结果
class RenderExecutor {
  final ShaderRegistry shaders;

  RenderCaches? _caches;
  final _curves = _CurveTextures();
  bool _disposed = false;

  RenderExecutor(this.shaders);

  /// 只渲染一次：用完即释放执行器
  static Future<RenderResult> renderOnce(
    ShaderRegistry shaders,
    RenderRequest request,
  ) async {
    final executor = RenderExecutor(shaders);
    try {
      return await executor.render(request);
    } finally {
      executor.dispose();
    }
  }

  /// 不执行，只给出这份文档在这个用途下的清单（debug 断言、契约测试用）
  static PassManifest plan(
    AdjustmentParams document,
    Purpose purpose, {
    ({int width, int height}) lod = (width: 0, height: 0),
  }) {
    final spec = purpose.spec;
    final graph = GraphBuilder.build(spec.document(document));
    return _manifestOf(graph, spec.tap, purpose, lod);
  }

  static PassManifest _manifestOf(
    RenderGraph graph,
    Tap tap,
    Purpose purpose,
    ({int width, int height}) lod,
  ) => PassManifest(
    purpose: purpose,
    graphFp: graph.fp,
    nodes: List.unmodifiable([
      for (final n in graph.nodesFor(tap)) ManifestNode(n.id, n.kind, n.fp),
    ]),
    tap: tap,
    lod: lod,
  );

  Future<RenderResult> render(RenderRequest req) async {
    assert(!_disposed, 'RenderExecutor used after dispose');
    final spec = req.purpose.spec;
    final doc = spec.document(req.document);
    final graph = GraphBuilder.build(doc);
    final nodes = graph.nodesFor(spec.tap);

    // 开始前检查图里所有节点的 shader：缺一个整次渲染失败，不跳过任何 pass
    final missing = shaders.missing(graph.shadersFor(spec.tap));
    if (missing.isNotEmpty) throw ShaderNotReady(missing);

    final lod = _resolveLod(spec, req);
    final resources = await _resolveResources(doc);
    final caches = spec.cache == CachePolicy.shared
        ? (_caches ??= RenderCaches())
        : null;
    final ctx = NodeContext(
      shaders: shaders,
      source: req.source,
      workWidth: lod.width,
      workHeight: lod.height,
      resources: resources.resources,
      caches: caches,
      interactive: req.interactive,
      geometry: GeometryChain.of(
        SourceInfo(lod.width, lod.height),
        doc.geometry.copyWith(
          lens: graph.has(NodeKind.lensCorrect) ? null : LensGeometry.none,
          perspective: graph.has(NodeKind.perspective)
              ? null
              : PerspectiveGeometry.none,
        ),
      ),
      cacheDevelop: graph.has(NodeKind.localMask),
      chainKey: Object.hash(
        identityHashCode(req.source),
        lod.width,
        lod.height,
        resources.resources.identity,
      ),
    );

    ui.Image current = req.source;
    bool owned = false;
    ui.Image? composed;
    final executed = <ManifestNode>[];
    var maskStage = false;
    try {
      for (var i = 0; i < nodes.length; i++) {
        final node = nodes[i];
        if (node is LocalMaskNode && !maskStage) {
          maskStage = true;
          await ctx.enterMaskStage(
            current,
            needGuide: nodes.any((n) => n is LocalMaskNode && n.needsGuide),
          );
        }
        final out = await node.run(ctx, current);
        if (!identical(out, current)) {
          if (owned) current.dispose();
          current = out;
          owned = true;
        }
        ctx.chainKey = Object.hash(ctx.chainKey, node.kind, node.fp);
        executed.add(ManifestNode(node.id, node.kind, node.fp));
        if (req.keepComposed && i == graph.composedEnd - 1) {
          composed = current.clone();
        }
      }
      if (!owned) {
        current = current.clone();
        owned = true;
      }
    } catch (_) {
      if (owned) current.dispose();
      composed?.dispose();
      rethrow;
    } finally {
      ctx.disposeTemporaries();
      resources.release();
    }

    final manifest = PassManifest(
      purpose: req.purpose,
      graphFp: graph.fp,
      nodes: List.unmodifiable(executed),
      tap: spec.tap,
      lod: lod,
    );
    assert(
      manifest.sameGraphAs(_manifestOf(graph, spec.tap, req.purpose, lod)),
      '执行的节点与渲染图不一致：$manifest',
    );
    return RenderResult(
      image: current,
      composed: composed,
      manifest: manifest,
      space: spec.space(doc),
    );
  }

  ({int width, int height}) _resolveLod(PurposeSpec spec, RenderRequest req) {
    final w = req.source.width, h = req.source.height;
    final override = req.debugLodOverride;
    if (override != null) return override.resolve(w, h);
    switch (spec.lod) {
      case LodFull():
        assert(req.lod == null, '${req.purpose} 的 LOD 由用途表决定');
        return (width: w, height: h);
      case LodMaxEdge(:final maxEdge):
        assert(req.lod == null, '${req.purpose} 的 LOD 由用途表决定');
        return RenderLod.maxEdge(maxEdge).resolve(w, h);
      case LodByCaller():
        final lod = req.lod;
        if (lod == null) {
          throw ArgumentError('${req.purpose} 需要调用方给出 LOD');
        }
        return lod.resolve(w, h);
    }
  }

  /// 按文档解析 LUT（按名字）和曲线纹理（本执行器烘焙）
  ///
  /// 每张纹理取一个 clone，渲染结束释放：缓存在渲染途中淘汰纹理也不会用到已释放的图
  Future<_ResolvedResources> _resolveResources(AdjustmentParams doc) async {
    final lutA = doc.lutNameA.isEmpty
        ? null
        : await LutTextureCache.instance.load(doc.lutNameA);
    final lutB = doc.lutNameB.isEmpty
        ? null
        : await LutTextureCache.instance.load(doc.lutNameB);
    final lutAImage = lutA?.texture.clone();
    final lutBImage = lutB?.texture.clone();
    final curve = await _curves.acquire(doc.curves);
    return _ResolvedResources(
      RenderResources(
        lutA: lutAImage,
        lutSizeA: lutA?.size ?? 0,
        lutB: lutBImage,
        lutSizeB: lutB?.size ?? 0,
        curve: curve,
      ),
      [?lutAImage, ?lutBImage, ?curve],
    );
  }

  /// 源图换了等：像素画笔的增量缓存失效
  void invalidateBrushLayers() => _caches?.invalidateBrushLayers();

  /// 各活跃画笔 marks 的 hash（overlay 判断「包含本次描边的渲染是否已完成」）
  Map<String, int> brushMarksHashes(AdjustmentParams params) {
    final caches = _caches;
    if (caches == null) return const {};
    return {
      for (final m in brushManifests)
        if (m.hasMarks(params) && caches.brushLayers[m.id] != null)
          m.id: caches.brushLayers[m.id]!.computeMarksHash(params),
    };
  }

  void dispose() {
    _disposed = true;
    _caches?.dispose();
    _caches = null;
    _curves.dispose();
  }
}

class _ResolvedResources {
  final RenderResources resources;
  final List<ui.Image> _handles;
  _ResolvedResources(this.resources, this._handles);

  void release() {
    for (final h in _handles) {
      h.dispose();
    }
  }
}

/// 曲线纹理：同一份曲线只烘焙一次；每次渲染拿一个 clone，渲染结束释放
class _CurveTextures {
  RgbCurves? _curves;
  ui.Image? _image;
  bool _disposed = false;

  Future<ui.Image?> acquire(RgbCurves curves) async {
    if (curves.isIdentity) return null;
    if (_curves != curves || _image == null) {
      final baked = await bakeCurveTexture(curves);
      if (_disposed) {
        baked?.dispose();
        return null;
      }
      _image?.dispose();
      _image = baked;
      _curves = curves;
    }
    return _image?.clone();
  }

  void dispose() {
    _disposed = true;
    _image?.dispose();
    _image = null;
  }
}
