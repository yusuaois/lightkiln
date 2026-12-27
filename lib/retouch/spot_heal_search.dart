import 'dart:async';
import 'dart:ffi';
import 'dart:isolate';
import 'dart:math' as math;

import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart';

import '../core/document/stroke.dart';
import '../core/geometry/raster_frame.dart';
import '../core/geometry/vec.dart';
import '../render/tiles/tile_id.dart';
import 'retouch_runtime.dart';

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
/// 剩下的两项非负，所以这样跳过的候选本来也不会被选中，留下来的候选的分数与全部算完时逐位相同。
///
/// 粗搜可以分给几个 worker（[spotHealScoreInIsolates]）：结果与一个 worker 逐位相同，见 [spotHealScore]
Vec2? searchSpotHealOffset({
  required Uint8List rgba,
  required RasterFrame frame,
  required Stroke stroke,
  TileRect? window,
}) => spotHealScore(rgba: rgba, frame: frame, stroke: stroke, window: window).offset;

/// 粗搜的一个候选：（分数，dx，dy），dx、dy 是搜索 frame 的像素
typedef SpotCandidate = (double, int, int);

/// 一次打分的结果
class SpotHealScore {
  /// 选到的偏移（C 像素，源 = 目标 + 偏移）；没有合适的候选时为 null
  final Vec2? offset;

  /// 粗搜的前 5 名，按（分数，扫描的先后）排（测试拿它与原来的实现逐位对照）
  final List<SpotCandidate> coarseTop;

  /// 各段的时间（ms）、worker 数、候选数（性能脚本）
  final Map<String, num> stats;

  const SpotHealScore(this.offset, this.coarseTop, this.stats);
}

/// [searchSpotHealOffset] 的分步版本，在调用它的 isolate 里算完：粗搜的各行偏移（一行 = 一个 dy）分给 [parts] 份
/// （默认按行交错：第 i 行归第 i mod [parts] 份；[assignSeed] 给了时随机分），各份各算各的，再合并。怎么分、分成
/// 几份，结果都与一份时**逐位相同**，只要每一份按全局的扫描顺序（外层 dy、内层 dx）扫它分到的行：
/// - 每一份留它自己的前 5 名，拿它们的第 5 名作界、照「≥」剪：界里的候选都比正在算的这个先遇到，同分时排在它
///   前面，所以剪掉的候选进不了这一份的前 5，更进不了全局的；
/// - 全局的前 5 名一定在各份的前 5 名里，合并时按（分数，dy，dx）排——同分按扫描的先后，与一份时「先遇到的在前」
///   是同一条——取前 5（与各份交来的先后无关）；
/// - 每个候选的分数是同一段代码、同样的累加顺序和类型算出来的，位相同。
///
/// 细化照原来的顺序，一份算。[assignSeed]、[mergeOrder]：测试用（行随机分给各份；各份按这个先后交给合并）。
/// [spotHealScoreInIsolates] 是同一套规则：行按先后一块一块地发给先来要的 worker
SpotHealScore spotHealScore({
  required Uint8List rgba,
  required RasterFrame frame,
  required Stroke stroke,
  TileRect? window,
  int parts = 1,
  @visibleForTesting int? assignSeed,
  @visibleForTesting List<int>? mergeOrder,
}) {
  final sw = Stopwatch()..start();
  final g = _SpotGeometry.of(frame, stroke);
  if (g == null) return const SpotHealScore(null, [], {});
  final input = _ScoreInput.prepare(rgba, frame, g, window);
  if (input == null) return const SpotHealScore(null, [], {});
  final prepUs = sw.elapsedMicroseconds;
  final n = math.max(1, parts);
  final tops = [for (var p = 0; p < n; p++) <SpotCandidate>[]];
  final rnd = assignSeed == null ? null : math.Random(assignSeed);
  for (var row = 0; row < input.fp.rows; row++) {
    _coarseRows(input, row, row + 1, tops[rnd == null ? row % n : rnd.nextInt(n)]);
  }
  final coarseUs = sw.elapsedMicroseconds;
  final top = _mergeTop([for (final p in mergeOrder ?? [for (var p = 0; p < n; p++) p]) tops[p]]);
  final offset = _refine(input, g, top);
  return SpotHealScore(offset, top, _stats(input, n, prepUs, coarseUs, sw.elapsedMicroseconds));
}

