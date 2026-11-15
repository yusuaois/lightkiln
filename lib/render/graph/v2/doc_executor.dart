import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';

import '../../../core/document/document.dart';
import '../../../core/geometry/geometry_chain.dart';
import '../../../core/geometry/raster_frame.dart';
import '../../../core/geometry/vec.dart';
import '../../../core/registry/local_params.dart';
import '../../../core/registry/retouch_tools.dart';
import '../../../retouch/retouch_runtime.dart';
import '../../../retouch/spot_heal_search.dart';
import '../../cache/lut_texture_cache.dart';
import '../../curve_baker.dart';
import '../../develop_uniforms.dart';
import '../../raster/stroke_rasterizer.dart';
import '../../tone_curve.dart';
import '../shader_registry.dart';
import '../intermediate_format.dart';
import 'coverage_cache.dart';
import 'doc_graph.dart';
import 'doc_purposes.dart';
import 'named_uniforms.dart';
import 'passes.dart';
import 'warp_pass.dart';

/// 规范空间 C 的源图：S0（或代理图）。[image] 覆盖 `[0, W]×[0, H]`
@immutable
final class CanonicalSource {
  final ui.Image image;

  /// 网格尺寸、方向约定、解码器（含去马赛克质量）
  final SourceInfo info;

  const CanonicalSource(this.image, this.info);

  RasterFrame get frame => RasterFrame.covering(
    info.width.toDouble(),
    info.height.toDouble(),
    image.width,
    image.height,
  );

  /// 源图身份（§3.5.10、§3.1.9）：网格、解码器、**去马赛克质量**、像素数。PPG 和 AHD 是两份
  /// 不同的源图；代理图和全尺寸图也不同。阶段 6 的 TileKey 用它，PPG 的结果按「临时」处理
  int get identity => Object.hash(
    info.width,
    info.height,
    info.decoder,
    image.width,
    image.height,
    identityHashCode(image),
  );
}

@immutable
class DocRenderRequest {
  /// 当前文档；用途可能渲染由它派生的另一份文档（[DocPurposeSpec.document]）
  final EditDocument document;
  final DocPurpose purpose;
  final CanonicalSource source;

  /// [OutLodByCaller] 的用途：输出 LOD k（1 个输出像素 = 2^k 个 L0 像素）
  final int? outputLod;

  /// [DocPurpose.maskView]：看哪个局部调整的蒙版
  final NodeId? maskLocal;

  /// [CanonByCaller]：规范空间的 frame
  final RasterFrame? canonicalFrame;

  /// 测试钩子：给不由调用方决定 LOD 的用途（导出等）指定输出 LOD，做同 LOD 像素对比
  final int? debugOutputLod;

  /// 返回 true 时尽快放弃这次渲染（在节点之间检查），以 [DocRenderCancelled] 结束。
  /// 超清（L0 一次要好几秒）在文档又变了时用它让出 GPU，不再画完一份已经过时的结果
  final bool Function()? isCancelled;

  const DocRenderRequest({
    required this.document,
    required this.purpose,
    required this.source,
    this.outputLod,
    this.maskLocal,
    this.canonicalFrame,
    @visibleForTesting this.debugOutputLod,
    this.isCancelled,
  });
}

/// 渲染被 [DocRenderRequest.isCancelled] 取消
class DocRenderCancelled implements Exception {
  const DocRenderCancelled();

  @override
  String toString() => 'DocRenderCancelled';
}

/// 清单里的一个节点
@immutable
class DocManifestNode {
  final String id;
  final DocNodeKind kind;
  final int fp;
  const DocManifestNode(this.id, this.kind, this.fp);

  @override
  bool operator ==(Object other) =>
      other is DocManifestNode && id == other.id && kind == other.kind && fp == other.fp;

  @override
  int get hashCode => Object.hash(id, kind, fp);

  @override
  String toString() => '${kind.name}($id)';
}

/// 一次渲染实际执行了哪些节点（§3.1.6「清单兜底」）。同一份文档在 viewport / export /
/// histogram / colorPicker / thumbnail / aiInput 下，除 LOD、区域（以及导出独有的阶段）外完全相同
@immutable
class DocManifest {
  final DocPurpose purpose;
  final int graphFp;
  final List<DocManifestNode> nodes;
  final DocTap tap;

  /// 输出 LOD（规范空间的截断点为 null）
  final int? outputLod;

  /// 规范空间的工作分辨率
  final ({int width, int height}) canonical;

  /// 源图身份（含去马赛克质量）
  final int sourceIdentity;

  /// 区域：阶段 5b 只有整图
  final String region;
  final List<String> outputStages;

  const DocManifest({
    required this.purpose,
    required this.graphFp,
    required this.nodes,
    required this.tap,
    required this.outputLod,
    required this.canonical,
    required this.sourceIdentity,
    this.region = 'whole',
    this.outputStages = const [],
  });

  /// 加上导出阶段（超分 → 水印 → 编码）
  DocManifest withOutputStages(List<String> stages) => DocManifest(
    purpose: purpose,
    graphFp: graphFp,
    nodes: nodes,
    tap: tap,
    outputLod: outputLod,
    canonical: canonical,
    sourceIdentity: sourceIdentity,
    region: region,
    outputStages: List.unmodifiable(stages),
  );

