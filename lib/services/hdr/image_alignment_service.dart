import 'dart:math' as math;
import 'dart:ui';

import 'package:flutter/foundation.dart';

import '../../core/constants/hdr_constants.dart';
import 'feature_detector.dart';
import 'gray_level.dart';
import 'image_warper.dart';
import 'transform_estimator.dart';

/// 对齐的结果
class AlignmentResult {
  /// 对齐后的 RGBA，都裁到每一张都有像素的那一块
  final List<Uint8List> images;
  final int width, height;

  /// 每一张 → 参考图的矩阵（原图的下标，3×3 行优先）。参考图和没有动过的是单位矩阵；没有对上、照原样留着的是 null
  final List<List<double>?> transforms;

  const AlignmentResult({required this.images, required this.width, required this.height, required this.transforms});

  /// 没有对上的有几张
  int get unaligned => transforms.where((m) => m == null).length;
}

/// 估计出来的变换怎么用
enum AlignmentMotion {
  /// 四角都没怎么动：不重新取样
  still,

  /// 动了：重新取样
  moved,

  /// 动得不像是同一组连拍：当作没对上
  excessive,
}

/// 把手持拍的一组不同曝光对到一起。
///
/// 每一张单独对参考图，分两级：600 的一级在大范围里找，只用来去掉配错的；2400 的一级从那里起再找一遍，用它估计变换。
/// 相机转一点，画面做的是单应性变换；点太少、太挤时退回相似变换。对不上的照原样留着，由调用的人告诉用户
class ImageAlignmentService {
  ImageAlignmentService._();

  static const _identity = [1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0];

  /// 进度：缩小、配点、重新取样各占到哪里
  static const double _shrunk = 0.2, _matched = 0.5;

  /// [images]：尺寸都是 [width]×[height] 的 RGBA。对好一张就在这个列表里换掉一张，原来的马上能收走：两千四百万像素的
  /// 一张是 96 MB，不留两份
  static AlignmentResult align({
    required List<Uint8List> images,
    required int width,
    required int height,
    void Function(double)? onProgress,
  }) {
    final n = images.length;
    AlignmentResult untouched(List<List<double>?> transforms) =>
        AlignmentResult(images: images, width: width, height: height, transforms: transforms);
    if (n < 2) return untouched([for (final _ in images) _identity]);

    // 参考图要先看过每一张才知道是哪张，所以每张的两级小图都留着（两千四百万像素的一张约 16 MB）
    final levels = <List<GrayLevel>>[];
    for (final image in images) {
      levels.add(GrayLevel.shrink(image, width, height, const [kAlignFineEdge, kAlignCoarseEdge]));
      onProgress?.call(_shrunk * levels.length / n);
    }
    final reference = pickReference([for (final [_, coarse] in levels) coarse.mean]);

    final transforms = <List<double>?>[];
    for (var i = 0; i < n; i++) {
      final m = i == reference ? _identity : _estimate(levels[reference], levels[i], width, height, '${i + 1}/$n');
      transforms.add(m);
      onProgress?.call(_shrunk + (_matched - _shrunk) * (i + 1) / n);
    }

    final moved = [
      for (final m in transforms)
        if (m != null && !identical(m, _identity)) m,
    ];
    if (moved.isEmpty) return untouched(transforms);
    final region = ImageWarper.validRegion(moved, width, height);
    // 又细又长的图上，动得不算多也可能没有一块是每张都有的：都不动
    if (region == null) return untouched([for (final m in transforms) identical(m, _identity) ? m : null]);

    for (var i = 0; i < n; i++) {
      final m = transforms[i];
      images[i] = m == null || identical(m, _identity)
          ? ImageWarper.crop(images[i], width, region)
          : ImageWarper.warp(rgba: images[i], width: width, height: height, matrix: m, region: region);
      onProgress?.call(_matched + (1 - _matched) * (i + 1) / n);
    }
    return AlignmentResult(images: images, width: region.width, height: region.height, transforms: transforms);
  }

  /// 只估计、不重新取样。[levels]：每一张的 `[细, 粗]` 两级小图（调用的人已经把亮度拉平了），都对着第 [reference] 张；
  /// [width]×[height] 是原图的尺寸。回每一张 → 参考图的矩阵（原图的下标，3×3 行优先）：参考图和没有动过的是单位矩阵，
  /// 没有对上的是 null
  static List<List<double>?> estimate({
    required List<List<GrayLevel>> levels,
    required int reference,
    required int width,
    required int height,
    void Function(double)? onProgress,
  }) {
    final n = levels.length;
    final transforms = <List<double>?>[];
    for (var i = 0; i < n; i++) {
      transforms.add(
        i == reference ? _identity : _estimate(levels[reference], levels[i], width, height, '${i + 1}/$n'),
      );
      onProgress?.call((i + 1) / n);
    }
    return transforms;
  }

  /// 参考图：平均亮度排在中间的那一张，偶数张取中间偏暗的，一样亮的取在前的。最亮、最暗的都有大片死白、死黑，别的张在那里配不上
  @visibleForTesting
  static int pickReference(List<double> means) {
    final order = [for (var i = 0; i < means.length; i++) i]
      ..sort((a, b) {
        final byMean = means[a].compareTo(means[b]);
        return byMean != 0 ? byMean : a.compareTo(b);
      });
    return order[(means.length - 1) ~/ 2];
  }

