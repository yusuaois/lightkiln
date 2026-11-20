import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';

import '../../../core/document/document.dart';
import '../../../core/geometry/geometry_chain.dart';
import '../../../core/geometry/raster_frame.dart';
import '../../../core/geometry/vec.dart';
import '../../../core/registry/local_params.dart';
import '../../../core/registry/retouch_tools.dart';
import '../../../persistence/codec_v2/codec_v2.dart';
import '../../../retouch/retouch_plan.dart';
import '../../../retouch/retouch_runtime.dart';
import '../../../retouch/spot_heal_search.dart';
import '../../cache/lut_texture_cache.dart';
import '../../curve_baker.dart';
import '../../develop_uniforms.dart';
import '../../raster/stroke_rasterizer.dart';
import '../../tiles/region_assembler.dart';
import '../../tiles/stroke_index.dart';
import '../../tiles/tile_cache.dart';
import '../../tiles/tile_id.dart';
import '../../tiles/tile_key.dart';
import '../../tone_curve.dart';
import '../shader_registry.dart';
import '../intermediate_format.dart';
import 'detail_kernels.dart';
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

  /// 源图身份取自哪张图：[image] 是另一张图的 clone（另一个句柄）、要与它算同一份源图时给原图
  final ui.Image? _identityOf;

  const CanonicalSource(this.image, this.info, {ui.Image? identityOf}) : _identityOf = identityOf;

  static final _serials = Expando<int>('sourceSerial');
  static int _nextSerial = 1;

  RasterFrame get frame => RasterFrame.covering(
    info.width.toDouble(),
    info.height.toDouble(),
    image.width,
    image.height,
  );

  /// 源图身份（§3.5.10、§3.1.9）：网格、解码器、**去马赛克质量**、像素数、图本身。PPG 和 AHD 是两份
  /// 不同的源图；代理图和全尺寸图也不同。所有缓存的键都从它推出（`TileKeyer`）：换了源图，旧的条目不会再命中。
  ///
  /// 64 位。「图本身」是进程里给每个图对象发的序号（`identityHashCode` 不保证不重复）
  int get identity {
    final img = _identityOf ?? image;
    final serial = _serials[img] ??= _nextSerial++;
    return contentKey([
      'source',
      info.width,
      info.height,
      info.decoder.name,
      info.decoder.version,
      info.decoder.demosaic,
      image.width,
      image.height,
      serial,
    ]);
  }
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

  /// 这次的结果很快就会过时（拖滑块途中）：放进缓存的条目最先被淘汰
  final bool transient;

  const DocRenderRequest({
    required this.document,
    required this.purpose,
    required this.source,
    this.outputLod,
    this.maskLocal,
    this.canonicalFrame,
    @visibleForTesting this.debugOutputLod,
    this.isCancelled,
    this.transient = false,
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

  /// 区域：`whole`（整图），或 `tiles:<这次渲染的个数>/<这一层的 tile 总数>`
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

/// 新管线的执行器
///
/// 只接受文档 + 用途；渲染图由 [DocGraphBuilder] 只从文档构建，shader 只从 [ShaderRegistry] 取。
/// 缺 program 时以 [ShaderNotReady] 失败；任何节点出错整次渲染失败，不输出缺了某个 pass 的结果。
///
/// 三个入口：[render] 把整层当作一个矩形画；[renderTiles] 画输出层的若干 tile；[renderRegions] 分批画输出层的
/// 矩形（导出）。后两个只有 [DocPurposeSpec.tiles] 的用途可以。三者走同一段「画输出空间的一个矩形」的代码，
/// 同一个像素的结果逐位相同（`test/render/v2/tile_seam_test.dart`、`retouch_region_test.dart`）。规范空间的节点
/// （源图、降噪、修饰层）：[render] 整层算（修饰层每段一个整层 pass）；另外两个只算要读的那一块，修饰层按笔画
/// 补丁拼（[RetouchPlan]）。
///
/// **缓存**（[cache]，阶段 6 子步骤 g）：给了 [TileCache] 时，中间结果和最终结果按内容键（[TileKeyer]）存取——
/// - 最终的 tile / 整层（[CacheKind.finalTile]）：平移回看过的区域、撤销 / 重做、改了又改回来直接命中；
/// - `warp` 之后（[CacheKind.warped]）：改调色、改局部调整时规范层和几何都不用重算；
/// - 每个局部调整组合好的蒙版（[CacheKind.mask]）：改调色、改别的局部调整时覆盖率不用重画；键只含与这个
///   矩形的输入区域相交的笔画，画一笔只让它碰到的 tile 失效；
/// - 整层的修饰结果（[CacheKind.retouched]，[render]）、修饰层的笔画补丁和修复的膜（按 [RetouchPlan] 的键）、
///   降噪后的底图的区域、源图的规范层；
/// - 画笔覆盖率在规范层的区域（[CacheKind.coverage]）：只当「接着画」的底，画一笔只补画那一笔。
/// 键相同 ⇒ 像素逐位相同，所以带缓存的渲染与不带缓存的渲染逐位相同（`render_cache_random_test.dart`）。
/// 缓存由持有者在换源图时清空；同一个缓存可以给几个执行器共用（预览、超清、直方图、蒙版显示……）。
/// 不给缓存时什么都不留（[renderRegions] 在一次请求里自己留补丁和膜）
class DocRenderExecutor {
  final ShaderRegistry shaders;
  late final StrokeRasterizer _raster = StrokeRasterizer(shaders);

  /// 跨次渲染的缓存（可以与别的执行器共用）；null = 不缓存
  final TileCache? cache;

  /// 测试用：geometry_warp 需要的纹素落在给它的输入区域之外时输出品红（平时钳到区域边上）
  @visibleForTesting
  static bool debugWarpOutOfBounds = false;

  /// 测试用：[renderTiles] 里图像的 warp 只把这个 tile 自己算出的输入区域裁出来交给 shader（平时交的是这次
  /// 请求的各个 tile 合用的规范层区域，或者只有源图时的整层）
  @visibleForTesting
  static bool debugCropWarpInput = false;

  /// 上一次 [renderTiles]：有多少块覆盖率区域画了笔画（缓存里已有、不用画的不算），
  /// 有多少次退回整幅覆盖率（测试用）
  @visibleForTesting
  int debugCoverageRegionsDrawn = 0;
  @visibleForTesting
  int debugCoverageWholeFallbacks = 0;

  /// 覆盖率：往画布上画过多少笔（只增不减；「画一笔只补画这一笔」的计数断言用）
  @visibleForTesting
  int debugStrokesDrawn = 0;

  /// 补丁 / 膜：算了几个、从缓存里取了几个（测试用，只增不减）
  @visibleForTesting
  int debugPatchesComputed = 0;
  @visibleForTesting
  int debugPatchHits = 0;
  @visibleForTesting
  int debugMembranesComputed = 0;
  @visibleForTesting
  int debugMembraneHits = 0;

  /// 每种节点执行过多少次（输出空间的节点按矩形算：一个 tile 一次；测试用，只增不减）。「改了什么只重算什么」
  /// 的断言按它数，不靠计时
  @visibleForTesting
  final Map<DocNodeKind, int> debugNodeRuns = {};

  /// [debugNodeRuns] 里 [kind] 的次数
  @visibleForTesting
  int debugRunsOf(DocNodeKind kind) => debugNodeRuns[kind] ?? 0;

  void _ran(DocNodeKind kind) => debugNodeRuns[kind] = (debugNodeRuns[kind] ?? 0) + 1;

  /// 降噪画过的规范层矩形（按区域降噪时不是整层；测试用，debug 下记最近 64 个）
  @visibleForTesting
  final List<TileRect> debugDenoiseRects = [];

  /// 上一次 [renderTiles] 的规范层区域（规范层的像素；null = 整层，或者不需要算规范层）（测试用）
  @visibleForTesting
  TileRect? debugLastCanonRegion;

  DocRenderExecutor(this.shaders, {this.cache});

  /// [renderRegions] 一次请求里留补丁和膜的预算（标称字节；Android 上离屏图实际占 2 倍，给得小）
  static int get batchPatchBudgetBytes =>
      defaultTargetPlatform == TargetPlatform.android ? 80 << 20 : 256 << 20;

  /// 降噪后的底图：不超过这么多像素的区域才留在缓存里
  static const int kDenoisedCacheMaxPixels = 8 << 20;

  /// 影响像素的调试开关（进键，测试里切换它们时不会拿到旧的结果）
  static int get _debugSalt => debugWarpOutOfBounds ? 1 : 0;

  /// [document] 在 [purpose] 下输出 LOD [outputLod] 的层（[renderTiles] 的 tile 属于它）
  static TileLayer outputLayer(EditDocument document, DocPurpose purpose, int outputLod) =>
      TileLayer.output(purpose.spec.document(document).chain.outputSize, outputLod);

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

  /// 整图渲染：把整层当作一个矩形画
  Future<DocRenderResult> render(DocRenderRequest req) => _render(req, cache: cache);

  /// 画输出层的 [tiles]（[outputLayer] 的 tile），每个 tile 交一次 [onTile]（图归它）。只有
  /// [DocPurposeSpec.tiles] 的用途可以。每个 tile 与整图渲染在那里的结果逐位相同。
  ///
  /// [want]：每个 tile 先问一次（它的内容键 `key`：键相同 ⇒ 像素相同），返回 false 的不画、不交（调用方已经
  /// 有这份内容了）。全部问完之后才开始交：缓存里有的 tile 直接交（不动 GPU），其余的按给的顺序画。
  /// [cacheOnly]：只交缓存里有的，不画（平移时先把看过的地方补上）。
  ///
  /// 规范空间的节点只算要画的 tile 合起来要读的那一块区域（[_Run.prepareCanonRegion]：修饰层按笔画补丁）；
  /// 输出空间的节点只算这些 tile；画笔组件的覆盖率只光栅化要用的那一块区域、只画与它相交的笔画。有缓存时
  /// `warp` 之后的结果、各个局部调整的蒙版按 tile 取用（见类的说明），用上的就不再算它前面的东西。
  /// [DocRenderRequest.isCancelled] 在节点之间检查：取消时已经交出去的 tile 仍然有效
  Future<DocManifest> renderTiles(
    DocRenderRequest req,
    Iterable<TileId> tiles,
    void Function(TileId id, ui.Image image) onTile, {
    bool Function(TileId id, int key)? want,
    bool cacheOnly = false,
  }) async {
    if (!req.purpose.spec.tiles) {
      throw ArgumentError('${req.purpose} 不能按 tile 渲染');
    }
    final p = await _prepare(req, cache: cache);
    final run = p.run;
    debugCoverageRegionsDrawn = 0;
    debugCoverageWholeFallbacks = 0;
    try {
      final layer = TileLayer.output(run.chain.outputSize, p.k!);
      final keyed = run.checkpoints || want != null;
      // 蒙版显示的结果就是这个局部调整的蒙版：按蒙版的键存取，不另存一份
      final kind = p.tap.kind == DocTapKind.mask ? CacheKind.mask : CacheKind.finalTile;
      var count = 0;
      final wanted = <(TileId, TileRect, int?)>[];
      for (final id in tiles) {
        final rect = layer.rectOf(id);
        final key = keyed ? run.keys.finalKey(p.tap, run.withHalo(p.nodes, rect, layer.bounds), rect) : null;
        if (want != null && !want(id, key!)) {
          // 调用方手里有这份内容（正显示着）：它和它的来源仍然是「在用的」
          if (run.checkpoints) cache!.touch(kind, key);
          continue;
        }
        wanted.add((id, rect, key));
      }
      final todo = <(TileId, TileRect, int?)>[];
      for (final w in wanted) {
        final hit = run.checkpoints ? cache!.get(kind, w.$3!) : null;
        if (hit != null) {
          count++;
          onTile(w.$1, hit);
        } else {
          todo.add(w);
        }
      }
      if (todo.isNotEmpty && !cacheOnly) {
        final rects = [for (final t in todo) t.$2];
        run.planRects(p.nodes, p.tap, rects, layer.bounds);
        await run.prepareCanonRegion(p.nodes, run.rectsNeedingCanon(p.nodes, rects, layer.bounds), layer.bounds);
        debugLastCanonRegion = run._canonRect;
        for (final (id, rect, key) in todo) {
          run.checkCancelled();
          // tile 要留到这次渲染之后：另存成独立的图（不带着规范层等输入纹理）
          final image = await detachImage(await run.renderRect(p.nodes, p.tap, rect, layer.bounds));
          if (run.checkpoints) {
            run.store(kind, key!, image.clone(), at: rect);
            run.linkOutput(kind, key, p.nodes, rect, layer.bounds);
          }
          count++;
          onTile(id, image);
        }
      }
      return DocManifest(
        purpose: req.purpose,
        graphFp: p.graph.fp,
        nodes: [for (final n in p.nodes) DocManifestNode(n.id, n.kind, n.fp)],
        tap: p.tap,
        outputLod: p.k,
        canonical: (width: p.canonFrame.width, height: p.canonFrame.height),
        sourceIdentity: req.source.identity,
        region: 'tiles:$count/${layer.tiles.length}',
      );
    } finally {
      run.disposeAll();
    }
  }

  /// [tiles] 在 [req] 下的内容键（不渲染）：键相同 ⇒ 像素相同。调用方用它判断手里的 tile 是否还是当前文档的内容
  Future<Map<TileId, int>> tileKeys(DocRenderRequest req, Iterable<TileId> tiles) async {
    final p = await _prepare(req, cache: cache);
    try {
      final layer = TileLayer.output(p.run.chain.outputSize, p.k!);
      return {
        for (final id in tiles)
          id: p.run.keys.finalKey(p.tap, p.run.withHalo(p.nodes, layer.rectOf(id), layer.bounds), layer.rectOf(id)),
      };
    } finally {
      p.run.disposeAll();
    }
  }

  /// 画输出层里的若干批矩形（层的像素矩形，不必对齐 tile 网格），每画完一个调用 [onRect] 并等它结束；
  /// 图在 [onRect] 返回后由这里释放（要留着的话在里面 clone）。只有 [DocPurposeSpec.tiles] 的用途可以。
  /// 导出逐块渲染用（阶段 6 子步骤 f）：一批一批地请求，任何时候显存里只有一批的中间结果。
  ///
  /// 每个矩形与整图渲染在那里的结果逐位相同（与矩形怎么分、怎么分批无关）。每一批：
  /// - 规范空间的节点只算这一批合起来要读的那一块（[_Run.prepareCanonRegion]，修饰层按笔画补丁）；
  /// - 画笔组件的覆盖率在这一批合用的区域上光栅化一次、只画与它相交的笔画（[_Run.planRects]）；
  /// - 批与批之间只留修饰层的笔画补丁和修复的膜（按 [RetouchPlan] 的键、受预算约束：每笔只算一次），
  ///   请求结束时放掉。
  /// 块不进缓存（每一块只用一次），画笔覆盖率、`warp` 之后的结果、蒙版也不进。
  ///
  /// [DocRenderRequest.isCancelled] 在节点之间检查。任何一个矩形失败整次请求失败（异常原样抛出），
  /// 中间结果都已释放
  Future<DocManifest> renderRegions(
    DocRenderRequest req,
    Iterable<List<TileRect>> batches,
    Future<void> Function(TileRect rect, ui.Image image) onRect,
  ) async {
    if (!req.purpose.spec.tiles) {
      throw ArgumentError('${req.purpose} 不能按区域渲染');
    }
    // 这次请求自己的缓存：只放补丁和膜（不看系统的可用内存：导出的内存由导出自己把关）
    final local = TileCache(budgetBytes: batchPatchBudgetBytes, availableMemory: () => null);
    final p = await _prepare(req, cache: local, batched: true);
    final run = p.run;
    try {
      final layer = TileLayer.output(run.chain.outputSize, p.k!).bounds;
      var count = 0;
      for (final batch in batches) {
        run.checkCancelled();
        assert(batch.every((r) => !r.isEmpty && layer.contains(r)), '$batch 不在输出层 $layer 之内');
        run.planRects(p.nodes, p.tap, batch, layer);
        await run.prepareCanonRegion(p.nodes, batch, layer);
        for (final rect in batch) {
          run.checkCancelled();
          // 另存成独立的图：切断这一块的链（Skia 上是一次读回），栅化失败在这里抛出
          final image = await detachImage(await run.renderRect(p.nodes, p.tap, rect, layer));
          try {
            await onRect(rect, image);
          } finally {
            image.dispose();
          }
          count++;
        }
        run.endBatch();
      }
      return DocManifest(
        purpose: req.purpose,
        graphFp: p.graph.fp,
        nodes: [for (final n in p.nodes) DocManifestNode(n.id, n.kind, n.fp)],
        tap: p.tap,
        outputLod: p.k,
        canonical: (width: p.canonFrame.width, height: p.canonFrame.height),
        sourceIdentity: req.source.identity,
        region: 'rects:$count',
      );
    } finally {
      run.disposeAll();
      local.clear();
    }
  }

  /// [cache]：用哪个缓存。快照子图、污点修复选源的子渲染不用（null）：它们的规范 frame 和修饰层与主图不同
  Future<DocRenderResult> _render(DocRenderRequest req, {required TileCache? cache}) async {
    final p = await _prepare(req, cache: cache);
    final run = p.run;
    try {
      DocRenderResult result(ui.Image image) => DocRenderResult(
        image: image,
        manifest: DocManifest(
          purpose: req.purpose,
          graphFp: p.graph.fp,
          nodes: [for (final n in p.nodes) DocManifestNode(n.id, n.kind, n.fp)],
          tap: p.tap,
          outputLod: p.k,
          canonical: (width: p.canonFrame.width, height: p.canonFrame.height),
          sourceIdentity: req.source.identity,
        ),
        space: req.purpose.spec.space,
        canonicalFrame: p.tap.canonical ? p.canonFrame : null,
      );

      // 输出空间的截断点：整层的结果按内容键存取（规范空间的截断点就是 `retouched` 检查点，在 prepareCanon 里）
      int? key;
      TileRect? layer;
      // 蒙版显示的结果就是这个局部调整的蒙版：按蒙版的键存取，不另存一份
      final kind = p.tap.kind == DocTapKind.mask ? CacheKind.mask : CacheKind.finalTile;
      if (run.checkpoints && !p.tap.canonical) {
        layer = run._outputLayer;
        key = run.keys.finalKey(p.tap, layer, layer);
        final hit = cache!.get(kind, key);
        if (hit != null) return result(hit);
      }
      // 交出去的结果是一张独立的图：不带着整条链的中间纹理（rasterizePass 第 3 条），栅化失败时
      // 在这里抛出、整次渲染失败，不交出一张黑图
      final image = await detachImage(await run.execute(p.nodes, p.tap));
      if (key != null) {
        run.store(kind, key, image.clone(), at: layer);
        run.linkOutput(kind, key, p.nodes, layer!, layer);
      }
      return result(image);
    } finally {
      run.disposeAll();
    }
  }

  /// 各个入口共用的准备：选文档、建图、检查 shader、定 LOD 和规范层。
  /// [batched]：[renderRegions]（一次请求分几批画；[cache] 是这次请求自己的，只放补丁和膜）
  Future<_Prepared> _prepare(
    DocRenderRequest req, {
    required TileCache? cache,
    bool batched = false,
  }) async {
    final spec = req.purpose.spec;
    assert(
      req.source.info.sameGrid(req.document.source),
      '源图网格 ${req.source.info} 与文档的 ${req.document.source} 不符',
    );
    final doc = await resolvePendingSpotHeals(spec.document(req.document), req.source);
    final p = _plan(req, doc, cache: cache, batched: batched);

    // 开始前检查图里所有节点的 shader：缺一个整次渲染失败，不跳过任何 pass
    final missing = shaders.missing(p.graph.shadersFor(p.tap));
    if (missing.isNotEmpty) {
      p.run.disposeAll();
      throw ShaderNotReady(missing);
    }
    try {
      // 调色用的纹理先装好：LUT 的装载序号要进键
      final develop = p.nodes.whereType<DocDevelopNode>().firstOrNull;
      if (develop != null) await p.run._developAssets(develop.params);
    } catch (_) {
      p.run.disposeAll();
      rethrow;
    }
    return p;
  }

  /// [_prepare] 里不碰 GPU 的那一部分：建图、定 LOD 和规范层、建这次渲染的执行状态。[doc] 是这个用途实际
  /// 渲染的文档（污点修复的源点已经解析）
  _Prepared _plan(
    DocRenderRequest req,
    EditDocument doc, {
    required TileCache? cache,
    bool batched = false,
  }) {
    final spec = req.purpose.spec;
    final tap = _tapOf(spec, req.maskLocal);
    final graph = DocGraphBuilder.build(doc, maskLocal: tap.local);
    final nodes = graph.nodesFor(tap);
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
    final run = _Run(
      this,
      doc,
      chain,
      req.source,
      canonFrame,
      k ?? 0,
      supersample,
      nodes,
      cache: cache,
      batched: batched,
      priority: req.transient ? CachePriority.transient : CachePriority.normal,
      cancelled: req.isCancelled,
    );
    return _Prepared(graph, tap, nodes, k, canonFrame, run);
  }

  /// 测试、字段审计用：不渲染、不碰 GPU，给出 [req] 下各个缓存条目的内容键——
  /// 每个 tile 的最终结果（`final:<tile>`）、`warp` 之后的图（`warped:<tile>`）、各个局部调整的蒙版
  /// （`mask:<局部调整>:<tile>`）；规范空间的截断点只有 `final`。[tiles] 不给时是这一层的全部 tile。
  /// 还没有源点的污点修复不解析（它不进渲染图），LUT 的装载序号按 0 算
  @visibleForTesting
  Map<String, int> debugKeys(DocRenderRequest req, {Iterable<TileId>? tiles}) {
    final p = _plan(req, req.purpose.spec.document(req.document), cache: null);
    final run = p.run;
    try {
      if (p.tap.canonical) return {'final': run.keys.finalKey(p.tap, run._outputLayer, run._outputLayer)};
      final layer = TileLayer.output(run.chain.outputSize, p.k!);
      final out = <String, int>{};
      for (final id in tiles ?? layer.tiles) {
        final tile = layer.rectOf(id);
        final rect = run.withHalo(p.nodes, tile, layer.bounds);
        out['final:$id'] = run.keys.finalKey(p.tap, rect, tile);
        if (p.nodes.any((n) => n is GeometryWarpNode)) out['warped:$id'] = run.keys.warpedKey(rect);
        for (final n in p.nodes) {
          if (n is MaskComposeNode) out['mask:${n.local.id.value}:$id'] = run.keys.maskKey(n, rect);
        }
      }
      return out;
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
      cache: null,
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

/// [DocRenderExecutor._prepare] 的结果
class _Prepared {
  final DocGraph graph;
  final DocTap tap;
  final List<DocNode> nodes;

  /// 输出 LOD（规范空间的截断点为 null）
  final int? k;
  final RasterFrame canonFrame;
  final _Run run;

  const _Prepared(this.graph, this.tap, this.nodes, this.k, this.canonFrame, this.run);
}

/// develop pass 用的纹理（LUT、曲线表）：一次渲染准备一次，各个 tile 共用
class _DevelopAssets {
  final ui.Image? lutA;
  final int lutSizeA;
  final ui.Image? lutB;
  final int lutSizeB;
  final ui.Image? curve;

  /// LUT 的装载序号（没有装上时为 0）：进缓存的键
  final int lutSerialA, lutSerialB;

  const _DevelopAssets(
    this.lutA,
    this.lutSizeA,
    this.lutB,
    this.lutSizeB,
    this.curve, {
    this.lutSerialA = 0,
    this.lutSerialB = 0,
  });

  void dispose() {
    lutA?.dispose();
    lutB?.dispose();
    curve?.dispose();
  }
}

/// 输出层的一个矩形开始画之前从缓存里取出来的检查点（取出来就在这次渲染里钉住了）
class _RectCheckpoints {
  /// `warp` 之后的图（没有命中时为 null）
  ui.Image? warped;

  /// 命中的蒙版（按局部调整）
  final masks = <NodeId, ui.Image>{};

  void dispose() {
    warped?.dispose();
    warped = null;
    for (final img in masks.values) {
      img.dispose();
    }
    masks.clear();
  }
}

/// 一次渲染的执行状态。图像的所有权：每个字段持有自己那张图，换掉时释放旧的。
///
/// 规范空间的节点（源图、降噪、修饰层）在这里执行：整层（[prepareCanon]），或者只算要读的那一块
/// （[prepareCanonRegion]）；输出空间的节点在 [_RectRun] 里对一个矩形执行：整图渲染（[execute]）的矩形是整层，
/// [renderRect] 的矩形是一个 tile（带锐化时外扩 halo）
class _Run {
  final DocRenderExecutor ex;
  final EditDocument doc;
  final GeometryChain chain;
  final CanonicalSource source;
  final RasterFrame canonFrame;
  final int k;
  final bool supersample;

  /// 这次渲染执行的节点（截断点之前，含）
  final List<DocNode> nodes;

  /// 这次渲染用的缓存：执行器的（跨次、可能与别的执行器共用），或者 [batched] 时这次请求自己的；null = 不缓存
  final TileCache? cache;

  /// 一次请求分几批画（[DocRenderExecutor.renderRegions]）：[cache] 只放修饰层的补丁和膜，批与批之间还留着
  /// 源图的规范层
  final bool batched;

  /// 这次渲染放进缓存的条目的优先级
  final CachePriority priority;
  final bool Function()? cancelled;

  _Run(
    this.ex,
    this.doc,
    this.chain,
    this.source,
    this.canonFrame,
    this.k,
    this.supersample,
    this.nodes, {
    this.cache,
    this.batched = false,
    this.priority = CachePriority.normal,
    this.cancelled,
  });

  /// 检查点（最终结果、`warp` 之后、蒙版、整层的修饰结果、覆盖率、降噪后的底图、源图的规范层）经过缓存
  bool get checkpoints => cache != null && !batched;

  /// 修饰层的补丁、修复的膜经过缓存（按 [RetouchUnit.key]）
  bool get patchCache => cache != null;

  void checkCancelled() {
    if (cancelled?.call() ?? false) throw const DocRenderCancelled();
  }

  // ── 缓存条目的来源（[TileCache.link]）──
  //
  // 命中一个条目时，它是从哪些条目算出来的也记为刚用过：最终结果 ← 同一个矩形的 `warp` 结果和蒙版；
  // `warp` 的结果、整层的修饰结果 ← 这次渲染在规范空间里取用、放进去的东西（补丁、膜、降噪后的底图、源图的层）。
  // 它们是下一次编辑要用的，却不会被一直命中的 tile 取用。画笔覆盖率不算蒙版的来源：它只在那个组件的笔画变了的
  // 时候才用得上，去留由 `TileCache.putCoverage` 按「是不是正在画的组件」定

  static const _canonKinds = {
    CacheKind.patch,
    CacheKind.membrane,
    CacheKind.denoised,
    CacheKind.sourceLevel,
    CacheKind.retouched,
  };

  /// 这次渲染在规范空间里取用、放进缓存的条目，和从它们算出来的条目（`warp` 的结果、整层的修饰结果）
  final _canonUsed = <(CacheKind, int)>{};
  final _canonDerived = <(CacheKind, int)>[];

  /// 从缓存取（命中时返回一份 clone）
  ui.Image? fetch(CacheKind kind, int key) {
    final hit = cache!.get(kind, key);
    if (hit != null && _canonKinds.contains(kind)) _canonUsed.add((kind, key));
    return hit;
  }

  /// 渲染结束时：把规范空间里用过的条目记成这次算出来的 `warp` 结果的来源
  void linkStored() {
    if (cache == null || _canonDerived.isEmpty || _canonUsed.isEmpty) return;
    cache!.link(_canonDerived, _canonUsed.toList(growable: false));
    _canonDerived.clear();
  }

  /// 最终结果 [key] 的来源：同一个矩形的 `warp` 结果和各个局部调整的蒙版
  void linkOutput(CacheKind kind, int key, List<DocNode> nodes, TileRect tile, TileRect layer) {
    // 蒙版显示的结果就是蒙版条目：它的来源在算蒙版时记过了
    if (kind != CacheKind.finalTile) return;
    final rect = withHalo(nodes, tile, layer);
    cache!.link(
      [(kind, key)],
      [
        if (nodes.any((n) => n is GeometryWarpNode)) (CacheKind.warped, keys.warpedKey(rect)),
        for (final n in nodes)
          if (n is MaskComposeNode) (CacheKind.mask, keys.maskKey(n, rect)),
      ],
    );
  }

  /// 放进缓存（[image] 归缓存）。[at]：输出层（LOD [k]）里的矩形，tile 类的条目给（淘汰时按离视口的远近）
  void store(CacheKind kind, int key, ui.Image image, {TileRect? at, CachePriority? priority}) {
    if (_canonKinds.contains(kind)) _canonUsed.add((kind, key));
    if (kind == CacheKind.warped || kind == CacheKind.retouched) _canonDerived.add((kind, key));
    final s = lodScale;
    cache!.put(
      kind,
      key,
      image,
      priority: priority ?? this.priority,
      at: at == null ? null : ui.Rect.fromLTRB(at.left * s, at.top * s, at.right * s, at.bottom * s),
    );
  }

  // ── 键 ──

  late final List<DocNode> _prefixNodes = nodes.sublist(0, _retouchPrefix(nodes));
  late final DocDenoiseNode? _denoiseNode = _prefixNodes.whereType<DocDenoiseNode>().firstOrNull;

  /// 底图（源图在规范层上的像素，或它降噪之后）的键
  late final int baseKey = TileKeyer.baseKeyOf(source.identity, canonFrame, _denoiseNode);

  /// 这份文档的修饰层在规范 frame 上的计划（没有修饰段时为 null）。整层渲染和按区域渲染共用：补丁、膜的键，
  /// 规范层内容的键，层不透明度 < 1 时混合作用的矩形
  late final RetouchPlan? plan = _prefixNodes.any((n) => n is RetouchSegmentNode) ? _planFor(doc, _prefixNodes) : null;

  late final TileKeyer keys = TileKeyer(
    sourceKey: source.identity,
    canonFrame: canonFrame,
    chain: chain,
    geometryKey: TileKeyer.geometryKeyOf(doc),
    outputLod: k,
    supersample: supersample,
    nodes: nodes,
    plan: plan,
    baseKey: baseKey,
    outputLayer: _outputLayer,
    covBounds: _covBounds,
    covFrame: _covFrame,
    strokesIn: (c, abs) => abs == null ? _strokesIn(c, _covBounds) : _strokesIn(c, abs),
    lutSerialA: _devAssets?.lutSerialA ?? 0,
    lutSerialB: _devAssets?.lutSerialB ?? 0,
    salt: DocRenderExecutor._debugSalt,
  );

  /// 规范空间的结果：整层（[prepareCanon]），或者层里 [_canonRect] 那一块（[prepareCanonRegion]）
  ui.Image? _canon;
  TileRect? _canonRect;
  ui.Image? _layerInput;
  final _snapshots = <NodeId, ui.Image?>{};

  /// 按区域渲染时要留到这次渲染结束的图（快照的区域等）
  final _regionKeep = <ui.Image>[];

  // ── 输出空间的各个矩形共用，一次渲染里只准备一次 ──
  _DevelopAssets? _devAssets;

  /// 栅格组件的资产图（按组件 id）
  final _rasterImages = <String, ui.Image>{};

  /// 这次渲染里算过的覆盖率（按组件 id 和它在规范层像素网格上的矩形）：几个矩形读同一块时只算一次
  final _covMemo = <(String, TileRect), ({ui.Image image, TileRect rect})>{};

  /// 画笔组件的空间索引（按组件 id）
  final _strokeIndex = <String, StrokeIndex>{};

  /// 按 tile 渲染时一个局部调整的画笔组件合用的覆盖率区域（[_covFrame] 的像素矩形，[planRects]）；
  /// 没有这一项 = 没有合并（各个矩形用各自的区域）
  final _covGroup = <NodeId, TileRect>{};

  /// 各个矩形（外扩 halo 之后）从缓存里取出来的检查点（[planRects]）
  final _ck = <TileRect, _RectCheckpoints>{};

  /// 画笔覆盖率的层：规范层的像素网格上的矩形（可以比源图大），和它的 frame
  late final TileRect _covBounds = coverageBoundsFor(chain, canonFrame);
  late final RasterFrame _covFrame = coverageFrameOf(_covBounds, chain, canonFrame);

  ShaderRegistry get shaders => ex.shaders;
  double get lodScale => (1 << k).toDouble();

  /// 输出层（LOD k）的像素范围
  late final TileRect _outputLayer = () {
    final size = chain.warpGeometry(outputLod: k).outputSize;
    return TileRect(0, 0, size.width, size.height);
  }();

  void _setCanon(ui.Image? v) {
    final old = _canon;
    if (old != null && !identical(old, v)) old.dispose();
    _canon = v;
  }

  /// 节点 [n] 是哪个局部调整的蒙版节点（覆盖率、渐变、明亮度范围、组合）；不是蒙版节点时为 null
  static NodeId? _maskLocalOf(DocNode n) => switch (n) {
    CoverageRasterNode(:final local) ||
    CoverageWarpNode(:final local) ||
    AnalyticMaskNode(:final local) ||
    RangeMaskNode(:final local) => local,
    MaskComposeNode(:final local) => local.id,
    _ => null,
  };

  /// 修饰层及之前的节点（源图、降噪、修饰段）的个数
  static int _retouchPrefix(List<DocNode> nodes) {
    var i = 0;
    while (i < nodes.length &&
        (nodes[i] is DocSourceNode || nodes[i] is DocDenoiseNode || nodes[i] is RetouchSegmentNode)) {
      i++;
    }
    return i;
  }

  /// 规范空间的节点（[nodes] 开头的源图、降噪、修饰段）：整层执行，结果在 [_canon]。
  /// 检查点（[CacheKind.retouched]）：键 = 规范层整层的内容键（底图 + 全部修饰单元），命中时直接取用。只有
  /// 源图一个节点时不做检查点：结果就是源图的那一层（[_sourceLevel] 自己记着），再另存一份只是多一次读回
  /// 和一张同样大的图（全尺寸时 96 MB）
  Future<void> prepareCanon(List<DocNode> nodes) async {
    final prefix = _retouchPrefix(nodes);
    final key = checkpoints && prefix > 1 ? keys.canonKey(null) : null;
    if (key != null) {
      final hit = fetch(CacheKind.retouched, key);
      if (hit != null) {
        _setCanon(hit);
        return;
      }
    }
    for (var i = 0; i < prefix; i++) {
      checkCancelled();
      ex._ran(nodes[i].kind);
      switch (nodes[i]) {
        case DocSourceNode():
          _setCanon(await _sourceLevel());
        case final DocDenoiseNode n:
          _setCanon(await _denoise(n, _canon!));
        case final RetouchSegmentNode n:
          await _retouch(n);
        default:
          throw StateError('不是规范空间的节点：${nodes[i]}');
      }
    }
    // 检查点要留到以后的渲染：另存成独立的图（rasterizePass 第 3 条）
    if (key != null) {
      _canon = await detachImage(_canon!);
      store(CacheKind.retouched, key, _canon!.clone());
    }
  }

  /// 整图渲染：输出空间的矩形 = 整层
  Future<ui.Image> execute(List<DocNode> nodes, DocTap tap) async {
    final prefix = _retouchPrefix(nodes);
    if (tap.canonical) {
      assert(prefix == nodes.length);
      await prepareCanon(nodes);
      final out = _canon!;
      _canon = null;
      return out;
    }
    final layer = _outputLayer;
    if (checkpoints) _pin(nodes, tap, layer);
    return _runRect(nodes, tap, layer, layer, wholeRender: true);
  }

  /// 输出层里的一个矩形（[tile]，层的像素矩形；[layer] 是整层的范围）。之前要先 [planRects]、
  /// [prepareCanonRegion]。
  ///
  /// 带锐化时锐化之前的节点在「tile ⊕ halo」的矩形上执行（裁到层内），锐化读这一块、只画 [tile]：
  /// 锐化之前的节点都是逐像素的，在这个矩形上画出来就是整层在那里的内容，锐化按层的像素下标取样
  /// （层的边上钳边），所以结果与整层渲染逐位相同
  Future<ui.Image> renderRect(List<DocNode> nodes, DocTap tap, TileRect tile, TileRect layer) =>
      _runRect(nodes, tap, tile, layer);

  /// 截断点是蒙版显示时，节点 [n] 的结果会不会被用到：只有这个局部调整自己的蒙版节点、warp（给出画布的
  /// 尺寸）、以及它有明亮度范围组件时的调色。别的局部调整不影响它的蒙版，不用算
  bool _neededForMask(DocNode n, NodeId local, bool hasRange) => switch (n) {
    GeometryWarpNode() => true,
    DocDevelopNode() => hasRange,
    _ => _maskLocalOf(n) == local,
  };

  /// 在输出层的矩形 [tile] 上执行输出空间的节点。用上取出来的检查点（[_ck]）：`warp` 之后的图命中时不需要
  /// 规范层；一个局部调整的蒙版命中时跳过它的组件节点和组合。算出来的 `warp` 结果和蒙版放进缓存
  ///
  /// [wholeRender]：整图渲染（[execute]）——规范层到这里才算（`warp` 之后的图命中时不用算），warp 之后就放掉
  Future<ui.Image> _runRect(
    List<DocNode> nodes,
    DocTap tap,
    TileRect tile,
    TileRect layer, {
    bool wholeRender = false,
  }) async {
    final prefix = _retouchPrefix(nodes);
    final rect = withHalo(nodes, tile, layer);
    final whole = rect == layer;
    final ck = _ck.remove(rect);
    final maskTap = tap.kind == DocTapKind.mask ? tap.local : null;
    final maskHasRange = maskTap != null && nodes.any((n) => n is RangeMaskNode && n.local == maskTap);
    final rr = _RectRun(
      this,
      rect,
      outRect: tile,
      whole: whole,
      needDeveloped: nodes.any((n) => n is RangeMaskNode),
    );
    try {
      var start = prefix;
      final warped = ck?.warped;
      if (warped != null) {
        ck!.warped = null;
        rr.image = warped;
        start = nodes.indexWhere((n) => n is GeometryWarpNode) + 1;
        assert(start > 0);
      } else if (wholeRender) {
        await prepareCanon(nodes);
      }
      for (var i = start; i < nodes.length; i++) {
        final n = nodes[i];
        checkCancelled();
        if (maskTap != null && !_neededForMask(n, maskTap, maskHasRange)) continue;
        final local = _maskLocalOf(n);
        final hit = local == null ? null : ck?.masks[local];
        if (hit != null) {
          // 这个局部调整的蒙版已经有了：它的组件节点不用算，到组合节点时直接用
          if (n is MaskComposeNode) {
            ck!.masks.remove(local);
            rr.composed?.dispose();
            rr.composed = hit;
          }
          continue;
        }
        await rr.exec(n);
        if (checkpoints) {
          // 检查点要留到以后的渲染：另存成独立的图（rasterizePass 第 3 条）
          if (n is GeometryWarpNode) {
            rr.image = await detachImage(rr.image!);
            store(CacheKind.warped, keys.warpedKey(rect), rr.image!.clone(), at: rect);
          } else if (n is MaskComposeNode) {
            rr.composed = await detachImage(rr.composed!);
            store(CacheKind.mask, keys.maskKey(n, rect), rr.composed!.clone(), at: rect);
          }
        }
        // 整图：几何之后不再需要规范空间的图
        if (wholeRender && n is GeometryWarpNode) _setCanon(null);
      }
      final out = rr.take(tap);
      // 有 halo 就一定有锐化，它是最后一个节点、只画了 tile
      assert(out.width == tile.width && out.height == tile.height, '$tap 的结果不是 $tile 那么大');
      return out;
    } finally {
      rr.dispose();
      ck?.dispose();
    }
  }

  /// [tile] 外扩锐化的 halo（[sharpenHalo]：模糊核的半宽、蒙版梯度的 ±r 再多 1 个纹素；没有锐化时为 0），
  /// 裁到层内
  TileRect withHalo(List<DocNode> nodes, TileRect tile, TileRect layer) {
    var halo = 0;
    for (final n in nodes) {
      if (n is DocSharpenNode) halo = sharpenHalo(n, lodScale);
    }
    return tile.inflate(halo).intersect(layer);
  }

  /// 从缓存里取出矩形 [tile] 用得上的检查点（钉在这次渲染里），返回它外扩 halo 之后的矩形
  TileRect _pin(List<DocNode> nodes, DocTap tap, TileRect tile, {TileRect? layer}) {
    final rect = withHalo(nodes, tile, layer ?? _outputLayer);
    if (_ck.containsKey(rect)) return rect;
    final c = _ck[rect] = _RectCheckpoints();
    final maskTap = tap.kind == DocTapKind.mask ? tap.local : null;
    for (final n in nodes) {
      if (n is! MaskComposeNode) continue;
      if (maskTap != null && n.local.id != maskTap) continue;
      final hit = fetch(CacheKind.mask, keys.maskKey(n, rect));
      if (hit != null) c.masks[n.local.id] = hit;
    }
    if (nodes.any((n) => n is GeometryWarpNode)) {
      c.warped = fetch(CacheKind.warped, keys.warpedKey(rect));
    }
    return rect;
  }

  /// 按 tile / 按批渲染之前调用：对这次要画的矩形（[tiles]，输出层的像素矩形）
  /// - 有缓存时取出各自用得上的检查点；
  /// - 把还要算蒙版的矩形需要的覆盖率区域按局部调整合成一块（[_covGroup]），这个局部调整的每个画笔组件在这
  ///   一块上只光栅化一次，各个矩形的 warp 都读它。
  ///
  /// 为什么不按规范空间的 512 网格光栅化再拼（6c 的第一版是这样）：几何需要插值的文档读细一层的规范图，
  /// 一个输出 tile 的原像跨 12–16 个规范 tile；每一笔在它碰到的每个规范 tile 里各画一次。
  /// 2304FPN6DC 上 4 个可见 tile 是 90 次光栅化、约 1400 次 draw，比整幅画一次（约 500 次 draw）还慢；格子还把
  /// 要画的面积凑整了（6g 的选型探针：冷的时候慢 1.5–3.7 倍、多占 2–6 倍）。合成一块之后每一笔只画一次，
  /// 与区域不相交的笔画不画。
  ///
  /// 合起来的区域超过 [kWarpInputMaxPixels] 时不合并（各个矩形用各自的区域）；算不出保守区域的矩形不参加合并
  /// （它读整幅）
  void planRects(List<DocNode> nodes, DocTap tap, List<TileRect> tiles, TileRect layer) {
    _covGroup.clear();
    final rects = [
      for (final t in tiles) checkpoints ? _pin(nodes, tap, t, layer: layer) : withHalo(nodes, t, layer),
    ];
    final maskTap = tap.kind == DocTapKind.mask ? tap.local : null;
    final locals = <NodeId>{
      for (final n in nodes)
        if (n is CoverageRasterNode && (maskTap == null || n.local == maskTap)) n.local,
    };
    for (final local in locals) {
      TileRect? union;
      var whole = false;
      for (final rect in rects) {
        if (_ck[rect]?.masks.containsKey(local) ?? false) continue; // 蒙版已经有了，不需要覆盖率
        if (rect == layer) {
          whole = true; // 整层：读整幅
          break;
        }
        final r = keys.coverageInput(rect);
        if (r == null) continue;
        union = union == null ? r : union.expandToInclude(r);
      }
      if (whole ||
          union == null ||
          union.area > kWarpInputMaxPixels ||
          union.width > kWarpInputMaxEdge ||
          union.height > kWarpInputMaxEdge) {
        continue;
      }
      _covGroup[local] = union;
    }
  }

  /// [tiles] 里还需要规范层的那些（`warp` 之后的图没有命中的）
  List<TileRect> rectsNeedingCanon(List<DocNode> nodes, List<TileRect> tiles, TileRect layer) => [
    for (final t in tiles)
      if (_ck[withHalo(nodes, t, layer)]?.warped == null) t,
  ];

  /// 一批矩形画完（[DocRenderExecutor.renderRegions]）：放掉只属于这一批的中间结果——规范层的那一块、
  /// 覆盖率、快照的区域。develop 的纹理、栅格组件的资产图、笔画的空间索引留给下一批
  void endBatch() {
    _setCanon(null);
    _canonRect = null;
    _covGroup.clear();
    for (final img in [for (final c in _covMemo.values) c.image, ..._regionKeep]) {
      img.dispose();
    }
    _covMemo.clear();
    _regionKeep.clear();
    for (final c in _ck.values) {
      c.dispose();
    }
    _ck.clear();
  }

  void disposeAll() {
    linkStored();
    _levelMemo?.dispose();
    for (final img in [_canon, _layerInput]) {
      img?.dispose();
    }
    for (final img in _snapshots.values) {
      img?.dispose();
    }
    for (final img in _regionKeep) {
      img.dispose();
    }
    for (final img in _rasterImages.values) {
      img.dispose();
    }
    for (final c in _covMemo.values) {
      c.image.dispose();
    }
    for (final c in _ck.values) {
      c.dispose();
    }
    _devAssets?.dispose();
  }

  // ── 规范空间 C ──

  /// 源图在 [canonFrame] 上的像素：逐级减半（每次正好是 2×2 盒式平均），最后一步缩放到目标尺寸。
  /// 有缓存时按（源图身份, 尺寸）记住（[CacheKind.sourceLevel]），下次直接取用（改降噪、画修饰笔画时不再从
  /// 全尺寸的源图缩小一遍；完整的金字塔在源图金字塔那一步）。
  ///
  /// 记住的图**不**另存（[detachImage]）：Skia 上它带着的只有源图（本来就活着）和中间的几级
  /// （加起来不到源图的 1 / 3），链不会再变长；另存要把它读回 CPU（约 6.7 ms / MP），比重新缩小一遍
  /// 还贵。换源图时缓存清空，它们随之放掉
  Future<ui.Image> _sourceLevel() async {
    final tw = canonFrame.width, th = canonFrame.height;
    if (source.image.width == tw && source.image.height == th) return source.image.clone();
    if (batched) {
      // 分批画：这次请求里只缩小一次（同样不另存，理由同上）
      return (_levelMemo ??= await _makeSourceLevel()).clone();
    }
    return _makeSourceLevel();
  }

  /// [batched] 时这次请求里记住的源图规范层
  ui.Image? _levelMemo;

  Future<ui.Image> _makeSourceLevel() async {
    final tw = canonFrame.width, th = canonFrame.height;
    final key = contentKey(['level', source.identity, tw, th]);
    if (checkpoints) {
      final hit = fetch(CacheKind.sourceLevel, key);
      if (hit != null) return hit;
    }
    var img = source.image;
    var owned = false;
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
    if (checkpoints) store(CacheKind.sourceLevel, key, img.clone(), priority: CachePriority.normal);
    return img;
  }

  /// 降噪：[input] 是规范层里 [inRect] 那一块（null = 整层），输出层里 [outRect] 那一块（null = 整层）。
  /// [inRect] 要包住 [outRect] ⊕ [denoiseHalo]（裁到层内）；邻域取样按层的像素下标、钳到层内，所以结果与
  /// 整层降噪在那里的像素逐位相同。
  ///
  /// 颜色降噪在低分辨率上求（[DenoisePlan]，因子 f）：A `denoise_chroma_down` 把每 f×f 块的色度平均（f = 1 时省掉）→
  /// B `denoise_chroma` 低分辨率上的双边 → C `denoise` 明度双边 + 色度按亮度引导上采样。低分辨率网格锚在层的原点，
  /// A、B 只画 [outRect] 用到的那些块（按 f 向外取整、上采样再扩 1 块、A 再扩 B 的核半宽），同样逐位相同
  Future<ui.Image> _denoise(DocDenoiseNode n, ui.Image input, {TileRect? inRect, TileRect? outRect}) async {
    final layer = TileRect(0, 0, canonFrame.width, canonFrame.height);
    final inR = inRect ?? layer;
    final out = outRect ?? layer;
    assert(input.width == inR.width && input.height == inR.height);
    // 规范层的缩放：1 个规范像素 = 几个 C 的 L0 像素（空间核、值域 σ、颜色的低分辨率因子按它定，§3.5.10）
    final plan = DenoisePlan.of(n, denoiseLodScale);
    assert(inR.contains(out.inflate(plan.halo).intersect(layer)), '降噪的输入 $inR 没有包住 $out ⊕ ${plan.halo}');
    assert(() {
      if (ex.debugDenoiseRects.length >= 64) ex.debugDenoiseRects.removeAt(0);
      ex.debugDenoiseRects.add(out);
      return true;
    }());
    final f = plan.factor;
    final low = TileRect(0, 0, (layer.width + f - 1) ~/ f, (layer.height + f - 1) ~/ f);
    ui.Image? chroma;
    var chromaRect = const TileRect(0, 0, 1, 1);
    try {
      if (plan.hasColor) {
        // C 读 [out] 的像素在低分辨率上的双线性邻居：按 f 向外取整再扩 1 块
        chromaRect = TileRect(
          out.left ~/ f - 1,
          out.top ~/ f - 1,
          (out.right + f - 1) ~/ f + 1,
          (out.bottom + f - 1) ~/ f + 1,
        ).intersect(low);
        if (f > 1) {
          final downRect = chromaRect.inflate(plan.chromaTaps).intersect(low);
          final a = NamedUniforms.of(shaders, ShaderId.denoiseChromaDown);
          a.vec4('uInRect', inR.left.toDouble(), inR.top.toDouble(), inR.width.toDouble(), inR.height.toDouble());
          a.vec4('uValidRect', 0, 0, layer.width.toDouble(), layer.height.toDouble());
          a.float('uFactor', f.toDouble());
          a.sampler('uImage', input);
          a.debugExpectAll(shaderUniformNames[ShaderId.denoiseChromaDown]!);
          // 两倍宽：低分辨率像素 (I, J) 的色度在纹素 (2I, J)、亮度在 (2I + 1, J)
          final down = await passToRect(
            a,
            TileRect(2 * downRect.left, downRect.top, 2 * downRect.right, downRect.bottom),
          );
          try {
            chroma = await _denoiseChroma(plan, down, downRect, chromaRect, low, direct: false);
          } finally {
            down.dispose();
          }
        } else {
          chroma = await _denoiseChroma(plan, input, inR, chromaRect, low, direct: true);
        }
      }
      final u = NamedUniforms.of(shaders, ShaderId.denoise);
      u.vec4('uInRect', inR.left.toDouble(), inR.top.toDouble(), inR.width.toDouble(), inR.height.toDouble());
      u.vec4('uValidRect', 0, 0, layer.width.toDouble(), layer.height.toDouble());
      u.vec4Array('uLumaKernel', plan.lumaKernel);
      u.float('uLumaTaps', plan.lumaTaps.toDouble());
      u.float('uLumaSigma', plan.lumaSigma);
      u.float('uLuma', plan.lumaMix);
      u.vec4(
        'uChromaRect',
        chromaRect.left.toDouble(),
        chromaRect.top.toDouble(),
        chromaRect.width.toDouble(),
        chromaRect.height.toDouble(),
      );
      u.vec2('uLowSize', low.width.toDouble(), low.height.toDouble());
      u.float('uFactor', f.toDouble());
      u.vec2('uGuide', plan.guide.luma, plan.guide.chroma);
      u.float('uColor', plan.hasColor ? plan.colorMix : 0.0);
      u.sampler('uImage', input);
      u.sampler('uChroma', chroma ?? blankSamplerImage());
      u.debugExpectAll(shaderUniformNames[ShaderId.denoise]!);
      return await passToRect(u, out);
    } finally {
      chroma?.dispose();
    }
  }

  /// 降噪的 B：低分辨率层（[low]）上 [rect] 那一块的色度双边（按亮度交叉引导）。[input] 覆盖低分辨率层里 [inRect]
  /// 那一块：A 的两倍宽的输出（色度 + 亮度，[direct] = false），或 f = 1 时规范层的 RGB（[direct] = true，
  /// 低分辨率层就是规范层）
  Future<ui.Image> _denoiseChroma(
    DenoisePlan plan,
    ui.Image input,
    TileRect inRect,
    TileRect rect,
    TileRect low, {
    required bool direct,
  }) {
    final u = NamedUniforms.of(shaders, ShaderId.denoiseChroma);
    u.vec4('uInRect', inRect.left.toDouble(), inRect.top.toDouble(), inRect.width.toDouble(), inRect.height.toDouble());
    u.vec4('uValidRect', 0, 0, low.width.toDouble(), low.height.toDouble());
    u.vec4Array('uKernel', plan.chromaKernel);
    u.float('uTaps', plan.chromaTaps.toDouble());
    u.vec2('uSigma', plan.chromaSigma.chroma, plan.chromaSigma.luma);
    u.float('uDirect', direct ? 1.0 : 0.0);
    u.sampler('uImage', input);
    u.debugExpectAll(shaderUniformNames[ShaderId.denoiseChroma]!);
    return passToRect(u, rect);
  }

  /// 降噪的 uLodScale：1 个规范像素 = 几个 C 的 L0 像素
  double get denoiseLodScale => doc.source.width / canonFrame.width;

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
      _layerInput?.dispose();
      _layerInput = input.clone();
    }
    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder);
    canvas.drawImage(input, ui.Offset.zero, ui.Paint());
    final layer = TileRect(0, 0, canonFrame.width, canonFrame.height);
    final ctx = RetouchPaintContext(
      shaders: shaders,
      rasterizer: ex._raster,
      canvas: canvas,
      input: input,
      inputRect: layer,
      frame: canonFrame,
      sourcePixels: _sourcePixels,
      snapshot: (id, _) async {
        final img = await _snapshot(id);
        return img == null ? null : (image: img, rect: layer);
      },
      membranes: !patchCache || !_hasMembranes(n)
          ? null
          : (s, compute) => _membranesFor(plan!.membraneKeys[s], compute),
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
    _setCanon(out);
    final layerInput = _layerInput;
    if (n.lastOfLayer && layerInput != null) {
      // 层的不透明度：mix(层输入, 层结果, opacity)，只在这一层的笔画写过的矩形里（与按区域渲染的混合补丁
      // 相同）。别处层结果就是层输入，但 Impeller 上 x·α + x·(1 − α) 不一定取整回 x，整层混合会让没有笔画的
      // 地方差 1 级
      final result = _canon!;
      final clip = ui.Path();
      for (final u in plan!.units) {
        if (!u.isMix && u.layer == n.layer.id) clip.addRect(u.rect.toRect());
      }
      final blended = await drawToImage(result.width, result.height, (c) {
        c.drawImage(layerInput, ui.Offset.zero, ui.Paint());
        c.save();
        c.clipPath(clip, doAntiAlias: false);
        c.drawImage(
          result,
          ui.Offset.zero,
          ui.Paint()..color = ui.Color.fromRGBO(0, 0, 0, n.layer.opacity.clamp(0.0, 1.0)),
        );
        c.restore();
      });
      _setCanon(blended);
      layerInput.dispose();
      _layerInput = null;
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
        cache: null,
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

  // ── 规范空间按区域（[renderTiles]，阶段 6 子步骤 d）──

  static bool _hasMembranes(DocNode n) =>
      n is RetouchSegmentNode &&
      n.strokes.any((s) => retouchRuntimeFor(s.toolId)?.hasMembranes ?? false);

  /// [doc] 的修饰层（[prefix] 里的修饰段）在规范 frame 上的计划
  RetouchPlan _planFor(EditDocument doc, Iterable<DocNode> prefix) {
    final denoise = prefix.whereType<DocDenoiseNode>().firstOrNull;
    return RetouchPlan.build(
      segments: prefix.whereType<RetouchSegmentNode>().toList(),
      frame: canonFrame,
      baseKey: TileKeyer.baseKeyOf(source.identity, canonFrame, denoise),
      snapshotKey: (id) => _snapshotKey(doc, id),
    );
  }

  /// 历史画笔引用的快照的内容键：快照本身和比它早的快照（快照子文档里的历史画笔只能引用更早的）
  static int _snapshotKey(EditDocument doc, NodeId id) {
    final snap = doc.snapshots[id];
    if (snap is! HistorySnapshot) return 0;
    return retouchKey([
      'snapshot',
      snap.fp,
      [
        for (final e in doc.snapshots.values)
          if (e is HistorySnapshot && e.at.isBefore(snap.at)) e.fp,
      ],
    ]);
  }

  /// 修复的膜：按 [key] 查缓存（[patchCache] 时），缺的时候 [compute]。返回的图归调用方
  Future<List<ui.Image>> _membranesFor(int? key, Future<List<ui.Image>> Function() compute) async {
    if (!patchCache || key == null) {
      ex.debugMembranesComputed++;
      return compute();
    }
    final k0 = contentKey(['membrane', key, 0]), k1 = contentKey(['membrane', key, 1]);
    final a = fetch(CacheKind.membrane, k0);
    final b = fetch(CacheKind.membrane, k1);
    if (a != null && b != null) {
      ex.debugMembraneHits++;
      return [a, b];
    }
    a?.dispose();
    b?.dispose();
    ex.debugMembranesComputed++;
    // 膜要留到以后的渲染：另存成独立的图（rasterizePass 第 3 条）
    final pair = [for (final img in await compute()) await detachImage(img)];
    store(CacheKind.membrane, k0, pair[0].clone(), priority: CachePriority.normal);
    store(CacheKind.membrane, k1, pair[1].clone(), priority: CachePriority.normal);
    return pair;
  }

  /// 按 tile 渲染之前调用：规范空间的节点只算这次请求的各个 tile（[outRects]，输出层的像素矩形；[outLayer]
  /// 是整层）要读的那一块区域 R0（warp 输入区域的并），结果在 [_canon]、[_canonRect]。
  ///
  /// - 只有源图：直接用源图的那一层（整层，执行器记着），不另拼；
  /// - 有降噪 / 修饰层：底图（源图层级，或它在要用的区域上降噪的结果）+ 与 R0 相交的笔画补丁拼成 R0
  ///   （[_canonRegionOf]）。补丁 = 一笔（或长笔画的一块）在它的覆盖率矩形上的完整合成结果，按
  ///   [RetouchUnit.key] 缓存，所以平移、改调色、在别处加一笔都不用重算已有的笔画；不保留整层。
  ///
  /// 有 tile 算不出保守的输入区域、或者 R0 超过上限时 R0 是整层
  Future<void> prepareCanonRegion(List<DocNode> nodes, List<TileRect> outRects, TileRect outLayer) async {
    final prefix = _retouchPrefix(nodes);
    final layer = TileRect(0, 0, canonFrame.width, canonFrame.height);
    if (outRects.isEmpty) {
      // `warp` 之后的图都从缓存里取到了：这次不需要规范层
      _setCanon(null);
      _canonRect = null;
      return;
    }
    ex._ran(DocNodeKind.source);
    if (prefix <= 1) {
      _setCanon(await _sourceLevel());
      _canonRect = null;
      return;
    }
    TileRect? r0;
    for (final out in outRects) {
      final r = keys.canonInput(withHalo(nodes, out, outLayer));
      if (r == null) {
        r0 = layer;
        break;
      }
      r0 = r0 == null ? r : r0.expandToInclude(r);
    }
    if (r0 == null ||
        r0.area > kWarpInputMaxPixels ||
        r0.width > kWarpInputMaxEdge ||
        r0.height > kWarpInputMaxEdge) {
      r0 = layer;
    }
    final region = await _canonRegionOf(doc, nodes.take(prefix).toList(), r0.intersect(layer));
    _setCanon(region.image);
    _canonRect = region.rect == layer ? null : region.rect;
  }

  /// [doc] 的规范空间节点（[prefix]：源图、降噪、修饰段）在层里 [r0] 上的结果：图和它在层里的矩形（包住 [r0]；
  /// 没有修饰笔画碰到 [r0] 时直接是底图，可能更大）。图归调用方。
  ///
  /// 与整层渲染逐位相同：补丁里一笔的画法、取样与整层时相同（shader 按层的像素下标取样，画布平移），读的段输入
  /// 由段号更小的补丁拼成、写在下标更小的补丁之上（[RetouchPlan]）
  Future<({ui.Image image, TileRect rect})> _canonRegionOf(
    EditDocument doc,
    List<DocNode> prefix,
    TileRect r0,
  ) async {
    final layer = TileRect(0, 0, canonFrame.width, canonFrame.height);
    final denoise = prefix.whereType<DocDenoiseNode>().firstOrNull;
    // 主文档的计划一次渲染里只建一次；快照子文档各建各的
    final plan = identical(doc, this.doc) ? (this.plan ?? _planFor(doc, prefix)) : _planFor(doc, prefix);
    final units = plan.units;

    // 要用的补丁：缓存里有的先取出来（这一批里钉住），其余的按下标顺序算
    final patches = <int, ui.Image>{};
    try {
      final toCompute = <int>[];
      final need = plan.needed(
        [r0],
        have: patchCache ? (u) => cache!.contains(CacheKind.patch, u.key) : null,
      );
      for (final i in need) {
        final hit = patchCache ? fetch(CacheKind.patch, units[i].key) : null;
        if (hit != null) {
          patches[i] = hit;
          ex.debugPatchHits++;
        } else {
          toCompute.add(i);
        }
      }

      // 底图：源图的那一层；有降噪时是它降噪之后的一块（输入是整层的源图层级）。
      // - 平时：在这次要拼的所有矩形（R0、要算的单元的写 / 读矩形）的外包上降噪一次；
      // - 分批画（导出）：只在 R0 上降噪；写 / 读矩形不在 R0 里的单元各自在它的外包上降噪一小块、用完就放
      //   （[pieceLevel]）。仿制 / 修复的源可以离目标很远，外包会接近整层：导出每一批都这样的话，降噪的像素数
      //   是整层的好几倍，显存里还多一张整层那么大的图
      final level = await _sourceLevel();
      final ui.Image base;
      final TileRect baseRect;
      ui.Image? pieceLevel;
      if (denoise == null) {
        base = level;
        baseRect = layer;
      } else {
        var d = r0;
        if (!batched) {
          for (final i in toCompute) {
            final u = units[i];
            d = d.expandToInclude(u.rect);
            if (u.read != null) d = d.expandToInclude(u.read!);
          }
        }
        d = d.intersect(layer);
        // 降噪后的底图是整层上逐像素的确定函数：按区域留在缓存里，包住要的区域的一块直接用
        // （加一笔修饰、平移一点时不再重新降噪）
        final cacheable = checkpoints && d.area <= DocRenderExecutor.kDenoisedCacheMaxPixels;
        final found = cacheable ? cache!.findRegion(CacheKind.denoised, plan.baseKey, d) : null;
        if (found != null) {
          _canonUsed.add((CacheKind.denoised, found.key));
          base = found.image;
          baseRect = found.rect;
          level.dispose();
        } else {
          // 向外对齐到 256 的网格：下一次要的区域稍有不同时也能包住
          final dr = cacheable ? _snapOut(d, 256).intersect(layer) : d;
          ui.Image img;
          try {
            ex._ran(DocNodeKind.denoise);
            img = await _denoise(denoise, level, outRect: dr);
            if (cacheable) {
              img = await detachImage(img);
              final regionKey = contentKey(['denoised', plan.baseKey, dr.left, dr.top, dr.right, dr.bottom]);
              _canonUsed.add((CacheKind.denoised, regionKey));
              cache!.putRegion(CacheKind.denoised, regionKey, plan.baseKey, dr, img.clone());
            }
          } catch (_) {
            level.dispose();
            rethrow;
          }
          base = img;
          baseRect = dr;
          if (batched && toCompute.isNotEmpty) {
            pieceLevel = level;
          } else {
            level.dispose();
          }
        }
      }

      var baseOwned = true;
      try {
        for (final i in toCompute) {
          checkCancelled();
          final u = units[i];
          // 这个单元要的底图：写的矩形和读的矩形
          var b = base, bRect = baseRect;
          ui.Image? piece;
          if (pieceLevel != null) {
            final need = (u.read == null ? u.rect : u.rect.expandToInclude(u.read!)).intersect(layer);
            if (!baseRect.contains(need)) {
              b = piece = await _denoise(denoise!, pieceLevel, outRect: need);
              bRect = need;
            }
          }
          ui.Image img;
          try {
            img = u.isMix
                ? await _mixPatch(u, units, patches, b, bRect)
                : await _strokePatch(doc, plan, u, patches, b, bRect);
          } finally {
            piece?.dispose();
          }
          ex.debugPatchesComputed++;
          if (patchCache) {
            // 补丁要留到以后的渲染：另存成独立的图（rasterizePass 第 3 条）
            img = await detachImage(img);
            store(CacheKind.patch, u.key, img.clone(), priority: CachePriority.normal);
          }
          patches[i] = img;
        }
        final over = plan.overlapping(r0);
        if (over.isEmpty && baseRect.contains(r0)) {
          // 没有补丁碰到 R0：就是底图
          baseOwned = false;
          return (image: base, rect: baseRect);
        }
        return (image: await _composite(r0, over, units, patches, base, baseRect), rect: r0);
      } finally {
        if (baseOwned) base.dispose();
        pieceLevel?.dispose();
      }
    } finally {
      for (final img in patches.values) {
        img.dispose();
      }
    }
  }

  /// [r] 向外对齐到 [grid] 的整倍数
  static TileRect _snapOut(TileRect r, int grid) {
    int down(int v) => v - v % grid; // Dart 的 % 对正除数总是非负
    int up(int v) => down(v + grid - 1);
    return TileRect(down(r.left), down(r.top), up(r.right), up(r.bottom));
  }

  /// 层里 [rect] 上「底图 + [deps] 的补丁（按下标顺序，后面的盖住前面的）」的合成结果
  Future<ui.Image> _composite(
    TileRect rect,
    List<int> deps,
    List<RetouchUnit> units,
    Map<int, ui.Image> patches,
    ui.Image base,
    TileRect baseRect,
  ) => drawToImage(
    rect.width,
    rect.height,
    (c) => _drawUnder(c, rect, deps, units, patches, base, baseRect),
  );

  /// 把画布平移到 [rect]，画底图和 [deps] 的补丁（逐字节复制：整数位置、最近邻、src）
  static void _drawUnder(
    ui.Canvas c,
    TileRect rect,
    List<int> deps,
    List<RetouchUnit> units,
    Map<int, ui.Image> patches,
    ui.Image base,
    TileRect baseRect,
  ) {
    final copy = ui.Paint()..blendMode = ui.BlendMode.src;
    c.translate(-rect.left.toDouble(), -rect.top.toDouble());
    c.drawImage(base, ui.Offset(baseRect.left.toDouble(), baseRect.top.toDouble()), copy);
    for (final d in deps) {
      final r = units[d].rect;
      c.drawImage(patches[d]!, ui.Offset(r.left.toDouble(), r.top.toDouble()), copy);
    }
  }

  /// 一笔（或它的一块）的补丁：[RetouchUnit.rect] 上先画这一笔之前的状态（底图 + [RetouchUnit.dst]），再按整层
  /// 时同样的画法画这一笔；它读的段输入是底图 + [RetouchUnit.src] 拼在 [RetouchUnit.read] 上（没有更早的段
  /// 碰到读取区域时直接读底图）
  Future<ui.Image> _strokePatch(
    EditDocument doc,
    RetouchPlan plan,
    RetouchUnit u,
    Map<int, ui.Image> patches,
    ui.Image base,
    TileRect baseRect,
  ) async {
    final s = u.stroke!;
    final read = u.read;
    ui.Image? srcImage;
    if (read != null && (u.src.isNotEmpty || !baseRect.contains(read))) {
      srcImage = await _composite(read, u.src, plan.units, patches, base, baseRect);
    }
    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder);
    _drawUnder(canvas, u.rect, u.dst, plan.units, patches, base, baseRect);
    final ctx = RetouchPaintContext(
      shaders: shaders,
      rasterizer: ex._raster,
      canvas: canvas,
      input: srcImage ?? base,
      inputRect: srcImage != null ? read! : baseRect,
      frame: canonFrame,
      sourcePixels: _sourcePixels,
      clip: u.piece ? u.rect : null,
      snapshot: (id, rect) => _snapshotRegion(doc, id, rect),
      membranes: (_, compute) => _membranesFor(u.membraneKey, compute),
    );
    try {
      await retouchRuntimeFor(s.toolId)!.paint(ctx, s);
      final pic = recorder.endRecording();
      try {
        return await rasterizePass(pic, u.rect.width, u.rect.height);
      } finally {
        pic.dispose();
      }
    } finally {
      for (final img in ctx.keepAlive) {
        img.dispose();
      }
      srcImage?.dispose();
    }
  }

  /// 层不透明度的混合补丁：mix(层输入, 层结果, opacity)，与整层时同一种画法（层输入上画半透明的层结果）
  Future<ui.Image> _mixPatch(
    RetouchUnit u,
    List<RetouchUnit> units,
    Map<int, ui.Image> patches,
    ui.Image base,
    TileRect baseRect,
  ) async {
    final after = await _composite(u.rect, u.src, units, patches, base, baseRect);
    try {
      return await drawToImage(u.rect.width, u.rect.height, (c) {
        _drawUnder(c, u.rect, u.dst, units, patches, base, baseRect);
        c.drawImage(
          after,
          ui.Offset(u.rect.left.toDouble(), u.rect.top.toDouble()),
          ui.Paint()..color = ui.Color.fromRGBO(0, 0, 0, u.mixOpacity!),
        );
      });
    } finally {
      after.dispose();
    }
  }

  /// H1（按区域）：快照在同一个 frame 上的 retouched 图里包住 [rect] 的一块，同样按区域算（快照子文档的补丁）
  Future<RetouchSnapshotImage?> _snapshotRegion(EditDocument doc, NodeId id, TileRect rect) async {
    final snap = doc.snapshots[id];
    if (snap is! HistorySnapshot) return null;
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
    final prefix = DocGraphBuilder.build(sub).nodesFor(DocTap.retouched);
    final r = await _canonRegionOf(sub, prefix, rect);
    _regionKeep.add(r.image);
    return (image: r.image, rect: r.rect);
  }

  // ── 输出空间 O（[rect]：输出层里要画的像素矩形）──

  Future<ui.Image> _warpImage(GeometryWarpNode n, TileRect rect, {required bool whole}) async {
    final canon = _canon!;
    // 规范层是整层，或者这次请求用到的那一块（[prepareCanonRegion]，包住每个 tile 要读的区域）
    TileRect? inRect = _canonRect;
    ui.Image? cropped;
    if (!whole && DocRenderExecutor.debugCropWarpInput) {
      final need = warpInputRect(
        chain: chain,
        outputLod: k,
        outputRect: rect,
        inputLayer: canonFrame,
        lensColor: n.lens,
      );
      if (need != null) {
        cropped = await cropRegion(canon, inRect ?? TileRect(0, 0, canon.width, canon.height), need);
        inRect = need;
      }
    }
    try {
      return await runGeometryWarp(
        shaders: shaders,
        chain: chain,
        outputLod: k,
        input: cropped ?? canon,
        inputLayer: canonFrame,
        inputRect: inRect,
        outputRect: rect,
        lensColor: n.lens,
        supersample: supersample,
        debugOutOfBounds: DocRenderExecutor.debugWarpOutOfBounds,
      );
    } finally {
      cropped?.dispose();
    }
  }

  Future<_DevelopAssets> _developAssets(DevelopParams p) async {
    final existing = _devAssets;
    if (existing != null) return existing;
    final lutA = p.lutNameA.isEmpty ? null : await LutTextureCache.instance.load(p.lutNameA);
    final lutB = p.lutNameB.isEmpty ? null : await LutTextureCache.instance.load(p.lutNameB);
    final lutAImg = lutA?.texture.clone();
    final lutBImg = lutB?.texture.clone();
    ui.Image? curve;
    try {
      curve = p.curves.isIdentity ? null : await bakeCurveTexture(p.curves);
    } catch (_) {
      lutAImg?.dispose();
      lutBImg?.dispose();
      rethrow;
    }
    return _devAssets = _DevelopAssets(
      lutAImg,
      lutA?.size ?? 0,
      lutBImg,
      lutB?.size ?? 0,
      curve,
      lutSerialA: lutA?.serial ?? 0,
      lutSerialB: lutB?.serial ?? 0,
    );
  }

  Future<ui.Image> _develop(DocDevelopNode n, ui.Image input, TileRect rect) async {
    final assets = await _developAssets(n.params);
    final u = NamedUniforms.of(shaders, ShaderId.develop);
    applyDocDevelopUniforms(
      u: u,
      renderSize: ui.Size(input.width.toDouble(), input.height.toDouble()),
      params: n.params,
      // 颗粒在输出 L0 全局坐标上：这个矩形左上角的 L0 位置
      placement: GrainPlacement(
        originX: rect.left * lodScale,
        originY: rect.top * lodScale,
        lodScale: lodScale,
        refHeight: n.grainRefHeight.toDouble(),
      ),
      image: input,
      lutTexture: assets.lutA,
      lutSize: assets.lutSizeA,
      lutTextureB: assets.lutB,
      lutSizeB: assets.lutSizeB,
      curveTexture: assets.curve,
    );
    return passToImage(u, input.width, input.height);
  }

  /// C 里的覆盖率（画笔组件：光栅化；栅格组件：资产图）经 geometry_warp 的覆盖率模式到 [rect]
  Future<ui.Image> _coverageWarp(CoverageWarpNode n, TileRect rect, {required bool whole}) async {
    final ui.Image input;
    final RasterFrame layer;
    TileRect? inRect;
    var owned = false;
    switch (n.component) {
      case final BrushComponent c:
        final cov = await _brushCoverage(n.local, c, rect, whole: whole);
        input = cov.image;
        inRect = cov.rect;
        layer = _covFrame;
        owned = true;
      case final RasterComponent r:
        // 资产最大 1280 px：整张当输入，不取子区域
        input = _rasterImages[r.id.value] ??=
            await maskToImage(r.asset.pixels, r.asset.width, r.asset.height);
        layer = r.frame;
      default:
        throw StateError('CoverageWarp 不支持 ${n.component.runtimeType}');
    }
    try {
      return await runGeometryWarp(
        shaders: shaders,
        chain: chain,
        outputLod: k,
        input: input,
        inputLayer: layer,
        inputRect: inRect,
        outputRect: rect,
        mode: WarpMode.coverage,
        supersample: supersample,
        debugOutOfBounds: DocRenderExecutor.debugWarpOutOfBounds,
      );
    } finally {
      if (owned) input.dispose();
    }
  }

  /// 画笔组件 [c]（局部调整 [local]）给输出矩形 [rect] 用的覆盖率：图（调用方释放）和它在覆盖率层
  /// （[_covFrame]）里的像素矩形（null = 整幅）。
  ///
  /// 整图渲染、或算不出保守的输入区域（[warpInputRect] 为 null）时是整幅。按 tile 渲染时只光栅化
  /// 用到的区域、只画外包与区域相交的笔画（空间索引）：区域是这个局部调整这次合用的那一块（[planRects]），
  /// 这个矩形不在那一块里时是它自己需要的区域
  Future<({ui.Image image, TileRect? rect})> _brushCoverage(
    NodeId local,
    BrushComponent c,
    TileRect rect, {
    required bool whole,
  }) async {
    final input = whole ? null : keys.coverageInput(rect);
    final TileRect region; // 覆盖率层的像素
    if (input == null) {
      if (!whole) ex.debugCoverageWholeFallbacks++;
      region = TileRect(0, 0, _covBounds.width, _covBounds.height);
    } else {
      final group = _covGroup[local];
      region = group != null && group.contains(input) ? group : input;
    }
    // 覆盖率层的像素（原点在 _covBounds 的左上角）→ 规范层的像素网格
    final cov = await _coverageOn(c, region.shift(_covBounds.left, _covBounds.top));
    final r = cov.rect.shift(-_covBounds.left, -_covBounds.top);
    final all = r == TileRect(0, 0, _covBounds.width, _covBounds.height);
    return (image: cov.image, rect: all ? null : r);
  }

  /// 与规范层像素网格上的矩形 [abs] 相交的笔画（文档顺序）：外包与它相交，外扩抗锯齿边再加 1 个像素
  /// （只要求保守：多给的笔画在这个矩形里的贡献恰好是 0）
  List<Stroke> _strokesIn(BrushComponent c, TileRect abs) {
    final index = _strokeIndex[c.id.value] ??= StrokeIndex(c.strokes);
    return index.query(_strokeQueryRect(abs));
  }

  ui.Rect _strokeQueryRect(TileRect abs) {
    const pad = kStrokeAaPx + 1;
    final lo = canonFrame.fromPixel(Vec2(abs.left - pad, abs.top - pad));
    final hi = canonFrame.fromPixel(Vec2(abs.right + pad, abs.bottom + pad));
    return ui.Rect.fromLTRB(lo.x, lo.y, hi.x, hi.y);
  }

  /// 画笔组件 [c] 在规范层像素网格上的矩形 [need] 上的覆盖率：图（调用方释放）和它实际盖住的矩形（包住
  /// [need]）。这次渲染里同一块只算一次。
  ///
  /// 有缓存时（[CacheKind.coverage]，按区域存、按内容查，阶段 6 子步骤 g）先从缓存的区域拼：一块缓存的区域
  /// 与 [need] 相交的部分，只要它画过的笔画（限制在相交的那一块里）是现在这一块里的笔画的前缀就能用；
  /// 拼不满的地方单独光栅化；各块都还缺的末尾几笔在拼好的图上接着画。画一笔因此只补画那一笔，平移之后跨着
  /// 新旧两块区域画一笔也只补画两块之间的条带。
  ///
  /// 为什么逐位等于从头画：光栅化器按文档顺序把笔画合成进 8 位画布，从前 p 笔的结果接着画后面的笔与从头画
  /// 相同（[StrokeRasterizer.rasterize] 的 `base`）；外包不与一块区域相交的笔画在那里的贡献恰好是 0，
  /// 合成一笔贡献为 0 的笔画不改变像素。所以每一块的内容只由与它相交的笔画（按顺序）决定
  Future<({ui.Image image, TileRect rect})> _coverageOn(BrushComponent c, TileRect need) async {
    final memoKey = (c.id.value, need);
    final kept = _covMemo[memoKey];
    if (kept != null) return (image: kept.image.clone(), rect: kept.rect);
    final now = _strokesIn(c, need);
    // 缓存按组件整理覆盖率的块（版本数、被包住的小块、是不是正在画的组件）：组件的身份和它现在的笔画数，
    // 都不进内容键
    final who = (lineage: contentKey(['covLineage', c.id.value]), total: c.strokes.length);
    final result = checkpoints ? await _coverageFromCache(now, need, who) : null;
    final ({ui.Image image, TileRect rect}) out;
    if (result != null) {
      out = result;
    } else {
      var img = await _drawTail(now, 0, need, who);
      if (checkpoints) img = await _keepCoverage(now, need, img, who);
      out = (image: img, rect: need);
    }
    _covMemo[memoKey] = (image: out.image.clone(), rect: out.rect);
    return out;
  }

  /// 在 [base]（`now[0, from)` 在 [rect] 上的结果；从头画时为 null）上接着画 `now[from, …)`。
  ///
  /// 整幅的覆盖率（整图预览：每画一笔都在同一个矩形上接着画）途中经过锚点——笔画数是
  /// [TileCache.coverageAnchorStep] 的倍数——时先画到锚点存一份：撤销到没有渲染过的状态时从它接着画
  Future<ui.Image> _drawTail(
    List<Stroke> now,
    int from,
    TileRect rect,
    ({int lineage, int total}) who, {
    ui.Image? base,
  }) async {
    const step = TileCache.coverageAnchorStep;
    final n = now.length;
    final anchor = checkpoints && rect == _covBounds ? (n - 1) ~/ step * step : 0;
    if (anchor > from && anchor < n) {
      var mid = await _drawCoverage(now.sublist(from, anchor), rect, base: base);
      mid = await _keepCoverage(now.sublist(0, anchor), rect, mid, who);
      try {
        return await _drawCoverage(now.sublist(anchor), rect, base: mid);
      } finally {
        mid.dispose();
      }
    }
    return _drawCoverage(now.sublist(from), rect, base: base);
  }

  /// 光栅化 [strokes] 在 [rect] 上的覆盖率（[base]：前面那些笔画的结果，接着画）
  Future<ui.Image> _drawCoverage(List<Stroke> strokes, TileRect rect, {ui.Image? base}) {
    if (strokes.isNotEmpty) {
      ex.debugCoverageRegionsDrawn++;
      ex.debugStrokesDrawn += strokes.length;
    }
    return ex._raster.rasterize(canonFrame, strokes, base: base, region: rect.toRect());
  }

  /// 把 [rect] 上画了 [strokes] 的覆盖率放进缓存；返回接着用的图（另存过的）
  Future<ui.Image> _keepCoverage(
    List<Stroke> strokes,
    TileRect rect,
    ui.Image image,
    ({int lineage, int total}) who,
  ) async {
    // 缓存的覆盖率要留到以后的渲染：另存成独立的图，否则每次「接着画」都把之前的图一张张串在后面
    final img = await detachImage(image);
    final frameKey = contentKey(['covFrame', ...TileKeyer.frameKeyOf(canonFrame)]);
    final key = contentKey([
      'coverage',
      frameKey,
      rect.left,
      rect.top,
      rect.right,
      rect.bottom,
      [for (final s in strokes) s.fp],
    ]);
    cache!.putCoverage(key, frameKey, who.lineage, rect, strokes, img.clone(), total: who.total);
    return img;
  }

  /// 从缓存的覆盖率区域拼出 [need]（见 [_coverageOn]）。[now]：现在与 [need] 相交的笔画。拼不出来（没有可用的
  /// 块，或者要重画的面积超过一半）时返回 null，由调用方从头画
  Future<({ui.Image image, TileRect rect})?> _coverageFromCache(
    List<Stroke> now,
    TileRect need,
    ({int lineage, int total}) who,
  ) async {
    final frameKey = contentKey(['covFrame', ...TileKeyer.frameKeyOf(canonFrame)]);
    final order = Map<Stroke, int>.identity();
    for (var i = 0; i < now.length; i++) {
      order[now[i]] = i;
    }
    bool same(Stroke a, Stroke b) => identical(a, b) || a.fp == b.fp;

    // 可用的块：缓存的区域与 need 相交的那一块 sub，它画过的笔画里与 sub 相交的那些是「现在与 sub 相交的
    // 笔画」的前缀。firstMissing = 它缺的第一笔在 now 里的下标；last = 它有的最后一笔在 now 里的下标
    final pieces = <({CoverageRegion e, TileRect sub, int firstMissing, int last})>[];
    for (final e in cache!.coverageRegions(frameKey, who.lineage)) {
      final sub = e.rect.intersect(need);
      if (sub.isEmpty) continue;
      final q = _strokeQueryRect(sub);
      bool touches(Stroke s) {
        final b = s.bounds;
        return b != null && b.left <= q.right && b.right >= q.left && b.top <= q.bottom && b.bottom >= q.top;
      }

      final nowSub = [for (final s in now) if (touches(s)) s];
      var matched = 0;
      var ok = true;
      for (final s in e.strokes) {
        if (!touches(s)) continue;
        if (matched >= nowSub.length || !same(s, nowSub[matched])) {
          ok = false;
          break;
        }
        matched++;
      }
      if (!ok) continue;
      pieces.add((
        e: e,
        sub: sub,
        firstMissing: matched < nowSub.length ? order[nowSub[matched]]! : now.length,
        last: matched == 0 ? -1 : order[nowSub[matched - 1]]!,
      ));
    }
    if (pieces.isEmpty) return null;

    // 一块就够、而且什么都不缺：直接用缓存的图（可以比 need 大，warp 按它的矩形读）
    for (final pc in pieces) {
      if (pc.sub == need && pc.firstMissing == now.length) {
        final img = cache!.get(CacheKind.coverage, pc.e.key);
        if (img != null) return (image: img, rect: pc.e.rect);
      }
    }

    // 选哪些块：缺得少的先选（面积大的优先）。选定的各块共同的前缀是 now[0, cut)，cut = 它们各自缺的第一笔
    // 里最靠前的那个；已经画了 cut 之后的笔画的块不能当底（那几笔会被再画一遍），所以会把 cut 拉到已选的块
    // 画过的笔画之前的候选不要——它那一块留给下面从头画
    pieces.sort((x, y) {
      final c = y.firstMissing.compareTo(x.firstMissing);
      return c != 0 ? c : y.sub.area.compareTo(x.sub.area);
    });
    var remainder = [need];
    var cut = now.length;
    var maxLast = -1;
    final chosen = <({CoverageRegion e, TileRect sub, int firstMissing, int last})>[];
    for (final pc in pieces) {
      if (!remainder.any((r) => r.overlaps(pc.sub))) continue;
      final newCut = pc.firstMissing < cut ? pc.firstMissing : cut;
      if (maxLast >= newCut || pc.last >= newCut) continue;
      chosen.add(pc);
      cut = newCut;
      if (pc.last > maxLast) maxLast = pc.last;
      remainder = [for (final r in remainder) ..._subtract(r, pc.sub)];
      if (remainder.isEmpty) break;
    }
    if (chosen.isEmpty) return null;
    final uncovered = remainder.fold<int>(0, (a, r) => a + r.area);
    if (uncovered * 2 > need.area) return null;

    final prefix = now.sublist(0, cut);
    final parts = <(ui.Image, TileRect)>[];
    try {
      for (final pc in chosen) {
        final img = cache!.get(CacheKind.coverage, pc.e.key);
        if (img == null) return null; // 刚被淘汰：从头画
        parts.add((img, pc.e.rect));
      }
      for (final r in remainder) {
        final q = _strokeQueryRect(r);
        final strokes = [
          for (final s in prefix)
            if (s.bounds case final b? when b.left <= q.right && b.right >= q.left && b.top <= q.bottom && b.bottom >= q.top)
              s,
        ];
        parts.add((await _drawCoverage(strokes, r), r));
      }
      // 先画的在下面：没盖住的条带先画，缓存的块按面积从小到大盖上去（重叠的地方内容相同）
      ui.Image img = await assembleRegion(need, parts.reversed);
      if (cut < now.length) {
        final next = await _drawTail(now, cut, need, who, base: img);
        img.dispose();
        img = next;
      }
      return (image: await _keepCoverage(now, need, img, who), rect: need);
    } finally {
      for (final p in parts) {
        p.$1.dispose();
      }
    }
  }

  /// [a] 去掉 [b] 之后剩下的部分，拆成最多 4 个互不重叠的矩形
  static List<TileRect> _subtract(TileRect a, TileRect b) {
    final c = a.intersect(b);
    if (c.isEmpty) return [a];
    return [
      if (c.top > a.top) TileRect(a.left, a.top, a.right, c.top),
      if (c.bottom < a.bottom) TileRect(a.left, c.bottom, a.right, a.bottom),
      if (c.left > a.left) TileRect(a.left, c.top, c.left, c.bottom),
      if (c.right < a.right) TileRect(c.right, c.top, a.right, c.bottom),
    ];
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

  /// 按顺序组合一个局部调整的组件。[image] 只用它的尺寸（也当不用的 sampler 的占位）；
  /// [covO]：已经在输出空间的组件覆盖率（按组件 id），用掉的从里面拿走并释放
  Future<ui.Image> _compose(
    MaskComposeNode n,
    TileRect rect,
    ui.Image image,
    Map<String, ui.Image> covO,
  ) async {
    final w = image.width, h = image.height;
    ui.Image? prev;
    try {
      for (var i = 0; i < n.components.length; i++) {
        final c = n.components[i];
        final u = NamedUniforms.of(shaders, ShaderId.maskCompose);
        final comp = covO.remove(c.id.value);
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
        // 这个矩形左上角的 L0 位置
        u.vec4('uOutput', rect.left * lodScale, rect.top * lodScale, lodScale, 0);
        u.vec4('uOp', op, c.opacity.clamp(0.0, 1.0), prev == null ? 0 : 1, source);
        u.vec4('uFinal', last ? 1 : 0, n.local.amount.clamp(0.0, 1.0), n.local.invert ? 1 : 0, 0);
        u.vec2('uSize', w.toDouble(), h.toDouble());
        u.sampler('uPrev', prev ?? image);
        u.sampler('uComp', comp ?? image);
        u.debugExpectAll(shaderUniformNames[ShaderId.maskCompose]!);
        final ui.Image next;
        try {
          next = await passToImage(u, w, h);
        } finally {
          comp?.dispose();
        }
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

  /// 锐化（shader 审计 Q7）：σ = 半径 / 2^k 的离散高斯（§3.5.10 的 LOD 缩放；小 σ 时细节量 ∝ σ²，与旧的 3×3 核
  /// 相同），可分离成两个 pass：`sharpen_blur` 对亮度做水平模糊（16 位存）、`sharpen` 做竖直模糊并只锐化亮度、
  /// 按 3×3 邻域的亮度范围软限制过冲（[kSharpenHaloLimit]）。
  ///
  /// [input] 是输出层里 [inRect] 那一块，结果是 [outRect] 那一块：整图渲染两者都是整层；画 tile 时
  /// [inRect] = tile ⊕ halo（[_withHalo]），[outRect] = tile，图像边上钳边、tile 边上读 halo 里的邻居。水平模糊画
  /// [outRect] 上下各扩核的半宽（裁到层内）
  Future<ui.Image> _sharpen(DocSharpenNode n, ui.Image input, TileRect inRect, TileRect outRect) async {
    assert(input.width == inRect.width && input.height == inRect.height);
    final layer = _outputLayer;
    final kernel = sharpenKernel(n.radius, lodScale);
    assert(inRect.contains(outRect.inflate(sharpenHalo(n, lodScale)).intersect(layer)));
    final blurRect = TileRect(
      outRect.left,
      outRect.top - kernel.taps,
      outRect.right,
      outRect.bottom + kernel.taps,
    ).intersect(layer);
    void common(NamedUniforms u) {
      u.vec4(
        'uInRect',
        inRect.left.toDouble(),
        inRect.top.toDouble(),
        inRect.width.toDouble(),
        inRect.height.toDouble(),
      );
      u.vec4('uValidRect', 0, 0, layer.width.toDouble(), layer.height.toDouble());
      u.vec4Array('uKernel', kernel.half);
      u.float('uTaps', kernel.taps.toDouble());
      u.sampler('uImage', input);
    }

    final b = NamedUniforms.of(shaders, ShaderId.sharpenBlur);
    common(b);
    b.debugExpectAll(shaderUniformNames[ShaderId.sharpenBlur]!);
    final blur = await passToRect(b, blurRect);
    try {
      final u = NamedUniforms.of(shaders, ShaderId.sharpen);
      common(u);
      u.vec4(
        'uBlurRect',
        blurRect.left.toDouble(),
        blurRect.top.toDouble(),
        blurRect.width.toDouble(),
        blurRect.height.toDouble(),
      );
      u.float('uAmount', sharpenGain(n.amount));
      u.float('uRadius', n.radius / lodScale);
      u.float('uMasking', n.masking);
      final halo = debugSharpenHaloLimit ?? kSharpenHaloLimit;
      u.vec2('uHalo', halo.base, halo.rel);
      u.sampler('uBlur', blur);
      u.debugExpectAll(shaderUniformNames[ShaderId.sharpen]!);
      return await passToRect(u, outRect);
    } finally {
      blur.dispose();
    }
  }
}

/// 输出空间的一个矩形上的执行状态：整层（整图渲染），或一个 tile（带锐化时外扩了 halo）。
/// 图像的所有权：每个字段持有自己那张图，换掉时释放旧的
class _RectRun {
  final _Run run;

  /// 输出层（LOD k）里的像素矩形：锐化之前的节点都画这一块
  final TileRect rect;

  /// 锐化画的矩形（[rect] 去掉 halo 的那一块；没有 halo 时就是 [rect]）
  final TileRect outRect;

  /// [rect] 就是整层
  final bool whole;

  /// 图里有明亮度范围组件：调色之后的图要留一份
  final bool needDeveloped;

  ui.Image? image;
  ui.Image? developed;
  ui.Image? composed;

  /// 已经在输出空间的组件覆盖率（按组件 id），等着组合
  final covO = <String, ui.Image>{};

  _RectRun(
    this.run,
    this.rect, {
    TileRect? outRect,
    required this.whole,
    required this.needDeveloped,
  }) : outRect = outRect ?? rect;

  void _setImage(ui.Image v) {
    final old = image;
    if (old != null && !identical(old, v)) old.dispose();
    image = v;
  }

  /// 执行输出空间的一个节点（穷尽的 switch：新增节点种类不处理就编译不过）
  Future<void> exec(DocNode n) async {
    run.ex._ran(n.kind);
    switch (n) {
      case DocSourceNode() || DocDenoiseNode() || RetouchSegmentNode():
        throw StateError('规范空间的节点由 _Run.prepareCanon 执行：$n');
      case GeometryWarpNode():
        _setImage(await run._warpImage(n, rect, whole: whole));
      case DocDevelopNode():
        _setImage(await run._develop(n, image!, rect));
        if (needDeveloped) {
          developed?.dispose();
          developed = image!.clone();
        }
      case CoverageRasterNode():
        break; // 在它的 CoverageWarp 里按这个矩形需要的区域光栅化（_Run._brushCoverage）
      case CoverageWarpNode():
        final id = n.component.id.value;
        covO.remove(id)?.dispose();
        covO[id] = await run._coverageWarp(n, rect, whole: whole);
      case AnalyticMaskNode():
        break; // 在 MaskCompose 的 pass 里求值（mask_compose.frag）
      case RangeMaskNode():
        final id = n.component.id.value;
        covO.remove(id)?.dispose();
        covO[id] = await run._range(n, developed!);
      case MaskComposeNode():
        final out = await run._compose(n, rect, image!, covO);
        composed?.dispose();
        composed = out;
      case LocalApplyNode():
        _setImage(await run._apply(n, image!, composed!));
        composed?.dispose();
        composed = null;
      case DocSharpenNode():
        // 读 [rect]（带 halo），只画 [outRect]
        _setImage(await run._sharpen(n, image!, rect, outRect));
    }
  }

  /// 截断点的结果（交给调用方）
  ui.Image take(DocTap tap) {
    switch (tap.kind) {
      case DocTapKind.retouched:
        throw StateError('规范空间的截断点不在输出空间取');
      case DocTapKind.mask:
        final out = composed!;
        composed = null;
        return out;
      case DocTapKind.developed || DocTapKind.full:
        final out = image!;
        image = null;
        return out;
    }
  }

  void dispose() {
    for (final img in [image, developed, composed, ...covO.values]) {
      img?.dispose();
    }
    covO.clear();
  }
}

/// 局部调整画笔组件在规范空间的覆盖率范围：[level]（规范层）的像素网格上的整数矩形。
/// = 源图矩形 ∪ 输出画面在 C 里的原像（伸出源图的笔画在钳边区域照常生效），向外取整到像素；
/// 原像限制在源图的 3 倍范围内。左上角可以是负的
TileRect coverageBoundsFor(GeometryChain chain, RasterFrame level) {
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
  return TileRect(x0, y0, math.max(x0 + 1, x1), math.max(y0 + 1, y1));
}

/// [bounds]（[coverageBoundsFor]）对应的 frame：像素 (0, 0) 是 [bounds] 的左上角
RasterFrame coverageFrameOf(TileRect bounds, GeometryChain chain, RasterFrame level) {
  final sx = level.width / chain.source.width, sy = level.height / chain.source.height;
  return RasterFrame(
    ui.Rect.fromLTRB(bounds.left / sx, bounds.top / sy, bounds.right / sx, bounds.bottom / sy),
    bounds.width,
    bounds.height,
  );
}

/// 局部调整画笔组件在规范空间的覆盖率 frame（见 [coverageBoundsFor]）
RasterFrame coverageFrameFor(GeometryChain chain, RasterFrame level) =>
    coverageFrameOf(coverageBoundsFor(chain, level), chain, level);

/// 降噪读到的邻域半径（规范层的像素，[DenoisePlan.halo]）。按区域降噪、输入不是整层时，输入要包住输出 ⊕ 它
int denoiseHalo(DocDenoiseNode n, double lodScale) => DenoisePlan.of(n, lodScale).halo;
