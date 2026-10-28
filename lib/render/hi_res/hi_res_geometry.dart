import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import '../../core/geometry/view_transform.dart';

/// 分段渲染超清的几何计算（纯函数，无 GPU 依赖，可单测）
///
/// 坐标系约定（与 `docs/rendering/RENDERING_RULES.md` 一致）：
/// - 主预览显示的底图 `_rendered` 是「裁剪后输出图」（crop 已在管线内完成）
/// - `displaySize` 是裁剪后输出图按 BoxFit.contain 缩放到屏幕的显示尺寸
/// - `viewportTransform` 是 InteractiveViewer 的 child→viewport 变换矩阵
///   （即 `viewportTransformProvider` 的值，与 `_ColorReadout` 用法对称）

/// 视口可见区域 → 全尺寸裁剪后输出图的源矩形 + displaySize 坐标的目标矩形
///
/// 返回 null 表示当前无可见区域（如空交集）：
/// - [src]：全尺寸裁剪后输出图（`fullOutSize`）中需要切出的源矩形
/// - [dst]：displaySize 坐标中瓦片应放置的矩形
///
/// 换算由 [ViewTransform.visibleRegion] 完成（与取色读数的 `outputToScreen` 同一套）
({Rect src, Rect dst})? computeTileRects({
  required Matrix4 viewportTransform,
  required Size viewportSize,
  required Size displaySize,
  required Size fullOutSize,
}) {
  final r = ViewTransform(
    outputSize: fullOutSize,
    displaySize: displaySize,
    viewerMatrix: viewportTransform,
    viewportSize: viewportSize,
  ).visibleRegion();
  return r == null ? null : (src: r.output, dst: r.display);
}

/// 从全尺寸裁剪后输出图切出 [src] 区域，缩放到 [w]×[h]
Future<ui.Image> extractTile(
  ui.Image fullCropped,
  Rect src,
  int w,
  int h,
) async {
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  canvas.drawImageRect(
    fullCropped,
    src,
    Rect.fromLTWH(0, 0, w.toDouble(), h.toDouble()),
    Paint()..filterQuality = FilterQuality.medium,
  );
  final picture = recorder.endRecording();
  final image = await picture.toImage(w, h);
  picture.dispose();
  return image;
}