  /// 结构是否一致：只比渲染图、节点和截断点
  bool sameGraphAs(DocManifest other) =>
      graphFp == other.graphFp && tap == other.tap && listEquals(nodes, other.nodes);

  @override
  String toString() =>
      'DocManifest(${purpose.name}, tap=$tap, lod=$outputLod, '
      'canonical=${canonical.width}x${canonical.height}, nodes=$nodes)';
}

class DocRenderResult {
  final ui.Image image;
  final DocManifest manifest;

  /// [image] 所在的空间
  final GeoSpace space;

  /// 规范空间的截断点：[image] 覆盖的 frame（SAM / 智能选区的结果栅格就用它，不经过任何裁剪数学）
  final RasterFrame? canonicalFrame;

  const DocRenderResult({
    required this.image,
    required this.manifest,
    required this.space,
    this.canonicalFrame,
  });

  void dispose() => image.dispose();
}

/// 新管线的执行器（阶段 5b：每层一个 tile，没有跨次缓存；tile / 缓存 / 调度在阶段 6）
///
/// 只接受文档 + 用途；渲染图由 [DocGraphBuilder] 只从文档构建，shader 只从 [ShaderRegistry] 取。
/// 缺 program 时以 [ShaderNotReady] 失败；任何节点出错整次渲染失败，不输出缺了某个 pass 的结果
class DocRenderExecutor {
  final ShaderRegistry shaders;
  late final StrokeRasterizer _raster = StrokeRasterizer(shaders);

  /// 跨次渲染保留中间结果（整图预览用；5c 的过渡措施，阶段 6 由按 tile 的 TileKey 缓存取代）：
  /// - `retouched` 检查点（源图 → 降噪 → 修饰层的结果）：改调色、局部调整、撤销时修饰层不用重算
  ///   （S8 场景里 100 笔仿制约 1 s）。键 = 这几个节点的指纹 + 快照 id + 源图身份 + 规范 frame；
  /// - 画笔组件的覆盖率（[CoverageCache]）：只补画新增的笔画，撤销时从较短的前缀补画；
  /// - 蒙版显示（maskView）的 `beforeMask` 检查点：要看的局部调整自己的蒙版节点之前（几何、调色、
  ///   前面的局部调整）的结果。拖渐变手柄、改这一项的组件时只重算它自己的蒙版节点（5c 手测 B2）。
  ///   键 = 这些节点的指纹 + 快照 id + 源图身份 + 规范 frame + 输出 LOD。
  /// 三者的结果都与从头渲染相同（retouch_checkpoint_test、coverage_cache_test、
  /// mask_view_checkpoint_test），清单照样列出全部节点
  final bool cacheAcrossRenders;
  (int, ui.Image)? _retouched;
  (int, ui.Image, ui.Image?)? _beforeMask;
  final _coverage = CoverageCache();

  /// 用上 `retouched` 检查点的次数（测试用）
  @visibleForTesting
  int debugRetouchedHits = 0;

  /// 用上 `beforeMask` 检查点的次数（测试用）
  @visibleForTesting
  int debugBeforeMaskHits = 0;

  /// 覆盖率缓存的统计（测试用）
  @visibleForTesting
  CoverageCache get debugCoverageCache => _coverage;

  DocRenderExecutor(this.shaders, {this.cacheAcrossRenders = false});

  /// 丢掉缓存的中间结果（换了源图时调用；之后照常可用）
  void clearCache() {
    _retouched?.$2.dispose();
    _retouched = null;
    _beforeMask?.$2.dispose();
    _beforeMask?.$3?.dispose();
    _beforeMask = null;
    _coverage.clear();
  }

  /// 释放缓存的中间结果（[cacheAcrossRenders] 时由持有者在不用时调用）
  void dispose() => clearCache();

  /// 不执行，只给出这份文档在这个用途下的清单（契约测试用）
  static DocManifest plan(
    EditDocument document,
    DocPurpose purpose, {
    NodeId? maskLocal,
    int? outputLod,
    ({int width, int height}) canonical = (width: 0, height: 0),
    int sourceIdentity = 0,
  }) {
    final spec = purpose.spec;
    final tap = _tapOf(spec, maskLocal);
    final graph = DocGraphBuilder.build(spec.document(document), maskLocal: tap.local);
    return DocManifest(
      purpose: purpose,
      graphFp: graph.fp,
      nodes: [for (final n in graph.nodesFor(tap)) DocManifestNode(n.id, n.kind, n.fp)],
      tap: tap,
      outputLod: outputLod,
      canonical: canonical,
      sourceIdentity: sourceIdentity,
    );
  }

  static DocTap _tapOf(DocPurposeSpec spec, NodeId? maskLocal) => switch (spec.tap) {
    DocTapKind.retouched => DocTap.retouched,
    DocTapKind.developed => DocTap.developed,
    DocTapKind.full => DocTap.full,
    DocTapKind.mask => DocTap.mask(
      maskLocal ?? (throw ArgumentError('maskView 需要 maskLocal')),
    ),
  };

