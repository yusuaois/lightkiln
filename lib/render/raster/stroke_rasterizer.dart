import 'dart:developer' show Timeline;
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';

import '../../core/document/stroke.dart';
import '../../core/geometry/raster_frame.dart';
import '../graph/gpu_pacer.dart';
import '../graph/intermediate_format.dart';
import '../graph/shader_registry.dart';
import '../float32.dart';
import '../graph/v2/named_uniforms.dart';
import 'stroke_fold.dart';
import 'stroke_gate.dart';

/// 一块最多的点数（`dab_coverage.frag` 的 CHUNK_PTS）
const kStrokeChunkPoints = 32;

/// 一次 draw 最多的块数（`dab_coverage.frag` 的 MAX_CHUNKS）。受 uniform 缓冲的上限限制
/// （Impeller 的 runtime stage 是 6208 字节，8 块用 5440 字节）。一笔的块数超过它时按空间分成几个
/// 区域、每个区域一次 draw（见 [StrokeRasterizer]）
const kStrokeChunksPerDraw = 8;

/// 带颜色门的 shader 一次 draw 最多的块数（`dab_coverage_gated.frag` 的 MAX_CHUNKS）：参照色也占 uniform，放不下 8 块
const kStrokeGatedChunksPerDraw = 7;

/// 分区域时的最小边长（画布像素）：不大于它的区域不再分
const kStrokeMinRegion = 64.0;

/// 用中间 pass 接力的区域的最大边长（画布像素）：中间图最大 1024² = 4 MB。更大的区域只能分开
/// （24MP 的规范层上整笔那么大的中间图是 96 MB，Skia 上还要读回才能释放）
const kStrokeMaxChainRegion = 1024.0;

/// 还没释放的中间图累计到这么多字节（标称，8 位 RGBA）时，先等它们栅化完、释放掉，再接着画：
/// 一条接力链之内等到最新的一张完成（[settleDeferredPass]），两次 draw 之间把覆盖率画布栅格化一次。
/// 一张中间图最大 4 MB（[kStrokeMaxChainRegion]），只有很长的接力链、或很多个分不开的区域连在一起时
/// 才会到这个数
const kStrokeTempBudgetBytes = 64 << 20;

/// shader 里按组剔除的每组线段数（`dab_coverage.frag` 的 GROUP_SEGS；8 组覆盖一块的 31 段）
const _kGroupSegments = 4;

/// 一块的组数（`dab_coverage.frag` 的 CHUNK_GROUPS）
const _kChunkGroups = 8;

/// flow = 1 时传给 shader 的 ln(1 − flow)（exp(−30·F) 在 F ≥ 0.5 时已经低于 8-bit 精度）
const _kLogFlowOne = -30.0;

/// 抗锯齿宽度（LOD 像素）：软边窄于它时按它展开，0.5 等值线不动
const kStrokeAaPx = 1.0;

/// 一笔在某个画布（覆盖率 frame）上的折线：每点画布坐标、半径（画布像素，含压力）、ln(1 − flow)
///
/// 确定性：同一笔、同一个 frame，结果逐位相同（交互预览可以直接晋升为缓存，§3.1.7）。
/// 输入点直接作为折线顶点，不按间距重采样；只合并相距不到 [minStep] 画布像素的相邻点
/// （粗 LOD 下限制工作量，误差在亚像素以内），端点总是保留
@immutable
final class StrokePolyline {
  final Float64List x, y, r, logFlow;

  /// 每个点是这一笔的第几个点（相距太近的点合并之后留下来的那些）
  final Int32List index;

  const StrokePolyline._(this.x, this.y, this.r, this.logFlow, this.index);

  int get length => x.length;

  /// 最大半径（画布像素）
  double get maxRadius => r.fold(0.0, math.max);

  /// 有 flow < 1 的点：这一笔要算累积 `1 − (1 − flow)^F`；否则覆盖率就是 fMax
  bool get needsAccum => logFlow.any((v) => v > _kLogFlowOne);

  factory StrokePolyline.of(Stroke s, RasterFrame frame, {double minStep = 0.25}) {
    final pts = s.points;
    final n = pts.length;
    // 半径换算：C 像素 → 画布像素（两个轴的比例取几何平均，frame 一般是各向同性的）
    final sx = frame.width / frame.extent.width;
    final sy = frame.height / frame.extent.height;
    final scale = math.sqrt(sx * sy);
    double d2(int a, int b) {
      final dx = (pts.x(a) - pts.x(b)) * sx, dy = (pts.y(a) - pts.y(b)) * sy;
      return dx * dx + dy * dy;
    }

    final min2 = minStep * minStep;
    final keep = <int>[0];
    for (var i = 1; i < n; i++) {
      if (i == n - 1) {
        // 终点总是保留；它离上一个保留点太近时去掉那个点（起点除外）
        if (keep.length > 1 && d2(keep.last, i) < min2) keep.removeLast();
        keep.add(i);
      } else if (d2(keep.last, i) >= min2) {
        keep.add(i);
      }
    }
    final m = keep.length;
    final x = Float64List(m), y = Float64List(m), r = Float64List(m), lf = Float64List(m);
    // 压力映射（D10）：大小 `mix(minSize, 1, curve(p))`，流量 `mix(minFlow, 1, curve(p))`
    final map = s.pressure;
    final gamma = map.size || map.flow ? map.gamma : 1.0;
    for (var k = 0; k < m; k++) {
      final i = keep[k];
      x[k] = frame.toPixelX(pts.x(i));
      y[k] = frame.toPixelY(pts.y(i));
      final c = PressureMapping.curveValue(pts.pressureAt(i), gamma);
      r[k] = s.radius * map.sizeScaleOf(c) * scale;
      final flow = (s.flow * map.flowScaleOf(c)).clamp(0.0, 1.0);
      lf[k] = flow >= 1.0 ? _kLogFlowOne : math.max(math.log(1 - flow), _kLogFlowOne);
    }
    return StrokePolyline._(x, y, r, lf, Int32List.fromList(keep));
  }

  /// 按 [kStrokeChunkPoints] 分块：相邻两块共用一个端点（每段只属于一块）。一共几块
  int get chunkCount => length <= kStrokeChunkPoints ? 1 : (length - 2) ~/ (kStrokeChunkPoints - 1) + 1;

  /// 第 [k] 块是哪些点
  ({int start, int end}) chunkAt(int k) {
    final start = k * (kStrokeChunkPoints - 1);
    return (start: start, end: math.min(start + kStrokeChunkPoints, length));
  }

  /// [start, end) 这些点的外包（含半径和抗锯齿边）
  ui.Rect boundsOf(int start, int end, double pad) {
    var minX = double.infinity, minY = double.infinity;
    var maxX = double.negativeInfinity, maxY = double.negativeInfinity;
    for (var i = start; i < end; i++) {
      final e = r[i] + pad;
      minX = math.min(minX, x[i] - e);
      minY = math.min(minY, y[i] - e);
      maxX = math.max(maxX, x[i] + e);
      maxY = math.max(maxY, y[i] + e);
    }
    return ui.Rect.fromLTRB(minX, minY, maxX, maxY);
  }
}

