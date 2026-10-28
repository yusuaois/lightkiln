import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import '../../../core/geometry/vec.dart';
import '../../../core/geometry/view_transform.dart';
import '../../../utils/brush_preview_utils.dart';

/// 硬度阈值，≥此值时用 step 替代 smoothstep
const kHardEdgeThreshold = 0.999;

/// 取样光标：十字准星 + 采样点
/// 从底到顶：
/// 1. 白色圆环：内径 R/3，外径 R+1
/// 2. 黑色圆圈：半径 R（stroke）
/// 3. 小黑色圆圈：半径 R/3（stroke，与白色圆环内径重合）
/// 4. 黑色十字线
/// 5. 白色小圆点
void drawSamplingUI(
  Canvas canvas,
  Offset pos,
  double radius,
  double zoomScale,
) {
  final R = 9.0 / zoomScale;
  final r = 0.7 / zoomScale;
  final innerR = R / 3;
  final outerR = R + (1.0 / zoomScale);
  final ringCenterR = (innerR + outerR) / 2; // 白色圆环绘制半径

  // 1. 白色圆环（最底层）：内径 R/4，外径 R+R/4
  canvas.drawCircle(
    pos,
    ringCenterR,
    Paint()
      ..color = Colors.white.withValues(alpha: 0.7)
      ..style = PaintingStyle.stroke
      ..strokeWidth = outerR - innerR,
  );

  // 2. 黑色圆圈：半径 R
  canvas.drawCircle(
    pos,
    R,
    Paint()
      ..color = Colors.black
      ..style = PaintingStyle.stroke
      ..strokeWidth = 0.5 / zoomScale,
  );

  // 3. 小黑色圆圈：半径 R/4，位于白色圆环最内层上方
  canvas.drawCircle(
    pos,
    innerR,
    Paint()
      ..color = Colors.black
      ..style = PaintingStyle.stroke
      ..strokeWidth = 0.5 / zoomScale,
  );

  // 4. 黑色十字线
  final crossPaint = Paint()
    ..color = Colors.black.withValues(alpha: 0.9)
    ..style = PaintingStyle.stroke
    ..strokeWidth = 1.0 / zoomScale;
  canvas.drawLine(
    Offset(pos.dx - R, pos.dy),
    Offset(pos.dx + R, pos.dy),
    crossPaint,
  );
  canvas.drawLine(
    Offset(pos.dx, pos.dy - R),
    Offset(pos.dx, pos.dy + R),
    crossPaint,
  );

  // 5. 白色小圆点（中心）
  canvas.drawCircle(
    pos,
    r,
    Paint()
      ..color = Colors.white.withValues(alpha: 0.7)
      ..style = PaintingStyle.fill,
  );
}

/// 目标光标：白色圆环
void drawTargetCursor(
  Canvas canvas,
  Offset pos,
  double radius,
  double zoomScale,
) {
  canvas.drawCircle(
    pos,
    radius / zoomScale,
    Paint()
      ..color = Colors.white.withValues(alpha: 0.7)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.5 / zoomScale,
  );
}

/// 源点十字线指示器
void drawSourceCrosshair(Canvas canvas, Offset pos, double zoomScale) {
  final size = 9.0 / zoomScale;
  final gap = 2.0 / zoomScale;
  final p = Paint()
    ..color = Colors.white.withValues(alpha: 0.9)
    ..style = PaintingStyle.stroke
    ..strokeWidth = 1.5 / zoomScale;
  canvas.drawLine(
    Offset(pos.dx - size, pos.dy),
    Offset(pos.dx - gap, pos.dy),
    p,
  );
  canvas.drawLine(
    Offset(pos.dx + gap, pos.dy),
    Offset(pos.dx + size, pos.dy),
    p,
  );
  canvas.drawLine(
    Offset(pos.dx, pos.dy - size),
    Offset(pos.dx, pos.dy - gap),
    p,
  );
  canvas.drawLine(
    Offset(pos.dx, pos.dy + gap),
    Offset(pos.dx, pos.dy + size),
    p,
  );
}

/// 预览光标：在屏幕位置显示克隆源图像预览，OOB 区域裁剪，外圈白色边框
///
/// 预览在 marks 空间里画（与已提交图章同一个矩阵），[cursorMark] 是光标在 marks
/// 空间的归一化位置；源区域半径 [brushRadius]，目标圆半径 [brushRadius] / [zoomScale]
void drawPreviewCursor({
  required Canvas canvas,
  required ChainView view,
  required Offset screenPos,
  required Offset cursorMark,
  required double screenRadius,
  required Offset srcNorm,
  required ui.Image baseImage,
  required double brushRadius,
  required double brushHardness,
  required Paint imagePaint,
  required double zoomScale,
}) {
  final m = view.imageToDisplayMatrix(baseImage.width, baseImage.height);
  final frame = ChainView.imageFrame(baseImage.width, baseImage.height);
  final src = frame.toPixel(Vec2.fromOffset(srcNorm));
  final dst = frame.toPixel(Vec2.fromOffset(cursorMark));
  final pr = frame
      .lengthToPixels(brushRadius)
      .clamp(1.0, baseImage.width / 2.0);

  final rects = m == null
      ? null
      : computeOOBRects(
          sxRaw: src.x,
          syRaw: src.y,
          pr: pr,
          imageW: baseImage.width.toDouble(),
          imageH: baseImage.height.toDouble(),
          screenCenterX: 0,
          screenCenterY: 0,
          screenR: pr / zoomScale,
        );
  if (rects == null) {
    drawTargetCursor(canvas, screenPos, screenRadius, zoomScale);
    return;
  }

  canvas.save();
  canvas.transform(m!.storage);
  canvas.translate(dst.x, dst.y);
  drawSoftEdgeStamp(
    canvas: canvas,
    image: baseImage,
    rects: rects,
    hardness: brushHardness,
    screenRadius: pr / zoomScale,
    imagePaint: imagePaint,
  );
  canvas.restore();

  canvas.drawCircle(
    screenPos,
    screenRadius / zoomScale,
    Paint()
      ..color = Colors.white.withValues(alpha: 0.8)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.5 / zoomScale,
  );
}
