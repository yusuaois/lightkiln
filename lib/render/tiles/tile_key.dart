import '../../core/document/document.dart';
import '../../core/geometry/geometry_chain.dart';
import '../../core/geometry/raster_frame.dart';
import '../../persistence/codec_v2/codec_v2.dart';
import '../../retouch/retouch_plan.dart';
import '../graph/v2/detail_kernels.dart';
import '../graph/v2/doc_graph.dart';
import '../graph/v2/edge_refine.dart';
import '../graph/v2/warp_pass.dart';
import 'tile_id.dart';

/// 缓存的内容键：64 位 FNV-1a（[TreeHasher]，与文档指纹同一套）。[parts] 只能是基本类型和它们的 List / Map。
/// 不用 `Object.hash`：它在 Dart 里只有 29 位，缓存里条目多，撞上就是静默显示错的内容
int contentKey(List<Object?> parts) => (TreeHasher()..add(parts)).value;

/// 一次渲染里各个缓存条目的内容键（§3.1.9「TileKey 的推导」，阶段 6 子步骤 g）。
///
/// **不变量：键相同 ⇒ 像素逐位相同。** 每个键 = 这个节点自己的全部参数 + 它读的输入的键（Merkle 式），一直追到
/// 源图身份；笔画类的输入（修饰层、画笔覆盖率）只算与这个矩形要读的区域相交的那些。所以：
/// - 改全局调色：`warped`、蒙版的键不变，只有调色之后的变；
/// - 画 / 擦 / 撤销一笔：只有读到这一笔的矩形（它的 warp 输入区域与这一笔的外包相交）的键变；
/// - 改几何：规范空间的键（修饰层的补丁、覆盖率）不变，输出空间的全变；
/// - 换源图（PPG → AHD、代理图 → 全尺寸）：全变。
///
/// 参数从哪里来：文档里的参数一律取**编码后的内容**（[DocumentEncoder] 的输出、对象上记忆的 64 位指纹）求哈希，
/// 不手挑字段，所以编解码器新增一个字段会自动进键（`test/render/v2/tile_key_test.dart` 逐个字段核对：改任何
/// 一个影响渲染的字段，键必须变）。文档之外的输入单独列出来：源图身份、LOD、矩形、规范层的 frame、
/// LUT 文件的装载序号、影响像素的调试开关（[salt]）。
///
/// 矩形都是输出层（LOD [outputLod]）的像素矩形；带锐化时调用方给的是外扩了 halo 的矩形（锐化之前的节点
/// 在它上面执行）
final class TileKeyer {
  /// 源图身份（`CanonicalSource.identity`）：网格、解码器（含去马赛克质量）、图本身
  final int sourceKey;
  final RasterFrame canonFrame;
  final GeometryChain chain;

  /// 几何的内容键（[geometryKeyOf]）
  final int geometryKey;
  final int outputLod;
  final bool supersample;

  /// 这次渲染执行的节点（截断点之前，含）
  final List<DocNode> nodes;

  /// 修饰层的计划（没有修饰段时为 null）
  final RetouchPlan? plan;

  /// 底图的键（[baseKeyOf]：源图身份、规范层的 frame、降噪）
  final int baseKey;

  /// 输出层的范围
  final TileRect outputLayer;

  /// 画笔覆盖率的层在规范层像素网格上的范围和它的 frame（`coverageBoundsFor`）
  final TileRect covBounds;
  final RasterFrame covFrame;

  /// 与规范层像素网格上的矩形相交的笔画（文档顺序）；null = 这个组件的全部笔画
  final List<Stroke> Function(BrushComponent c, TileRect? absRegion) strokesIn;

  /// LUT A / B 的装载序号（没有装上时为 0）：同一个名字的 LUT 文件换了内容，重新装载后序号不同
  final int lutSerialA, lutSerialB;

  /// 影响像素的调试开关
  final int salt;

  /// 调色的输出量化时带不带抖动（后面有局部调整时带，见 `dither.dart`）：两种的像素不同
  final bool developDithers;

  /// 边缘感知在这个规范层上的粗网格（`edgeRefineGridFor`）
  final EdgeRefineGrid refineGrid;

  /// 自动蒙版的参照色取的那一层（`autoMaskRefLevel`）的键的计算器，[canonFrame] 是那一层的 frame；
  /// 图里没有带颜色门的组件时为 null
  final TileKeyer? refLevel;

  /// 恢复历史画面引用的各个快照的子文档的键的计算器（按快照 id；截到局部调整之后，同一个源图、规范层、输出层）
  final Map<NodeId, TileKeyer> snapshotKeyers;

