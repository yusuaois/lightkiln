// S8 ① 性能基线（§3.2.10）：启动真实的 app，用合成文档跑 6 个场景，输出 JSON。
//
// Android 上先开主机侧看门狗（tool/perf/android_watchdog.ps1）；Windows 上的 GPU 内存用
// tool/perf/gpu_sampler.ps1 采样。
//
//   flutter run --profile -t tool/perf/s8_perf_main.dart \
//     --dart-define=S8_SOURCE=<RAW 或标准图> --dart-define=S8_WORK=<可写目录> \
//     [--dart-define=S8_N=empty,0,100,500,1000,2000] [--dart-define=S8_SKIP=2,3]
//
// sidecar 开关在脚本自己的 ProviderContainer 里固定为「开」（不读、不改用户保存的偏好），
// 打开后核对文档确实是写进 sidecar 的那份（输出里的 docLoaded）。
// 5c 起 app 的状态是文档 v2：旁边写的仍是 v1 sidecar（与 S8 基线同一份合成文档），打开时
// 按迁移规则在内存里换成 v2，所以「打开→预览」也包含迁移的耗时。编辑走 DocumentNotifier。
// 每个 N 把源图复制成一个新文件、旁边写好合成文档的 v1 sidecar，再像用户一样打开它
// （ShotsNotifier.addFiles），然后依次跑：
//   1 适合窗口静止 3 s；4 适合窗口拖曝光 2 s；5 旋转 90° 再拖拉直；
//   2 放大到 1:1（变清晰时间）并平移 3 s；3 1:1 下以 120 Hz 合成指针事件画一笔 2 s；
//   7（阶段 6 子步骤 g）仍在 1:1 下：平移到新区域 / 平移回看过的区域、改一次曝光、撤销 / 重做之后
//     各自多久重新变清晰；拖曝光 2 s 期间超清跟着更新了几次；这张图的渲染缓存占了多少；
//   6 撤销、重做各 20 次。
// 帧时间来自 FrameTiming（addTimingsCallback）；每个场景另记它特有的延迟和 RSS 峰值。
// 输出：每行 `S8PERF|<json>` 打到控制台，同时追加到 S8_WORK/perf.jsonl。
import 'dart:async';
import 'dart:convert';
import 'dart:developer' show Timeline;
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/geometry/geometry_chain.dart';
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/core/models/v1_document_interop.dart';
import 'package:e4pix/main.dart' show E4pixApp;
import 'package:e4pix/persistence/migrations/v1_to_v2.dart';
import 'package:e4pix/persistence/sidecar_envelope.dart';
import 'package:e4pix/services/debug/debug_log_service.dart';
import 'package:e4pix/services/notifications/notification_manager.dart';
import 'package:e4pix/state/providers.dart';

import 's8_cache_stats.dart';
import 'synthetic_doc.dart';

const _source = String.fromEnvironment('S8_SOURCE');
const _work = String.fromEnvironment('S8_WORK');
const _ns = String.fromEnvironment('S8_N', defaultValue: 'empty,0,100,500,1000,2000');

/// 跳过的场景编号（逗号分隔），例如 `2,3`：PLK110 上 N ≥ 100 放大到 1:1 时进程会被系统杀掉
const _skip = String.fromEnvironment('S8_SKIP');

/// 场景 3（画一笔）开始前多等的毫秒数。用来区分「画笔期间每一帧变慢了」和「前面的场景变快以后，
/// 画笔撞上了还没做完的后台工作（缩略图等）」：后者多等一会儿就消失
const _preStrokeWaitMs = int.fromEnvironment('S8_PRE_STROKE_WAIT_MS');

late ProviderContainer c;
final _timings = <ui.FrameTiming>[];
final _rss = <(int, int)>[]; // (Timeline 微秒, 字节)

/// 与 FrameTiming 同一个单调时钟（微秒）；calibrateClock 核对过
int _now() => Timeline.now;

/// JSON 不能编码 NaN / Infinity（例如没有帧的场景的分位数）：换成 null
Object? _clean(Object? v) => switch (v) {
  double d when !d.isFinite => null,
  Map m => {for (final e in m.entries) e.key: _clean(e.value)},
  List l => [for (final x in l) _clean(x)],
  _ => v,
};

void out(Map<String, Object?> m) {
  final s = jsonEncode(_clean({...m, 'wallEnd': DateTime.now().millisecondsSinceEpoch}));
  // ignore: avoid_print
  print('S8PERF|$s');
  File(p.join(_work, 'perf.jsonl')).writeAsStringSync('$s\n', mode: FileMode.append);
}

Future<void> frames(int n) async {
  for (var i = 0; i < n; i++) {
    SchedulerBinding.instance.scheduleFrame();
    await SchedulerBinding.instance.endOfFrame;
  }
}

