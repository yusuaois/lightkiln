// HDR alignment: handheld shots with different exposures align within half a pixel. A photo that
// does not match is left as it is and counted.

import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/constants/hdr_constants.dart';
import 'package:lightkiln/services/hdr/gray_level.dart';
import 'package:lightkiln/services/hdr/image_alignment_service.dart';
import 'package:lightkiln/services/hdr/image_warper.dart';
import 'package:lightkiln/services/hdr/transform_estimator.dart';

import 'helpers/hdr_scenes.dart';

AlignmentResult _align(List<Uint8List> grays, int w, int h) =>
    ImageAlignmentService.align(images: [for (final gray in grays) grayRgba(gray)], width: w, height: h);

void main() {
  test('the image helpers give the precomputed numbers', () {
    expect(lattice(3, 7, 1), closeTo(0.179110399, 1e-9));
    expect(lattice(-5, 12, 3), closeTo(0.180163272, 1e-9));
    expect(noise(10.3, 4.6, 2), closeTo(0.461092451, 1e-9));
  });

  group('smaller scale', () {
    test('whole factor: every pixel is the mean of its block, and two levels that share halving steps match levels reduced separately', () {
      const w = 80, h = 60;
      final random = math.Random(5);
      final gray = Uint8List.fromList([for (var i = 0; i < w * h; i++) random.nextInt(256)]);
      final [fine, coarse] = GrayLevel.shrink(grayRgba(gray), w, h, const [40, 20]);
      for (final (level, k) in [(fine, 2), (coarse, 4)]) {
        expect((level.width, level.height, level.scaleX, level.scaleY), (w ~/ k, h ~/ k, k, k));
        for (var i = 0; i < level.data.length; i++) {
          final x = i % level.width * k, y = i ~/ level.width * k;
          final block = [
            for (var yy = y; yy < y + k; yy++)
              for (var xx = x; xx < x + k; xx++) gray[yy * w + xx],
          ];
          expect(level.data[i], closeTo(block.reduce((a, b) => a + b) / (k * k * 255), 1e-6));
        }
      }
      expect(GrayLevel.shrink(grayRgba(gray), w, h, const [20]).single.data, coarse.data);
    });

    test('other factors: positions still match when mapped back to the original', () {
      const w = 769, h = 515;
      const center = Offset(401.3, 220.8);
      final rgba = grayRgba(
        Uint8List.fromList([
          for (var y = 0; y < h; y++)
            for (var x = 0; x < w; x++)
              (250 * math.exp(-(Offset(x + 0.0, y + 0.0) - center).distanceSquared / 800)).round(),
        ]),
      );
      final levels = GrayLevel.shrink(rgba, w, h, const [500, 150]);
      expect([for (final level in levels) (level.width, level.height)], [(500, 335), (150, 100)]);
      for (final level in levels) {
        var sum = 0.0, at = Offset.zero;
        for (final (i, v) in level.data.indexed) {
          sum += v;
          at += Offset(i % level.width * v, i ~/ level.width * v);
        }
        final found = TransformEstimator.apply(level.toFull, at / sum);
        expect((found - center).distance, lessThan(0.05), reason: '${level.width}');
      }
    });

    test('smaller than requested: the original size', () {
      final gray = texture(64, 48);
      for (final level in GrayLevel.shrink(grayRgba(gray), 64, 48, const [2400, 600])) {
        expect((level.width, level.height), (64, 48));
        expect(level.toFull, identity3);
        expect(level.data.first, closeTo(gray.first / 255, 1e-6));
      }
    });
  });

  group('estimating the transform', () {
    final random = math.Random(1);
    final truth = inverse(cameraTurn(2400, 1600, 24, 0.8, -0.5, 0.8));
    List<Offset> somewhere(int n) => [
      for (var i = 0; i < n; i++) Offset(random.nextDouble() * 2399, random.nextDouble() * 1599),
    ];

    test('a homography from four points is accurate up to coordinates of 2400', () {
      for (var i = 0; i < 20; i++) {
        final src = [
          for (final (x, y) in [(0, 0), (1700, 0), (0, 1100), (1700, 1100)])
            Offset(x + random.nextDouble() * 600, y + random.nextDouble() * 400),
        ];
        final dst = [for (final p in src) TransformEstimator.apply(truth, p)];
        final fitted = TransformEstimator.fit(src, dst, TransformType.homography)!;
        expect(cornerError(fitted, truth, 2400, 1600), lessThan(1e-6));
      }
    });

    test('accurate despite errors of a fraction of a pixel and 30 % wrong matches', () {
      final src = somewhere(200);
      final dst = [
        for (final (i, p) in src.indexed)
          i % 10 < 3
              ? somewhere(1).single
              : TransformEstimator.apply(truth, p) +
                    Offset(random.nextDouble() * 0.4 - 0.2, random.nextDouble() * 0.4 - 0.2),
      ];
      final fit = TransformEstimator.ransac(src, dst, TransformType.homography, distance: 1, iterations: 1000)!;
      expect(cornerError(fit.matrix, truth, 2400, 1600), lessThan(0.5));
      expect(fit.inliers.length, inInclusiveRange(135, 145));
    });

    test('returns null without throwing when the points do not determine it', () {
      List<double>? fit(List<Offset> src, TransformType type) =>
          TransformEstimator.fit(src, [for (final p in src) TransformEstimator.apply(truth, p)], type);
      Offset online(double t) => Offset(100 + 900 * t, 200 + 700 * t);

      expect(fit([for (var i = 0; i < 9; i++) online(i / 8)], TransformType.homography), isNull);
      expect(fit([online(0), online(0.3), online(1), const Offset(2000, 10)], TransformType.homography), isNull);
      expect(fit(somewhere(3), TransformType.homography), isNull);
      expect(fit([online(0.4), online(0.4)], TransformType.similarity), isNull);
      expect(fit([online(0.4)], TransformType.similarity), isNull);
      // Collinear points determine a similarity.
      expect(fit([online(0), online(1)], TransformType.similarity), isNotNull);
      expect(
        TransformEstimator.ransac(somewhere(3), somewhere(3), TransformType.homography, distance: 1, iterations: 9),
        isNull,
      );
    });
  });

  group('alignment', () {
    /// Several movements, as reference → source.
    Map<String, List<double>> moves(int w, int h) => {
      'still': identity3,
      'shift 12.4 / -7.3': translation(12.4, -7.3),
      '24 mm turned by 0.3 / -0.4 / 0.3 degrees': cameraTurn(w, h, 24, 0.3, -0.4, 0.3),
      '24 mm turned by 1 / 0.5 / 1.5 degrees': cameraTurn(w, h, 24, 1, 0.5, 1.5),
    };

    for (final (w, h, only) in [(640, 480, 0), (480, 640, 2), (1200, 800, 2)]) {
      for (final MapEntry(:key, :value) in moves(w, h).entries.skip(only)) {
        test('$w×$h, $key, 2.2 times brighter', () {
          final truth = inverse(value);
          final result = _align([texture(w, h), texture(w, h, toScene: truth, gain: 2.2)], w, h);
          expect(result.unaligned, 0);
          // The darker of the two is the reference.
          expect(result.transforms.first, identity3);
          expect(cornerError(result.transforms.last!, truth, w, h), lessThan(0.5));
          if (key == 'still') {
            expect((result.width, result.height), (w, h));
          } else {
            expect(result.width, lessThan(w));
            expect(result.height, lessThan(h));
          }
        });
      }
    }

    test('30 % of the picture moves by itself: aligned by the rest', () {
      const w = 1200, h = 800;
      final truth = inverse(cameraTurn(w, h, 24, 0.3, -0.4, 0.3));
      final source = texture(w, h, toScene: truth, gain: 2.2);
      final elsewhere = texture(w, h, toScene: TransformEstimator.multiply(truth, translation(-25, 10)), gain: 2.2);
      for (var y = h * 2 ~/ 5; y < h; y++) {
        source.setRange(y * w, y * w + w ~/ 2, elsewhere, y * w);
      }
      final result = _align([texture(w, h), source], w, h);
      expect(cornerError(result.transforms.last!, truth, w, h), lessThan(0.8));
    });

    test('an unrelated or black photo does not match and stays as it is', () {
      const w = 640, h = 480;
      final base = texture(w, h);
      for (final other in [texture(w, h, toScene: translation(5000, 9000)), Uint8List(w * h)]) {
        final (first, second) = (grayRgba(base), grayRgba(other));
        final result = ImageAlignmentService.align(images: [first, second], width: w, height: h);
        expect(result.unaligned, 1);
        expect((result.width, result.height), (w, h));
        expect(result.images, [same(first), same(second)]);
      }
    });

    test('one unrelated photo among three: the other two are still aligned, and all are cropped to the same area', () {
      const w = 640, h = 480;
      final truth = inverse(cameraTurn(w, h, 24, 0.3, -0.4, 0.3));
      final stranger = texture(w, h, toScene: translation(5000, 9000), gain: 2.2);
      final result = _align([texture(w, h), texture(w, h, toScene: truth, gain: 0.45), stranger], w, h);
      expect(result.unaligned, 1);
      expect(result.transforms.last, isNull);
      expect(cornerError(result.transforms[1]!, truth, w, h), lessThan(0.5));
      final region = ImageWarper.validRegion([result.transforms[1]!], w, h)!;
      expect((result.width, result.height), (region.width, region.height));
      expect(result.images.last, ImageWarper.crop(grayRgba(stranger), w, region));
    });

    test('one photo or none is returned as is', () {
      final image = grayRgba(texture(8, 6));
      expect(ImageAlignmentService.align(images: [image], width: 8, height: 6).images.single, same(image));
      expect(ImageAlignmentService.align(images: const [], width: 8, height: 6).images, isEmpty);
    });
  });

  test('the reference is the photo of middle brightness, or the darker of the middle two', () {
    int pick(List<double> means) => ImageAlignmentService.pickReference(means);
    expect(pick([0.4, 0.2, 0.7]), 0);
    expect(pick([0.4, 0.2]), 1);
    expect(pick([0.7, 0.1, 0.4, 0.2]), 3);
    expect(pick([0.3, 0.3, 0.3, 0.3]), 1);
    expect(pick([0.3]), 0);
  });

  test('how much movement counts as moved, and how much as not matching', () {
    const w = 6000, h = 4000;
    AlignmentMotion judge(List<double> m) => ImageAlignmentService.judge(m, w, h);
    expect(judge(translation(0.2, 0.2)), AlignmentMotion.still);
    expect(judge(translation(0.3, 0.1)), AlignmentMotion.moved);
    expect(judge(translation(700, 400)), AlignmentMotion.moved);
    expect(judge(cameraTurn(w, h, 24, 0, 0, 7)), AlignmentMotion.moved);
    expect(judge(cameraTurn(w, h, 24, 0, 0, 8)), AlignmentMotion.excessive);
    expect(judge(zoomed(1.12, w, h)), AlignmentMotion.moved);
    expect(judge(zoomed(1.15, w, h)), AlignmentMotion.excessive);
    expect(judge([1, 0, 0, 0, 1, 0, double.nan, 0, 1]), AlignmentMotion.excessive);
  });

  group('area covered by all photos', () {
    const w = 600, h = 400;
    for (final (name, matrix, region) in [
      ('turned by 1 degree around the center', cameraTurn(w, h, 24, 0, 0, 1), (x: 4, y: 6, width: 592, height: 388)),
      ('shift 12.4 / -7.3', translation(12.4, -7.3), (x: 13, y: 0, width: 587, height: 392)),
      ('24 mm turned by 0.5 / 0.3 / 1 degrees', inverse(cameraTurn(w, h, 24, 0.5, 0.3, 1)), (x: 0, y: 7, width: 590, height: 389)),
    ]) {
      test(name, () {
        expect(ImageWarper.validRegion([matrix], w, h), region);
        final back = inverse(matrix);
        bool covered(int x, int y) {
          final p = TransformEstimator.apply(back, Offset(x.toDouble(), y.toDouble()));
          return x >= 0 &&
              x < w &&
              y >= 0 &&
              y < h &&
              p.dx >= -1e-6 &&
              p.dx <= w - 1 + 1e-6 &&
              p.dy >= -1e-6 &&
              p.dy <= h - 1 + 1e-6;
        }

        final (:x, :y, :width, :height) = region;
        final columns = [for (var i = x; i < x + width; i++) i], rows = [for (var i = y; i < y + height; i++) i];
        expect(rows.every((yy) => columns.every((xx) => covered(xx, yy))), isTrue);
        // One row farther out, something is missing.
        expect(columns.every((xx) => covered(xx, y - 1)), isFalse);
        expect(columns.every((xx) => covered(xx, y + height)), isFalse);
        expect(rows.every((yy) => covered(x - 1, yy)), isFalse);
        expect(rows.every((yy) => covered(x + width, yy)), isFalse);

        // The resampled image has no empty pixels.
        final white = Uint8List(w * h * 4)..fillRange(0, w * h * 4, 255);
        final warped = ImageWarper.warp(rgba: white, width: w, height: h, matrix: matrix, region: region);
        expect(warped.every((v) => v == 255), isTrue);
      });
    }

    test('the area covered by all of several photos, or null when there is none', () {
      expect(ImageWarper.validRegion([translation(10, 0), translation(-20, 5)], w, h), (
        x: 10,
        y: 5,
        width: 570,
        height: 395,
      ));
      expect(ImageWarper.validRegion([translation(400, 0), translation(-300, 0)], w, h), isNull);
    });
  });

  test('how widely the inliers spread', () {
    // A line, then a square.
    expect(ImageAlignmentService.spread([for (var i = 0; i < 9; i++) Offset(i * 3, i * 4)]), closeTo(0, 1e-6));
    expect(
      ImageAlignmentService.spread(const [Offset(0, 0), Offset(10, 0), Offset(0, 4), Offset(10, 4)]),
      closeTo(2, 1e-9),
    );
    expect(kHomographyMinSpread, 0.01);
  });
}