  TileKeyer({
    required this.sourceKey,
    required this.canonFrame,
    required this.chain,
    required this.geometryKey,
    required this.outputLod,
    required this.supersample,
    required this.nodes,
    required this.plan,
    required this.baseKey,
    required this.outputLayer,
    required this.covBounds,
    required this.covFrame,
    required this.strokesIn,
    this.lutSerialA = 0,
    this.lutSerialB = 0,
    this.salt = 0,
    this.developDithers = false,
    this.refineGrid = const EdgeRefineGrid(1, kEdgeRefineRadius),
    this.refLevel,
    this.snapshotKeyers = const {},
  }) {
    for (final n in nodes) {
      switch (n) {
        case CoverageRasterNode(:final gate?):
          _gate[n.component.id] = gate;
        case EdgeRefineNode():
          _refine[n.component.id] = n;
        case GeometryWarpNode():
          _warp = n;
        case DocDevelopNode():
          _develop = n;
        case MaskComposeNode():
          _compose[n.local.id] = n;
        default:
          break;
      }
    }
  }

  GeometryWarpNode? _warp;
  DocDevelopNode? _develop;
  final _compose = <NodeId, MaskComposeNode>{};
  final _refine = <NodeId, EdgeRefineNode>{};
  final _gate = <NodeId, double>{};

  static final _geometryMemo = Expando<int>('geometryKey');

  /// 几何的内容键：编码后的整段几何（镜头、透视、方向、裁剪，包括没有启用的字段）+ 源图网格的尺寸。
  /// 镜头的任何一个字段变了都变（§3.1.9：K7、V6）
  static int geometryKeyOf(EditDocument doc) {
    final g = doc.geometry;
    final tree = _geometryMemo[g] ??= contentKey(['geometry', DocumentEncoder.write().geometry(g)]);
    return contentKey(['chain', doc.source.width, doc.source.height, tree]);
  }

  static List<Object?> frameKeyOf(RasterFrame f) => [
    f.width,
    f.height,
    f.extent.left,
    f.extent.top,
    f.extent.width,
    f.extent.height,
  ];

  /// 底图（源图在规范层 [canonFrame] 上的像素，或它降噪之后）的键。[denoiseMode]：降噪的做法——0 = 在这一层上
  /// 直接降噪；1 = 全尺寸上降噪、再缩小到这一层（`_Run.denoiseMode`）。两种做法的像素不同
  static int baseKeyOf(int sourceKey, RasterFrame canonFrame, DocDenoiseNode? denoise, {int denoiseMode = 0}) =>
      contentKey([
        'base',
        sourceKey,
        frameKeyOf(canonFrame),
        denoise?.luma ?? -1.0,
        denoise?.color ?? -1.0,
        denoise == null ? 0 : denoiseMode,
      ]);

  /// 局部调整的参数效果的键：全部参数（按键名排序）
  static int applyKeyOf(LocalApplyNode n) {
    final v = n.effect.params.values;
    final keys = v.keys.toList()..sort();
    return contentKey([
      'applyParams',
      for (final k in keys) [k, v[k]],
    ]);
  }

  // ── 输入区域（与执行器用的是同一份：键按什么区域算，渲染就读什么区域）──

  final _canonInput = <TileRect, TileRect?>{};
  final _covInput = <TileRect, TileRect?>{};

  /// 画输出矩形 [rect] 时图像的 warp 读规范层的哪一块（层的像素）；null = 整层（矩形就是整层、有像素没有
  /// 原像、或者区域超过上限）
  TileRect? canonInput(TileRect rect) => rect == outputLayer ? null : canonReads(rect);

  /// 同 [canonInput]，矩形就是整层时也算：裁过的照片整层只读规范层的一片
  TileRect? canonReads(TileRect rect) {
    final warp = _warp;
    if (warp == null) return null;
    if (_canonInput.containsKey(rect)) return _canonInput[rect];
    return _canonInput[rect] = warpInputRect(
      chain: chain,
      outputLod: outputLod,
      outputRect: rect,
      inputLayer: canonFrame,
      lensColor: warp.lens,
    );
  }

  /// 画输出矩形 [rect] 时覆盖率的 warp 读覆盖率层（[covFrame] 的像素）的哪一块；null = 整幅
  TileRect? coverageInput(TileRect rect) {
    if (rect == outputLayer) return null;
    if (_covInput.containsKey(rect)) return _covInput[rect];
    return _covInput[rect] = warpInputRect(
      chain: chain,
      outputLod: outputLod,
      outputRect: rect,
      inputLayer: covFrame,
      mode: WarpMode.coverage,
    );
  }

