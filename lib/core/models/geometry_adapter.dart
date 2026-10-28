import '../geometry/geometry_chain.dart';
import '../geometry/vec.dart';
import 'adjustment_params.dart';
import 'crop_params.dart';
import 'lens_correction_params.dart';
import 'perspective_params.dart';

/// 现有参数模型 → [GeometryParams]。几何模块不依赖 models，转换只放在这里
///
/// 阶段 5a 的 `EditDocument.geometry` 取代这些适配器

extension CropParamsGeometry on CropParams {
  OrientGeometry get orientGeometry => OrientGeometry(
    quarterTurns: orientation,
    straighten: straighten,
    flipH: flipH,
    flipV: flipV,
  );

  CropBox get cropBox => CropBox(x: x, y: y, width: width, height: height);

  /// 只有方向和裁剪框（不含镜头、透视）的几何参数
  GeometryParams get geometry =>
      GeometryParams(orient: orientGeometry, crop: cropBox);
}

extension PerspectiveParamsGeometry on PerspectiveParams {
  PerspectiveGeometry get geometry => isIdentity
      ? PerspectiveGeometry.none
      : PerspectiveGeometry([for (final q in sourceQuad) Vec2(q.x, q.y)]);
}

extension LensCorrectionParamsGeometry on LensCorrectionParams {
  /// 与 `FullPipelineRenderer` 给 `lens_correct.frag` 的 uniform 一致：
  /// 畸变关闭时系数为 0（色差 / 暗角不改变 G 通道的几何）
  LensGeometry get geometry => distortionEnabled
      ? LensGeometry(
          k1: distortionK1,
          k2: distortionK2,
          k3: distortionK3,
          k4: distortionK4,
          k5: distortionK5,
          centerX: opticalCenterX,
          centerY: opticalCenterY,
        )
      : LensGeometry.none;
}

extension AdjustmentParamsGeometry on AdjustmentParams {
  GeometryParams get geometry => GeometryParams(
    lens: lensCorrection.geometry,
    perspective: perspective.geometry,
    orient: crop.orientGeometry,
    crop: crop.cropBox,
  );

  /// 在 [width]×[height] 的 C 网格上构建几何链
  ///
  /// 旧管线在渲染分辨率上做几何，「真实渲染器」的链要用渲染尺寸构建
  GeometryChain geometryChain(int width, int height) =>
      GeometryChain.of(SourceInfo(width, height), geometry);
}
