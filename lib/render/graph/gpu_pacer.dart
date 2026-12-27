import 'dart:async';
import 'dart:collection';
import 'dart:developer' show Timeline;
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';

/// 按帧限量（阶段 6 子步骤 h）：限制**任何时刻积在 GPU 队列里、还没做完的渲染工作**。
///
/// **为什么需要**：Impeller 上 `Picture.toImage` 返回时命令只是提交了，GPU 还没有执行。提交比执行快的时候
/// （一张带几百次笔画 draw 的覆盖率画布），没做完的工作在 GPU 的队列里越积越多，这期间出的帧要等它们全部做完才能
/// 上屏：2304FPN6DC 上 N = 500 的文档放大后第一批 tile，三个画笔组件的覆盖率在 190 ms 里提交完，GPU 要再做
/// 190–300 ms，显示第一个 tile 的那一帧就等这么久。一帧能被拖多久 = 那一刻积压了多少。所以要限制的不是「每帧渲染
/// 几个 tile」，而是积压量。
///
/// **做法**（滑动窗口）：
/// - 每个 pass、每次笔画 draw、每次上传按面积估一个成本（毫秒，[passCost]、[strokeDrawCost]、[uploadCost]：
///   2304FPN6DC 上用探针标定的 GPU 时间，探针不入库：`docs/plan/spikes/probes/6h/`）。提交之后记账（[submitted]）；
/// - 每攒够一小段（[_kMarkMs]）做一个**标记**：读回最近那个 pass 的一个像素（不等它），GPU 做到这里时回调——这一段就
///   不算积压了；
/// - 提交下一个 pass 之前（[throttle]）：积压超过 [backlogMs] 时等最早的那个标记完成。GPU 从不因为等待而闲着
///   （只要 CPU 供得上），CPU 也只在 GPU 落后时才停；
/// - 一张笔画画布上的 draw 攒够一段（[pieceFull]）时，光栅化器先把画布栅格化、在结果上接着画：一次提交的工作
///   不超过一段，标记和等待才插得进去。结果逐位不变。
///
/// 第一版是「每攒够一段就等 GPU 全部做完」：最长帧压住了，但 CPU 录制和 GPU 执行从并行变成了串行，手机上
/// 提交裁剪 → 预览 1.8 → 4.7 s。现在的窗口允许约一帧的工作在途。
///
/// **估的成本只决定「一段多大」和「攒了多少算超限」，等多久由 GPU 实际做完的时刻决定**：标记完成得快的设备
/// 很少等，慢的设备多等。没有再按实测去校准成本——试过（以笔画为主的一段拿实际用时乘性校准）：标记的完成时间
/// 里混着栅格线程排队的时间（大画布的 pass 自己就要 10–20 ms），系数一路涨到上限，画布被切成碎片，
/// 平移到新区域 → 清晰 0.26 → 1.6 s。
///
/// 只在 Impeller 上启用。Skia（Windows）上中间 pass 用 `toImageSync` + `settlePass`，本来就是等栅格线程做完
/// 才继续，量不到这样的长帧（S8：最长帧 3–20 ms）。测试可以强制打开（[debugEnabled]）：结果不随它变
abstract final class GpuPacer {
  /// 测试钩子：强制开 / 关；null = 按后端（Impeller 开）
  @visibleForTesting
  static bool? debugEnabled;

  static bool get enabled => debugEnabled ?? ui.ImageFilter.isShaderFilterSupported;

  /// 积在 GPU 队列里的工作不超过这么多（毫秒，估的）：一帧最多被渲染工作拖这么久，再加正在提交的那一段。
  /// 画笔期间调度器把它调小
  static double backlogMs = kDefaultBacklogMs;

  /// 平时 / 画笔期间的积压上限
  static const double kDefaultBacklogMs = 24;
  static const double kInteractiveBacklogMs = 12;

  /// 一张笔画画布一次提交的 draw 不超过这么多（毫秒，估的）
  static double get pieceMs => backlogMs * 0.5;

