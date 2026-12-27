import 'dart:async';
import 'dart:developer' show Timeline;
import 'dart:io' show Platform;
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';

import '../../../core/document/document.dart';
import '../../../core/geometry/geometry_chain.dart';
import '../../../core/geometry/raster_frame.dart';
import '../../../core/geometry/vec.dart';
import '../../../core/models/export_errors.dart';
import '../../../core/registry/local_params.dart';
import '../../../core/registry/retouch_tools.dart';
import '../../../core/registry/spot_heal_edits.dart';
import '../../../persistence/codec_v2/codec_v2.dart';
import '../../../retouch/retouch_plan.dart';
import '../../../retouch/retouch_runtime.dart';
import '../../../retouch/spot_heal_search.dart';
import '../../cache/lut_texture_cache.dart';
import '../../curve_baker.dart';
import '../../develop_uniforms.dart';
import '../../dither.dart';
import '../../float32.dart';
import '../../gpu_limits.dart';
import '../../raster/live_stroke_tracker.dart';
import '../../raster/stroke_fold.dart';
import '../../raster/stroke_gate.dart';
import '../../raster/stroke_rasterizer.dart';
import '../../tiles/region_assembler.dart';
import '../../tiles/stroke_index.dart';
import '../../source_pixels.dart';
import '../../source_pyramid.dart';
import '../../tiles/tile_cache.dart';
import '../../tiles/tile_id.dart';
import '../../tiles/tile_key.dart';
import '../../tone_curve.dart';
import '../shader_registry.dart';
import '../gpu_pacer.dart';
import '../intermediate_format.dart';
import 'detail_kernels.dart';
import 'doc_graph.dart';
import 'doc_purposes.dart';
import 'edge_refine.dart';
import 'mask_fold.dart';
import 'named_uniforms.dart';
import 'passes.dart';
import 'warp_pass.dart';

part 'live_session.dart';

/// 规范空间 C 的源图：S0（或代理图）。[image] 覆盖 `[0, W]×[0, H]`
@immutable
final class CanonicalSource {
  /// 源图的一张图：全尺寸的（标准图），或者金字塔的某一层（RAW：全尺寸的像素在 [pixels] 里）。
  /// 只有 [pixels] 时为 null（导出）。[wide] 时是 [SourcePixels.level]
  ui.Image? get image => wide ? pixels?.level : _image;
  final ui.Image? _image;

  /// [image] 画的像素（宽图的纹理是它的两倍宽）
  TileRect? get imageRect {
    final img = image;
    return img == null ? null : TileRect(0, 0, wide ? img.width ~/ 2 : img.width, img.height);
  }

  /// 从头到收成 8 位之前都是宽图（[isWide]）。手里有像素时由它们说了算：[info] 是编辑记录里存的，可能是别的解码器写下的
  bool get wide => pixels?.wide ?? info.wide;

  /// 网格尺寸、方向约定、解码器（含去马赛克质量）
  final SourceInfo info;

  /// 源图身份取自哪张图：[image] 是另一张图的 clone（另一个句柄）、要与它算同一份源图时给原图
  final ui.Image? _identityOf;

  final SourcePixels? _pixels;

  /// [pixels] 已经定下来了（[pinned]）：就是 [_pixels]，不再去问 [image] 上现在挂着什么
  final bool _pinned;

  const CanonicalSource(ui.Image image, this.info, {ui.Image? identityOf, SourcePixels? pixels})
    : _image = image,
      _identityOf = identityOf,
      _pixels = pixels,
      _pinned = false;

  /// 只有全尺寸的像素（内存里），没有现成的缩小图：各个层级都从它算
  const CanonicalSource.fromPixels(SourcePixels pixels, this.info)
    : _image = null,
      _identityOf = null,
      _pixels = pixels,
      _pinned = false;

  const CanonicalSource._pin(this._image, this.info, this._identityOf, this._pixels) : _pinned = true;

  /// 同一份源图，「有没有全尺寸的像素」定在这一刻（源图身份不变）。
  ///
  /// 像素是挂在 [image] 上的（[SourcePixels.attach]），随时可以挂上、取下，而一次渲染里有好几处要问它：执行状态
  /// 手里的像素、规范层的键、源图各层在缓存里的键、历史快照的子渲染。这几处各问各的话，渲染途中像素挂上（后台解码
  /// 完成）时键和像素就不是同一个时刻的——按没有像素算出来的层级（把缩小图放大）存到了「有像素」的键下面，之后
  /// 有像素的渲染一直命中它。所以执行器在一次请求的开头定一次（`DocRenderExecutor._prepare`），这次请求里
  /// 从头到尾、连同它的子请求都用这一份
  CanonicalSource pinned() => _pinned ? this : CanonicalSource._pin(_image, info, _identityOf, pixels);

  /// 全尺寸的像素（在内存里，阶段 6 子步骤 g「源图分块」）：显式给的，或者挂在 [image] 上的
  /// （[SourcePixels.attach]）。有它时规范层比 [image] 细的渲染从它取：全尺寸只上传要的那一块，整层的全尺寸纹理
  /// 不存在（可以超过最大纹理边长）。已经释放的不算
  SourcePixels? get pixels {
    final img = _identityOf ?? _image;
    final p = _pixels ?? (_pinned || img == null ? null : SourcePixels.of(img));
    return p == null || p.isFreed ? null : p;
  }

  static final _serials = Expando<int>('sourceSerial');
  static int _nextSerial = 1;

  /// 源图身份（§3.5.10、§3.1.9）：网格、解码器、**去马赛克质量**、像素数、图本身。PPG 和 AHD 是两份
  /// 不同的源图；代理图和全尺寸图也不同。所有缓存的键都从它推出（`TileKeyer`）：换了源图，旧的条目不会再命中。
  ///
  /// 64 位。「图本身」是进程里给每个图对象发的序号（`identityHashCode` 不保证不重复）
  ///
  /// **带不带全尺寸的像素不在里面**（阶段 6 子步骤 h）：[image] 是像素的金字塔的一层，同一个文件、同一种去马赛克
  /// 再解码一次得到的像素完全相同，所以像素是后来才到的（从解码缓存取回的图，用到全尺寸时才解码）、还是换了一块
  /// 内存，身份都不变——不比 [image] 细的层级上已经算好的东西照常命中，不用全部重算。比 [image] 细的层级才取决于
  /// 有没有像素（从全尺寸缩小 / 只能把 [image] 放大），那里的键另加这一项（[DocRenderExecutor.sourceKeyFor]）。
  /// 只有像素、没有图的源图（导出）靠像素本身区分
  int get identity {
    final img = _identityOf ?? _image;
    final px = img == null ? pixels : null;
    return contentKey([
      'source',
      info.width,
      info.height,
      info.decoder.name,
      info.decoder.version,
      info.decoder.demosaic,
      image?.width ?? 0,
      image?.height ?? 0,
      img == null ? 0 : (_serials[img] ??= _nextSerial++),
      px == null ? 0 : (_serials[px] ??= _nextSerial++),
      // 层级怎么缩小（编码值 / 线性光，测试用的开关 debugPyramidLinear）：各层的像素随它变
      pyramidLinearNow,
      // 量化时加不加抖动（测试用的开关 debugDisableDither）：层级、降噪的结果随它变
      ditherNow,
    ]);
  }
}

@immutable
///
/// **影响像素的请求属性，要么进键，要么由父请求传给子请求**（阶段 6 审查的收尾，第 4 项；§3.5.30）。
/// 影响像素的有三样，别的（[isCancelled]、[pause]、[prefetch]、[yielding]）只影响先后和缓存里的去留：
/// - [transient]：只通过降噪的做法（`_Run.denoiseMode`）影响像素；
/// - 源图有没有全尺寸的像素（[CanonicalSource.pixels]）：比 [CanonicalSource.image] 细的规范层从像素取还是把
///   那张图放大（`DocRenderExecutor.sourceKeyFor`），以及降噪的做法；
/// - 调试开关（`DocRenderExecutor._debugSalt`、[CanonicalSource.identity]）。
/// 「有没有全尺寸的像素」一次请求里只读一次（`DocRenderExecutor._prepare` 里 [CanonicalSource.pinned]），执行
/// 状态、各个键、子请求都用那一个答案：像素是挂在图上的，渲染途中可以挂上、取下。
/// 降噪的做法进底图的键（`TileKeyer.baseKeyOf`，文档带降噪时）和历史快照的键（`_Run._snapshotKey`，快照带降噪
/// 时）；快照的子渲染继承父请求的 [transient]（整层：`_Run._snapshot`；按区域：同一个 `_Run`）。污点修复选源
/// 的子渲染不继承（选到的源点不能随用途变），它的备忘按「有没有全尺寸」分开记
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

  /// 检查点上的让路（阶段 6 子步骤 h，`RenderTicket.pause`）：每到一个检查点（节点之间、tile 之间、块之间）问一次，
  /// 返回 future 时等它结束再继续（有优先级更高的渲染在进行），返回 null 时不停。等的时候手里的中间结果留着；
  /// 醒来之后再查一次 [isCancelled]
  final Future<void>? Function()? pause;

  /// 预加载（阶段 6 子步骤 h）：算出来的东西放进缓存时按 [CachePriority.prefetch]（还没有人看过，先于看过的淘汰；
  /// 被正式的渲染取用之后变成普通条目）。不影响像素
  final bool prefetch;

  /// 没有人在等的工作：每个检查点让出一次事件循环（[prefetch] 的请求总是这样）。不影响像素
  final bool yielding;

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
    this.pause,
    this.prefetch = false,
    this.yielding = false,
  }) : assert(!(transient && prefetch), '预加载不是拖动途中的渲染');
}

/// [DocRenderExecutor.renderTiles] / `prefetchTiles` 的一批里实际画了多少、用了多久（调用方给一个空的，执行器填）。
/// 被取消、出错时也填到那一刻为止
class TileBatchStats {
  /// 缓存里有、直接交出去的 tile 数
  int hits = 0;

  /// 画出来的 tile 数（不含缓存里有的）
  int rendered = 0;

  /// 画这些 tile 用的时间：从开始准备（规划、规范层的区域、覆盖率）到最后一个画完、交出去
  /// （按帧限量开着时含等 GPU 做完；不含在检查点上给更高优先级让路的等待）。在准备阶段、或者画到一半被取消的
  /// 批也填：到被取消时用掉的时间
  Duration renderTime = Duration.zero;

  /// 第一个 tile 画完时用掉的时间（同样的口径）；一个都没画完时为 null。一批的准备（规范层的区域、整批合用的
  /// 画笔覆盖率）都算在第一个 tile 之前，所以它通常比后面每个 tile 的耗时大得多
  Duration? firstTileTime;

  /// 最后一个**画完的** tile 画完时用掉的时间（同样的口径）。被打断的批里 [renderTime] 比它多出来的，是被打断时
  /// 正在画的那个 tile 已经花掉的（它不算在 [rendered] 里）
  Duration? lastTileTime;

  /// 平均每个 tile 的毫秒数；一个都没画时为 null
  double? get msPerTile => rendered == 0 ? null : renderTime.inMicroseconds / 1000 / rendered;

  /// 这一批如果把 [total] 个 tile 都画出来，平均每个 tile 大约多少毫秒（准备的时间摊在 [total] 个上）——给没有
  /// 把 [total] 个都画出来的批用：中途被打断的（[interrupted]），和只画了一部分就正常结束的（其余的在缓存里、
  /// 或者缓存不收了）。
  /// - 画完两个以上：后面每个 tile 的耗时 s 只按**画完的**算（第 2 个到最后一个画完的）。估计 = 已经画完的那一段
  ///   + 被打断时正在画的那一个（按 max(它已经花掉的, s)）+ 还没画的每个 s，再除以 [total]；
  /// - 不到两个：分不出准备和单个 tile，按下界（已经用掉的时间摊到 [total] 个上）。
  /// 两种更省事的算法都偏大，会把视口外那一圈误关掉：「用掉的时间 ÷ 画完的个数」把准备全压在头几个 tile 上；
  /// 把被打断的那个 tile 已经花掉的时间算进「后面每个的耗时」、个数却不算它（7 个 tile、准备 230 ms、每个 70 ms，
  /// 画到第 3 个的 65 ms 时被打断：估成 158.6 ms，实际平均 102.9 ms）
  double estimatedMsPerTile(int total, {bool interrupted = true}) {
    final t = renderTime.inMicroseconds / 1000, n = math.max(1, total);
    final first = firstTileTime;
    if (rendered >= n || rendered < 2 || first == null) return t / n;
    final f = first.inMicroseconds / 1000;
    final done = (lastTileTime ?? renderTime).inMicroseconds / 1000;
    final steady = math.max(0.0, done - f) / (rendered - 1);
    final left = n - rendered;
    // 被打断时正在画的那一个至少要它已经花掉的这么久
    final inFlight = interrupted ? math.max(t - done, steady) : 0.0;
    return (done + inFlight + (interrupted ? left - 1 : left) * steady) / n;
  }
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

  /// [image] 的内容键（输出空间的截断点、执行器带缓存时；否则 null）：键相同 = 像素逐位相同。实时会话拿它核对
  /// 「画面上这一张是不是落笔前的文档的内容」（[LiveTarget.key]）
  final int? contentKey;

  const DocRenderResult({
    required this.image,
    required this.manifest,
    required this.space,
    this.canonicalFrame,
    this.contentKey,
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
/// - 局部调整里每个带纹理的组件（画笔、栅格）warp 到输出空间的覆盖率（[CacheKind.mask]，按输出矩形）：改调色、
///   改别的局部调整、改这个局部调整的数量 / 反相 / 渐变 / 明亮度范围时覆盖率不用重画、不用重新 warp；键只含与这个
///   矩形的输入区域相交的笔画，画一笔只让它碰到的 tile 失效。局部调整的蒙版本身不是一张图（6i：它的组件在
///   `local_apply` 里当场折叠，`mask_fold.dart`），只有蒙版显示（`Tap.mask`）的结果按蒙版的键存；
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

  /// 自动蒙版的参照色取的那一层读回了几次（测试用）
  @visibleForTesting
  int debugRefLevelReads = 0;

  /// 自动蒙版：给笔画的多少个点取过参照色（测试用）
  @visibleForTesting
  int debugRefPoints = 0;
  @visibleForTesting
  int debugCoverageWholeFallbacks = 0;

  /// 覆盖率：往画布上画过多少笔（只增不减；「画一笔只补画这一笔」的计数断言用）
  @visibleForTesting
  int debugStrokesDrawn = 0;

  /// 补丁 / 膜：算了几个、从缓存里取了几个（测试用，只增不减）
  @visibleForTesting
  int debugPatchesComputed = 0;

  /// 测试：整层修饰结果由「缓存里的一层 + 一笔刚解析出源点的污点修复的补丁」得到的次数（`_Run._canonWithResolvedSpot`）
  @visibleForTesting
  int debugSpotLayerReused = 0;

  /// 性能脚本：最近几次那样合成的（所有执行器）：补丁是直接在那一层上画的还是按区域现算的、花了多久、算了几个补丁
  @visibleForTesting
  static final debugSpotLayerReuses = <Map<String, Object?>>[];

  /// 测试：实时会话画修饰笔画的一帧时现拼了几次规范层的内容（`_Run.liveRetouchRegion`：层不透明度 < 1、与上一段
  /// 同段而像素矩形相交——别的时候一次都不拼）
  int debugLiveComposes = 0;

  /// 测试 / 性能脚本：实时会话为修复的一笔求了几次膜（一次更新一次，两张；`_Run.liveHealPatch`）。不算在
  /// [debugMembranesComputed] 里：那个数的是按键进缓存的那条路
  int debugLiveMembranes = 0;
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

  void _ran(DocNodeKind kind) {
    debugNodeRuns[kind] = (debugNodeRuns[kind] ?? 0) + 1;
    debugStepTrace?.call(Timeline.now, kind.name, null);
  }

  /// 性能脚本用的跟踪钩子（平时为 null）：最外层的执行状态每到一个检查点（[_Run.step]）报一次 `step`，子执行状态
  /// 的检查点在那之前先报一次 `sub`（[snapshot] 是它的快照 id）；每执行一个节点报一次节点种类的名字。时间是
  /// `Timeline.now`（微秒）
  static void Function(int us, String what, String? snapshot)? debugStepTrace;

  /// 性能脚本用的跟踪钩子（平时为 null）：带恢复历史画面的请求结束时报一次为快照做准备用了多久——走子文档的图、
  /// 给子图装调色纹理、算键（各个快照的键的计算器，连同为它建的子执行状态）：[syncUs] 界面线程上同步的部分，
  /// [totalUs] 连 await 在内（微秒）；[subs] 子执行状态的个数；[used] 这次请求读过快照的画面
  static void Function(int syncUs, int totalUs, int subs, bool used)? debugSubRunsTrace;

  /// 恢复历史画面：建过多少个快照的子执行状态（一次渲染里一个快照只建一个；测试用，只增不减）
  @visibleForTesting
  int debugSnapshotRuns = 0;

  /// 恢复历史画面：快照的子图在多少个矩形上算过它的画面（没有从缓存取到快照的画面，按格子拆开算的每一块算一个；
  /// 测试用，只增不减）
  @visibleForTesting
  int debugSnapshotRects = 0;

  /// 测试：恢复历史画面在大矩形上按多大的格子找蒙版不为 0 的外包（[kHistoryCropCell]）。不改变像素
  @visibleForTesting
  static int? debugHistoryCropCell;

  /// 测试：快照的画面按格子拆开算（true）、一次算完（false）；null = 按后端（Skia 上拆，`_Run._snapshotOn`）。
  /// 不改变像素
  @visibleForTesting
  static bool? debugSplitSnapshot;

  /// 恢复历史画面：快照的子图有多少个检查点是从最外层的条目裁出来的（`_Run._pinFromHost`；测试用，只增不减）
  @visibleForTesting
  int debugSnapshotCrops = 0;

  /// 恢复历史画面：快照的画面按格子拆开算过几次（测试用，只增不减）
  @visibleForTesting
  int debugSnapshotSplits = 0;

  /// 恢复历史画面：边长超过两格的矩形（整图渲染、导出的块）只在蒙版可能不为 0 的那些格子的外包上算快照的画面
  static const int kHistoryCropCell = kTileEdge;

  /// 降噪画过的规范层矩形（按区域降噪时不是整层；测试用，debug 下记最近 64 个）
  @visibleForTesting
  final List<TileRect> debugDenoiseRects = [];

  /// 上一次 [renderTiles] 的规范层区域（规范层的像素；null = 整层，或者不需要算规范层）（测试用）
  @visibleForTesting
  TileRect? debugLastCanonRegion;

  DocRenderExecutor(this.shaders, {this.cache});

  /// 进程里还没有结束的渲染（建了执行状态、还没有释放它的中间结果）。调度的测试用：全部静止之后应当是 0——
  /// 被取消的渲染也要走到释放那一步。实时会话备好之后留着的执行状态不算（[debugLiveSessions] 另数）
  @visibleForTesting
  static int debugLiveRuns = 0;

  /// 进程里还没有结束（没有提交、没有放弃）的实时会话（[beginLive]）。测试用：收场之后应当是 0
  @visibleForTesting
  static int debugLiveSessions = 0;

  /// 测试钩子：每个检查点多等一下。「渲染中途来了新的修改」的用例要一次渲染持续一百多毫秒才落得进去，
  /// GPU 后端上同样的文档二三十毫秒就画完了（Windows、手机）：在那里用它把渲染拖长。平时为 null
  @visibleForTesting
  static Future<void> Function()? debugStepDelay;

  /// 测试钩子：[renderTiles] 的一批画完最后一个 tile 之后、交出 tile 之前调用——这一批已经过了最后一个检查点
  /// （`isCancelled` 不会再被问到），真机上这里是等 GPU 把它们做完的那一段（`GpuPacer.whenDone`）。
  /// 「状态在这一刻变了」的用例用它把变化落进去。平时为 null
  @visibleForTesting
  static Future<void> Function()? debugAfterLastTile;

  /// [renderRegions] 一次请求里留补丁和膜的预算（标称字节；Android 上离屏图实际占 2 倍，给得小）
  static int get batchPatchBudgetBytes =>
      defaultTargetPlatform == TargetPlatform.android ? 80 << 20 : 256 << 20;

  /// 降噪后的底图：不超过这么多像素的区域才留在缓存里
  static const int kDenoisedCacheMaxPixels = 8 << 20;

  /// 比全尺寸粗的规范层上，降噪从全尺寸的结果缩小而来（`_Run.denoiseMode`）。测试、对比图可以关掉
  /// （它决定底图的键，不用另外进键）
  @visibleForTesting
  static bool debugDenoiseFromFull = true;

  /// 全尺寸上降噪了多少块（测试用：参数不变时不应重算）
  int debugFullDenoiseBlocks = 0;

  /// 有多少块不是从全尺寸算起、而是从缓存里更细一层的同一次降噪减半得到的（测试用）
  int debugFinerDenoiseBlocks = 0;

  /// 测试用：从全尺寸的像素算更粗的层级时每次上传的块的边长（默认 [kSourceBlock]；要是 2 的幂）
  @visibleForTesting
  static int? debugSourceBlock;
  static int get sourceBlock => debugSourceBlock ?? kSourceBlock;

  /// 测试：关掉记在文档对象上的计划和键的计算器（[_DocDerived]），每次渲染现建
  @visibleForTesting
  static bool debugDocMemo = true;

  /// 测试：从文档对象上取到已有的键的计算器、计划的次数（只增不减，用差值）
  @visibleForTesting
  static int debugKeyerMemoHits = 0;
  @visibleForTesting
  static int debugPlanMemoHits = 0;

  /// 影响像素的调试开关（进键，测试里切换它们时不会拿到旧的结果）
  static int get _debugSalt =>
      (debugWarpOutOfBounds ? 1 : 0) | (ditherNow ? 0 : 2) | (debugDitherLastPass ? 4 : 0);

  /// 源图 [source] 缩小到 [width]×[height] 的整层在缓存里的键（[CacheKind.sourceLevel]）
  static int _levelKey(CanonicalSource source, int width, int height) =>
      contentKey(['level', sourceKeyFor(source, width, height), width, height]);

  /// [source] 在 [width]×[height] 的规范层上的内容由什么决定：源图身份；这一层比 [CanonicalSource.image] 细时再加上
  /// 「有没有全尺寸的像素」（有：从全尺寸缩小；没有：把那张图放大，像素不同）。键都从它推出，所以全尺寸的像素
  /// 到来只让比那张图细的层级重算
  static int sourceKeyFor(CanonicalSource source, int width, int height) {
    final img = source.imageRect;
    if (img == null || (width <= img.width && height <= img.height)) return source.identity;
    return contentKey(['finer', source.identity, source.pixels != null]);
  }

  /// [req] 的结果会不会因为有没有全尺寸的像素而不同：规范层比源图带的那张图细（要重采样的文档读细一层、屏幕
  /// 要的像素比那张图多），或者带降噪（正式的渲染在全尺寸上降噪再缩小）：文档自己的，以及进图的历史记录画笔、恢复
  /// 历史画面引用的快照的（连同那些快照的子文档里再用到的）。从解码缓存取回来的 RAW 没有像素，
  /// 这样的渲染出现时不等空闲、马上把它解码出来（`ImageNotifier.requestFullSource`）
  static bool benefitsFromFullSource(DocRenderRequest req) {
    final img = req.source.imageRect;
    final k = req.outputLod;
    if (img == null || k == null || req.transient) return false;
    final doc = req.purpose.spec.document(req.document);
    final m = doc.chain.warpSourceLodFor(k);
    final frame = levelFrame(doc.source, m);
    if (frame.width > img.width || frame.height > img.height) return true;
    if (m < 1) return false;
    // 看过的快照：历史记录画笔只用快照的规范空间部分，恢复历史画面连局部调整一起用，两种分开记
    final retouched = <NodeId>{}, restored = <NodeId>{};
    bool denoises(EditDocument? d, DocTap tap) {
      if (d == null) return false;
      final nodes = DocGraphBuilder.build(d).nodesFor(tap);
      if (nodes.any((n) => n is DocDenoiseNode)) return true;
      for (final n in nodes) {
        if (n is HistoryApplyNode) {
          final id = n.snapshotId;
          if (restored.add(id) && denoises(d.snapshotDocumentWithLocals(id), DocTap.localsApplied)) return true;
        } else if (n is RetouchSegmentNode) {
          for (final s in n.strokes) {
            if (s.data case HistoryToolData(snapshotId: final id?)) {
              if (retouched.add(id) && denoises(d.snapshotDocument(id), DocTap.retouched)) return true;
            }
          }
        }
      }
      return false;
    }

    return denoises(doc, DocTap.full);
  }

  /// 预先算好 [source] 比它带着的缩小图**细一层**的层级，放进缓存（[CachePriority.prefetch]）。
  ///
  /// RAW 的源图是「缩小图（金字塔的第 m 层）+ 全尺寸的像素」。文档要重采样（旋转、拉直、透视、镜头校正）时，
  /// 整图预览读的规范层比输出细一层，也就是第 m − 1 层：它要从全尺寸的像素逐块上传、缩小出来（2400 万像素在
  /// Windows 上约 0.2 秒），第一次旋转 / 拉直就慢这么多。打开图片后空闲时调一次，这一步就不在用户等的时候做。
  /// 放大到 50% 上下的超清 tile 读的也是这一层。
  ///
  /// 返回 true = 算了并放进了缓存。false = 不用算或者没有放进去：没有缓存、没有全尺寸的像素（标准图）、
  /// 缩小图不是金字塔的第 2 层或更粗（细一层就是全尺寸：那是按区域上传的，没有整层）、缓存里已经有、
  /// 这一层比缓存单个条目的上限大（手机上的大图）、内存不够。
  /// [isCancelled] 在块之间问；取消时抛 [DocRenderCancelled]
  Future<bool> prewarmFinerLevel(CanonicalSource source, {bool Function()? isCancelled}) async {
    final cache = this.cache;
    final px = source.pixels;
    final image = source.imageRect;
    if (cache == null || px == null || image == null) return false;
    var m = 0;
    while (m < 16) {
      final s = pyramidLevelSize(px.width, px.height, m);
      if (s.width == image.width && s.height == image.height) break;
      if (s.width <= image.width && s.height <= image.height) return false; // 不是金字塔的某一层
      m++;
    }
    if (m < 2 || m >= 16) return false;
    final size = pyramidLevelSize(px.width, px.height, m - 1);
    final key = _levelKey(source, size.width, size.height);
    if (cache.contains(CacheKind.sourceLevel, key)) return false;
    // 放不下（手机上的大图：这一层超过单个条目的上限）：不白算，用到时按区域取（_Run._sourceOn）
    if (!cache.canHold(source.wide ? size.width * 2 : size.width, size.height)) return false;
    px.retain();
    try {
      final level = await pyramidLevelFromPixels(
        shaders,
        px,
        m - 1,
        block: sourceBlock,
        checkCancelled: () {
          if (isCancelled?.call() ?? false) throw const DocRenderCancelled();
        },
      );
      return cache.put(CacheKind.sourceLevel, key, level, priority: CachePriority.prefetch);
    } finally {
      px.release();
    }
  }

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
    DocTapKind.localsApplied => DocTap.localsApplied,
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
  /// [together]：全部问完之后问一次；返回 true 时这一批画出来的 tile 留到最后一起交（调用方本来就要等整批到齐
  /// 才换上去：替换画面上过时的 tile）。按帧限量开着的时候，逐个交要逐个等 GPU 做完（每等一次，栅格线程在读回
  /// 那里停到 GPU 赶上来，下一个 tile 的 pass 排在它后面——9 个 tile 的一批多 50 ms 上下）；一起交只等最后一个。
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
    bool Function()? together,
    TileBatchStats? stats,
  }) => _renderTiles(req, tiles, onTile, want: want, cacheOnly: cacheOnly, together: together, stats: stats);

  /// 预加载（阶段 6 子步骤 h）：把 [tiles] 里缓存中还没有的画出来、放进缓存，不交出来。已经在缓存里的不动
  /// （不取用、不刷新：它们还是「没有人看过」）。[req] 要带 `prefetch: true`（放进去的条目按
  /// [CachePriority.prefetch]，先于看过的淘汰）。返回画了几个；没有缓存时什么都不做。
  /// 像素与 [renderTiles] 相同：之后显示这些 tile 时直接命中。[stats]：画了几个、用了多久
  Future<int> prefetchTiles(DocRenderRequest req, Iterable<TileId> tiles, {TileBatchStats? stats}) async {
    assert(req.prefetch, '预加载的请求要带 prefetch: true');
    if (cache == null) return 0;
    var n = 0;
    await _renderTiles(req, tiles, (_, _) => n++, prefetchOnly: true, stats: stats);
    return n;
  }

  /// 预加载（阶段 6 子步骤 h）：把输出层里 [outRect]（LOD 像素矩形，不必对齐 tile）要读的那一块源图上传好、留在
  /// 缓存里。只对全尺寸的像素在内存里的源图（RAW）有用：之后平移到这一块里的新区域时不用现上传。整层的图本来就有、
  /// 缓存里已经有包住它的一块、算不出输入区域或者区域太大时什么都不做。一小块一小块地传（[_kPrewarmBlock]）、块之间
  /// 让路，落笔时停在下一块；停下时传过的不留，下一次重来
  Future<void> prewarmSource(DocRenderRequest req, TileRect outRect) async {
    if (cache == null || !req.purpose.spec.tiles || req.source.pixels == null) return;
    final p = await _prepare(req, cache: cache);
    final run = p.run..yieldingBlock = _kPrewarmBlock;
    try {
      final r = outRect.intersect(TileLayer.output(run.chain.outputSize, p.k!).bounds);
      if (r.isEmpty) return;
      final need = run.keys.canonInput(r);
      if (need == null || need.area > kWarpInputMaxPixels || !run._canonFits(need)) return;
      final canon = TileRect(0, 0, p.canonFrame.width, p.canonFrame.height);
      final s = await run._sourceOn(need.intersect(canon));
      s.image.dispose();
    } finally {
      run.disposeAll();
    }
  }

  static const int _kPrewarmBlock = 1024;