/// 在别的 isolate 里打分（界面线程不算）：[rgba] 先拷进原生内存，搜索用的 isolate 和它的 worker 都按地址读，它们都
/// 结束（算完或者出错）之后才释放。亮度、积分图、细节在那边算。[workers] > 1 时粗搜由那么多个 worker isolate 算：
/// 细节图和目标笔画的位图同样放在原生内存里；搜索用的 isolate 只管发活：行按全局的先后一块一块地发给先来要的 worker（动态分，
/// 落在小核上的 worker 少做一些），每个 worker 收到的块是递增的，所以与 [spotHealScore] 的规则相同、结果逐位相同。
/// 一个 worker 出错时搜索带着那个错结束（别的 worker 放走、原生内存照样等它们都结束才放）。[debugFailBand]：测试用，
/// 算到这一带的 worker 抛异常
Future<SpotHealScore> spotHealScoreInIsolates({
  required Uint8List rgba,
  required RasterFrame frame,
  required Stroke stroke,
  TileRect? window,
  int workers = 1,
  @visibleForTesting int? debugFailBand,
  @visibleForTesting Allocator allocator = malloc,
}) async {
  final pixels = allocator<Uint8>(rgba.length);
  try {
    pixels.asTypedList(rgba.length).setAll(0, rgba);
    return await _runCoordinated(pixels.address, rgba.length, frame, stroke, window, workers, debugFailBand);
  } finally {
    allocator.free(pixels);
  }
}

/// 单独一个函数：闭包只带地址过去，不连带调用的地方的像素
Future<SpotHealScore> _runCoordinated(
  int address,
  int length,
  RasterFrame frame,
  Stroke stroke,
  TileRect? window,
  int workers,
  int? failBand,
) => Isolate.run(() => _scoreCoordinated(address, length, frame, stroke, window, workers, failBand));

/// 默认的 worker 数：给界面线程、栅格线程、IO 和 GPU 驱动留出 4 个核，最多 3 个。手机（8 核，大小核）上量过：
/// 1 个 worker 打分 294–343 ms 的那一块，3 个 161–168 ms、4 个 160–285 ms（新起的线程先落在小核上，准备那一段
/// 几乎不随 worker 数变快，粗搜快 2.5–3 倍）
int spotScoreWorkersFor(int cores) => math.max(1, math.min(3, cores - 4));