Future<void> sleep(int ms) => Future<void>.delayed(Duration(milliseconds: ms));

/// 等 [check] 为真；返回耗时毫秒，超时返回 null
Future<int?> waitFor(bool Function() check, {int timeoutMs = 120000}) async {
  final sw = Stopwatch()..start();
  while (!check()) {
    if (sw.elapsedMilliseconds > timeoutMs) return null;
    await sleep(5);
  }
  return sw.elapsedMilliseconds;
}

int get _gen => c.read(renderedPreviewGenerationProvider);

/// 下一次预览渲染完成（renderedPreviewGeneration 递增）
Future<int?> nextPreview(int since, {int timeoutMs = 120000}) =>
    waitFor(() => _gen > since, timeoutMs: timeoutMs);

double _pct(List<double> v, double q) {
  if (v.isEmpty) return double.nan;
  final s = [...v]..sort();
  return s[((s.length - 1) * q).round()];
}

double _r(double v) => v.isNaN ? v : double.parse(v.toStringAsFixed(2));

/// [t0, t1]（Timeline 微秒）内开始的帧的统计
Map<String, Object?> frameStats(int t0, int t1) {
  final fs = _timings.where((f) {
    final v = f.timestampInMicroseconds(ui.FramePhase.vsyncStart) + _clockOffset;
    return v >= t0 && v <= t1;
  }).toList();
  final build = [for (final f in fs) f.buildDuration.inMicroseconds / 1000.0];
  final raster = [for (final f in fs) f.rasterDuration.inMicroseconds / 1000.0];
  final total = [for (final f in fs) f.totalSpan.inMicroseconds / 1000.0];
  final budget = 1000 / _refreshRate;
  int over(double ms) => [for (var i = 0; i < fs.length; i++) if (math.max(build[i], raster[i]) > ms) 1].length;
  return {
    'frames': fs.length,
    'build_p50': _r(_pct(build, .5)), 'build_p90': _r(_pct(build, .9)), 'build_p99': _r(_pct(build, .99)),
    'raster_p50': _r(_pct(raster, .5)), 'raster_p90': _r(_pct(raster, .9)), 'raster_p99': _r(_pct(raster, .99)),
    'total_p50': _r(_pct(total, .5)), 'total_p90': _r(_pct(total, .9)), 'total_p99': _r(_pct(total, .99)),
    'over16_7': fs.isEmpty ? null : _r(over(16.7) / fs.length),
    'overBudget': fs.isEmpty ? null : _r(over(budget) / fs.length),
    'maxFrame': fs.isEmpty ? null : _r([for (var i = 0; i < fs.length; i++) math.max(build[i], raster[i])].reduce(math.max)),
    // 最长的那几帧各自是界面线程（build）还是栅格线程（raster）慢、发生在这一段开始之后多久（ms）
    'longFrames': [
      for (final i in ([for (var i = 0; i < fs.length; i++) i]
            ..sort((x, y) => math.max(build[y], raster[y]).compareTo(math.max(build[x], raster[x]))))
          .take(3))
        {
          'atMs': ((fs[i].timestampInMicroseconds(ui.FramePhase.vsyncStart) + _clockOffset - t0) / 1000).round(),
          'build': _r(build[i]),
          'raster': _r(raster[i]),
        },
    ],
  };
}

int peakRss(int t0, int t1) =>
    _rss.where((e) => e.$1 >= t0 && e.$1 <= t1).fold(0, (m, e) => math.max(m, e.$2));

int _clockOffset = 0;
double _refreshRate = 60;

/// 核对 Timeline.now 与 FrameTiming 是否同一个时钟：在帧回调里记 Timeline.now，与最近的
/// buildStart 比较。中位差 < 5 ms 视为同一时钟（偏移取 0），否则用中位差补偿
Future<void> calibrateClock() async {
  final marks = <int>[];
  for (var i = 0; i < 20; i++) {
    final done = Completer<void>();
    SchedulerBinding.instance.scheduleFrameCallback((_) {
      marks.add(_now());
      done.complete();
    });
    SchedulerBinding.instance.scheduleFrame();
    await done.future;
    await SchedulerBinding.instance.endOfFrame;
  }
  await sleep(1200); // 等 FrameTiming 批量送达
  final diffs = <int>[];
  for (final m in marks) {
    var best = 1 << 62;
    for (final f in _timings) {
      final d = m - f.timestampInMicroseconds(ui.FramePhase.buildStart);
      if (d.abs() < best.abs()) best = d;
    }
    diffs.add(best);
  }
  diffs.sort();
  _clockMedianUs = diffs.isEmpty ? 0 : diffs[diffs.length ~/ 2];
  _clockOffset = _clockMedianUs.abs() < 5000 ? 0 : _clockMedianUs;
}

int _clockMedianUs = 0;

// ── 视图：InteractiveViewer 的变换 ──

