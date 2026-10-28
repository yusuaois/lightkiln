import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../../../core/geometry/geometry_chain.dart';
import '../../../core/geometry/vec.dart';
import '../../../core/geometry/view_transform.dart';
import '../../../utils/brush_preview_utils.dart';
import 'stamp_mark.dart';
import 'stamp_painter_utils.dart';

/// 源-目标型画笔的共享 Painter 基类，泛型参数 [T] 为 mark 类型
///
/// 封装三层离屏渲染、四种光标绘制、OOB 图章绘制及 [shouldRepaint]
/// 子类只需转发构造函数参数
abstract class BaseStampPainter<T extends StampMark> extends CustomPainter {
  final Offset? cloneSource;
  final double brushRadius;
  final double brushHardness;

  /// 当前画面缩放比例，由 overlay 基类在 [buildInteractionWrapper] 中统一注入
  double zoomScale = 1.0;
  final Size imageDisplaySize;

  /// marks 在镜头校正后、透视之前的空间（归一化），经透视、方向、裁剪画到屏幕
  final GeometryChain geometry;
  final Offset? cursorPos;
  final Offset? cursorSrc;
  final bool isSampling;
  final Offset? paintOffset;
  final bool isPainting;
  final ui.Image? sourceImage;
  final ui.Image? compositedImage;
  final int compositedCount;
  final List<T> strokeMarks;
  final List<T> committedMarks;

  static final _imagePaint = Paint()..filterQuality = FilterQuality.medium;

  BaseStampPainter({
    required this.cloneSource,
    required this.brushRadius,
    required this.brushHardness,
    this.zoomScale = 1.0,
    required this.imageDisplaySize,
    required this.geometry,
    required this.cursorPos,
    required this.cursorSrc,
    required this.isSampling,
    this.paintOffset,
    this.isPainting = false,
    this.sourceImage,
    this.compositedImage,
    this.compositedCount = 0,
    this.strokeMarks = const [],
    this.committedMarks = const [],
  });

  @override
  void paint(Canvas canvas, Size size) {
    final view = ChainView(geometry, imageDisplaySize, GeoSpace.lensCorrected);
    final hasComposited = compositedImage != null;
    final srcImg = sourceImage;

    final recorder = ui.PictureRecorder();
    final offscreen = Canvas(recorder);

    if (hasComposited && compositedImage != null) {
      final img = compositedImage!;
      final m = view.imageToDisplayMatrix(img.width, img.height);
      if (m != null) {
        offscreen.save();
        offscreen.transform(m.storage);
        offscreen.drawImage(img, Offset.zero, _imagePaint);
        offscreen.restore();
      }

      if (strokeMarks.isNotEmpty) {
        final start = compositedCount.clamp(0, strokeMarks.length);
        for (int i = start; i < strokeMarks.length; i++) {
          _drawStrokeMark(offscreen, view, img, strokeMarks[i]);
        }
      }
    } else if (srcImg != null) {
      final allPreview = <T>[...strokeMarks, ...committedMarks];
      for (final mark in allPreview) {
        _drawStrokeMark(offscreen, view, srcImg, mark);
      }
    }

    final didDraw =
        (hasComposited && compositedImage != null) || srcImg != null;
    if (didDraw) {
      final picture = recorder.endRecording();
      canvas.save();
      // clip 到显示区，避免裁剪框外内容（负/溢出坐标）重新显现
      canvas.clipRect(Offset.zero & size);
      canvas.drawPicture(picture);
      canvas.restore();
      picture.dispose();
    } else {
      recorder.endRecording().dispose();
    }

    if (cursorPos == null || cursorSrc == null) return;

    final r = view.spaceLengthToDisplay(brushRadius, cursorSrc!);

    final cursorBase = sourceImage;

    if (isSampling) {
      drawSamplingUI(canvas, cursorPos!, r, zoomScale);
    } else if (!isPainting && cloneSource != null && cursorBase != null) {
      final previewSrc = paintOffset != null
          ? Offset(
              cursorSrc!.dx + paintOffset!.dx,
              cursorSrc!.dy + paintOffset!.dy,
            )
          : cloneSource!;
      drawPreviewCursor(
        canvas: canvas,
        view: view,
        screenPos: cursorPos!,
        cursorMark: cursorSrc!,
        screenRadius: r,
        srcNorm: previewSrc,
        baseImage: cursorBase,
        brushRadius: brushRadius,
        brushHardness: brushHardness,
        imagePaint: _imagePaint,
        zoomScale: zoomScale,
      );
    } else {
      drawTargetCursor(canvas, cursorPos!, r, zoomScale);
    }
    if (!isSampling && isPainting && cloneSource != null) {
      final srcScreen = view.spaceNormToDisplay(
        paintOffset != null
            ? Offset(
                cursorSrc!.dx + paintOffset!.dx,
                cursorSrc!.dy + paintOffset!.dy,
              )
            : cloneSource!,
      );
      if (srcScreen != null) drawSourceCrosshair(canvas, srcScreen, zoomScale);
    }
  }

  /// 在 marks 空间里画一个图章：Canvas 先变换到「[img] 像素 → 显示」，
  /// 镜头校正后到屏幕之间的透视、方向、翻转、裁剪都由矩阵完成
  void _drawStrokeMark(Canvas canvas, ChainView view, ui.Image img, T mark) {
    final m = view.imageToDisplayMatrix(img.width, img.height);
    if (m == null) return;
    final frame = ChainView.imageFrame(img.width, img.height);
    final src = frame.toPixel(Vec2.fromOffset(mark.source));
    final dst = frame.toPixel(Vec2.fromOffset(mark.target));
    final pr = frame
        .lengthToPixels(mark.radius)
        .clamp(1.0, img.width / 2.0);

    canvas.save();
    canvas.transform(m.storage);
    canvas.translate(dst.x, dst.y);

    final rects = computeOOBRects(
      sxRaw: src.x,
      syRaw: src.y,
      pr: pr,
      imageW: img.width.toDouble(),
      imageH: img.height.toDouble(),
      screenCenterX: 0,
      screenCenterY: 0,
      screenR: pr,
    );
    if (rects == null) {
      canvas.restore();
      return;
    }

    drawSoftEdgeStamp(
      canvas: canvas,
      image: img,
      rects: rects,
      hardness: mark.hardness,
      screenRadius: pr,
      imagePaint: _imagePaint,
    );
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant BaseStampPainter<T> old) =>
      old.cloneSource != cloneSource ||
      old.brushRadius != brushRadius ||
      old.brushHardness != brushHardness ||
      old.zoomScale != zoomScale ||
      old.cursorPos != cursorPos ||
      old.cursorSrc != cursorSrc ||
      old.isSampling != isSampling ||
      old.isPainting != isPainting ||
      old.paintOffset != paintOffset ||
      old.sourceImage != sourceImage ||
      old.compositedImage != compositedImage ||
      old.compositedCount != compositedCount ||
      !listEquals(old.strokeMarks, strokeMarks) ||
      !listEquals(old.committedMarks, committedMarks) ||
      old.imageDisplaySize != imageDisplaySize ||
      old.geometry != geometry;
}
