import 'dart:ui' as ui;

import '../core/geometry/geometry_chain.dart';
import '../core/models/crop_params.dart';
import '../core/models/geometry_adapter.dart';
import 'graph/intermediate_format.dart';

/// 裁剪后的输出尺寸（取自 [GeometryChain.outputSize]，取整规则只在 CropStage 定义一次）
///
/// 尺寸仅由 width/height × orientation 轴交换后尺寸决定，与 x/y/straighten/flip 无关
ui.Size cropOutputSize(CropParams crop, int srcW, int srcH) =>
    GeometryChain.of(SourceInfo(srcW, srcH), crop.geometry)
        .sizeOf(GeoSpace.output);

/// 应用 crop 变换（orientation + flip + straighten + 裁剪框）
/// 返回新 ui.Image 用于 export / histogram 等
///
/// Canvas 矩阵由 [GeometryChain] 的 O、K 两段生成，一次绘制完成：
/// 裁剪框只做平移（以前先画到 oriented 尺寸、再把非整数宽的裁剪框拉伸到取整后的尺寸，
/// 多出一个 ≈0.9996 的缩放和一次最近邻重采样）
Future<ui.Image> applyCropTransform(ui.Image src, CropParams crop) async {
  if (crop.isIdentity) return src.clone();

  final chain = GeometryChain.of(
    SourceInfo(src.width, src.height),
    crop.geometry,
  );
  final matrix = chain.canvasMatrix(
    from: GeoSpace.perspectiveCorrected,
    to: GeoSpace.output,
  )!;
  final out = chain.outputSize;

  final pr = ui.PictureRecorder();
  final canvas = ui.Canvas(pr);
  canvas.transform(matrix.storage);
  canvas.drawImage(
    src,
    ui.Offset.zero,
    ui.Paint()..filterQuality = ui.FilterQuality.high,
  );
  final picture = pr.endRecording();
  try {
    return await rasterizePass(picture, out.width, out.height);
  } finally {
    picture.dispose();
  }
}
