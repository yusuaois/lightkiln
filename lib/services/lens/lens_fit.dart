// 把 Lensfun 的标定换算成镜头校正的参数。
// 插值的规则移植自 Lensfun（LGPL-3.0，https://lensfun.github.io）
//
// 方向和单位：
// - 库里的畸变：校正后半径 r 处的内容在源图的什么半径，短边的一半 = 1
// - 我们的畸变（`LensPoly`）反过来：源图半径 x 处的内容画到什么半径，半对角线 = 1
// - 库里的暗角按源图的半径标定，渲染按校正后、没有乘缩放的半径除；两边都是半对角线 = 1
// - 库里的横向色差：红、蓝的倍数，和半径有关的两项按短边的一半 = 1

import 'dart:math' as math;

import 'package:flutter/foundation.dart';

/// 按焦距标定的一种量用的模型
enum FocalModel {
  /// 畸变 a、b、c
  ptlens,

  /// 畸变 k1
  poly3,

  /// 畸变 k1、k2
  poly5,

  /// 横向色差 vr、vb（和半径无关），后四个是 0
  tcaLinear,

  /// 横向色差 vr、vb、cr、cb、br、bb
  tcaPoly3,
}

/// 某个焦距上标定的一条畸变或者横向色差
@immutable
final class FocalCalibration {
  final FocalModel model;
  final double focal;
  final List<double> k;

  const FocalCalibration(this.model, this.focal, this.k);
}

/// 某个焦距、光圈、对焦距离上标定的一条暗角
@immutable
final class VignettingCalibration {
  final double focal, aperture, distance;
  final List<double> k;

  const VignettingCalibration(this.focal, this.aperture, this.distance, this.k);
}

// ── 标定之间插值 ──

/// 焦距 [focal] 处的系数，照 Lensfun 的 InterpolateDistortion / InterpolateTCA：只用第一条的那种模型；正好标定过就用
/// 它，只有一头时用那一头；两头都有时各取最近的两条做三次插值，系数先乘自己的焦距、插完再除（前 [plain] 个不乘）
FocalCalibration? interpolateFocal(List<FocalCalibration> entries, double focal, {int plain = 0}) {
  if (entries.isEmpty) return null;
  final same = [
    for (final e in entries)
      if (e.model == entries.first.model) e,
  ];
  for (final e in same) {
    if (e.focal == focal) return e;
  }
  final (up, up2) = _nearestTwo(same.where((e) => e.focal > focal), focal);
  final (down, down2) = _nearestTwo(same.where((e) => e.focal < focal), focal);
  if (up == null || down == null) return up ?? down;
  final t = (focal - up.focal) / (down.focal - up.focal);
  double at(FocalCalibration e, int i) => i < plain ? e.k[i] : e.k[i] * e.focal;
  return FocalCalibration(up.model, focal, [
    for (var i = 0; i < up.k.length; i++)
      _hermite(up2 == null ? null : at(up2, i), at(up, i), at(down, i), down2 == null ? null : at(down2, i), t) /
          (i < plain ? 1 : focal),
  ]);
}

/// 离 [focal] 最近的两条，近的在前；一样近时先读到的在前
(FocalCalibration?, FocalCalibration?) _nearestTwo(Iterable<FocalCalibration> entries, double focal) {
  FocalCalibration? a, b;
  double off(FocalCalibration e) => (e.focal - focal).abs();
  for (final e in entries) {
    if (a == null || off(e) < off(a)) {
      (a, b) = (e, a);
    } else if (b == null || off(e) < off(b)) {
      b = e;
    }
  }
  return (a, b);
}

/// Lensfun 的 _lf_interpolate：y2、y3 之间的三次 Hermite，两端的斜率由外面的点定，没有就用这一段的
double _hermite(double? y1, double y2, double y3, double? y4, double t) {
  final a = y1 == null ? y3 - y2 : (y3 - y1) / 2;
  final b = y4 == null ? y3 - y2 : (y4 - y2) / 2;
  final t2 = t * t, t3 = t2 * t;
  return (2 * t3 - 3 * t2 + 1) * y2 + (t3 - 2 * t2 + t) * a + (3 * t2 - 2 * t3) * y3 + (t3 - t2) * b;
}

