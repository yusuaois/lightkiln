import 'dart:ui' as ui;

/// 渲染图中间纹理的格式（D9）：只在这里切换
///
/// `rgbaFloat32` 只有 `toImageSync` 接受，后端是否真的生成浮点纹理待 S5 验证，
/// 本次重构不切换
enum IntermediateFormat { rgba8 }

const kIntermediateFormat = IntermediateFormat.rgba8;

/// 把一个 pass 的 [picture] 栅格化成 [width]×[height] 的中间纹理
///
/// 节点分配渲染目标只能走这里，不自己选格式
Future<ui.Image> rasterizePass(ui.Picture picture, int width, int height) =>
    switch (kIntermediateFormat) {
      IntermediateFormat.rgba8 => picture.toImage(width, height),
    };