/// 统一光栅化器（§3.1.7）：局部调整的画笔组件、修饰笔画的覆盖率都走这里。没有 CPU 路径。
///
/// 一笔之内：`c = min(fMax, 1 − (1 − flow)^F)`（见 `dab_coverage.frag`）；flow = 1 时横截面就是
/// 笔尖曲线。笔画之间：paint = srcOver，erase = dstOut；opacity 是这一笔的上限（PS 的不透明度）。
/// 覆盖率存成预乘白色，读 alpha
///
/// **不用高级混合、不用 saveLayer**（阶段 6 子步骤 b，§3.5.22）。Impeller（2304FPN6DC，Vulkan）上
/// lighten / screen / darken 每次 draw 0.9–3.9 ms、每个 saveLayer 约 6 ms，原来「每笔一个图层、
/// 块之间 lighten / screen」的做法每笔 60–94 ms（S10）。现在块之间的 max / 累积 / min 和不透明度
/// 都在 shader 里，一次 draw 算完最多 [kStrokeChunksPerDraw] 块，直接用 srcOver / dstOut 画进覆盖率
/// 画布：
/// - 一笔不超过 [kStrokeChunksPerDraw] 块：一次 draw，画这一笔的外包；
/// - 更长的笔画：把外包按空间对半分成互不重叠的区域（[planRegions]），每个区域一次 draw，只带与
///   它相交的那几块（别的块在这个区域里的贡献恰好是 0）；每个像素只合成一次。一条不回头的长笔画
///   这样分完就没有哪个区域超过 [kStrokeChunksPerDraw] 块；
/// - 涂抹中的一笔（`rasterize` 的 `fold`）：已经定下来的块折好的结果逐帧留着（[StrokeFold]），每一帧从它接着画，
///   中间 pass 的个数不随这一笔变长而涨（[_drawFolded]）；
/// - 分不开的区域（笔尖比区域还大，或者在一小块地方来回涂）：这个区域里按 8 块一组接力，前面的组
///   各是一个中间 pass（区域那么大的 8 位图，最大 [kStrokeMaxChainRegion]²，存着到目前为止的 fMax
///   和累积），最后一组读它、画进覆盖率画布。中间 pass 不单独等（`rasterizePass` 的 `deferred`）。
/// 结果与怎么分区域、每次 draw 几块无关（shader 每块之后量化到 8 位，见 `dab_coverage.frag`）。
///
/// 为什么不用「整笔那么大的中间图」接力：24MP 的规范层上一张就是 96 MB，Skia 上还要读回才能释放
/// （`toImageSync` 的链），全尺寸导出慢 2–3 倍（S10）。
///
/// 所有 draw 的矩形都在整像素上（[_pixelAligned]）。矩形只是带余量的外包，向外取整不改变结果
/// （多出的像素覆盖率为 0）
///
/// **按帧限量**（阶段 6 子步骤 h，[GpuPacer]）：原来几百笔的覆盖率是一次提交的，GPU 要做 100–300 ms，这期间出的
/// 帧都得等它。现在一次提交的 draw 不超过一段：
/// - 大画布（[kStrokeSplitMinPixels] 以上）、笔画多：按格子分开画，每一格只带碰到它的笔画，最后拼成一张
///   （[_cellsFor]）；
/// - 一张画布（或者一格）上的 draw 还是攒够了一段（[GpuPacer.pieceFull]）：先把它栅格化、在结果上接着画，
///   与中间图攒得太多时的做法相同。
/// 段与段、格与格之间可以等 GPU、可以出帧、可以取消；结果逐位不变
final class StrokeRasterizer {
  final ShaderRegistry shaders;

  StrokeRasterizer(this.shaders);

  /// 测试 / 探针用：一次 draw 最多几块（1..[kStrokeChunksPerDraw]）。结果不随它变化
  @visibleForTesting
  static int? debugChunksPerDraw;

  /// 测试用：代替 [kStrokeTempBudgetBytes]（设得很小时每个中间 pass 之后都等、每次 draw 之后都把
  /// 画布栅格化一次）。结果不随它变化
  @visibleForTesting
  static int? debugTempBudgetBytes;

  /// 上一次 [rasterize] 用了几个中间 pass、往覆盖率画布上画了几次（测试用）
  @visibleForTesting
  int debugLastIntermediatePasses = 0;
  @visibleForTesting
  int debugLastDraws = 0;

  /// 上一次 [rasterize] 中途把画布栅格化了几次（中间图攒得太多，或者按帧限量攒够了一段）
  @visibleForTesting
  int debugLastFlushes = 0;

  /// 上一次 [rasterize] 按格子分开画了几格（0 = 没有分，整张画布一次画）
  @visibleForTesting
  int debugLastCells = 0;

  /// 上一次 [rasterize]：各次 draw（含中间 pass）估的成本之和（[GpuPacer.strokeDrawCost]）、画的面积之和（像素）。
  /// 标定成本模型用（探针不入库：`docs/plan/spikes/probes/6h/`）
  double debugLastCost = 0;
  double debugLastDrawArea = 0;

  /// 进程里所有光栅化器累计：[rasterize] 的次数、往覆盖率画布上画的次数、中间 pass 数（测试、探针的计数
  /// 断言用；只增不减，用差值）。Impeller 上笔画类节点的成本由它们决定，不是像素数（每次 draw 约 0.5 ms、
  /// 每个 pass 约 2 ms）
  @visibleForTesting
  static int debugTotalRasterizations = 0;
  @visibleForTesting
  static int debugTotalDraws = 0;
  @visibleForTesting
  static int debugTotalIntermediatePasses = 0;

  /// 向外取整到整像素
  static ui.Rect _pixelAligned(ui.Rect r) => ui.Rect.fromLTRB(
    r.left.floorToDouble(),
    r.top.floorToDouble(),
    r.right.ceilToDouble(),
    r.bottom.ceilToDouble(),
  );