  final _refineInput = <TileRect, ({TileRect coverage, TileRect guide})?>{};

  /// 画笔组件 [c] 的边缘感知节点；不精修时为 null
  EdgeRefineNode? refineOf(BrushComponent c) => _refine[c.id];

  /// 带边缘感知的画笔组件给输出矩形 [rect] 的覆盖率要读什么：规范层像素网格上的覆盖率矩形（[coverageInput] 外扩
  /// 精修的支撑范围）和导向图的矩形（规范层内）。null = 整幅
  ({TileRect coverage, TileRect guide})? refineInput(TileRect rect) {
    if (_refineInput.containsKey(rect)) return _refineInput[rect];
    final cin = coverageInput(rect);
    if (cin == null) return _refineInput[rect] = null;
    final plan = EdgeRefinePlan(
      cin.shift(covBounds.left, covBounds.top),
      canonFrame.width,
      canonFrame.height,
      refineGrid,
    );
    return _refineInput[rect] = (coverage: plan.coverage, guide: plan.guide);
  }

  // ── 颜色门（自动蒙版）──

  /// 画笔组件 [c] 的颜色门的容差；不带门时为 null
  double? gateOf(BrushComponent c) => _gate[c.id];

  /// 在规范层（[width] × [height]）的像素网格上的矩形 [abs] 上带门地光栅化时读规范层的哪一块：
  /// 每个像素钳进层内之后落到的纹素（`StrokeGate.neededFor`）
  static TileRect gateGuideOn(TileRect abs, int width, int height) => TileRect(
    abs.left.clamp(0, width - 1),
    abs.top.clamp(0, height - 1),
    abs.right.clamp(1, width),
    abs.bottom.clamp(1, height),
  );

  final _refKey = Map<Stroke, int>.identity();

  /// 一笔的参照色（`strokeRefColors`）的内容：笔画的指纹、那一层的 frame、那一层在这一笔的点落到的纹素上的内容
  /// （底图 + 写到其中某个纹素的修饰单元）
  int refKey(Stroke s) => _refKey[s] ??= () {
    final ref = refLevel!;
    final f = ref.canonFrame;
    final pts = s.points;
    final b = pts.pointBounds;
    final plan = ref.plan;
    final units = <int>[];
    if (b != null && plan != null) {
      int tx(double x) => f.toPixelX(x).floor().clamp(0, f.width - 1);
      int ty(double y) => f.toPixelY(y).floor().clamp(0, f.height - 1);
      final box = TileRect(tx(b.left), ty(b.top), tx(b.right) + 1, ty(b.bottom) + 1);
      for (final i in plan.overlapping(box)) {
        final r = plan.units[i].rect;
        for (var p = 0; p < pts.length; p++) {
          final x = tx(pts.x(p)), y = ty(pts.y(p));
          if (x >= r.left && x < r.right && y >= r.top && y < r.bottom) {
            units.add(plan.units[i].key);
            break;
          }
        }
      }
    }
    return contentKey(['maskRef', s.fp, frameKeyOf(f), ref.baseKey, units]);
  }();

  // ── 键 ──

  final _canon = <TileRect?, int>{};
  final _warped = <TileRect, int>{};
  final _developed = <TileRect, int>{};
  final _mask = <(NodeId, TileRect), int>{};
  final _cov = <(NodeId, TileRect), int>{};
  final _covO = <(NodeId, TileRect), int>{};
  final _covStrokes = <(NodeId, TileRect), List<Stroke>>{};

  /// 规范层（源图 → 降噪 → 修饰层）在 [region]（层的像素；null = 整层）上的内容：底图 + 与它相交的修饰单元
  /// （单元的键已经含它传递依赖的单元）。没有修饰单元碰到的区域就是底图，键与区域无关
  int canonKey(TileRect? region) => _canon[region] ??= () {
    final plan = this.plan;
    // 没有修饰层与「有修饰层、但没有单元碰到这块区域」是同一份内容，键也要相同：
    // 否则第一次加修饰笔画（或删掉最后一笔）会让每个 tile 都失效
    if (plan == null) return contentKey(['canon', baseKey, const <int>[]]);
    final layer = TileRect(0, 0, canonFrame.width, canonFrame.height);
    return contentKey([
      'canon',
      baseKey,
      [for (final i in plan.overlapping(region ?? layer)) plan.units[i].key],
    ]);
  }();

  List<int> _rect(TileRect r) => [r.left, r.top, r.right, r.bottom];

  /// `GeometryWarp` 在 [rect] 上的结果
  int warpedKey(TileRect rect) => _warped[rect] ??= contentKey([
    'warp',
    canonKey(canonInput(rect)),
    geometryKey,
    outputLod,
    supersample,
    _rect(rect),
    salt,
  ]);