  Future<DocRenderResult> render(DocRenderRequest req) =>
      _render(req, cache: cacheAcrossRenders);

  /// 快照子图、污点修复选源的子渲染不用缓存（它们的规范 frame 和修饰层与主图不同，会把主图的
  /// 检查点挤掉）
  Future<DocRenderResult> _render(DocRenderRequest req, {required bool cache}) async {
    final spec = req.purpose.spec;
    assert(
      req.source.info.sameGrid(req.document.source),
      '源图网格 ${req.source.info} 与文档的 ${req.document.source} 不符',
    );
    var doc = spec.document(req.document);
    doc = await resolvePendingSpotHeals(doc, req.source);
    final tap = _tapOf(spec, req.maskLocal);
    final graph = DocGraphBuilder.build(doc, maskLocal: tap.local);
    final nodes = graph.nodesFor(tap);

    // 开始前检查图里所有节点的 shader：缺一个整次渲染失败，不跳过任何 pass
    final missing = shaders.missing(graph.shadersFor(tap));
    if (missing.isNotEmpty) throw ShaderNotReady(missing);

    final chain = doc.chain;
    int? k;
    RasterFrame canonFrame;
    if (tap.canonical) {
      canonFrame = switch (spec.lod) {
        CanonMaxEdge(:final maxEdge) => _fitFrame(doc.source, maxEdge),
        CanonByCaller() =>
          req.canonicalFrame ?? (throw ArgumentError('${req.purpose} 需要 canonicalFrame')),
        _ => throw StateError('${req.purpose}：规范空间的截断点要用规范空间的 LOD 规则'),
      };
    } else {
      k = req.debugOutputLod ?? _outputLod(spec.lod, chain, req);
      canonFrame = levelFrame(doc.source, chain.warpSourceLodFor(k));
    }

    // 读的规范层比 canonicalLodFor 细一层时，warp 在输出像素足迹里 2×2 超采样
    final supersample = k != null && chain.warpSourceLodFor(k) < chain.canonicalLodFor(k);
    if (cache) {
      _coverage.beginRender();
      // 文档里已经没有的画笔组件不再占缓存
      _coverage.retainOnly({
        for (final n in graph.nodes)
          if (n is CoverageRasterNode) n.id,
      });
    }
    final run = _Run(
      this,
      doc,
      chain,
      req.source,
      canonFrame,
      k ?? 0,
      supersample,
      cache: cache,
      cancelled: req.isCancelled,
    );
    try {
      // 交出去的结果是一张独立的图：不带着整条链的中间纹理（rasterizePass 第 3 条），栅化失败时
      // 在这里抛出、整次渲染失败，不交出一张黑图
      final image = await detachImage(await run.execute(nodes, tap));
      final manifest = DocManifest(
        purpose: req.purpose,
        graphFp: graph.fp,
        nodes: [for (final n in run.executed) DocManifestNode(n.id, n.kind, n.fp)],
        tap: tap,
        outputLod: k,
        canonical: (width: canonFrame.width, height: canonFrame.height),
        sourceIdentity: req.source.identity,
      );
      assert(
        listEquals(manifest.nodes, [
          for (final n in nodes) DocManifestNode(n.id, n.kind, n.fp),
        ]),
        '执行的节点与渲染图不一致：$manifest',
      );
      return DocRenderResult(
        image: image,
        manifest: manifest,
        space: spec.space,
        canonicalFrame: tap.canonical ? canonFrame : null,
      );
    } finally {
      run.disposeAll();
    }
  }

  static int _outputLod(DocLodRule rule, GeometryChain chain, DocRenderRequest req) {
    switch (rule) {
      case OutLodFull():
        assert(req.outputLod == null, '${req.purpose} 的 LOD 由用途表决定');
        return 0;
      case OutLodByCaller():
        return req.outputLod ?? (throw ArgumentError('${req.purpose} 需要调用方给出输出 LOD'));
      case OutLodCoarsest(:final minEdge):
        final out = chain.outputSize;
        var k = 0;
        while (true) {
          final s = math.pow(2, k + 1).toDouble();
          final edge = math.max((out.width / s).ceil(), (out.height / s).ceil());
          if (edge < minEdge) return k;
          k++;
        }
      case CanonMaxEdge() || CanonByCaller():
        throw StateError('${req.purpose}：输出空间的截断点不能用规范空间的 LOD 规则');
    }
  }

  /// 规范空间 LOD m 的整图 frame：`[0, W]×[0, H]`，`ceil(W / 2^m) × ceil(H / 2^m)` 个像素
  static RasterFrame levelFrame(SourceInfo src, int m) {
    final s = 1 << m;
    return RasterFrame.covering(
      src.width.toDouble(),
      src.height.toDouble(),
      math.max(1, (src.width + s - 1) ~/ s),
      math.max(1, (src.height + s - 1) ~/ s),
    );
  }

  static RasterFrame _fitFrame(SourceInfo src, int maxEdge) {
    final longest = math.max(src.width, src.height);
    final s = longest > maxEdge ? maxEdge / longest : 1.0;
    return RasterFrame.covering(
      src.width.toDouble(),
      src.height.toDouble(),
      math.max(1, (src.width * s).round()),
      math.max(1, (src.height * s).round()),
    );
  }