  /// [strokes] 在 [frame] 上的覆盖率图（调用方持有）。画布像素 = [frame] 的像素。
  ///
  /// [region]：只画 [frame] 的像素网格上的这个矩形（整数；可以伸到 `[0, width) × [0, height)` 之外，
  /// 例如比源图大的覆盖率 frame、规范空间的一个 tile），结果是矩形那么大的图。不给时是整个 frame。
  /// 画布平移到矩形的左上角，**点的坐标和 shader 里的像素坐标都不变**，所以矩形里每个像素的结果与
  /// 画整个 frame 时逐位相同（把点平移到矩形局部的话 float32 的舍入不同，会差 1 级）；外包与矩形
  /// 不相交的笔画和块直接跳过。
  ///
  /// [base]：同一个 [frame]、同一个 [region] 上前面那些笔画的覆盖率图，接着往上画。笔画按顺序合成进
  /// 画布，画布与中间图都是 8 位，所以结果与把前面的笔画和 [strokes] 一起从头画相同（跨次渲染的
  /// 覆盖率缓存靠这一点）
  ///
  /// [baseOrigin]：[base] 的左上角在 [frame] 的像素网格上的位置（整数）。给了它 [base] 可以比 [region] 大——只用
  /// 落在 [region] 里的那一块（原样拷贝，逐字节），但必须盖住 [region]。实时会话每帧在一小块脏矩形上接着已提交的
  /// 整块覆盖率画（阶段 7b）：不用先把那一小块裁出来（少一个 pass）。不给时 [base] 就是 [region] 那么大
  ///
  /// [deferred]：最后那个画布的 pass 不等它提交完（`rasterizePass` 的 `deferred`；实时会话每帧的 pass）。调用方保证
  /// 后面有人用到这张图；这时中间 pass 栅化失败不在这里报
  ///
  /// [fold]：[strokes] 的最后一笔是涂抹中的一笔，它已经定下来的块折好的结果在这里面（同一个 [frame]），这一次接着用、
  /// 接着折。结果与不给时逐位相同。[region] 伸到它的 `clip` 外面时当没有给
  ///
  /// [checkpoint]：每次中途把画布栅格化之后调用并等它（按帧限量把一张画布切成了几段时，段与段之间）。调用方在
  /// 这里让路、取消（抛异常：中间结果都已释放）
  Future<ui.Image> rasterize(
    RasterFrame frame,
    Iterable<Stroke> strokes, {
    ui.Image? base,
    ui.Offset? baseOrigin,
    ui.Rect? region,
    StrokeFold? fold,
    Future<void> Function()? checkpoint,
    bool deferred = false,
  }) => _rasterize(
    frame, strokes, null, //
    base: base, baseOrigin: baseOrigin, region: region, fold: fold, checkpoint: checkpoint, deferred: deferred,
  );

  /// 带颜色门的光栅化（自动蒙版）：参数和结果的约定与 [rasterize] 相同；[strokes] 的每一笔（擦除的也是）每一段的
  /// 笔尖值和沉积再乘这一段的颜色门（`dab_coverage_gated.frag`）。[gate] 的导向图要盖住 [StrokeGate.neededFor] 画的矩形；
  /// 给了 [fold] 时是它的 [StrokeFold.clip] 要读的，而且用着同一份 [fold] 的各次的门相同（容差、导向图的内容、定下来
  /// 的点的参照色）
  Future<ui.Image> rasterizeGated(
    RasterFrame frame,
    Iterable<Stroke> strokes,
    StrokeGate gate, {
    ui.Image? base,
    ui.Offset? baseOrigin,
    ui.Rect? region,
    StrokeFold? fold,
    Future<void> Function()? checkpoint,
    bool deferred = false,
  }) => _rasterize(
    frame, strokes, gate, //
    base: base, baseOrigin: baseOrigin, region: region, fold: fold, checkpoint: checkpoint, deferred: deferred,
  );

  Future<ui.Image> _rasterize(
    RasterFrame frame,
    Iterable<Stroke> strokes,
    StrokeGate? gate, {
    ui.Image? base,
    ui.Offset? baseOrigin,
    ui.Rect? region,
    StrokeFold? fold,
    Future<void> Function()? checkpoint,
    bool deferred = false,
  }) async {
    final canvasRect =
        region ?? ui.Rect.fromLTWH(0, 0, frame.width.toDouble(), frame.height.toDouble());
    assert(
      gate == null ||
          (gate.guide.width == gate.guideRect.width &&
              gate.guide.height == gate.guideRect.height &&
              gate.guideRect.intersect(gate.neededFor(canvasRect)) == gate.neededFor(canvasRect)),
      '导向图 ${gate.guideRect} 没有盖住 $canvasRect 要读的 ${gate.neededFor(canvasRect)}（规范层 ${gate.layerRect}）',
    );
    assert(
      canvasRect == _pixelAligned(canvasRect) && canvasRect.width >= 1 && canvasRect.height >= 1,
      'region 要在整像素上：$canvasRect',
    );
    final width = canvasRect.width.toInt(), height = canvasRect.height.toInt();
    assert(base == null || baseOrigin != null || (base.width == width && base.height == height));
    assert(
      base == null ||
          baseOrigin == null ||
          (baseOrigin == ui.Offset(baseOrigin.dx.roundToDouble(), baseOrigin.dy.roundToDouble()) &&
              (baseOrigin & ui.Size(base.width.toDouble(), base.height.toDouble())).contains(canvasRect.topLeft) &&
              baseOrigin.dx + base.width >= canvasRect.right &&
              baseOrigin.dy + base.height >= canvasRect.bottom),
      'base（左上角 $baseOrigin，${base.width}×${base.height}）没有盖住 $canvasRect',
    );
    final baseAt = baseOrigin ?? canvasRect.topLeft;
    debugLastIntermediatePasses = 0;
    debugLastDraws = 0;
    debugLastFlushes = 0;
    debugLastCells = 0;
    debugLastCost = 0;
    debugLastDrawArea = 0;
    debugTotalRasterizations++;
    final trace = debugPassTrace;
    final traceStart = trace == null ? 0 : Timeline.now;

    // 每一笔在这个 frame 上的折线和外包（整像素）；碰不到画布的不要
    final prepared = <_PreparedStroke>[];
    if (fold != null && fold.clip.expandToInclude(canvasRect) != fold.clip) fold = null;
    assert(fold == null || fold.frame == frame);
    final live = fold == null ? null : strokes.last;
    for (final s in strokes) {
      if (s.points.isEmpty || s.opacity <= 0 || s.flow <= 0) continue;
      final line = identical(s, live) ? fold!.begin(s) : StrokePolyline.of(s, frame);
      final bounds = _pixelAligned(line.boundsOf(0, line.length, kStrokeAaPx));
      final rect = bounds.intersect(canvasRect);
      if (rect.isEmpty || rect.width <= 0 || rect.height <= 0) continue;
      prepared.add((stroke: s, line: line, bounds: bounds, gate: gate == null ? null : _GatedStroke.of(gate, s)));
    }
    if (prepared.isEmpty || !identical(prepared.last.stroke, live)) fold = null;
    final cells = fold != null ? null : _cellsFor(prepared, canvasRect);
    final result = cells == null
        ? await _rasterizeCanvas(
            prepared, canvasRect, //
            base: base, baseOrigin: baseAt, fold: fold, checkpoint: checkpoint, deferred: deferred,
          )
        : await _rasterizeCells(prepared, canvasRect, cells, base: base, baseOrigin: baseAt, checkpoint: checkpoint);
    trace?.call(
      'strokes=${prepared.length} draws=$debugLastDraws mid=$debugLastIntermediatePasses '
      'flush=$debugLastFlushes cells=$debugLastCells',
      traceStart,
      Timeline.now,
      width,
      height,
    );
    return result;
  }