Future<SpotHealScore> _scoreCoordinated(
  int address,
  int length,
  RasterFrame frame,
  Stroke stroke,
  TileRect? window,
  int workers,
  int? failBand,
) async {
  final rgba = Pointer<Uint8>.fromAddress(address).asTypedList(length);
  if (workers <= 1) return spotHealScore(rgba: rgba, frame: frame, stroke: stroke, window: window);
  final sw = Stopwatch()..start();
  final g = _SpotGeometry.of(frame, stroke);
  if (g == null) return const SpotHealScore(null, [], {});
  final win = window ?? TileRect(0, 0, frame.width, frame.height);
  _checkInput(rgba, win, g);
  final ww = win.width, wh = win.height, len = ww * wh;
  // 两块原生内存在 try 里分配：后一块分配失败时，finally 放掉已经分到的
  Pointer<Double>? detailPtr;
  Pointer<Uint8>? corePtr;
  final helpers = <Future<List<SpotCandidate>>>[];
  final requests = ReceivePort();
  try {
    detailPtr = malloc<Double>(len);
    corePtr = calloc<Uint8>(len);
    final fp = _Footprint.of(frame, g, win, corePtr.asTypedList(len));
    if (fp == null) return const SpotHealScore(null, [], {});
    // 活的编号：0 ≤ t < bands 是准备的第 t 带（细节图的 bandRows 行），bands ≤ t 是粗搜的第 t − bands 块
    // （chunkRows 行偏移）。带全部算完才发粗搜的块（粗搜要读整张细节图）。每个 worker 平均分到 4 带、8 块左右：
    // 块小一点，快的 worker 能多拿
    final bandRows = math.max(16, (wh + workers * 4 - 1) ~/ (workers * 4));
    final bands = (wh + bandRows - 1) ~/ bandRows;
    final chunkRows = math.max(1, fp.rows ~/ (workers * 8));
    final chunks = (fp.rows + chunkRows - 1) ~/ chunkRows;
    var nextBand = 0, bandsDone = 0, nextChunk = 0, prepUs = 0;
    final onBand = <SendPort>{};
    final waiting = <SendPort>[];
    var failed = false;
    void serve(SendPort p) {
      if (failed) {
        p.send(-1);
      } else if (nextBand < bands) {
        onBand.add(p);
        p.send(nextBand++);
      } else if (bandsDone < bands) {
        waiting.add(p);
      } else {
        p.send(nextChunk < chunks ? bands + nextChunk++ : -1);
      }
    }

    requests.listen((m) {
      // 一个 worker 来要活：它手上的那一件做完了
      final p = m as SendPort;
      if (onBand.remove(p) && ++bandsDone == bands) {
        prepUs = sw.elapsedMicroseconds;
        final queued = [...waiting];
        waiting.clear();
        queued.forEach(serve);
      }
      serve(p);
    });
    final job = _PartJob(fp, address, length, detailPtr.address, corePtr.address, g.k, bandRows, bands, chunkRows, requests.sendPort, failBand);
    // 一个 worker 出错退出：它手上的那一带永远算不完，排队等粗搜的 worker 都放走（回 −1），之后来要活的也回 −1——
    // 搜索带着这个错结束，不一直等
    Future<List<SpotCandidate>> watched(Future<List<SpotCandidate>> part) async {
      try {
        return await part;
      } catch (_) {
        failed = true;
        final queued = [...waiting];
        waiting.clear();
        for (final q in queued) {
          q.send(-1);
        }
        rethrow;
      }
    }

    for (var p = 0; p < workers; p++) {
      helpers.add(watched(_runPart(job)));
    }
    final tops = await Future.wait(helpers);
    final coarseUs = sw.elapsedMicroseconds;
    final input = _ScoreInput.of(fp, detailPtr.asTypedList(len), corePtr.asTypedList(len));
    final top = _mergeTop(tops);
    final offset = _refine(input, g, top);
    return SpotHealScore(offset, top, _stats(input, workers, prepUs, coarseUs, sw.elapsedMicroseconds));
  } finally {
    // worker 都结束了（算完或者出错）才放原生内存
    for (final h in helpers) {
      try {
        await h;
      } catch (_) {}
    }
    requests.close();
    if (detailPtr != null) malloc.free(detailPtr);
    if (corePtr != null) calloc.free(corePtr);
  }
}

/// 单独一个函数：闭包只带 [job] 过去（写在 [_scoreCoordinated] 里的话，闭包的上下文可能连带那里别的局部变量）
Future<List<SpotCandidate>> _runPart(_PartJob job) => Isolate.run(job.run);

Map<String, num> _stats(_ScoreInput input, int workers, int prepUs, int coarseUs, int endUs) => {
  'workers': workers,
  'prepMs': prepUs / 1000,
  'coarseMs': (coarseUs - prepUs) / 1000,
  'refineMs': (endUs - coarseUs) / 1000,
  'candidates': input.fp.coarseCount,
  'ringN': input.fp.ring.length,
};

/// 下面的热循环不查下标（[_scoreAt] 等），这两条在这里查：读的像素都在 [win] 这一块里
void _checkInput(Uint8List rgba, TileRect win, _SpotGeometry g) {
  final ww = win.width, wh = win.height;
  if (rgba.length != ww * wh * 4) throw ArgumentError('像素 ${rgba.length ~/ 4} 个，[window] 是 $ww×$wh');
  if (!win.contains(g.window)) throw ArgumentError('[window] $win 没有包住搜索要读的那一块 ${g.window}');
}

/// 一次搜索里只由几何（frame、笔画、那一块）定下来的东西，与像素无关：外包框、目标外一圈、足迹的采样点
final class _Footprint {
  final int w, h, ww, wh;

  /// 笔画连同外一圈的外包框（闭区间，搜索 frame 的像素）
  final int x0, y0, x1, y1;
  final int reach, step;
  final double ext;

  /// 目标外一圈、源笔画连同 halo 内半圈的采样点、源笔画内部的采样点（那一块里的像素下标）
  final Int32List ring, foot, core;