  // ── 污点修复的自动选源（resolveOnCommit）──

  /// 已解析的污点修复：按笔画对象 + 源图身份记忆（同一个进程里同一笔只搜索一次）
  static final _resolved = Expando<Map<int, SpotHealData>>('spotHealResolved');

  /// 还没有源点（pending）的污点修复笔画（v1 迁移来的、刚画的）：在这一笔下面的 retouched 图上
  /// 搜索（§3.1.8 resolveOnCommit）。渲染时调用一次（结果只用于这次渲染）；5c 起修饰工具在提交后
  /// 也调用它，把选定的源点写回文档（之后的渲染不再搜索）。搜索分辨率只由笔画半径和源图尺寸决定，
  /// 所以各用途、各 LOD 选到同一个偏移
  Future<EditDocument> resolvePendingSpotHeals(EditDocument doc, CanonicalSource source) async {
    var out = doc;
    final layers = doc.retouch.layers;
    for (var li = 0; li < layers.length; li++) {
      final layer = layers[li];
      if (layer.isPlaceholder) continue;
      for (var si = 0; si < layer.strokes.length; si++) {
        final s = out.retouch.layers[li].strokes[si];
        if (s is! RetouchStroke || s.data is! SpotHealData) continue;
        if (!(s.data as SpotHealData).isPending) continue;
        final memo = _resolved[s] ??= {};
        final resolved = memo[source.identity] ??= await _searchSpotHeal(out, li, si, s, source);
        final cur = out.retouch.layers[li];
        final strokes = [...cur.strokes];
        strokes[si] = RetouchStroke(
          stroke: s.stroke,
          toolId: s.toolId,
          toolVersion: s.toolVersion,
          data: resolved,
        );
        final newLayers = [...out.retouch.layers];
        newLayers[li] = cur.copyWith(strokes: strokes);
        out = out.copyWith(
          retouch: RetouchStack(layers: newLayers, extras: out.retouch.extras),
        );
      }
    }
    return out;
  }

  Future<SpotHealData> _searchSpotHeal(
    EditDocument doc,
    int layerIndex,
    int strokeIndex,
    RetouchStroke s,
    CanonicalSource source,
  ) async {
    // 这一笔下面的内容：之前的层 + 本层之前的笔画（本层按不透明处理），不含局部调整
    final layer = doc.retouch.layers[layerIndex];
    final below = doc.copyWith(
      retouch: RetouchStack(
        layers: [
          ...doc.retouch.layers.take(layerIndex),
          layer.copyWith(strokes: layer.strokes.take(strokeIndex).toList(), opacity: 1),
        ],
      ),
      locals: const [],
    );
    final src = doc.source;
    final r = math.max(s.stroke.radius, 1.0);
    final scale = math.min(1.0, math.max(8 / r, 640 / math.max(src.width, src.height)));
    final frame = RasterFrame.covering(
      src.width.toDouble(),
      src.height.toDouble(),
      math.max(1, (src.width * scale).round()),
      math.max(1, (src.height * scale).round()),
    );
    final res = await _render(
      cache: false,
      DocRenderRequest(
        document: below,
        purpose: DocPurpose.historySnapshot,
        source: source,
        canonicalFrame: frame,
      ),
    );
    try {
      final bd = await res.image.toByteData(format: ui.ImageByteFormat.rawRgba);
      final offset = searchSpotHealOffset(
        rgba: bd!.buffer.asUint8List(),
        frame: frame,
        stroke: s.stroke,
      );
      // 找不到候选时退回「原地」（不改像素），数据仍是 pending
      return SpotHealData(offset: offset ?? Vec2.zero);
    } finally {
      res.dispose();
    }
  }
}

/// 一次渲染的执行状态。图像的所有权：每个字段持有自己那张图，换掉时释放旧的
class _Run {
  final DocRenderExecutor ex;
  final EditDocument doc;
  final GeometryChain chain;
  final CanonicalSource source;
  final RasterFrame canonFrame;
  final int k;
  final bool supersample;

  /// 用执行器的跨次缓存（[DocRenderExecutor.cacheAcrossRenders]）
  final bool cache;
  final bool Function()? cancelled;

  _Run(
    this.ex,
    this.doc,
    this.chain,
    this.source,
    this.canonFrame,
    this.k,
    this.supersample, {
    this.cache = false,
    this.cancelled,
  });

  void _checkCancelled() {
    if (cancelled?.call() ?? false) throw const DocRenderCancelled();
  }



  final executed = <DocNode>[];
  ui.Image? _canon;
  ui.Image? _layerInput;
  ui.Image? _image;
  ui.Image? _developed;
  ui.Image? _composed;
  final _covC = <String, (ui.Image, RasterFrame)>{};
  final _covO = <String, ui.Image>{};
  final _snapshots = <NodeId, ui.Image?>{};
  final _temps = <ui.Image>[];

  ShaderRegistry get shaders => ex.shaders;
  double get lodScale => (1 << k).toDouble();

