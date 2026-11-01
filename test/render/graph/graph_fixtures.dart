// 渲染图测试共用的文档和源图：每种节点至少出现在一份文档里
import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;
import 'dart:ui' show Offset;

import 'package:e4pix/brushes/clone_stamp/clone_stamp_model.dart';
import 'package:e4pix/brushes/dodge_burn/dodge_burn_model.dart';
import 'package:e4pix/core/models/adjustment_params.dart';
import 'package:e4pix/core/models/crop_params.dart';
import 'package:e4pix/core/models/lens_correction_params.dart';
import 'package:e4pix/core/models/local_adjustment.dart';
import 'package:e4pix/core/models/local_params.dart';
import 'package:e4pix/core/models/mask_shape.dart';
import 'package:e4pix/core/models/perspective_params.dart';
import 'package:e4pix/core/models/rgb_curves.dart';

const int kSrcW = 192, kSrcH = 128;

/// 渐变 + 确定性噪声 + 一个亮块：降噪、锐化、仿制都会改变像素
Future<ui.Image> makeSource({int w = kSrcW, int h = kSrcH}) {
  final px = Uint8List(w * h * 4);
  var seed = 7;
  int noise() {
    seed = (seed * 1103515245 + 12345) & 0x7fffffff;
    return (seed >> 16) % 25 - 12;
  }

  for (var y = 0; y < h; y++) {
    for (var x = 0; x < w; x++) {
      final o = (y * w + x) * 4;
      final bright = (x - w * 0.3).abs() < w * 0.08 && (y - h * 0.3).abs() < h * 0.1;
      final base = bright ? 220 : 40 + x * 150 ~/ w;
      px[o] = (base + noise()).clamp(0, 255);
      px[o + 1] = (base + y * 60 ~/ h + noise()).clamp(0, 255);
      px[o + 2] = (255 - base + noise()).clamp(0, 255);
      px[o + 3] = 255;
    }
  }
  final c = Completer<ui.Image>();
  ui.decodeImageFromPixels(px, w, h, ui.PixelFormat.rgba8888, c.complete);
  return c.future;
}

final _t0 = DateTime(2026, 10, 28, 12);

/// 左半边全选的 SAM 栅格
BrushMask _halfRaster() {
  const bw = 64, bh = 40;
  final base = Uint8List(bw * bh);
  for (var y = 0; y < bh; y++) {
    for (var x = 0; x < bw ~/ 2; x++) {
      base[y * bw + x] = 255;
    }
  }
  return BrushMask(
    baseRaster: base,
    baseW: bw,
    baseH: bh,
    baseExtent: const [0, 0, kSrcW, kSrcH],
    baseGuideSpace: RasterGuideSpace.source,
  );
}

LocalAdjustment _local(String id, MaskShape mask) => LocalAdjustment(
  id: id,
  name: id,
  mask: mask,
  params: const LocalParams(exposure: 0.8, saturation: 20),
);

/// 每种节点都至少出现一次；「everything」所有节点同时出现
Map<String, AdjustmentParams> graphDocuments() {
  final clone = SpotMark(
    source: const Offset(0.3, 0.3),
    target: const Offset(0.7, 0.6),
    radius: 0.06,
    createdAt: _t0,
  );
  final dodge = DodgeBurnMark(
    target: const Offset(0.5, 0.5),
    radius: 0.08,
    exposure: 0.8,
    createdAt: _t0.add(const Duration(seconds: 1)),
  );
  const lens = LensCorrectionParams(
    distortionEnabled: true,
    distortionK1: -0.08,
    vignettingEnabled: true,
    vignettingK1: 0.3,
  );
  const persp = PerspectiveParams(
    topLeftX: 0.04,
    topRightX: -0.04,
  );
  const crop = CropParams(
    x: 0.1,
    y: 0.05,
    width: 0.8,
    height: 0.85,
    orientation: 1,
    straighten: 3,
  );
  final locals = [
    _local(
      'linear',
      const LinearGradientMask(startX: 0.2, startY: 0.1, endX: 0.8, endY: 0.9),
    ),
    _local('radial', RadialGradientMask.defaultCircle),
    _local('sam', _halfRaster()),
  ];
  const develop = AdjustmentParams(
    exposure: 0.4,
    contrast: 20,
    saturation: 15,
    curves: RgbCurves.identity,
  );
  return {
    'neutral': AdjustmentParams.neutral,
    'develop': develop,
    'denoise': const AdjustmentParams(denoiseLuma: 60, denoiseColor: 60),
    'lens': const AdjustmentParams(lensCorrection: lens),
    'brushes.single': AdjustmentParams(brushMarks: {'spot_removal': [clone]}),
    'brushes.multi': AdjustmentParams(
      brushMarks: {
        'spot_removal': [clone],
        'dodge_burn': [dodge],
      },
    ),
    'perspective': const AdjustmentParams(perspective: persp),
    'crop': const AdjustmentParams(crop: crop),
    'locals': AdjustmentParams(locals: locals),
    'sharpen': const AdjustmentParams(sharpenAmount: 60, sharpenRadius: 1.2),
    'everything': develop.copyWith(
      denoiseLuma: 40,
      denoiseColor: 40,
      lensCorrection: lens,
      perspective: persp,
      crop: crop,
      locals: locals,
      sharpenAmount: 50,
      brushMarks: {
        'spot_removal': [clone],
        'dodge_burn': [dodge],
      },
    ),
  };
}