  /// 把 [tiles] 的**不随调色变的中间结果**备进缓存（阶段 6 子步骤 h 的收尾）：`warp` 之后的图、各个局部调整的
  /// 蒙版、恢复历史画面读的快照的画面，连同算它们要用的覆盖率、修饰层的补丁、源图的区域。这些已经都在缓存里的
  /// tile 不动。返回画了几个，和这些 tile 的中间结果在缓存里的键（调用方在别的渲染进行时用 `TileCache.touch` 把
  /// 它们记成刚用过：它们要等到拖滑块才被取用，这之前每一次修改都往缓存里放东西，不这样它们会慢慢排到最久没用的
  /// 一头被淘汰）。
  /// 没有缓存时什么都不做。
  ///
  /// 拖滑块时 tile 改画粗一层（`ViewportRenderNotifier.dragCoarserTiles`）：那一层的这些东西平时没有人算过，
  /// 第一步拖动要把它们全部现算出来（手机 N = 500：1.2–1.4 s 画面不动）。空闲时用它按拖动途中的请求
  /// （`transient: true`，键才对得上）备好，拖动的每一步就只剩调色之后的几个 pass。
  /// 做法是把这些 tile 照常画一遍（中间结果由 [_Run._runRect] 放进缓存），最终的图不要。
  ///
  /// 放进去的条目按**普通条目**存（[req] 是 `transient` 的也一样：这里 `transient` 只决定像素怎么算）。它们是
  /// 特意备着的，不是「下一步就过时」的东西：按拖动途中的一档存的话，之后任何一次正式的渲染、预加载的一圈 tile
  /// 放进缓存时都先淘汰它们（手机上量的：备好之后预加载再画一圈，拖动的第一步又要等 1 s）。
  ///
  /// 但它和预加载一样是**客人**（`_Run.guest`，§3.5.28 第 7 条）：放东西时不淘汰画笔覆盖率（腾不出地方就不存），
  /// 取用缓存里的东西时不改它们的优先级（预加载的细一层源图还是「没有人看过」）。原来按普通的渲染对待：缓存满的
  /// 时候它存的十几二十 MB 先挤掉的是不在画的组件的覆盖率，之后在那个组件上画的第一笔要把它的笔画全部重画
  ///
  /// 算蒙版要用的**画笔覆盖率不另存**（`_Run.storeCoverage`）：这些 tile 合起来读的区域比视口大（粗一层的 tile
  /// 是四倍的面积），每个画笔组件一块就是十几 MB，蒙版存下之后它只在这个组件的笔画变了的时候才用得上。缓存满的
  /// 时候（手机 N = 500 一直是满的）存它等于把屏幕上那几个 tile 的条目挤出去：平移一下再回来 50 → 260–470 ms
  Future<({int rendered, List<(CacheKind, int)> keys})> prewarmIntermediates(
    DocRenderRequest req,
    Iterable<TileId> tiles,
  ) async {
    if (cache == null || !req.purpose.spec.tiles) return (rendered: 0, keys: const <(CacheKind, int)>[]);
    final p = await _prepare(req, cache: cache, priority: CachePriority.normal);
    final run = p.run
      ..storeCoverage = false
      ..guest = true;
    try {
      final layer = TileLayer.output(run.chain.outputSize, p.k!);
      final hasWarp = p.nodes.any((n) => n is GeometryWarpNode);
      final todo = <TileRect>[];
      final keys = <(CacheKind, int)>[];
      // 恢复历史画面读的快照的画面也与滑块无关：缓存里包住要的范围的那一块
      List<int?> snapshotsOn(TileRect rect) => [
        for (final (layerKey, need) in run.snapshotNeeds(p.nodes, rect))
          cache!.regionKeyOf(CacheKind.snapshot, layerKey, need),
      ];
      for (final id in tiles) {
        final tile = layer.rectOf(id);
        final rect = run.withHalo(p.nodes, tile, layer.bounds);
        final mine = [
          if (hasWarp) (CacheKind.warped, run.keys.warpedKey(rect)),
          ...run.coverageKeysOn(p.nodes, p.tap, rect),
        ];
        keys.addAll(mine);
        final snaps = snapshotsOn(rect);
        if (mine.every((k) => cache!.contains(k.$1, k.$2)) && !snaps.contains(null)) {
          // 已经备好的：算刚用过，下面给别的 tile 放东西时不先挤掉它们
          for (final k in [...mine, for (final s in snaps) (CacheKind.snapshot, s!)]) {
            if (k.$1 == CacheKind.snapshot) keys.add(k);
            cache!.touch(k.$1, k.$2);
          }
        } else {
          todo.add(tile);
        }
      }
      if (todo.isEmpty) return (rendered: 0, keys: keys);
      for (final batch in run.canonBatches(p.nodes, todo, (t) => t, layer.bounds)) {
        run.planRects(p.nodes, p.tap, batch, layer.bounds);
        await run.prepareCanonRegion(p.nodes, run.rectsNeedingCanon(p.nodes, batch, layer.bounds), layer.bounds);
        for (final tile in batch) {
          await run.step();
          (await run.renderRect(p.nodes, p.tap, tile, layer.bounds)).dispose();
          for (final s in snapshotsOn(run.withHalo(p.nodes, tile, layer.bounds))) {
            if (s != null) keys.add((CacheKind.snapshot, s));
          }
        }
        run.endBatch();
      }
      return (rendered: todo.length, keys: keys);
    } finally {
      run.disposeAll();
    }
  }

  /// [apply] 把一笔放进 [document] 之后，这一笔开不了实时会话的原因；能开时为 null。这样的一笔涂抹中只出笔迹，
  /// 松手后照常渲染（[beginLive] 对它抛 [UnsupportedError]）：
  /// - 画进带边缘感知的画笔组件：新画的地方周围一圈的精修结果都要变，每帧的脏矩形不是这一笔的外包；
  /// - 修饰笔画，而文档里有带边缘感知的画笔组件：涂抹中导向图在变，它们的覆盖率不能当落笔前备好的检查点。带颜色门的
  ///   （自动蒙版）要看这一笔画到哪里，由会话逐帧判（[LiveGateTouched]）
  static String? liveUnsupported(EditDocument document, LiveStrokeApply apply) {
    const probeId = NodeId('s_live_probe');
    final probe = Stroke(id: probeId, radius: 1, points: StrokePoints.fromVecs(const [Vec2(0, 0)]));
    return _liveUnsupportedIn(apply(document, probe), probeId);
  }

  /// [probed]：放进探测笔画 [probeId] 之后的文档（放法把它接在组件 / 修饰层的末尾）
  static String? _liveUnsupportedIn(EditDocument probed, NodeId probeId) {
    var refined = false;
    for (final l in probed.locals) {
      if (l.isPlaceholder) continue;
      for (final c in l.components) {
        if (c is! BrushComponent || c.strokes.isEmpty) continue;
        if (!DocGraphBuilder.refines(c)) continue;
        if (c.strokes.last.id == probeId) return '画进带边缘感知的组件的一笔不走实时会话';
        if (c.enabled) refined = true;
      }
    }
    if (!refined) return null;
    for (final l in probed.retouch.layers.reversed) {
      if (l.isPlaceholder || l.strokes.isEmpty) continue;
      final last = l.strokes.last;
      if (last is RetouchStroke && last.id == probeId) return '文档里有带边缘感知的组件时修饰笔画不走实时会话';
    }
    return null;
  }

  /// 画笔组件 [c] 的覆盖率在缓存里按它整理（[TileCache.markPainting]、`putCoverage` 的 lineage）
  /// [snapshot]：这个组件是哪个快照的子文档里的（恢复历史画面）。快照里的组件与当前文档里同 id 的那个笔画数可以
  /// 不同，各按各的整理。带颜色门的也另外整理
  static int coverageLineage(BrushComponent c, {NodeId? snapshot}) => contentKey([
    'covLineage',
    c.id.value,
    if (snapshot != null) snapshot.value,
    if (DocGraphBuilder.gates(c)) 'gate',
  ]);

  /// 预加载（阶段 6 子步骤 h）：局部调整 [local] 的画笔组件在 [tiles] 合起来要读的那一块区域上的覆盖率，画好放进
  /// 缓存，并把这些组件记成「正在画的」（它们的覆盖率最后淘汰）。用户选中一个带画笔的局部调整时调用：之后在它
  /// 上面画的第一笔只补画那一笔，不用先把它已有的笔画重画一遍（缓存紧的时候不在画的组件的覆盖率最先淘汰）。
  /// [local] 没有画笔组件、没有缓存时什么都不做。
  ///
  /// [holdSlot]：画笔工具指着这个局部调整时给（视口的效果、蒙版提示各一个槽）：这一块的最新一版在缓存里不受
  /// 「正在画的组件至多四分之一预算」的线限制（[TileCache.holdCoverage]），落笔时它在手上
  Future<void> prewarmCoverage(DocRenderRequest req, Iterable<TileId> tiles, NodeId local, {Object? holdSlot}) async {
    if (cache == null || !req.purpose.spec.tiles) return;
    final p = await _prepare(req, cache: cache);
    final run = p.run..settleStored = true;
    try {
      final brushes = [
        for (final n in p.nodes)
          if (n is CoverageWarpNode && n.local == local && n.component is BrushComponent) n.component as BrushComponent,
      ];
      if (brushes.isEmpty) return;
      final layer = TileLayer.output(run.chain.outputSize, p.k!);
      final whole = TileRect(0, 0, run._covBounds.width, run._covBounds.height);
      TileRect? region;
      for (final id in tiles) {
        final rect = run.withHalo(p.nodes, layer.rectOf(id), layer.bounds);
        final r = rect == layer.bounds ? null : run.keys.coverageInput(rect);
        if (r == null) {
          region = whole;
          break;
        }
        region = region == null ? r : region.expandToInclude(r);
      }
      if (region == null) return;
      if (region.area > kWarpInputMaxPixels || region.width > kWarpInputMaxEdge || region.height > kWarpInputMaxEdge) {
        region = whole;
      }
      // 这个局部调整的画笔组件一起记成「正在画的」（一个一个记的话后记的顶掉先记的）
      cache!.markPainting([for (final c in brushes) coverageLineage(c)]);
      final abs = region.shift(run._covBounds.left, run._covBounds.top);
      if (holdSlot != null) {
        cache!.holdCoverage(
          holdSlot,
          frameKey: contentKey(['covFrame', ...TileKeyer.frameKeyOf(run.canonFrame)]),
          rect: abs,
          lineages: [for (final c in brushes) coverageLineage(c)],
        );
      }
      for (final c in brushes) {
        await run.step();
        // 上一笔松手之后存回去的覆盖率还在画（多半就是这一块）：等它存完再查，不另画一遍
        final storing = LiveSession._storing[this];
        if (storing != null) {
          await storing;
          await run.step();
        }
        final cov = await run._coverageOn(c, abs);
        cov.image.dispose();
      }
    } finally {
      run.disposeAll();
    }
  }

  /// 开一个实时会话（[LiveSession]，阶段 7b）：一笔画笔笔画在涂抹中每帧的画面。
  ///
  /// [req]：落笔前的文档、用途（视口的效果，或者 `maskView` 的蒙版提示）、输出 LOD——只有 [DocPurposeSpec.tiles] 的
  /// 用途可以。[apply]：把这一笔放进文档（提交时用的同一个函数）。[targets]：画面上要往上画的图（可见的 tile，或者
  /// 整层的那一张）。
  ///
  /// 这里把落笔时要准备的都做完：渲染图和键（落笔前的文档、放进一笔探测笔画之后的文档各一份）、各个目标的检查点
  /// （缓存里没有的现算、放进缓存）、这一笔所在的组件已提交的覆盖率。所以可以在落笔之前调用（选中画笔、文档变了、
  /// 视口停稳之后），落笔时会话已经备好。[DocRenderRequest.isCancelled] / `pause` 在这一段的检查点上照常起作用；
  /// 取消时抛 [DocRenderCancelled]，什么都不留。
  ///
  /// 返回的会话要以 [LiveSession.commit] 或 [LiveSession.cancel] 结束
  ///
  /// [retouchReach]（修复，阶段 7c 第二个会话）：这一笔的覆盖率矩形可以伸到它的点外面多远（C 像素：笔的半径 + 膜的
  /// 外圈，`healHalo`）。规范空间的检查点备在「各个目标读的那一块」外扩这么多的范围上，画到目标边上的一笔才不用
  /// 现扩。落笔前只能估（笔的大小到第一个点才定）：估小了不影响结果，那一次更新多等一次现扩
  Future<LiveSession> beginLive(
    DocRenderRequest req, {
    required LiveStrokeApply apply,
    required List<LiveTarget> targets,
    double retouchReach = 0,
  }) async {
    if (!req.purpose.spec.tiles) {
      throw ArgumentError('${req.purpose} 不能开实时会话');
    }
    // 放进一笔探测用的笔画：看它落进哪个组件、渲染图的结构变不变。位置无所谓（每帧执行时这个组件的覆盖率是现算的）
    const probeId = NodeId('s_live_probe');
    final probe = Stroke(id: probeId, radius: 1, points: StrokePoints.fromVecs(const [Vec2(0, 0)]));
    final probed = apply(req.document, probe);
    final unsupported = _liveUnsupportedIn(probed, probeId);
    if (unsupported != null) throw UnsupportedError(unsupported);
    final base = await _prepare(_liveBaseRequest(req, probed, probeId), cache: cache);
    // 会话的像素（检查点、每帧的补丁）都按这一刻的请求属性算：松手时核对（[LiveSession.commit]）
    final props = base.run.pixelProps;
    _Prepared? live;
    final states = <_LiveTarget>[];
    _CovBase? baseCov;
    _LiveRetouch? retouch;
    _LiveGate? gate;
    try {
      // 影响像素的请求属性照传（`DocRenderRequest` 的说明：要么进键，要么由父请求传给子请求）。源图用上面那个
      // 执行状态定下来的那一份：两个执行状态对「有没有全尺寸的像素」是同一个答案
      // 污点修复的源点松手之后才搜（S12）：涂抹中没有结果可出，不开会话。这样的一笔没有源点、不在渲染图里
      // （`RetouchToolRuntime.canRender`），所以在文档里认，不在图里认
      for (final s in probed.retouchStrokes) {
        if (s.id != probeId) continue;
        final rt = retouchRuntimeFor(s.toolId);
        if (rt != null && rt.hasMembranes && s.data is! OffsetToolData) {
          throw UnsupportedError('${rt.toolId} 不走实时会话');
        }
      }
      live = await _prepare(
        DocRenderRequest(
          document: probed,
          purpose: req.purpose,
          source: base.run.source,
          outputLod: req.outputLod,
          maskLocal: req.maskLocal,
          canonicalFrame: req.canonicalFrame,
          debugOutputLod: req.debugOutputLod,
          isCancelled: req.isCancelled,
          transient: req.transient,
          pause: req.pause,
        ),
        cache: cache,
      );
      final lrun = live.run
        ..storeIntermediates = false
        ..deferPasses = true;
      CoverageWarpNode? liveNode;
      for (final n in live.nodes) {
        final c = n is CoverageWarpNode ? n.component : null;
        if (c is BrushComponent && c.strokes.any((s) => s.id == probeId)) liveNode = n as CoverageWarpNode;
      }
      lrun.liveLocal = liveNode?.local;
      final baseLocal = liveNode == null ? null : base.graph.doc.localById(liveNode.local);
      final baseAt = liveNode == null ? null : baseLocal?.componentById(liveNode.component.id);
      final baseComp = baseAt is BrushComponent ? baseAt : null;
      // 修饰笔画（阶段 7c）：探测笔画落在哪个修饰段里——它所在的层开着、不透明度 > 0、这支工具能渲染时才在图里
      RetouchSegmentNode? liveSeg;
      RetouchStroke? liveRetouch;
      if (liveNode == null) {
        for (final n in live.nodes) {
          if (n is! RetouchSegmentNode) continue;
          for (final s in n.strokes) {
            if (s.id == probeId) {
              liveSeg = n;
              liveRetouch = s;
            }
          }
        }
      }
      // 蒙版显示又不读图像（没有明亮度范围）时修饰笔画不影响它
      final retouches = liveSeg != null && LiveSession._needsWarped(live);
      final runtime = retouches ? retouchRuntimeFor(liveRetouch!.toolId) : null;
      if (runtime != null && runtime.hasMembranes && liveRetouch!.data is! OffsetToolData) {
        // 污点修复的源点松手之后才搜（S12）：涂抹中没有结果可出，不开会话。修复（取样偏移落笔时就定了）开：它的结果
        // 依赖整笔的边界，会话每次更新把到目前为止的整笔重算一遍（`LiveSession` 的说明）
        throw UnsupportedError('${runtime.toolId} 不走实时会话');
      }
      // 修饰笔画只改规范空间：`warp` 及之后的节点原样（核对一下），目标上原来的内容照样能当底
      final rebase = liveSeg != null
          ? retouches && !_liveSameSuffix(base, live)
          : !_liveSameStructure(base, live, liveNode?.local, liveNode?.component.id);
      final affects = liveNode != null || rebase || retouches;
      final layer = lrun._outputLayer;
      final brun = base.run;
      for (final lt in targets) {
        assert(!lt.rect.isEmpty && layer.contains(lt.rect), '${lt.rect} 不在输出层 $layer 之内');
        final key = brun.keys.finalKey(base.tap, brun.withHalo(base.nodes, lt.rect, layer), lt.rect);
        final t = _LiveTarget(lt.rect, lrun.withHalo(live.nodes, lt.rect, layer), key);
        states.add(t);
        if (!affects) continue;
        final image = lt.image;
        if (!rebase && image != null && (lt.key == null || lt.key == key)) t.underlay = image.clone();
        // 检查点只从缓存取：缺的由会话在后台现算（7b 第四段，[LiveSession._prepare]）
        await LiveSession._pin(base, live, liveNode, t, cacheOnly: true, liveWarp: retouches);
        // 这一笔所在的组件落笔前在输出空间的覆盖率（松手时并上这一笔，按提交后的键放进缓存）
        if (liveNode != null) {
          if (baseComp == null || baseComp.strokes.isEmpty) {
            t.covKnown = true;
          } else {
            final hit = brun.checkpoints ? brun.fetch(CacheKind.mask, brun.keys.covOKey(baseComp, t.rectH)) : null;
            t.covUnder = hit;
            t.covKnown = hit != null || !brun.keys.brushTouches(baseComp, t.rectH);
          }
        }
      }
      // 这个组件已提交的覆盖率：缓存里有整块时取出来；没有时不在这里画（手机 N = 500 上整幅要几百毫秒）：落笔后在
      // 笔尖周围备一块，整块的留给空闲时的备料（7b 后半段 a 的后续，[LiveSession._committedCoverageFor]）
      TileRect? region;
      if (liveNode != null && baseComp != null && baseComp.strokes.isNotEmpty && states.isNotEmpty) {
        region = LiveSession._coverageRegion(lrun, states, live.nodes) ?? lrun._covBounds;
        cache?.markPainting([coverageLineage(baseComp)]);
        baseCov = LiveSession._cachedCoverage(brun, baseComp, region);
      }
      // 这个组件带颜色门：导向图、参照色取的那一层，同样只从缓存取
      final tolerance = liveNode == null ? null : lrun.keys.gateOf(liveNode.component as BrushComponent);
      if (tolerance != null && states.isNotEmpty) {
        // 整层的目标整块重画时读整幅覆盖率
        final whole = states.any((t) => t.rectH == layer);
        final read = whole ? null : region ?? LiveSession._coverageRegion(lrun, states, live.nodes);
        gate = _LiveGate(brun, tolerance, (read ?? lrun._covBounds).inflate(LiveSession._kReadMargin));
        // 很宽的照片上各处都看得见时：这一笔只出笔迹
        if (!brun._canonFits(gate.region)) throw UnsupportedError('颜色门的导向图放不进一张纹理');
        await gate.pinCached();
      }
      // 修饰笔画在规范空间的检查点：同样只从缓存取，缺的由会话在后台现算
      if (retouches && runtime != null && states.isNotEmpty) {
        retouch = _LiveRetouch.create(base, live, liveSeg.layer, liveRetouch!, runtime, states, reach: retouchReach)
          ..pinCached();
      }
      brun.heldBySession();
      lrun.heldBySession();
      return LiveSession._(
        this,
        req,
        apply,
        base,
        live,
        liveNode,
        baseComp,
        rebase,
        states,
        baseCov,
        region,
        props,
        retouch,
        gate,
        probed,
      );
    } catch (_) {
      retouch?.dispose();
      gate?.dispose();
      baseCov?.image.dispose();
      for (final t in states) {
        t.dispose();
      }
      base.run.disposeAll();
      live?.run.disposeAll();
      rethrow;
    }
  }

  /// 实时会话「落笔前」的那份请求。一般就是 [req]。蒙版显示（`Tap.mask`）的会话，截断点按放进探测笔画之后的文档
  /// [probed] 定（7d：与效果的会话同一个办法）：落笔前的文档里这个局部调整还没有蒙版——预设画笔这一笔新建的局部
  /// 调整、还没有组件的局部调整——时，落笔前的内容是「放进这一笔、但这一笔是空的」那一份文档：[probed] 去掉探测
  /// 笔画。这样建出来的蒙版处处为 0（空的画笔组件），截断点、各个节点与有了这一笔之后的图一一对应；提交时的键仍按
  /// 真的「落笔前的文档 + 这一笔」算（[LiveSession] 留着的是 [req]）
  static DocRenderRequest _liveBaseRequest(DocRenderRequest req, EditDocument probed, NodeId probeId) {
    final local = req.maskLocal;
    if (req.purpose.spec.tap != DocTapKind.mask || local == null) return req;
    final doc = req.purpose.spec.document(req.document);
    if (DocGraphBuilder.build(doc, maskLocal: local).maskEnd.containsKey(local)) return req;
    final empty = probed.updateLocal(
      local,
      (l) => l.copyWith(
        components: [
          for (final c in l.components)
            if (c is BrushComponent && c.strokes.any((s) => s.id == probeId))
              c.copyWith(strokes: [for (final s in c.strokes) if (s.id != probeId) s])
            else
              c,
        ],
      ),
    );
    return DocRenderRequest(
      document: empty,
      purpose: req.purpose,
      source: req.source,
      outputLod: req.outputLod,
      maskLocal: local,
      canonicalFrame: req.canonicalFrame,
      debugOutputLod: req.debugOutputLod,
      isCancelled: req.isCancelled,
      transient: req.transient,
      pause: req.pause,
    );
  }

