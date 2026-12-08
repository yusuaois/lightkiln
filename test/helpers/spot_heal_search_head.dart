import 'dart:math' as math;
import 'dart:typed_data';

import 'package:e4pix/core/document/stroke.dart';
import 'package:e4pix/core/geometry/raster_frame.dart';
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/retouch/retouch_runtime.dart';

/// 污点修复的自动选源（§3.1.8 `resolveOnCommit`，§3.5.16 决定 C）：在这一笔下面的 retouched 图
/// （低分辨率读回，[rgba] 覆盖 [frame]）上搜索取样偏移，返回偏移（C 像素，源 = 目标 + 偏移）。
///
/// 打分 =（「目标外一圈」与「候选外一圈」**亮度细节**的平均 SSD + 源笔画内部细节能量超出目标外一圈
/// 的部分）×（1 + 0.02·距离 / 外包半径）。亮度细节 = 亮度减去半径约一个笔尖的盒式平均：修复的
/// 边界颜色由膜对齐（`heal.frag` 的 M_T − M_S），背景的颜色渐变不该影响选源，细线、纹理要对齐。
/// 内部能量那一项：外一圈相似、内部却有枝条、叶片这类强纹理的位置不选（修复会把源内部的纹理整个
/// 带过去，平滑区域里就是一串碎点，5c 手测 C4）。
///
/// 候选要求：源笔画连同它外一圈的内半圈（修复的 halo 的一半；求源的膜 M_S 时主要由这一圈决定）
/// 不压在目标笔画上，按笔画足迹（到折线的距离）判断。以前按外包框判断，斜的长笔画外包框很大，
/// 只能选很远的地方（实测左塔尖那一笔选到 1050 px 外）；源的外一圈压在瑕疵上时 S + M_T − M_S 会把
/// 瑕疵反着带进来。要求整个 halo 都让开时，紧挨着的平行位置常被排除（左塔尖那一笔又回到 1050 px），
/// 而 halo 外半圈对膜的影响很小（淡斑测试里看不到鬼影）
///
/// 两级搜索：先在半径 `max(8·外包, 64 px)` 的圆里按半个笔尖半径的步长遍历全部偏移（周期性的纹理，
/// 例如网格，能找到对齐的位置），再在最好的 5 个候选周围按 1 像素细化。纯函数、确定性：
/// 同样的输入总是选同一个偏移（同分时取先遇到的），选定后写回文档（`SpotHealData.offset`），
/// 以后渲染不再搜索。没有合适的候选时返回 null
Vec2? searchSpotHealOffsetHead({
  required Uint8List rgba,
  required RasterFrame frame,
  required Stroke stroke,
}) {
  final w = frame.width, h = frame.height;
  final sx = frame.width / frame.extent.width;
  final sy = frame.height / frame.extent.height;
  final pts = [
    for (var i = 0; i < stroke.points.length; i++)
      Vec2(frame.toPixelX(stroke.points.x(i)), frame.toPixelY(stroke.points.y(i))),
  ];
  if (pts.isEmpty) return null;
  final r = math.max(1.0, stroke.radius * math.sqrt(sx * sy));
  final band = math.max(2.0, 0.5 * r);
  // 修复的 halo（源的膜从这一圈求）
  final halo = healHalo(stroke) * math.sqrt(sx * sy);

  double distToPolyline(double x, double y) {
    final p = Vec2(x, y);
    if (pts.length == 1) return (p - pts[0]).length;
    var best = double.infinity;
    for (var i = 0; i + 1 < pts.length; i++) {
      final a = pts[i], ab = pts[i + 1] - a;
      final l2 = ab.dot(ab);
      final t = l2 == 0 ? 0.0 : ((p - a).dot(ab) / l2).clamp(0.0, 1.0);
      best = math.min(best, (p - (a + ab * t)).length);
    }
    return best;
  }

  var minX = double.infinity, minY = double.infinity;
  var maxX = double.negativeInfinity, maxY = double.negativeInfinity;
  for (final p in pts) {
    minX = math.min(minX, p.x);
    minY = math.min(minY, p.y);
    maxX = math.max(maxX, p.x);
    maxY = math.max(maxY, p.y);
  }
  final pad = r + math.max(band, halo);
  final x0 = math.max(0, (minX - pad).floor()), y0 = math.max(0, (minY - pad).floor());
  final x1 = math.min(w - 1, (maxX + pad).ceil()), y1 = math.min(h - 1, (maxY + pad).ceil());
  // 目标外一圈（搜索图的像素索引）
  final ring = <int>[];
  for (var y = y0; y <= y1; y++) {
    for (var x = x0; x <= x1; x++) {
      final d = distToPolyline(pixelCenter(x), pixelCenter(y));
      if (d > r && d <= r + band) ring.add(y * w + x);
    }
  }
  if (ring.isEmpty) return null;
  // 亮度细节：亮度 − 盒式平均（积分图）
  final k = math.max(1, r.round());
  final lum = Float64List(w * h);
  for (var i = 0; i < w * h; i++) {
    lum[i] = 0.2126 * rgba[i * 4] + 0.7152 * rgba[i * 4 + 1] + 0.0722 * rgba[i * 4 + 2];
  }
  final integral = Float64List((w + 1) * (h + 1));
  for (var y = 0; y < h; y++) {
    var row = 0.0;
    for (var x = 0; x < w; x++) {
      row += lum[y * w + x];
      integral[(y + 1) * (w + 1) + x + 1] = integral[y * (w + 1) + x + 1] + row;
    }
  }
  final detail = Float64List(w * h);
  for (var y = 0; y < h; y++) {
    final ya = math.max(0, y - k), yb = math.min(h, y + k + 1);
    for (var x = 0; x < w; x++) {
      final xa = math.max(0, x - k), xb = math.min(w, x + k + 1);
      final sum = integral[yb * (w + 1) + xb] - integral[ya * (w + 1) + xb] -
          integral[yb * (w + 1) + xa] + integral[ya * (w + 1) + xa];
      detail[y * w + x] = lum[y * w + x] - sum / ((xb - xa) * (yb - ya));
    }
  }
  var ringEnergy = 0.0;
  for (final i in ring) {
    ringEnergy += detail[i] * detail[i];
  }
  ringEnergy /= ring.length;
  final bw = x1 - x0 + 1, bh = y1 - y0 + 1;
  final ext = math.max(bw, bh) / 2;

  // 足迹：目标笔画（d ≤ r，留半个采样步长的余量）的位图；源笔画连同 halo 的内半圈
  // （d ≤ r + halo / 2）的稀疏采样点；源笔画内部（d ≤ r）的稀疏采样点
  final cstep = math.max(1, (r / 3).round());
  final targetCore = Uint8List(w * h);
  final sourceFoot = <int>[];
  final coreSamples = <int>[];
  for (var y = y0; y <= y1; y++) {
    for (var x = x0; x <= x1; x++) {
      final d = distToPolyline(pixelCenter(x), pixelCenter(y));
      final i = y * w + x;
      if (d <= r + cstep / 2) targetCore[i] = 1;
      final sampled = (x - x0) % cstep == 0 && (y - y0) % cstep == 0;
      if (sampled && d <= r + halo / 2) sourceFoot.add(i);
      if (sampled && d <= r) coreSamples.add(i);
    }
  }
  if (coreSamples.isEmpty) {
    // 很小的笔画：采样网格没落在里面，用起点所在的像素
    final px = pts.first.x.floor().clamp(0, w - 1), py = pts.first.y.floor().clamp(0, h - 1);
    coreSamples.add(py * w + px);
  }

  double? score(int dx, int dy) {
    // 源区域（含外圈）在图内，且不与目标区域重叠
    if (x0 + dx < 0 || y0 + dy < 0 || x1 + dx >= w || y1 + dy >= h) return null;
    final shift = dy * w + dx;
    for (final i in sourceFoot) {
      if (targetCore[i + shift] != 0) return null;
    }
    var ssd = 0.0;
    for (final i in ring) {
      final d = detail[i] - detail[i + shift];
      ssd += d * d;
    }
    var energy = 0.0;
    for (final i in coreSamples) {
      energy += detail[i + shift] * detail[i + shift];
    }
    energy /= coreSamples.length;
    // 平均 SSD + 超出的内部能量，近处略优先
    final dist = math.sqrt((dx * dx + dy * dy).toDouble());
    return (ssd / ring.length + math.max(0.0, energy - ringEnergy)) * (1 + 0.02 * dist / ext);
  }

  final reach = math.max(8 * ext, 64.0).round();
  final step = math.max(1, (r / 2).round());
  final coarse = <(double, int, int)>[];
  for (var dy = -reach; dy <= reach; dy += step) {
    for (var dx = -reach; dx <= reach; dx += step) {
      if (dx * dx + dy * dy > reach * reach) continue;
      final s = score(dx, dy);
      if (s != null) coarse.add((s, dx, dy));
    }
  }
  if (coarse.isEmpty) return null;
  // 稳定排序：同分保持遍历顺序
  final order = List.generate(coarse.length, (i) => i)
    ..sort((a, b) {
      final c = coarse[a].$1.compareTo(coarse[b].$1);
      return c != 0 ? c : a.compareTo(b);
    });
  var best = coarse[order.first];
  for (final idx in order.take(5)) {
    final (_, cx, cy) = coarse[idx];
    for (var dy = cy - step; dy <= cy + step; dy++) {
      for (var dx = cx - step; dx <= cx + step; dx++) {
        final s = score(dx, dy);
        if (s != null && s < best.$1) best = (s, dx, dy);
      }
    }
  }
  return Vec2(best.$2 / sx, best.$3 / sy);
}
