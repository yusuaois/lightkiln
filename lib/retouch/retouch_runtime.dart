import 'dart:math' as math;
import 'dart:ui' as ui;

import '../core/document/document.dart';
import '../core/geometry/raster_frame.dart';
import '../core/geometry/vec.dart';
import '../core/registry/retouch_tools.dart';
import '../render/graph/shader_registry.dart';
import '../render/graph/v2/named_uniforms.dart';
import '../render/graph/v2/passes.dart';
import '../render/raster/stroke_fold.dart';
import '../render/raster/stroke_rasterizer.dart';
import '../render/tiles/tile_id.dart';
import 'clone_tool.dart';
import 'heal_tool.dart';
import 'history_tool.dart';

/// 修饰工具插件的渲染侧（§3.1.5 ④、§3.1.8）。数据侧（工具 id、版本、ToolData 编解码）在
/// `lib/core/registry/retouch_tools.dart`，两边按 [toolId] 对应；文档模型保持纯数据，
/// shader 和绘制都在这里。
///
/// 插件不接触坐标换算、tile、缓存和图层合成：覆盖率由统一光栅化器给（[RetouchPaintContext.coverage]），
/// 画布和输入由执行器准备，合成规则由修饰层统一定义。插件只负责「这一笔从哪里取、怎么混」
abstract class RetouchToolRuntime {
  const RetouchToolRuntime();

  String get toolId;

  /// 这个工具用到的 shader（加进渲染图的 shader 检查；缺一个整次渲染失败）
  Set<ShaderId> get shaders;

  /// 这一笔从「段输入」读取的区域（C 像素，含 halo 和双线性的一圈）；null = 不读本层
  /// （例如历史画笔读快照）。依赖分段用它：读取区域与同一段里更早笔画的目标相交就开新段
  ui.Rect? readFootprint(RetouchStroke s);

  /// 这一笔能不能渲染（快照缺失的历史画笔、还没选源点的污点修复……不能时跳过，数据保留）
  bool canRender(RetouchStroke s, EditDocument doc) => true;

  /// 在段画布上画这一笔（一笔一次 draw，srcOver）
  Future<void> paint(RetouchPaintContext ctx, RetouchStroke s);

  /// 覆盖率矩形在笔画外包之外再扩的宽度（C 像素）：修复类工具要读目标外一圈（[retouchCoverageRect]）
  double coverageHalo(Stroke s) => 0;

  /// 画 [rect]（这一笔的覆盖率矩形，或其中一块）时从段输入读的像素矩形（[frame] 的像素网格，含双线性的
  /// 一圈，钳到层内：取样位置在层外时 shader 钳到边上的纹素，所以矩形也收到边上）；null = 不读段输入
  /// （例如历史画笔读快照）。按区域渲染时段输入只拼这一块（[RetouchPlan]）
  TileRect? readPixels(RetouchStroke s, TileRect rect, RasterFrame frame) => null;

  /// 一笔的覆盖率矩形太大时能不能按网格切成几块分别画（每块一个补丁）。修复的膜是整笔求的，不能切
  bool get splittable => true;

  /// 画这一笔要先求膜（修复类）：膜只取决于段输入，执行器按键缓存（[RetouchPaintContext.membranes]）
  bool get hasMembranes => false;
}

/// [rect] 平移 [o]（像素，可以是小数）后向外取整、再扩 1 个像素（双线性多读一圈），收到层（[frame] 的像素
/// 范围）里：整个落在层外时收成边上的一行 / 一列（shader 把取样位置钳到边上的纹素）
TileRect shiftedReadRect(TileRect rect, Vec2 o, RasterFrame frame) {
  final w = frame.width, h = frame.height;
  final l = (rect.left + o.x).floor() - 1, t = (rect.top + o.y).floor() - 1;
  final r = (rect.right + o.x).ceil() + 1, b = (rect.bottom + o.y).ceil() + 1;
  return TileRect(
    l.clamp(0, w - 1),
    t.clamp(0, h - 1),
    r.clamp(1, w),
    b.clamp(1, h),
  );
}