/// 焦距、光圈处的暗角系数，照 Lensfun 的 InterpolateVignetting：按焦距（以 [focalSpan] = 最长 − 最短为单位）、光圈、
/// 对焦距离的倒数量距离，权重是距离的 −3.5 次方；最近的一条也超过 1 就不做。光圈不知道时不做
List<double>? interpolateVignetting(
  List<VignettingCalibration> entries,
  double focal,
  double aperture, {
  required double focalSpan,
  double distance = 1000,
}) {
  if (entries.isEmpty || !(aperture > 0)) return null;
  final span = focalSpan > 0 ? focalSpan : 1.0;
  var total = 0.0, nearest = double.infinity;
  final sum = [0.0, 0.0, 0.0];
  for (final e in entries) {
    final df = (e.focal - focal) / span;
    final da = 4 / e.aperture - 4 / aperture;
    final dd = 0.1 / e.distance - 0.1 / distance;
    final d = math.sqrt(df * df + da * da + dd * dd);
    if (d < 1e-4) return e.k;
    nearest = math.min(nearest, d);
    final w = math.pow(d, -3.5).toDouble();
    total += w;
    for (var i = 0; i < 3; i++) {
      sum[i] += w * e.k[i];
    }
  }
  if (!(nearest <= 1)) return null;
  return [for (final s in sum) s / total];
}

// ── 换算成我们的参数 ──

/// 校正后半径 [r]（照片的半对角线 = 1）处的内容在源图里的半径。[corner]：照片的半对角线是标定坐标里的几
double lensfunSourceRadius(FocalCalibration cal, double r, double corner) {
  final x = r * corner;
  switch (cal.model) {
    case FocalModel.ptlens:
      final [a, b, c] = cal.k;
      final d = 1 - a - b - c;
      return r * (1 + x * (c / (d * d) + x * (b / (d * d * d) + x * a / (d * d * d * d))));
    case FocalModel.poly3:
      final [k1] = cal.k;
      final d = 1 - k1;
      return r * (1 + x * x * k1 / (d * d * d));
    case FocalModel.poly5:
      final [k1, k2] = cal.k;
      return r * (1 + x * x * (k1 + x * x * k2));
    case FocalModel.tcaLinear || FocalModel.tcaPoly3:
      throw ArgumentError.value(cal.model, 'cal.model', '不是畸变');
  }
}

/// 换算好的畸变：源图半径 x 处的内容画到 `scale·x·(1 + k1 x² + … + k5 x¹⁰)`，半对角线 = 1
@immutable
final class DistortionFit {
  /// k1 … k5
  final List<double> k;

  /// 刚好铺满画面的缩放：再小一点，画面边上就露出源图外面
  final double scale;

  /// 画面里和标定最多差多少（半对角线 = 1）
  final double error;

  /// 到几倍半对角线为止都单调
  final double reach;

  const DistortionFit(this.k, this.scale, this.error, this.reach);
}

/// 滑块的范围：k1–k3 先限在它里面找
const double _sliderLimit = 0.5;

/// 限在滑块里时允许的误差，超过就放开范围。2400 万像素上约 1 个像素
const double _goodError = 0.0003;

/// 误差再大就不做（圆形鱼眼一类：用这个多项式表示不了）
const double _maxError = 0.005;

/// 拟合用的源图半径
final Float64List _fitX = Float64List.fromList([for (var i = 1; i <= 64; i++) i / 64]);

/// 比较误差用的源图半径
final Float64List _checkX = Float64List.fromList([for (var i = 1; i <= 400; i++) i / 400]);