  void _set(ui.Image? Function() get, void Function(ui.Image?) set, ui.Image? v) {
    final old = get();
    if (old != null && !identical(old, v)) old.dispose();
    set(v);
  }

  /// [local] 自己的蒙版节点（覆盖率、渐变、明亮度范围、组合）从第几个开始：它们在清单的末尾
  static int _ownMaskStart(List<DocNode> nodes, NodeId local) {
    var i = nodes.length;
    while (i > 0) {
      final own = switch (nodes[i - 1]) {
        CoverageRasterNode(:final local) ||
        CoverageWarpNode(:final local) ||
        AnalyticMaskNode(:final local) ||
        RangeMaskNode(:final local) => local,
        MaskComposeNode(:final local) => local.id,
        _ => null,
      };
      if (own != local) break;
      i--;
    }
    return i;
  }

  /// 修饰层及之前的节点（源图、降噪、修饰段）的个数
  static int _retouchPrefix(List<DocNode> nodes) {
    var i = 0;
    while (i < nodes.length &&
        (nodes[i] is DocSourceNode || nodes[i] is DocDenoiseNode || nodes[i] is RetouchSegmentNode)) {
      i++;
    }
    return i;
  }

  Future<ui.Image> execute(List<DocNode> nodes, DocTap tap) async {
    final needDeveloped = nodes.any((n) => n is RangeMaskNode);
    // 检查点：修饰层及之前的结果与上一次相同时直接取用（清单里照样列出这些节点）
    final prefix = _retouchPrefix(nodes);
    final key = cache && prefix > 0
        ? Object.hash(
            source.identity,
            canonFrame.width,
            canonFrame.height,
            canonFrame.extent,
            Object.hashAll([for (final n in nodes.take(prefix)) n.fp]),
            Object.hashAll(doc.snapshots.keys),
          )
        : null;
    var start = 0;
    // 蒙版显示：这个局部调整自己的蒙版节点之前的结果与上一次相同时直接取用（只用到它的尺寸和
    // 调色后的图，见 _compose / _range）
    final maskStart = tap.kind == DocTapKind.mask ? _ownMaskStart(nodes, tap.local!) : 0;
    final maskKey = cache && maskStart > 0
        ? Object.hash(
            source.identity,
            canonFrame.width,
            canonFrame.height,
            canonFrame.extent,
            k,
            supersample,
            needDeveloped,
            Object.hashAll([for (final n in nodes.take(maskStart)) Object.hash(n.id, n.fp)]),
            Object.hashAll(doc.snapshots.keys),
          )
        : null;
    final hit = ex._retouched;
    final maskHit = ex._beforeMask;
    if (maskKey != null && maskHit != null && maskHit.$1 == maskKey) {
      _image = maskHit.$2.clone();
      _developed = maskHit.$3?.clone();
      ex.debugBeforeMaskHits++;
      executed.addAll(nodes.take(maskStart));
      start = maskStart;
    } else if (key != null && hit != null && hit.$1 == key) {
      _canon = hit.$2.clone();
      ex.debugRetouchedHits++;
      executed.addAll(nodes.take(prefix));
      start = prefix;
    }
    for (var i = start; i < nodes.length; i++) {
      final n = nodes[i];
      _checkCancelled();
      switch (n) {
        case DocSourceNode():
          _set(() => _canon, (v) => _canon = v, await _sourceLevel());
        case DocDenoiseNode():
          _set(() => _canon, (v) => _canon = v, await _denoise(n, _canon!));
        case RetouchSegmentNode():
          await _retouch(n);
        case GeometryWarpNode():
          _set(
            () => _image,
            (v) => _image = v,
            await runGeometryWarp(
              shaders: shaders,
              chain: chain,
              outputLod: k,
              input: _canon!,
              inputFrame: canonFrame,
              lensColor: n.lens,
              supersample: supersample,
            ),
          );
        case DocDevelopNode():
          _set(() => _image, (v) => _image = v, await _develop(n, _image!));
          if (needDeveloped) _developed = _image!.clone();
        case CoverageRasterNode():
          final frame = coverageFrameFor(chain, canonFrame);
          final img = cache
              ? await ex._coverage.rasterize(
                  n.id,
                  frame,
                  n.component.strokes,
                  // 缓存的覆盖率要留到以后的渲染：另存成独立的图，否则每次「接着画」都把之前的图
                  // 一张张串在后面，永远不释放
                  (strokes, base) async =>
                      detachImage(await ex._raster.rasterize(frame, strokes, base: base)),
                )
              : await ex._raster.rasterize(frame, n.component.strokes);
          _covC[n.id] = (img, frame);
        case CoverageWarpNode():
          final (img, frame) = switch (n.component) {
            BrushComponent() => _covC.remove('cov:${n.local.value}:${n.component.id.value}')!,
            final RasterComponent r => (
              await maskToImage(r.asset.pixels, r.asset.width, r.asset.height),
              r.frame,
            ),
            _ => throw StateError('CoverageWarp 不支持 ${n.component.runtimeType}'),
          };
          try {
            _covO[n.component.id.value] = await runGeometryWarp(
              shaders: shaders,
              chain: chain,
              outputLod: k,
              input: img,
              inputFrame: frame,
              mode: WarpMode.coverage,
              supersample: supersample,
            );
          } finally {
            img.dispose();
          }
        case AnalyticMaskNode():
          break; // 在 MaskCompose 的 pass 里求值（mask_compose.frag）
        case RangeMaskNode():
          _covO[n.component.id.value] = await _range(n, _developed!);
        case MaskComposeNode():
          _set(() => _composed, (v) => _composed = v, await _compose(n));
        case LocalApplyNode():
          _set(() => _image, (v) => _image = v, await _apply(n, _image!, _composed!));
          _set(() => _composed, (v) => _composed = v, null);
        case DocSharpenNode():
          _set(() => _image, (v) => _image = v, await _sharpen(n, _image!));
      }
      executed.add(n);
      // 检查点要留到以后的渲染：另存成独立的图（rasterizePass 第 3 条）
      if (key != null && i == prefix - 1) {
        _canon = await detachImage(_canon!);
        ex._retouched?.$2.dispose();
        ex._retouched = (key, _canon!.clone());
      }
      if (maskKey != null && i == maskStart - 1) {
        _image = await detachImage(_image!);
        if (_developed != null) _developed = await detachImage(_developed!);
        ex._beforeMask?.$2.dispose();
        ex._beforeMask?.$3?.dispose();
        ex._beforeMask = (maskKey, _image!.clone(), _developed?.clone());
      }
      // 几何之后不再需要规范空间的图
      if (n is GeometryWarpNode) _set(() => _canon, (v) => _canon = v, null);
    }
    switch (tap.kind) {
      case DocTapKind.retouched:
        final out = _canon!;
        _canon = null;
        return out;
      case DocTapKind.mask:
        final out = _composed!;
        _composed = null;
        return out;
      case DocTapKind.developed || DocTapKind.full:
        final out = _image!;
        _image = null;
        return out;
    }
  }