/// 这一笔写到的区域（C 像素）：笔画外包 + 抗锯齿边。依赖分段的「目标」
///
/// 抗锯齿边在 LOD m 下是 2^(m−1) 个 C 像素；这里按 4 个 C 像素算（到 LOD 3 都精确，更粗的 LOD
/// 下相邻两笔的抗锯齿边可能有亚像素的重叠，影响可以忽略）。层上比 r* 细的笔画（`dab_coverage.frag`）
/// 离中线 2^m 个 C 像素才为 0，到 LOD 2 精确。只管分段的语义；像素上的依赖用 [retouchCoverageRect]
ui.Rect retouchTargetBounds(RetouchStroke s) =>
    (s.stroke.bounds ?? ui.Rect.zero).inflate(4);

/// 修复类工具在目标外读取的邻域宽度（C 像素）：边界差值从这一圈取
double healHalo(Stroke s) => healHaloForRadius(s.radius);

/// 同上，按笔的半径（C 像素）算：落笔之前估检查点要备多大时用（那时还没有笔画）
double healHaloForRadius(double radius) => 0.5 * radius + 4;

/// 内置插件，按 [RetouchTool.toolId] 对应
const retouchRuntimes = <RetouchToolRuntime>[
  CloneToolRuntime(),
  HealToolRuntime(toolId: 'heal'),
  HealToolRuntime(toolId: 'spotHeal'),
  HistoryToolRuntime(),
];

RetouchToolRuntime? retouchRuntimeFor(String toolId) {
  for (final t in retouchRuntimes) {
    if (t.toolId == toolId) return t;
  }
  return null;
}

/// 快照在规范层里一块的 retouched 图（[RetouchPaintContext.snapshot]）
typedef RetouchSnapshotImage = ({ui.Image image, TileRect rect});

/// [s] 的覆盖率矩形：[frame]（规范层）的像素网格上「笔画外包 ⊕ [halo] ⊕ 抗锯齿边」向外取整再各加 2 个像素，
/// 裁到层内；与层不相交时为 null。修饰工具画一笔、依赖分析都用这个矩形（像素矩形，不是 C 的矩形：粗 LOD 上
/// 抗锯齿边和取整比 C 里的余量大）
TileRect? retouchCoverageRect(Stroke s, RasterFrame frame, {double halo = 0}) {
  final b = s.bounds;
  if (b == null) return null;
  final c = b.inflate(halo);
  final x0 = math.max(0, frame.toPixelX(c.left).floor() - 2);
  final y0 = math.max(0, frame.toPixelY(c.top).floor() - 2);
  final x1 = math.min(frame.width, frame.toPixelX(c.right).ceil() + 2);
  final y1 = math.min(frame.height, frame.toPixelY(c.bottom).ceil() + 2);
  if (x1 <= x0 || y1 <= y0) return null;
  return TileRect(x0, y0, x1, y1);
}

/// 修饰工具画一笔时能用的东西
final class RetouchPaintContext {
  final ShaderRegistry shaders;
  final StrokeRasterizer rasterizer;

  /// 画布：坐标是规范层的像素（[frame] 的像素网格）。整层画时画布就是整层；只画一块时画布已经平移到那一块
  /// 的左上角，照样按层的坐标画。已经画了这一笔之前的内容
  final ui.Canvas canvas;

  /// 段输入（同一段里的笔画都读它，§3.1.8 依赖分段）在层里 [inputRect] 那一块。要包住这一笔读的区域
  final ui.Image input;
  final TileRect inputRect;
  final RasterFrame frame;

  /// 源图 [0, W]×[0, H] 在画布上的像素范围（仿制 / 修复的源落在外面时不取）
  final ui.Rect sourcePixels;

  /// 只画这一块（层的像素矩形）；null = 这一笔的整个覆盖率矩形
  final TileRect? clip;

  /// H1：快照 [id] 在同一个 frame 上的 retouched 图，至少包住层里的 [rect]（执行器渲染、持有）；不能渲染时
  /// 为 null
  final Future<RetouchSnapshotImage?> Function(NodeId id, TileRect rect) snapshot;

  /// 修复类工具（[RetouchToolRuntime.hasMembranes]）的膜：执行器按键缓存（膜只取决于段输入，与画在哪张画布上
  /// 无关）。给出时工具调用它，缺的时候它调用 `compute` 求；返回的图归调用方（放进 [keepAlive]）。null = 直接求
  final Future<List<ui.Image>> Function(
    RetouchStroke s,
    Future<List<ui.Image>> Function() compute,
  )? membranes;