  /// 大画布上笔画多的时候按格子分开画的门槛：画布不小于这么多像素（更小的画布中途停一次只多拷一小张图，不用分）
  static const int kStrokeSplitMinPixels = 1500000;

  /// 测试用：代替 [kStrokeSplitMinPixels]
  @visibleForTesting
  static int? debugSplitMinPixels;

  /// 分格时格子的边长范围（画布像素）
  static const double kStrokeCellMinEdge = 256, kStrokeCellMaxEdge = 1024;

  /// 按帧限量开着、画布大、笔画的成本超过两段时：把画布 [canvasRect] 均分成几格，每一格大约一段的工作。
  /// 不用分时为 null。
  ///
  /// 为什么大画布不「画一段、栅格化、在结果上接着画」：每停一次要多一个画满整张画布的 pass（拷底图、MSAA 的
  /// resolve、栅格线程分配渲染目标），2304FPN6DC 上 7 MP 的画布一个这样的 pass 要 35–60 ms——三个组件的整幅
  /// 覆盖率切成 57 段，提交裁剪 → 预览从 1.6 s 变成 3.3 s。按格子分开画，每一格只画自己那么大的 pass（加起来还是
  /// 一张画布的面积），最后拼一次：多出来的只有拼的那一个 pass，与分成几段无关。没有笔画的格子不画
  List<ui.Rect>? _cellsFor(List<_PreparedStroke> strokes, ui.Rect canvasRect) {
    if (!GpuPacer.enabled) return null;
    final area = canvasRect.width * canvasRect.height;
    if (area < (debugSplitMinPixels ?? kStrokeSplitMinPixels)) return null;
    var est = 0.0;
    for (final p in strokes) {
      final r = p.bounds.intersect(canvasRect);
      est += GpuPacer.strokeDrawCost(r.width * r.height, accum: p.line.needsAccum, gated: p.gate != null);
    }
    final piece = GpuPacer.pieceMs;
    if (est < 2 * piece) return null;
    final want = (est / piece).ceil();
    final edge = math.sqrt(area / want).clamp(kStrokeCellMinEdge, kStrokeCellMaxEdge);
    final nx = (canvasRect.width / edge).ceil(), ny = (canvasRect.height / edge).ceil();
    if (nx * ny < 2) return null;
    final w = canvasRect.width.toInt(), h = canvasRect.height.toInt();
    double x(int i) => canvasRect.left + (w * i ~/ nx);
    double y(int j) => canvasRect.top + (h * j ~/ ny);
    return [
      for (var j = 0; j < ny; j++)
        for (var i = 0; i < nx; i++) ui.Rect.fromLTRB(x(i), y(j), x(i + 1), y(j + 1)),
    ];
  }

  /// 按格子（[cells]，互不重叠、盖满 [canvasRect]）分开画，再拼成一张。每一格是 frame 的像素网格上的一个矩形，
  /// 画法与单独以它为 `region` 时相同（画布平移、点坐标不变、只带碰到它的笔画），所以拼起来与整张一次画逐位相同
  Future<ui.Image> _rasterizeCells(
    List<_PreparedStroke> strokes,
    ui.Rect canvasRect,
    List<ui.Rect> cells, {
    ui.Image? base,
    required ui.Offset baseOrigin,
    Future<void> Function()? checkpoint,
  }) async {
    final parts = <(ui.Image, ui.Rect)>[];
    try {
      for (final cell in cells) {
        final mine = [for (final p in strokes) if (p.bounds.overlaps(cell)) p];
        // 没有笔画碰到这一格：拼的时候就是底图的这一块（没有底图时是空的）
        if (mine.isEmpty) continue;
        final img = await _rasterizeCanvas(mine, cell, base: base, baseOrigin: baseOrigin, checkpoint: checkpoint);
        parts.add((img, cell));
        debugLastCells++;
        // 格与格之间：调用方可以在这里让路、取消
        if (checkpoint != null) await checkpoint();
      }
      final recorder = ui.PictureRecorder();
      final c = ui.Canvas(recorder)..translate(-canvasRect.left, -canvasRect.top);
      final copy = ui.Paint()..blendMode = ui.BlendMode.src;
      if (base != null) c.drawImage(base, baseOrigin, copy);
      for (final (img, cell) in parts) {
        c.drawImage(img, cell.topLeft, copy);
      }
      final pic = recorder.endRecording();
      try {
        return await rasterizePass(pic, canvasRect.width.toInt(), canvasRect.height.toInt(), heavy: true);
      } finally {
        pic.dispose();
      }
    } finally {
      for (final (img, _) in parts) {
        img.dispose();
      }
    }
  }