  _Footprint(
    this.w,
    this.h,
    this.ww,
    this.wh,
    this.x0,
    this.y0,
    this.x1,
    this.y1,
    this.reach,
    this.step,
    this.ext,
    this.ring,
    this.foot,
    this.core,
  );

  /// 粗搜的行数（一行 = 一个 dy：−reach、−reach + step……）
  int get rows => (2 * reach) ~/ step + 1;

  /// 粗搜的候选数
  int get coarseCount {
    var c = 0;
    for (var dy = -reach; dy <= reach; dy += step) {
      for (var dx = -reach; dx <= reach; dx += step) {
        if (dx * dx + dy * dy <= reach * reach) c++;
      }
    }
    return c;
  }

  /// 与 6da6d55 的 `searchSpotHealOffset` 里同一串运算；目标笔画的位图写进 [targetCore]（长度 = 那一块的像素数，
  /// 要全是 0）。没有外一圈时为 null（搜不到）
  static _Footprint? of(RasterFrame frame, _SpotGeometry g, TileRect win, Uint8List targetCore) {
    final w = frame.width, h = frame.height;
    final ww = win.width, wh = win.height, wl = win.left, wt = win.top;
    if (targetCore.length != ww * wh) throw ArgumentError('[targetCore] 的长度 ${targetCore.length} ≠ $ww×$wh');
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
    final ext = math.max(bw, bh) / 2;

    // 足迹：目标笔画（d ≤ r，留半个采样步长的余量）的位图；源笔画连同 halo 的内半圈
    // （d ≤ r + halo / 2）的稀疏采样点；源笔画内部（d ≤ r）的稀疏采样点
    final cstep = math.max(1, (r / 3).round());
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
    return _Footprint(
      w,
      h,
      ww,
      wh,
      x0,
      y0,
      x1,
      y1,
      g.reach,
      g.step,
      ext,
      Int32List.fromList(ringList),
      Int32List.fromList(footList),
      Int32List.fromList(coreList),
    );
  }
}

/// 打分要用的全部东西：几何（[fp]）+ 细节图和由它算出来的两样。[detail]、[targetCore] 可以是原生内存上的视图
final class _ScoreInput {
  final _Footprint fp;
  final double ringEnergy;

  /// ringDetail[j] = detail[ring[j]]（同一个值，只是连续放）
  final Float64List ringDetail;
  final Float64List detail;
  final Uint8List targetCore;

  _ScoreInput._(this.fp, this.ringEnergy, this.ringDetail, this.detail, this.targetCore);

  /// 细节图算好之后：外一圈的能量（与 6da6d55 同一个累加顺序）
  factory _ScoreInput.of(_Footprint fp, Float64List detail, Uint8List targetCore) {
    final ring = fp.ring;
    final ringN = ring.length;
    var ringEnergy = 0.0;
    for (var j = 0; j < ringN; j++) {
      final d = detail[ring[j]];
      ringEnergy += d * d;
    }
    ringEnergy /= ringN;
    return _ScoreInput._(fp, ringEnergy, Float64List.fromList([for (var j = 0; j < ringN; j++) detail[ring[j]]]), detail, targetCore);
  }

  /// 在调用的 isolate 里一次算完（与 6da6d55 打分之前的那一段同一串运算）。没有外一圈时为 null（搜不到）
  static _ScoreInput? prepare(Uint8List rgba, RasterFrame frame, _SpotGeometry g, TileRect? window) {
    final win = window ?? TileRect(0, 0, frame.width, frame.height);
    _checkInput(rgba, win, g);
    final ww = win.width, wh = win.height;
    final targetCore = Uint8List(ww * wh);
    final fp = _Footprint.of(frame, g, win, targetCore);
    if (fp == null) return null;
    // 亮度细节：亮度 − 盒式平均（积分图）。亮度按 1/10000 的整数算（2126 R + 7152 G + 722 B），积分图里全是
    // 整数、求和没有舍入：一个像素的细节只取决于它的盒子里的像素。盒子在 frame 的边上截断；[window] 在 frame
    // 里面的那几条边上，离边不到 k 的像素的盒子被 [window] 截断，但那些像素搜索读不到（见 [spotHealSearchWindow]）
    final lum = Float64List(ww * wh);
    _luminance(rgba, lum);
    final integral = Float64List((ww + 1) * (wh + 1));
    _integral(lum, integral, ww, wh);
    final detail = Float64List(ww * wh);
    _detail(lum, integral, detail, ww, wh, g.k);
    return _ScoreInput.of(fp, detail, targetCore);
  }
}