  /// 这一笔的覆盖率不等提交（`StrokeRasterizer.rasterize` 的 `deferred`）：实时会话每帧画这一笔时给——那一帧的 pass
  /// 一个都不等（`LiveSession`）。画布自己的 pass 由调用方按同样的办法栅格化
  final bool deferred;

  /// 涂抹中的一笔已经定下来的那些块折好的结果（`StrokeRasterizer.rasterize` 的 `fold`；不归这里）：只有实时会话画这一笔时给
  final StrokeFold? fold;

  /// 宽照片：这一笔之前的内容在层里 [rect] 上的那一块。宽图不能靠画布的 srcOver 混（`core/wide_mix.frag`）。普通照片为
  /// null
  final Future<ui.Image> Function(TileRect rect)? under;

  bool get wide => under != null;

  /// 录制进画布的 draw 引用的图：段栅格化之后由执行器释放
  final List<ui.Image> keepAlive;

  RetouchPaintContext({
    required this.shaders,
    required this.rasterizer,
    required this.canvas,
    required this.input,
    required this.inputRect,
    required this.frame,
    required this.sourcePixels,
    required this.snapshot,
    this.clip,
    this.membranes,
    this.deferred = false,
    this.fold,
    this.under,
    List<ui.Image>? keepAlive,
  }) : keepAlive = keepAlive ?? [];

  /// 把这一笔画进画布：[u] 的 shader 画满 [coverage] 的矩形 [rect]，画完释放它
  Future<void> draw(NamedUniforms u, ui.Image coverage, ui.Rect rect) async {
    if (wide) return blendWide(await passToRect(u, TileRect.enclosing(rect), deferred: deferred), coverage, rect);
    canvas.drawRect(rect, ui.Paint()..shader = u.shader);
    u.dispose();
  }

  /// 宽照片：[over]（[rect] 那么大，归这里释放）按 [coverage] 混在这一笔之前的内容上，画进画布
  Future<void> blendWide(ui.Image over, ui.Image coverage, ui.Rect rect) async {
    keepAlive.add(over);
    final at = TileRect.enclosing(rect);
    final below = await under!(at);
    keepAlive.add(below);
    final out = await mixWide(shaders, below, over, coverage, deferred: deferred);
    keepAlive.add(out);
    drawPixels(canvas, out, at);
  }

  /// C 像素 → 画布像素的比例（frame 各向同性时两者相等）
  double get scaleX => frame.width / frame.extent.width;
  double get scaleY => frame.height / frame.extent.height;

  /// 层的像素范围
  TileRect get layerRect => TileRect(0, 0, frame.width, frame.height);

  /// C 里的偏移 → 画布像素
  Vec2 offsetToPixels(Vec2 o) => Vec2(o.x * scaleX, o.y * scaleY);

  /// 把段输入绑到 [u] 的 `uInput`，连同它在层里的矩形（`uInRect`）和层的范围（`uValidRect`）：shader 按层的
  /// 像素下标取样，与输入是层里的哪一块无关
  void bindInput(NamedUniforms u) {
    final r = inputRect;
    u.vec4('uInRect', r.left.toDouble(), r.top.toDouble(), r.width.toDouble(), r.height.toDouble());
    u.vec4('uValidRect', 0, 0, frame.width.toDouble(), frame.height.toDouble());
    u.sampler('uInput', input);
  }

  /// 这一笔的覆盖率：在层的像素网格上光栅化覆盖率矩形（[retouchCoverageRect]，再与 [clip] 相交）那一块
  /// （画布平移、点坐标不变，所以同一个像素与在别的矩形里光栅化逐位相同）。返回 (覆盖率图, 在层里的像素
  /// 矩形)；矩形为空时返回 null。图由调用方释放
  Future<(ui.Image, ui.Rect)?> coverage(Stroke s, {double halo = 0}) async {
    var r = retouchCoverageRect(s, frame, halo: halo);
    if (r != null && clip != null) r = r.intersect(clip!);
    if (r == null || r.isEmpty) return null;
    final img = await rasterizer.rasterize(frame, [s], region: r.toRect(), fold: fold, deferred: deferred);
    return (img, r.toRect());
  }
}
