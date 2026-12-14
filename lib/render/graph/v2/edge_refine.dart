import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';

import '../../../core/document/mask_component.dart';
import '../../float32.dart';
import '../../tiles/region_assembler.dart';
import '../../tiles/tile_id.dart';
import '../intermediate_format.dart';
import '../shader_registry.dart';
import 'named_uniforms.dart';

/// 边缘感知（`EdgeRefine`）：画笔组件在规范空间的覆盖率按规范层的亮度做导向滤波，三个 pass——
/// 系数（粗网格）→ 系数的平均（粗网格）→ 应用（全分辨率）。算法、打包和坐标约定见三个 shader 的文件头。

/// 粗网格的格在 L0 上的边长（像素）；第 m 层上是它右移 m 位，不小于 1
const int kEdgeRefineCellL0 = 8;

/// 窗口半径（格）
const int kEdgeRefineRadius = 2;

/// 容差的下限：更小的值按它渲染
const double kEdgeRefineMinTolerance = 0.02;

/// 一块区域按这么大的网格分块跑（层的像素）
const int kEdgeRefineBlock = 512;

/// 粗网格：格的边长（层的像素，2 的幂）和窗口半径（格）
@immutable
final class EdgeRefineGrid {
  final int cell;
  final int radius;
  const EdgeRefineGrid(this.cell, this.radius);

  @override
  bool operator ==(Object other) => other is EdgeRefineGrid && other.cell == cell && other.radius == radius;

  @override
  int get hashCode => Object.hash(cell, radius);

  @override
  String toString() => 'EdgeRefineGrid(f = $cell, r = $radius)';
}

/// 规范层是源图金字塔第 [level] 层时的粗网格。窗口的规则只在这里
EdgeRefineGrid edgeRefineGridFor(int level) =>
    EdgeRefineGrid(math.max(1, kEdgeRefineCellL0 >> level), kEdgeRefineRadius);

/// 一个组件的精修参数换成 shader 用的量
@immutable
final class EdgeRefineParams {
  /// ε = 容差²
  final double eps;

  /// |a| 的上界 1 / (4√ε)
  final double amax;

  /// b 的码：`bZero + round(b · bScale)`，都是整数
  final int bScale;
  final int bZero;

  /// 0..1
  final double strength;

  const EdgeRefineParams._(this.eps, this.amax, this.bScale, this.bZero, this.strength);

  factory EdgeRefineParams.of(EdgeRefine refine) {
    final tol = refine.tolerance.isFinite ? refine.tolerance.clamp(kEdgeRefineMinTolerance, 1.0).toDouble() : 1.0;
    final amax = 0.25 / tol;
    final s = (4095 / (1 + 2 * amax)).floor();
    final strength = refine.edgeStrength.isFinite ? refine.edgeStrength.clamp(0.0, 1.0).toDouble() : 0.0;
    return EdgeRefineParams._(tol * tol, amax, s, (amax * s).round(), strength);
  }

  /// a 的码：`2048 + round(a · aScale)`
  double get aScale => f32Div(2047, amax);

  /// 每个码的 a、每个码的 b
  double get aStep => f32Div(amax, 2047);
  double get bStep => f32Div(1, bScale.toDouble());
}

/// 精修覆盖率层的像素矩形 [out] 时三个 pass 各读什么（shader 的镜像）。[out] 在规范层的像素网格上，可以伸到层外
@immutable
final class EdgeRefinePlan {
  final TileRect out;

  /// 应用读的平均后的格
  final TileRect mean;

  /// 平均读的系数的格
  final TileRect coeff;

  /// 导向图的像素矩形（层内）
  final TileRect guide;

  /// 层的格数
  final int gridWidth, gridHeight;

  const EdgeRefinePlan._(this.out, this.mean, this.coeff, this.guide, this.gridWidth, this.gridHeight);

  factory EdgeRefinePlan(TileRect out, int layerWidth, int layerHeight, EdgeRefineGrid grid) {
    assert(!out.isEmpty && layerWidth > 0 && layerHeight > 0);
    final f = grid.cell, r = grid.radius;
    final gw = (layerWidth + f - 1) ~/ f, gh = (layerHeight + f - 1) ~/ f;
    // 像素 px 的中心在格坐标里向下取整（格 J 的中心是 J）：floor((2·px + 1 − f) / (2·f))
    int j0(int px) {
      final a = 2 * px + 1 - f;
      return (a - a % (2 * f)) ~/ (2 * f);
    }

    final cx0 = j0(out.left).clamp(0, gw - 1), cx1 = (j0(out.right - 1) + 1).clamp(0, gw - 1) + 1;
    final cy0 = j0(out.top).clamp(0, gh - 1), cy1 = (j0(out.bottom - 1) + 1).clamp(0, gh - 1) + 1;
    final bx0 = math.max(0, cx0 - r), bx1 = math.min(gw, cx1 + r);
    final by0 = math.max(0, cy0 - r), by1 = math.min(gh, cy1 + r);
    return EdgeRefinePlan._(
      out,
      TileRect(cx0, cy0, cx1, cy1),
      TileRect(bx0, by0, bx1, by1),
      TileRect(
        math.max(0, f * (bx0 - r)),
        math.max(0, f * (by0 - r)),
        math.min(layerWidth, f * (bx1 + r)),
        math.min(layerHeight, f * (by1 + r)),
      ),
      gw,
      gh,
    );
  }