  void disposeAll() {
    for (final img in [_canon, _layerInput, _image, _developed, _composed, ..._temps]) {
      img?.dispose();
    }
    for (final (img, _) in _covC.values) {
      img.dispose();
    }
    for (final img in _covO.values) {
      img.dispose();
    }
    for (final img in _snapshots.values) {
      img?.dispose();
    }
  }

  // ── 规范空间 C ──

  /// 源图在 [canonFrame] 上的像素：逐级减半（每次正好是 2×2 盒式平均），最后一步缩放到目标尺寸
  Future<ui.Image> _sourceLevel() async {
    var img = source.image;
    var owned = false;
    final tw = canonFrame.width, th = canonFrame.height;
    while ((img.width + 1) ~/ 2 >= tw && (img.height + 1) ~/ 2 >= th &&
        (img.width > tw || img.height > th)) {
      final next = await resizeImage(img, (img.width + 1) ~/ 2, (img.height + 1) ~/ 2);
      if (owned) img.dispose();
      img = next;
      owned = true;
    }
    if (img.width != tw || img.height != th) {
      final next = await resizeImage(img, tw, th);
      if (owned) img.dispose();
      img = next;
      owned = true;
    }
    return owned ? img : img.clone();
  }

  Future<ui.Image> _denoise(DocDenoiseNode n, ui.Image input) {
    final u = NamedUniforms.of(shaders, ShaderId.denoise);
    u.vec2('uSize', input.width.toDouble(), input.height.toDouble());
    u.float('uLuma', n.luma);
    u.float('uColor', n.color);
    // 规范层的缩放：1 个规范像素 = 几个 C 的 L0 像素（降噪的值域 σ、颜色半径按它缩小，§3.5.10）
    u.float('uLodScale', doc.source.width / canonFrame.width);
    u.sampler('uImage', input);
    u.debugExpectAll(shaderUniformNames[ShaderId.denoise]!);
    return passToImage(u, input.width, input.height);
  }

  /// 源图 [0, W]×[0, H] 在规范画布上的像素范围
  ui.Rect get _sourcePixels => ui.Rect.fromLTRB(
    canonFrame.toPixelX(0),
    canonFrame.toPixelY(0),
    canonFrame.toPixelX(doc.source.width.toDouble()),
    canonFrame.toPixelY(doc.source.height.toDouble()),
  );