(TransformationController, Size)? _viewer() {
  TransformationController? tc;
  Size? size;
  void visit(Element e) {
    if (tc != null) return;
    final w = e.widget;
    if (w is InteractiveViewer && w.transformationController != null) {
      tc = w.transformationController;
      size = (e.renderObject as RenderBox?)?.size;
      return;
    }
    e.visitChildren(visit);
  }

  WidgetsBinding.instance.rootElement?.visitChildren(visit);
  return tc == null || size == null ? null : (tc!, size!);
}

Rect? _overlayRect() {
  Rect? r;
  void visit(Element e) {
    if (r != null) return;
    if (e.widget.key == const ValueKey('localMaskOverlay')) {
      final box = e.renderObject as RenderBox?;
      // 在 InteractiveViewer 的缩放之下：要用完整的变换，不能只平移左上角
      if (box != null && box.hasSize) r = MatrixUtils.transformRect(box.getTransformTo(null), Offset.zero & box.size);
      return;
    }
    e.visitChildren(visit);
  }

  WidgetsBinding.instance.rootElement?.visitChildren(visit);
  return r;
}

Rect? _viewerGlobalRect() {
  Rect? r;
  void visit(Element e) {
    if (r != null) return;
    if (e.widget is InteractiveViewer) {
      final box = e.renderObject as RenderBox?;
      if (box != null && box.hasSize) r = box.localToGlobal(Offset.zero) & box.size;
      return;
    }
    e.visitChildren(visit);
  }

  WidgetsBinding.instance.rootElement?.visitChildren(visit);
  return r;
}

Matrix4 _zoomAbout(Size viewport, double s, {Offset pan = Offset.zero}) {
  final cx = viewport.width / 2, cy = viewport.height / 2;
  return Matrix4.identity()
    ..translateByDouble(cx * (1 - s) + pan.dx, cy * (1 - s) + pan.dy, 0, 1)
    ..scaleByDouble(s, s, 1, 1);
}

/// 1:1（物理像素）的缩放倍数
double _oneToOne() {
  final doc = c.read(documentProvider).doc!;
  // 输出尺寸按 S0（全尺寸源图）的像素：1:1 指全尺寸源图的像素
  final out = doc.chain.sizeOf(GeoSpace.output);
  final box = c.read(hiResDisplaySizeProvider)!;
  final dpr = ui.PlatformDispatcher.instance.views.first.devicePixelRatio;
  return (out.width / (box.width * dpr)).clamp(1.0, 8.0);
}

/// 当前缩放对应的层级下，视口里可见的 tile 都已渲染（阶段 6 子步骤 c 之前：这一层整层渲染完）
bool _hiResReady() => c.read(hiResRenderProvider).complete;

// ── 场景 ──

Future<Map<String, Object?>> scenario(String name, Future<Map<String, Object?>> Function() body) async {
  await frames(3);
  await sleep(300);
  final t0 = _now();
  final wallStart = DateTime.now().millisecondsSinceEpoch;
  final extra = await body();
  final t1 = _now();
  await sleep(1200); // FrameTiming 批量送达
  return {'scenario': name, 'wallStart': wallStart, 'ms': ((t1 - t0) / 1000).round(), ...frameStats(t0, t1), 'rssPeakMB': peakRss(t0, t1) >> 20, ...extra};
}

Future<Map<String, Object?>> s1Static() => scenario('1_fit_static_3s', () async {
  await sleep(3000);
  return {};
});

Future<Map<String, Object?>> s4Slider() => scenario('4_fit_exposure_drag_2s', () async {
  final base = c.read(documentProvider).doc!.develop;
  final docs = c.read(documentProvider.notifier);
  void exposure(double v) =>
      docs.edit((d) => d.copyWith(develop: base.copyWith(exposure: v)));
  final g0 = _gen;
  c.read(isUserDraggingSliderProvider.notifier).set(true);
  final sw = Stopwatch()..start();
  var updates = 0;
  while (sw.elapsedMilliseconds < 2000) {
    final t = sw.elapsedMilliseconds / 1000;
    exposure(0.8 * math.sin(2 * math.pi * t));
    updates++;
    await SchedulerBinding.instance.endOfFrame;
    SchedulerBinding.instance.scheduleFrame();
  }
  final rendersDuring = _gen - g0;
  final dragMs = sw.elapsedMilliseconds;
  final gRelease = _gen;
  exposure(0.3);
  c.read(isUserDraggingSliderProvider.notifier).set(false);
  final settle = await nextPreview(gRelease);
  // 拖动中预览的更新率（次 / 秒）：只看帧时间会把「预览冻住、UI 流畅」判成通过（S8 建议的指标 1）
  return {
    'updates': updates,
    'previewRendersDuringDrag': rendersDuring,
    'previewUpdatesPerSec': _r(rendersDuring * 1000 / dragMs),
    'releaseToPreviewMs': settle,
  };
});

