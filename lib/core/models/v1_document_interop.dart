import '../document/document.dart';
import '../geometry/geometry_chain.dart';
import 'adjustment_params.dart';
import 'crop_params.dart';

/// v1 参数类型与文档 v2 之间的互通（5c）。
///
/// app 的状态是 [EditDocument]；还在产出 v1 形状全局参数的地方（.xmp 预设、XMP 导入、
/// AI 调色建议、同步设置的分组合并）经这里读写文档的全局部分。只涉及全局参数：
/// develop、几何（裁剪 / 方向 / 镜头 / 透视）、超分。局部调整、修饰层不经过这里
/// （v1 局部调整换到 C 见 `persistence/migrations/v1_locals.dart`）
extension AdjustmentParamsDevelop on AdjustmentParams {
  /// v1 的全局调色字段（`lutIntensity` 即 v2 的 `lutIntensityA`）
  DevelopParams toDevelop({DevelopParams base = DevelopParams.neutral}) =>
      base.copyWith(
        exposure: exposure,
        temperature: temperature,
        tint: tint,
        contrast: contrast,
        highlights: highlights,
        shadows: shadows,
        whites: whites,
        blacks: blacks,
        saturation: saturation,
        vibrance: vibrance,
        sharpenAmount: sharpenAmount,
        sharpenRadius: sharpenRadius,
        sharpenMasking: sharpenMasking,
        denoiseLuma: denoiseLuma,
        denoiseColor: denoiseColor,
        lutNameA: lutNameA,
        lutIntensityA: lutIntensity,
        lutNameB: lutNameB,
        lutIntensityB: lutIntensityB,
        curves: curves,
        hsl: hsl,
        grain: grain,
      );
}

extension DocumentGeometryCrop on DocumentGeometry {
  /// 方向 + 裁剪框（裁剪编辑 UI 沿用 v1 的 [CropParams]）
  CropParams get cropParams => CropParams(
    x: crop.x,
    y: crop.y,
    width: crop.width,
    height: crop.height,
    orientation: orient.quarterTurns,
    straighten: orient.straighten,
    flipH: orient.flipH,
    flipV: orient.flipV,
  );

  DocumentGeometry withCropParams(CropParams c) => copyWith(
    orient: OrientGeometry(
      quarterTurns: c.orientation,
      straighten: c.straighten,
      flipH: c.flipH,
      flipV: c.flipV,
    ),
    crop: CropBox(x: c.x, y: c.y, width: c.width, height: c.height),
  );
}

extension EditDocumentV1Global on EditDocument {
  /// 全局参数的 v1 视图：develop + 几何 + 超分。**没有**局部调整和画笔 marks
  AdjustmentParams get v1Global {
    final d = develop;
    return AdjustmentParams(
      exposure: d.exposure,
      temperature: d.temperature,
      tint: d.tint,
      contrast: d.contrast,
      highlights: d.highlights,
      shadows: d.shadows,
      whites: d.whites,
      blacks: d.blacks,
      saturation: d.saturation,
      vibrance: d.vibrance,
      sharpenAmount: d.sharpenAmount,
      sharpenRadius: d.sharpenRadius,
      sharpenMasking: d.sharpenMasking,
      denoiseLuma: d.denoiseLuma,
      denoiseColor: d.denoiseColor,
      lutNameA: d.lutNameA,
      lutIntensity: d.lutIntensityA,
      lutNameB: d.lutNameB,
      lutIntensityB: d.lutIntensityB,
      curves: d.curves,
      hsl: d.hsl,
      grain: d.grain,
      crop: geometry.cropParams,
      lensCorrection: geometry.lens,
      perspective: geometry.perspective,
      srEnabled: output.srEnabled,
      srScale: output.srScale,
    );
  }

  /// 把 v1 视图里的全局参数写回文档（局部调整、修饰层、快照不动；读不懂的键保留）。
  /// [g] 里的 `locals` / `brushMarks` 被忽略
  EditDocument withV1Global(AdjustmentParams g) {
    final next = copyWith(
      develop: g.toDevelop(base: develop),
      geometry: geometry
          .withCropParams(g.crop)
          .copyWith(lens: g.lensCorrection, perspective: g.perspective),
      output: output.copyWith(srEnabled: g.srEnabled, srScale: g.srScale),
    );
    return next == this ? this : next;
  }
}