  /// 覆盖率要有的像素矩形：[out] 和系数的窗口
  TileRect get coverage => out.expandToInclude(guide);
}

/// 三个 pass 的成本（毫秒，按帧限量记账用；`GpuPacer.passCost` 按面积估，这里的 pass 每个片元读的纹素多得多）。
/// 系数那一步每格读一个窗口，窗口越大每次取样越贵；平均每格读 (2r + 1)² 格；应用每个像素读 6 个纹素
double _coeffCost(TileRect cells, EdgeRefineGrid g) {
  final win = (2 * g.radius + 1) * g.cell;
  return 0.3 + cells.area * win * win * (0.15 + 0.16 * g.cell) * 1e-6;
}

double _meanCost(TileRect cells, EdgeRefineGrid g) {
  final n = 2 * g.radius + 1;
  return 0.3 + cells.area * n * n * 0.4e-6;
}

double _applyCost(TileRect out) => 0.3 + out.area * 12e-6;

Future<ui.Image> _pass(NamedUniforms u, TileRect rect, double cost) {
  final recorder = ui.PictureRecorder();
  ui.Canvas(recorder)
    ..translate(-rect.left.toDouble(), -rect.top.toDouble())
    ..drawRect(rect.toRect(), ui.Paint()..shader = u.shader);
  final pic = recorder.endRecording();
  u.dispose();
  return rasterizePass(pic, rect.width, rect.height, cost: cost).whenComplete(pic.dispose);
}

void _rect(NamedUniforms u, String name, TileRect r) =>
    u.vec4(name, r.left.toDouble(), r.top.toDouble(), r.width.toDouble(), r.height.toDouble());

/// 系数：粗网格的 [plan] 的 `coeff` 那一块
Future<ui.Image> edgeRefineCoeffPass({
  required ShaderRegistry shaders,
  required EdgeRefinePlan plan,
  required EdgeRefineGrid grid,
  required EdgeRefineParams params,
  required int layerWidth,
  required int layerHeight,
  required ui.Image guide,
  required TileRect guideRect,
  required ui.Image coverage,
  required TileRect coverageRect,
}) {
  assert(guide.width == guideRect.width && guide.height == guideRect.height);
  assert(coverage.width == coverageRect.width && coverage.height == coverageRect.height);
  assert(guideRect.contains(plan.guide), '导向图 $guideRect 没有包住 ${plan.guide}');
  assert(coverageRect.contains(plan.coverage), '覆盖率 $coverageRect 没有包住 ${plan.coverage}');
  assert((2 * grid.radius + 1) * grid.cell <= 40, '窗口超过 shader 的循环上限：$grid');
  final u = NamedUniforms.of(shaders, ShaderId.edgeRefineCoeff);
  _rect(u, 'uGuideRect', guideRect);
  _rect(u, 'uCovRect', coverageRect);
  u.vec4('uLayer', layerWidth.toDouble(), layerHeight.toDouble(), grid.cell.toDouble(), grid.radius.toDouble());
  u.vec4('uParam', params.eps, params.aScale, params.bScale.toDouble(), params.bZero.toDouble());
  u.sampler('uGuide', guide);
  u.sampler('uCov', coverage);
  u.debugExpectAll(shaderUniformNames[ShaderId.edgeRefineCoeff]!);
  return _pass(u, plan.coeff, _coeffCost(plan.coeff, grid));
}

/// 系数的平均：粗网格的 [plan] 的 `mean` 那一块。[coeff] 是 `coeff` 那一块的系数
Future<ui.Image> edgeRefineMeanPass({
  required ShaderRegistry shaders,
  required EdgeRefinePlan plan,
  required EdgeRefineGrid grid,
  required ui.Image coeff,
}) {
  assert(coeff.width == plan.coeff.width && coeff.height == plan.coeff.height);
  assert(grid.radius <= 4);
  final u = NamedUniforms.of(shaders, ShaderId.edgeRefineMean);
  _rect(u, 'uCoeffRect', plan.coeff);
  u.vec4('uGrid', plan.gridWidth.toDouble(), plan.gridHeight.toDouble(), grid.radius.toDouble(), 0);
  u.sampler('uCoeff', coeff);
  u.debugExpectAll(shaderUniformNames[ShaderId.edgeRefineMean]!);
  return _pass(u, plan.mean, _meanCost(plan.mean, grid));
}