// 准备的热循环（与 6da6d55 同一串运算，只是不查下标、不用泛型的 max / min：长度在调用的地方定好、查过）

@pragma('vm:unsafe:no-bounds-checks')
void _luminance(Uint8List rgba, Float64List lum) {
  final n = lum.length;
  for (var i = 0; i < n; i++) {
    lum[i] = (2126 * rgba[i * 4] + 7152 * rgba[i * 4 + 1] + 722 * rgba[i * 4 + 2]).toDouble();
  }
}

@pragma('vm:unsafe:no-bounds-checks')
void _integral(Float64List lum, Float64List integral, int ww, int wh) {
  final iw = ww + 1;
  for (var y = 0; y < wh; y++) {
    var row = 0.0;
    final li = y * ww, above = y * iw + 1, at = (y + 1) * iw + 1;
    for (var x = 0; x < ww; x++) {
      row += lum[li + x];
      integral[at + x] = integral[above + x] + row;
    }
  }
}

@pragma('vm:unsafe:no-bounds-checks')
void _detail(Float64List lum, Float64List integral, Float64List det, int ww, int wh, int k) {
  final iw = ww + 1;
  for (var y = 0; y < wh; y++) {
    final ya = y - k < 0 ? 0 : y - k, yb = y + k + 1 > wh ? wh : y + k + 1;
    final ra = ya * iw, rb = yb * iw;
    for (var x = 0; x < ww; x++) {
      final xa = x - k < 0 ? 0 : x - k, xb = x + k + 1 > ww ? ww : x + k + 1;
      final sum = integral[rb + xb] - integral[ra + xb] - integral[rb + xa] + integral[ra + xa];
      final area = (xb - xa) * (yb - ya);
      det[y * ww + x] = (lum[y * ww + x] * area - sum) / (10000.0 * area);
    }
  }
}

/// 细节图的第 [start] 到 [end] 行（不含），只用这几行上下各 k 行的像素：亮度、积分图都只在这一带里算（积分图的
/// 原点在这一带的第一行）。逐位等于整幅算的同几行：盒子里的和是整数，积分图里的值都是不超过 2^53 的整数、加减都
/// 没有舍入，与积分图从哪一行起算无关；之后的运算与 [_detail] 相同
void _detailBand(Uint8List rgba, Float64List det, int ww, int wh, int k, int start, int end) {
  if (rgba.length != ww * wh * 4 || det.length != ww * wh || start < 0 || end > wh || start >= end) {
    throw ArgumentError('细节图的一带：$start–$end 行，$ww×$wh');
  }
  final r0 = start - k < 0 ? 0 : start - k, r1 = end + k > wh ? wh : end + k;
  final rows = r1 - r0;
  final lum = Float64List(ww * rows);
  _luminance(Uint8List.sublistView(rgba, r0 * ww * 4, r1 * ww * 4), lum);
  final integral = Float64List((ww + 1) * (rows + 1));
  _integral(lum, integral, ww, rows);
  _detailRows(lum, integral, det, ww, wh, k, start, end, r0);
}

@pragma('vm:unsafe:no-bounds-checks')
void _detailRows(Float64List lum, Float64List integral, Float64List det, int ww, int wh, int k, int start, int end, int r0) {
  final iw = ww + 1;
  for (var y = start; y < end; y++) {
    final ya = y - k < 0 ? 0 : y - k, yb = y + k + 1 > wh ? wh : y + k + 1;
    final ra = (ya - r0) * iw, rb = (yb - r0) * iw, li = (y - r0) * ww;
    for (var x = 0; x < ww; x++) {
      final xa = x - k < 0 ? 0 : x - k, xb = x + k + 1 > ww ? ww : x + k + 1;
      final sum = integral[rb + xb] - integral[ra + xb] - integral[rb + xa] + integral[ra + xa];
      final area = (xb - xa) * (yb - ya);
      det[y * ww + x] = (lum[li + x] * area - sum) / (10000.0 * area);
    }
  }
}

