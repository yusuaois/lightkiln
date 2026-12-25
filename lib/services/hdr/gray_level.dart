import 'dart:math' as math;
import 'dart:typed_data';

import '../../core/constants/hdr_constants.dart';

/// 一张图缩小以后的灰度（0–1，行优先）
class GrayLevel {
  const GrayLevel(this.data, this.width, this.height, this.scaleX, this.scaleY);

  final Float32List data;
  final int width;
  final int height;

  /// 原图的下标 = 小图的下标 × scale + (scale - 1) / 2：像素中心对着像素中心
  final double scaleX;
  final double scaleY;

  /// 小图的下标 → 原图的下标（3×3，行优先）
  List<double> get toFull => [scaleX, 0, (scaleX - 1) / 2, 0, scaleY, (scaleY - 1) / 2, 0, 0, 1];

  double get mean {
    var sum = 0.0;
    for (final v in data) {
      sum += v;
    }
    return data.isEmpty ? 0 : sum / data.length;
  }

  /// [rgba] 缩到长边是 [edges] 的各一份；[edges] 从大到小，原图不比它大的就是原尺寸。
  ///
  /// 先一次一次地 2×2 平均到比例不到 2，剩下的双线性：每个像素都算进去了，不会隔着点取。几份共用前面减半的那几步，
  /// 能减半就不留全尺寸的灰度（两千四百万像素的要 96 MB）
  static List<GrayLevel> shrink(Uint8List rgba, int width, int height, List<int> edges) {
    final out = <GrayLevel>[];
    Float32List? gray;
    var w = width, h = height, halved = 1;
    for (final edge in edges) {
      final scale = math.min(1.0, edge / math.max(width, height));
      final toW = math.max(1, (width * scale).round()), toH = math.max(1, (height * scale).round());
      while (scale < 1 && w ~/ 2 >= toW && h ~/ 2 >= toH) {
        gray = gray == null ? _halveRgba(rgba, w, h) : _halve(gray, w, h);
        w ~/= 2;
        h ~/= 2;
        halved *= 2;
      }
      gray ??= toGray(rgba, w, h);
      final same = w == toW && h == toH;
      out.add(GrayLevel(same ? gray : _resize(gray, w, h, toW, toH), toW, toH, halved * w / toW, halved * h / toH));
    }
    return out;
  }

  static Float32List toGray(Uint8List rgba, int width, int height) {
    final out = Float32List(width * height);
    for (var i = 0, p = 0; i < out.length; i++, p += 4) {
      out[i] = (kLumaR * rgba[p] + kLumaG * rgba[p + 1] + kLumaB * rgba[p + 2]) / 255;
    }
    return out;
  }

  /// 转灰度和第一次减半一起做
  static Float32List _halveRgba(Uint8List rgba, int width, int height) {
    final w = width ~/ 2, h = height ~/ 2, row = width * 4;
    final out = Float32List(w * h);
    for (var y = 0, i = 0; y < h; y++) {
      for (var x = 0, a = y * 2 * row, b = a + row; x < w; x++, i++, a += 8, b += 8) {
        final red = rgba[a] + rgba[a + 4] + rgba[b] + rgba[b + 4];
        final green = rgba[a + 1] + rgba[a + 5] + rgba[b + 1] + rgba[b + 5];
        final blue = rgba[a + 2] + rgba[a + 6] + rgba[b + 2] + rgba[b + 6];
        out[i] = (kLumaR * red + kLumaG * green + kLumaB * blue) / (4 * 255);
      }
    }
    return out;
  }

  static Float32List _halve(Float32List gray, int width, int height) {
    final w = width ~/ 2, h = height ~/ 2;
    final out = Float32List(w * h);
    for (var y = 0, i = 0; y < h; y++) {
      for (var x = 0, a = y * 2 * width, b = a + width; x < w; x++, i++, a += 2, b += 2) {
        out[i] = (gray[a] + gray[a + 1] + gray[b] + gray[b + 1]) / 4;
      }
    }
    return out;
  }

  static Float32List _resize(Float32List gray, int width, int height, int w, int h) {
    final (x0, x1, fx) = _positions(width, w);
    final (y0, y1, fy) = _positions(height, h);
    final out = Float32List(w * h);
    for (var y = 0, i = 0; y < h; y++) {
      final a = y0[y] * width, b = y1[y] * width, v = fy[y];
      for (var x = 0; x < w; x++, i++) {
        final u = fx[x];
        out[i] =
            (gray[a + x0[x]] * (1 - u) + gray[a + x1[x]] * u) * (1 - v) +
            (gray[b + x0[x]] * (1 - u) + gray[b + x1[x]] * u) * v;
      }
    }
    return out;
  }

  /// 双线性：[to] 个像素各取 [from] 个里的哪两个、第二个占多少
  static (Int32List, Int32List, Float64List) _positions(int from, int to) {
    final a = Int32List(to), b = Int32List(to), f = Float64List(to);
    for (var i = 0; i < to; i++) {
      final at = ((2 * i + 1) * from / to - 1) / 2;
      a[i] = at.floor().clamp(0, from - 1);
      b[i] = math.min(a[i] + 1, from - 1);
      f[i] = (at - a[i]).clamp(0.0, 1.0);
    }
    return (a, b, f);
  }
}