  Future<DocManifest> _renderTiles(
    DocRenderRequest req,
    Iterable<TileId> tiles,
    void Function(TileId id, ui.Image image) onTile, {
    bool Function(TileId id, int key)? want,
    bool cacheOnly = false,
    bool prefetchOnly = false,
    bool Function()? together,
    TileBatchStats? stats,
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
          if (run.checkpoints) cache!.touch(kind, key, keep: run.priority);
          continue;
        }
        wanted.add((id, rect, key));
      }
      final todo = <(TileId, TileRect, int?)>[];
      for (final w in wanted) {
        if (prefetchOnly) {
          // 预加载：缓存里有的不动
          if (!cache!.contains(kind, w.$3!)) todo.add(w);
          continue;
        }
        final hit = run.checkpoints ? cache!.get(kind, w.$3!, keep: run.priority) : null;
        if (hit != null) {
          count++;
          stats?.hits++;
          onTile(w.$1, hit);
        } else {
          todo.add(w);
        }
      }
      if (todo.isNotEmpty && !cacheOnly) {
        final clock = Stopwatch()..start();
        final pausedBefore = run.pausedUs;
        run.storeIntermediates = !prefetchOnly;
        final handing = <Future<void>>[];
        final held = <(TileId, ui.Image)>[];
        try {
          // 准备（规划、规范层的区域、整批合用的覆盖率）也在计时之内：在这一段就被取消的批同样留下用掉的时间
          // （[TileBatchStats.renderTime]；预加载据此知道「光是准备就这么贵」）
          final batches = run.canonBatches(p.nodes, todo, (t) => t.$2, layer.bounds);
          bool? atEnd;
          drawing:
          for (final batch in batches) {
            final rects = [for (final t in batch) t.$2];
            if (!identical(batch, batches.first)) run.endBatch();
            run.planRects(p.nodes, p.tap, rects, layer.bounds);
            await run.prepareCanonRegion(p.nodes, run.rectsNeedingCanon(p.nodes, rects, layer.bounds), layer.bounds);
            debugLastCanonRegion = run._canonRect;
            // 交出去之前等 GPU 把这个 tile 做完（Impeller 上 pass 返回时命令只是提交了：不等的话，显示它的那一帧要
            // 替它等）。但不停下来等：接着画下一个，上一个做完时再交（按画的顺序）。[together]：留到最后一起交
            atEnd ??= !prefetchOnly && GpuPacer.enabled && (together?.call() ?? false);
            for (final (id, rect, key) in batch) {
              await run.step();
              // tile 要留到这次渲染之后：另存成独立的图（不带着规范层等输入纹理）
              final image = await detachImage(await run.renderRect(p.nodes, p.tap, rect, layer.bounds));
              if (run.checkpoints) {
                run.store(kind, key!, prefetchOnly ? image : image.clone(), at: rect);
                run.linkOutput(kind, key, p.nodes, p.tap, rect, layer.bounds);
              }
              count++;
              if (stats != null) {
                stats.rendered++;
                stats.lastTileTime = Duration(
                  microseconds: math.max(0, clock.elapsedMicroseconds - (run.pausedUs - pausedBefore)),
                );
                stats.firstTileTime ??= stats.lastTileTime;
              }
              if (prefetchOnly) {
                // 预加载：图已经归缓存了，只报一声。缓存没有收（预加载的份额满了、又没有空地方）：后面的也不用画了
                if (!cache!.contains(kind, key!)) break drawing;
                onTile(id, image);
              } else if (atEnd) {
                held.add((id, image));
              } else if (GpuPacer.enabled) {
                handing.add(GpuPacer.whenDone(image).then((_) => onTile(id, image)));
              } else {
                onTile(id, image);
              }
            }
          }
        } finally {
          final after = debugAfterLastTile;
          if (after != null) await after();
          // 取消、出错时已经画完的 tile 照常交出去（它们是完整的）
          if (held.isNotEmpty) {
            // 只等最后一个：它做完时排在它前面的都做完了
            await GpuPacer.whenDone(held.last.$2);
            for (final (id, image) in held) {
              onTile(id, image);
            }
          }
          if (handing.isNotEmpty) await Future.wait(handing);
          stats?.renderTime = Duration(microseconds: math.max(0, clock.elapsedMicroseconds - (run.pausedUs - pausedBefore)));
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
        await run.step();
        assert(batch.every((r) => !r.isEmpty && layer.contains(r)), '$batch 不在输出层 $layer 之内');
        run.planRects(p.nodes, p.tap, batch, layer);
        await run.prepareCanonRegion(p.nodes, batch, layer);
        for (final rect in batch) {
          await run.step();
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

  /// [cache]：用哪个缓存。污点修复选源的子渲染不用（null）：它在自己的 frame 上只画一次。
  /// [priority]：放进缓存的条目的优先级（默认按 [req]；快照的子渲染用父渲染的）
  Future<DocRenderResult> _render(
    DocRenderRequest req, {
    required TileCache? cache,
    CachePriority? priority,
  }) async {
    final p = await _prepare(req, cache: cache, priority: priority);
    final run = p.run;
    try {
      // 输出空间的截断点：整层的结果按内容键存取（规范空间的截断点就是 `retouched` 检查点，在 prepareCanon 里）
      int? key;
      TileRect? layer;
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
        contentKey: key,
      );

      // 蒙版显示的结果就是这个局部调整的蒙版：按蒙版的键存取，不另存一份
      final kind = p.tap.kind == DocTapKind.mask ? CacheKind.mask : CacheKind.finalTile;
      if (run.checkpoints && !p.tap.canonical) {
        layer = run._outputLayer;
        key = run.keys.finalKey(p.tap, layer, layer);
        final hit = cache!.get(kind, key, keep: run.priority);
        if (hit != null) return result(hit);
      }
      // 交出去的结果是一张独立的图：不带着整条链的中间纹理（rasterizePass 第 3 条），栅化失败时
      // 在这里抛出、整次渲染失败，不交出一张黑图。交出去之前等 GPU 把它做完（见 renderTiles）
      final image = await GpuPacer.settled(await detachImage(await run.execute(p.nodes, p.tap)));
      if (key != null) {
        run.store(kind, key, image.clone(), at: layer);
        run.linkOutput(kind, key, p.nodes, p.tap, layer!, layer);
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
    CachePriority? priority,
  }) async {
    final spec = req.purpose.spec;
    assert(
      req.source.info.sameGrid(req.document.source),
      '源图网格 ${req.source.info} 与文档的 ${req.document.source} 不符',
    );
    // 「有没有全尺寸的像素」在这里读一次，这次请求从头到尾用这一个答案（[CanonicalSource.pinned]）：下面有 await，
    // 渲染本身更久，像素在这期间挂上 / 取下时，键和像素仍然出自同一个时刻
    final source = req.source.pinned();
    // 宽照片的图和像素是一起放手的：这中间换了照片
    if (source.wide && source.pixels == null) throw const DocRenderCancelled();
    // 全尺寸的像素从这里起就留住：调用方在这期间换了源图也不会抽走内存
    // （[_Run] 建好之后由它自己留着，到 disposeAll）
    final early = source.pixels?..retain();
    final EditDocument doc;
    final _Prepared p;
    try {
      // 还没有源点的污点修复不在这里搜（阶段 7c）：它不进渲染图（`RetouchToolRuntime.canRender`），画面上等于没有这一笔，
      // 搜到之后写回文档才画出来。以前每个渲染都先等搜索
      doc = spec.document(req.document);
      p = _plan(req, doc, source: source, cache: cache, batched: batched, priority: priority);
    } finally {
      early?.release();
    }

    // 开始前检查图里所有节点的 shader：缺一个整次渲染失败，不跳过任何 pass
    // 恢复历史画面引用的快照（连同嵌套的）的子图要用的 shader 一起查；子执行状态到要算快照的画面时才建
    final trace = DocRenderExecutor.debugSubRunsTrace != null;
    final t0 = trace ? Timeline.now : 0;
    final subs = p.run.snapshotGraphs();
    final missing = shaders.missing({...p.graph.shadersFor(p.tap), for (final g in subs.values) ...g.shaders});
    if (missing.isNotEmpty) {
      p.run.disposeAll();
      throw ShaderNotReady(missing);
    }
    var syncUs = trace ? Timeline.now - t0 : 0;
    try {
      if (source.wide) await shaders.loadWide();
      // 调色用的纹理先装好：LUT 的装载序号要进键（快照的子文档各有各的调色）
      final develop = p.nodes.whereType<DocDevelopNode>().firstOrNull;
      if (develop != null) await p.run._developAssets(develop.params);
      final t1 = trace ? Timeline.now : 0;
      // 快照的调色用了 LUT 文件：装载序号要进键，这样的快照现在就建子执行状态、装好
      for (final e in subs.entries.toList()) {
        final d = e.value.develop;
        if (d == null || !e.value.usesLut) continue;
        final ts = trace ? Timeline.now : 0;
        final assets = p.run.subRun(e.key)._developAssets(d.params);
        if (trace) syncUs += Timeline.now - ts;
        await assets;
      }
      if (trace && subs.isNotEmpty) p.run._subPrepUs = (syncUs, syncUs + Timeline.now - t1);
    } catch (_) {
      p.run.disposeAll();
      rethrow;
    }
    return p;
  }

  /// [_prepare] 里不碰 GPU 的那一部分：建图、定 LOD 和规范层、建这次渲染的执行状态。[doc] 是这个用途实际
  /// 渲染的文档。[source]：[_prepare] 定下来的那一份源图（不给时在这里定）
  _Prepared _plan(
    DocRenderRequest req,
    EditDocument doc, {
    required TileCache? cache,
    CanonicalSource? source,
    bool batched = false,
    CachePriority? priority,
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
      source ?? req.source.pinned(),
      canonFrame,
      k ?? 0,
      supersample,
      nodes,
      cache: cache,
      batched: batched,
      priority:
          priority ??
          (req.transient ? CachePriority.transient : (req.prefetch ? CachePriority.prefetch : CachePriority.normal)),
      transient: req.transient,
      exporting: req.purpose == DocPurpose.export,
      cancelled: req.isCancelled,
      pause: req.pause,
      // 整张图里的（不是截断点之前的）：蒙版显示、developed 截断点的调色要与出效果时逐位相同
      applyNodes: _Run.localChainOf(graph.nodes),
      tap: tap,
    )..yieldAtSteps = req.prefetch || req.yielding;
    return _Prepared(graph, tap, nodes, k, canonFrame, run);
  }

  /// 测试、字段审计用：不渲染、不碰 GPU，给出 [req] 下各个缓存条目的内容键——
  /// 每个 tile 的最终结果（`final:<tile>`）、`warp` 之后的图（`warped:<tile>`）、各个局部调整的蒙版的内容
  /// （`mask:<局部调整>:<tile>`：蒙版显示的结果按它存，出效果时它只是最终结果的键的一部分）、带纹理的组件在输出
  /// 空间的覆盖率（`covO:<局部调整>:<组件>:<tile>`，只列这个 tile 上要用的：蒙版在这里处处为 0 的局部调整不执行）、
  /// 恢复历史画面读的快照的画面（`snap:<局部调整>:<tile>`，同样只列要用的；`snapLayer:<局部调整>` 是它在这一层上
  /// 的整体内容，按区域存的条目属于它）；
  /// 规范空间的截断点只有 `final`。[tiles] 不给时是这一层的全部 tile。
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
          if (n is CoverageWarpNode && (p.tap.kind == DocTapKind.mask || !run.maskIsZeroOn(n.local, rect))) {
            out['covO:${n.local.value}:${n.component.id.value}:$id'] = run.keys.covOKey(n.component, rect);
          }
          if (n is HistoryApplyNode && run._snapshotIds.contains(n.snapshotId) && !run.maskIsZeroOn(n.local.id, rect)) {
            out['snap:${n.local.id.value}:$id'] = run.keys.snapshotKey(n.snapshotId, rect);
            out['snapLayer:${n.local.id.value}'] = run.keys.snapshotLayerKey(n.snapshotId);
          }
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

  /// 规范空间 LOD m 的整图 frame（源图金字塔的第 m 层）：`n_w × n_h` 个像素，n = ceil(边长 / 2^m)，
  /// 范围是 `[0, n_w · 2^m] × [0, n_h · 2^m]`——**一个像素正好是 2^m 个源图像素见方**，第 (i, j) 个像素 ↔ 源图的
  /// `[i · 2^m, (i + 1) · 2^m)`。边长不是 2^m 的倍数时范围比源图的 `[0, W] × [0, H]` 多出不到一个像素，最后一列 / 行
  /// 只平均落在源图内的那部分（`pyramid_down.frag`）。
  ///
  /// 以前范围取 `[0, W] × [0, H]`（像素略小于 2^m），层级由双线性缩放到这个 frame 得到。现在层级是逐级 2×2 平均
  /// （整层算和分块算要逐位相同，只能按下标取），像素的位置由此定死；frame 不跟着改的话，奇数边长的图上笔画、
  /// 蒙版与画面在远端会差到将近一个像素（阶段 6 子步骤 g）
  static RasterFrame levelFrame(SourceInfo src, int m) {
    final s = 1 << m;
    final w = math.max(1, (src.width + s - 1) ~/ s), h = math.max(1, (src.height + s - 1) ~/ s);
    return RasterFrame.covering((w * s).toDouble(), (h * s).toDouble(), w, h);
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

  /// 打分（[searchSpotHealOffset]）放进 isolate（默认）。测试里假时钟的区域（`testWidgets`）等不到真的 isolate：
  /// 关掉之后在调用的地方同步算，结果相同
  static bool spotScoreInIsolate = true;

  /// 打分用几个 worker（[spotHealScoreInIsolates]；结果与几个无关）。null = 按核数（[spotScoreWorkersFor]）
  static int? spotScoreWorkers;

  static int get _spotWorkersNow => spotScoreWorkers ?? spotScoreWorkersFor(Platform.numberOfProcessors);

  /// 性能脚本、测试：最近几次搜索各段的时间（毫秒）和尺寸
  @visibleForTesting
  static final debugSpotSearches = <Map<String, Object?>>[];

  /// 搜索 [s] 的源点用的 frame：只由笔画半径和源图尺寸决定（各用途、各 LOD 选到同一个偏移）。半径不到 8 个 C 像素
  /// 时是全尺寸；更大时按「半径缩到 8 个像素」缩小，最小到长边 640
  static RasterFrame spotSearchFrame(SourceInfo src, Stroke s) {
    final r = math.max(s.radius, 1.0);
    final scale = math.min(1.0, math.max(8 / r, 640 / math.max(src.width, src.height)));
    return RasterFrame.covering(
      src.width.toDouble(),
      src.height.toDouble(),
      math.max(1, (src.width * scale).round()),
      math.max(1, (src.height * scale).round()),
    );
  }

  /// 搜 [doc] 里 id 为 [strokeId] 的那一笔的源点时渲染的文档——这一笔下面的内容：之前的层 + 本层之前的笔画（本层
  /// 按不透明处理），不含局部调整——和那一笔。文档里没有这一笔时为 null
  static ({EditDocument below, RetouchStroke stroke})? spotSearchInput(EditDocument doc, NodeId strokeId) {
    final layers = doc.retouch.layers;
    for (var li = 0; li < layers.length; li++) {
      final layer = layers[li];
      if (layer.isPlaceholder) continue;
      for (var si = 0; si < layer.strokes.length; si++) {
        final item = layer.strokes[si];
        if (item is! RetouchStroke || item.id != strokeId) continue;
        final below = doc.copyWith(
          retouch: RetouchStack(
            layers: [
              ...layers.take(li),
              layer.copyWith(strokes: layer.strokes.take(si).toList(), opacity: 1),
            ],
          ),
          locals: const [],
        );
        return (below: below, stroke: item);
      }
    }
    return null;
  }

  /// 测试：每次搜索读回来的那一块像素、frame、那一块在 frame 里的矩形（打分之前）
  @visibleForTesting
  static void Function(Uint8List rgba, RasterFrame frame, TileRect window)? debugSpotInput;

  /// 测试、探针：搜索渲染「这一笔下面的内容」走哪条路。null = 按 [_Run.spotSearchWholeLayer] 定；true = 整层；
  /// false = 按区域
  @visibleForTesting
  static bool? debugSpotWholeLayer;

  /// [doc] 里 id 为 [strokeId] 的那一笔污点修复的源点（§3.1.8 resolveOnCommit）：在这一笔下面的 retouched 图上搜
  /// （之前的层 + 本层之前的笔画，本层按不透明处理，不含局部调整；它前面还没有源点的污点修复不在图里）。返回取样
  /// 偏移（C 像素）；找不到合适的候选、文档里没有这一笔时为 null。被取消时抛 [DocRenderCancelled]。
  ///
  /// **只渲染搜索读的那一块**（[spotHealSearchWindow]：笔画周围「搜索半径」那么大的范围），不渲染整层：规范空间
  /// 按区域算的结果与整层逐位相同（[_Run._canonRegionOf]），所以选到的源点与整层渲染、整幅打分时相同。走这个执行器的
  /// 缓存（已有修饰笔画的补丁、降噪过的底图、源图的那一块，与预览和 tile 共用），在检查点上让路 / 取消（[pause]、
  /// [isCancelled]）。
  /// 按区域要把 frame 上大部分修饰单元都画成补丁时（[_Run.spotSearchWholeLayer]）走整层那条路：每段一个整层 pass，
  /// 像素同样逐位相同。
  /// 读回之后的打分在 isolate 里（[spotScoreInIsolate]）
  Future<Vec2?> searchSpotHeal(
    EditDocument doc,
    NodeId strokeId,
    CanonicalSource source, {
    bool Function()? isCancelled,
    Future<void>? Function()? pause,
  }) async {
    final input = spotSearchInput(doc, strokeId);
    if (input == null) return null;
    final (:below, stroke: s) = input;
    final frame = spotSearchFrame(doc.source, s.stroke);
    final window = spotHealSearchWindow(frame, s.stroke);
    if (window == null) return null;
    final sw = Stopwatch()..start();
    final t0 = Timeline.now;
    final levelKey = _levelKey(source, frame.width, frame.height);
    final levelCachedBefore = cache?.contains(CacheKind.sourceLevel, levelKey);
    final patches0 = debugPatchesComputed;
    final p = await _prepare(
      cache: cache,
      DocRenderRequest(
        document: below,
        purpose: DocPurpose.historySnapshot,
        source: source,
        canonicalFrame: frame,
        isCancelled: isCancelled,
        pause: pause,
      ),
    );
    final Uint8List rgba;
    int renderMs, sourceMs = 0;
    var whole = false;
    try {
      final run = p.run..yieldingBlock = sourceBlock;
      await run.step();
      whole = debugSpotWholeLayer ?? run.spotSearchWholeLayer(window);
      final ({ui.Image image, TileRect rect}) region;
      if (whole) {
        // 那一块就是整个 frame：每段一个整层 pass（整层修饰结果照常查 / 进缓存），不一个单元一个补丁
        await run.prepareCanon(p.nodes);
        region = (image: run._canon!, rect: TileRect(0, 0, frame.width, frame.height));
        run._canon = null;
      } else {
        _ran(DocNodeKind.source);
        region = await run._canonRegionOf(run.doc, p.nodes, window);
      }
      ui.Image img = region.image;
      try {
        if (region.rect != window) {
          final cut = await cropRegion(img, region.rect, window);
          img.dispose();
          img = cut;
        }
        renderMs = sw.elapsedMilliseconds;
        sourceMs = run.debugSourceUs ~/ 1000;
        if (run.wide) {
          final narrow = await narrowImage(shaders, img);
          img.dispose();
          img = narrow;
        }
        final bd = await img.toByteData(format: ui.ImageByteFormat.rawRgba);
        rgba = bd!.buffer.asUint8List(bd.offsetInBytes, bd.lengthInBytes);
      } finally {
        img.dispose();
      }
    } finally {
      p.run.disposeAll();
    }
    final readMs = sw.elapsedMilliseconds;
    if (isCancelled?.call() ?? false) throw const DocRenderCancelled();
    final stroke = s.stroke;
    debugSpotInput?.call(rgba, frame, window);
    final scored = spotScoreInIsolate
        ? await _scoreInIsolate(rgba, frame, stroke, window, _spotWorkersNow)
        : spotHealScore(rgba: rgba, frame: frame, stroke: stroke, window: window);
    final offset = scored.offset;
    debugSpotSearches.add({
      't0Us': t0,
      't1Us': Timeline.now,
      'frameW': frame.width,
      'frameH': frame.height,
      'windowW': window.width,
      'windowH': window.height,
      'radius': double.parse(stroke.radius.toStringAsFixed(2)),
      'points': stroke.points.length,
      'strokesBelow': below.retouchStrokes.length,
      // 渲染走的是整层那条路（[_Run.spotSearchWholeLayer]），还是按区域
      'wholeLayer': whole,
      'renderMs': renderMs,
      // 渲染里源图那一层（上传、缩小、缩放）的时间；其余是计划 / 键、修饰笔画的补丁、降噪
      'sourceMs': sourceMs,
      'patchesComputed': debugPatchesComputed - patches0,
      // 源图那一层的整层：单个条目放不放得下、搜之前 / 之后在不在缓存里
      'levelFits': cache?.canHold(frame.width, frame.height),
      'levelCachedBefore': levelCachedBefore,
      'levelCachedAfter': cache?.contains(CacheKind.sourceLevel, levelKey),
      'cacheBudgetMB': cache == null ? null : cache!.budgetBytes >> 20,
      'readbackMs': readMs - renderMs,
      'scoreMs': sw.elapsedMilliseconds - readMs,
      for (final e in scored.stats.entries) 'score_${e.key}': e.value,
      'found': offset != null,
    });
    if (debugSpotSearches.length > 32) debugSpotSearches.removeAt(0);
    return offset;
  }

  /// 在别的 isolate 里打分（[spotHealScoreInIsolates]）。单独一个静态函数：调用的地方的局部变量（图、执行状态）不能
  /// 连带发给别的 isolate
  static Future<SpotHealScore> _scoreInIsolate(Uint8List rgba, RasterFrame frame, Stroke stroke, TileRect window, int workers) =>
      spotHealScoreInIsolates(rgba: rgba, frame: frame, stroke: stroke, window: window, workers: workers);

  /// [doc] 里还没有源点（pending）的污点修复笔画（v1 迁移来的、搜索回来之前存盘的）逐笔搜出来：先是当前修饰层里的
  /// （文档顺序），再是只在历史快照里的（[SpotHealEdits.pendingSpotHeals]；在那个快照那一刻的内容上搜）；后面的一笔
  /// 在前面的结果之上搜（[searchSpotHeal]）。同一笔（同一个 id）的结果写进它出现的每一处（当前修饰层和每个快照）；
  /// 别处已经有源点的直接用它。返回填上了源点的文档，和搜不到合适源点的那些笔画的 id——它们在返回的文档里仍是
  /// pending（渲染时跳过）。
  ///
  /// 渲染不调用它（没有源点的笔画在渲染图里是跳过的）：界面那一侧由 `SpotHealResolver` 一笔一笔地搜、写回文档；
  /// 导出在渲染之前调用（导出不经过界面，不能指望那一侧已经写回）；测试里要「解析之后的文档」时调用
  Future<SpotHealResolution> resolvePendingSpotHeals(
    EditDocument doc,
    CanonicalSource source, {
    bool Function()? isCancelled,
    Future<void>? Function()? pause,
  }) async {
    var out = doc;
    final notFound = <NodeId>[];
    for (final id in doc.pendingSpotHeals) {
      final known = out.spotHealOffsetOf(id);
      if (known != null) {
        out = out.withSpotHealOffset(id, known);
        continue;
      }
      final target = out.spotHealSearchDocument(id);
      if (target == null) continue;
      final offset = await searchSpotHeal(target, id, source, isCancelled: isCancelled, pause: pause);
      if (offset == null) {
        notFound.add(id);
        continue;
      }
      out = out.withSpotHealOffset(id, offset);
    }
    return SpotHealResolution(out, notFound);
  }
}

/// [DocRenderExecutor.resolvePendingSpotHeals] 的结果
class SpotHealResolution {
  /// 搜到源点的笔画都填上了；搜不到的仍是 pending
  final EditDocument document;

  /// 搜不到合适源点的笔画
  final List<NodeId> notFound;

  const SpotHealResolution(this.document, this.notFound);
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

  /// 命中的组件覆盖率（输出空间，按 `CoverageWarp` 节点）
  final covO = <CoverageWarpNode, ui.Image>{};

  void dispose() {
    warped?.dispose();
    warped = null;
    for (final img in covO.values) {
      img.dispose();
    }
    covO.clear();
  }
}

/// 恢复历史画面：一个快照的子文档的图里与哪一次渲染无关的部分——截到局部调整之后的节点、其中局部调整的效果
/// 节点、要用的 shader、降噪和调色的节点、有没有带颜色门的画笔组件、它里面的恢复历史画面引用的快照
final class _SnapshotGraph {
  final List<DocNode> nodes;
  final List<DocNode> applyNodes;
  final Set<ShaderId> shaders;
  final DocDenoiseNode? denoise;
  final DocDevelopNode? develop;
  final bool gated;
  final Set<NodeId> snapshotIds;

  _SnapshotGraph._(this.nodes, this.applyNodes, this.shaders, this.denoise, this.develop, this.gated, this.snapshotIds);

  factory _SnapshotGraph.of(EditDocument sub) {
    final graph = DocGraphBuilder.build(sub);
    final nodes = graph.nodesFor(DocTap.localsApplied);
    return _SnapshotGraph._(
      nodes,
      _Run.localChainOf(graph.nodes),
      graph.shadersFor(DocTap.localsApplied),
      nodes.sublist(0, _Run._retouchPrefix(nodes)).whereType<DocDenoiseNode>().firstOrNull,
      nodes.whereType<DocDevelopNode>().firstOrNull,
      _Run._gatedIn(nodes),
      {
        for (final n in nodes)
          if (n is HistoryApplyNode) n.snapshotId,
      },
    );
  }

  /// 快照的调色用了 LUT 文件（它的装载序号进键）
  bool get usesLut {
    final p = develop?.params;
    return p != null && (p.lutNameA.isNotEmpty || p.lutNameB.isNotEmpty);
  }
}

/// 一笔的参照色（自动蒙版；`strokeRefColors`），按参照色的键（`TileKeyer.refKey`）记在笔画对象上：最近的几份
abstract final class _StrokeRefs {
  static const _kEach = 4;
  static final _memo = Expando<List<(int, Uint8List)>>('autoMaskRefs');

  static Uint8List? find(Stroke s, int key) {
    for (final (k, refs) in _memo[s] ?? const <(int, Uint8List)>[]) {
      if (k == key) return refs;
    }
    return null;
  }

  static void put(Stroke s, int key, Uint8List refs) {
    final m = _memo[s] ??= [];
    if (m.length == _kEach) m.removeAt(0);
    m.add((key, refs));
  }
}

/// 记在文档（或它的修饰层）对象上的派生结果（它们不可变）：键的计算器记在文档上，修饰层的计划记在修饰层上。
/// 只由那个对象和取它时给的那一组值决定，不带任何一次渲染的状态。
///
/// 只有最近用过的几个对象的留着（历史里的每一份文档都活着，都留的话各带一份按矩形记的表）；每个对象留最近的几组
final class _DocDerived {
  static final _memo = Expando<_DocDerived>('docDerived');
  static final _recent = <_DocDerived>[];
  static const _kDocs = 12, _kEach = 12;

  static _DocDerived of(Object owner) {
    final d = _memo[owner] ??= _DocDerived();
    if (_recent.isEmpty || !identical(_recent.last, d)) {
      _recent
        ..remove(d)
        ..add(d);
      if (_recent.length > _kDocs) _recent.removeAt(0)._clear();
    }
    return d;
  }

  final _plans = <Object, RetouchPlan>{};
  final _keyers = <Object, TileKeyer>{};
  final _graphs = <Object, _SnapshotGraph>{};

  void _clear() {
    _plans.clear();
    _keyers.clear();
    _graphs.clear();
  }

  static T? _take<T>(Map<Object, T> m, Object sig) {
    final hit = m.remove(sig);
    if (hit != null) m[sig] = hit;
    return hit;
  }

  static void _put<T>(Map<Object, T> m, Object sig, T v) {
    m[sig] = v;
    if (m.length > _kEach) m.remove(m.keys.first);
  }

  RetouchPlan plan(Object sig, RetouchPlan Function() build) {
    final hit = _take(_plans, sig);
    if (hit != null) {
      DocRenderExecutor.debugPlanMemoHits++;
      assert(_samePlan(hit, build()), '记在文档上的修饰层计划与现建的不同（$sig）');
      return hit;
    }
    final v = build();
    _put(_plans, sig, v);
    return v;
  }

  /// 快照的子文档的图（[_SnapshotGraph]）。[sig]：文档之外决定它的东西
  _SnapshotGraph snapshotGraph(Object sig, _SnapshotGraph Function() build) {
    final hit = _take(_graphs, sig);
    if (hit != null) return hit;
    final v = build();
    _put(_graphs, sig, v);
    return v;
  }

  /// 记着的键的计算器；没有记着时为 null（不建）
  TileKeyer? peekKeyer(Object sig) => _take(_keyers, sig);

  TileKeyer keyer(Object sig, TileKeyer Function() build) {
    final hit = _take(_keyers, sig);
    if (hit != null) {
      DocRenderExecutor.debugKeyerMemoHits++;
      assert(_sameKeyer(hit, build()), '记在文档上的键的计算器与现建的不同（$sig）');
      return hit;
    }
    final v = build();
    _put(_keyers, sig, v);
    return v;
  }

  static bool _samePlan(RetouchPlan? a, RetouchPlan? b) {
    if (a == null || b == null) return a == null && b == null;
    if (a.frame != b.frame || a.baseKey != b.baseKey || a.units.length != b.units.length) return false;
    for (var i = 0; i < a.units.length; i++) {
      final x = a.units[i], y = b.units[i];
      if (x.key != y.key || x.membraneKey != y.membraneKey || x.rect != y.rect || !identical(x.stroke, y.stroke)) {
        return false;
      }
    }
    return true;
  }

  static bool _sameKeyer(TileKeyer a, TileKeyer b) {
    if (a.sourceKey != b.sourceKey ||
        a.canonFrame != b.canonFrame ||
        a.geometryKey != b.geometryKey ||
        a.outputLod != b.outputLod ||
        a.supersample != b.supersample ||
        a.baseKey != b.baseKey ||
        a.outputLayer != b.outputLayer ||
        a.covBounds != b.covBounds ||
        a.covFrame != b.covFrame ||
        a.lutSerialA != b.lutSerialA ||
        a.lutSerialB != b.lutSerialB ||
        a.salt != b.salt ||
        a.developDithers != b.developDithers ||
        a.refineGrid != b.refineGrid ||
        a.nodes.length != b.nodes.length ||
        a.snapshotKeyers.length != b.snapshotKeyers.length ||
        !_samePlan(a.plan, b.plan)) {
      return false;
    }
    final ra = a.refLevel, rb = b.refLevel;
    if (ra == null || rb == null ? !identical(ra, rb) : !_sameKeyer(ra, rb)) return false;
    for (final e in a.snapshotKeyers.entries) {
      final other = b.snapshotKeyers[e.key];
      if (other == null || !_sameKeyer(e.value, other)) return false;
    }
    for (var i = 0; i < a.nodes.length; i++) {
      if (a.nodes[i].runtimeType != b.nodes[i].runtimeType) return false;
    }
    return true;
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

  /// 这次请求定下来的那一份源图（[CanonicalSource.pinned]）：它的 `pixels` 与这里的 [pixels] 是同一个答案，
  /// 从它推出的键（[sourceKey]、源图各层的键）、交给子请求的源图都跟着一致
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

  /// 检查点上的让路（`DocRenderRequest.pause`）
  final Future<void>? Function()? pause;

  /// 每个检查点让出一次事件循环（预加载的请求，见 [step]）
  bool yieldAtSteps = false;

  /// 中间结果（`warp` 之后的图、蒙版、画笔覆盖率的区域）要不要放进缓存。预加载视口外的 tile 时不放
  /// （`DocRenderExecutor.prefetchTiles`）：只留最终的 tile（1 MB；连中间结果是它的五六倍，一圈 tile 就把看过的
  /// 内容挤出缓存了）。平移过去直接显示；之后在那里改参数时中间结果照常现算
  bool get storeIntermediates => (_outer ?? this)._storeIntermediates;
  set storeIntermediates(bool v) => _storeIntermediates = v;
  bool _storeIntermediates = true;

  /// 这次渲染光栅化出来的画笔覆盖率区域要不要放进缓存（[storeIntermediates] 关着时本来就不放）。
  /// `DocRenderExecutor.prewarmIntermediates` 关掉它
  bool get storeCoverage => (_outer ?? this)._storeCoverage;
  set storeCoverage(bool v) => _storeCoverage = v;
  bool _storeCoverage = true;

  /// 这次渲染是预先备料（`DocRenderExecutor.prewarmIntermediates`）：往缓存里放、从缓存里取都按客人的规矩
  /// （`TileCache.put` / `get` 的 `guest`）
  bool get guest => (_outer ?? this)._guest;
  set guest(bool v) => _guest = v;
  bool _guest = false;

  /// 光栅化出来的画笔覆盖率等 GPU 做完才放进缓存（`DocRenderExecutor.prewarmCoverage`：落笔之前的备料）。
  /// Impeller 上 pass 返回时命令只是提交了；实时会话按「缓存里有没有」判断备没备好，不等的话「备好」成立的那一刻
  /// 几百笔的光栅化还在 GPU 上，落笔的第一帧排在它后面（手机 N = 1000 适应窗口量到过 84.6 ms）。等的是备料自己，
  /// 没有人在等它。
  ///
  /// **只在这一次自己画了不少笔（[kSettleMinStrokes]）时等**。等一次是一次读回，一帧上下、GPU 上还有别的活时更久；
  /// 连着画时每一笔之后的备料只补画那一笔，每次都等的话下一笔落下之前它做不完（手机上间隔 150 ms 连着画：落笔时
  /// 备好的笔 10 笔里 3 笔 → 0 笔）。按「GPU 上积压多不多」定也不行：刚松手时晋升、补齐的活本来就积着
  bool get settleStored => (_outer ?? this)._settleStored;
  set settleStored(bool v) => _settleStored = v;
  bool _settleStored = false;

  /// [settleStored]：上一次等过之后这个执行状态光栅化了多少笔；达到这么多才等
  int _drawnSinceSettle = 0;
  static const int kSettleMinStrokes = 32;

  /// [_patched]：差的笔画（旧的、新的都算）不超过这么多才用；每次能少画的超过这么多才另存垫在下面的那一块
  static const int kPatchStrokes = 4;

  /// 输出空间的 pass 不等提交（`rasterizePass` 的 `deferred`）：实时会话每帧执行节点用的那个执行状态
  /// （[LiveSession]）。这样的执行状态不往缓存里放东西（[storeIntermediates] 关着）
  bool get deferPasses => (_outer ?? this)._deferPasses;
  set deferPasses(bool v) => _deferPasses = v;
  bool _deferPasses = false;

  /// 整张渲染图里局部调整的效果节点（`LocalApply`、`HistoryApply`），按顺序。一个节点的下标是它量化时抖动的盐；
  /// 调色和它们这一串里最后一个 pass 不抖动（`dither.dart`）
  final List<DocNode> applyNodes;

  static List<DocNode> localChainOf(List<DocNode> nodes) => [
    for (final n in nodes)
      if (n is LocalApplyNode || n is HistoryApplyNode) n,
  ];

  /// 实时会话每帧执行节点用的执行状态：这一笔画进去的局部调整。它的蒙版每帧在变，这份文档里的不是它现在的
  NodeId? liveLocal;

  /// 实时会话每帧执行节点用的执行状态：恢复历史画面要的快照的画面由会话从它拿着的检查点里裁（[need]：输出层里
  /// 要的范围；图归调用方）
  Future<ui.Image> Function(HistoryApplyNode n, TileRect need)? liveSnapshot;

  /// 恢复历史画面：这个执行状态算的是哪个快照的子文档（在 [_outer] 那次渲染里）；一次渲染自己的执行状态为 null
  final NodeId? snapshotOf;

  /// 这次渲染最外层的执行状态；自己就是时为 null。子执行状态与它是同一次请求：源图、规范层、输出层、缓存、档、
  /// 取消、让路都是它的，检查点也在它那里（[step]）
  final _Run? _outer;

  /// 这次渲染是导出（[DocPurpose.export]）：用到的 LUT 装不上时报错，别的用途当没有
  final bool _exporting;

  /// 各个快照的子执行状态（按快照 id；嵌套的也记在最外层上，一个快照只建一个）。要算快照的画面时才建（[subRun]）
  final _subs = <NodeId, _Run>{};

  /// 各个快照的子文档的图（按快照 id；记在最外层上）
  final _subGraphs = <NodeId, _SnapshotGraph>{};

  /// [DocRenderExecutor.debugSubRunsTrace]：准备子执行状态用的（同步的、全部的）微秒；这次请求读过快照的画面
  (int, int)? _subPrepUs;
  bool _snapUsed = false;

  /// [DocRenderExecutor.debugSubRunsTrace]：为快照算键同步用的微秒（[_timedForSnapshots]，记在最外层上）
  int _subKeysUs = 0;
  bool _timingSubKeys = false;

  /// 把 [body]（为快照算键的一段）用的时间记进 [_subKeysUs]；套在里面的不另记。只在钩子装着时调
  T _timedForSnapshots<T>(T Function() body) {
    final root = _outer ?? this;
    if (root._timingSubKeys) return body();
    root._timingSubKeys = true;
    final t0 = Timeline.now;
    try {
      return body();
    } finally {
      root._subKeysUs += Timeline.now - t0;
      root._timingSubKeys = false;
    }
  }

  /// [nodes] 是这份文档的图在哪个截断点之前的节点（不给时 [keys] 不与别的渲染共用）
  final DocTap? tap;

  /// 调色的输出量化时带不带抖动：后面有局部调整时带
  bool get developDithers => debugDitherLastPass || applyNodes.isNotEmpty;

  /// 第 [index] 个局部调整的输出量化时带不带抖动：后面还有局部调整时带
  bool applyDithers(int index) => debugDitherLastPass || index != applyNodes.length - 1;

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
    this.transient = false,
    this.cancelled,
    this.pause,
    this.applyNodes = const [],
    this.tap,
    this.snapshotOf,
    bool exporting = false,
    _Run? outer,
  }) : pixels = source.pixels,
       _exporting = exporting,
       _outer = outer {
    pixels?.retain();
    DocRenderExecutor.debugLiveRuns++;
  }

  bool _disposed = false;

  /// 归一个实时会话留着（[heldBySession]）
  bool _held = false;

  /// 这个执行状态由一个实时会话留到它结束：不再算「还没有结束的渲染」（`DocRenderExecutor.debugLiveRuns`）——
  /// 备好了等落笔的会话可以留很久，它不是一次在进行的渲染
  void heldBySession() {
    if (_disposed || _held) return;
    _held = true;
    DocRenderExecutor.debugLiveRuns--;
    for (final s in _subs.values) {
      s.heldBySession();
    }
  }

  /// 拖滑块途中的渲染（`DocRenderRequest.transient`）
  final bool transient;

  /// 源图全尺寸的像素（[CanonicalSource.pixels]）：这次渲染期间留着它（换源图时旧的像素等用着它的渲染结束才释放）
  final SourcePixels? pixels;
  bool _pixelsReleased = false;

  /// 检查点（最终结果、`warp` 之后、蒙版、整层的修饰结果、覆盖率、降噪后的底图、源图的规范层）经过缓存
  bool get checkpoints => cache != null && !batched;

  /// 修饰层的补丁、修复的膜经过缓存（按 [RetouchUnit.key]）
  bool get patchCache => cache != null;

  void checkCancelled() {
    if (cancelled?.call() ?? false) throw const DocRenderCancelled();
  }

  /// 检查点（节点之间、tile 之间、块之间）：取消了就抛；有优先级更高的渲染在进行时在这里等它们结束
  /// （`DocRenderRequest.pause`），醒来再查一次取消
  Future<void> step() async {
    final outer = _outer;
    if (outer != null) {
      DocRenderExecutor.debugStepTrace?.call(Timeline.now, 'sub', snapshotOf?.value);
      return outer.step();
    }
    DocRenderExecutor.debugStepTrace?.call(Timeline.now, 'step', null);
    // 预加载：每个检查点让出一次事件循环（不只是微任务）——等着的输入、帧、可见的渲染的回调先走，再看自己是不是
    // 已经过时。不让的话，从一个 pass 返回到提交下一个 pass 之间的准备工作（规划、算键、录笔画）接连占着界面线程，
    // 这时平移回看过的地方，本来 20 ms 能补上的 tile 要多等一两帧
    if (yieldAtSteps) await Future<void>.delayed(Duration.zero);
    final delay = DocRenderExecutor.debugStepDelay;
    if (delay != null) await delay();
    checkCancelled();
    final wait = pause?.call();
    if (wait != null) {
      final t0 = _pauseClock.elapsedMicroseconds;
      await wait;
      pausedUs += _pauseClock.elapsedMicroseconds - t0;
      checkCancelled();
    }
  }

  /// 在检查点上给更高优先级的渲染让路一共等了多久（微秒）：量「画一个 tile 要多久」时扣掉
  int pausedUs = 0;
  final _pauseClock = Stopwatch()..start();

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
    final hit = cache!.get(kind, key, keep: priority, guest: guest);
    if (hit != null && _canonKinds.contains(kind)) _canonUsed.add((kind, key));
    return hit;
  }

  /// 渲染结束时：把规范空间里用过的条目记成这次算出来的 `warp` 结果的来源
  void linkStored() {
    if (cache == null || _canonDerived.isEmpty || _canonUsed.isEmpty) return;
    cache!.link(_canonDerived, _canonUsed.toList(growable: false));
    _canonDerived.clear();
  }

  /// 最终结果 [key] 的来源：同一个矩形的 `warp` 结果、各个带纹理的组件在输出空间的覆盖率、恢复历史画面读的
  /// 快照的画面（[_snapRead]）
  void linkOutput(CacheKind kind, int key, List<DocNode> nodes, DocTap tap, TileRect tile, TileRect layer) {
    final rect = withHalo(nodes, tile, layer);
    cache!.link(
      [(kind, key)],
      [
        // 蒙版显示不读图像的 warp 结果（除非有明亮度范围；那时它也不是这个条目的直接来源）
        if (kind == CacheKind.finalTile && nodes.any((n) => n is GeometryWarpNode))
          (CacheKind.warped, keys.warpedKey(rect)),
        ...coverageKeysOn(nodes, tap, rect),
        ..._snapRead,
      ],
    );
    _snapRead.clear();
  }

  // ── 局部调整在一个矩形上要不要算（6i：覆盖率处处为 0 的不算）──

  final _zeroMemo = <(NodeId, TileRect), bool>{};

  /// 局部调整 [local] 的蒙版在输出矩形 [rect] 上是不是处处为 0：是的话这个矩形上它的节点全部不执行（组件的
  /// 覆盖率不光栅化、不 warp，`local_apply` 不跑）。
  ///
  /// **只许保守**：答 true 时 shader 在这个矩形的每个像素上折叠出来的必须恰好是 0——`local_apply` 对覆盖率为 0 的
  /// 像素原样输出输入，所以跳过这个 pass 与跑它逐位相同，按 tile 渲染（跳过）与整层渲染（那里通常跳不过）也就相同。
  /// 判断：折叠从 0 开始，相减、相交不会把 0 变成非 0，所以只要每个「相加」的组件在这里处处为 0，且不反相——
  /// - 画笔：没有笔画的外包碰到这个矩形读的覆盖率区域（那里的覆盖率恰好是 0，6g；warp 只读那一块）；
  /// - 线性 / 径向渐变：[MaskFoldItem.isZeroOn]（留了余量）；
  /// - 栅格、明亮度范围：不判断（算作不为 0）
  bool maskIsZeroOn(NodeId local, TileRect rect) => _zeroMemo[(local, rect)] ??= () {
    final n = keys.composeOf(local);
    if (n.local.invert) return false;
    final s = lodScale;
    final l0 = ui.Rect.fromLTRB(rect.left * s, rect.top * s, rect.right * s, rect.bottom * s);
    for (final c in n.components) {
      if (c.op != MaskOp.add || c.opacity <= 0) continue;
      switch (c) {
        case BrushComponent():
          if (keys.brushTouches(c, rect)) return false;
        case LinearGradientComponent() || RadialGradientComponent():
          if (!MaskFoldItem.gradient(c, chain).isZeroOn(l0)) return false;
        default:
          return false;
      }
    }
    return true;
  }();

  /// 这次渲染在 [rect] 上要用的组件覆盖率（输出空间）的键：蒙版显示时只有那一个局部调整的，出效果时去掉处处为 0
  /// 的局部调整的
  List<(CacheKind, int)> coverageKeysOn(List<DocNode> nodes, DocTap tap, TileRect rect) {
    final maskTap = tap.kind == DocTapKind.mask ? tap.local : null;
    return [
      for (final n in nodes)
        if (n is CoverageWarpNode &&
            (maskTap == null ? !maskIsZeroOn(n.local, rect) : n.local == maskTap))
          (CacheKind.mask, keys.covOKey(n.component, rect)),
    ];
  }

  /// 放进缓存（[image] 归缓存）。[at]：输出层（LOD [k]）里的矩形，tile 类的条目给（淘汰时按离视口的远近）
  void store(CacheKind kind, int key, ui.Image image, {TileRect? at, CachePriority? priority}) {
    if (_canonKinds.contains(kind)) _canonUsed.add((kind, key));
    if (kind == CacheKind.warped || kind == CacheKind.retouched) _canonDerived.add((kind, key));
    if (_subKeepsOut(kind, key, image)) return;
    cache!.put(kind, key, image, priority: _tier(priority ?? this.priority), at: _atL0(at), guest: guest);
  }

  /// 按区域放进缓存（[image] 归缓存，见 `TileCache.putRegion`）
  void storeRegion(CacheKind kind, int key, int layerKey, TileRect rect, ui.Image image) {
    if (_subKeepsOut(kind, key, image)) return;
    cache!.putRegion(
      kind,
      key,
      layerKey,
      rect,
      image,
      priority: _tier(CachePriority.normal),
      guest: guest,
      forSnapshot: _outer != null,
    );
  }

  /// 输出层（LOD [k]）里的矩形 [at] 在输出 L0 像素里的位置
  ui.Rect? _atL0(TileRect? at) {
    if (at == null) return null;
    final s = lodScale;
    return ui.Rect.fromLTRB(at.left * s, at.top * s, at.right * s, at.bottom * s);
  }

  /// 放进缓存的档。子执行状态（恢复历史画面的快照子图）新放的中间结果在正式的渲染里按 [CachePriority.bulk]：
  /// 要留的是快照的画面那一层，子图的中间结果只在那一层不在缓存里时才用得上。拖动途中的照旧
  CachePriority _tier(CachePriority p) => _outer != null && p == CachePriority.normal ? CachePriority.bulk : p;

  /// 子执行状态不放这个条目（放掉 [image]，返回 true）：预加载时什么都不放（最外层在预加载里仍然存源图的
  /// 区域、降噪块、补丁、膜，不存 `warp` 之后的图、蒙版、覆盖率）；缓存里已经有同一个键（与当前文档共用的条目）——
  /// 只记为刚用过，不改它的档，也不改覆盖率区域记在哪个组件下
  bool _subKeepsOut(CacheKind kind, int key, ui.Image image) {
    if (_outer == null) return false;
    final shared = cache!.contains(kind, key);
    if (storeIntermediates && !shared) return false;
    if (shared) cache!.touch(kind, key);
    image.dispose();
    return true;
  }

  // ── 键 ──

  late final List<DocNode> _prefixNodes = nodes.sublist(0, _retouchPrefix(nodes));
  late final DocDenoiseNode? _denoiseNode = _prefixNodes.whereType<DocDenoiseNode>().firstOrNull;

  /// 底图（源图在规范层上的像素，或它降噪之后）的键
  late final int baseKey = TileKeyer.baseKeyOf(sourceKey, canonFrame, _denoiseNode, denoiseMode: denoiseMode);

  /// 这次渲染的规范层的内容由什么决定（[DocRenderExecutor.sourceKeyFor]）
  late final int sourceKey = DocRenderExecutor.sourceKeyFor(source, canonFrame.width, canonFrame.height);

  /// 规范层是源图金字塔的第几层（[canonFrame] 正好是某一层的 frame 时），否则 null
  late final int? _canonLevel = _levelOf(canonFrame);

  int? _levelOf(RasterFrame frame) {
    for (var m = 0; m <= 16; m++) {
      final f = DocRenderExecutor.levelFrame(doc.source, m);
      if (f.width == frame.width && f.height == frame.height) {
        return f.extent == frame.extent ? m : null;
      }
      if (f.width < frame.width && f.height < frame.height) break;
    }
    return null;
  }

  /// 源图的全尺寸在手里：内存里的像素，或者 [CanonicalSource.image] 本来就是全尺寸
  bool get _hasFullSource {
    if (pixels != null) return true;
    final img = source.imageRect;
    return img != null && img.width == doc.source.width && img.height == doc.source.height;
  }

  /// 规范层、warp、调色、局部调整的图都是宽图（[isWide]）；收成 8 位之后（[_RectRun.narrow]）与普通照片一样
  bool get wide => source.wide;

  /// 降噪的做法（进底图的键，[TileKeyer.baseKeyOf]）：
  /// - 1：规范层比全尺寸粗时，在**全尺寸**上降噪、再逐级 2×2 缩小到这一层（[_denoisedFromFull]）。预览、
  ///   缩小的超清与导出看到的是同一次降噪的结果，只差缩小；参数不变时全尺寸降噪对每块区域只算一次，留在缓存里。
  /// - 0：在这一层上直接降噪（参数按层换算，§3.5.10）。拖滑块途中的渲染用它（快）；规范层就是全尺寸、不是金字塔
  ///   的某一层（规范空间的截断点）、手里没有全尺寸的源图时也是它。
  ///
  /// 为什么要有 1：明度降噪是双边滤波（非线性），低反差的纹理（河面的波纹）在全尺寸和粗的层上是否被抹平，取决于
  /// 它的反差和那一层噪声的相对大小；盒式缩小把噪声降下来而波纹不变，所以「先降噪再缩小」和「先缩小再降噪」
  /// 对这类内容不相等，调参数只能在不同内容之间取舍（6e 的结果）。
  ///
  /// 只由请求决定（是不是拖动途中、哪一层、有没有全尺寸），不看缓存里有什么：带缓存的渲染与冷渲染逐位相同
  late final int denoiseMode = _denoiseModeOn(_canonLevel);

  /// 规范层是源图金字塔的第 [level] 层时降噪的做法
  int _denoiseModeOn(int? level) =>
      DocRenderExecutor.debugDenoiseFromFull && !transient && (level ?? 0) >= 1 && _hasFullSource ? 1 : 0;

  /// 请求里影响像素、又不在文档里的那几样（[DocRenderRequest] 的说明）在这次渲染里的取值：源图在规范层上的内容
  /// 由什么决定、手里有没有全尺寸、降噪的做法、是不是拖动途中、输出 LOD、调试开关。两次渲染的这一项相同，它们与
  /// 文档无关的差别就只剩文档本身。实时会话用它核对「晋升用的请求属性 = 开会话时的」（[LiveSession.commit]）：
  /// 会话的像素出自开会话时建的执行状态，松手时另建的那一个只用来算键，两者的这一项不同就不能把像素放到那些键下面
  late final ({int sourceKey, bool fullSource, int denoiseMode, bool transient, int k, int salt}) pixelProps = (
    sourceKey: sourceKey,
    fullSource: _hasFullSource,
    denoiseMode: denoiseMode,
    transient: transient,
    k: k,
    salt: DocRenderExecutor._debugSalt,
  );

  /// 这份文档的修饰层在规范 frame 上的计划（没有修饰段时为 null）。整层渲染和按区域渲染共用：补丁、膜的键，
  /// 规范层内容的键，层不透明度 < 1 时混合作用的矩形
  late final RetouchPlan? plan = _prefixNodes.any((n) => n is RetouchSegmentNode) ? _planFor(doc, _prefixNodes) : null;

  /// 键的计算器。它按矩形记着算过的键、输入区域和与矩形相交的笔画；同一份文档在同一个截断点、层、底图上的渲染
  /// 共用一个（[_DocDerived]）：平移时每个视口事件、一次修改引出的几次渲染不各算一遍
  late final TileKeyer keys = () {
    final lutA = _devAssets?.lutSerialA ?? 0, lutB = _devAssets?.lutSerialB ?? 0;
    final salt = DocRenderExecutor._debugSalt;
    TileKeyer build() {
      final frame = canonFrame, bounds = _covBounds;
      return TileKeyer(
        sourceKey: sourceKey,
        canonFrame: frame,
        chain: chain,
        geometryKey: TileKeyer.geometryKeyOf(doc),
        outputLod: k,
        supersample: supersample,
        nodes: nodes,
        plan: plan,
        baseKey: baseKey,
        outputLayer: _outputLayer,
        covBounds: bounds,
        covFrame: _covFrame,
        // 不带着这次渲染的执行状态：这个计算器留得比它久
        strokesIn: (c, abs) => _strokesOn(frame, c, abs ?? bounds),
        lutSerialA: lutA,
        lutSerialB: lutB,
        salt: salt,
        developDithers: developDithers,
        refineGrid: edgeRefineGridFor(_canonLevel ?? 0),
        refLevel: _gated ? _refKeyer : null,
        snapshotKeyers: {
          for (final id in _snapshotIds)
            id: DocRenderExecutor.debugSubRunsTrace == null ? _subKeys(id) : _timedForSnapshots(() => _subKeys(id)),
        },
      );
    }

    final t = tap;
    if (t == null || !DocRenderExecutor.debugDocMemo) return build();
    // 文档之外决定这个计算器的东西都在这里：截断点、规范层、输出层、底图（源图身份、降噪的做法）、LUT 的装载
    // 序号、影响像素的调试开关、节点数（边缘感知开着时图里多出节点）、修饰补丁切块的门槛、参照色取的那一层的底图
    return _DocDerived.of(doc).keyer(
      _keyerSig(
        t,
        baseKey: baseKey,
        lutA: lutA,
        lutB: lutB,
        developDithers: developDithers,
        nodeCount: nodes.length,
        subsKey: _subsKey,
        refSig: _gated ? _refSig(_denoiseNode) : null,
      ),
      build,
    );
  }();

  /// [_DocDerived.keyer] 的签名。子执行状态的规范层、输出层、源图、降噪的做法都是最外层的，所以它的签名在
  /// 最外层或任何一个子执行状态上算都一样（[_subKeys]）
  Object _keyerSig(
    DocTap t, {
    required int baseKey,
    required int lutA,
    required int lutB,
    required bool developDithers,
    required int nodeCount,
    required int subsKey,
    required int? refSig,
  }) => (
    t,
    canonFrame,
    k,
    supersample,
    sourceKey,
    baseKey,
    denoiseMode,
    lutA,
    lutB,
    DocRenderExecutor._debugSalt,
    developDithers,
    _canonLevel,
    nodeCount,
    retouchPieceLimits,
    subsKey,
    refSig,
  );

  // ── 恢复历史画面：快照的子执行状态 ──

  /// 这次渲染执行、算键时会碰到的快照（[nodes] 里的 `HistoryApply`）。截断点在局部调整之前（调色之后的图、
  /// 蒙版显示）时不碰
  late final Set<NodeId> _snapshotIds = () {
    final t = tap?.kind;
    if (t != null && t != DocTapKind.localsApplied && t != DocTapKind.full) return const <NodeId>{};
    return {
      for (final n in nodes)
        if (n is HistoryApplyNode) n.snapshotId,
    };
  }();

  /// 文档之外决定各个子执行状态的键的东西（它们的 LUT 装载序号、节点数、参照色取的那一层的底图，连同嵌套的）
  late final int _subsKey = DocRenderExecutor.debugSubRunsTrace == null
      ? _subsKeyOf(_snapshotIds)
      : _timedForSnapshots(() => _subsKeyOf(_snapshotIds));

  int _subsKeyOf(Set<NodeId> ids) {
    if (ids.isEmpty) return 0;
    final root = _outer ?? this;
    return contentKey([
      for (final id in ids)
        () {
          final g = _subGraph(id);
          // 调色用了 LUT 文件的快照，子执行状态在渲染开始前就建好、装好了；别的快照序号是 0
          final assets = root._subs[id]?._devAssets;
          return [
            id.value,
            assets?.lutSerialA ?? 0,
            assets?.lutSerialB ?? 0,
            g.nodes.length,
            g.gated ? _refSig(g.denoise) : 0,
            _subsKeyOf(g.snapshotIds),
          ];
        }(),
    ]);
  }

  /// 这个执行状态只用来算键：调色用的纹理不装，LUT 的装载序号照 [from] 的（同一份调色、同一批快照；连同它建好
  /// 的子执行状态的）
  void adoptLutSerials(_Run from) {
    _DevelopAssets like(_DevelopAssets? a) =>
        _DevelopAssets(null, 0, null, 0, null, lutSerialA: a?.lutSerialA ?? 0, lutSerialB: a?.lutSerialB ?? 0);
    _devAssets = like(from._devAssets);
    for (final e in from._subs.entries) {
      final a = e.value._devAssets;
      if (a != null && (a.lutSerialA != 0 || a.lutSerialB != 0)) subRun(e.key)._devAssets = like(a);
    }
  }

  /// 快照 [id] 的子文档（`snapshotDocumentWithLocals`，在最外层渲染的那份文档上取）
  EditDocument _subDoc(NodeId id) =>
      (_outer ?? this).doc.snapshotDocumentWithLocals(id) ?? (throw StateError('快照 ${id.value} 不能渲染'));

  /// 快照 [id] 的子文档的图。记在子文档对象上：同一个快照在各次渲染里只建一次
  _SnapshotGraph _subGraph(NodeId id) => (_outer ?? this)._subGraphs[id] ??= () {
    final sub = _subDoc(id);
    if (!DocRenderExecutor.debugDocMemo) return _SnapshotGraph.of(sub);
    return _DocDerived.of(sub).snapshotGraph(DocGraphBuilder.structureSig, () => _SnapshotGraph.of(sub));
  }();

  /// 快照 [id] 的子执行状态：它的子文档的图截到局部调整之后，别的都与这次渲染相同。要算快照的画面时才建；
  /// 记在最外层上，这次渲染里一个快照只建一个
  _Run subRun(NodeId id) {
    final root = _outer ?? this;
    final hit = root._subs[id];
    if (hit != null) return hit;
    assert(!root._disposed, '最外层的执行状态已经释放，不能再建快照的子执行状态');
    final g = _subGraph(id);
    ex.debugSnapshotRuns++;
    final sub = root._subs[id] = _Run(
      ex,
      _subDoc(id),
      root.chain,
      root.source,
      root.canonFrame,
      root.k,
      root.supersample,
      g.nodes,
      cache: root.cache,
      batched: root.batched,
      priority: root.priority,
      transient: root.transient,
      cancelled: root.cancelled,
      pause: root.pause,
      applyNodes: g.applyNodes,
      tap: DocTap.localsApplied,
      snapshotOf: id,
      outer: root,
    );
    if (root._held) sub.heldBySession();
    return sub;
  }

  /// 快照 [id] 的子执行状态的键的计算器。子执行状态建了就是它的；没建时取记在子文档上的那一个（算键不必建
  /// 子执行状态），没有记着才建
  TileKeyer _subKeys(NodeId id) {
    final root = _outer ?? this;
    final built = root._subs[id];
    if (built != null || !DocRenderExecutor.debugDocMemo) return (built ?? subRun(id)).keys;
    final g = _subGraph(id);
    final hit = _DocDerived.of(_subDoc(id)).peekKeyer(
      _keyerSig(
        DocTap.localsApplied,
        baseKey: TileKeyer.baseKeyOf(sourceKey, canonFrame, g.denoise, denoiseMode: denoiseMode),
        lutA: 0,
        lutB: 0,
        developDithers: debugDitherLastPass || g.applyNodes.isNotEmpty,
        nodeCount: g.nodes.length,
        subsKey: _subsKeyOf(g.snapshotIds),
        refSig: g.gated ? _refSig(g.denoise) : null,
      ),
    );
    return hit ?? subRun(id).keys;
  }

  /// 这次渲染会碰到的快照的子文档的图（连同嵌套的），按快照 id。在最外层上调
  Map<NodeId, _SnapshotGraph> snapshotGraphs() {
    assert(_outer == null);
    final seen = <NodeId>{};
    void walk(Set<NodeId> ids) {
      for (final id in ids) {
        if (seen.add(id)) walk(_subGraph(id).snapshotIds);
      }
    }

    walk(_snapshotIds);
    return _subGraphs;
  }

  /// 这个子执行状态在输出矩形 [rect] 上的结果（快照的画面在那里的内容），与整层渲染在那里的像素逐位相同。
  /// 与按 tile 渲染一个矩形是同一条路，用完就放掉只属于这个矩形的中间结果
  Future<ui.Image> renderOwnRect(TileRect rect) async {
    assert(_outer != null);
    ex.debugSnapshotRects++;
    final t = tap!, layer = _outputLayer;
    try {
      if (checkpoints) await _pinFromHost(nodes, t, rect, layer);
      planRects(nodes, t, [rect], layer);
      await prepareCanonRegion(nodes, rectsNeedingCanon(nodes, [rect], layer), layer);
      return await _runRect(nodes, t, rect, layer);
    } finally {
      endBatch();
    }
  }

  /// 最外层正在执行恢复历史画面的矩形（外扩 halo 之后）；不在执行时为 null。记在最外层上
  TileRect? _hostRect;

  /// 这次渲染的图里各个组件的 `CoverageWarp` 节点（按组件 id）
  late final Map<NodeId, CoverageWarpNode> _covWarps = {
    for (final n in nodes)
      if (n is CoverageWarpNode) n.component.id: n,
  };

  /// 子执行状态在 [tile] 上的检查点：`warp` 的结果、组件覆盖率按自己的键没有命中，而它在这个矩形上的键与最外层
  /// 在同一个矩形上的键相同时，从最外层正在画的矩形（[_hostRect]，包住它）上的那一条裁出来——tile 与整层逐位相同。
  /// 裁出来的只当这个矩形的检查点，不另存。比键时各用各自图里的组件（计算器按组件 id 记着与矩形相交的笔画），
  /// 最外层的图里没有的组件不比
  Future<void> _pinFromHost(List<DocNode> nodes, DocTap tap, TileRect tile, TileRect layer) async {
    final root = _outer!, host = root._hostRect;
    final rect = _pin(nodes, tap, tile, layer: layer);
    if (host == null || host == rect || !host.contains(rect)) return;
    final c = _ck[rect]!;
    Future<ui.Image?> cut(CacheKind kind, int key) async {
      final hit = fetch(kind, key);
      if (hit == null) return null;
      try {
        final part = await cropRegion(hit, host, rect, deferred: deferPasses);
        ex.debugSnapshotCrops++;
        return part;
      } finally {
        hit.dispose();
      }
    }

    if (c.warped == null &&
        nodes.any((n) => n is GeometryWarpNode) &&
        root.nodes.any((n) => n is GeometryWarpNode) &&
        keys.warpedKey(rect) == root.keys.warpedKey(rect)) {
      c.warped = await cut(CacheKind.warped, root.keys.warpedKey(host));
    }
    for (final n in nodes) {
      if (n is! CoverageWarpNode || c.covO.containsKey(n) || maskIsZeroOn(n.local, rect)) continue;
      final mine = root._covWarps[n.component.id]?.component;
      if (mine == null || keys.covOKey(n.component, rect) != root.keys.covOKey(mine, rect)) continue;
      final part = await cut(CacheKind.mask, root.keys.covOKey(mine, host));
      if (part != null) c.covO[n] = part;
    }
  }

  /// 快照 [id] 的画面在输出矩形 [need] 上的图（归调用方）：先在缓存里找这一层包住它的一块（[CacheKind.snapshot]，
  /// 按区域存，条目属于哪一层由子图在这一层上的整体内容定），没有就让子执行状态在这个矩形上算，再按区域存。
  /// 取用拖动途中存的一块时照这次请求的档提上来；存的时候带位置（视口外的先让），档照这次请求（子执行状态里的
  /// 照 [_tier]）。取用、存下的那一块记进 [_snapRead]
  Future<ui.Image> _snapshotLayer(NodeId id, TileRect need) async {
    (_outer ?? this)._snapUsed = true;
    final layerKey = checkpoints ? keys.snapshotLayerKey(id) : 0;
    if (checkpoints) {
      final found = cache!.findRegion(CacheKind.snapshot, layerKey, need, keep: priority, guest: guest);
      if (found != null) {
        _snapRead.add((CacheKind.snapshot, found.key));
        if (found.rect == need) return found.image;
        try {
          return await cropRegion(found.image, found.rect, need, deferred: deferPasses);
        } finally {
          found.image.dispose();
        }
      }
    }
    final sub = subRun(id);
    var img = await _snapshotOn(sub, need);
    if (checkpoints && storeIntermediates) {
      img = await detachImage(img);
      final key = snapshotRegionKey(layerKey, need);
      final stored = cache!.putRegion(
        CacheKind.snapshot,
        key,
        layerKey,
        need,
        img.clone(),
        priority: _tier(priority),
        at: _atL0(need),
        guest: guest,
      );
      if (stored) {
        // 这一块是从子执行状态这次读的更早的快照的画面算出来的（嵌套）
        if (sub._snapRead.isNotEmpty) cache!.link([(CacheKind.snapshot, key)], [...sub._snapRead]);
        _snapRead.add((CacheKind.snapshot, key));
      }
    }
    sub._snapRead.clear();
    return img;
  }

  /// 层 [layerKey]（[TileKeyer.snapshotLayerKey]）的快照的画面在 [need] 上现算之后按区域存进缓存的那一条的键
  static int snapshotRegionKey(int layerKey, TileRect need) =>
      contentKey(['snapshotRegion', layerKey, need.left, need.top, need.right, need.bottom]);

  /// 实时会话的检查点：缓存里快照 [id] 的画面包住 [need] 的那一条——图（归调用方）、它在输出层里的矩形、键。
  /// 没有时为 null。在最外层上调
  ({ui.Image image, TileRect rect, int key})? cachedSnapshotRegion(NodeId id, TileRect need) {
    assert(_outer == null);
    if (!checkpoints) return null;
    return cache!.findRegion(CacheKind.snapshot, keys.snapshotLayerKey(id), need, keep: priority, guest: guest);
  }

  /// 实时会话的检查点：现算快照 [id] 的画面在 [need] 上的那一块（照常存进缓存；存不进去时键为 null），图是独立的、
  /// 归调用方。[host]：最外层在这个矩形上备着 `warp` 的结果和组件覆盖率，子图键相同的从那里裁（[_pinFromHost]）。
  /// 在最外层上调
  Future<({ui.Image image, TileRect rect, int? key})> computeSnapshotRegion(
    NodeId id,
    TileRect need, {
    TileRect? host,
  }) async {
    assert(_outer == null && !deferPasses);
    final hit = cachedSnapshotRegion(id, need);
    if (hit != null) return hit;
    _hostRect = host;
    ui.Image img;
    try {
      img = await _snapshotLayer(id, need);
    } finally {
      _hostRect = null;
      _snapRead.clear();
    }
    if (!(checkpoints && storeIntermediates)) return (image: await detachImage(img), rect: need, key: null);
    final key = snapshotRegionKey(keys.snapshotLayerKey(id), need);
    return (image: img, rect: need, key: cache!.contains(CacheKind.snapshot, key) ? key : null);
  }

  /// 子执行状态 [sub] 在 [need] 上现算快照的画面。Skia 上（[GpuPacer.enabled] 为假：交给栅格线程的活停不下来）
  /// 比一个 tile 加上它的 halo 大的矩形按格子（[DocRenderExecutor.kHistoryCropCell] 对齐）逐块算、块之间让路
  /// （[step]），再拼成一张；每一块与整个矩形上算的在那里逐位相同。Impeller 上一次算完
  Future<ui.Image> _snapshotOn(_Run sub, TileRect need) async {
    final cell = DocRenderExecutor.debugHistoryCropCell ?? DocRenderExecutor.kHistoryCropCell;
    final unit = cell + 2 * haloOf(nodes);
    final split = DocRenderExecutor.debugSplitSnapshot ?? !GpuPacer.enabled;
    if (!split || (need.width <= unit && need.height <= unit)) return sub.renderOwnRect(need);
    final parts = <(ui.Image, TileRect)>[];
    final read = <(CacheKind, int)>[];
    try {
      for (var y = need.top - need.top % cell; y < need.bottom; y += cell) {
        for (var x = need.left - need.left % cell; x < need.right; x += cell) {
          final c = TileRect(x, y, x + cell, y + cell).intersect(need);
          if (parts.isNotEmpty) await step();
          parts.add((await sub.renderOwnRect(c), c));
          read.addAll(sub._snapRead);
        }
      }
      ex.debugSnapshotSplits++;
      return await assembleRegion(need, parts, deferred: deferPasses);
    } finally {
      for (final (img, _) in parts) {
        img.dispose();
      }
      sub._snapRead
        ..clear()
        ..addAll(read);
    }
  }

  /// 这次渲染在当前的矩形上取用、存下的快照的画面（[_snapshotLayer]），还没有记成哪个条目的来源：最外层的记给
  /// 这个矩形的最终结果（[linkOutput]），子执行状态的记给它算出来的那一块快照的画面。每个矩形开始时清空（[_runRect]）
  final _snapRead = <(CacheKind, int)>[];

  /// 恢复历史画面在输出矩形 [rect]（外扩 halo 之后）上要读的快照的画面：（快照那一层的键，要的范围）。蒙版在那里
  /// 处处为 0 的不读（与 [_runRect]、[_historyApply] 同一个判断）
  List<(int, TileRect)> snapshotNeeds(List<DocNode> nodes, TileRect rect) => [
    for (final n in nodes)
      if (n is HistoryApplyNode && _snapshotIds.contains(n.snapshotId) && !maskIsZeroOn(n.local.id, rect))
        if (_historyBounds(n.local.id, rect) case final need?) (keys.snapshotLayerKey(n.snapshotId), need),
  ];

  /// 局部调整 [local] 的蒙版在 [rect] 上可能不为 0 的范围（[rect] 之内）：边长不超过两格的矩形就是它自己；更大的
  /// （整图渲染、导出的块）按格子问 [maskIsZeroOn]，取不为 0 的格子的外包。每一格都处处为 0 时为 null
  TileRect? _historyBounds(NodeId local, TileRect rect) {
    final cell = DocRenderExecutor.debugHistoryCropCell ?? DocRenderExecutor.kHistoryCropCell;
    if (rect.width <= 2 * cell && rect.height <= 2 * cell) return rect;
    // 涂抹中这一笔画进去的局部调整：蒙版问不得，整个矩形都要
    if (_outer == null && local == liveLocal) return rect;
    TileRect? bounds;
    for (var y = rect.top - rect.top % cell; y < rect.bottom; y += cell) {
      for (var x = rect.left - rect.left % cell; x < rect.right; x += cell) {
        final c = TileRect(x, y, x + cell, y + cell).intersect(rect);
        if (maskIsZeroOn(local, c)) continue;
        bounds = bounds == null ? c : bounds.expandToInclude(c);
      }
    }
    return bounds;
  }

  /// 恢复历史画面：`history_apply` 一个 pass，蒙版 [mask] 的组件当场折叠（与 [_apply] 相同）。快照的画面只在蒙版
  /// 可能不为 0 的范围上取（[_historyBounds]）：范围之外蒙版恰好是 0，shader 在那里原样输出输入、不读快照。
  /// 实时会话的帧（[liveSnapshot]）要整个 [rect]：会话的检查点已经盖住蒙版可能不为 0 的地方，只裁一次；按格子问的话，
  /// 格子跟着每帧的矩形变，按矩形记的备忘会越攒越多。[index]、[dither] 同 [_apply]
  Future<ui.Image> _historyApply(
    HistoryApplyNode n,
    MaskComposeNode mask,
    TileRect rect,
    ui.Image input,
    ui.Image? developed,
    Map<CoverageWarpNode, ui.Image> covO, {
    required int index,
    bool dither = true,
  }) async {
    final live = _outer == null ? liveSnapshot : null;
    final need = live != null ? rect : _historyBounds(n.local.id, rect);
    if (need == null) return input;
    ex._ran(n.kind);
    ui.Image snap;
    if (live != null) {
      snap = await live(n, need);
    } else {
      if (_outer == null) _hostRect = rect;
      try {
        snap = await _snapshotLayer(n.snapshotId, need);
      } finally {
        if (_outer == null) _hostRect = null;
      }
    }
    try {
      if (need != rect) {
        final placed = await assembleRegion(rect, [(snap, need)], deferred: deferPasses);
        snap.dispose();
        snap = placed;
      }
      final fold = await _foldItems(mask, rect, input, developed, covO);
      try {
        final u = NamedUniforms.of(shaders, ShaderId.historyApply, wide: wide);
        u.vec2('uSize', rect.width.toDouble(), rect.height.toDouble());
        bindMaskFold(
          u,
          items: fold.items,
          rect: rect,
          lodScale: lodScale,
          amount: mask.local.amount,
          invert: mask.local.invert,
          placeholder: input,
          developed: developed,
        );
        bindDither(u, DitherSalt.local(index), originX: rect.left, originY: rect.top, enabled: dither);
        u.sampler('uInput', input);
        u.sampler('uSnapshot', snap);
        u.debugExpectAll(shaderUniformNames[ShaderId.historyApply]!);
        return await passToImage(u, rect.width, rect.height, deferred: deferPasses);
      } finally {
        for (final img in fold.owned) {
          img.dispose();
        }
      }
    } finally {
      snap.dispose();
    }
  }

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
    EdgeRefineNode(:final local) ||
    CoverageWarpNode(:final local) ||
    AnalyticMaskNode(:final local) ||
    RangeMaskNode(:final local) => local,
    MaskComposeNode(:final local) => local.id,
    _ => null,
  };

  /// [n] 属于哪个局部调整（蒙版的节点和它的 `LocalApply` / `HistoryApply`）；别的节点为 null
  static NodeId? _localOf(DocNode n) => switch (n) {
    LocalApplyNode(:final local) || HistoryApplyNode(:final local) => local.id,
    _ => _maskLocalOf(n),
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

  /// 污点修复的搜索（`DocRenderExecutor.searchSpotHeal`）渲染「这一笔下面的内容」时，读的那一块 [window] 走不走整层
  /// 那条路（[prepareCanon]：每一笔一次覆盖率、每个修饰段一个整层 pass，再裁出那一块），而不是按区域（[_canonRegionOf]：
  /// 那一块要用的单元一个一个画成补丁、存进缓存）。两条路读回的像素逐位相同，只差快慢。手机上量的（适应窗口，24 MP，
  /// 下面 100 笔仿制）：一个补丁约 3.5 ms，整层约每笔 1.5 ms 加上 frame 那么大的每段一个 pass——那一块就是整个 frame 时
  /// 整层 156–185 ms、按区域 336–354 ms；点一下只盖住 frame 的 35%，按区域却要现算 70–82 个单元（笔画大、散在整张图上），
  /// 整层 203 ms、按区域 241–294 ms；盖住 8% 时按区域只算 32–34 个，126–136 ms，整层 237–239 ms。所以：
  /// - 这一 frame 的整层修饰结果已经在缓存里：整层（直接取）；
  /// - 那一块至少占 frame 的四分之一（1:1 时 frame 是全尺寸的八成、那一块只占一成：整层画的大部分用不上），而且按区域要
  ///   现算的单元（缓存里没有补丁的）不少于全部单元的一半：整层；
  /// - 别的（没有修饰段：两条路一样，只有源图和降噪）：按区域
  bool spotSearchWholeLayer(TileRect window) {
    final plan = this.plan;
    if (plan == null || plan.units.isEmpty || !checkpoints) return false;
    if (cache!.contains(CacheKind.retouched, keys.canonKey(null))) return true;
    if (window.area * 4 < canonFrame.width * canonFrame.height) return false;
    final need = plan.needed([window], have: (u) => cache!.contains(CacheKind.patch, u.key));
    return need.length * 2 >= plan.units.length;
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
      final reused = await _canonWithResolvedSpot();
      if (reused != null) {
        _setCanon(reused);
        store(CacheKind.retouched, key, reused.clone());
        return;
      }
    }
    if (wide && nodes.take(prefix).any((n) => n is RetouchSegmentNode)) {
      // 宽图不能在整层的画布上一笔接一笔地混：和按区域渲染一样，一笔一个补丁
      final whole = await _canonRegionOf(doc, nodes.take(prefix).toList(), _canonLayer);
      _setCanon(whole.image);
      if (key != null) store(CacheKind.retouched, key, whole.image.clone());
      return;
    }
    for (var i = 0; i < prefix; i++) {
      await step();
      ex._ran(nodes[i].kind);
      switch (nodes[i]) {
        case DocSourceNode():
          // 下一个节点是「从全尺寸降噪再缩小」时不需要这一层的源图
          if (denoiseMode == 1 && i + 1 < prefix && nodes[i + 1] is DocDenoiseNode) break;
          _setCanon(await _sourceLevel());
        case final DocDenoiseNode n:
          _setCanon(
            denoiseMode == 1
                ? await _denoisedFromFull(n, TileRect(0, 0, canonFrame.width, canonFrame.height))
                : await _denoise(n, _canon!),
          );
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

  /// 整层修饰结果没有命中时：它是不是「缓存里的一层 + 一笔刚解析出源点的污点修复」。污点修复的一笔先以没有源点的
  /// 样子进文档（渲染里等于不在），源点写回之后整层的键变了：整图渲染（适应窗口的基层）原来要把全部修饰段重画一遍。
  /// 这里找计划里的一个单元 U（从后往前，最多看两个）：
  /// - 是有源点的污点修复、整笔一个单元、所在层不透明度为 1，后面的单元不画在它上面、不从它那里读；
  /// - 「底图 + 其余单元」的整层在缓存里（键用其余单元现在的键）；把 U 改回没有源点的文档（= 写回之前的文档）的
  ///   计划，单元的键与它们逐个相同（键里有它们读的、画在下面的单元：后面有单元压在 U 上、从 U 那里取样、分段因为
  ///   U 而变了的，键就不同，不做）。
  /// 这时新的整层 = 那一层，U 的矩形里换成 U 的补丁：U 外面各单元的补丁键相同（像素相同）；U 的矩形里没有更后的
  /// 单元，到 U 为止的合成结果就是 U 的补丁（按区域渲染 ≡ 整层渲染）。U 的补丁照常按区域算（[_canonRegionOf]，
  /// 进缓存），贴是逐字节的拷贝。条件不满足时返回 null，照常整层现算
  Future<ui.Image?> _canonWithResolvedSpot() async {
    final plan = this.plan;
    if (plan == null || !checkpoints) return null;
    final layer = _canonLayer;
    var tried = 0;
    for (var i = plan.units.length - 1; i >= 0 && tried < 2; i--) {
      final u = plan.units[i];
      final rs = u.stroke;
      if (rs == null || rs.data is! SpotHealData || (rs.data as SpotHealData).isPending) continue;
      tried++;
      if (u.piece || plan.units.any((v) => v.index != i && v.stroke?.id == rs.id)) continue;
      final opacity = doc.retouch.layers.where((l) => l.id == u.layer).firstOrNull?.opacity;
      if (opacity == null || opacity < 1) continue;
      if (plan.units.skip(i + 1).any((v) => v.dst.contains(i) || v.src.contains(i))) continue;
      // 「其余单元」的整层：键 = 底图 + 其余单元现在的键。命中就是一份计划恰好是这些单元的文档的整层（键相同像素
      // 相同）；后面的单元压在 U 上、从 U 取样时它们的键里有 U，这样的一层不存在
      final rest = [for (final v in plan.units) if (v.index != i) v.key];
      final old = fetch(CacheKind.retouched, contentKey(['canon', plan.baseKey, rest]));
      if (old == null) continue;
      try {
        // 再核对一遍：写回之前的文档（U 没有源点）的计划就是这些单元
        final before = doc.replaceRetouchStroke(
          rs.id,
          RetouchStroke(stroke: rs.stroke, toolId: rs.toolId, toolVersion: rs.toolVersion, data: SpotHealData.pending),
        );
        final beforePrefix = DocGraphBuilder.build(before).nodesFor(DocTap.retouched);
        if (!beforePrefix.any((n) => n is RetouchSegmentNode)) continue;
        final beforePlan = _planFor(before, beforePrefix);
        if (beforePlan.baseKey != plan.baseKey || !listEquals(rest, [for (final v in beforePlan.units) v.key])) continue;
        await step();
        final sw = Stopwatch()..start();
        final patches0 = ex.debugPatchesComputed;
        // U 的补丁。后面的单元都不碰 U 写的和读的那一块、U 读到的更早的单元都在更早的段里时，那一层在这两块上就是
        // U 的两样输入：画之前的内容（底图 + 下标更小、与 U 相交的单元）和段输入（底图 + 段更早、与它读的那一块
        // 相交的单元）——直接拿它当底图画 U（只算 U 自己的膜和补丁）。否则按区域现算（要先算它下面那些单元的补丁）。
        // 第二个条件靠的是修复（污点修复用同一个运行时）的 `readPixels` 包住自己写的矩形（目标那一块也在读的范围里）：
        // 「没有同段、更早的单元碰 `read`」才推得出也不碰 `rect`，那一层在 `rect` 上才是 U 画之前的内容。放宽到别的
        // 工具时要改：仿制的 `readPixels` 只有平移到源的那一块。同段的单元的矩形碰到 `read` 只在比全尺寸粗的 frame 上
        // （分段按 C 里的足迹判断，像素矩形向外取整、各加几个像素），它画的像素真被 U 读到要更粗的 frame（用例在第 3 层：
        // `spot_heal_layer_reuse_test` ⑦）
        final touched = u.read == null ? u.rect : u.rect.expandToInclude(u.read!);
        final direct =
            !plan.units.skip(i + 1).any((v) => v.rect.overlaps(touched)) &&
            (u.read == null ||
                setEquals({for (final w in plan.units.take(i)) if (w.rect.overlaps(u.read!)) w.index}, u.src.toSet()));
        final ui.Image patch;
        final TileRect patchRect;
        if (direct) {
          final solo = RetouchUnit(
            index: u.index,
            stage: u.stage,
            layer: u.layer,
            stroke: rs,
            rect: u.rect,
            piece: u.piece,
            read: u.read,
            mixOpacity: null,
            dst: const [],
            src: const [],
            key: u.key,
            membraneKey: u.membraneKey,
          );
          patch = await detachImage(await _strokePatch(doc, plan, solo, <int, ui.Image>{}, old, layer));
          ex.debugPatchesComputed++;
          store(CacheKind.patch, u.key, patch.clone(), priority: CachePriority.normal);
          patchRect = u.rect;
        } else {
          final r = await _canonRegionOf(doc, _prefixNodes, u.rect);
          patch = r.image;
          patchRect = r.rect;
        }
        try {
          final img = await detachImage(await assembleRegion(layer, [(old, layer), (patch, patchRect)]));
          ex.debugSpotLayerReused++;
          DocRenderExecutor.debugSpotLayerReuses.add({
            'direct': direct,
            'ms': sw.elapsedMilliseconds,
            'patchesComputed': ex.debugPatchesComputed - patches0,
            'layer': '${layer.width}x${layer.height}',
          });
          if (DocRenderExecutor.debugSpotLayerReuses.length > 16) DocRenderExecutor.debugSpotLayerReuses.removeAt(0);
          return img;
        } finally {
          patch.dispose();
        }
      } finally {
        old.dispose();
      }
    }
    return null;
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

  /// 截断点是蒙版显示时，节点 [n] 要不要执行：只有这个局部调整自己的蒙版节点、warp、以及它有明亮度、颜色范围
  /// 组件时的调色。别的局部调整不影响它的蒙版，不用算
  bool _neededForMask(DocNode n, NodeId local, bool hasRange) => switch (n) {
    GeometryWarpNode() => true,
    DocDevelopNode() => hasRange,
    _ => _maskLocalOf(n) == local,
  };

  /// 局部调整 [local] 的蒙版要不要读画面：明亮度、颜色范围读调色之后的图，精修读规范层当导向图
  static bool _maskReadsPicture(List<DocNode> nodes, NodeId local) =>
      nodes.any((n) => (n is RangeMaskNode || n is EdgeRefineNode) && _maskLocalOf(n) == local);

  /// 在输出层的矩形 [tile] 上执行输出空间的节点。用上取出来的检查点（[_ck]）：`warp` 之后的图命中时不需要
  /// 规范层；一个组件在输出空间的覆盖率命中时不光栅化、不 warp。算出来的 `warp` 结果和组件覆盖率放进缓存。
  /// 蒙版在这个矩形上处处为 0 的局部调整整个不执行（[maskIsZeroOn]；蒙版显示除外）
  ///
  /// [wholeRender]：整图渲染（[execute]）——规范层到这里才算（`warp` 之后的图命中时、看一个不读画面的蒙版时不用算），
  /// warp 之后就放掉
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
    _snapRead.clear();
    final maskTap = tap.kind == DocTapKind.mask ? tap.local : null;
    final maskHasRange = maskTap != null && nodes.any((n) => n is RangeMaskNode && n.local == maskTap);
    final rr = _RectRun(
      this,
      rect,
      outRect: tile,
      whole: whole,
      needDeveloped: nodes.any((n) => n is RangeMaskNode),
      maskTap: maskTap,
    );
    try {
      var start = prefix;
      final warped = ck?.warped;
      if (warped != null || (wholeRender && maskTap != null && !_maskReadsPicture(nodes, maskTap))) {
        ck?.warped = null;
        // 不读画面的蒙版：一个像素的空图，只用来占住不用的 sampler
        rr.image = warped ?? await drawToImage(1, 1, (_) {});
        start = nodes.indexWhere((n) => n is GeometryWarpNode) + 1;
        assert(start > 0);
      } else if (wholeRender) {
        await prepareCanon(nodes);
      }
      for (var i = start; i < nodes.length; i++) {
        final n = nodes[i];
        await step();
        if (maskTap != null && !_neededForMask(n, maskTap, maskHasRange)) continue;
        final local = _localOf(n);
        // 这个局部调整在这个矩形上处处为 0：它的节点都不用执行
        if (local != null && maskTap == null && maskIsZeroOn(local, rect)) continue;
        if (n is CoverageWarpNode) {
          final hit = ck?.covO.remove(n);
          if (hit != null) {
            // 这个组件在输出空间的覆盖率已经有了：不光栅化、不 warp
            rr.putCoverage(n, hit);
            continue;
          }
        }
        await rr.exec(n);
        if (checkpoints && storeIntermediates) {
          // 检查点要留到以后的渲染：另存成独立的图（rasterizePass 第 3 条）
          if (n is GeometryWarpNode) {
            rr.image = await detachImage(rr.image!);
            store(CacheKind.warped, keys.warpedKey(rect), rr.image!.clone(), at: rect);
          } else if (n is CoverageWarpNode) {
            final img = await detachImage(rr.takeCoverage(n)!);
            rr.putCoverage(n, img);
            store(CacheKind.mask, keys.covOKey(n.component, rect), img.clone(), at: rect);
          }
        }
        // 整图：几何之后不再需要规范空间的图——后面还有要精修的组件时留一份当导向图
        if (wholeRender && n is GeometryWarpNode) {
          final canon = _canon;
          if (canon != null &&
              _canonRect == null &&
              _guideMemo == null &&
              nodes.skip(i + 1).any((m) => switch (m) {
                EdgeRefineNode(:final local) => maskTap == null || local == maskTap,
                CoverageRasterNode(:final local, gate: _?) => maskTap == null || local == maskTap,
                _ => false,
              })) {
            _guideMemo = (image: canon.clone(), rect: TileRect(0, 0, canonFrame.width, canonFrame.height));
          }
          _setCanon(null);
        }
      }
      // 快照的画面还要画进最外层的宽图里
      if (maskTap == null && _outer == null) await rr.narrow();
      final out = rr.take(tap);
      // 有 halo 就一定有锐化，它是最后一个节点、只画了 tile
      assert(isWide(out, tile.width) == (wide && _outer != null) && out.height == tile.height, '$tap 的结果不是 $tile 那么大');
      return out;
    } finally {
      rr.dispose();
      ck?.dispose();
    }
  }

  /// [tile] 外扩锐化的 halo（[sharpenHalo]：模糊核的半宽、蒙版梯度的 ±r 再多 1 个纹素；没有锐化时为 0），
  /// 裁到层内
  TileRect withHalo(List<DocNode> nodes, TileRect tile, TileRect layer) =>
      tile.inflate(haloOf(nodes)).intersect(layer);

  /// [nodes] 里锐化的 halo（像素；没有锐化时为 0）
  int haloOf(List<DocNode> nodes) {
    var halo = 0;
    for (final n in nodes) {
      if (n is DocSharpenNode) halo = sharpenHalo(n, lodScale);
    }
    return halo;
  }

  /// 从缓存里取出矩形 [tile] 用得上的检查点（钉在这次渲染里），返回它外扩 halo 之后的矩形
  TileRect _pin(List<DocNode> nodes, DocTap tap, TileRect tile, {TileRect? layer}) {
    final rect = withHalo(nodes, tile, layer ?? _outputLayer);
    if (_ck.containsKey(rect)) return rect;
    final c = _ck[rect] = _RectCheckpoints();
    final maskTap = tap.kind == DocTapKind.mask ? tap.local : null;
    for (final n in nodes) {
      if (n is! CoverageWarpNode) continue;
      if (maskTap == null ? maskIsZeroOn(n.local, rect) : n.local != maskTap) continue;
      final hit = fetch(CacheKind.mask, keys.covOKey(n.component, rect));
      if (hit != null) c.covO[n] = hit;
    }
    if (nodes.any((n) => n is GeometryWarpNode)) {
      c.warped = fetch(CacheKind.warped, keys.warpedKey(rect));
    }
    return rect;
  }

  /// 按 tile / 按批渲染之前调用：对这次要画的矩形（[tiles]，输出层的像素矩形）
  /// - 有缓存时取出各自用得上的检查点；
  /// - 把还要算画笔覆盖率的矩形（这个局部调整在那里不是处处为 0、它的画笔组件在输出空间的覆盖率又没有命中）
  ///   需要的覆盖率区域按局部调整合成一块（[_covGroup]），这个局部调整的每个画笔组件在这一块上只光栅化一次，
  ///   各个矩形的 warp 都读它。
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
      final brushes = [
        for (final n in nodes)
          if (n is CoverageWarpNode && n.local == local && n.component is BrushComponent) n,
      ];
      TileRect? union;
      var whole = false;
      for (final rect in rects) {
        if (maskTap == null && maskIsZeroOn(local, rect)) continue; // 这个矩形上处处为 0：不算
        final hits = _ck[rect]?.covO;
        if (hits != null && brushes.every(hits.containsKey)) continue; // 输出空间的覆盖率都有了，不需要规范空间的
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

  /// [rects]（输出层的矩形，已经外扩 halo）都还要局部调整 [local] 的画笔覆盖率：它们要读的区域合成一块
  /// （[planRects] 对一批 tile 做的事，同样的上限），这个局部调整的每个画笔组件在这一块上只光栅化一次。
  /// 实时会话一次备几个目标的检查点时用（`LiveSession._pinMissing`）：一个目标一块的话，一笔在它碰到的每个目标的
  /// 区域里各画一次。有矩形读整幅、合起来太大时不合（各用各的区域）
  void groupCoverage(NodeId local, Iterable<TileRect> rects) {
    _covGroup.remove(local);
    TileRect? union;
    for (final rect in rects) {
      if (rect == _outputLayer) return;
      final r = keys.coverageInput(rect);
      if (r == null) continue;
      union = union == null ? r : union.expandToInclude(r);
    }
    if (union == null ||
        union.area > kWarpInputMaxPixels ||
        union.width > kWarpInputMaxEdge ||
        union.height > kWarpInputMaxEdge) {
      return;
    }
    _covGroup[local] = union;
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
    for (final img in [for (final c in _covMemo.values) c.image, ..._refineMemo.values, ..._regionKeep]) {
      img.dispose();
    }
    _covMemo.clear();
    _refineMemo.clear();
    _guideMemo?.image.dispose();
    _guideMemo = null;
    _gateGuide?.image.dispose();
    _gateGuide = null;
    _regionKeep.clear();
    for (final c in _ck.values) {
      c.dispose();
    }
    _ck.clear();
  }

  void disposeAll() {
    if (!_disposed) {
      _disposed = true;
      if (!_held) DocRenderExecutor.debugLiveRuns--;
      final prep = _subPrepUs;
      if (prep != null) {
        DocRenderExecutor.debugSubRunsTrace?.call(
          prep.$1 + _subKeysUs,
          prep.$2 + _subKeysUs,
          _subs.length,
          _snapUsed,
        );
      }
    }
    linkStored();
    for (final s in _subs.values) {
      s.disposeAll();
    }
    _subs.clear();
    if (!_pixelsReleased) {
      _pixelsReleased = true;
      pixels?.release();
    }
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
    for (final img in _refineMemo.values) {
      img.dispose();
    }
    _guideMemo?.image.dispose();
    _gateGuide?.image.dispose();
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
    final whole = source.imageRect;
    if (whole != null && whole.width == tw && whole.height == th) return source.image!.clone();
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
    final key = DocRenderExecutor._levelKey(source, tw, th);
    if (checkpoints) {
      final hit = fetch(CacheKind.sourceLevel, key);
      if (hit != null) return hit;
    }
    var layer = source.imageRect;
    final px = pixels;
    if (px != null && (layer == null || layer.width < tw || layer.height < th)) {
      // 要的层比手里的图细：从全尺寸的像素算
      final level = await _levelFromPixels(px, tw, th);
      if (checkpoints) store(CacheKind.sourceLevel, key, level.clone(), priority: CachePriority.normal);
      return level;
    }
    if (layer == null) throw StateError('源图既没有图也没有像素');
    var img = source.image!;
    var owned = false;
    for (var i = pyramidLevelAbove(layer.width, layer.height, tw, th); i > 0; i--) {
      // 逐级减半：2×2 平均，按下标取纹素（与从全尺寸的像素分块算出来的同一层逐位相同）
      final next = await pyramidDown(shaders, img, layer: layer);
      if (owned) img.dispose();
      img = next;
      owned = true;
      layer = TileRect(0, 0, (layer!.width + 1) ~/ 2, (layer.height + 1) ~/ 2);
    }
    final size = TileRect(0, 0, tw, th);
    if (layer != size) {
      final next = await scaleLevel(shaders, img, layer: layer!, size: size);
      if (owned) img.dispose();
      img = next;
      owned = true;
    }
    if (checkpoints) store(CacheKind.sourceLevel, key, img.clone(), priority: CachePriority.normal);
    return img;
  }

  /// 全尺寸的像素 [px] 缩小到 [tw]×[th] 的整层图（[pyramidLevelFromPixels]：逐块上传、逐级减半、拼起来；
  /// 整层画和分块画逐位相同）。要的是全尺寸那一层时也分块上传（Skia 上整张上传，见那里；超过最大纹理边长时抛
  /// `TextureTooLarge`：整层的全尺寸只有整图渲染要，按 tile / 按批渲染走 [_sourceOn]）。不是金字塔某一层的尺寸时
  /// （规范空间的截断点按长边定 frame，例如污点修复搜索用的 frame）最后一步缩放（[scaleLevel]），与从图逐级缩小相同。
  /// [yieldingBlock]（污点修复的搜索）时块之间、缩放之前都是检查点（[step]：更高的一档在算时这里等，不和它抢
  /// 界面线程和 GPU），全尺寸那一层也分块上传（见 [pyramidLevelFromPixels] 的 `blockLevel0`）。别的渲染照原来的样子：
  /// 视口、局部画笔的会话在块之间多停几次、源图区域多拼一次，量到「松手 → 下一笔能备好」和连画的帧时间都变差了
  Future<ui.Image> _levelFromPixels(SourcePixels px, int tw, int th) async {
    final m = pyramidLevelAbove(px.width, px.height, tw, th);
    final from = pyramidLevelSize(px.width, px.height, m);
    final level = await pyramidLevelFromPixels(
      shaders,
      px,
      m,
      block: yieldingBlock ?? DocRenderExecutor.sourceBlock,
      checkCancelled: checkCancelled,
      checkpoint: yieldingBlock == null ? null : step,
      blockLevel0: yieldingBlock != null,
    );
    if (from.width == tw && from.height == th) return level;
    try {
      if (yieldingBlock != null) await step();
      return await scaleLevel(
        shaders,
        level,
        layer: TileRect(0, 0, from.width, from.height),
        size: TileRect(0, 0, tw, th),
      );
    } finally {
      level.dispose();
    }
  }

  /// 源图在规范层里包住 [need] 的一块：图（调用方释放）和它在层里的矩形。
  ///
  /// 规范层的整张图本来就有、或者能从手里的图缩小出来（标准图；不比 [CanonicalSource.image] 细的层级）时给整层。
  /// 规范层比手里的图细（全尺寸，或者全尺寸与缩小图之间的层级）、要从内存里的像素（[CanonicalSource.pixels]）
  /// 取时，只取要的那一块：向外对齐到 [_kSourceRegionAlign]，上传它对应的那部分像素（中间的层级再逐级减半；
  /// 规范层不是金字塔的一层时，最后从不小于它的最粗一层缩放出来），
  /// 按区域留在缓存里（平移一点、接着改几何、在这里加一笔修饰时不用再上传）。这一层整层已经在缓存里时
  /// （[DocRenderExecutor.prewarmFinerLevel]、整图预览算过）直接用整层
  Future<({ui.Image image, TileRect rect})> _sourceOn(TileRect need) async {
    final sw = Stopwatch()..start();
    try {
      return await _sourceOnTimed(need);
    } finally {
      debugSourceUs += sw.elapsedMicroseconds;
    }
  }

  /// 测试 / 性能脚本：这个执行状态在 [_sourceOn]（源图那一层：上传、逐级缩小、缩放）里花的时间
  int debugSourceUs = 0;

  /// 从全尺寸的像素取源图时按这么大的块上传、块之间让路，全尺寸那一层也分块（[pyramidLevelFromPixels]）；null = 不
  /// 让路。污点修复的搜索和源图的预加载打开：它们与可见的 tile、实时会话同时跑
  int? yieldingBlock;

  Future<({ui.Image image, TileRect rect})> _sourceOnTimed(TileRect need) async {
    final layer = TileRect(0, 0, canonFrame.width, canonFrame.height);
    final px = pixels;
    final whole = source.imageRect;
    if (px == null ||
        need == layer ||
        (whole != null && whole.width >= layer.width && whole.height >= layer.height)) {
      return (image: await _sourceLevel(), rect: layer);
    }
    final m = _canonLevel;
    return _levelRegion(layer, need, (r) async {
      if (m != null) return _pixelRegion(px, m, r);
      // 不是金字塔的一层：从不小于它的最粗一层缩放，只取那一层里要读的一块
      final from = pyramidLevelAbove(px.width, px.height, layer.width, layer.height);
      final size = pyramidLevelSize(px.width, px.height, from);
      final level = TileRect(0, 0, size.width, size.height);
      final src = await _levelRegion(
        level,
        scaleLevelReads(r, layer: level, size: layer),
        (r) => _pixelRegion(px, from, r),
      );
      try {
        return await scaleLevel(shaders, src.image, layer: level, size: layer, inRect: src.rect, out: r);
      } finally {
        src.image.dispose();
      }
    });
  }

  Future<ui.Image> _pixelRegion(SourcePixels px, int m, TileRect r) => pyramidLevelFromPixels(
    shaders,
    px,
    m,
    block: yieldingBlock ?? DocRenderExecutor.sourceBlock,
    checkCancelled: checkCancelled,
    checkpoint: yieldingBlock == null ? null : step,
    blockLevel0: yieldingBlock != null,
    region: r,
  );

  /// 源图缩小成 [layer] 那么大的一层里包住 [need] 的一块：整层、那一块在缓存里就用它，没有时向外对齐到
  /// [_kSourceRegionAlign] 用 [make] 算，留在缓存里
  Future<({ui.Image image, TileRect rect})> _levelRegion(
    TileRect layer,
    TileRect need,
    Future<ui.Image> Function(TileRect rect) make,
  ) async {
    final levelKey = DocRenderExecutor._levelKey(source, layer.width, layer.height);
    if (checkpoints) {
      final whole = fetch(CacheKind.sourceLevel, levelKey);
      if (whole != null) return (image: whole, rect: layer);
      final found = cache!.findRegion(CacheKind.sourceLevel, levelKey, need, guest: guest, forSnapshot: _outer != null);
      if (found != null) {
        _canonUsed.add((CacheKind.sourceLevel, found.key));
        return (image: found.image, rect: found.rect);
      }
    }
    final r = _snapOut(need, _kSourceRegionAlign).intersect(layer);
    final img = await make(r);
    if (checkpoints) {
      final key = contentKey(['levelRegion', levelKey, r.left, r.top, r.right, r.bottom]);
      _canonUsed.add((CacheKind.sourceLevel, key));
      storeRegion(CacheKind.sourceLevel, key, levelKey, r, img.clone());
    }
    return (image: img, rect: r);
  }

  static const int _kSourceRegionAlign = 512;
  static const int _kDenoisedAlign = 256;

  /// 规范层（金字塔的第 m ≥ 1 层）里 [out] 那一块的「全尺寸上降噪、再缩小到这一层」（[denoiseMode] = 1）。
  ///
  /// [out] 对应全尺寸上的矩形 `out · 2^m`，按 [DocRenderExecutor.sourceBlock] 的网格分块：每块取源图的那一块
  /// ⊕ 降噪的 halo（像素在内存里时只上传这一块），用 L0 的参数降噪，逐级减半 m 次，拼成 [out]。整层算和分块算
  /// 逐位相同（降噪、减半都按层的像素下标取样）。
  ///
  /// 每一块算完就留在缓存里（`CacheKind.denoised`，按「包住」查）：全尺寸降噪是这里最贵的一步（2400 万像素
  /// 6 块、6100 万像素 20 块），整图预览算到一半被新的修改打断时，下一次从算好的块接着来；参数不变时之后的
  /// 渲染（改调色、画笔、平移、同一层的 tile）都从缓存取。缓存里没有这一层、但有更细一层的同一次降噪时，
  /// 这一块从它减半（[_denoisedFromFiner]）
  Future<ui.Image> _denoisedFromFull(DocDenoiseNode n, TileRect out) async {
    final m = _canonLevel!;
    assert(m >= 1);
    final fw = doc.source.width, fh = doc.source.height;
    final full = TileRect(0, 0, fw, fh);
    final layerKey = TileKeyer.baseKeyOf(sourceKey, canonFrame, n, denoiseMode: 1);
    if (checkpoints) {
      final found = cache!.findRegion(CacheKind.denoised, layerKey, out, guest: guest);
      if (found != null) {
        _canonUsed.add((CacheKind.denoised, found.key));
        if (found.rect == out) return found.image;
        try {
          return await cropRegion(found.image, found.rect, out);
        } finally {
          found.image.dispose();
        }
      }
    }
    final halo = DenoisePlan.of(n, 1.0).halo;
    final block = DocRenderExecutor.sourceBlock;
    assert(block % (1 << m) == 0);
    final r0 = TileRect(out.left << m, out.top << m, math.min(out.right << m, fw), math.min(out.bottom << m, fh));
    final parts = <(ui.Image, TileRect)>[];
    try {
      for (var by = r0.top - r0.top % block; by < r0.bottom; by += block) {
        for (var bx = r0.left - r0.left % block; bx < r0.right; bx += block) {
          await step();
          // 这一块里要的部分：边是 2^m 的倍数（或者图的边），缩小之后正好是 [out] 里的一块整像素矩形
          final b = TileRect(
            math.max(bx, r0.left),
            math.max(by, r0.top),
            math.min(bx + block, r0.right),
            math.min(by + block, r0.bottom),
          );
          final part = TileRect(b.left >> m, b.top >> m, _ceilShift(b.right, m), _ceilShift(b.bottom, m));
          ui.Image? img;
          if (checkpoints) {
            final found = cache!.findRegion(CacheKind.denoised, layerKey, part, guest: guest);
            if (found != null) {
              _canonUsed.add((CacheKind.denoised, found.key));
              parts.add((found.image, found.rect));
              continue;
            }
            var finer = await _denoisedFromFiner(n, part);
            if (finer != null) {
              try {
                finer = await detachImage(finer);
                final key = contentKey(['denoised', layerKey, part.left, part.top, part.right, part.bottom]);
                _canonUsed.add((CacheKind.denoised, key));
                storeRegion(CacheKind.denoised, key, layerKey, part, finer.clone());
              } catch (_) {
                finer?.dispose();
                rethrow;
              }
              parts.add((finer, part));
              continue;
            }
          }
          // 全尺寸上这一块降噪：输入是源图在这一块 ⊕ halo 上的像素
          final inR = b.inflate(halo).intersect(full);
          final whole = source.image;
          final px = pixels;
          final ui.Image src;
          final TileRect srcRect;
          if (px != null) {
            src = await px.upload(inR);
            srcRect = inR;
          } else {
            src = whole!.clone();
            srcRect = full;
          }
          try {
            ex.debugFullDenoiseBlocks++;
            img = await _denoise(n, src, inRect: srcRect, outRect: b, fullSize: true);
          } finally {
            src.dispose();
          }
          var rect = b;
          var lw = fw, lh = fh;
          try {
            for (var i = 0; i < m; i++) {
              final next = TileRect(rect.left ~/ 2, rect.top ~/ 2, (rect.right + 1) ~/ 2, (rect.bottom + 1) ~/ 2);
              final down = await pyramidDown(
                shaders,
                img!,
                inRect: rect,
                layer: TileRect(0, 0, lw, lh),
                outRect: next,
              );
              img.dispose();
              img = down;
              rect = next;
              lw = (lw + 1) ~/ 2;
              lh = (lh + 1) ~/ 2;
            }
          } catch (_) {
            img?.dispose();
            rethrow;
          }
          assert(rect == part, '$rect ≠ $part');
          if (checkpoints) {
            img = await detachImage(img!);
            final key = contentKey(['denoised', layerKey, part.left, part.top, part.right, part.bottom]);
            _canonUsed.add((CacheKind.denoised, key));
            storeRegion(CacheKind.denoised, key, layerKey, part, img.clone());
          }
          parts.add((img!, part));
        }
      }
      if (parts.length == 1 && parts.single.$2 == out) {
        final only = parts.removeLast();
        return only.$1;
      }
      var result = await assembleRegion(out, parts);
      // 整块也留着（被它包住的小块随之去掉）：之后要这一层的任何一块都直接命中
      if (checkpoints && out.area <= DocRenderExecutor.kDenoisedCacheMaxPixels) {
        result = await detachImage(result);
        final key = contentKey(['denoised', layerKey, out.left, out.top, out.right, out.bottom]);
        _canonUsed.add((CacheKind.denoised, key));
        storeRegion(CacheKind.denoised, key, layerKey, out, result.clone());
      }
      return result;
    } finally {
      for (final p in parts) {
        p.$1.dispose();
      }
    }
  }

  /// 规范层（第 m 层）里的 [part] 从缓存里**更细一层**的同一次降噪得到（没有时为 null）：第 j 层（1 ≤ j < m）的
  /// 「全尺寸上降噪、再减半 j 次」再减半 m − j 次，就是这一层的「减半 m 次」——同一条减半链的后一段，减半按层的
  /// 像素下标取样、抖动也只看下标，所以与从全尺寸算起逐位相同（`denoise_from_full_test` ⑥ ⑦）。
  ///
  /// 为的是整图预览之后的直方图、取色：它们的层更粗，键不同，原来各自再做一遍全尺寸降噪（手机上 2400 万像素
  /// 改一次降噪之后，直方图第一次渲染 0.5–0.8 s，其中全是这一遍；阶段 6 审查的收尾）。第 j 层的键按这次请求
  /// 自己的属性算（正式的渲染、手里有全尺寸：[denoiseMode] = 1），拖动途中在那一层上直接降噪的结果是另一个键，
  /// 不会被借用。只是换了一条算出同样像素的路，[denoiseMode] 仍然只由请求决定
  Future<ui.Image?> _denoisedFromFiner(DocDenoiseNode n, TileRect part) async {
    final m = _canonLevel!;
    for (var j = m - 1; j >= 1; j--) {
      final frame = DocRenderExecutor.levelFrame(doc.source, j);
      final layerKey = TileKeyer.baseKeyOf(
        DocRenderExecutor.sourceKeyFor(source, frame.width, frame.height),
        frame,
        n,
        denoiseMode: 1,
      );
      if (!cache!.hasRegionOf(CacheKind.denoised, layerKey)) continue;
      // 第 m − s 层里 [part] 对应的那一块
      TileRect at(int s, int w, int h) =>
          TileRect(part.left << s, part.top << s, math.min(part.right << s, w), math.min(part.bottom << s, h));
      var lw = frame.width, lh = frame.height;
      final found = cache!.findRegion(CacheKind.denoised, layerKey, at(m - j, lw, lh), guest: guest);
      if (found == null) continue;
      var img = found.image;
      var rect = found.rect;
      try {
        for (var s = m - j - 1; s >= 0; s--) {
          final next = at(s, (lw + 1) ~/ 2, (lh + 1) ~/ 2);
          final down = await pyramidDown(shaders, img, inRect: rect, layer: TileRect(0, 0, lw, lh), outRect: next);
          img.dispose();
          img = down;
          rect = next;
          lw = (lw + 1) ~/ 2;
          lh = (lh + 1) ~/ 2;
        }
      } catch (_) {
        img.dispose();
        rethrow;
      }
      assert(rect == part, '$rect ≠ $part');
      ex.debugFinerDenoiseBlocks++;
      return img;
    }
    return null;
  }

  static int _ceilShift(int v, int m) => (v + (1 << m) - 1) >> m;

  /// 规范层里 [out] 那一块降噪之后的结果：输入是源图在 [out] ⊕ halo 上的一块（[_sourceOn]）
  Future<ui.Image> _denoiseOn(DocDenoiseNode n, TileRect out) async {
    if (denoiseMode == 1) return _denoisedFromFull(n, out);
    final layer = TileRect(0, 0, canonFrame.width, canonFrame.height);
    final halo = DenoisePlan.of(n, denoiseLodScale).halo;
    final src = await _sourceOn(out.inflate(halo).intersect(layer));
    try {
      return await _denoise(n, src.image, inRect: src.rect, outRect: out);
    } finally {
      src.image.dispose();
    }
  }

  /// 降噪：[input] 是规范层里 [inRect] 那一块（null = 整层），输出层里 [outRect] 那一块（null = 整层）。
  /// [inRect] 要包住 [outRect] ⊕ [denoiseHalo]（裁到层内）；邻域取样按层的像素下标、钳到层内，所以结果与
  /// 整层降噪在那里的像素逐位相同。
  ///
  /// 颜色降噪在低分辨率上求（[DenoisePlan]，因子 f）：A `denoise_chroma_down` 把每 f×f 块的色度平均（f = 1 时省掉）→
  /// B `denoise_chroma` 低分辨率上的双边 → C `denoise` 明度双边 + 色度按亮度引导上采样。低分辨率网格锚在层的原点，
  /// A、B 只画 [outRect] 用到的那些块（按 f 向外取整、上采样再扩 1 块、A 再扩 B 的核半宽），同样逐位相同
  ///
  /// [fullSize]：不在规范层上、而是在全尺寸（L0）那一层上降噪（[_denoisedFromFull]）——层是源图的网格，参数按 L0
  Future<ui.Image> _denoise(
    DocDenoiseNode n,
    ui.Image input, {
    TileRect? inRect,
    TileRect? outRect,
    bool fullSize = false,
  }) async {
    final layer = fullSize
        ? TileRect(0, 0, doc.source.width, doc.source.height)
        : TileRect(0, 0, canonFrame.width, canonFrame.height);
    final inR = inRect ?? layer;
    final out = outRect ?? layer;
    assert(isWide(input, inR.width) == wide && input.height == inR.height);
    // 规范层的缩放：1 个规范像素 = 几个 C 的 L0 像素（空间核、值域 σ、颜色的低分辨率因子按它定，§3.5.10）
    final plan = DenoisePlan.of(n, fullSize ? 1.0 : denoiseLodScale);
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
          final a = NamedUniforms.of(shaders, ShaderId.denoiseChromaDown, wide: wide);
          a.vec4('uInRect', inR.left.toDouble(), inR.top.toDouble(), inR.width.toDouble(), inR.height.toDouble());
          a.vec4('uValidRect', 0, 0, layer.width.toDouble(), layer.height.toDouble());
          a.float('uFactor', f.toDouble());
          a.sampler('uImage', input);
          a.debugExpectAll(shaderUniformNames[ShaderId.denoiseChromaDown]!);
          // 两倍宽：低分辨率像素 (I, J) 的色度在纹素 (2I, J)、亮度在 (2I + 1, J)
          final down = await passToRect(
            a,
            TileRect(2 * downRect.left, downRect.top, 2 * downRect.right, downRect.bottom),
            wide: false,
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
      final u = NamedUniforms.of(shaders, ShaderId.denoise, wide: wide);
      u.vec4('uInRect', inR.left.toDouble(), inR.top.toDouble(), inR.width.toDouble(), inR.height.toDouble());
      u.vec4('uValidRect', 0, 0, layer.width.toDouble(), layer.height.toDouble());
      u.vec4Array('uLumaKernel', plan.lumaKernel);
      u.float('uLumaTaps', plan.lumaTaps.toDouble());
      // 1 / (2σ²) 在这里算：只依赖 uniform 的除法不放在 shader 里（float32.dart）
      u.float('uLumaInv2s2', f32Inv2Sigma2(plan.lumaSigma));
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
      bindDither(u, DitherSalt.denoise);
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
    final u = NamedUniforms.of(shaders, ShaderId.denoiseChroma, wide: wide);
    u.vec4('uInRect', inRect.left.toDouble(), inRect.top.toDouble(), inRect.width.toDouble(), inRect.height.toDouble());
    u.vec4('uValidRect', 0, 0, low.width.toDouble(), low.height.toDouble());
    u.vec4Array('uKernel', plan.chromaKernel);
    u.float('uTaps', plan.chromaTaps.toDouble());
    u.vec2('uInv2s2', f32Inv2Sigma2(plan.chromaSigma.chroma), f32Inv2Sigma2(plan.chromaSigma.luma));
    u.float('uDirect', direct ? 1.0 : 0.0);
    u.sampler('uImage', input);
    u.debugExpectAll(shaderUniformNames[ShaderId.denoiseChroma]!);
    return passToRect(u, rect, wide: false);
  }

  /// 降噪的 uLodScale：1 个规范像素 = 几个 C 的 L0 像素
  double get denoiseLodScale => canonFrame.extent.width / canonFrame.width;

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
  /// 引用更早的快照（其余视为缺失），所以递归一定终止。
  ///
  /// 子渲染**继承这次渲染的请求**（是不是拖动途中、取消、让路、缓存和优先级）：
  /// - 降噪的做法因此与这次渲染相同（同一个 frame、同一份源图、同一个 [transient]），与按区域渲染时
  ///   （[_snapshotRegion]，本来就在同一个 `_Run` 里算）一致，也与 [_snapshotKey] 里记的一致。以前这里总是
  ///   正式的请求：拖动途中的整层渲染里快照仍在全尺寸上降噪，与同一个请求按 tile 画出来的不同；
  /// - 走缓存：快照的 retouched 层、它在全尺寸上降噪的各块都留着，不再每次整层渲染各算一遍，也能被取消
  Future<ui.Image?> _snapshot(NodeId id) async {
    if (_snapshots.containsKey(id)) return _snapshots[id];
    final sub = doc.snapshotDocument(id);
    ui.Image? img;
    if (sub != null) {
      final r = await ex._render(
        // 分批画（导出）时不会到这里（按区域走 [_snapshotRegion]）；那里的 cache 只放补丁和膜
        cache: batched ? null : cache,
        priority: priority,
        DocRenderRequest(
          document: sub,
          purpose: DocPurpose.historySnapshot,
          source: source,
          canonicalFrame: canonFrame,
          transient: transient,
          isCancelled: cancelled,
          pause: pause,
          yielding: yieldAtSteps,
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

  /// [doc] 的修饰层（[prefix] 里的修饰段：[doc] 的图开头的一段）在规范 frame 上的计划。同一份修饰层在同一个 frame、
  /// 底图上的计划只建一次（[_DocDerived]，记在修饰层对象上：只改调色、局部调整的文档带着同一个修饰层）
  RetouchPlan _planFor(EditDocument doc, Iterable<DocNode> prefix) {
    final denoise = prefix.whereType<DocDenoiseNode>().firstOrNull;
    final segments = prefix.whereType<RetouchSegmentNode>().toList();
    final baseKey = TileKeyer.baseKeyOf(sourceKey, canonFrame, denoise, denoiseMode: denoiseMode);
    RetouchPlan build() => RetouchPlan.build(
      segments: segments,
      frame: canonFrame,
      baseKey: baseKey,
      snapshotKey: (id) => _snapshotKey(doc, id),
    );
    if (!DocRenderExecutor.debugDocMemo) return build();
    // 段由修饰层和快照表定，取的是开头的几段：个数定下是哪几段。快照的键随降噪的做法变
    return _DocDerived.of(doc.retouch).plan((
      doc.snapshots,
      canonFrame,
      baseKey,
      denoiseMode,
      segments.length,
      retouchPieceLimits,
    ), build);
  }

  /// 历史画笔引用的快照的内容键：快照本身和比它早的快照（快照子文档里的历史画笔只能引用更早的），以及
  /// **降噪的做法**（[denoiseMode]）——快照（或它能引用的更早的快照）带降噪时，它在这一层上的像素随做法变
  /// （拖动途中在这一层上直接降噪，正式的渲染从全尺寸缩小；全尺寸的像素没到时也只能在这一层上）。
  /// 当前文档自己不带降噪时底图的键里没有做法（[TileKeyer.baseKeyOf]），所以要记在这里：不然拖动途中 / 备料
  /// （`prewarmIntermediates`）/ 像素到来之前算出的历史画笔补丁，会被之后正式的渲染按同一个键取走
  int _snapshotKey(EditDocument doc, NodeId id) {
    final snap = doc.snapshots[id];
    if (snap is! HistorySnapshot) return 0;
    final earlier = [
      for (final e in doc.snapshots.values)
        if (e is HistorySnapshot && e.at.isBefore(snap.at)) e,
    ];
    final denoises = DocGraphBuilder.denoises(snap.develop) || earlier.any((e) => DocGraphBuilder.denoises(e.develop));
    return retouchKey([
      'snapshot',
      snap.fp,
      [for (final e in earlier) e.fp],
      if (denoises) denoiseMode,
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

  /// 规范层的一块 [r] 放不放得进一张纹理：宽图一个像素占两个纹素；源图的区域要向外对齐（[_levelRegion]），降噪的先
  /// 对齐一次、再多读一圈（[_canonRegionOf]；[denoise]：快照的降噪）。整层放得下时哪一块都放得下
  bool _canonFits(TileRect r, [DocDenoiseNode? denoise]) {
    final n = denoise ?? _denoiseNode;
    final read = n == null ? r : _snapOut(r, _kDenoisedAlign).inflate(DenoisePlan.of(n, denoiseLodScale).halo);
    final up = _snapOut(read, _kSourceRegionAlign).intersect(_canonLayer);
    return GpuLimits.fits(wide ? up.width * 2 : up.width, up.height);
  }

  /// 几个矩形合起来读的 [r] 太大：不合着备这一块（[prepareCanonRegion] 改读整层）
  static bool _canonTooLarge(TileRect r) =>
      r.area > kWarpInputMaxPixels || r.width > kWarpInputMaxEdge || r.height > kWarpInputMaxEdge;

  /// 要画的 [items]（[rectOf]：输出层的矩形）分成几批，每批各备一次规范层的区域（[prepareCanonRegion]），批与批之间
  /// [endBatch]。整层放得进一张纹理时就是一批：合起来太大时它读整层。放不下时（很宽的照片；宽图一个像素占两个纹素，
  /// 早一半就放不下）读不了整层，每批合起来的区域不超过 [kWarpInputMaxPixels] 个纹素。批里、批与批之间照给的顺序
  List<List<T>> canonBatches<T>(
    List<DocNode> nodes,
    List<T> items,
    TileRect Function(T item) rectOf,
    TileRect layer,
  ) {
    if (items.length < 2 || _canonFits(_canonLayer)) return [items];
    final batches = <List<T>>[];
    final reads = <TileRect?>[];
    for (final item in items) {
      final r = keys.canonReads(withHalo(nodes, rectOf(item), layer));
      var at = -1;
      if (r != null) {
        at = reads.indexWhere((u) {
          if (u == null) return false;
          final both = u.expandToInclude(r);
          return !_canonTooLarge(both) && _canonFits(both) && (wide ? 2 : 1) * both.area <= kWarpInputMaxPixels;
        });
      }
      if (at < 0) {
        batches.add([item]);
        reads.add(r);
      } else {
        batches[at].add(item);
        reads[at] = reads[at]!.expandToInclude(r!);
      }
    }
    return batches;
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
    // 这一批要精修的覆盖率区域读的导向图：并进 R0 一起备（一批只拼、只降噪一次）
    final guide = _guideUnion(nodes);
    if (outRects.isEmpty && guide == null) {
      // `warp` 之后的图都从缓存里取到了：这次不需要规范层
      _setCanon(null);
      _canonRect = null;
      return;
    }
    TileRect? r0;
    for (final out in outRects) {
      final r = keys.canonReads(withHalo(nodes, out, outLayer));
      if (r == null) {
        r0 = layer;
        break;
      }
      r0 = r0 == null ? r : r0.expandToInclude(r);
    }
    // 整层放不进一张纹理时读不了它，还是只读这一块
    if (outRects.isNotEmpty && (r0 == null || _canonTooLarge(r0) && _canonFits(layer))) r0 = layer;
    if (guide != null && r0 != layer) {
      final u = r0 == null ? guide : r0.expandToInclude(guide);
      if (!_canonTooLarge(u) && _canonFits(u)) r0 = u;
    }
    if (r0 == null) {
      // 只有导向图要、合起来又太大：这里不备，精修时单独取（[_guideOn]）
      _setCanon(null);
      _canonRect = null;
      return;
    }
    ex._ran(DocNodeKind.source);
    if (prefix <= 1) {
      // 只有源图：整层的图本来就有时直接用它（不另拼）；全尺寸只在内存里时只上传 R0
      final s = await _sourceOn(r0.intersect(layer));
      _setCanon(s.image);
      _canonRect = s.rect == layer ? null : s.rect;
      return;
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
  ///
  /// [only]：只拼它选中的单元（别的当作不存在；选中的单元自己的依赖照常）。实时会话的检查点用（`LiveSession`）：
  /// 一笔修饰落笔前的内容不含它所在的层末尾的混合补丁，等等。[knownPlan]：[doc] 的计划已经建好了时给
  Future<({ui.Image image, TileRect rect})> _canonRegionOf(
    EditDocument doc,
    List<DocNode> prefix,
    TileRect r0, {
    bool Function(RetouchUnit u)? only,
    RetouchPlan? knownPlan,
  }) async {
    final layer = TileRect(0, 0, canonFrame.width, canonFrame.height);
    final denoise = prefix.whereType<DocDenoiseNode>().firstOrNull;
    // 主文档的计划一次渲染里只建一次；快照子文档各建各的
    final plan =
        knownPlan ?? (identical(doc, this.doc) ? (this.plan ?? _planFor(doc, prefix)) : _planFor(doc, prefix));
    final units = plan.units;

    // 要用的补丁：缓存里有的先取出来（这一批里钉住），其余的按下标顺序算
    final patches = <int, ui.Image>{};
    try {
      final toCompute = <int>[];
      final need = plan.needed(
        [r0],
        have: patchCache ? (u) => cache!.contains(CacheKind.patch, u.key) : null,
        where: only,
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
      // 源图也只取要的那一块（[_sourceOn]：整层的图本来就有时给的就是整层）
      final ui.Image base;
      final TileRect baseRect;
      var d = r0;
      if (!batched) {
        for (final i in toCompute) {
          final u = units[i];
          d = d.expandToInclude(u.rect);
          if (u.read != null) d = d.expandToInclude(u.read!);
        }
      }
      d = d.intersect(layer);
      // 外包放不进一张纹理：和分批画时一样只取 R0，够不着的单元各取一小块
      if (!_canonFits(d, denoise)) d = r0;
      if (denoise == null) {
        final s = await _sourceOn(d);
        base = s.image;
        baseRect = s.rect;
      } else {
        // 降噪后的底图是整层上逐像素的确定函数：按区域留在缓存里，包住要的区域的一块直接用
        // （加一笔修饰、平移一点时不再重新降噪）
        final cacheable = checkpoints && d.area <= DocRenderExecutor.kDenoisedCacheMaxPixels;
        final found = cacheable ? cache!.findRegion(CacheKind.denoised, plan.baseKey, d, guest: guest) : null;
        if (found != null) {
          _canonUsed.add((CacheKind.denoised, found.key));
          base = found.image;
          baseRect = found.rect;
        } else {
          // 向外对齐：下一次要的区域稍有不同时也能包住
          final dr = cacheable ? _snapOut(d, _kDenoisedAlign).intersect(layer) : d;
          ex._ran(DocNodeKind.denoise);
          var img = await _denoiseOn(denoise, dr);
          // 「全尺寸降噪再缩小」的结果在 _denoisedFromFull 里已经留进缓存了
          if (cacheable && denoiseMode != 1) {
            img = await detachImage(img);
            final regionKey = contentKey(['denoised', plan.baseKey, dr.left, dr.top, dr.right, dr.bottom]);
            _canonUsed.add((CacheKind.denoised, regionKey));
            storeRegion(CacheKind.denoised, regionKey, plan.baseKey, dr, img.clone());
          }
          base = img;
          baseRect = dr;
        }
      }

      var baseOwned = true;
      try {
        for (final i in toCompute) {
          await step();
          final u = units[i];
          // 这个单元要的底图：写的矩形和读的矩形。离得太远、一张纹理放不下两个的外包时分开取
          final pieces = <ui.Image>[];
          Future<({ui.Image image, TileRect rect})> baseOn(TileRect need) async {
            if (baseRect.contains(need)) return (image: base, rect: baseRect);
            // 分批画时底图只盖住 R0：这个单元单独取一小块（降噪过的，或者源图的），用完就放
            final s = denoise == null ? await _sourceOn(need) : (image: await _denoiseOn(denoise, need), rect: need);
            pieces.add(s.image);
            return s;
          }

          ui.Image img;
          try {
            final rect = u.rect.intersect(layer), read = u.read?.intersect(layer);
            final both = read == null ? rect : rect.expandToInclude(read);
            final apart = read != null && !_canonFits(both, denoise);
            final b = await baseOn(apart ? rect : both);
            img = u.isMix
                ? await _mixPatch(u, units, patches, b.image, b.rect)
                : await _strokePatch(
                    doc,
                    plan,
                    u,
                    patches,
                    b.image,
                    b.rect,
                    readFrom: apart ? await baseOn(read) : null,
                  );
          } finally {
            for (final piece in pieces) {
              piece.dispose();
            }
          }
          ex.debugPatchesComputed++;
          if (patchCache) {
            // 补丁要留到以后的渲染：另存成独立的图（rasterizePass 第 3 条）
            img = await detachImage(img);
            store(CacheKind.patch, u.key, img.clone(), priority: CachePriority.normal);
          }
          patches[i] = img;
        }
        final over = only == null
            ? plan.overlapping(r0)
            : [for (final i in plan.overlapping(r0)) if (only(units[i])) i];
        if (over.isEmpty && baseRect.contains(r0)) {
          // 没有补丁碰到 R0：就是底图
          baseOwned = false;
          return (image: base, rect: baseRect);
        }
        return (image: await _composite(r0, over, units, patches, base, baseRect), rect: r0);
      } finally {
        if (baseOwned) base.dispose();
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
  ) => drawToRect(rect, (c) => _drawUnder(c, deps, units, patches, base, baseRect), wide: wide);

  /// 在层的坐标上画底图和 [deps] 的补丁（逐字节复制：整数位置、最近邻、src）
  static void _drawUnder(
    ui.Canvas c,
    List<int> deps,
    List<RetouchUnit> units,
    Map<int, ui.Image> patches,
    ui.Image base,
    TileRect baseRect,
  ) {
    drawPixels(c, base, baseRect);
    for (final d in deps) {
      drawPixels(c, patches[d]!, units[d].rect);
    }
  }

  /// 层里 [rect] 上先画 [under]（这一笔之前的内容），再画 [s] 这一笔（裁到 [clip]）；别的参数见 [RetouchPaintContext]
  Future<ui.Image> _paintStroke(
    TileRect rect,
    RetouchStroke s, {
    required void Function(ui.Canvas c) under,
    required ui.Image input,
    required TileRect inputRect,
    required TileRect? clip,
    required Future<RetouchSnapshotImage?> Function(NodeId id, TileRect rect) snapshot,
    required Future<List<ui.Image>> Function(RetouchStroke s, Future<List<ui.Image>> Function() compute)? membranes,
    bool deferred = false,
    StrokeFold? fold,
  }) async {
    final kept = <ui.Image>[];
    try {
      return await drawToRect(rect, wide: wide, deferred: deferred, (canvas) async {
        under(canvas);
        final ctx = RetouchPaintContext(
          shaders: shaders,
          rasterizer: ex._raster,
          canvas: canvas,
          input: input,
          inputRect: inputRect,
          frame: canonFrame,
          sourcePixels: _sourcePixels,
          clip: clip,
          snapshot: snapshot,
          membranes: membranes,
          deferred: deferred,
          fold: fold,
          under: wide ? (r) => drawToRect(r, under, wide: true, deferred: deferred) : null,
          keepAlive: kept,
        );
        await retouchRuntimeFor(s.toolId)!.paint(ctx, s);
      });
    } finally {
      for (final img in kept) {
        img.dispose();
      }
    }
  }

  /// 层里 [rect] 上：[under] 之上按 [opacity] 混进 [over]（[rect] 那么大）。给了 [on]、[around] 时结果是 [on] 那么大，
  /// [rect] 之外是 [around]
  Future<ui.Image> _mixOver(
    TileRect rect,
    void Function(ui.Canvas c) under,
    ui.Image over,
    double opacity, {
    TileRect? on,
    void Function(ui.Canvas c)? around,
    bool deferred = false,
  }) async {
    if (!wide) {
      return drawToRect(on ?? rect, deferred: deferred, (c) {
        around?.call(c);
        c.clipRect(rect.toRect(), doAntiAlias: false);
        under(c);
        drawPixels(c, over, rect, blend: ui.BlendMode.srcOver, opacity: opacity);
      });
    }
    final below = await drawToRect(rect, under, wide: true, deferred: deferred);
    final all = await drawToImage(1, 1, (c) => c.drawColor(const ui.Color(0xFFFFFFFF), ui.BlendMode.src));
    final ui.Image mixed;
    try {
      mixed = await mixWide(shaders, below, over, all, opacity: opacity, deferred: deferred);
    } finally {
      below.dispose();
      all.dispose();
    }
    if (on == null) return mixed;
    try {
      return await drawToRect(on, wide: true, deferred: deferred, (c) {
        around?.call(c);
        drawPixels(c, mixed, rect);
      });
    } finally {
      mixed.dispose();
    }
  }

  /// 一笔（或它的一块）的补丁：[RetouchUnit.rect] 上先画这一笔之前的状态（底图 + [RetouchUnit.dst]），再按整层
  /// 时同样的画法画这一笔；它读的段输入是底图 + [RetouchUnit.src] 拼在 [RetouchUnit.read] 上（没有更早的段
  /// 碰到读取区域时直接读底图）。[readFrom]：读的那一块底图是单独取的（包住 [RetouchUnit.read]）
  Future<ui.Image> _strokePatch(
    EditDocument doc,
    RetouchPlan plan,
    RetouchUnit u,
    Map<int, ui.Image> patches,
    ui.Image base,
    TileRect baseRect, {
    ({ui.Image image, TileRect rect})? readFrom,
  }) async {
    final s = u.stroke!;
    final read = u.read;
    final from = readFrom ?? (image: base, rect: baseRect);
    ui.Image? srcImage;
    if (read != null && (u.src.isNotEmpty || !from.rect.contains(read))) {
      srcImage = await _composite(read, u.src, plan.units, patches, from.image, from.rect);
    }
    try {
      return await _paintStroke(
        u.rect,
        s,
        under: (c) => _drawUnder(c, u.dst, plan.units, patches, base, baseRect),
        input: srcImage ?? from.image,
        inputRect: srcImage != null ? read! : from.rect,
        clip: u.piece ? u.rect : null,
        snapshot: (id, rect) => _snapshotRegion(doc, id, rect),
        membranes: (_, compute) => _membranesFor(u.membraneKey, compute),
      );
    } finally {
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
      return await _mixOver(
        u.rect,
        (c) => _drawUnder(c, u.dst, units, patches, base, baseRect),
        after,
        u.mixOpacity!,
      );
    } finally {
      after.dispose();
    }
  }

  /// H1（按区域）：快照在同一个 frame 上的 retouched 图里包住 [rect] 的一块，同样按区域算（快照子文档的补丁）
  Future<RetouchSnapshotImage?> _snapshotRegion(EditDocument doc, NodeId id, TileRect rect) async {
    final s = _snapshotDoc(doc, id);
    if (s == null) return null;
    final r = await _canonRegionOf(s.doc, s.prefix, rect);
    _regionKeep.add(r.image);
    return (image: r.image, rect: r.rect);
  }

  /// 快照 [id] 的子文档（只有降噪和修饰层；它里面的历史画笔只能引用更早的快照）和它的规范空间节点；快照缺失、
  /// 读不懂时为 null
  ({EditDocument doc, List<DocNode> prefix})? _snapshotDoc(EditDocument doc, NodeId id) {
    final sub = doc.snapshotDocument(id);
    if (sub == null) return null;
    return (doc: sub, prefix: DocGraphBuilder.build(sub).nodesFor(DocTap.retouched));
  }

  // ── 实时会话：修饰笔画在规范空间的检查点和每帧的内容（阶段 7c，`LiveSession`）──

  TileRect get _canonLayer => TileRect(0, 0, canonFrame.width, canonFrame.height);

  /// 「[plan] 的底图 + [only] 选中的单元」在层里 [region] 上的合成图的内容键（底图的键、区域、选中的单元的键）。
  /// 整层、全部单元时就是整图渲染存整层修饰结果的那个键（`TileKeyer.canonKey(null)`）：适应窗口时基层渲染放好的
  /// 那一张直接能用，会话晋升时按它存回去的也就是下一次整图渲染要的
  int canonImageKey(RetouchPlan plan, TileRect region, bool Function(RetouchUnit u)? only) {
    final sel = [
      for (final i in plan.overlapping(region))
        if (only == null || only(plan.units[i])) plan.units[i].key,
    ];
    if (region == _canonLayer && sel.length == plan.units.length) return contentKey(['canon', plan.baseKey, sel]);
    return contentKey(['canonImage', plan.baseKey, region.left, region.top, region.right, region.bottom, sel]);
  }

  /// 底图（源图的规范层，或它降噪之后）包住 [d] 的一块：**只从缓存取**（不碰 GPU）；没有时为 null。
  /// 与 [_canonRegionOf] 取底图的那一段查的是同样的条目
  _CanonImage? _baseRegionCached(DocDenoiseNode? denoise, int baseKey, TileRect d) {
    if (!checkpoints) return null;
    final layer = _canonLayer;
    if (denoise != null) {
      final found = cache!.findRegion(CacheKind.denoised, baseKey, d, guest: guest);
      if (found == null) return null;
      _canonUsed.add((CacheKind.denoised, found.key));
      return _CanonImage(found.image, found.rect, (CacheKind.denoised, found.key));
    }
    if (source.imageRect == layer) return _CanonImage(source.image!.clone(), layer, null);
    final levelKey = DocRenderExecutor._levelKey(source, layer.width, layer.height);
    final level = fetch(CacheKind.sourceLevel, levelKey);
    if (level != null) return _CanonImage(level, layer, (CacheKind.sourceLevel, levelKey));
    final found = cache!.findRegion(CacheKind.sourceLevel, levelKey, d, guest: guest, forSnapshot: _outer != null);
    if (found == null) return null;
    _canonUsed.add((CacheKind.sourceLevel, found.key));
    return _CanonImage(found.image, found.rect, (CacheKind.sourceLevel, found.key));
  }

  /// [plan] 的「底图 + [only] 选中的单元」在层里包住 [region] 的一块：**只从缓存取**（不碰 GPU、不等）；没有时为
  /// null。没有选中的单元碰到 [region] 时就是底图的一块（可以更大）
  _CanonImage? canonImageCached(
    RetouchPlan plan,
    DocDenoiseNode? denoise,
    TileRect region,
    bool Function(RetouchUnit u)? only,
  ) {
    if (!checkpoints) return null;
    final any = plan.overlapping(region).any((i) => only == null || only(plan.units[i]));
    if (!any) return _baseRegionCached(denoise, plan.baseKey, region);
    final key = canonImageKey(plan, region, only);
    final hit = fetch(CacheKind.retouched, key);
    return hit == null ? null : _CanonImage(hit, region, (CacheKind.retouched, key));
  }

  /// [canonImageCached] 的现算版：缺的补丁、底图照常算、照常进缓存；合成出来的图另存成独立的图，按内容键放进
  /// 缓存（`CacheKind.retouched`）。[doc] / [prefix]：[plan] 是哪份文档的（主文档，或者快照的子文档）。
  /// [wholeLayer]：[region] 是整层、选中的是全部单元时怎么算——整层那条路（每段一个整层 pass）比一个单元一个补丁
  /// 便宜得多，它自己按同一个键进缓存；返回的图归调用方
  Future<_CanonImage> canonImage(
    EditDocument doc,
    List<DocNode> prefix,
    RetouchPlan plan,
    TileRect region,
    bool Function(RetouchUnit u)? only, {
    Future<ui.Image> Function()? wholeLayer,
  }) async {
    final denoise = prefix.whereType<DocDenoiseNode>().firstOrNull;
    final cached = canonImageCached(plan, denoise, region, only);
    if (cached != null) return cached;
    final selected = plan.overlapping(region).where((i) => only == null || only(plan.units[i])).length;
    if (selected > 0 && wholeLayer != null && region == _canonLayer && selected == plan.units.length) {
      final img = await wholeLayer();
      return _CanonImage(img, region, checkpoints ? (CacheKind.retouched, canonImageKey(plan, region, only)) : null);
    }
    final r = await _canonRegionOf(doc, prefix, region, only: only, knownPlan: plan);
    // 没有选中的单元碰到这一块：就是底图（它自己按区域在缓存里；这里不知道是哪一个条目）
    if (selected == 0) return _CanonImage(r.image, r.rect, null);
    assert(r.rect == region);
    final img = await detachImage(r.image);
    if (!checkpoints) return _CanonImage(img, region, null);
    final key = canonImageKey(plan, region, only);
    store(CacheKind.retouched, key, img.clone());
    return _CanonImage(img, region, (CacheKind.retouched, key));
  }

  /// 整层的修饰结果（[prepareCanon]：照常查、照常进缓存），交给调用方（独立的图）
  Future<ui.Image> wholeCanon() async {
    await prepareCanon(nodes);
    final img = _canon!;
    _canon = null;
    // 有检查点时 [prepareCanon] 已经另存过；只有源图一个节点时是源图那一层的一份（不用另存）
    return checkpoints || _retouchPrefix(nodes) <= 1 ? img : await detachImage(img);
  }

  /// 整层渲染留在这个执行状态里的图（快照的整层结果、层的输入）放掉：实时会话在落笔前的文档的那个执行状态上
  /// 备过整层的检查点之后调用（那个执行状态留到会话结束）
  void dropWholeLayerLeftovers() {
    for (final img in _snapshots.values) {
      img?.dispose();
    }
    _snapshots.clear();
    _layerInput?.dispose();
    _layerInput = null;
  }

  /// [liveRetouchRegion] 能不能只靠 [lr] 里备好的图把 [q] 画出来：不用现拼（层不透明度 < 1 而这一层原来就有单元；
  /// 与上一段同段而上一段的单元碰到它读的那一块），它读的那一块也在备好的范围里。松手之后在后台把规范空间那一侧
  /// 存回去时先问（那时落笔前的文档的执行状态已经放掉，现拼不了）
  bool liveRetouchReady(_LiveRetouch lr, TileRect q, RetouchStroke rs) {
    final before = lr.before;
    if (before == null || !before.rect.contains(q)) return false;
    if (lr.opacity < 1 && (lr.hasMixUnits || lr.hasLayerUnits)) return false;
    final cov = retouchCoverageRect(rs.stroke, canonFrame, halo: lr.rt.coverageHalo(rs.stroke));
    // 修复：整笔在它的整个覆盖率矩形上画（膜是整笔求的，不能裁）
    if (lr.rt.hasMembranes && cov != null && !q.contains(cov)) return false;
    final w = cov?.intersect(q);
    if (w == null || w.isEmpty) return true;
    final read = lr.rt.readPixels(rs, w, canonFrame);
    if (read == null) return true;
    if (!retouchStartsNewSegment(lr.lastSegTargets, rs) && lr.lastSegRects.any((r) => r.overlaps(read))) return false;
    return (lr.src ?? before).rect.contains(read);
  }

  /// 层里 [q] 上「[lr] 记着的落笔前的内容 + [rs]（涂抹中的这一笔，到目前为止的整笔）」：把「落笔前的文档 + 这一笔」
  /// 的规范空间节点在 [q] 上的结果，与整层渲染、按区域渲染在这一块上的像素逐位相同。图是 [q] 那么大，归调用方。
  ///
  /// 做法与 [_strokePatch] / [_mixPatch] 相同，只是画布是 [q]、这一笔裁到 [q]（等于它的一块，`RetouchUnit.piece`），
  /// 这一笔之前的内容、它读的段输入都从 [lr] 里合成好的图取：
  /// - 画布上先是这一笔之前的内容（[_LiveRetouch.before]：底图 + 除了这一层末尾的混合补丁之外的全部单元），再照
  ///   工具自己的画法画这一笔；
  /// - 它读的段输入：这一帧它与这一层的上一段同段（[retouchStartsNewSegment] 为 false）、而上一段的单元的像素矩形
  ///   又碰到它读的那一块时，段输入不含上一段的单元，在它读的那一块上现拼（粗的层上才有：C 里不相交而像素矩形
  ///   相交）；别的时候「全部单元」在它读的那一块上与段输入是同样的内容，直接用合成好的图；
  /// - 这一层的不透明度 < 1：再按层的不透明度与层输入混合（只在这一笔的覆盖率矩形里；别处是落笔前的内容，含这一层
  ///   原有的混合补丁）。这一层原来就有单元时，层输入和落笔前的最终内容每帧现拼（没有界面能把修饰层调成半透明，
  ///   只会从文件里来）。
  ///
  /// [deferred]：pass 不等提交（涂抹中的帧）。现拼的那几种情形照常等。[fold]：这一笔已经定下来的那些块折好的结果
  /// （逐帧画的仿制、历史画笔；存回去的那一份从头画，不给）
  ///
  /// **修复类的工具**（膜是整笔求的）：[q] 要包住这一笔的整个覆盖率矩形——这一笔不能裁。每次更新在覆盖率矩形上算
  /// 一次（[liveHealPatch]），各块的内容从那一张拼（[liveHealRegion]）。[membranes]：交给工具的膜的回调
  /// （`RetouchPaintContext.membranes`）
  Future<ui.Image> liveRetouchRegion(
    _LiveRetouch lr,
    TileRect q,
    RetouchStroke rs, {
    required bool deferred,
    StrokeFold? fold,
    Future<List<ui.Image>> Function(RetouchStroke s, Future<List<ui.Image>> Function() compute)? membranes,
  }) async {
    final rt = lr.rt;
    final before = lr.before!;
    if (!before.rect.contains(q)) {
      throw StateError('实时会话：规范层的 $q 不在备好的 ${before.rect} 之内');
    }
    final brun = lr.base.run;
    final cov = retouchCoverageRect(rs.stroke, canonFrame, halo: rt.coverageHalo(rs.stroke));
    if (rt.hasMembranes && cov != null && !q.contains(cov)) {
      throw StateError('实时会话：修复的一笔要在它的整个覆盖率矩形 $cov 上画，$q 包不住');
    }
    final w = cov?.intersect(q);
    final mixed = lr.opacity < 1;
    // 这一笔之外的地方：落笔前的文档的内容
    final ownFinal = mixed && lr.hasMixUnits ? await brun._canonRegionOf(brun.doc, brun._prefixNodes, q) : null;
    if (ownFinal != null) ex.debugLiveComposes++;
    final finalImage = ownFinal?.image ?? before.image;
    final finalRect = ownFinal?.rect ?? before.rect;
    ({ui.Image image, TileRect rect})? ownSrc, ownIn;
    try {
      if (w == null || w.isEmpty) return await cropRegion(finalImage, finalRect, q, deferred: deferred);
      var input = before.image;
      var inputRect = before.rect;
      final read = rt.readPixels(rs, w, canonFrame);
      if (read != null) {
        if (!retouchStartsNewSegment(lr.lastSegTargets, rs) && lr.lastSegRects.any((r) => r.overlaps(read))) {
          ownSrc = await brun._canonRegionOf(brun.doc, brun._prefixNodes, read, only: lr.srcJoin);
          ex.debugLiveComposes++;
          input = ownSrc.image;
          inputRect = ownSrc.rect;
        } else {
          final s = lr.src ?? before;
          input = s.image;
          inputRect = s.rect;
        }
        if (!inputRect.contains(read)) {
          throw StateError('实时会话：这一笔读的 $read 不在备好的 $inputRect 之内');
        }
      }
      // 层里 [r] 上：这一笔之前的内容，再画这一笔（裁到 [r]）
      final snap = lr.snap;
      Future<ui.Image> strokeOn(TileRect r) => _paintStroke(
        r,
        rs,
        under: (c) => drawPixels(c, before.image, before.rect),
        input: input,
        inputRect: inputRect,
        clip: r,
        snapshot: (_, _) async => snap == null ? null : (image: snap.image, rect: snap.rect),
        membranes: membranes,
        deferred: deferred,
        fold: fold,
      );

      if (!mixed) return await strokeOn(q);
      // 层的不透明度：mix(层输入, 层结果, opacity)，只在这一笔的覆盖率矩形里（与 [_mixPatch] 同一种画法）
      final result = await strokeOn(w);
      try {
        if (lr.hasLayerUnits) {
          ownIn = await brun._canonRegionOf(brun.doc, brun._prefixNodes, w, only: lr.otherLayers);
          ex.debugLiveComposes++;
        }
        final inImage = ownIn?.image ?? before.image;
        final inRect = ownIn?.rect ?? before.rect;
        return await _mixOver(
          w,
          (c) => drawPixels(c, inImage, inRect),
          result,
          lr.opacity.clamp(0.0, 1.0),
          on: q,
          around: (c) => drawPixels(c, finalImage, finalRect),
          deferred: deferred,
        );
      } finally {
        result.dispose();
      }
    } finally {
      ownFinal?.image.dispose();
      ownSrc?.image.dispose();
      ownIn?.image.dispose();
    }
  }

  /// 修复类的一笔 [rs]（到目前为止的整笔）在它的**整个覆盖率矩形**上的补丁：「[lr] 记着的落笔前的内容 + 这一笔」，
  /// 连同求出来的两张膜。这一笔的覆盖率矩形与规范层不相交时为 null。图归调用方（[_HealPatch.dispose]）。
  ///
  /// 就是 [liveRetouchRegion] 在覆盖率矩形上的结果——与冷渲染里这一笔的补丁（[_strokePatch]）逐位相同：同一个矩形、
  /// 同样的画法，它读的段输入与那里是同样的内容（[liveRetouchRegion] 的说明）。备好的范围要包住覆盖率矩形和它读的
  /// 那一块（`_LiveRetouch.cover`）。
  ///
  /// [deferred]：膜和补丁的 pass 都不等提交（「每一帧都算」的那种节奏）；默认照常等——一次更新几十个 pass，等着做
  /// 帧才插得进去（`rasterizePass`）
  Future<_HealPatch?> liveHealPatch(_LiveRetouch lr, RetouchStroke rs, {bool deferred = false}) async {
    final cov = retouchCoverageRect(rs.stroke, canonFrame, halo: lr.rt.coverageHalo(rs.stroke));
    if (cov == null) return null;
    final kept = <ui.Image>[];
    final composes = ex.debugLiveComposes;
    try {
      final image = await liveRetouchRegion(
        lr,
        cov,
        rs,
        deferred: deferred,
        membranes: (_, compute) async {
          ex.debugLiveMembranes++;
          final pair = await compute();
          kept.addAll([for (final m in pair) m.clone()]);
          return pair;
        },
      );
      return _HealPatch(
        rs.stroke,
        cov,
        image,
        kept,
        // 层不透明度 < 1（这一张是混合之后的内容）、现拼过段输入 / 层输入：不是这一笔的单元的补丁
        asUnit: lr.opacity >= 1 && ex.debugLiveComposes == composes,
      );
    } catch (_) {
      for (final m in kept) {
        m.dispose();
      }
      rethrow;
    }
  }

  /// 层里 [q] 上「[lr] 记着的落笔前的内容 + 修复的这一笔」：落笔前的内容盖上这一笔的补丁（[_LiveRetouch.heal]，
  /// 这一次更新算好的；逐字节拷贝，与冷渲染把补丁拼进区域是同一种画法）。图是 [q] 那么大，归调用方
  Future<ui.Image> liveHealRegion(_LiveRetouch lr, TileRect q, {required bool deferred}) async {
    final before = lr.before!;
    if (!before.rect.contains(q)) {
      throw StateError('实时会话：规范层的 $q 不在备好的 ${before.rect} 之内');
    }
    final brun = lr.base.run;
    final patch = lr.heal;
    // 补丁之外的地方：落笔前的文档的内容（这一层原来就有混合补丁时现拼，见 [liveRetouchRegion]）
    final ownFinal = lr.opacity < 1 && lr.hasMixUnits ? await brun._canonRegionOf(brun.doc, brun._prefixNodes, q) : null;
    if (ownFinal != null) ex.debugLiveComposes++;
    final finalImage = ownFinal?.image ?? before.image;
    final finalRect = ownFinal?.rect ?? before.rect;
    try {
      if (patch == null || !patch.rect.overlaps(q)) return await cropRegion(finalImage, finalRect, q, deferred: deferred);
      return await drawToRect(q, wide: wide, deferred: deferred, (c) {
        drawPixels(c, finalImage, finalRect);
        drawPixels(c, patch.image, patch.rect);
      });
    } finally {
      ownFinal?.image.dispose();
    }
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
        cropped = await cropRegion(
          canon,
          inRect ?? TileRect(0, 0, canonFrame.width, canonFrame.height),
          need,
          deferred: deferPasses,
        );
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
        deferred: deferPasses,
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
    if ((_outer ?? this)._exporting) {
      if (lutA == null && p.lutNameA.isNotEmpty && p.lutIntensityA != 0) throw LutMissingException(p.lutNameA);
      if (lutB == null && p.lutNameB.isNotEmpty && p.lutIntensityB != 0) throw LutMissingException(p.lutNameB);
    }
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

  Future<ui.Image> _develop(DocDevelopNode n, ui.Image input, TileRect rect, {bool dither = true}) async {
    final assets = await _developAssets(n.params);
    final u = NamedUniforms.of(shaders, ShaderId.develop, wide: wide);
    applyDocDevelopUniforms(
      u: u,
      renderSize: ui.Size(rect.width.toDouble(), rect.height.toDouble()),
      params: n.params,
      // 颗粒在输出 L0 全局坐标上：这个矩形左上角的 L0 位置
      placement: GrainPlacement(
        originX: rect.left * lodScale,
        originY: rect.top * lodScale,
        lodScale: lodScale,
        refHeight: n.grainRefHeight.toDouble(),
      ),
      layerLeft: rect.left,
      layerTop: rect.top,
      dither: dither,
      image: input,
      lutTexture: assets.lutA,
      lutSize: assets.lutSizeA,
      lutTextureB: assets.lutB,
      lutSizeB: assets.lutSizeB,
      curveTexture: assets.curve,
    );
    return passToImage(u, rect.width, rect.height, deferred: deferPasses);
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
        deferred: deferPasses,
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
    final abs = region.shift(_covBounds.left, _covBounds.top);
    final refine = keys.refineOf(c);
    final cov = refine == null ? await _coverageOn(c, abs) : await _refinedOn(refine, abs);
    final r = cov.rect.shift(-_covBounds.left, -_covBounds.top);
    final all = r == TileRect(0, 0, _covBounds.width, _covBounds.height);
    return (image: cov.image, rect: all ? null : r);
  }

  /// 与规范层像素网格上的矩形 [abs] 相交的笔画（文档顺序）：外包与它相交，外扩抗锯齿边再加 1 个像素
  /// （只要求保守：多给的笔画在这个矩形里的贡献恰好是 0）
  List<Stroke> _strokesIn(BrushComponent c, TileRect abs) {
    final index = _strokeIndex[c.id.value] ??= StrokeIndex.of(c, c.strokes);
    return index.query(_strokeQueryRect(abs));
  }

  /// [_strokesIn]，不经过执行状态（规范层的 frame 是 [frame]）
  static List<Stroke> _strokesOn(RasterFrame frame, BrushComponent c, TileRect abs) =>
      StrokeIndex.of(c, c.strokes).query(_queryRectOn(frame, abs));

  ui.Rect _strokeQueryRect(TileRect abs) => _queryRectOn(canonFrame, abs);

  /// 一笔碰不碰得到规范层像素网格上的矩形 [abs]
  bool Function(Stroke) _touching(TileRect abs) {
    final q = _strokeQueryRect(abs);
    return (s) {
      final b = s.bounds;
      return b != null && b.left <= q.right && b.right >= q.left && b.top <= q.bottom && b.bottom >= q.top;
    };
  }

  /// 一笔的外包之外还算碰得到的像素：抗锯齿边再加 1 个
  static const _kStrokeReach = kStrokeAaPx + 1;

  static ui.Rect _queryRectOn(RasterFrame frame, TileRect abs) {
    const pad = _kStrokeReach;
    final lo = frame.fromPixel(Vec2(abs.left - pad, abs.top - pad));
    final hi = frame.fromPixel(Vec2(abs.right + pad, abs.bottom + pad));
    return ui.Rect.fromLTRB(lo.x, lo.y, hi.x, hi.y);
  }

  /// 画笔组件 [c] 在规范层像素网格上的矩形 [need] 上的覆盖率：图（调用方释放）和它实际盖住的矩形（包住
  /// [need]）。这次渲染里同一块只算一次。
  ///
  /// 有缓存时（[CacheKind.coverage]，按区域存、按内容查，阶段 6 子步骤 g）先从缓存的区域拼：一块缓存的区域
  /// 与 [need] 相交的部分，只要它画过的笔画（限制在相交的那一块里）是现在这一块里的笔画的前缀就能用；
  /// 拼不满的地方单独光栅化；各块都还缺的末尾几笔在拼好的图上接着画。画一笔因此只补画那一笔，平移之后跨着
  /// 新旧两块区域画一笔也只补画两块之间的条带。改的是已经画好的一笔时见 [_patched]。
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
    final who = (lineage: DocRenderExecutor.coverageLineage(c, snapshot: snapshotOf), total: c.strokes.length);
    final out = await _coverageOf(now, need, who, gate: keys.gateOf(c));
    _covMemo[memoKey] = (image: out.image.clone(), rect: out.rect);
    return out;
  }

  /// 笔画 [now]（与 [need] 相交的，文档顺序）在 [need] 上的覆盖率：从缓存拼（见 [_coverageOn]），拼不出来时从头画。
  /// [under]：见 [CoverageRegion.under]
  Future<({ui.Image image, TileRect rect})> _coverageOf(
    List<Stroke> now,
    TileRect need,
    ({int lineage, int total}) who, {
    double? gate,
    bool under = false,
  }) async {
    final cached = checkpoints ? await _coverageFromCache(now, need, who, gate: gate, under: under) : null;
    if (cached != null) return cached;
    final img = await _drawTail(now, 0, need, who, gate: gate);
    return (image: _storing ? await _keepCoverage(now, need, img, who, gate: gate, under: under) : img, rect: need);
  }

  /// 光栅化出来的覆盖率放不放进缓存
  bool get _storing => checkpoints && storeIntermediates && storeCoverage;

  /// [_coverageOn] 为（[c]，[need]）留在备忘里的那一份放掉。执行状态留得很久的调用方（实时会话）拿到图之后调用：
  /// 备忘是给一次渲染里读同一块的几个矩形用的，留到会话结束就是一份不在缓存预算里的纹理
  void forgetCoverage(BrushComponent c, TileRect need) {
    _covMemo.remove((c.id.value, need))?.image.dispose();
  }

  // ── 颜色门（自动蒙版；`raster/stroke_gate.dart`）──

  /// 这次渲染的图里有没有带颜色门的画笔组件
  late final bool _gated = _gatedIn(nodes);

  static bool _gatedIn(List<DocNode> nodes) => nodes.any((n) => n is CoverageRasterNode && n.gate != null);

  /// 参照色取的那一层的 frame
  late final RasterFrame _refFrame = DocRenderExecutor.levelFrame(
    doc.source,
    autoMaskRefLevel(doc.source.width, doc.source.height),
  );

  /// 那一层的底图的键（[denoise]：文档的降噪节点）：文档之外决定 [_refKeyer] 的东西（[_keyerSig]）
  int _refSig(DocDenoiseNode? denoise) => TileKeyer.baseKeyOf(
    DocRenderExecutor.sourceKeyFor(source, _refFrame.width, _refFrame.height),
    _refFrame,
    denoise,
    denoiseMode: _denoiseModeOn(_levelOf(_refFrame)),
  );

  /// 渲染那一层的请求：这份文档修饰层之后的规范层。继承这次请求（是不是拖动途中、取消、让路），
  /// 降噪的做法因此按同一条规则定
  DocRenderRequest get _refRequest => DocRenderRequest(
    document: doc,
    purpose: DocPurpose.historySnapshot,
    source: source,
    canonicalFrame: _refFrame,
    transient: transient,
    isCancelled: cancelled,
    pause: pause,
    yielding: (_outer ?? this).yieldAtSteps,
  );

  /// 那一层的键的计算器
  late final TileKeyer _refKeyer = () {
    final p = ex._plan(_refRequest, doc, source: source, cache: null);
    try {
      return p.run.keys;
    } finally {
      p.run.disposeAll();
    }
  }();

  /// 那一层的内容键
  late final int _refLevelKey = (keys.refLevel ?? _refKeyer).canonKey(null);

  Uint8List? _refBytes;

  /// [_refLevelBytes]，只从缓存取
  Uint8List? get _cachedRefLevelBytes => _refBytes ??= cache?.refLevelBytes(_refLevelKey);

  /// 那一层的 RGBA8（宽照片的收成 8 位：比白亮的都当白）。按整层的内容键留在缓存里；没有时这次渲染自己渲染那一层、
  /// 读回（不等别的渲染）
  Future<Uint8List> _refLevelBytes() async {
    final hit = _cachedRefLevelBytes;
    if (hit != null) return hit;
    final r = await ex._render(cache: batched ? null : cache, priority: priority, _refRequest);
    final level = wide ? await _to8Bit(r.image) : r.image;
    final Uint8List bytes;
    try {
      final data = await level.toByteData(format: ui.ImageByteFormat.rawRgba);
      if (data == null) throw StateError('参照色那一层读不回来');
      bytes = data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
    } finally {
      level.dispose();
    }
    ex.debugRefLevelReads++;
    cache?.putRefLevelBytes(_refLevelKey, bytes);
    return _refBytes = bytes;
  }

  /// [strokes] 的参照色（记在笔画对象上）。有缺的才取那一层的字节，取到之后图里带门的组件的笔画一起算
  Future<Map<Stroke, Uint8List>> _refsOf(List<Stroke> strokes) async {
    final out = Map<Stroke, Uint8List>.identity();
    bool all() => strokes.every((s) {
      final refs = _StrokeRefs.find(s, keys.refKey(s));
      if (refs != null) out[s] = refs;
      return refs != null;
    });
    if (all()) return out;
    final bytes = await _refLevelBytes();
    for (final n in nodes) {
      if (n is! CoverageRasterNode || n.gate == null) continue;
      for (final s in n.component.strokes) {
        final k = keys.refKey(s);
        if (_StrokeRefs.find(s, k) != null) continue;
        _StrokeRefs.put(s, k, strokeRefColors(s.points, _refFrame, bytes));
        ex.debugRefPoints += s.points.length;
      }
    }
    all();
    return out;
  }

  /// 宽图收成 8 位；[image] 放掉
  Future<ui.Image> _to8Bit(ui.Image image) async {
    try {
      return await narrowImage(shaders, image);
    } finally {
      image.dispose();
    }
  }

  /// 颜色门用的导向图，这次渲染里留着（[_gateGuideOn]）
  ({ui.Image image, TileRect rect})? _gateGuide;

  void keepGateGuide(ui.Image image, TileRect rect) {
    _gateGuide?.image.dispose();
    _gateGuide = (image: image, rect: rect);
  }

  /// 颜色门的导向图：规范层在层里 [need] 上的内容（[_guideOn]），宽照片的收成 8 位（比白亮的都当白）。图归调用方，
  /// 可以比 [need] 大
  Future<({ui.Image image, TileRect rect})> _gateGuideOn(TileRect need) async {
    final kept = _gateGuide;
    if (kept != null && kept.rect.contains(need)) return (image: kept.image.clone(), rect: kept.rect);
    final g = await _guideOn(need);
    if (!wide) return g;
    final image = await _to8Bit(g.image);
    keepGateGuide(image.clone(), g.rect);
    return (image: image, rect: g.rect);
  }

  /// 带门的覆盖率区域还依赖的内容：容差、规范层在 [rect]（钳进层内）上的内容
  int _gateKey(double gate, TileRect rect) => contentKey([
    'covGate',
    gate,
    keys.canonKey(TileKeyer.gateGuideOn(rect, canonFrame.width, canonFrame.height)),
  ]);

  /// 带颜色门地光栅化 [strokes] 在 [rect] 上的覆盖率（容差 [tolerance]；[base] 的左上角在 [baseOrigin]）
  Future<ui.Image> _drawGated(
    List<Stroke> strokes,
    TileRect rect,
    double tolerance,
    ui.Image? base, [
    ui.Offset? baseOrigin,
  ]) async {
    assert(!deferPasses, '带颜色门的覆盖率不在实时会话每帧的执行状态里画：那里走 `LiveSession._liveCoverage`');
    final refs = await _refsOf(strokes);
    final w = canonFrame.width, h = canonFrame.height;
    final g = await _gateGuideOn(TileKeyer.gateGuideOn(rect, w, h));
    try {
      return await ex._raster.rasterizeGated(
        canonFrame,
        strokes,
        StrokeGate(
          guide: g.image,
          guideRect: g.rect.toRect(),
          layerRect: ui.Rect.fromLTWH(0, 0, w.toDouble(), h.toDouble()),
          tolerance: tolerance,
          refsOf: (s) => refs[s]!,
        ),
        base: base,
        baseOrigin: baseOrigin,
        region: rect.toRect(),
        checkpoint: step,
      );
    } finally {
      g.image.dispose();
    }
  }

  // ── 边缘感知（`edge_refine.dart`）──

  /// 这次渲染里算过的精修后的覆盖率（按组件 id 和它在规范层像素网格上的矩形）
  final _refineMemo = <(String, TileRect), ui.Image>{};

  /// 导向图里不出自手头的规范层的那一块（[_guideOn]），这次渲染里留着
  ({ui.Image image, TileRect rect})? _guideMemo;

  /// 带边缘感知的画笔组件（[n]）在规范层像素网格上的矩形 [need] 上精修后的覆盖率（图归调用方）。覆盖率和导向图各取
  /// 外扩支撑范围之后的那一块（[EdgeRefinePlan]）；这次渲染里同一块只算一次
  Future<({ui.Image image, TileRect rect})> _refinedOn(EdgeRefineNode n, TileRect need) async {
    assert(!deferPasses, '边缘感知不在实时会话每帧的执行状态里跑');
    final c = n.component;
    final memoKey = (c.id.value, need);
    final kept = _refineMemo[memoKey];
    if (kept != null) return (image: kept.clone(), rect: need);
    final grid = keys.refineGrid;
    final plan = EdgeRefinePlan(need, canonFrame.width, canonFrame.height, grid);
    final cov = await _coverageOn(c, plan.coverage);
    ui.Image? guide;
    try {
      final g = await _guideOn(plan.guide);
      guide = g.image;
      if (wide) guide = await _to8Bit(g.image);
      await step();
      ex._ran(DocNodeKind.edgeRefine);
      final out = await runEdgeRefine(
        shaders: shaders,
        out: need,
        grid: grid,
        params: EdgeRefineParams.of(n.refine),
        layerWidth: canonFrame.width,
        layerHeight: canonFrame.height,
        guide: guide,
        guideRect: g.rect,
        coverage: cov.image,
        coverageRect: cov.rect,
        checkpoint: step,
      );
      _refineMemo[memoKey] = out.clone();
      return (image: out, rect: need);
    } finally {
      cov.image.dispose();
      guide?.dispose();
    }
  }

  /// 规范层（源图 → 降噪 → 修饰层）在层里 [need] 上的内容，给边缘感知当导向图：图（归调用方）和它在层里的矩形
  /// （包住 [need]）。手头的规范层（整层，或者这一批合起来的那一块）盖得住时就是它；否则单独取，这次渲染里留着
  Future<({ui.Image image, TileRect rect})> _guideOn(TileRect need) async {
    final layer = TileRect(0, 0, canonFrame.width, canonFrame.height);
    final have = _canon;
    if (have != null) {
      final r = _canonRect ?? layer;
      if (r.contains(need)) return (image: have.clone(), rect: r);
    }
    final memo = _guideMemo;
    if (memo != null && memo.rect.contains(need)) return (image: memo.image.clone(), rect: memo.rect);
    final ({ui.Image image, TileRect rect}) g;
    if (need == layer) {
      // 整层：照整图渲染的办法算（经过整层的检查点），手头的那一块不动
      final keepCanon = _canon, keepRect = _canonRect;
      _canon = null;
      _canonRect = null;
      try {
        await prepareCanon(nodes);
        g = (image: _canon!, rect: layer);
        _canon = null;
      } finally {
        _canon?.dispose();
        _canon = keepCanon;
        _canonRect = keepRect;
      }
    } else {
      // 这一块读到的补丁、底图不记成这次算出的 `warp` 结果的来源
      final used = _canonUsed.toSet();
      try {
        g = _prefixNodes.length <= 1 ? await _sourceOn(need) : await _canonRegionOf(doc, _prefixNodes, need);
      } finally {
        _canonUsed.retainAll(used);
      }
    }
    _guideMemo?.image.dispose();
    _guideMemo = (image: g.image.clone(), rect: g.rect);
    return g;
  }

  /// 这一批合用的覆盖率区域（[_covGroup]）里，带边缘感知、带颜色门的组件要读的导向图矩形的并；没有时为 null
  TileRect? _guideUnion(List<DocNode> nodes) {
    TileRect? u;
    for (final n in nodes) {
      if (n is CoverageRasterNode && n.gate != null) {
        final group = _covGroup[n.local];
        if (group == null) continue;
        final g = TileKeyer.gateGuideOn(
          group.shift(_covBounds.left, _covBounds.top),
          canonFrame.width,
          canonFrame.height,
        );
        u = u == null ? g : u.expandToInclude(g);
        continue;
      }
      if (n is! EdgeRefineNode) continue;
      final group = _covGroup[n.local];
      if (group == null) continue;
      final g = EdgeRefinePlan(
        group.shift(_covBounds.left, _covBounds.top),
        canonFrame.width,
        canonFrame.height,
        keys.refineGrid,
      ).guide;
      u = u == null ? g : u.expandToInclude(g);
    }
    return u;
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
    double? gate,
  }) async {
    const step = TileCache.coverageAnchorStep;
    final n = now.length;
    final anchor = checkpoints && rect == _covBounds ? (n - 1) ~/ step * step : 0;
    if (anchor > from && anchor < n) {
      var mid = await _drawCoverage(now.sublist(from, anchor), rect, base: base, gate: gate);
      if (_storing) mid = await _keepCoverage(now.sublist(0, anchor), rect, mid, who, gate: gate);
      try {
        return await _drawCoverage(now.sublist(anchor), rect, base: mid, gate: gate);
      } finally {
        mid.dispose();
      }
    }
    return _drawCoverage(now.sublist(from), rect, base: base, gate: gate);
  }

  /// 光栅化 [strokes] 在 [rect] 上的覆盖率（[base]：前面那些笔画的结果，接着画，它占 [baseRect]，不给时就是 [rect]；
  /// [gate]：带颜色门时的容差）
  Future<ui.Image> _drawCoverage(
    List<Stroke> strokes,
    TileRect rect, {
    ui.Image? base,
    TileRect? baseRect,
    double? gate,
  }) {
    if (strokes.isNotEmpty) {
      ex.debugCoverageRegionsDrawn++;
      ex.debugStrokesDrawn += strokes.length;
      _drawnSinceSettle += strokes.length;
    }
    final origin = baseRect?.toRect().topLeft;
    if (gate != null && strokes.isNotEmpty) return _drawGated(strokes, rect, gate, base, origin);
    // 几百笔的覆盖率按帧限量切成几段提交：段与段之间可以让路、取消
    return ex._raster.rasterize(
      canonFrame, strokes, //
      base: base, baseOrigin: origin, region: rect.toRect(), checkpoint: step,
    );
  }

  /// 把 [rect] 上画了 [strokes] 的覆盖率放进缓存；返回接着用的图（另存过的）
  Future<ui.Image> _keepCoverage(
    List<Stroke> strokes,
    TileRect rect,
    ui.Image image,
    ({int lineage, int total}) who, {
    double? gate,
    bool under = false,
  }) async {
    // 缓存的覆盖率要留到以后的渲染：另存成独立的图，否则每次「接着画」都把之前的图一张张串在后面
    final img = await detachImage(image);
    // 落笔前的备料：这一次自己光栅化了不少笔时，等 GPU 做完才放进缓存（见 [settleStored]）
    if (settleStored && _drawnSinceSettle >= kSettleMinStrokes) {
      _drawnSinceSettle = 0;
      await GpuPacer.whenDone(img);
    }
    final frameKey = contentKey(['covFrame', ...TileKeyer.frameKeyOf(canonFrame)]);
    final gateKey = gate == null ? 0 : _gateKey(gate, rect);
    final refs = gate == null ? null : [for (final s in strokes) keys.refKey(s)];
    final key = contentKey([
      'coverage',
      frameKey,
      rect.left,
      rect.top,
      rect.right,
      rect.bottom,
      [for (final s in strokes) s.fp],
      if (refs != null) ...[gateKey, refs],
    ]);
    final copy = img.clone();
    if (!_subKeepsOut(CacheKind.coverage, key, copy)) {
      cache!.putCoverage(
        key, frameKey, who.lineage, rect, strokes, copy, //
        total: who.total, gate: gateKey, refs: refs, under: under,
      );
    }
    return img;
  }

  /// 缓存的一块 [e] 画的第 [i] 笔是不是现在的 [s]（带颜色门的：参照色也要相同）
  bool _isStroke(CoverageRegion e, int i, Stroke s) =>
      (identical(e.strokes[i], s) || e.strokes[i].fp == s.fp) && (e.refs == null || e.refs![i] == keys.refKey(s));

  /// 缓存的一块 [e] 画过的、[touches] 碰得到的笔画是 [strokes] 的前几笔；不是它的前缀时为 null
  int? _prefixOf(CoverageRegion e, bool Function(Stroke) touches, List<Stroke> strokes) {
    var n = 0;
    for (var i = 0; i < e.strokes.length; i++) {
      if (!touches(e.strokes[i])) continue;
      if (n >= strokes.length || !_isStroke(e, i, strokes[n])) return null;
      n++;
    }
    return n;
  }

  /// 从缓存的覆盖率区域拼出 [need]（见 [_coverageOn]）。[now]：现在与 [need] 相交的笔画。拼不出来（没有可用的
  /// 块，或者要重画的面积超过一半）时返回 null，由调用方从头画
  Future<({ui.Image image, TileRect rect})?> _coverageFromCache(
    List<Stroke> now,
    TileRect need,
    ({int lineage, int total}) who, {
    double? gate,
    bool under = false,
  }) async {
    final frameKey = contentKey(['covFrame', ...TileKeyer.frameKeyOf(canonFrame)]);
    final order = Map<Stroke, int>.identity();
    for (var i = 0; i < now.length; i++) {
      order[now[i]] = i;
    }
    // 带颜色门：容差、这一块规范层的内容要与画它的时候相同
    final regions = [
      for (final e in cache!.coverageRegions(frameKey, who.lineage))
        if (e.rect.overlaps(need) && (gate == null || e.gate == _gateKey(gate, e.rect))) e,
    ];

    // 可用的块（下标都是 now 里的）
    final pieces = <_CoveragePiece>[];
    for (final e in regions) {
      final sub = e.rect.intersect(need);
      final touches = _touching(sub);
      final nowSub = [for (final s in now) if (touches(s)) s];
      final matched = _prefixOf(e, touches, nowSub);
      if (matched == null) continue;
      pieces.add((
        e: e,
        sub: sub,
        firstMissing: matched < nowSub.length ? order[nowSub[matched]]! : now.length,
        last: matched == 0 ? -1 : order[nowSub[matched - 1]]!,
      ));
    }

    // 一块就够、而且什么都不缺：直接用缓存的图（可以比 need 大，warp 按它的矩形读）
    for (final pc in pieces) {
      if (pc.sub == need && pc.firstMissing == now.length) {
        final img = cache!.get(CacheKind.coverage, pc.e.key);
        if (img != null) return (image: img, rect: pc.e.rect);
      }
    }

    /// 照 [pieces] 现在的次序选块。选定的各块共同的前缀是 now[0, cut)，cut = 它们各自缺的第一笔里最靠前的那个；
    /// 已经画了 cut 之后的笔画的块不能当底（那几笔会被再画一遍），所以会把 cut 拉到已选的块画过的笔画之前的候选
    /// 不要。没盖住的条带 [strips] 从头画，它们超过一半时返回 null。[drawn]：一共要画几笔
    ({List<_CoveragePiece> chosen, int cut, List<(TileRect, List<Stroke>)> strips, int drawn})? choose() {
      var remainder = [need];
      var cut = now.length;
      var maxLast = -1;
      final chosen = <_CoveragePiece>[];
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
      if (remainder.fold<int>(0, (a, r) => a + r.area) * 2 > need.area) return null;
      final strips = [for (final r in remainder) (r, now.take(cut).where(_touching(r)).toList())];
      final drawn = strips.fold(now.length - cut, (a, s) => a + s.$2.length);
      return (chosen: chosen, cut: cut, strips: strips, drawn: drawn);
    }

    // 两种次序，用画得少的那一种：先选缺得少的；先选面积大的——又新又小的一块会把盖得住整块的旧版本挡在外面
    // （它画过旧版本缺的笔画），剩下的都要从头画
    int less(_CoveragePiece x, _CoveragePiece y) => y.firstMissing.compareTo(x.firstMissing);
    int larger(_CoveragePiece x, _CoveragePiece y) => y.sub.area.compareTo(x.sub.area);
    pieces.sort((x, y) => less(x, y) != 0 ? less(x, y) : larger(x, y));
    final byMissing = choose();
    pieces.sort((x, y) => larger(x, y) != 0 ? larger(x, y) : less(x, y));
    final byArea = choose();
    final pick = byMissing != null && (byArea == null || byMissing.drawn <= byArea.drawn) ? byMissing : byArea;
    final patched = await _patched(regions, now, need, who, pick?.drawn ?? now.length, gate: gate, under: under);
    if (patched != null || pick == null) return patched;
    final (:chosen, :cut, :strips, drawn: _) = pick;

    final parts = <(ui.Image, TileRect)>[];
    try {
      for (final pc in chosen) {
        final img = cache!.get(CacheKind.coverage, pc.e.key);
        if (img == null) return null; // 刚被淘汰：从头画
        parts.add((img, pc.e.rect));
      }
      for (final (r, strokes) in strips) {
        parts.add((await _drawCoverage(strokes, r, gate: gate), r));
      }
      // 先画的在下面：没盖住的条带先画，缓存的块按面积从小到大盖上去（重叠的地方内容相同）。只有一块、它的矩形
      // 就是 need（画完一笔之后在同一块上补画这一笔）：不用另拼一张，直接拿它当底
      final whole = parts.length == 1 && parts.single.$2 == need;
      ui.Image img = whole ? parts.single.$1.clone() : await assembleRegion(need, parts.reversed);
      if (cut < now.length) {
        final next = await _drawTail(now, cut, need, who, base: img, gate: gate);
        img.dispose();
        img = next;
      }
      return (image: _storing ? await _keepCoverage(now, need, img, who, gate: gate, under: under) : img, rect: need);
    } finally {
      for (final p in parts) {
        p.$1.dispose();
      }
    }
  }

  /// 改了已经画好的一笔（拖它的大小、撤销这样的修改）：[regions] 里盖得住 [need] 的一块画过的笔画与 [now] 只差中间
  /// 几笔时，这几笔够得到的矩形（脏矩形）之外两者逐位相同——照抄，只在矩形里重画碰到它的笔画。要画的不比 [limit]
  /// 笔（接着前缀画时要画的）少时返回 null。
  ///
  /// 拖动途中同一笔要改很多次：它前面的笔画在脏矩形一带的结果另存一块（[CoverageRegion.under]），之后每次只画它和它
  /// 后面碰到脏矩形的几笔
  Future<({ui.Image image, TileRect rect})?> _patched(
    List<CoverageRegion> regions,
    List<Stroke> now,
    TileRect need,
    ({int lineage, int total}) who,
    int limit, {
    double? gate,
    bool under = false,
  }) async {
    if (limit < 2) return null;
    // 差的几笔够得到的矩形最小的那一块；两者相同的开头有 same 笔
    ({CoverageRegion e, TileRect dirty, int same})? old;
    final touches = _touching(need);
    for (final e in regions) {
      if (!e.rect.contains(need)) continue;
      final had = [for (var i = 0; i < e.strokes.length; i++) if (touches(e.strokes[i])) i];
      final short = math.min(had.length, now.length);
      var head = 0, tail = 0;
      while (head < short && _isStroke(e, had[head], now[head])) {
        head++;
      }
      while (head + tail < short && _isStroke(e, had[had.length - 1 - tail], now[now.length - 1 - tail])) {
        tail++;
      }
      final changed = [
        for (final i in had.getRange(head, had.length - tail)) e.strokes[i],
        ...now.getRange(head, now.length - tail),
      ];
      if (changed.length > kPatchStrokes) continue;
      final dirty = _reachOf(changed).intersect(need);
      if (dirty.isEmpty || old != null && old.dirty.area <= dirty.area) continue;
      old = (e: e, dirty: dirty, same: head);
    }
    if (old == null) return null;
    final (:e, :dirty, :same) = old;

    // 脏矩形里从哪一块接着画，它已经画了 redo 的几笔；redo 的前 below 笔没有改过
    final inDirty = _touching(dirty);
    final redo = [for (final s in now) if (inDirty(s)) s];
    final below = now.take(same).where(inDirty).length;
    CoverageRegion? from;
    var drawn = 0;
    for (final r in regions) {
      final n = r.rect.contains(dirty) ? _prefixOf(r, inDirty, redo) ?? 0 : 0;
      if (n > drawn) (from, drawn) = (r, n);
    }

    final parts = <ui.Image>[];
    try {
      final kept = cache!.get(CacheKind.coverage, e.key);
      if (kept == null) return null; // 刚被淘汰
      parts.add(kept);
      ui.Image? base;
      TileRect? baseRect;
      final saves = math.min(redo.length - drawn, limit) - (redo.length - below);
      final around = dirty.inflate(math.max(dirty.width, dirty.height) ~/ 4).intersect(need);
      if (transient && _storing && !under && saves > kPatchStrokes && cache!.keepsUnder(need, around)) {
        final lower = now.take(same).where(_touching(around)).toList();
        (image: base, rect: baseRect) = await _coverageOf(lower, around, who, gate: gate, under: true);
        drawn = below;
      } else if (redo.length - drawn >= limit) {
        return null;
      } else if (from != null) {
        base = cache!.get(CacheKind.coverage, from.key);
        baseRect = from.rect;
        if (base == null) return null;
      }
      if (base != null) parts.add(base);
      final patch = await _drawCoverage(redo.sublist(drawn), dirty, base: base, baseRect: baseRect, gate: gate);
      parts.add(patch);
      final img = await assembleRegion(need, [(kept, e.rect), (patch, dirty)]);
      return (image: _storing ? await _keepCoverage(now, need, img, who, gate: gate, under: under) : img, rect: need);
    } finally {
      for (final img in parts) {
        img.dispose();
      }
    }
  }

  /// [strokes] 在规范层的像素网格上够得到的矩形（外扩与 [_touching] 相同）
  TileRect _reachOf(List<Stroke> strokes) {
    final b = [for (final s in strokes) ?s.bounds];
    if (b.isEmpty) return const TileRect(0, 0, 0, 0);
    final all = b.reduce((x, y) => x.expandToInclude(y));
    final lo = canonFrame.toPixel(Vec2(all.left, all.top)), hi = canonFrame.toPixel(Vec2(all.right, all.bottom));
    return TileRect.enclosing(ui.Rect.fromLTRB(lo.x, lo.y, hi.x, hi.y).inflate(_kStrokeReach));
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

  /// 局部调整 [n] 的组件折叠成的各项（`mask_fold.dart`）。带纹理的组件从 [covO] 里取（取走，归返回的
  /// `owned`）。组件超过一个 pass 的容量时，前面几组先各用一个 `mask_compose` 的 pass 折叠成中间结果（8 位），
  /// 作为下一组的第一项。返回最后一组的项——由调用方的 pass 折叠，连同反相和数量——和这个 pass 画完之后要
  /// 释放的图。[placeholder]：不用的 sampler 绑它
  Future<({List<MaskFoldItem> items, List<ui.Image> owned})> _foldItems(
    MaskComposeNode n,
    TileRect rect,
    ui.Image placeholder,
    ui.Image? developed,
    Map<CoverageWarpNode, ui.Image> covO,
  ) async {
    final groups = maskFoldGroups(n.components);
    var owned = <ui.Image>[];
    ui.Image? partial;
    try {
      for (var g = 0; g < groups.length; g++) {
        final items = <MaskFoldItem>[if (partial != null) MaskFoldItem.texture(partial)];
        for (final c in groups[g]) {
          switch (c) {
            case BrushComponent() || RasterComponent():
              final node = covO.keys.firstWhere((k) => k.local == n.local.id && identical(k.component, c));
              final img = covO.remove(node)!;
              owned.add(img);
              items.add(MaskFoldItem.texture(img, op: c.op, opacity: c.opacity));
            case LinearGradientComponent() || RadialGradientComponent():
              items.add(MaskFoldItem.gradient(c, chain));
            case LuminanceRangeComponent():
              items.add(MaskFoldItem.range(c));
            case ColorRangeComponent():
              items.add(MaskFoldItem.color(c));
            case UnknownComponent():
              break; // 不进图
          }
        }
        if (g == groups.length - 1) {
          final out = (items: items, owned: owned);
          owned = const [];
          partial = null;
          return out;
        }
        // 中间结果：这一组折叠成一张图，不反相、不乘数量
        ex._ran(DocNodeKind.maskCompose);
        final u = NamedUniforms.of(shaders, ShaderId.maskCompose);
        bindMaskFold(
          u,
          items: items,
          rect: rect,
          lodScale: lodScale,
          amount: 1,
          invert: false,
          placeholder: placeholder,
          developed: developed,
        );
        u.vec2('uSize', rect.width.toDouble(), rect.height.toDouble());
        u.debugExpectAll(shaderUniformNames[ShaderId.maskCompose]!);
        final next = await passToImage(u, rect.width, rect.height, deferred: deferPasses);
        for (final img in owned) {
          img.dispose();
        }
        owned = [next];
        partial = next;
      }
      throw StateError('没有组件的局部调整不进渲染图');
    } finally {
      for (final img in owned) {
        img.dispose();
      }
    }
  }

  /// 蒙版显示（`Tap.mask`）：局部调整 [n] 的蒙版画成一张图（`mask_compose.frag`，与出效果时同一段折叠）
  Future<ui.Image> _composeMask(
    MaskComposeNode n,
    TileRect rect,
    ui.Image placeholder,
    ui.Image? developed,
    Map<CoverageWarpNode, ui.Image> covO,
  ) async {
    final fold = await _foldItems(n, rect, placeholder, developed, covO);
    try {
      final u = NamedUniforms.of(shaders, ShaderId.maskCompose);
      bindMaskFold(
        u,
        items: fold.items,
        rect: rect,
        lodScale: lodScale,
        amount: n.local.amount,
        invert: n.local.invert,
        placeholder: placeholder,
        developed: developed,
      );
      u.vec2('uSize', rect.width.toDouble(), rect.height.toDouble());
      u.debugExpectAll(shaderUniformNames[ShaderId.maskCompose]!);
      return await passToImage(u, rect.width, rect.height, deferred: deferPasses);
    } finally {
      for (final img in fold.owned) {
        img.dispose();
      }
    }
  }

  /// 一个局部调整的效果：蒙版 [mask] 的组件在 `local_apply` 里当场折叠（一个 pass；组件多到一个 pass 放不下时
  /// 前面几组先折叠成中间结果，[_foldItems]）。[rect]：画的矩形（输出层的像素）。
  /// [index]：这是渲染图里第几个 `LocalApply`（量化时抖动的盐，每个局部调整不同：同一个像素接连两次量化用同一个
  /// 抖动值的话均值会偏）；[dither]：这个 pass 的输出量化时带不带抖动（`_Run.applyDithers`）
  Future<ui.Image> _apply(
    LocalApplyNode n,
    MaskComposeNode mask,
    TileRect rect,
    ui.Image input,
    ui.Image? developed,
    Map<CoverageWarpNode, ui.Image> covO, {
    required int index,
    bool dither = true,
  }) async {
    final fold = await _foldItems(mask, rect, input, developed, covO);
    try {
      final u = NamedUniforms.of(shaders, ShaderId.localApply, wide: wide);
      u.vec2('uSize', rect.width.toDouble(), rect.height.toDouble());
      double param(String key) {
        final d = localParamDefByKey[key]!;
        return d.clamp(n.effect.params.valueOf(d.key, neutral: d.neutral));
      }

      for (final d in localParamDefs) {
        // 要除的（饱和度、自然饱和度是滑块 ÷ 100）在这里除：只依赖 uniform 的商不放在 shader 里（float32.dart）。
        // 除数在 shader 里原来是字面常量：按「乘以倒数」算（f32DivByConst），与主机原来的结果逐位相同
        if (d.uniformName case final name?) u.float(name, f32DivByConst(param(d.key), d.uniformDivisor));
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
          wide: u.wide,
        ),
      );
      bindMaskFold(
        u,
        items: fold.items,
        rect: rect,
        lodScale: lodScale,
        amount: mask.local.amount,
        invert: mask.local.invert,
        placeholder: input,
        developed: developed,
      );
      bindDither(u, DitherSalt.local(index), originX: rect.left, originY: rect.top, enabled: dither);
      u.sampler('uInput', input);
      u.debugExpectAll(shaderUniformNames[ShaderId.localApply]!);
      return await passToImage(u, rect.width, rect.height, deferred: deferPasses);
    } finally {
      for (final img in fold.owned) {
        img.dispose();
      }
    }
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
    final blur = await passToRect(b, blurRect, deferred: deferPasses);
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
      return await passToRect(u, outRect, deferred: deferPasses);
    } finally {
      blur.dispose();
    }
  }
}

/// 缓存里能用的一块画笔覆盖率：缓存的区域 [e] 与要的矩形相交的那一块 [sub]，画过的是现在与 [sub] 相交的笔画的前缀。
/// [firstMissing]：它缺的第一笔的下标；[last]：它有的最后一笔的下标
typedef _CoveragePiece = ({CoverageRegion e, TileRect sub, int firstMissing, int last});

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

  /// 蒙版显示（`Tap.mask`）看的局部调整：它的 `MaskCompose` 把蒙版画成一张图。出效果时为 null——蒙版不单独画，
  /// 到 `LocalApply` 时当场折叠
  final NodeId? maskTap;

  ui.Image? image;
  ui.Image? developed;
  ui.Image? composed;

  /// 已经在输出空间的组件覆盖率（按 `CoverageWarp` 节点），等着折叠
  final covO = <CoverageWarpNode, ui.Image>{};

  /// 各个局部调整的 `MaskCompose` 节点（它的组件列表）：走到 `LocalApply` 时折叠要用
  final _compose = <NodeId, MaskComposeNode>{};

  _RectRun(
    this.run,
    this.rect, {
    TileRect? outRect,
    required this.whole,
    required this.needDeveloped,
    this.maskTap,
  }) : outRect = outRect ?? rect;

  void putCoverage(CoverageWarpNode n, ui.Image image) {
    covO.remove(n)?.dispose();
    covO[n] = image;
  }

  ui.Image? takeCoverage(CoverageWarpNode n) => covO.remove(n);

  void _setImage(ui.Image v) {
    final old = image;
    if (old != null && !identical(old, v)) old.dispose();
    image = v;
  }

  /// 执行输出空间的一个节点（穷尽的 switch：新增节点种类不处理就编译不过）。
  /// `debugNodeRuns` 只数真正跑了 pass 的节点：解析蒙版、明亮度范围、覆盖率光栅化没有自己的 pass（在折叠里、在
  /// `CoverageWarp` 里做），`MaskCompose` 只在把蒙版画成图时算（蒙版显示；组件多到要先折叠中间结果）
  Future<void> exec(DocNode n) async {
    switch (n) {
      case DocSourceNode() || DocDenoiseNode() || RetouchSegmentNode():
        throw StateError('规范空间的节点由 _Run.prepareCanon 执行：$n');
      case GeometryWarpNode():
        run.ex._ran(n.kind);
        _setImage(await run._warpImage(n, rect, whole: whole));
      case DocDevelopNode():
        // 参数全部中性时这个 pass 什么都不做：不跑，输入原样往下走（见 DocDevelopNode.isNeutral）
        if (!n.isNeutral) {
          run.ex._ran(n.kind);
          _setImage(await run._develop(n, image!, rect, dither: run.developDithers));
        }
        if (needDeveloped) {
          developed?.dispose();
          developed = _wide ? await _narrowed() : image!.clone();
        }
      case CoverageRasterNode() || EdgeRefineNode():
        break; // 在它的 CoverageWarp 里按这个矩形需要的区域光栅化、精修（_Run._brushCoverage）
      case CoverageWarpNode():
        run.ex._ran(n.kind);
        putCoverage(n, await run._coverageWarp(n, rect, whole: whole));
      case AnalyticMaskNode() || RangeMaskNode():
        break; // 在折叠里求值（mask_fold.dart：渐变按位置，明亮度范围读调色之后的图）
      case MaskComposeNode():
        _compose[n.local.id] = n;
        if (n.local.id == maskTap) {
          // 蒙版显示：把蒙版画成一张图
          run.ex._ran(n.kind);
          final out = await run._composeMask(n, rect, image!, developed, covO);
          composed?.dispose();
          composed = out;
        }
      case LocalApplyNode():
        // 蒙版的组件在这个 pass 里当场折叠
        run.ex._ran(n.kind);
        final index = run.applyNodes.indexOf(n);
        _setImage(
          await run._apply(
            n,
            _compose[n.local.id]!,
            rect,
            image!,
            developed,
            covO,
            index: index,
            dither: run.applyDithers(index),
          ),
        );
      case HistoryApplyNode():
        // 蒙版的组件在这个 pass 里当场折叠；快照的画面由它的子执行状态在这个矩形上算，或从缓存取
        final index = run.applyNodes.indexOf(n);
        _setImage(
          await run._historyApply(
            n,
            _compose[n.local.id]!,
            rect,
            image!,
            developed,
            covO,
            index: index,
            dither: run.applyDithers(index),
          ),
        );
      case DocSharpenNode():
        await narrow();
        // 读 [rect]（带 halo），只画 [outRect]
        run.ex._ran(n.kind);
        _setImage(await run._sharpen(n, image!, rect, outRect));
    }
  }

  /// [image] 是宽图
  late bool _wide = run.wide;

  Future<ui.Image> _narrowed() => narrowImage(run.shaders, image!, deferred: run.deferPasses);

  /// [image] 还是宽图时收成 8 位：锐化之前，没有锐化时在交出去之前
  Future<void> narrow() async {
    if (!_wide) return;
    _setImage(await _narrowed());
    _wide = false;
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
      case DocTapKind.developed || DocTapKind.localsApplied || DocTapKind.full:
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