/// 测试：细节图整幅算（[bandRows] 为 null）或者按 [bandRows] 行一带分开算
@visibleForTesting
Float64List spotDetailForTest(Uint8List rgba, int ww, int wh, int k, {int? bandRows}) {
  final det = Float64List(ww * wh);
  if (bandRows == null) {
    final lum = Float64List(ww * wh);
    _luminance(rgba, lum);
    final integral = Float64List((ww + 1) * (wh + 1));
    _integral(lum, integral, ww, wh);
    _detail(lum, integral, det, ww, wh, k);
  } else {
    for (var s = 0; s < wh; s += bandRows) {
      _detailBand(rgba, det, ww, wh, k, s, math.min(wh, s + bandRows));
    }
  }
  return det;
}

/// 一个 worker：向 [dispatch] 要活（回 −1 时没有了），准备的一带写进原生内存里的细节图，粗搜的块并进自己的前 5 名。
/// [_Footprint] 随消息复制过去（几个小数组），像素、细节图、目标笔画的位图按地址读写
final class _PartJob {
  final _Footprint fp;
  final int rgbaAddress, rgbaLength, detailAddress, targetCoreAddress;
  final int k, bandRows, bands, chunkRows;
  final SendPort dispatch;

  /// 测试：算到这一带时抛异常（一个 worker 出错退出）
  final int? failBand;

  _PartJob(
    this.fp,
    this.rgbaAddress,
    this.rgbaLength,
    this.detailAddress,
    this.targetCoreAddress,
    this.k,
    this.bandRows,
    this.bands,
    this.chunkRows,
    this.dispatch,
    this.failBand,
  );

  Future<List<SpotCandidate>> run() async {
    final len = fp.ww * fp.wh;
    final rgba = Pointer<Uint8>.fromAddress(rgbaAddress).asTypedList(rgbaLength);
    final detail = Pointer<Double>.fromAddress(detailAddress).asTypedList(len);
    final targetCore = Pointer<Uint8>.fromAddress(targetCoreAddress).asTypedList(len);
    _ScoreInput? input;
    final replies = ReceivePort();
    final it = StreamIterator<Object?>(replies);
    final top = <SpotCandidate>[];
    try {
      while (true) {
        dispatch.send(replies.sendPort);
        if (!await it.moveNext()) break;
        final t = it.current! as int;
        if (t < 0) break;
        if (t < bands) {
          if (t == failBand) throw StateError('debugFailBand $t');
          _detailBand(rgba, detail, fp.ww, fp.wh, k, t * bandRows, math.min((t + 1) * bandRows, fp.wh));
        } else {
          // 细节图全部算完才会发到这里
          input ??= _ScoreInput.of(fp, detail, targetCore);
          final c = t - bands;
          _coarseRows(input, c * chunkRows, math.min((c + 1) * chunkRows, fp.rows), top);
        }
      }
    } finally {
      await it.cancel();
      replies.close();
    }
    return top;
  }
}