/// 应用：[plan] 的 `out` 上精修后的覆盖率。[mean] 是 `mean` 那一块平均后的系数
Future<ui.Image> edgeRefineApplyPass({
  required ShaderRegistry shaders,
  required EdgeRefinePlan plan,
  required EdgeRefineGrid grid,
  required EdgeRefineParams params,
  required int layerWidth,
  required int layerHeight,
  required ui.Image guide,
  required TileRect guideRect,
  required ui.Image coverage,
  required TileRect coverageRect,
  required ui.Image mean,
}) {
  assert(mean.width == plan.mean.width && mean.height == plan.mean.height);
  final u = NamedUniforms.of(shaders, ShaderId.edgeRefineApply);
  _rect(u, 'uGuideRect', guideRect);
  _rect(u, 'uCovRect', coverageRect);
  _rect(u, 'uCoeffRect', plan.mean);
  u.vec4('uGrid', plan.gridWidth.toDouble(), plan.gridHeight.toDouble(), f32Div(1, grid.cell.toDouble()), 0);
  u.vec4('uLayer', layerWidth.toDouble(), layerHeight.toDouble(), 0, 0);
  u.vec4('uDecode', params.aStep, params.bStep, params.bZero.toDouble(), params.strength);
  u.sampler('uGuide', guide);
  u.sampler('uCov', coverage);
  u.sampler('uCoeff', mean);
  u.debugExpectAll(shaderUniformNames[ShaderId.edgeRefineApply]!);
  return _pass(u, plan.out, _applyCost(plan.out));
}

/// 覆盖率层的像素矩形 [out] 上精修后的覆盖率（预乘白色，[out] 那么大；归调用方）。
///
/// [guide]：规范层里 [guideRect] 那一块（包住 [EdgeRefinePlan.guide]）；[coverage]：覆盖率层里 [coverageRect] 那一块
/// （包住 [EdgeRefinePlan.coverage]）。按 [kEdgeRefineBlock] 的网格分块跑，块之间调 [checkpoint]；每个像素的结果与
/// 分不分块、给的输入是哪一块无关。[onPass]：每跑一个 pass 报一次（测试取中间结果）
Future<ui.Image> runEdgeRefine({
  required ShaderRegistry shaders,
  required TileRect out,
  required EdgeRefineGrid grid,
  required EdgeRefineParams params,
  required int layerWidth,
  required int layerHeight,
  required ui.Image guide,
  required TileRect guideRect,
  required ui.Image coverage,
  required TileRect coverageRect,
  Future<void> Function()? checkpoint,
  int block = kEdgeRefineBlock,
  void Function(String pass, EdgeRefinePlan plan, ui.Image image)? onPass,
}) async {
  Future<ui.Image> one(TileRect rect) async {
    final plan = EdgeRefinePlan(rect, layerWidth, layerHeight, grid);
    final coeff = await edgeRefineCoeffPass(
      shaders: shaders,
      plan: plan,
      grid: grid,
      params: params,
      layerWidth: layerWidth,
      layerHeight: layerHeight,
      guide: guide,
      guideRect: guideRect,
      coverage: coverage,
      coverageRect: coverageRect,
    );
    ui.Image? mean;
    try {
      onPass?.call('coeff', plan, coeff);
      mean = await edgeRefineMeanPass(shaders: shaders, plan: plan, grid: grid, coeff: coeff);
      onPass?.call('mean', plan, mean);
      final res = await edgeRefineApplyPass(
        shaders: shaders,
        plan: plan,
        grid: grid,
        params: params,
        layerWidth: layerWidth,
        layerHeight: layerHeight,
        guide: guide,
        guideRect: guideRect,
        coverage: coverage,
        coverageRect: coverageRect,
        mean: mean,
      );
      onPass?.call('apply', plan, res);
      return res;
    } finally {
      coeff.dispose();
      mean?.dispose();
    }
  }

  final blocks = edgeRefineBlocks(out, block);
  if (blocks.length == 1) return one(out);
  final parts = <(ui.Image, TileRect)>[];
  try {
    for (final b in blocks) {
      if (checkpoint != null) await checkpoint();
      parts.add((await one(b), b));
    }
    return await assembleRegion(out, parts);
  } finally {
    for (final p in parts) {
      p.$1.dispose();
    }
  }
}

/// [out] 按 [block] 的网格（锚在原点）分成的块；不比一块大多少时不分
List<TileRect> edgeRefineBlocks(TileRect out, int block) {
  if (out.width <= block * 5 ~/ 4 && out.height <= block * 5 ~/ 4) return [out];
  int down(int v) => v - v % block;
  return [
    for (var y = down(out.top); y < out.bottom; y += block)
      for (var x = down(out.left); x < out.right; x += block)
        TileRect(x, y, x + block, y + block).intersect(out),
  ];
}