Future<Map<String, Object?>> s5RotateStraighten() => scenario('5_rotate90_then_straighten', () async {
  final cur = c.read(documentProvider).doc!;
  c.read(cropDraftProvider.notifier).reset(cur.geometry.cropParams);
  final g0 = _gen;
  c.read(cropEditModeProvider.notifier).set(true);
  final enter = await nextPreview(g0);
  final g1 = _gen;
  final draft0 = c.read(cropDraftProvider);
  c.read(cropDraftProvider.notifier).update(draft0.copyWith(orientation: (draft0.orientation + 1) % 4));
  final rotate = await nextPreview(g1, timeoutMs: 3000);
  final sw = Stopwatch()..start();
  while (sw.elapsedMilliseconds < 2000) {
    final t = sw.elapsedMilliseconds / 1000;
    final d = c.read(cropDraftProvider);
    c.read(cropDraftProvider.notifier).update(d.copyWith(straighten: 10 * math.sin(math.pi * t)));
    await SchedulerBinding.instance.endOfFrame;
    SchedulerBinding.instance.scheduleFrame();
  }
  final g2 = _gen;
  final draft = c.read(cropDraftProvider);
  c.read(documentProvider.notifier).apply((d) => d.copyWith(geometry: d.geometry.withCropParams(draft)));
  c.read(cropEditModeProvider.notifier).set(false);
  final commit = await nextPreview(g2);
  return {'enterCropEditMs': enter, 'rotateRerenderMs': rotate, 'commitToPreviewMs': commit};
});

Future<Map<String, Object?>> s2ZoomPan() => scenario('2_zoom_1to1_pan_3s', () async {
  final (tc, vp) = _viewer()!;
  final s = _oneToOne();
  final sw = Stopwatch()..start();
  tc.value = _zoomAbout(vp, s);
  final sharp = await waitFor(_hiResReady);
  await frames(2);
  final sharpMs = sw.elapsedMilliseconds;
  final sw2 = Stopwatch()..start();
  while (sw2.elapsedMilliseconds < 3000) {
    final t = sw2.elapsedMilliseconds / 1000;
    final pan = Offset(math.sin(2 * math.pi * t / 3) * vp.width * 0.8, math.sin(4 * math.pi * t / 3) * vp.height * 0.4);
    tc.value = _zoomAbout(vp, s, pan: pan);
    await SchedulerBinding.instance.endOfFrame;
    SchedulerBinding.instance.scheduleFrame();
  }
  return {'zoom': _r(s), 'firstZoomIncludesHiResSource': true, 'zoomToHiResLevelMs': sharp, 'zoomToSharpFrameMs': sharpMs, 'hiResLevels': c.read(hiResRenderProvider).levels.toList(), 'hiResTiles': c.read(hiResRenderProvider).tiles.length};
});

