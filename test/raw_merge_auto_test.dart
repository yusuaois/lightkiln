// 合成 HDR 的「自动设置」：几种造出来的直方图，按算出来的滑块值显影之后，三个分位落在该落的地方
import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/render/tone_curve.dart';
import 'package:e4pix/services/hdr/raw_merge_auto.dart';

/// log2 亮度是几个正态分布拼起来的：每一个占多少、中心在哪、多宽。第 i 格（1–192）是 −16 + (i − 1) / 8 起的 1/8 档
List<int> _scene(List<(double share, double center, double spread)> parts) {
  final out = List.filled(194, 0);
  for (var i = 0; i < 194; i++) {
    final at = -16 + (i - 0.5) / 8;
    var n = 0.0;
    for (final (share, center, spread) in parts) {
      final z = (at - center) / spread;
      n += share / spread * math.exp(-z * z / 2);
    }
    out[i] = (n * 1e6).round();
  }
  return out;
}

/// 从暗往亮数到 [share] 处那一格中间的 log2 亮度
double _at(List<int> histogram, double share) {
  var left = share * histogram.reduce((a, b) => a + b);
  for (final (i, n) in histogram.indexed) {
    left -= n;
    if (left <= 0) return -16 + (i - 0.5) / 8;
  }
  return 8;
}

/// 照 [d] 显影之后的感知亮度（宽范围照片的高光滑块）
double _shown(double log2, DevelopParams d) {
  final v = ToneParams(shadows: d.shadows / 100).map(encodePerceptual(math.pow(2, log2 + d.exposure).toDouble()));
  if (v <= 0.4) return v;
  return 0.4 + (v - 0.4) / (1 + 1.32 * -d.highlights / 100 * (v - 0.4));
}

void main() {
  /// 动了的只有这三样，都在范围里
  DevelopParams auto(List<int> histogram, {double baselineExposure = 0}) {
    final d = rawMergeAuto(histogram, baselineExposure: baselineExposure);
    expect(d, DevelopParams(exposure: d.exposure, highlights: d.highlights, shadows: d.shadows));
    expect(d.exposure, inInclusiveRange(-1.5, 1.5));
    expect(d.highlights, inInclusiveRange(-100, 0));
    expect(d.shadows, inInclusiveRange(0, 60));
    return d;
  }

  final gray = encodePerceptual(0.18);

  test('正常的：中位数到中灰，亮处刚好不过曝，暗处不动', () {
    final h = _scene([(1, -3, 1.3)]);
    final d = auto(h);
    expect(_shown(_at(h, 0.5), d), closeTo(gray, 0.02));
    expect(_shown(_at(h, 0.99), d), closeTo(0.95, 0.02));
    expect(d.highlights, inExclusiveRange(-100, 0));
    expect(d.shadows, 0);
  });

  test('反差小、亮度合适的：几乎不动', () {
    final d = auto(_scene([(1, -2.5, 0.3)]));
    expect(d.exposure.abs(), lessThan(0.1));
    expect((d.highlights, d.shadows), (0, 0));
  });

  test('逆光：主体提亮，天空压到底，暗处提一点', () {
    final h = _scene([(0.6, -6, 1.2), (0.4, 1.5, 0.8)]);
    final d = auto(h);
    expect(d.exposure, 1.5);
    expect(d.highlights, -100);
    expect(d.shadows, inExclusiveRange(0, 60));
    expect(_shown(_at(h, 0.01), d), closeTo(0.1, 0.01));
    // 天空的中间没有过曝
    expect(_shown(1.5, d), lessThan(1));
  });

  test('夜景：只提亮到头，还是夜里的样子', () {
    final h = _scene([(0.97, -8, 1.5), (0.03, 1, 1.5)]);
    final d = auto(h);
    expect((d.exposure, d.highlights, d.shadows), (1.5, -100, 60));
    expect(_shown(_at(h, 0.5), d), lessThan(gray / 2));
  });

  test('雪地：不压成灰的', () {
    final h = _scene([(0.85, -0.7, 0.4), (0.15, -4, 1)]);
    final d = auto(h);
    expect(d.exposure, inExclusiveRange(-1, 0));
    expect(_shown(_at(h, 0.99), d), greaterThan(0.9));
    // 亮处没有过曝的：曝光不往下调
    expect(auto(_scene([(1, -1.2, 0.2)])).exposure, 0);
  });

  test('室内开着一盏灯：不为了灯把白墙压灰', () {
    const wall = (1.0, -1.5, 0.5);
    final d = auto(_scene([wall, (0.008, 3.5, 0.3)]));
    expect(d.highlights, closeTo(auto(_scene([wall])).highlights, 10));
  });

  test('几乎全黑、全黑、全白、空的：有结果，不出怪数', () {
    final black = auto(_scene([(1, -14, 1)]));
    expect((black.exposure, black.highlights, black.shadows), (1.5, 0, 60));
    List<int> only(int i) => List.filled(194, 0)..[i] = 1000;
    expect(auto(only(0)).exposure, 1.5);
    final white = auto(only(193));
    expect((white.exposure, white.highlights, white.shadows), (-1.5, -100, 0));
    expect(auto(List.filled(194, 0)), DevelopParams.neutral);
  });

  test('第一眼比直方图亮的那一截算进去，存之前除掉的 2ⁿ 不算', () {
    final h = _scene([(1, -3, 1.3)]);
    final plain = auto(h).exposure;
    expect(auto(h, baselineExposure: 2).exposure, plain);
    expect(auto(h, baselineExposure: 2.4).exposure, closeTo(plain - 0.4, 0.051));
  });

  test('越亮的画面，曝光调得越低', () {
    double exposure(double center) => auto(_scene([(1, center, 1.5)])).exposure;
    var last = double.infinity;
    for (var center = -10.0; center <= 4; center += 0.25) {
      expect(exposure(center), lessThanOrEqualTo(last));
      last = exposure(center);
    }
  });
}