/// 对高次项的约束，从没有开始逐级加重
const List<double> _ridges = [0, 1e-9, 1e-8, 1e-7, 1e-6, 1e-5, 1e-4, 1e-3, 1e-2, 1e-1, 1];

/// 把库的畸变反过来，拟成我们的多项式。[corner] 见 [lensfunSourceRadius]，[aspect]：照片的长边 ÷ 短边。
/// 表示不了时返回 null
DistortionFit? fitDistortion(FocalCalibration cal, {required double corner, required double aspect}) {
  // 校正后 → 源图取到 2 倍半对角线，或者到折回为止；反着插值就是源图 → 校正后
  final out = <double>[0], src = <double>[0];
  for (var i = 1; i <= 2000; i++) {
    final r = i * 0.001;
    final s = lensfunSourceRadius(cal, r, corner);
    if (!(s > src.last)) break;
    out.add(r);
    src.add(s);
  }
  if (src.last < 1) return null;
  double corrected(double x) => _interp(x, src, out);

  // 画面边上的点离中心的半径：短边的中点 … 角
  final near = 1 / math.sqrt(aspect * aspect + 1);
  final edge = [for (var i = 0; i < 64; i++) near + (1 - near) * i / 64, 1.0];
  var exact = 0.0;
  for (final e in edge) {
    exact = math.max(exact, e / corrected(e));
  }
  final want = [for (final x in _checkX) exact * corrected(x)];

  // 最小二乘：c0·x + c1·x³ + … + c5·x¹¹ ≈ 校正后的半径
  final normal = List.generate(6, (_) => Float64List(6));
  final rhs = Float64List(6);
  final row = Float64List(6);
  for (final x in _fitX) {
    var p = x;
    for (var i = 0; i < 6; i++) {
      row[i] = p;
      p *= x * x;
    }
    final y = corrected(x);
    for (var i = 0; i < 6; i++) {
      rhs[i] += row[i] * y;
      for (var j = 0; j < 6; j++) {
        normal[i][j] += row[i] * row[j];
      }
    }
  }

  /// k1–k3 都不超过 [limit]、到 [reach] 倍半对角线为止都单调的里面，约束最轻的那一组
  DistortionFit? fit(double limit, double reach) {
    for (final ridge in _ridges) {
      final a = [for (final r in normal) Float64List.fromList(r)];
      for (var i = 1; i < 6; i++) {
        a[i][i] += ridge * _fitX.length;
      }
      final q = _solve(a, rhs);
      if (!(q[0] > 0)) continue;
      final k = [for (var i = 1; i < 6; i++) q[i] / q[0]];
      if (k.take(3).any((v) => v.abs() > limit) || !_monotonic(k, reach)) continue;
      var scale = 0.0;
      for (final e in edge) {
        scale = math.max(scale, 1 / _gain(k, e));
      }
      var error = 0.0;
      for (var i = 0; i < want.length; i++) {
        error = math.max(error, (scale * _checkX[i] * _gain(k, _checkX[i]) - want[i]).abs());
      }
      return DistortionFit(k, scale, error, reach);
    }
    return null;
  }

  // 画面外也会用到（渐变的把手、画到外面的笔画）：先要求到 1.5 倍，鱼眼之类做不到的再退到 1.2 倍
  for (final reach in const [1.5, 1.2]) {
    var best = fit(_sliderLimit, reach);
    if (best == null || best.error > _goodError) {
      final wide = fit(double.infinity, reach);
      if (wide != null && (best == null || wide.error < best.error)) best = wide;
    }
    if (best != null && best.error <= _maxError) return best;
  }
  return null;
}

