// 6da6d55 的 `searchSpotHealOffset`（lib/retouch/spot_heal_search.dart）原样留在这里作参照：打分改成多个 worker 之后，
// 选到的偏移和粗搜的前 5 名（位置、分数的原始位、先后）都要与它逐位相同（test/retouch/spot_heal_parallel_test.dart）。
// 与原文件的不同只有三处：import 改成 package 路径；两个公开函数的名字加了后缀 `At6da6d55`；多一个参数 [onCoarseTop]，
// 粗搜做完时把前 5 名（分数，dx，dy）交出来。不要改这里的算法。

import 'dart:math' as math;
import 'dart:typed_data';

import 'package:e4pix/core/document/stroke.dart';
import 'package:e4pix/core/geometry/raster_frame.dart';
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/render/tiles/tile_id.dart';
import 'package:e4pix/retouch/retouch_runtime.dart';

/// 污点修复的自动选源（§3.1.8 `resolveOnCommit`，§3.5.16 决定 C）：在这一笔下面的 retouched 图
/// （低分辨率读回）上搜索取样偏移，返回偏移（C 像素，源 = 目标 + 偏移）。
///
/// [rgba] 是搜索的 [frame] 里 [window] 那一块的像素（[window] 不给时是整个 frame）。搜索只读笔画周围的一块
/// （[spotHealSearchWindow]）：[window] 包住它就行，给整幅和只给这一块**选到的偏移、算出来的分数逐位相同**
/// （亮度细节用整数求和：一个像素的值只取决于它周围盒子里的像素，与这一块从哪里起算无关）。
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
/// 以后渲染不再搜索。没有合适的候选时返回 null。
///
/// 一个候选算到一半、分数已经不可能进前 5（细化时：不可能比现在最好的更好）就不再算下去：SSD 只增不减，
/// 剩下的两项非负，所以这样跳过的候选本来也不会被选中，留下来的候选的分数与全部算完时逐位相同
Vec2? searchSpotHealOffsetAt6da6d55({
  required Uint8List rgba,
  required RasterFrame frame,
  required Stroke stroke,
  TileRect? window,
  void Function(List<(double, int, int)> top)? onCoarseTop,
}) {
  final g = _SpotGeometry.of(frame, stroke);
  if (g == null) return null;
  final w = frame.width, h = frame.height;
  final win = window ?? TileRect(0, 0, w, h);
  final ww = win.width, wh = win.height, wl = win.left, wt = win.top;
  assert(rgba.length == ww * wh * 4, '像素 ${rgba.length ~/ 4} 个，[window] 是 $ww×$wh');
  assert(win.contains(g.window), '[window] $win 没有包住搜索要读的那一块 ${g.window}');
  final x0 = g.x0, y0 = g.y0, x1 = g.x1, y1 = g.y1;
  final r = g.r, band = g.band, halo = g.halo;

  // 外包框里每个像素到折线的距离
  final bw = x1 - x0 + 1, bh = y1 - y0 + 1;
  final dist = Float64List(bw * bh);
  for (var y = y0; y <= y1; y++) {
    for (var x = x0; x <= x1; x++) {
      dist[(y - y0) * bw + (x - x0)] = g.distToPolyline(pixelCenter(x), pixelCenter(y));
    }
  }
  // 目标外一圈（这一块里的像素下标）
  final ringList = <int>[];
  for (var y = y0; y <= y1; y++) {
    for (var x = x0; x <= x1; x++) {
      final d = dist[(y - y0) * bw + (x - x0)];
      if (d > r && d <= r + band) ringList.add((y - wt) * ww + (x - wl));
    }
  }
  if (ringList.isEmpty) return null;
  final ring = Int32List.fromList(ringList);

  // 亮度细节：亮度 − 盒式平均（积分图）。亮度按 1/10000 的整数算（2126 R + 7152 G + 722 B），积分图里全是
  // 整数、求和没有舍入：一个像素的细节只取决于它的盒子里的像素。盒子在 frame 的边上截断；[window] 在 frame
  // 里面的那几条边上，离边不到 k 的像素的盒子被 [window] 截断，但那些像素搜索读不到（见 [spotHealSearchWindow]）
  final k = g.k;
  final lum = Float64List(ww * wh);
  for (var i = 0; i < ww * wh; i++) {
    lum[i] = (2126 * rgba[i * 4] + 7152 * rgba[i * 4 + 1] + 722 * rgba[i * 4 + 2]).toDouble();
  }
  final iw = ww + 1;
  final integral = Float64List(iw * (wh + 1));
  for (var y = 0; y < wh; y++) {
    var row = 0.0;
    for (var x = 0; x < ww; x++) {
      row += lum[y * ww + x];
      integral[(y + 1) * iw + x + 1] = integral[y * iw + x + 1] + row;
    }
  }
  final detail = Float64List(ww * wh);
  for (var y = 0; y < wh; y++) {
    final ya = math.max(0, y - k), yb = math.min(wh, y + k + 1);
    for (var x = 0; x < ww; x++) {
      final xa = math.max(0, x - k), xb = math.min(ww, x + k + 1);
      final sum = integral[yb * iw + xb] - integral[ya * iw + xb] - integral[yb * iw + xa] + integral[ya * iw + xa];
      final area = (xb - xa) * (yb - ya);
      detail[y * ww + x] = (lum[y * ww + x] * area - sum) / (10000.0 * area);
    }
  }
  final ringN = ring.length;
  var ringEnergy = 0.0;
  for (var j = 0; j < ringN; j++) {
    final d = detail[ring[j]];
    ringEnergy += d * d;
  }
  ringEnergy /= ringN;
  final ext = math.max(bw, bh) / 2;

  // 足迹：目标笔画（d ≤ r，留半个采样步长的余量）的位图；源笔画连同 halo 的内半圈
  // （d ≤ r + halo / 2）的稀疏采样点；源笔画内部（d ≤ r）的稀疏采样点
  final cstep = math.max(1, (r / 3).round());
  final targetCore = Uint8List(ww * wh);
  final footList = <int>[];
  final coreList = <int>[];
  for (var y = y0; y <= y1; y++) {
    for (var x = x0; x <= x1; x++) {
      final d = dist[(y - y0) * bw + (x - x0)];
      final i = (y - wt) * ww + (x - wl);
      if (d <= r + cstep / 2) targetCore[i] = 1;
      final sampled = (x - x0) % cstep == 0 && (y - y0) % cstep == 0;
      if (sampled && d <= r + halo / 2) footList.add(i);
      if (sampled && d <= r) coreList.add(i);
    }
  }
  if (coreList.isEmpty) {
    // 很小的笔画：采样网格没落在里面，用起点所在的像素
    final px = g.firstX.floor().clamp(0, w - 1), py = g.firstY.floor().clamp(0, h - 1);
    coreList.add((py - wt) * ww + (px - wl));
  }
  final foot = Int32List.fromList(footList);
  final core = Int32List.fromList(coreList);
  final coreN = core.length;

  // 候选 (dx, dy) 的分数；不合格（出了图、压在目标上）时为 null。分数不可能小于 [limit] 时也是 null
  // （调用方只关心比 [limit] 小的）
  double? score(int dx, int dy, double limit) {
    // 源区域（含外圈）在图内，且不与目标区域重叠
    if (x0 + dx < 0 || y0 + dy < 0 || x1 + dx >= w || y1 + dy >= h) return null;
    final shift = dy * ww + dx;
    for (var j = 0; j < foot.length; j++) {
      if (targetCore[foot[j] + shift] != 0) return null;
    }
    // 平均 SSD + 超出的内部能量，近处略优先
    final far = math.sqrt((dx * dx + dy * dy).toDouble());
    final near = 1 + 0.02 * far / ext;
    var ssd = 0.0;
    for (var j = 0; j < ringN; j++) {
      final i = ring[j];
      final d = detail[i] - detail[i + shift];
      ssd += d * d;
      if ((j & 63) == 63 && ssd / ringN * near >= limit) return null;
    }
    var energy = 0.0;
    for (var j = 0; j < coreN; j++) {
      final d = detail[core[j] + shift];
      energy += d * d;
    }
    energy /= coreN;
    return (ssd / ringN + math.max(0.0, energy - ringEnergy)) * near;
  }

  // 粗搜：最好的 5 个，按（分数，遇到的先后）排
  final reach = g.reach, step = g.step;
  final top = <(double, int, int)>[];
  for (var dy = -reach; dy <= reach; dy += step) {
    for (var dx = -reach; dx <= reach; dx += step) {
      if (dx * dx + dy * dy > reach * reach) continue;
      final full = top.length == 5;
      final s = score(dx, dy, full ? top.last.$1 : double.infinity);
      // 与第 5 名同分的排在它后面（后遇到的）
      if (s == null || (full && s >= top.last.$1)) continue;
      var at = top.length;
      while (at > 0 && top[at - 1].$1 > s) {
        at--;
      }
      top.insert(at, (s, dx, dy));
      if (top.length > 5) top.removeLast();
    }
  }
  onCoarseTop?.call(List.of(top));
  if (top.isEmpty) return null;
  var best = top.first;
  for (final (_, cx, cy) in top) {
    for (var dy = cy - step; dy <= cy + step; dy++) {
      for (var dx = cx - step; dx <= cx + step; dx++) {
        final s = score(dx, dy, best.$1);
        if (s != null && s < best.$1) best = (s, dx, dy);
      }
    }
  }
  return Vec2(best.$2 / g.sx, best.$3 / g.sy);
}