  /// [src] → [ref] 的矩阵（原图的下标）；没有动过是 [_identity] 本身，没有对上是 null。两边都是 `[细, 粗]`
  static List<double>? _estimate(List<GrayLevel> ref, List<GrayLevel> src, int width, int height, String name) {
    final [refFine, refCoarse] = ref;
    final [srcFine, srcCoarse] = src;

    final corners = FeatureDetector.detectCorners(srcCoarse);
    final coarse = FeatureDetector.matchPatches(
      src: srcCoarse,
      ref: refCoarse,
      points: corners,
      predicted: corners,
      searchRadius: (math.max(srcCoarse.width, srcCoarse.height) * kCoarseSearch).round().clamp(10, 50),
      patchRadius: kCoarsePatchRadius,
      minNcc: kCoarseMinNcc,
    );
    final kept = _enough(coarse, TransformType.similarity, distance: kCoarseInlierDistance, iterations: 500);
    if (kept == null) {
      debugPrint('[HDR:align] $name: not aligned, ${coarse.src.length} of ${corners.length} corners matched');
      return null;
    }

    // 每个点从它自己在粗的一级找到的位置起再找，不用拟合出来的：那是相似变换，边上可能差得比搜索的范围还远
    PixelAt toFine(Offset p) {
      final full = TransformEstimator.apply(srcCoarse.toFull, p);
      return (
        x: ((full.dx - (srcFine.scaleX - 1) / 2) / srcFine.scaleX).round(),
        y: ((full.dy - (srcFine.scaleY - 1) / 2) / srcFine.scaleY).round(),
      );
    }

    final fine = FeatureDetector.matchPatches(
      src: srcFine,
      ref: refFine,
      points: [for (final i in kept.inliers) toFine(coarse.src[i])],
      predicted: [for (final i in kept.inliers) toFine(coarse.dst[i])],
      searchRadius: kFineSearchRadius,
      patchRadius: kFinePatchRadius,
      minNcc: kFineMinNcc,
    );
    final homography = _homography(fine, srcFine.width, srcFine.height);
    final fitted =
        homography ?? _enough(fine, TransformType.similarity, distance: kFineInlierDistance, iterations: 500);
    if (fitted == null) {
      debugPrint('[HDR:align] $name: not aligned, ${fine.src.length} of ${kept.inliers.length} points refined');
      return null;
    }

    final toFull = srcFine.toFull;
    final m = TransformEstimator.multiply(
      toFull,
      TransformEstimator.multiply(fitted.matrix, ImageWarper.invert(toFull)!),
    );
    final matrix = [for (final v in m) v / m[8]];
    final motion = judge(matrix, width, height);
    debugPrint(
      '[HDR:align] $name: ${motion.name}, ${homography != null ? 'homography' : 'similarity'}, '
      '${fitted.inliers.length} of ${fine.src.length} points',
    );
    return switch (motion) {
      AlignmentMotion.still => _identity,
      AlignmentMotion.moved => matrix,
      AlignmentMotion.excessive => null,
    };
  }

  /// RANSAC，内点够多才算
  static RobustFit? _enough(
    PointPairs pairs,
    TransformType type, {
    required double distance,
    required int iterations,
    int least = kMinInliers,
  }) {
    final n = pairs.src.length;
    if (n < least) return null;
    final fit = TransformEstimator.ransac(pairs.src, pairs.dst, type, distance: distance, iterations: iterations);
    return fit == null || fit.inliers.length < math.max(least, n * kMinInlierRatio) ? null : fit;
  }

  /// 单应性。点不够多、不够散的回 null：那时它在没有点的地方会乱跑
  static RobustFit? _homography(PointPairs pairs, int width, int height) {
    int cells(Iterable<Offset> points) => {for (final p in points) (p.dx * 4 ~/ width, p.dy * 4 ~/ height)}.length;
    if (pairs.src.length < kHomographyMinInliers || cells(pairs.src) < kHomographyMinCells) return null;
    final fit = _enough(
      pairs,
      TransformType.homography,
      distance: kFineInlierDistance,
      iterations: 1000,
      least: kHomographyMinInliers,
    );
    if (fit == null) return null;
    final inliers = [for (final i in fit.inliers) pairs.src[i]];
    final spreadEnough = spread(inliers) >= kHomographyMinSpread * math.max(width, height);
    return cells(inliers) >= kHomographyMinCells && spreadEnough ? fit : null;
  }

  /// 点在自己最窄的那个方向上的均方根散开
  @visibleForTesting
  static double spread(List<Offset> points) {
    final center = points.reduce((a, b) => a + b) / points.length.toDouble();
    var xx = 0.0, yy = 0.0, xy = 0.0;
    for (final p in points) {
      final d = p - center;
      xx += d.dx * d.dx;
      yy += d.dy * d.dy;
      xy += d.dx * d.dy;
    }
    // 2×2 协方差的小的那个特征值
    final least = (xx + yy) / 2 - Offset((xx - yy) / 2, xy).distance;
    return math.sqrt(math.max(0, least) / points.length);
  }

  /// [matrix]（原图的下标）让四角动了多少
  @visibleForTesting
  static AlignmentMotion judge(List<double> matrix, int width, int height) {
    final x = width - 1.0, y = height - 1.0;
    Offset shift(Offset p) => TransformEstimator.apply(matrix, p) - p;
    final center = shift(Offset(x / 2, y / 2));
    final corners = [Offset.zero, Offset(x, 0), Offset(0, y), Offset(x, y)].map(shift).toList();
    // 写成「都在以内」：算出来不是有限数的，也算动得太多
    if (!corners.every((d) => (d - center).distance <= kMaxCornerShift * math.max(width, height))) {
      return AlignmentMotion.excessive;
    }
    return corners.every((d) => d.distance < kStillCornerShift) ? AlignmentMotion.still : AlignmentMotion.moved;
  }
}