  /// 把 [strokes]（按顺序）画进 frame 的像素网格上的矩形 [canvasRect]，结果是它那么大的图。[base]：前面那些笔画的
  /// 结果，它的左上角在 [baseOrigin]（可以比 [canvasRect] 大：只用到落在里面的那一块）。[fold] 是最后一笔的
  Future<ui.Image> _rasterizeCanvas(
    List<_PreparedStroke> strokes,
    ui.Rect canvasRect, {
    ui.Image? base,
    required ui.Offset baseOrigin,
    StrokeFold? fold,
    Future<void> Function()? checkpoint,
    bool deferred = false,
  }) async {
    final width = canvasRect.width.toInt(), height = canvasRect.height.toInt();
    final origin = canvasRect.topLeft;
    // 一次光栅化里的笔画要么都带门，要么都不带
    final gated = strokes.isNotEmpty && strokes.first.gate != null;
    final maxChunks = gated ? kStrokeGatedChunksPerDraw : kStrokeChunksPerDraw;
    final perDraw = (debugChunksPerDraw ?? maxChunks).clamp(1, maxChunks);
    final budget = debugTempBudgetBytes ?? kStrokeTempBudgetBytes;

    // 画布平移到 canvasRect 的左上角（整数）；之后的 draw 都用 frame 的像素坐标
    ui.Canvas begin(ui.PictureRecorder r, ui.Image? under, ui.Offset at) {
      final c = ui.Canvas(r)..translate(-origin.dx, -origin.dy);
      if (under != null) {
        c.drawImage(under, at, ui.Paint()..blendMode = ui.BlendMode.src);
      }
      return c;
    }

    ui.PictureRecorder? recorder = ui.PictureRecorder();
    var canvas = begin(recorder, base, baseOrigin);
    // 画布这个 pass 本身的成本（接着画时拷一遍底图）；这张画布上已经录了多少笔画 draw 的成本在 temps 里（[GpuPacer]）
    final canvasCost = GpuPacer.passCost(width, height);
    // 覆盖率画布这个 pass 的 shader（一个 pass 一个，录制完释放）
    NamedUniforms? u;
    // 还没检查、没释放的图：中间图（deferred，画布这个 pass 等完之后检查）、上一次中途栅格化的
    // 画布。画布栅格化之后释放
    final temps = _Temps();
    final live = fold == null ? null : strokes.last.stroke;
    try {
      for (final p in strokes) {
        final s = p.stroke;
        final rect = p.bounds.intersect(canvasRect);
        if (rect.isEmpty || rect.width <= 0 || rect.height <= 0) continue;
        final folding = identical(s, live) ? fold : null;
        final chunks = folding != null ? const <_StrokeChunk>[] : _StrokeChunk.of(p.line, rect);
        if (folding == null && chunks.isEmpty) continue;
        final accum = p.line.needsAccum;
        final paint = ui.Paint()
          ..blendMode = s.mode == StrokeMode.erase ? ui.BlendMode.dstOut : ui.BlendMode.srcOver;

        // 每个区域的最后一组画进覆盖率画布
        Future<void> draw(_RegionDraw d) async {
          final shader = u ??= NamedUniforms.of(shaders, _shaderOf(p));
          _bind(shader, p, d, accum: accum, output: true);
          canvas.drawRect(d.drawRect, paint..shader = shader.shader);
          debugLastDraws++;
          debugTotalDraws++;
          temps.cost += _account(p, d.drawRect, accum: accum);

          // 按帧限量：这张画布上的 draw 攒够一段就停（大画布上每停一次要拷一整张底图：一段至少是它的几倍）
          if (temps.bytes < budget && !GpuPacer.pieceFull(temps.cost, canvasCost: canvasCost)) return;
          // 中间图攒得太多，或者这张画布上的 draw 攒够了一段（按帧限量）：把到目前为止的画布栅格化，
          // 释放中间图，在结果上接着画。区域互不重叠、每个区域的 draw 已经是这一笔在那里的完整结果，
          // 所以可以在一笔中间停下（与 base 同理，结果不变）
          final pic = recorder!.endRecording();
          recorder = null;
          shader.dispose();
          u = null;
          final ui.Image soFar;
          try {
            soFar = await rasterizePass(pic, width, height, heavy: true, cost: canvasCost + temps.cost);
            debugLastFlushes++;
          } finally {
            pic.dispose();
          }
          temps.cost = 0;
          try {
            temps.check();
          } catch (_) {
            soFar.dispose();
            rethrow;
          }
          temps
            ..dispose()
            ..images.add(soFar);
          // 段与段之间：调用方可以在这里让路、取消
          if (checkpoint != null) await checkpoint();
          final r = recorder = ui.PictureRecorder();
          canvas = begin(r, soFar, origin);
        }

        if (folding != null) {
          await _drawFolded(p, folding, rect, accum: accum, perDraw: perDraw, temps: temps, draw: draw);
        } else {
          await _drawChunks(p, chunks, rect, accum: accum, perDraw: perDraw, temps: temps, draw: draw);
        }
      }
      final pic = recorder!.endRecording();
      recorder = null;
      u?.dispose();
      u = null;
      final ui.Image result;
      try {
        result = await rasterizePass(pic, width, height, heavy: true, deferred: deferred, cost: canvasCost + temps.cost);
      } finally {
        pic.dispose();
      }
      // 不等的时候中间图的栅化任务还没有执行，查不出失败（见 [rasterize] 的 `deferred`）
      if (deferred) return result;
      try {
        temps.check();
      } catch (_) {
        result.dispose();
        rethrow;
      }
      return result;
    } finally {
      u?.dispose();
      recorder?.endRecording().dispose();
      temps.dispose();
    }
  }

  /// 涂抹中的一笔（[fold]）画在 [rect] 里，画出来的与 [_drawChunks] 带上全部的块逐位相同。
  ///
  /// 碰到的格子都还没有折好的图、每个区域一次 draw 就装得下时，画法也与它相同。否则一格一格地画：从那一格折好的图
  /// 接着画余下的块（折过的之后、碰到这里的）；一次 draw 装不下时当场把定下来的都折进去，余下的就只有末尾没有定下来的
  /// 一两块。这一帧没有当场折过时再挑一格折好、给之后的帧用，最多一格：余下的块快装不下了的（[StrokeFold.ahead]）、
  /// 攒了很多块还没有折的（[StrokeFold.first]）
  Future<void> _drawFolded(
    _PreparedStroke p,
    StrokeFold fold,
    ui.Rect rect, {
    required bool accum,
    required int perDraw,
    required _Temps temps,
    required Future<void> Function(_RegionDraw d) draw,
  }) async {
    final cells = fold.cellsIn(rect);
    final tail = [for (var k = fold.finalChunks; k < p.line.chunkCount; k++) k];
    StrokeFoldCell? next;
    var most = 0;
    final first = StrokeFold.first(perDraw);
    void consider(StrokeFoldCell cell, int left, int enough) {
      if (cell.unfoldedCount == 0 || left <= most) return;
      if (left < enough && cell.unfoldedCount < first) return;
      next = cell;
      most = left;
    }

    if (cells.every((c) => c.image == null)) {
      final chunks = _StrokeChunk.of(p.line, rect);
      if (chunks.isEmpty) return;
      final regions = planRegions(rect, [for (final c in chunks) c.rect], perDraw);
      if (regions.every((r) => r.chunks.length <= perDraw)) {
        await _drawChunks(p, chunks, rect, accum: accum, perDraw: perDraw, temps: temps, draw: draw);
        for (final cell in cells) {
          consider(cell, cell.unfoldedCount, first);
        }
        if (next != null) await _foldCell(p, next!, perDraw);
        fold.trim();
        return;
      }
    }
    var folded = false;
    for (final cell in cells) {
      final region = cell.bounds.intersect(rect);
      var chunks = _StrokeChunk.of(p.line, region, cell.unfolded.followedBy(tail));
      if (chunks.length > perDraw && cell.unfoldedCount > 0) {
        await _foldCell(p, cell, perDraw);
        folded = true;
        chunks = _StrokeChunk.of(p.line, region, tail);
      }
      final prev = cell.image != null && cell.rect.overlaps(region) ? (image: cell.image!, rect: cell.rect) : null;
      if (chunks.isEmpty) {
        if (prev == null) continue;
        chunks = [_StrokeChunk.none];
      }
      // 整格一起画，不再分区域：没有块碰到的地方也要把 [prev] 带过来
      await draw(
        chunks.length <= perDraw
            ? _RegionDraw(region, chunks, prev)
            : await _relay(p, chunks, region, from: prev, accum: accum, perDraw: perDraw, temps: temps),
      );
      consider(cell, chunks.length, StrokeFold.ahead(perDraw));
    }
    if (!folded && next != null) await _foldCell(p, next!, perDraw);
    fold.trim();
  }

