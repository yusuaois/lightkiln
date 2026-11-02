import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

/// 金字塔最小层级边长，逐级 ½ 降采样直到最小边 ≤ 该值
const double kHiResPyramidMinEdge = 256.0;

/// 层级质量系数：所选层级分辨率 ≥ 屏幕物理像素 × 该系数，=1.0 为无上采样阈值
const double kHiResPyramidOversample = 1.0;

/// 超清最细渲染到哪一层（0 = 全尺寸 L0）。
///
/// **临时措施（S8 B6），阶段 6 删除。** Android 上最细到 L1（½ 边长、¼ 像素），不渲染 L0：
/// 现在的超清是整层渲染，L0 是全尺寸（24MP 起），每个画笔批次一整张中间图，PLK110 上
/// 100 条局部画笔 + 100 笔仿制的文档放大到 1:1 时进程被系统以低内存杀掉。代价是 Android
/// 上放大超过 50%（一个屏幕物理像素对应原图不到 2 个像素）以后不再变清晰，100% 时显示的
/// 是 L1 放大一倍。阶段 6 的逐 tile 渲染只渲染可见区域，解决根因后删除这个函数和它在
/// [selectPyramidLevel] 里的使用
int get hiResFinestLevel =>
    defaultTargetPlatform == TargetPlatform.android ? 1 : 0;

/// 金字塔层级总数（含 L0）。L0 = 全尺寸，L1 = ½，L2 = ¼ …
int pyramidLevelCount(Size fullOutSize) {
  final minEdge = math.min(fullOutSize.width, fullOutSize.height);
  if (minEdge <= kHiResPyramidMinEdge) return 1;
  var count = 1;
  var edge = minEdge;
  while (edge / 2 >= kHiResPyramidMinEdge) {
    edge /= 2;
    count++;
  }
  return count;
}

/// 选当前 zoom 应用的金字塔层级（0=全尺寸，1=½…）
///
/// 所需 = displaySize × zoom × dpr × oversample，取最大的 k 使 fullOutSize/2^k ≥ 所需
int selectPyramidLevel({
  required double zoom,
  required double devicePixelRatio,
  required Size displaySize,
  required Size fullOutSize,
}) {
  final neededW =
      displaySize.width * zoom * devicePixelRatio * kHiResPyramidOversample;
  final neededH =
      displaySize.height * zoom * devicePixelRatio * kHiResPyramidOversample;

  final maxLevel = pyramidLevelCount(fullOutSize) - 1;
  // 临时（S8 B6，阶段 6 删除）：Android 最细到 L1；图小到只有 L0 时仍用 L0
  var k = math.min(hiResFinestLevel, maxLevel);
  while (k < maxLevel &&
      fullOutSize.width / (1 << (k + 1)) >= neededW &&
      fullOutSize.height / (1 << (k + 1)) >= neededH) {
    k++;
  }
  return k;
}
