import 'dart:math' as math;
import 'dart:ui';

import 'package:flutter/foundation.dart';

import '../../core/constants/hdr_constants.dart';
import 'feature_detector.dart';
import 'gray_level.dart';
import 'image_warper.dart';
import 'transform_estimator.dart';

/// Result of the alignment.
class AlignmentResult {
  /// Aligned RGBA, cropped to the area that all photos cover.
  final List<Uint8List> images;
  final int width, height;

  /// Matrix of each photo to the reference, in full-size indices, 3×3, row-major.
  ///
  /// The identity for the reference and photos that did not move, null for those that could not be
  /// aligned.
  final List<List<double>?> transforms;

  const AlignmentResult({required this.images, required this.width, required this.height, required this.transforms});

  /// Number of photos that could not be aligned.
  int get unaligned => transforms.where((m) => m == null).length;
}

/// What to do with an estimated transform.
enum AlignmentMotion {
  /// The corners hardly move: do not resample.
  still,

  /// Moved: resample.
  moved,

  /// Too much for one bracket: counts as not aligned.
  excessive,
}

/// Aligns a handheld exposure bracket.
///
/// Each photo is matched to the reference on two levels. The coarse one searches a wide range and
/// only removes wrong matches; the fine one searches again from there and gives the transform. A
/// turned camera makes a homography; with few or crowded points a similarity is used. Photos that
/// cannot be aligned stay as they are, and the caller tells the user.
class ImageAlignmentService {
  ImageAlignmentService._();

  static const _identity = [1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0];

  /// Progress after reducing, matching and resampling.
  static const double _shrunk = 0.2, _matched = 0.5;

  /// Aligns [images], RGBA of size [width]×[height] each.
  ///
  /// Replaces the items of the list one by one, so that the originals can be freed at once.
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

    // The reference is known only after looking at every photo, so keep both reduced levels of
    // each.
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
    // In a very long and narrow photo a normal shift can leave no common area. Then nothing is
    // moved.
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

  /// Estimates the transforms without resampling.
  ///
  /// [levels] are the reduced levels `[fine, coarse]` of each photo with equalized brightness,
  /// [width]×[height] is the full size. Returns the matrix of each photo to photo [reference]
  /// (full-size indices, 3×3, row-major): the identity for the reference and photos that did not
  /// move, null for those that could not be aligned.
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

  /// Picks the photo with the median brightness, the darker one of two, the first of equals.
  ///
  /// The brightest and the darkest have large clipped areas where others find no match.
  @visibleForTesting
  static int pickReference(List<double> means) {
    final order = [for (var i = 0; i < means.length; i++) i]
      ..sort((a, b) {
        final byMean = means[a].compareTo(means[b]);
        return byMean != 0 ? byMean : a.compareTo(b);
      });
    return order[(means.length - 1) ~/ 2];
  }

  /// Matrix from [src] to [ref], in full-size indices. [_identity] itself when nothing moved, null
  /// when alignment failed. Both sides are `[fine, coarse]`.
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

    // Search from the position each point had on the coarse level, not from the fitted one: that is
    // a similarity and can be off by more than the search range near the edges.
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

  /// RANSAC, accepted only with enough inliers.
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

  /// Homography, null when the points are too few or too crowded: it would be unstable where there
  /// are none.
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

  /// RMS spread of the points along their narrowest direction.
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
    // The smaller eigenvalue of the 2×2 covariance.
    final least = (xx + yy) / 2 - Offset((xx - yy) / 2, xy).distance;
    return math.sqrt(math.max(0, least) / points.length);
  }

  /// How far [matrix] (full-size indices) moves the corners.
  @visibleForTesting
  static AlignmentMotion judge(List<double> matrix, int width, int height) {
    final x = width - 1.0, y = height - 1.0;
    Offset shift(Offset p) => TransformEstimator.apply(matrix, p) - p;
    final center = shift(Offset(x / 2, y / 2));
    final corners = [Offset.zero, Offset(x, 0), Offset(0, y), Offset(x, y)].map(shift).toList();
    // Written as "all within", so that values that are not finite also count as excessive.
    if (!corners.every((d) => (d - center).distance <= kMaxCornerShift * math.max(width, height))) {
      return AlignmentMotion.excessive;
    }
    return corners.every((d) => d.distance < kStillCornerShift) ? AlignmentMotion.still : AlignmentMotion.moved;
  }
}