  /// 把 [cell] 里定下来的、还没有折的块都折进它的图：一个 pass——旧图原样拷过去，新的块接在它上面画（模式 0）；
  /// 一次 draw 装不下的区域先接力。图留到之后的帧，所以另存一份、不带着它的输入（[detachImage]）
  Future<void> _foldCell(_PreparedStroke p, StrokeFoldCell cell, int perDraw) async {
    StrokeFold.debugFolds++;
    // 压力控制流量的一笔，后面的点流量可以小于 1，开头却还没有：累积也要留着
    final accum = p.line.needsAccum || p.stroke.pressure.flow;
    final chunks = _StrokeChunk.of(p.line, cell.bounds, cell.unfolded);
    final prev = cell.image == null ? null : (image: cell.image!, rect: cell.rect);
    final area = _RegionDraw(cell.bounds, chunks, null).drawRect;
    final rect = prev == null ? area : area.expandToInclude(prev.rect);
    final width = rect.width.toInt(), height = rect.height.toInt();
    final temps = _Temps();
    final u = NamedUniforms.of(shaders, _shaderOf(p));
    final recorder = ui.PictureRecorder();
    ui.Picture? pic;
    try {
      try {
        final canvas = ui.Canvas(recorder)..translate(-rect.left, -rect.top);
        if (prev != null) canvas.drawImage(prev.image, prev.rect.topLeft, ui.Paint()..blendMode = ui.BlendMode.src);
        Future<void> draw(_RegionDraw d) async {
          _bind(u, p, d, accum: accum, output: false);
          canvas.drawRect(d.drawRect, ui.Paint()..shader = u.shader);
          temps.cost += _account(p, d.drawRect, accum: accum);
        }

        await _drawChunks(p, chunks, area, from: prev, accum: accum, perDraw: perDraw, temps: temps, draw: draw);
      } finally {
        pic = recorder.endRecording();
        u.dispose();
      }
      final cost = GpuPacer.passCost(width, height) + temps.cost;
      final image = await detachImage(
        await rasterizePass(pic, width, height, heavy: true, deferred: true, cost: cost),
      );
      debugLastIntermediatePasses++;
      debugTotalIntermediatePasses++;
      try {
        // 另存等过的话中间图也都栅化过了；不等的那条路上由调用方查（`rasterizePass` 的 `deferred`）
        if (!deferredResultsNeedMark) temps.check();
      } catch (_) {
        image.dispose();
        rethrow;
      }
      cell.put(image, rect);
    } finally {
      pic?.dispose();
      temps.dispose();
    }
  }

  /// 把一笔的 [chunks]（按笔画里的顺序）画在 [rect] 里，接在 [from] 后面：分成互不重叠的区域（[planRegions]），每个区域
  /// 只带与它相交的那几块；一次 draw 装不下的区域先接力（[_relay]），最后一组交给 [draw]。没有块的区域不画，那里的
  /// [from] 由调用方先拷好
  Future<void> _drawChunks(
    _PreparedStroke p,
    List<_StrokeChunk> chunks,
    ui.Rect rect, {
    _PrevImage? from,
    required bool accum,
    required int perDraw,
    required _Temps temps,
    required Future<void> Function(_RegionDraw d) draw,
  }) async {
    for (final r in planRegions(rect, [for (final c in chunks) c.rect], perDraw)) {
      final mine = [for (final i in r.chunks) chunks[i]];
      final d = mine.length <= perDraw
          ? _RegionDraw(r.rect, mine, from)
          : await _relay(p, mine, r.rect, from: from, accum: accum, perDraw: perDraw, temps: temps);
      await draw(d);
    }
  }

  /// 一个区域里按 [perDraw] 块一组接力，第一组接在 [from] 后面：除最后一组外各一个中间 pass；返回最后一组和它要读的
  /// 那张图。途中的图都在 [temps] 里
  Future<_RegionDraw> _relay(
    _PreparedStroke p,
    List<_StrokeChunk> chunks,
    ui.Rect rect, {
    _PrevImage? from,
    required bool accum,
    required int perDraw,
    required _Temps temps,
  }) async {
    final budget = debugTempBudgetBytes ?? kStrokeTempBudgetBytes;
    final last = (chunks.length - 1) ~/ perDraw * perDraw;
    _PrevImage? prev;
    // 这条链上更早的中间图，后一张的绘制记录引用着它们
    final older = _Temps();
    try {
      for (var c0 = 0; c0 < last; c0 += perDraw) {
        final group = _RegionDraw(rect, chunks.sublist(c0, c0 + perDraw), prev ?? from);
        final next = await _intermediatePass(p, group, accum: accum);
        temps.cost += _account(p, rect, accum: accum);
        if (prev != null) older.add(prev.image);
        prev = (image: next, rect: rect);
        debugLastIntermediatePasses++;
        debugTotalIntermediatePasses++;
        if (older.images.isNotEmpty && temps.bytes + older.bytes >= budget) {
          // 这条链攒得太多：等最新的一张完成（它前面的都已经完成），检查并释放更早的
          prev = null; // 失败时 settleDeferredPass 已经把它释放了
          prev = (image: await settleDeferredPass(next), rect: rect);
          older
            ..check()
            ..dispose();
        }
      }
    } catch (_) {
      prev?.image.dispose();
      older.dispose();
      rethrow;
    }
    older.images.forEach(temps.add);
    if (prev != null) temps.add(prev.image);
    return _RegionDraw(rect, chunks.sublist(last), prev);
  }

  /// 测试用：[stroke] 在 [rect]（frame 的像素网格上的整数矩形）里的头 [count] 块的中间图（模式 0：R = 到这一组为止的
  /// fMax，G = 累积）。[gate] 不为 null 时是带门的
  @visibleForTesting
  Future<ui.Image> debugIntermediate(RasterFrame frame, Stroke stroke, ui.Rect rect, int count, {StrokeGate? gate}) async {
    final line = StrokePolyline.of(stroke, frame);
    final p = (stroke: stroke, line: line, bounds: rect, gate: gate == null ? null : _GatedStroke.of(gate, stroke));
    final chunks = _StrokeChunk.of(line, rect).sublist(0, count);
    return await settleDeferredPass(
      await _intermediatePass(p, _RegionDraw(rect, chunks, null), accum: line.needsAccum),
    );
  }

  static ShaderId _shaderOf(_PreparedStroke p) => p.gate == null ? ShaderId.dabCoverage : ShaderId.dabCoverageGated;

  /// 一次 draw（或者一个中间 pass）的成本：[p] 这一笔画 [rect] 里的像素；[accum] = 要算 flow 的累积
  double _account(_PreparedStroke p, ui.Rect rect, {required bool accum}) {
    final area = rect.width * rect.height;
    final cost = GpuPacer.strokeDrawCost(area, accum: accum, gated: p.gate != null);
    debugLastCost += cost;
    debugLastDrawArea += area;
    return cost;
  }