/// 120 Hz 合成触摸事件画一笔（压力递增）。返回每个事件的延迟（事件时间 → 包含它的帧上屏）
Future<Map<String, Object?>> s3Stroke() => scenario('3_1to1_draw_stroke_2s_120hz', () async {
  if (_preStrokeWaitMs > 0) await sleep(_preStrokeWaitMs);
  final local = _brushLocal(0);
  if (local == null) return {'error': 'no brush local'};
  // 局部调整的 overlay 只在局部调整页上显示（5c 手测 D4）：先切到那一页，结束时切回
  final toolBefore = c.read(developToolProvider);
  c.read(developToolProvider.notifier).set(DevelopTool.local);
  c.read(selectedLocalIdProvider.notifier).set(local);
  await frames(3);
  int strokeCount() => _strokeCount(local);

  final strokesBefore = strokeCount();
  // 落笔前超清的状态：画的过程中又渲染了 tile（数量变了、complete 变过）说明有别的东西触发了超清
  final hiAtDown = c.read(hiResRenderProvider);
  final ov = _overlayRect(), vr = _viewerGlobalRect();
  if (ov == null || vr == null) {
    c.read(selectedLocalIdProvider.notifier).set(null);
    c.read(developToolProvider.notifier).set(toolBefore);
    return {'error': 'overlay not found'};
  }
  final area = ov.intersect(vr).deflate(40);
  const n = 240, pointer = 7;
  Offset pos(int i) {
    final t = i / (n - 1);
    return Offset(area.left + area.width * (0.15 + 0.7 * t), area.center.dy + area.height * 0.3 * math.sin(2 * math.pi * t));
  }

  final eventTimes = <int>[]; // 派发时刻
  final lagMs = <double>[]; // 派发时刻 − 计划时刻（合成输入自己的排队，不算在延迟里）
  final down = _now();
  GestureBinding.instance.handlePointerEvent(PointerDownEvent(
      pointer: pointer, position: pos(0), kind: PointerDeviceKind.touch, pressure: 0.0, pressureMax: 1,
      timeStamp: Duration(microseconds: down)));
  // 落下后立即移动（S8 报告 B1 修复前这样会整笔丢失，当时这里按住 150 ms 规避）
  final start = _now();
  var sent = 1;
  final done = Completer<void>();
  Timer.periodic(const Duration(milliseconds: 2), (timer) {
    final now = _now();
    while (sent < n && start + (sent * 1e6 / 120).round() <= now) {
      final at = start + (sent * 1e6 / 120).round();
      final prev = pos(sent - 1), cur = pos(sent);
      GestureBinding.instance.handlePointerEvent(PointerMoveEvent(
          pointer: pointer, position: cur, delta: cur - prev, kind: PointerDeviceKind.touch,
          pressure: sent / (n - 1), pressureMax: 1, timeStamp: Duration(microseconds: at)));
      eventTimes.add(_now());
      lagMs.add((_now() - at) / 1000);
      sent++;
    }
    if (sent >= n) {
      timer.cancel();
      done.complete();
    }
  });
  await done.future;
  final g0 = _gen;
  final hiBefore = c.read(hiResRenderProvider);
  final hiChangedDuringStroke = !identical(hiBefore, hiAtDown);
  final up = _now();
  GestureBinding.instance.handlePointerEvent(PointerUpEvent(
      pointer: pointer, position: pos(n - 1), kind: PointerDeviceKind.touch, timeStamp: Duration(microseconds: up)));
  await frames(2);
  final committed = strokeCount() == strokesBefore + 1;
  int? sinceUp(int? waited) => waited == null ? null : ((_now() - up) / 1000).round();
  // 两个同时等：放大之后整图预览让超清先画（6g），预览可以比 tile 晚出来
  final previewWait = committed ? nextPreview(g0).then(sinceUp) : Future<int?>.value();
  final sharpWait = committed
      ? waitFor(() => !identical(c.read(hiResRenderProvider), hiBefore) && _hiResReady()).then(sinceUp)
      : Future<int?>.value();
  final commitPreview = await previewWait;
  final commitSharp = await sharpWait;
  await sleep(1200);
  // 每个事件：第一个 vsync 晚于事件时间的帧，其 rasterFinish − 事件时间
  final fs = [..._timings]..sort((a, b) => a.timestampInMicroseconds(ui.FramePhase.vsyncStart)
      .compareTo(b.timestampInMicroseconds(ui.FramePhase.vsyncStart)));
  final lat = <double>[];
  var j = 0;
  for (final te in eventTimes) {
    while (j < fs.length && fs[j].timestampInMicroseconds(ui.FramePhase.vsyncStart) + _clockOffset < te) {
      j++;
    }
    if (j >= fs.length) break;
    lat.add((fs[j].timestampInMicroseconds(ui.FramePhase.rasterFinish) + _clockOffset - te) / 1000);
  }
  c.read(selectedLocalIdProvider.notifier).set(null);
  c.read(developToolProvider.notifier).set(toolBefore);
  return {
    'events': eventTimes.length, 'dispatchLag_p50': _r(_pct(lagMs, .5)), 'dispatchLag_p90': _r(_pct(lagMs, .9)),
    'latency_p50': _r(_pct(lat, .5)), 'latency_p90': _r(_pct(lat, .9)), 'latency_p99': _r(_pct(lat, .99)),
    'upToPreviewMs': commitPreview, 'upToHiResMs': commitSharp,
    'hiResTilesAtDown': hiAtDown.tiles.length, 'hiResCompleteAtDown': hiAtDown.complete,
    'hiResTilesAtUp': hiBefore.tiles.length, 'hiResChangedDuringStroke': hiChangedDuringStroke,
    'strokeCommitted': strokeCount() == strokesBefore + 1, 'area': '${area.left.round()},${area.top.round()} ${area.width.round()}x${area.height.round()}',
  };
});