  /// 全局调色之后（`Develop`）
  int developedKey(TileRect rect) => _developed[rect] ??= contentKey([
    'develop',
    warpedKey(rect),
    _develop!.fp,
    lutSerialA,
    lutSerialB,
    developDithers,
  ]);

  /// 画笔组件 [c] 给输出矩形 [rect] 的覆盖率的内容：与它的输入区域相交的笔画（文档顺序）的指纹。规范层的
  /// frame 相同、这些笔画相同，那一块覆盖率就相同。
  ///
  /// 带边缘感知的组件：输入区域是外扩之后的（[refineInput]），再加精修的参数、粗网格、导向图那一块的内容。
  ///
  /// 带颜色门的组件：再加容差、输入区域钳进层内的那一块规范层的内容、这些笔画的参照色的内容（[refKey]）
  int coverageKey(BrushComponent c, TileRect rect) => _cov[(c.id, rect)] ??= () {
    final strokes = [for (final s in _strokesFor(c, rect)) s.fp];
    final gate = _gate[c.id];
    if (gate != null) {
      final abs = coverageInput(rect)?.shift(covBounds.left, covBounds.top) ?? covBounds;
      return contentKey([
        'covGated',
        frameKeyOf(canonFrame),
        strokes,
        gate,
        canonKey(gateGuideOn(abs, canonFrame.width, canonFrame.height)),
        [for (final s in _strokesFor(c, rect)) refKey(s)],
      ]);
    }
    final n = _refine[c.id];
    if (n == null) return contentKey(['cov', frameKeyOf(canonFrame), strokes]);
    return contentKey([
      'covRefined',
      frameKeyOf(canonFrame),
      strokes,
      n.refine.tolerance,
      n.refine.edgeStrength,
      refineGrid.cell,
      refineGrid.radius,
      canonKey(refineInput(rect)?.guide),
    ]);
  }();

  /// 画笔组件 [c] 里与输出矩形 [rect] 的覆盖率输入区域相交的笔画（文档顺序）
  List<Stroke> _strokesFor(BrushComponent c, TileRect rect) => _covStrokes[(c.id, rect)] ??= strokesIn(
    c,
    _refine.containsKey(c.id)
        ? refineInput(rect)?.coverage
        : coverageInput(rect)?.shift(covBounds.left, covBounds.top),
  );

  /// 画笔组件 [c] 有没有笔画碰到输出矩形 [rect] 读的覆盖率区域。没有的话那一块覆盖率恰好处处为 0
  /// （外包不与一块区域相交的笔画在那里的贡献恰好是 0），warp 之后也是 0
  bool brushTouches(BrushComponent c, TileRect rect) => _strokesFor(c, rect).isNotEmpty;

  /// 带纹理的组件 [c]（画笔、栅格）warp 到输出空间、在 [rect] 上的覆盖率（`CoverageWarp` 的结果）。只依赖它自己
  /// 的内容（画笔：与这个矩形的输入区域相交的笔画；栅格：[_rasterContent]）、几何、LOD、矩形——与它的运算方式、
  /// 不透明度、所在的局部调整的数量 / 反相、别的组件都无关，所以改这些都不让它失效
  int covOKey(MaskComponent c, TileRect rect) => _covO[(c.id, rect)] ??= contentKey([
    'covO',
    geometryKey,
    outputLod,
    supersample,
    _rect(rect),
    salt,
    ...switch (c) {
      BrushComponent() => ['brush', coverageKey(c, rect)],
      RasterComponent() => ['raster', _rasterContent(c)],
      _ => throw ArgumentError('${c.runtimeType} 没有输出空间的覆盖率'),
    },
  ]);

  final _rasterFp = <NodeId, int>{};

  /// 栅格组件的内容：它的指纹，但运算方式和不透明度换成固定值——这两样在折叠时才用（`foldMask`），不进它 warp
  /// 出来的覆盖率。仍然取编码后的内容、不挑字段（资产、frame，以及以后给栅格组件加的任何字段都自动在里面）。
  /// 原来用整个组件的指纹：改栅格组件的运算 / 不透明度让每个 tile 把它重新 warp 一次（阶段 6 审查的收尾，
  /// 第 14 项 g；`mask_fold_test ⑤` 和渲染缓存的随机测试核对命中的覆盖率与冷渲染逐位相同）
  int _rasterContent(RasterComponent c) => _rasterFp[c.id] ??= c.copyWith(op: MaskOp.add, opacity: 1.0).fp;