/// [searchSpotHealOffset] 在 [frame] 上搜 [stroke] 的源点时要读的那一块（frame 的像素矩形）；没有可搜的
/// （笔画没有点）时为 null。
///
/// = 笔画连同外一圈的外包框，四边各外扩「搜索的半径 + 细化的一步 + 亮度细节的盒子半径」，截到 frame 之内。
/// 候选偏移不超过搜索的半径（细化时再多一步），读的像素都在外包框平移这么多的范围里；它们的盒子再往外 k 个像素
TileRect? spotHealSearchWindowAt6da6d55(RasterFrame frame, Stroke stroke) => _SpotGeometry.of(frame, stroke)?.window;

/// 一次搜索里由 frame 和笔画定下来的量（搜索的像素坐标）
class _SpotGeometry {
  final double sx, sy;

  /// 折线的顶点、各段的方向和长度平方
  final Float64List px, py;
  final double r, band, halo;

  /// 笔画连同外一圈的外包框（闭区间，截到 frame 之内）
  final int x0, y0, x1, y1;
  final int k, reach, step;
  final TileRect window;

  _SpotGeometry._(
    this.sx,
    this.sy,
    this.px,
    this.py,
    this.r,
    this.band,
    this.halo,
    this.x0,
    this.y0,
    this.x1,
    this.y1,
    this.k,
    this.reach,
    this.step,
    this.window,
  );