/// 候选 (dx, dy) 的分数；不合格（出了图、压在目标上）时为 null。分数不可能小于 [limit] 时也是 null（调用方只关心
/// 比 [limit] 小的）。与 6da6d55 的 `score` 同一串运算、同样的累加顺序，分数逐位相同；不同只在两处跳过：
/// - 平移之后的外包框与原来的外包框不相交时不逐点查足迹（目标笔画的位图只在外包框里为 1，查也查不到）；
/// - 早停每 16 个外圈像素看一次，比较的是一个算好的门槛：门槛乘了 (1 + 1e-9)，`ssd ≥ 门槛` 时 6da6d55 的
///   `ssd / ringN * near ≥ limit` 一定成立（这里只会比它剪得少，不会多），跳过的候选本来就进不了。
///
/// 不查下标：读的像素是外包框平移 (dx, dy)，在图内、|dx|、|dy| ≤ reach + step（粗搜和细化的候选都是）时都在那一块里
/// （[spotHealSearchWindow] 四边各留了 reach + step + k；[_ScoreInput.prepare] 查过那一块包住它）
@pragma('vm:unsafe:no-bounds-checks')
double? _scoreAt(_ScoreInput s, int dx, int dy, double limit) {
  final fp = s.fp;
  final x0 = fp.x0, y0 = fp.y0, x1 = fp.x1, y1 = fp.y1;
  final most = fp.reach + fp.step;
  if (dx > most || -dx > most || dy > most || -dy > most) return null;
  // 源区域（含外圈）在图内，且不与目标区域重叠
  if (x0 + dx < 0 || y0 + dy < 0 || x1 + dx >= fp.w || y1 + dy >= fp.h) return null;
  final shift = dy * fp.ww + dx;
  if ((dx < 0 ? -dx : dx) <= x1 - x0 && (dy < 0 ? -dy : dy) <= y1 - y0) {
    final foot = fp.foot, targetCore = s.targetCore;
    for (var j = 0; j < foot.length; j++) {
      if (targetCore[foot[j] + shift] != 0) return null;
    }
  }
  // 平均 SSD + 超出的内部能量，近处略优先
  final far = math.sqrt((dx * dx + dy * dy).toDouble());
  final near = 1 + 0.02 * far / fp.ext;
  final ring = fp.ring, ringDetail = s.ringDetail, detail = s.detail;
  final ringN = ring.length;
  final stop = limit == double.infinity ? double.infinity : limit * ringN / near * (1 + 1e-9);
  var ssd = 0.0;
  for (var j = 0; j < ringN; j++) {
    final d = ringDetail[j] - detail[ring[j] + shift];
    ssd += d * d;
    if ((j & 15) == 15 && ssd >= stop) return null;
  }
  final core = fp.core;
  final coreN = core.length;
  var energy = 0.0;
  for (var j = 0; j < coreN; j++) {
    final d = detail[core[j] + shift];
    energy += d * d;
  }
  energy /= coreN;
  return (ssd / ringN + math.max(0.0, energy - s.ringEnergy)) * near;
}

/// 粗搜第 [rowStart] 到 [rowEnd] 行（不含；第 i 行 dy = −reach + i·step，一行里 dx 从小到大，与 6da6d55 的扫描顺序
/// 相同）的候选并进 [top]（这一份到现在的前 5 名，按（分数，遇到的先后）排）。一份的各行要按先后交进来
void _coarseRows(_ScoreInput s, int rowStart, int rowEnd, List<SpotCandidate> top) {
  final reach = s.fp.reach, step = s.fp.step;
  for (var row = rowStart; row < rowEnd; row++) {
    final dy = -reach + row * step;
    for (var dx = -reach; dx <= reach; dx += step) {
      if (dx * dx + dy * dy > reach * reach) continue;
      final full = top.length == 5;
      final sc = _scoreAt(s, dx, dy, full ? top.last.$1 : double.infinity);
      // 与第 5 名同分的排在它后面（后遇到的）
      if (sc == null || (full && sc >= top.last.$1)) continue;
      var at = top.length;
      while (at > 0 && top[at - 1].$1 > sc) {
        at--;
      }
      top.insert(at, (sc, dx, dy));
      if (top.length > 5) top.removeLast();
    }
  }
}

/// 各份的前 5 名合并成全局的前 5 名：按（分数，dy，dx）排——同分时按扫描的先后（外层 dy、内层 dx），与一份时
/// 「先遇到的在前」相同。与各份交来的先后无关
List<SpotCandidate> _mergeTop(List<List<SpotCandidate>> tops) {
  final all = [for (final t in tops) ...t];
  all.sort((a, b) {
    final c = a.$1.compareTo(b.$1);
    if (c != 0) return c;
    final y = a.$3.compareTo(b.$3);
    return y != 0 ? y : a.$2.compareTo(b.$2);
  });
  return all.length > 5 ? all.sublist(0, 5) : all;
}

/// 在粗搜最好的 5 个候选周围按 1 像素细化（与 6da6d55 同一个顺序：候选按排名，各自 dy、dx 从小到大；比现在最好的
/// 严格小才换）。没有候选时为 null
Vec2? _refine(_ScoreInput s, _SpotGeometry g, List<SpotCandidate> top) {
  if (top.isEmpty) return null;
  final step = s.fp.step;
  var best = top.first;
  for (final (_, cx, cy) in top) {
    for (var dy = cy - step; dy <= cy + step; dy++) {
      for (var dx = cx - step; dx <= cx + step; dx++) {
        final sc = _scoreAt(s, dx, dy, best.$1);
        if (sc != null && sc < best.$1) best = (sc, dx, dy);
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
TileRect? spotHealSearchWindow(RasterFrame frame, Stroke stroke) => _SpotGeometry.of(frame, stroke)?.window;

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