  /// 局部调整 [n] 的蒙版在 [rect] 上的内容（`MaskCompose`）。只依赖它自己的组件、几何、LOD、矩形；
  /// 有明亮度范围组件时还依赖调色之后的图。蒙版显示的结果按它存；出效果时蒙版不是一张图（组件在 `local_apply`
  /// 里当场折叠），它只是最终结果的键的一部分
  int maskKey(MaskComposeNode n, TileRect rect) => _mask[(n.local.id, rect)] ??= contentKey([
    'mask',
    geometryKey,
    outputLod,
    supersample,
    _rect(rect),
    salt,
    n.local.amount,
    n.local.invert,
    for (final c in n.components)
      [
        c.op.name,
        c.opacity,
        ...switch (c) {
          BrushComponent() => ['brush', coverageKey(c, rect)],
          RasterComponent() => ['raster', c.fp],
          LinearGradientComponent() || RadialGradientComponent() => ['analytic', c.fp],
          LuminanceRangeComponent() || ColorRangeComponent() => ['range', c.fp, developedKey(rect)],
          UnknownComponent() => ['unknown', c.fp],
        },
      ],
  ]);

  MaskComposeNode composeOf(NodeId local) =>
      _compose[local] ?? (throw ArgumentError('图里没有局部调整 ${local.value} 的蒙版'));

  /// 忘掉按矩形 [rect] 记着的东西（输入区域、与它相交的笔画、键）。实时会话每帧的补丁矩形都不一样、用一次就不再用
  /// （阶段 7b）：不清的话这些表一帧长一截，一笔画几秒就是几百项笔画列表
  void forgetRect(TileRect rect) {
    _canonInput.remove(rect);
    _covInput.remove(rect);
    _refineInput.remove(rect);
    _warped.remove(rect);
    _developed.remove(rect);
    _mask.removeWhere((k, _) => k.$2 == rect);
    _cov.removeWhere((k, _) => k.$2 == rect);
    _covO.removeWhere((k, _) => k.$2 == rect);
    _covStrokes.removeWhere((k, _) => k.$2 == rect);
  }

  /// 测试：按矩形记着的东西一共多少项（输入区域、与矩形相交的笔画、键）
  int get debugRectEntries =>
      _canonInput.length +
      _covInput.length +
      _refineInput.length +
      _canon.length +
      _warped.length +
      _developed.length +
      _mask.length +
      _cov.length +
      _covO.length +
      _covStrokes.length;

  /// 快照 [id] 的画面（它的子文档截到局部调整之后）在输出矩形 [rect] 上的内容
  int snapshotKey(NodeId id, TileRect rect) => _snapshotKeyer(id).finalKey(DocTap.localsApplied, rect, rect);

  /// 快照 [id] 的画面在这一层上的整体内容（与矩形无关）：按区域存的那些条目属于哪一层
  int snapshotLayerKey(NodeId id) => _snapshotLayer[id] ??= contentKey([
    'snapshotLayer',
    _snapshotKeyer(id).finalKey(DocTap.localsApplied, outputLayer, outputLayer),
  ]);

  final _snapshotLayer = <NodeId, int>{};

  TileKeyer _snapshotKeyer(NodeId id) =>
      snapshotKeyers[id] ?? (throw ArgumentError('没有快照 ${id.value} 的键的计算器'));

  /// 截断点 [tap] 在 [outRect] 上的结果。[rect]：锐化之前的节点执行的矩形（[outRect] 外扩 halo，没有锐化时
  /// 就是 [outRect]）
  int finalKey(DocTap tap, TileRect rect, TileRect outRect) {
    switch (tap.kind) {
      case DocTapKind.retouched:
        return canonKey(null);
      case DocTapKind.developed:
        return developedKey(rect);
      case DocTapKind.mask:
        return maskKey(composeOf(tap.local!), rect);
      case DocTapKind.localsApplied || DocTapKind.full:
        // 截到 localsApplied 时 [nodes] 里没有锐化
        var s = developedKey(rect);
        for (final n in nodes) {
          if (n is LocalApplyNode) {
            s = contentKey(['apply', s, applyKeyOf(n), maskKey(composeOf(n.local.id), rect)]);
          } else if (n is HistoryApplyNode) {
            s = contentKey(['history', s, snapshotKey(n.snapshotId, rect), maskKey(composeOf(n.local.id), rect)]);
          } else if (n is DocSharpenNode) {
            final halo = debugSharpenHaloLimit ?? kSharpenHaloLimit;
            s = contentKey(['sharpen', s, n.amount, n.radius, n.masking, _rect(outRect), halo.base, halo.rel]);
          }
        }
        return s;
    }
  }
}