  /// 每提交这么多（毫秒，估的）做一个标记：不超过积压上限的四分之一（上限调小时标记跟着变密）
  static const double _kMarkMs = 5;
  static double get _markMs => math.min(_kMarkMs, backlogMs * 0.25);

  /// 上一个标记之后提交的成本
  static double _sinceMark = 0;

  /// 还没完成的标记（按提交的先后）和它们的成本之和
  static final _marks = Queue<_Mark>();
  static double _outstanding = 0;
  static int _lastDoneUs = 0;

  // ── 统计（测试、性能脚本）──

  /// 做了几个标记、在 [throttle] 里等了几次、一共 / 最长等了多久、最长的一段在 GPU 上用了多久（毫秒）
  static int debugMarks = 0;
  static int debugWaits = 0;
  static double debugWaitedMs = 0;
  static double debugMaxWaitMs = 0;
  static double debugMaxSliceMs = 0;

  /// 还没完成的标记数（测试：渲染结束、等过之后应当回到 0）
  @visibleForTesting
  static int get debugOutstanding => _marks.length;

  @visibleForTesting
  static void debugReset() {
    _sinceMark = 0;
    backlogMs = kDefaultBacklogMs;
    debugMarks = 0;
    debugWaits = 0;
    debugWaitedMs = 0;
    debugMaxWaitMs = 0;
    debugMaxSliceMs = 0;
  }

  // ── 成本（毫秒；2304FPN6DC 上标定，docs/plan/06-stage6-plan.md「6h 的选型」）──

  /// 一个画满 [width]×[height] 的 pass（普通的 shader、原样拷贝）留在 GPU 上的工作。pass 的成本大半在栅格线程上
  /// （分配渲染目标、编码，约 2 ms / MP），那一部分不积压
  static double passCost(int width, int height) => 0.3 + width * height * 0.8e-6;

  /// 带颜色门的笔画 draw 是不带门的几倍（每段都求笔尖值和门，多读一张规范层）
  static const gatedStrokeFactor = 1.7;

  /// 一次笔画 draw 留在 GPU 上的工作：画 [area] 个像素；[accum] = 这一笔要算 flow 的累积（每个像素贵将近一倍）；
  /// [gated] = 带颜色门的那一份 shader
  static double strokeDrawCost(double area, {required bool accum, bool gated = false}) {
    final cost = 0.15 + area * (accum ? 1.6e-6 : 0.9e-6);
    return gated ? cost * gatedStrokeFactor : cost;
  }

  /// 把 [width]×[height] 的像素上传成纹理留在 GPU 上的工作（上传的时间大半在拷贝和 IO 线程上，约 7 ms / MP，不积压）
  static double uploadCost(int width, int height) => 0.3 + width * height * 0.6e-6;

  // ── 记账 ──

  /// 提交了一个 pass / 一次上传，成本 [cost]。[image] 是它的结果：攒够一段时拿它做标记（不等；[image] 之后由
  /// 调用方照常释放）
  static void submitted(ui.Image image, double cost) {
    if (!enabled) return;
    _sinceMark += cost;
    if (_sinceMark >= _markMs) _mark(image);
  }

  /// 记一笔成本但不做标记（`deferred` 的 pass：结果马上被下一个 pass 读，由那个 pass 做标记）
  static void deferred(double cost) {
    if (!enabled) return;
    _sinceMark += cost;
  }

  /// 一张笔画画布上已经录了 [strokeCost] 的 draw：是不是该先把画布栅格化了（见类的说明）。大画布上每停一次要
  /// 多一个画满它的 pass（[canvasCost]；栅格线程上的开销还要大几倍），所以一段至少是它的 3 倍
  static bool pieceFull(double strokeCost, {required double canvasCost}) =>
      enabled && strokeCost >= pieceMs && strokeCost >= 3 * canvasCost;

  /// 积压没有超过 [backlogMs] 时为 null；超过时是「最早的那个标记完成」，等它之后再问
  static Future<void>? get gate {
    if (!enabled || _marks.isEmpty) return null;
    if (_outstanding + _sinceMark <= backlogMs) return null;
    return _marks.first.done.future;
  }