/// 7：1:1 下「再变清晰」要多久（阶段 6 子步骤 g 的缓存）。只用公开的 provider，同一份脚本可以放进更早的
/// 代码树里作基线（那里文档一变超清全部逐出、去抖 200 ms 后整批重画）
Future<Map<String, Object?>> s7Resharpen() => scenario('7_1to1_resharpen', () async {
  final (tc, vp) = _viewer()!;
  final s = _oneToOne();
  final docs = c.read(documentProvider.notifier);
  tc.value = _zoomAbout(vp, s);
  await waitFor(_hiResReady, timeoutMs: 60000);
  await sleep(500);

  /// 做一件事，量到「可见区域重新清晰」的毫秒数。状态一直没变（要的 tile 本来就在画面上）时记 0
  Future<int?> sharpAfter(void Function() act) async {
    final before = c.read(hiResRenderProvider);
    final sw = Stopwatch()..start();
    act();
    var changed = false;
    final ok = await waitFor(() {
      if (!identical(c.read(hiResRenderProvider), before)) changed = true;
      return _hiResReady() && (changed || sw.elapsedMilliseconds > 600);
    }, timeoutMs: 60000);
    if (ok == null) return null;
    await frames(1);
    return changed ? sw.elapsedMilliseconds : 0;
  }

  // 平移到没看过的地方（每次更远）、再回到正中（看过）
  final panNew = <int?>[], panBack = <int?>[];
  for (var i = 1; i <= 3; i++) {
    final pan = Offset(-vp.width * 0.9 * i, (i.isEven ? 1 : -1) * vp.height * 0.3);
    panNew.add(await sharpAfter(() => tc.value = _zoomAbout(vp, s, pan: pan)));
    await sleep(300);
    panBack.add(await sharpAfter(() => tc.value = _zoomAbout(vp, s)));
    await sleep(300);
  }

  // 改一次曝光（一次提交，不是拖动）：每次一个没用过的值；最后改回第一个值（用过）
  final base = c.read(documentProvider).doc!.develop;
  final slider = <int?>[];
  for (final v in [0.35, 0.5, 0.2]) {
    slider.add(await sharpAfter(() => docs.apply((d) => d.copyWith(develop: d.develop.copyWith(exposure: base.exposure + v)))));
    await sleep(300);
  }
  final sliderBack = await sharpAfter(() => docs.apply((d) => d.copyWith(develop: d.develop.copyWith(exposure: base.exposure + 0.35))));
  await sleep(300);

  // 撤销 / 重做（上面四次提交）
  final undo = <int?>[], redo = <int?>[];
  for (var i = 0; i < 3; i++) {
    undo.add(await sharpAfter(docs.undo));
    await sleep(200);
  }
  for (var i = 0; i < 3; i++) {
    redo.add(await sharpAfter(docs.redo));
    await sleep(200);
  }

  // 拖曝光 2 s：超清的画面换了几次（tile 的图换了才算）、整图预览更新了几次
  final g0 = _gen;
  var hiUpdates = 0;
  var lastTiles = c.read(hiResRenderProvider).tiles;
  final sub = c.listen(hiResRenderProvider, (_, next) {
    if (next.tiles.isNotEmpty && !identical(next.tiles, lastTiles)) hiUpdates++;
    lastTiles = next.tiles;
  });
  c.read(isUserDraggingSliderProvider.notifier).set(true);
  final sw = Stopwatch()..start();
  final dev = c.read(documentProvider).doc!.develop;
  while (sw.elapsedMilliseconds < 2000) {
    final t = sw.elapsedMilliseconds / 1000;
    docs.edit((d) => d.copyWith(develop: dev.copyWith(exposure: 0.6 * math.sin(2 * math.pi * t))));
    await SchedulerBinding.instance.endOfFrame;
    SchedulerBinding.instance.scheduleFrame();
  }
  final dragMs = sw.elapsedMilliseconds;
  final previewsDuringDrag = _gen - g0;
  final hiDuringDrag = hiUpdates;
  final emptyDuringDrag = c.read(hiResRenderProvider).tiles.isEmpty;
  final release = await sharpAfter(() {
    docs.edit((d) => d.copyWith(develop: dev.copyWith(exposure: 0.1)));
    c.read(isUserDraggingSliderProvider.notifier).set(false);
  });
  sub.close();

  int? med(List<int?> v) {
    final x = [for (final e in v) ?e]..sort();
    return x.isEmpty ? null : x[x.length ~/ 2];
  }

  return {
    'panNewToSharpMs': panNew, 'panNewToSharp_med': med(panNew),
    'panBackToSharpMs': panBack, 'panBackToSharp_med': med(panBack),
    'sliderToSharpMs': slider, 'sliderToSharp_med': med(slider), 'sliderBackToSharpMs': sliderBack,
    'undoToSharpMs': undo, 'undoToSharp_med': med(undo),
    'redoToSharpMs': redo, 'redoToSharp_med': med(redo),
    'dragMs': dragMs, 'hiResUpdatesDuringDrag': hiDuringDrag, 'previewRendersDuringDrag': previewsDuringDrag,
    'hiResEmptyAtDragEnd': emptyDuringDrag, 'releaseToSharpMs': release,
    'hiResTiles': c.read(hiResRenderProvider).tiles.length,
    ...?cacheStats(c),
  };
});

/// 第 [i] 个带画笔组件的局部调整（迁移后的 id 由内容派生，不再是 l_perf_i）
NodeId? _brushLocal(int i) {
  final ls = [
    for (final l in c.read(documentProvider).doc!.locals)
      if (l.components.any((c) => c is BrushComponent)) l.id,
  ];
  return i < ls.length ? ls[i] : null;
}

