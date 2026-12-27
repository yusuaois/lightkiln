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

/// Edge refinement: a guided filter on the brush coverage in canonical space, guided by the
/// luminance of the canonical layer.
///
/// It has three passes: coefficients on a coarse grid, their mean on the same grid, and the
/// application at full resolution. The headers of the three shaders define the algorithm, packing
/// and coordinates.

/// Cell size of the coarse grid in L0 pixels. On level m it is shifted right by m, at least 1.
const int kEdgeRefineCellL0 = 8;

/// Window radius in cells.
const int kEdgeRefineRadius = 2;

/// Lower limit of the tolerance. Smaller values render as this one.
const double kEdgeRefineMinTolerance = 0.02;

/// Block size in layer pixels in which a region is processed.
const int kEdgeRefineBlock = 512;

/// The coarse grid: cell size in layer pixels, a power of 2, and window radius in cells.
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

/// Returns the coarse grid for a canonical layer at pyramid level [level]. The only place that
/// decides the window.
EdgeRefineGrid edgeRefineGridFor(int level) =>
    EdgeRefineGrid(math.max(1, kEdgeRefineCellL0 >> level), kEdgeRefineRadius);

/// Refinement parameters of a component, converted to the values that the shaders use.
@immutable
final class EdgeRefineParams {
  /// ε = tolerance².
  final double eps;

  /// Upper bound of |a|: 1 / (4√ε).
  final double amax;

  /// Code of b: `bZero + round(b · bScale)`, both integers.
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

  /// Code of a: `2048 + round(a · aScale)`.
  double get aScale => f32Div(2047, amax);

  /// Steps of a and b per code.
  double get aStep => f32Div(amax, 2047);
  double get bStep => f32Div(1, bScale.toDouble());
}

/// What each of the three passes reads to refine the pixel rectangle [out] of the coverage layer.
/// Mirrors the shaders. [out] is on the canonical pixel grid and may extend outside the layer.
@immutable
final class EdgeRefinePlan {
  final TileRect out;

  /// Cells of the averaged coefficients that the application pass reads.
  final TileRect mean;

  /// Cells of the coefficients that the mean pass reads.
  final TileRect coeff;

  /// Pixel rectangle of the guide image, inside the layer.
  final TileRect guide;

  /// Number of cells of the layer.
  final int gridWidth, gridHeight;

  const EdgeRefinePlan._(this.out, this.mean, this.coeff, this.guide, this.gridWidth, this.gridHeight);

  factory EdgeRefinePlan(TileRect out, int layerWidth, int layerHeight, EdgeRefineGrid grid) {
    assert(!out.isEmpty && layerWidth > 0 && layerHeight > 0);
    final f = grid.cell, r = grid.radius;
    final gw = (layerWidth + f - 1) ~/ f, gh = (layerHeight + f - 1) ~/ f;
    // Center of pixel px in cell coordinates, rounded down (cell J has its center at J):
    // floor((2·px + 1 − f) / (2·f))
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

  /// Pixel rectangle that the coverage must have: [out] and the windows of the coefficients.
  TileRect get coverage => out.expandToInclude(guide);
}

/// Estimates the cost of the coefficient pass in ms, for the GPU pacer.
///
/// `GpuPacer.passCost` estimates by area, but these passes read far more texels per fragment. A
/// coefficient reads a whole window, and samples get more expensive with larger windows. The mean
/// reads (2r + 1)² cells per cell, the application 6 texels per pixel.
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

/// Draws the coefficients on the `coeff` cells of [plan].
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
  assert(guideRect.contains(plan.guide), 'guide image $guideRect does not contain ${plan.guide}');
  assert(coverageRect.contains(plan.coverage), 'coverage $coverageRect does not contain ${plan.coverage}');
  assert((2 * grid.radius + 1) * grid.cell <= 40, 'the window exceeds the loop limit of the shader: $grid');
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

/// Draws the averaged coefficients on the `mean` cells of [plan]. [coeff] holds the coefficients on
/// its `coeff` cells.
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

/// Draws the refined coverage on `out` of [plan]. [mean] holds the averaged coefficients on its
/// `mean` cells.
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

/// Returns the refined coverage on the pixel rectangle [out] of the coverage layer, as
/// premultiplied white of the size of [out]. The caller owns the image.
///
/// [guide] is the part [guideRect] of the canonical layer and must contain [EdgeRefinePlan.guide];
/// [coverage] is the part [coverageRect] of the coverage layer and must contain
/// [EdgeRefinePlan.coverage].
///
/// Works in blocks on the [kEdgeRefineBlock] grid and calls [checkpoint] between them. The result
/// depends neither on the blocks nor on how large the inputs are. [onPass] is called after each
/// pass, for tests that read intermediates.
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

/// Splits [out] into blocks on a grid of size [block] anchored at the origin. Does not split when
/// it is only slightly larger than a block.
List<TileRect> edgeRefineBlocks(TileRect out, int block) {
  if (out.width <= block * 5 ~/ 4 && out.height <= block * 5 ~/ 4) return [out];
  int down(int v) => v - v % block;
  return [
    for (var y = down(out.top); y < out.bottom; y += block)
      for (var x = down(out.left); x < out.right; x += block)
        TileRect(x, y, x + block, y + block).intersect(out),
  ];
}