  double get firstX => px[0];
  double get firstY => py[0];

  static _SpotGeometry? of(RasterFrame frame, Stroke stroke) {
    final w = frame.width, h = frame.height;
    final sx = frame.width / frame.extent.width;
    final sy = frame.height / frame.extent.height;
    final n = stroke.points.length;
    if (n == 0) return null;
    final px = Float64List(n), py = Float64List(n);
    var minX = double.infinity, minY = double.infinity;
    var maxX = double.negativeInfinity, maxY = double.negativeInfinity;
    for (var i = 0; i < n; i++) {
      final x = px[i] = frame.toPixelX(stroke.points.x(i));
      final y = py[i] = frame.toPixelY(stroke.points.y(i));
      minX = math.min(minX, x);
      minY = math.min(minY, y);
      maxX = math.max(maxX, x);
      maxY = math.max(maxY, y);
    }
    final r = math.max(1.0, stroke.radius * math.sqrt(sx * sy));
    final band = math.max(2.0, 0.5 * r);
    // 修复的 halo（源的膜从这一圈求）
    final halo = healHalo(stroke) * math.sqrt(sx * sy);
    final pad = r + math.max(band, halo);
    final x0 = math.max(0, (minX - pad).floor()), y0 = math.max(0, (minY - pad).floor());
    final x1 = math.min(w - 1, (maxX + pad).ceil()), y1 = math.min(h - 1, (maxY + pad).ceil());
    final k = math.max(1, r.round());
    final ext = math.max(x1 - x0 + 1, y1 - y0 + 1) / 2;
    final reach = math.max(8 * ext, 64.0).round();
    final step = math.max(1, (r / 2).round());
    final m = reach + step + k;
    final window = TileRect(
      math.max(0, x0 - m),
      math.max(0, y0 - m),
      math.min(w, x1 + m + 1),
      math.min(h, y1 + m + 1),
    );
    return _SpotGeometry._(sx, sy, px, py, r, band, halo, x0, y0, x1, y1, k, reach, step, window);
  }

  /// 像素中心 (x, y) 到折线的距离（与按 [Vec2] 写的同一串运算，只是不分配对象）
  double distToPolyline(double x, double y) {
    final n = px.length;
    if (n == 1) {
      final ux = x - px[0], uy = y - py[0];
      return math.sqrt(ux * ux + uy * uy);
    }
    var best = double.infinity;
    for (var i = 0; i + 1 < n; i++) {
      final ax = px[i], ay = py[i];
      final abx = px[i + 1] - ax, aby = py[i + 1] - ay;
      final l2 = abx * abx + aby * aby;
      final t = l2 == 0 ? 0.0 : (((x - ax) * abx + (y - ay) * aby) / l2).clamp(0.0, 1.0);
      final ux = x - (ax + abx * t), uy = y - (ay + aby * t);
      best = math.min(best, math.sqrt(ux * ux + uy * uy));
    }
    return best;
  }
}