int _strokeCount(NodeId id) {
  final l = c.read(documentProvider).doc?.localById(id);
  if (l == null) return -1;
  return l.components.whereType<BrushComponent>().fold(0, (n, b) => n + b.strokes.length);
}

Future<Map<String, Object?>> s6UndoRedo() async {
  // 先造 20 条历史：每条在第二个画笔局部调整上加一小笔（每次提交一条历史）
  final doc = c.read(documentProvider).doc!;
  final w = doc.source.width, h = doc.source.height;
  final local = _brushLocal(1)!;
  for (var i = 0; i < 20; i++) {
    final stroke = Stroke(
      id: NodeId.generate(NodeId.stroke),
      radius: 0.02 * w,
      points: StrokePoints.fromVecs([for (var k = 0; k < 30; k++) Vec2(w * (0.1 + 0.04 * i), h * (0.2 + 0.02 * k))]),
    );
    final g0 = _gen;
    c.read(documentProvider.notifier).apply((d) => d.updateLocal(local, (l) {
      final b = l.components.whereType<BrushComponent>().first;
      return l.updateComponent(b.id, (_) => b.copyWith(strokes: [...b.strokes, stroke]));
    }));
    await nextPreview(g0);
    await sleep(100);
  }
  return scenario('6_undo_redo_20x', () async {
    final undo = <int?>[], redo = <int?>[];
    for (var i = 0; i < 20; i++) {
      final g0 = _gen;
      c.read(documentProvider.notifier).undo();
      undo.add(await nextPreview(g0));
    }
    for (var i = 0; i < 20; i++) {
      final g0 = _gen;
      c.read(documentProvider.notifier).redo();
      redo.add(await nextPreview(g0));
    }
    List<double> ms(List<int?> v) => [for (final x in v) if (x != null) x.toDouble()];
    return {
      'undo_p50': _r(_pct(ms(undo), .5)), 'undo_p90': _r(_pct(ms(undo), .9)), 'undo_max': _r(ms(undo).fold(0.0, math.max)),
      'redo_p50': _r(_pct(ms(redo), .5)), 'redo_p90': _r(_pct(ms(redo), .9)), 'redo_max': _r(ms(redo).fold(0.0, math.max)),
      'timeouts': undo.where((x) => x == null).length + redo.where((x) => x == null).length,
    };
  });
}