  Future<void> _retouch(RetouchSegmentNode n) async {
    final input = _canon!;
    if (n.firstOfLayer && n.layer.opacity < 1) {
      _set(() => _layerInput, (v) => _layerInput = v, input.clone());
    }
    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder);
    canvas.drawImage(input, ui.Offset.zero, ui.Paint());
    final ctx = RetouchPaintContext(
      shaders: shaders,
      rasterizer: ex._raster,
      canvas: canvas,
      input: input,
      frame: canonFrame,
      sourcePixels: _sourcePixels,
      snapshot: _snapshot,
    );
    ui.Image out;
    try {
      for (final s in n.strokes) {
        await retouchRuntimeFor(s.toolId)!.paint(ctx, s);
      }
      final pic = recorder.endRecording();
      try {
        out = await rasterizePass(pic, input.width, input.height);
      } finally {
        pic.dispose();
      }
    } finally {
      for (final img in ctx.keepAlive) {
        img.dispose();
      }
    }
    _set(() => _canon, (v) => _canon = v, out);
    final layerInput = _layerInput;
    if (n.lastOfLayer && layerInput != null) {
      // 层的不透明度：mix(层输入, 层结果, opacity)
      final result = _canon!;
      final blended = await drawToImage(result.width, result.height, (c) {
        c.drawImage(layerInput, ui.Offset.zero, ui.Paint());
        c.drawImage(
          result,
          ui.Offset.zero,
          ui.Paint()..color = ui.Color.fromRGBO(0, 0, 0, n.layer.opacity.clamp(0.0, 1.0)),
        );
      });
      _set(() => _canon, (v) => _canon = v, blended);
      _set(() => _layerInput, (v) => _layerInput = v, null);
    }
  }

  /// H1：快照在同一个 frame 上的 retouched 图。快照子图只含降噪和修饰层；快照里的历史画笔只能
  /// 引用更早的快照（其余视为缺失），所以递归一定终止
  Future<ui.Image?> _snapshot(NodeId id) async {
    if (_snapshots.containsKey(id)) return _snapshots[id];
    final snap = doc.snapshots[id];
    ui.Image? img;
    if (snap is HistorySnapshot) {
      final earlier = {
        for (final e in doc.snapshots.entries)
          if (e.value is HistorySnapshot && (e.value as HistorySnapshot).at.isBefore(snap.at))
            e.key: e.value,
      };
      final sub = EditDocument(
        source: doc.source,
        develop: snap.develop,
        geometry: doc.geometry,
        retouch: snap.retouch,
        snapshots: earlier,
      );
      final r = await ex._render(
        cache: false,
        DocRenderRequest(
          document: sub,
          purpose: DocPurpose.historySnapshot,
          source: source,
          canonicalFrame: canonFrame,
        ),
      );
      img = r.image;
    }
    _snapshots[id] = img;
    return img;
  }

  // ── 输出空间 O ──

  Future<ui.Image> _develop(DocDevelopNode n, ui.Image input) async {
    final p = n.params;
    final lutA = p.lutNameA.isEmpty ? null : await LutTextureCache.instance.load(p.lutNameA);
    final lutB = p.lutNameB.isEmpty ? null : await LutTextureCache.instance.load(p.lutNameB);
    final lutAImg = lutA?.texture.clone();
    final lutBImg = lutB?.texture.clone();
    final curve = p.curves.isIdentity ? null : await bakeCurveTexture(p.curves);
    try {
      final u = NamedUniforms.of(shaders, ShaderId.develop);
      final size = ui.Size(input.width.toDouble(), input.height.toDouble());
      applyDocDevelopUniforms(
        u: u,
        renderSize: size,
        params: p,
        placement: GrainPlacement(
          originX: 0,
          originY: 0,
          lodScale: lodScale,
          refHeight: n.grainRefHeight.toDouble(),
        ),
        image: input,
        lutTexture: lutAImg,
        lutSize: lutA?.size ?? 0,
        lutTextureB: lutBImg,
        lutSizeB: lutB?.size ?? 0,
        curveTexture: curve,
      );
      return await passToImage(u, input.width, input.height);
    } finally {
      lutAImg?.dispose();
      lutBImg?.dispose();
      curve?.dispose();
    }
  }

  Future<ui.Image> _range(RangeMaskNode n, ui.Image developed) {
    final u = NamedUniforms.of(shaders, ShaderId.rangeMask);
    final (mode, lo, hi, feather) = switch (n.component.curve) {
      LumPresetCurve(preset: LumPreset.shadows) => (0.0, 0.0, 0.0, 0.0),
      LumPresetCurve(preset: LumPreset.midtones) => (1.0, 0.0, 0.0, 0.0),
      LumPresetCurve(preset: LumPreset.highlights) => (2.0, 0.0, 0.0, 0.0),
      final LumCustomCurve c => (3.0, c.lo, c.hi, c.feather),
    };
    u.vec4('uRange', mode, lo, hi, feather);
    u.vec2('uSize', developed.width.toDouble(), developed.height.toDouble());
    u.sampler('uImage', developed);
    u.debugExpectAll(shaderUniformNames[ShaderId.rangeMask]!);
    return passToImage(u, developed.width, developed.height);
  }

  Future<ui.Image> _compose(MaskComposeNode n) async {
    final w = _image!.width, h = _image!.height;
    ui.Image? prev;
    try {
      for (var i = 0; i < n.components.length; i++) {
        final c = n.components[i];
        final u = NamedUniforms.of(shaders, ShaderId.maskCompose);
        final comp = _covO.remove(c.id.value);
        var source = 0.0;
        var a = (0.0, 0.0, 0.0, 0.0), b = (0.0, 0.0, 0.0, 0.0);
        switch (c) {
          case LinearGradientComponent():
            source = 1;
            final s = chain.toOutput(c.start), e = chain.toOutput(c.end);
            if (s != null && e != null) a = (s.x, s.y, e.x, e.y);
          case RadialGradientComponent():
            source = 2;
            final ctr = chain.toOutput(c.center);
            final sim = chain.similarityAt(c.center);
            if (ctr != null && sim != null) {
              a = (ctr.x, ctr.y, sim.scale * c.rx, sim.scale * c.ry);
              b = (sim.mapAngle(c.rotation), c.feather, c.inverted ? 1 : 0, 0);
            } else {
              // 中心映射不到输出（地平线以外）：整幅都在椭圆外
              a = (-1e9, -1e9, 1, 1);
              b = (0, c.feather, c.inverted ? 1 : 0, 0);
            }
          default:
            source = 0;
        }
        final op = switch (c.op) {
          MaskOp.add => 0.0,
          MaskOp.subtract => 1.0,
          MaskOp.intersect => 2.0,
        };
        final last = i == n.components.length - 1;
        u.vec4('uAnalyticA', a.$1, a.$2, a.$3, a.$4);
        u.vec4('uAnalyticB', b.$1, b.$2, b.$3, b.$4);
        u.vec4('uOutput', 0, 0, lodScale, 0);
        u.vec4('uOp', op, c.opacity.clamp(0.0, 1.0), prev == null ? 0 : 1, source);
        u.vec4('uFinal', last ? 1 : 0, n.local.amount.clamp(0.0, 1.0), n.local.invert ? 1 : 0, 0);
        u.vec2('uSize', w.toDouble(), h.toDouble());
        final dummy = _image!;
        u.sampler('uPrev', prev ?? dummy);
        u.sampler('uComp', comp ?? dummy);
        u.debugExpectAll(shaderUniformNames[ShaderId.maskCompose]!);
        final next = await passToImage(u, w, h);
        comp?.dispose();
        prev?.dispose();
        prev = next;
      }
      final out = prev!;
      prev = null;
      return out;
    } finally {
      prev?.dispose();
    }
  }

  Future<ui.Image> _apply(LocalApplyNode n, ui.Image input, ui.Image coverage) {
    final u = NamedUniforms.of(shaders, ShaderId.localApply);
    u.vec2('uSize', input.width.toDouble(), input.height.toDouble());
    double param(String key) {
      final d = localParamDefByKey[key]!;
      return d.clamp(n.effect.params.valueOf(d.key, neutral: d.neutral));
    }

    for (final d in localParamDefs) {
      if (d.uniformName case final name?) u.float(name, param(d.key));
    }
    // 影调五项：与全局同一个函数（ToneCurve）
    bindToneCurve(
      u,
      ToneCurve.of(
        contrast: param('contrast'),
        highlights: param('highlights'),
        shadows: param('shadows'),
        whites: param('whites'),
        blacks: param('blacks'),
      ),
    );
    u.sampler('uInput', input);
    u.sampler('uCoverage', coverage);
    u.debugExpectAll(shaderUniformNames[ShaderId.localApply]!);
    return passToImage(u, input.width, input.height);
  }

  /// 锐化：半径按 LOD 缩放（半径 / 2^k，§3.5.10）。双线性采样，半径小于 1 个 LOD 像素时
  /// 3×3 核的细节量自然按半径² 减小（相当于同时减小强度）
  Future<ui.Image> _sharpen(DocSharpenNode n, ui.Image input) {
    final u = NamedUniforms.of(shaders, ShaderId.sharpen);
    u.vec2('uSize', input.width.toDouble(), input.height.toDouble());
    u.float('uAmount', n.amount);
    u.float('uRadius', n.radius / lodScale);
    u.float('uMasking', n.masking);
    u.sampler('uImage', input, filterQuality: ui.FilterQuality.low);
    u.debugExpectAll(shaderUniformNames[ShaderId.sharpen]!);
    return passToImage(u, input.width, input.height);
  }
}

