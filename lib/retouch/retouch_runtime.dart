import 'dart:math' as math;
import 'dart:ui' as ui;

import '../core/document/document.dart';
import '../core/geometry/raster_frame.dart';
import '../core/geometry/vec.dart';
import '../core/registry/retouch_tools.dart';
import '../render/graph/shader_registry.dart';
import '../render/raster/stroke_rasterizer.dart';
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
}

/// 这一笔写到的区域（C 像素）：笔画外包 + 抗锯齿边。依赖分段的「目标」
///
/// 抗锯齿边在 LOD m 下是 2^(m−1) 个 C 像素；这里按 4 个 C 像素算（到 LOD 3 都精确，更粗的 LOD
/// 下相邻两笔的抗锯齿边可能有亚像素的重叠，影响可以忽略）
ui.Rect retouchTargetBounds(RetouchStroke s) =>
    (s.stroke.bounds ?? ui.Rect.zero).inflate(4);

/// 修复类工具在目标外读取的邻域宽度（C 像素）：边界差值从这一圈取
double healHalo(Stroke s) => 0.5 * s.radius + 4;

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

/// 修饰工具画一笔时能用的东西
final class RetouchPaintContext {
  final ShaderRegistry shaders;
  final StrokeRasterizer rasterizer;

  /// 段画布：像素 = [frame] 的像素（规范空间 C 的某个 LOD）。已经画了段输入
  final ui.Canvas canvas;

  /// 段输入（同一段里的笔画都读它，§3.1.8 依赖分段）
  final ui.Image input;
  final RasterFrame frame;

  /// 源图 [0, W]×[0, H] 在画布上的像素范围（仿制 / 修复的源落在外面时不取）
  final ui.Rect sourcePixels;

  /// H1：快照 [id] 在同一个 frame 上的 retouched 图（执行器渲染、持有）；不能渲染时为 null
  final Future<ui.Image?> Function(NodeId id) snapshot;

  /// 录制进画布的 draw 引用的图：段栅格化之后由执行器释放
  final List<ui.Image> keepAlive = [];

  RetouchPaintContext({
    required this.shaders,
    required this.rasterizer,
    required this.canvas,
    required this.input,
    required this.frame,
    required this.sourcePixels,
    required this.snapshot,
  });

  /// C 像素 → 画布像素的比例（frame 各向同性时两者相等）
  double get scaleX => frame.width / frame.extent.width;
  double get scaleY => frame.height / frame.extent.height;

  /// C 里的偏移 → 画布像素
  Vec2 offsetToPixels(Vec2 o) => Vec2(o.x * scaleX, o.y * scaleY);

  /// 这一笔的覆盖率：在画布上「笔画外包 ⊕ [halo] ⊕ 抗锯齿边」的整像素矩形里光栅化。
  /// 返回 (覆盖率图, 在画布上的像素矩形)；矩形与画布不相交时返回 null。图由调用方释放
  Future<(ui.Image, ui.Rect)?> coverage(Stroke s, {double halo = 0}) async {
    final b = s.bounds;
    if (b == null) return null;
    final c = b.inflate(halo);
    final x0 = math.max(0, frame.toPixelX(c.left).floor() - 2);
    final y0 = math.max(0, frame.toPixelY(c.top).floor() - 2);
    final x1 = math.min(frame.width, frame.toPixelX(c.right).ceil() + 2);
    final y1 = math.min(frame.height, frame.toPixelY(c.bottom).ceil() + 2);
    if (x1 <= x0 || y1 <= y0) return null;
    final sub = RasterFrame(
      ui.Rect.fromLTRB(
        frame.fromPixel(Vec2(x0.toDouble(), y0.toDouble())).x,
        frame.fromPixel(Vec2(x0.toDouble(), y0.toDouble())).y,
        frame.fromPixel(Vec2(x1.toDouble(), y1.toDouble())).x,
        frame.fromPixel(Vec2(x1.toDouble(), y1.toDouble())).y,
      ),
      x1 - x0,
      y1 - y0,
    );
    final img = await rasterizer.rasterize(sub, [s]);
    return (
      img,
      ui.Rect.fromLTRB(x0.toDouble(), y0.toDouble(), x1.toDouble(), y1.toDouble()),
    );
  }
}