  /// 把一笔的外包 [rect] 分成互不重叠的区域，每个区域带着与它相交的块的下标（按笔画里的顺序）。
  /// [chunkRects] 是各块的外包（整像素）。没有块的区域不出现在结果里。
  ///
  /// 块数不超过 [perDraw] 的区域一次 draw 画完，不再分。超过的有两种办法：在这个区域里接力
  /// （每 [perDraw] 块一组，除最后一组外各一个中间 pass），或者沿长边对半分（分在整像素上）、两边
  /// 各自再选。选中间 pass 少的；一样多时选 draw 少的。约束：
  /// - 大于 [kStrokeMaxChainRegion] 的区域不接力（中间图太大），只能分；
  /// - 不大于 [kStrokeMinRegion] 的区域不再分。
  /// 一条不回头的长笔画分成几个区域就都不超过 [perDraw] 块了，没有中间 pass；笔尖比区域还大、或者
  /// 在一小块地方来回涂时，怎么分每一边都与差不多全部的块相交，分开只会各接力一遍，所以整个接力
  @visibleForTesting
  static List<({ui.Rect rect, List<int> chunks})> planRegions(
    ui.Rect rect,
    List<ui.Rect> chunkRects,
    int perDraw,
  ) {
    // 代价 = 中间 pass 数 + 很小的系数 × draw 数
    const drawCost = 1 / 1024;
    ({double cost, List<({ui.Rect rect, List<int> chunks})> regions}) best(ui.Rect r, List<int> c) {
      if (c.isEmpty) return (cost: 0, regions: const []);
      final whole = (
        cost: (c.length - 1) ~/ perDraw + drawCost,
        regions: [(rect: r, chunks: c)],
      );
      final size = math.max(r.width, r.height);
      if (c.length <= perDraw || size <= kStrokeMinRegion) return whole;
      final ui.Rect a, b;
      if (r.width >= r.height) {
        final mid = r.left + (r.width / 2).floorToDouble();
        a = ui.Rect.fromLTRB(r.left, r.top, mid, r.bottom);
        b = ui.Rect.fromLTRB(mid, r.top, r.right, r.bottom);
      } else {
        final mid = r.top + (r.height / 2).floorToDouble();
        a = ui.Rect.fromLTRB(r.left, r.top, r.right, mid);
        b = ui.Rect.fromLTRB(r.left, mid, r.right, r.bottom);
      }
      final ca = [for (final i in c) if (chunkRects[i].overlaps(a)) i];
      final cb = [for (final i in c) if (chunkRects[i].overlaps(b)) i];
      final canChain = size <= kStrokeMaxChainRegion;
      // 两边都还与全部块相交：再分也分不开（每一半的代价都不会比整个低），不用往下试
      if (canChain && ca.length == c.length && cb.length == c.length) return whole;
      final sa = best(a, ca), sb = best(b, cb);
      final split = (cost: sa.cost + sb.cost, regions: [...sa.regions, ...sb.regions]);
      return canChain && whole.cost <= split.cost ? whole : split;
    }

    return best(rect, [for (var i = 0; i < chunkRects.length; i++) i]).regions;
  }

  /// 一个区域里一组块的中间 pass：区域那么大的图，R = 到这一组为止的 fMax，G = 累积（`dab_coverage.frag` 的
  /// 模式 0）。`d.prev` 是前面的结果（不由这里释放）
  Future<ui.Image> _intermediatePass(_PreparedStroke p, _RegionDraw d, {required bool accum}) async {
    final rect = d.rect;
    final recorder = ui.PictureRecorder();
    final u = NamedUniforms.of(shaders, _shaderOf(p));
    final ui.Picture pic;
    try {
      // 画布平移到 rect 的左上角（整数）；shader 里的坐标仍是覆盖率画布的像素
      final canvas = ui.Canvas(recorder)..translate(-rect.left, -rect.top);
      _bind(u, p, d, accum: accum, output: false);
      // 没画到的地方是透明黑 = (fMax 0, 累积 0)。shader 输出的 alpha 是 1，srcOver 就是覆盖
      canvas.drawRect(d.drawRect, ui.Paint()..shader = u.shader);
    } finally {
      pic = recorder.endRecording();
      u.dispose();
    }
    try {
      // 成本由调用方记在画布这个 pass 上（它是 deferred，自己不等）
      return await rasterizePass(
        pic,
        rect.width.toInt(),
        rect.height.toInt(),
        heavy: true,
        deferred: true,
        cost: 0,
      );
    } finally {
      pic.dispose();
    }
  }

  /// 把一次 draw 的块（`d.chunks`，最多 [kStrokeChunksPerDraw] 块，带门的 [kStrokeGatedChunksPerDraw] 块，按笔画里的
  /// 顺序，不必相邻）绑定到 [u]。
  /// [output] = true 是画进覆盖率画布的 draw，false 写中间图
  void _bind(NamedUniforms u, _PreparedStroke p, _RegionDraw d, {required bool accum, required bool output}) {
    final s = p.stroke, line = p.line, chunks = d.chunks, prev = d.prev;
    final gate = p.gate;
    assert(chunks.isNotEmpty && chunks.length <= (gate == null ? kStrokeChunksPerDraw : kStrokeGatedChunksPerDraw));
    final last = line.length - 1;
    final pts = <double>[];
    final groups = <double>[];
    final boxes = <double>[];
    final infos = <double>[];
    for (final c in chunks) {
      pts.addAll(c.points);
      groups.addAll(c.groups);
      boxes.addAll([c.box.left, c.box.top, c.box.right, c.box.bottom]);
      infos.addAll(c.info);
    }
    u.vec4Array('uPts', pts);
    u.vec4Array('uGroups', groups);
    u.vec4Array('uChunkBox', boxes);
    u.vec4Array('uChunk', infos);
    u.vec4('uLast', line.x[last], line.y[last], line.r[last], line.logFlow[last]);
    u.vec4('uTip', s.hardness.clamp(0.0, 1.0), kStrokeAaPx, accum ? 1 : 0, s.opacity.clamp(0.0, 1.0));
    u.vec4('uOut', chunks.length.toDouble(), output ? 1 : 0, prev != null ? 1 : 0, 0);
    if (prev != null) {
      final r = prev.rect;
      u.vec4('uPrevRect', r.left, r.top, r.width, r.height);
    } else {
      u.vec4('uPrevRect', 0, 0, 1, 1);
    }
    // 没有 uPrev 的 draw 也要绑一张图
    u.sampler('uPrev', prev?.image ?? blankSamplerImage());
    if (gate != null) gate.bind(u, line, chunks);
    u.debugExpectAll(shaderUniformNames[_shaderOf(p)]!);
  }
}

/// 一笔带门的光栅化要的东西：门的参数、这一笔每个点的参照色
final class _GatedStroke {
  final StrokeGate gate;
  final Uint8List refs;

  const _GatedStroke._(this.gate, this.refs);