/// 局部调整画笔组件在规范空间的覆盖率 frame：源图矩形 ∪ 输出画面在 C 里的原像（伸出源图的
/// 笔画在钳边区域照常生效），按 [level] 的像素网格对齐。原像限制在源图的 3 倍范围内
RasterFrame coverageFrameFor(GeometryChain chain, RasterFrame level) {
  final w = chain.source.width.toDouble(), h = chain.source.height.toDouble();
  var ext = ui.Rect.fromLTWH(0, 0, w, h);
  final out = chain.outputSize;
  final pre = chain.canonicalBoundsOf(
    ui.Rect.fromLTWH(0, 0, out.width.toDouble(), out.height.toDouble()),
  );
  if (pre != null) {
    ext = ext.expandToInclude(pre.intersect(ui.Rect.fromLTRB(-w, -h, 2 * w, 2 * h)));
  }
  final sx = level.width / w, sy = level.height / h;
  final x0 = (ext.left * sx).floor(), y0 = (ext.top * sy).floor();
  final x1 = (ext.right * sx).ceil(), y1 = (ext.bottom * sy).ceil();
  return RasterFrame(
    ui.Rect.fromLTRB(x0 / sx, y0 / sy, x1 / sx, y1 / sy),
    math.max(1, x1 - x0),
    math.max(1, y1 - y0),
  );
}