  /// 提交下一个 pass 之前调用（[rasterizePass]）：积压超过上限时等到它降下来
  static Future<void> throttle() async {
    var g = gate;
    if (g == null) return;
    final t0 = Timeline.now;
    while (g != null) {
      await g;
      g = gate;
    }
    final waited = (Timeline.now - t0) / 1000.0;
    debugWaits++;
    debugWaitedMs += waited;
    if (waited > debugMaxWaitMs) debugMaxWaitMs = waited;
  }

  /// 把 [image] 交出去显示之前：等 GPU 把它（和排在它前面的全部工作）做完，显示它的那一帧不用再替它等。
  /// [image] 归调用方；出错时由这里释放。没有启用时原样返回
  static Future<ui.Image> settled(ui.Image image) async {
    if (!enabled) return image;
    try {
      await whenDone(image);
    } catch (_) {
      image.dispose();
      rethrow;
    }
    return image;
  }

  /// GPU 把 [image]（和排在它前面的全部工作）做完时完成。调用方不必等它就可以接着提交后面的工作（一批 tile：
  /// 画下一个的同时等上一个做完再交出去——每个都停下来等的话，CPU 录制和 GPU 执行又串行了）。没有启用时马上完成
  static Future<void> whenDone(ui.Image image) {
    if (!enabled) return Future.value();
    _mark(image);
    return _marks.last.done.future;
  }

  static void _mark(ui.Image after) {
    final m = _Mark(_sinceMark, Timeline.now);
    _sinceMark = 0;
    _marks.add(m);
    _outstanding += m.cost;
    debugMarks++;
    gpuSync(after).then((_) => _finish(m), onError: (Object _) => _finish(m));
  }

  static void _finish(_Mark m) {
    if (m.done.isCompleted) return;
    final now = Timeline.now;
    // 队列是先进先出的：它完成时排在它前面的都完成了
    while (_marks.isNotEmpty) {
      final head = _marks.removeFirst();
      _outstanding -= head.cost;
      if (!head.done.isCompleted) head.done.complete();
      if (identical(head, m)) break;
    }
    if (_marks.isEmpty) _outstanding = 0;
    // 这一段在 GPU 上用了多久：从前一段做完（GPU 一直忙着）或者这一段提交完（之前 GPU 闲着）算起
    final sliceMs = (now - math.max(_lastDoneUs, m.submittedUs)) / 1000.0;
    _lastDoneUs = now;
    if (sliceMs > debugMaxSliceMs) debugMaxSliceMs = sliceMs;
  }

  /// 等 GPU 把生成 [image] 的命令（以及排在它前面的）执行完：把它的一个像素画进 1×1 的图再读回。
  /// Impeller 上只有读回才等 GPU；`toImage` 返回时命令只是提交了。[image] 在这个调用返回（不是完成）之后就可以释放：
  /// 录下来的绘制记录自己留着它的纹理。
  ///
  /// 那张 1×1 的图用 `toImageSync` 建、马上读回：整件事在调用的那一刻就交给了栅格线程，中间不用再回界面线程接
  /// 一次力（用 `toImage` 的话，界面线程正忙着录下一段笔画时，读回要等它忙完才发得出去，标记白白晚完成）
  static Future<void> gpuSync(ui.Image image) async {
    final recorder = ui.PictureRecorder();
    ui.Canvas(recorder).drawImageRect(
      image,
      const ui.Rect.fromLTWH(0, 0, 1, 1),
      const ui.Rect.fromLTWH(0, 0, 1, 1),
      ui.Paint(),
    );
    final picture = recorder.endRecording();
    final ui.Image probe;
    try {
      probe = picture.toImageSync(1, 1);
    } finally {
      picture.dispose();
    }
    try {
      await probe.toByteData(format: ui.ImageByteFormat.rawRgba);
    } finally {
      probe.dispose();
    }
  }
}

/// 一个标记：到它为止提交了 [cost]，GPU 做到这里时 [done] 完成
final class _Mark {
  final double cost;
  final int submittedUs;
  final done = Completer<void>();
  _Mark(this.cost, this.submittedUs);
}