Future<void> runFor(String label) async {
  final n = label == 'empty' ? 0 : int.parse(label);
  final dir = Directory(p.join(_work, 'n_$label'))..createSync(recursive: true);
  final path = p.join(dir.path, p.basename(_source));
  if (!File(path).existsSync()) File(_source).copySync(path);

  // 文档的尺寸用源图的实际解码尺寸（先打开一次拿尺寸）
  final probe = c.read(imageNotifierProvider).value;
  final (sw, sh) = probe == null ? (6000, 4000) : (probe.width, probe.height);
  final sidecar = File('$path.e4pix.json');
  // empty：只有 3 个空的画笔局部调整（场景 3、6 要往里画），没有笔画、没有仿制
  final doc = label == 'empty'
      ? syntheticDocument(strokes: 0, cloneStrokes: 0, srcW: sw, srcH: sh)
      : syntheticDocument(strokes: n, srcW: sw, srcH: sh);
  sidecar.writeAsStringSync(jsonEncode({'version': kSidecarVersion, 'params': doc.toJson(), 'rating': 0, 'flag': 'none'}));
  final sidecarMB = sidecar.existsSync() ? sidecar.lengthSync() / (1 << 20) : 0.0;

  final t0 = _now();
  final g0 = _gen;
  final sw0 = Stopwatch()..start();
  await c.read(shotsNotifierProvider.notifier).addFiles([path]);
  final addFilesMs = sw0.elapsedMilliseconds;
  final firstPreview = await waitFor(() => _gen > g0 && c.read(imageNotifierProvider).value?.path == path, timeoutMs: 300000);
  final openMs = sw0.elapsedMilliseconds;
  // 核对打开后的文档确实是写进 sidecar 的那份（局部调整数、仿制笔数：v1 同一笔的 marks 共用
  // createdAt，迁移后是一条修饰笔画）
  final loaded = c.read(documentProvider).doc;
  final wantClones = {for (final m in doc.brushMarks['spot_removal'] ?? const []) m.createdAt}.length;
  final gotClones = loaded?.retouchStrokes.length ?? -1;
  final docLoaded = loaded != null && loaded.locals.length == doc.locals.length && gotClones == wantClones;
  final gotMarks = gotClones;
  if (!docLoaded) {
    // 没读到：直接载入同一份文档（迁移后；记下来，打开时间对这一 N 无效）
    final g1 = _gen;
    final src = c.read(activeSourceInfoProvider)!;
    c.read(documentProvider.notifier).applyLoaded(
      V1ToV2.toModel({'version': 1, 'params': doc.toJson()}, src, const {}).document,
    );
    await nextPreview(g1);
  }
  // v1 里没有笔画也没有栅格的画笔蒙版（empty 的 3 个局部调整）迁移成 v1RasterNotSaved 占位
  // （v1 不保存栅格，分不清是空画笔还是丢了选区，§3.1.12）。场景 3、6 要往里画：换成空的画笔组件，
  // 与基线的「3 个空画笔局部调整」相同（不计时）
  if (_brushLocal(1) == null) {
    c.read(documentProvider.notifier).applyLoaded(c.read(documentProvider).doc!.copyWith(
      locals: [
        for (final l in c.read(documentProvider).doc!.locals)
          l.isPlaceholder
              ? l
              : l.copyWith(components: [
                  for (final comp in l.components)
                    comp is UnknownComponent ? BrushComponent(id: NodeId.generate(NodeId.component)) : comp,
                ]),
      ],
    ));
  }
  await sleep(1500);
  out({'n': label, 'event': 'open', 'docLoaded': docLoaded, 'loadedLocals': loaded?.locals.length, 'loadedMarks': gotMarks, 'sidecarMB': _r(sidecarMB), 'addFilesMs': addFilesMs, 'openToPreviewMs': firstPreview == null ? null : openMs,
    'rssPeakMB': peakRss(t0, _now()) >> 20,
    'img': '${c.read(imageNotifierProvider).value?.width}x${c.read(imageNotifierProvider).value?.height}'});

  final skip = _skip.split(',').where((e) => e.isNotEmpty).toSet();
  for (final (id, s) in [('1', s1Static), ('4', s4Slider), ('5', s5RotateStraighten), ('2', s2ZoomPan), ('3', s3Stroke), ('7', s7Resharpen)]) {
    if (label != 'empty' && skip.contains(id)) {
      out({'n': label, 'scenario': id, 'skipped': true});
      continue;
    }
    // 每个场景结束时都带上缓存的统计（命中 / 未命中 / 放入是累计值：相邻两个场景相减就是这个场景里的）
    out({'n': label, ...await s(), ...?cacheStats(c)});
  }
  // 回到适合窗口，再测撤销重做
  final v = _viewer();
  if (v != null) v.$1.value = Matrix4.identity();
  await sleep(500);
  out({'n': label, ...await s6UndoRedo(), ...?cacheStats(c)});
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  applyPerfSwitches();
  await EasyLocalization.ensureInitialized();
  await DebugLogService.instance.ensureLoaded();
  await NotificationManager.instance.init();
  // sidecar 一律开着（与 app 默认值相同），不读、也不改用户保存的偏好：
  // 两个平台都走同样的读写路径（PLK110 上用户关掉了自动保存）
  c = ProviderContainer(overrides: [sidecarEnabledProvider.overrideWith(_SidecarOn.new)]);
  SchedulerBinding.instance.addTimingsCallback(_timings.addAll);
  Timer.periodic(const Duration(milliseconds: 100), (_) {
    _rss.add((_now(), ProcessInfo.currentRss));
  });
  runApp(
    UncontrolledProviderScope(
      container: c,
      child: ExcludeSemantics(
        child: EasyLocalization(
          supportedLocales: const [Locale('en', 'US'), Locale('zh', 'CN')],
          path: 'assets/translations',
          fallbackLocale: const Locale('en', 'US'),
          child: const E4pixApp(),
        ),
      ),
    ),
  );
  await frames(5);
  await c.read(shaderRegistryProvider.future);
  await sleep(3000); // 预热
  _refreshRate = ui.PlatformDispatcher.instance.views.first.display.refreshRate;
  await calibrateClock();
  final view = ui.PlatformDispatcher.instance.views.first;
  out({'event': 'start', 'platform': Platform.operatingSystem, 'impeller': ui.ImageFilter.isShaderFilterSupported,
    'refreshRate': _refreshRate, 'dpr': view.devicePixelRatio, 'window': '${view.physicalSize.width.round()}x${view.physicalSize.height.round()}',
    'source': p.basename(_source), 'clockOffsetUs': _clockOffset, 'clockMedianUs': _clockMedianUs});

  // 先打开一次原图（不带 sidecar）拿到解码尺寸，合成文档按它生成
  await runFor('empty');
  for (final label in _ns.split(',').where((s) => s.isNotEmpty && s != 'empty')) {
    try {
      await runFor(label);
    } catch (e, st) {
      out({'n': label, 'error': '$e', 'stack': '$st'.split('\n').take(6).join(' | ')});
    }
  }
  out({'event': 'done', 'maxRssMB': ProcessInfo.maxRss >> 20});
  await sleep(2000);
  exit(0);
}

class _SidecarOn extends SidecarEnabledNotifier {
  @override
  bool build() => true;
}