  factory _GatedStroke.of(StrokeGate gate, Stroke s) {
    final refs = gate.refsOf(s);
    assert(refs.length == s.points.length * 3, '参照色 ${refs.length} 个字节，这一笔 ${s.points.length} 个点');
    return _GatedStroke._(gate, refs);
  }

  /// `dab_coverage_gated.frag` 比不带门的多出来的那些：容差、导向图、[chunks] 的参照色
  void bind(NamedUniforms u, StrokePolyline line, List<_StrokeChunk> chunks) {
    u.vec4('uGate', f32Div(1, gate.tolerance.clamp(kAutoMaskMinTolerance, 1.0)), 0, 0, 0);
    final g = gate.guideRect, v = gate.layerRect;
    u.vec4('uGuideRect', g.left, g.top, f32Div(1, g.width), f32Div(1, g.height));
    u.vec4('uGuideValid', v.left, v.top, v.right, v.bottom);
    u.sampler('uGuide', gate.guide);
    final last = line.index[line.length - 1] * 3;
    u.vec4('uLastRef', refs[last].toDouble(), refs[last + 1].toDouble(), refs[last + 2].toDouble(), 0);
    // 每个点一个 float，R·65536 + G·256 + B
    final packed = <double>[];
    for (final c in chunks) {
      final n = c.info[0].toInt();
      for (var i = 0; i < kStrokeChunkPoints; i++) {
        final o = i < n ? line.index[c.start + i] * 3 : -1;
        packed.add(o < 0 ? 0 : refs[o] * 65536.0 + refs[o + 1] * 256.0 + refs[o + 2]);
      }
    }
    u.vec4Array('uRefs', packed);
  }
}

/// 一笔在某个 frame 上准备好的东西：折线、外包（含半径和抗锯齿边，向外取整到整像素，没有裁到画布）
/// [gate]：带颜色门时它的参数和这一笔的参照色
typedef _PreparedStroke = ({Stroke stroke, StrokePolyline line, ui.Rect bounds, _GatedStroke? gate});

/// 前面那些块的结果（`dab_coverage.frag` 的模式 0 的输出）和它在画布上的矩形；矩形之外当 0
typedef _PrevImage = ({ui.Image image, ui.Rect rect});

/// 一个区域 [rect] 里的一次 draw：带 [chunks] 这几块，接在 [prev] 后面
final class _RegionDraw {
  final ui.Rect rect;
  final List<_StrokeChunk> chunks;
  final _PrevImage? prev;

  const _RegionDraw(this.rect, this.chunks, this.prev);

  /// 要画的矩形：这几块的外包（整像素）；有 [prev] 时连同它的矩形（那里前面的块都可能有贡献）
  ui.Rect get drawRect {
    var all = prev?.rect ?? chunks.first.rect;
    for (final c in chunks) {
      if (!identical(c, _StrokeChunk.none)) all = all.expandToInclude(c.rect);
    }
    return all.intersect(rect);
  }
}

/// 还没检查、没释放的图，和记在同一个 pass 账上的成本
final class _Temps {
  final images = <ui.Image>[];

  /// [add] 进来的图一共多少字节（标称，8 位 RGBA）
  int bytes = 0;
  double cost = 0;

  void add(ui.Image image) {
    images.add(image);
    bytes += image.width * image.height * 4;
  }

  /// 不单独等的中间 pass（`rasterizePass` 的 `deferred`）栅化失败时不会自己报出来：后面那个 pass 等完之后
  /// （它们的栅化任务都排在前面）逐个检查
  void check() => images.forEach(throwIfRasterizationFailed);

  void dispose() {
    for (final img in images) {
      img.dispose();
    }
    images.clear();
    bytes = 0;
  }
}

/// 一笔的一块（最多 [kStrokeChunkPoints] 个点），按 `dab_coverage.frag` 的 uniform 布局准备好的数据
final class _StrokeChunk {
  /// 点：每个点 x, y, R, ln(1 − flow)，共 [kStrokeChunkPoints] 个（不足的补 0）
  final Float64List points;

  /// 每 4 段一组的外包（与块的外包同样外扩 R + 抗锯齿宽度），共 8 组（不足的补 0）：像素在外包之外时
  /// shader 跳过整组
  final Float64List groups;

  /// 全部点的外包（外扩 R + 抗锯齿宽度）；像素在它之外时这一块的贡献恰好是 0
  final ui.Rect box;

  /// [box] 向外取整到整像素、与这一笔在画布内的外包相交
  final ui.Rect rect;

  /// 点数、第一个点是不是这一笔的起点、最后一个点是不是终点、所有点的 R 是否相同（各 0 / 1）
  final List<double> info;

  /// 第一个点在折线里的下标
  final int start;

  const _StrokeChunk(this.points, this.groups, this.box, this.rect, this.info, this.start);

  /// 一个点都没有的一块：在哪里都没有贡献（只把前面的结果带过来的 draw 用）
  static final none = _StrokeChunk(
    Float64List(kStrokeChunkPoints * 4), Float64List(_kChunkGroups * 4), ui.Rect.zero, ui.Rect.zero, const [0, 0, 0, 0], 0, //
  );

  /// [line] 的各块（给了 [only] 时只要这几块，递增的序号），去掉完全在 [clip]（这一笔在画布内的外包）之外的
  static List<_StrokeChunk> of(StrokePolyline line, ui.Rect clip, [Iterable<int>? only]) {
    final last = line.length - 1;
    final out = <_StrokeChunk>[];
    for (final k in only ?? Iterable<int>.generate(line.chunkCount)) {
      final c = line.chunkAt(k);
      final box = line.boundsOf(c.start, c.end, kStrokeAaPx);
      final rect = StrokeRasterizer._pixelAligned(box).intersect(clip);
      if (rect.width <= 0 || rect.height <= 0) continue;
      final points = Float64List(kStrokeChunkPoints * 4);
      var sameRadius = true;
      for (var i = c.start, o = 0; i < c.end; i++) {
        if (line.r[i] != line.r[c.start]) sameRadius = false;
        points[o++] = line.x[i];
        points[o++] = line.y[i];
        points[o++] = line.r[i];
        points[o++] = line.logFlow[i];
      }
      final groups = Float64List(_kChunkGroups * 4);
      for (var g = c.start, o = 0; g < c.end - 1; g += _kGroupSegments) {
        final b = line.boundsOf(g, math.min(g + _kGroupSegments + 1, c.end), kStrokeAaPx);
        groups[o++] = b.left;
        groups[o++] = b.top;
        groups[o++] = b.right;
        groups[o++] = b.bottom;
      }
      out.add(
        _StrokeChunk(points, groups, box, rect, [
          (c.end - c.start).toDouble(),
          c.start == 0 ? 1 : 0,
          c.end - 1 == last ? 1 : 0,
          sameRadius ? 1 : 0,
        ], c.start),
      );
    }
    return out;
  }
}