/// 源图半径 x·[corner] 处的亮度 → 按校正后、没有乘缩放的半径除的 `1 + v1 ρ² + v2 ρ⁴ + v3 ρ⁶`。[corner]：照片的半对角线
/// 是标定的半对角线的几倍；[lensK]：同时用的畸变 k1 … k5（不做畸变时全是 0）
List<double> fitVignetting(List<double> v, {required double corner, required List<double> lensK}) {
  final target = [
    for (final x in _fitX)
      math.max(1 + _even(v, x * corner), 0.1),
  ];
  // 不用换算
  if (corner == 1 && lensK.every((k) => k == 0) && target.every((t) => t > 0.1)) return v;
  // 相对误差最小
  final normal = List.generate(3, (_) => Float64List(3));
  final rhs = Float64List(3);
  final row = Float64List(3);
  for (var n = 0; n < _fitX.length; n++) {
    final rho = _fitX[n] * _gain(lensK, _fitX[n]), r2 = rho * rho;
    row[0] = r2 / target[n];
    row[1] = row[0] * r2;
    row[2] = row[1] * r2;
    final y = (target[n] - 1) / target[n];
    for (var i = 0; i < 3; i++) {
      rhs[i] += row[i] * y;
      for (var j = 0; j < 3; j++) {
        normal[i][j] += row[i] * row[j];
      }
    }
  }
  return _solve(normal, rhs);
}

/// 横向色差 → (红, 蓝) 各一个倍数。和半径有关的两项按面积平均：r 的平均是 0.8 个半对角线，r² 是 2/3。
/// [corner] 见 [lensfunSourceRadius]
(double, double) averageTca(FocalCalibration cal, double corner) {
  final [vr, vb, cr, cb, br, bb] = cal.k;
  double mean(double v, double c, double b) => v + c * 0.8 * corner + b * (2 / 3) * corner * corner;
  return (mean(vr, cr, br), mean(vb, cb, bb));
}

// ── 小工具 ──

/// k[0]·x² + k[1]·x⁴ + …
double _even(List<double> k, double x) {
  final x2 = x * x;
  var s = 0.0;
  for (var i = k.length - 1; i >= 0; i--) {
    s = x2 * (k[i] + s);
  }
  return s;
}

/// `LensPoly.g`
double _gain(List<double> k, double x) => 1 + _even(k, x);

/// 到 [reach] 倍半对角线为止，x·g(x) 的斜率都明显是正的
bool _monotonic(List<double> k, double reach) {
  for (var i = 1; i <= 300; i++) {
    final x = i * reach / 300, x2 = x * x;
    var s = 0.0;
    for (var n = k.length - 1; n >= 0; n--) {
      s = x2 * ((2 * n + 3) * k[n] + s);
    }
    if (!(1 + s > 0.02)) return false;
  }
  return true;
}

/// 线性插值，[xs] 递增；超出两头取头上的值
double _interp(double x, List<double> xs, List<double> ys) {
  if (x <= xs.first) return ys.first;
  if (x >= xs.last) return ys.last;
  var lo = 0, hi = xs.length - 1;
  while (hi - lo > 1) {
    final mid = (lo + hi) >> 1;
    xs[mid] <= x ? lo = mid : hi = mid;
  }
  return ys[lo] + (ys[hi] - ys[lo]) * (x - xs[lo]) / (xs[hi] - xs[lo]);
}

/// 解线性方程组，列主元消元。[a] 会被改掉
Float64List _solve(List<Float64List> a, Float64List b) {
  final n = b.length;
  final x = Float64List.fromList(b);
  for (var c = 0; c < n; c++) {
    var best = c;
    for (var r = c + 1; r < n; r++) {
      if (a[r][c].abs() > a[best][c].abs()) best = r;
    }
    final row = a[c], y = x[c];
    a[c] = a[best];
    a[best] = row;
    x[c] = x[best];
    x[best] = y;
    for (var r = c + 1; r < n; r++) {
      final f = a[r][c] / a[c][c];
      if (f == 0) continue;
      for (var k = c; k < n; k++) {
        a[r][k] -= f * a[c][k];
      }
      x[r] -= f * x[c];
    }
  }
  for (var c = n - 1; c >= 0; c--) {
    for (var k = c + 1; k < n; k++) {
      x[c] -= a[c][k] * x[k];
    }
    x[c] /= a[c][c];
  }
  return x;
}
