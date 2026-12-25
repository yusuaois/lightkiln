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
import 'dart:developer' show Service, Timeline;
import 'dart:ffi' as ffi;
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:easy_localization/easy_localization.dart';
import 'package:ffi/ffi.dart' as pkg_ffi;
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
// ignore: depend_on_referenced_packages
import 'package:vm_service/vm_service.dart' hide Timeline;
// ignore: depend_on_referenced_packages
import 'package:vm_service/vm_service_io.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/geometry/geometry_chain.dart';
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/core/geometry/view_transform.dart';
import 'package:e4pix/core/models/lens_correction_params.dart';
import 'package:e4pix/core/models/perspective_params.dart';
import 'package:e4pix/core/models/v1_document_interop.dart';
import 'package:e4pix/core/registry/retouch_tools.dart';
import 'package:e4pix/main.dart' show E4pixApp;
import 'package:e4pix/persistence/migrations/v1_to_v2.dart';
import 'package:e4pix/persistence/sidecar_envelope.dart';
import 'package:e4pix/render/graph/intermediate_format.dart' show debugPassTrace;
import 'package:e4pix/render/graph/v2/doc_executor.dart'
    show CanonicalSource, DocRenderExecutor, DocRenderRequest, LiveSession, TileBatchStats;
import 'package:e4pix/render/graph/v2/doc_lod.dart' show wholeImageLod;
import 'package:e4pix/render/graph/v2/doc_purposes.dart' show DocPurpose;
import 'package:e4pix/render/hi_res/hi_res_tiles.dart' show visibleTiles;
import 'package:e4pix/render/raster/stroke_rasterizer.dart' show StrokeRasterizer;
import 'package:e4pix/render/tiles/tile_cache.dart' show CacheKind, CachePriority, TileCache;
import 'package:e4pix/render/tiles/tile_id.dart' show TileId, TileLayer;
import 'package:image/image.dart' as img;
import 'package:e4pix/utils/monotonic.dart';
import 'package:e4pix/retouch/retouch_overlay.dart';
import 'package:e4pix/retouch/retouch_tool_state.dart';
import 'package:e4pix/screens/settings_screen.dart';
import 'package:e4pix/services/debug/debug_log_service.dart';
import 'package:e4pix/services/notifications/notification_manager.dart';
import 'package:e4pix/state/providers.dart';
import 'package:e4pix/widgets/develop/sections/local/local_mask_overlay.dart';
import 'package:e4pix/widgets/preview/viewport_base_layer.dart';

import 'exec_trace.dart';
import 's8_cache_stats.dart';
import 'spot_probe.dart';
import 'synthetic_doc.dart';

part 's7_brush_scenarios.dart';
part 'rec_scenes.dart';
part 's8_restore_prep.dart';
part 's8_snapshot_prep.dart';

const _work = String.fromEnvironment('S8_WORK');

/// 运行时配置：`S8_WORK/config.json`（有的话）里的值盖过编译时的 `--dart-define`。手机上构建一次 APK
/// （`flutter build apk --profile -t tool/perf/s8_perf_main.dart --dart-define=S8_WORK=…`），之后每一轮只换这个
/// 文件（`adb push`）再 `am start`：测量期间主机上不用开着 flutter 工具，换 N、换开关也不用重新构建。
/// 键：`source`、`n`、`skip`、`zoom`、`preStrokeWaitMs`，以及 `s8_cache_stats.dart` 里 `applyPerfSwitches` 认的那些
final Map<String, Object?> _cfg = () {
  try {
    final f = File(p.join(_work, 'config.json'));
    if (f.existsSync()) return (jsonDecode(f.readAsStringSync()) as Map).cast<String, Object?>();
  } catch (_) {}
  return const <String, Object?>{};
}();

final String _source = (_cfg['source'] as String?) ?? const String.fromEnvironment('S8_SOURCE');
final String _ns =
    (_cfg['n'] as String?) ?? const String.fromEnvironment('S8_N', defaultValue: 'empty,0,100,500,1000,2000');

/// 跳过的场景编号（逗号分隔），例如 `2,3`：PLK110 上 N ≥ 100 放大到 1:1 时进程会被系统杀掉
final String _skip = (_cfg['skip'] as String?) ?? const String.fromEnvironment('S8_SKIP');

/// `"undoGapMs": 33`：场景 6 里两次撤销 / 重做之间等多久（默认 0：上一次的预览一出来就做下一次；按住快捷键时
/// 键盘的重复大约是每 33 ms 一次）
final int _undoGapMs = (_cfg['undoGapMs'] as int?) ?? const int.fromEnvironment('S8_UNDO_GAP_MS');

/// `"zoom": 8`：场景 2、3 在 1:1 的这么多倍下跑，不超过预览能放大到的倍数（1:1 的 8 倍，不低于适应窗口的 8 倍）；不给时是
/// 1:1。上限在 [_oneToOne] 里自己算：这份脚本也放进更早的代码树里用
final double? _sceneZoom = (_cfg['zoom'] as num?)?.toDouble();

/// 直方图每次算完的时刻和它用的文档
final _histAt = <(int, Object)>[];

/// `"uiProbe": true`（调查用，只在场景 6 里开）：用一串零延时的定时器量界面线程每一次被占住多久。
/// [watchUiThread] 的 2 ms 定时器在 Windows 上受系统定时器精度影响（精度是 15.6 ms 时每一格都「超过 12 ms」），
/// 分不清界面线程是真的在忙还是定时器来得晚；零延时的定时器不经过系统定时器。代价是界面线程一直在转，
/// 所以平时不开
final bool _uiProbe = (_cfg['uiProbe'] as bool?) ?? const bool.fromEnvironment('S8_UI_PROBE');

/// `"orient": "landscape"` / `"portrait"`：这个 app 自己请求屏幕方向（只对它自己的窗口，不动设备的设置，进程结束就
/// 没有了）。平板的轮次用它固定成横屏：不给的话量到的是设备当时怎么放的——竖放时预览区窄，1:1 可见的 tile 从 16 个
/// 变成 12 个，适应窗口的基层从输出 L1 变成 L2，与横放时不是同一组数。开头的 `window` 记下实际的方向
final String? _orient = _cfg['orient'] as String?;

/// `"brushRadius": 0.03`：局部画笔的大小（半径 ÷ 输出宽度）。默认钉在 0.03——阶段 7b 及之前的数都是在这个大小下量的
/// （当时 app 的默认值）；app 的默认值之后改成了 0.015，性能脚本不跟着变。开头的 `brushRadius` 记下用的是多少
final double _perfBrushRadius = (_cfg['brushRadius'] as num?)?.toDouble() ?? 0.03;

/// `"s7Stylus": true`：打开触控笔模式，画笔场景的笔画用笔（stylus）的合成事件；默认关、用触摸的事件
final bool _s7Stylus = (_cfg['s7Stylus'] as bool?) ?? (_s7Pressure != null);

/// `"s7Pressure": "off" | "size" | "both"`：压力的场景——画笔场景的笔画用笔的合成事件（等于同时给了 `"s7Stylus"`），
/// 一笔里压力 0.2 → 0.8 → 0.2；压感的选项按这个写进偏好（都关 / 只开大小 / 大小和流量，别的用默认值）。不给时合成
/// 事件的压力照旧是 1。没有这些设置的代码不读它们。偏好怎么动见 [_setPref]
final String? _s7Pressure = _cfg['s7Pressure'] as String?;

/// 动过的偏好原来的值记在这个偏好里（JSON，null 是原来没有）。这台机器上可能是用户自己设的，跑完放回去；记在内存里的话，
/// 中途被停掉的一轮就放不回去了（[_restorePrefs]）
const _prefsBeforeKey = 'perf_prefs_before';

Map<String, Object?> _prefsBefore(SharedPreferences prefs) =>
    jsonDecode(prefs.getString(_prefsBeforeKey) ?? '{}') as Map<String, Object?>;

/// 这一轮里 [key] 是 [value]，null 是删掉（用默认值）。第一次动它之前记下原来的
Future<void> _setPref(String key, Object? value) async {
  final prefs = await SharedPreferences.getInstance();
  final before = _prefsBefore(prefs);
  if (!before.containsKey(key)) {
    await prefs.setString(_prefsBeforeKey, jsonEncode({...before, key: prefs.get(key)}));
  }
  await _writePref(prefs, key, value);
}

Future<void> _writePref(SharedPreferences prefs, String key, Object? value) => switch (value) {
  null => prefs.remove(key),
  final bool v => prefs.setBool(key, v),
  final double v => prefs.setDouble(key, v),
  final int v => prefs.setInt(key, v),
  final String v => prefs.setString(key, v),
  _ => throw ArgumentError.value(value, key),
};

/// 动过的偏好都放回去。开头也放一次：上一轮中途被停掉的话，留下的值会被当成原来的记下来
Future<void> _restorePrefs() async {
  final prefs = await SharedPreferences.getInstance();
  for (final MapEntry(:key, :value) in _prefsBefore(prefs).entries) {
    await _writePref(prefs, key, value);
  }
  await prefs.remove(_prefsBeforeKey);
}

Future<void> _setPressurePrefs(String? mode) async {
  for (final k in const ['pen_seen', 'pressure_gamma', 'pressure_min_size', 'pressure_min_flow']) {
    await _setPref(k, null);
  }
  await _setPref('pressure_size', mode == 'size' || mode == 'both' ? true : null);
  await _setPref('pressure_flow', mode == 'both' ? true : null);
}

/// `"s7Smooth"`：画笔的平滑，0..100，不给时是 0（关）。没有这个设置的代码不读它
final double _s7Smooth = ((_cfg['s7Smooth'] as num?) ?? 0).toDouble();

Future<void> _setSmoothingPref(double percent) => _setPref('stroke_smoothing', percent > 0 ? percent / 100 : null);

Future<void> _setStylusPrefs(bool on) async {
  await _setPref('stylus_mode', on ? true : null);
  await _setPref('stylus_mode_prompted', on ? true : null);
}

/// `"spotWorkers": n`：污点修复打分用几个 worker（`DocRenderExecutor.spotScoreWorkers`；不给时按核数）。调查用：
/// 比较搜索期间的帧
final int? _spotWorkers = _cfg['spotWorkers'] as int?;

/// 界面线程被一个任务连续占住的时段（Timeline 微秒，超过 2 ms 的）
final _uiBusy = <(int, int)>[];
bool _uiProbing = false;

void startUiProbe() {
  if (_uiProbing) return;
  _uiProbing = true;
  var last = _now();
  void tick() {
    final now = _now();
    if (now - last > 2000) _uiBusy.add((last, now));
    last = now;
    if (_uiProbing) Timer.run(tick);
  }

  Timer.run(tick);
}

void stopUiProbe() => _uiProbing = false;

/// [t0, t1] 里的帧「开始得晚」（vsync → 开始 build 超过 4 ms）各是什么原因：`busy` = 这段时间里界面线程被别的
/// 任务占着（[_uiBusy] 与它重叠 2 ms 以上）；`idle` = 界面线程是空的——这一帧是在两个 vsync 之间才被请求的，
/// 引擎把它记在上一个 vsync 的时刻上，vsync → 栅格化完成的跨度里含着请求之前的那一段
Map<String, Object?> lagCauses(int t0, int t1) {
  var late = 0, busy = 0, idle = 0;
  final busyMs = <double>[], idleMs = <double>[];
  for (final f in _timings) {
    final v = f.timestampInMicroseconds(ui.FramePhase.vsyncStart) + _clockOffset;
    if (v < t0 || v > t1) continue;
    final b = f.timestampInMicroseconds(ui.FramePhase.buildStart) + _clockOffset;
    if (b - v <= 4000) continue;
    late++;
    var overlap = 0;
    for (final (x, y) in _uiBusy) {
      final lo = x > v ? x : v, hi = y < b ? y : b;
      if (hi > lo) overlap += hi - lo;
    }
    if (overlap >= 2000) {
      busy++;
      busyMs.add((b - v) / 1000);
    } else {
      idle++;
      idleMs.add((b - v) / 1000);
    }
  }
  final spans = [for (final (x, y) in _uiBusy) if (y >= t0 && x <= t1) (y - x) / 1000.0];
  return {
    'lateFrames': late,
    'lateBecauseUiBusy': busy,
    'lateWhileUiIdle': idle,
    'lateBusyLag_p50': _r(_pct(busyMs, .5)),
    'lateIdleLag_p50': _r(_pct(idleMs, .5)),
    'lateIdleLag_p90': _r(_pct(idleMs, .9)),
    'uiTasksOver2ms': spans.length,
    'uiTask_p50': _r(_pct(spans, .5)),
    'uiTask_p90': _r(_pct(spans, .9)),
    'uiTask_max': spans.isEmpty ? null : _r(spans.reduce(math.max)),
    'uiTaskSumMs': _r(spans.fold(0.0, (a, b) => a + b)),
  };
}

/// `"heal40": true`（阶段 6 子步骤 d 的决定留给 h 的验收）：打开之后把文档换成「40 笔修复 + 旋转 90° + 拉直 0.5°」，
/// 只跑「平移到新区域」这一个场景（[sPanNew]）
final bool _heal40 = (_cfg['heal40'] as bool?) ?? const bool.fromEnvironment('S8_HEAL40');

/// `"panOnly": true`：照常打开 N 笔的文档，只跑「连续平移到新区域」（[sPanNew]）
final bool _panOnly = (_cfg['panOnly'] as bool?) ?? false;

/// 原场景前让画笔工具指着局部调整：`"on"` / `"off"`（蒙版提示开 / 关），null = 不（7b 第四段）
final String? _armLocal = _cfg['armLocal'] as String?;

/// 原场景前在文档最后加一个局部调整，圆形蒙版占一成：`"restore"` 恢复历史画面（快照的调色和降噪都不同）、
/// `"exposure"` 同样蒙版的曝光，null = 不加
final String? _withLocal = _cfg['withLocal'] as String?;

List<RetouchItem> _heal40Strokes(int sw, int sh) {
  final r = SyntheticRng(77);
  final out = <RetouchItem>[];
  for (var i = 0; i < 40; i++) {
    final radius = r.range(15, 60);
    var x = r.range(0.08, 0.92) * sw, y = r.range(0.08, 0.92) * sh;
    var th = r.range(0, 2 * math.pi);
    final pts = <Vec2>[Vec2(x, y)];
    for (var k = r.intRange(5, 40); k > 0; k--) {
      th += r.gauss() * 0.4;
      x += math.cos(th) * radius * 0.3;
      y += math.sin(th) * radius * 0.3;
      pts.add(Vec2(x, y));
    }
    final a = r.range(0, 2 * math.pi), d = r.range(100, 400);
    out.add(RetouchStroke(
      stroke: Stroke(id: NodeId('h$i'), radius: radius, hardness: 0.6, points: StrokePoints.fromVecs(pts)),
      toolId: 'heal',
      toolVersion: 1,
      data: OffsetToolData(Vec2(math.cos(a) * d, math.sin(a) * d)),
    ));
  }
  return out;
}

/// 放大到 1:1、等变清晰，然后三次平移到新区域（右 0.6、下 0.7、左 1.2 个视口，各用 250 ms 平移完停下）。等待期间
/// 每帧都请求下一帧（像用户还在操作），所以渲染如果堵住了帧会表现成长帧。每次记：停下 → 新区域清晰、从开始平移到
/// 清晰之后 300 ms 的最长帧、停下到清晰之间的最长帧和帧数
Future<Map<String, Object?>> sPanNew() => scenario('p_pan_new_area_x3', () async {
  final (tc, vp) = _viewer()!;
  final s = _oneToOne();
  tc.value = _zoomAbout(vp, s);
  await waitFor(_hiResReady);
  await sleep(1500);
  final pans = <Map<String, Object?>>[];
  var at = Offset.zero;
  for (final step in [Offset(-vp.width * 0.6, 0), Offset(0, -vp.height * 0.7), Offset(vp.width * 1.2, 0)]) {
    final from = at, to = at + step;
    final before = tileState(c).tiles.keys.toSet();
    final tPan = _now();
    final sw = Stopwatch()..start();
    while (sw.elapsedMilliseconds < 250) {
      at = Offset.lerp(from, to, sw.elapsedMilliseconds / 250)!;
      tc.value = _zoomAbout(vp, s, pan: at);
      await SchedulerBinding.instance.endOfFrame;
      SchedulerBinding.instance.scheduleFrame();
    }
    at = to;
    tc.value = _zoomAbout(vp, s, pan: at);
    final tStop = _now();
    final swStop = Stopwatch()..start();
    int? sharpMs;
    while (swStop.elapsedMilliseconds < 8000) {
      final st = tileState(c);
      if (st.complete && st.tiles.keys.toSet().difference(before).isNotEmpty) {
        sharpMs = swStop.elapsedMilliseconds;
        break;
      }
      SchedulerBinding.instance.scheduleFrame();
      await SchedulerBinding.instance.endOfFrame;
    }
    final tSharp = _now();
    final sw3 = Stopwatch()..start();
    while (sw3.elapsedMilliseconds < 300) {
      SchedulerBinding.instance.scheduleFrame();
      await SchedulerBinding.instance.endOfFrame;
    }
    await sleep(1200); // FrameTiming 批量送达
    final all = frameStats(tPan, tSharp + 300000);
    final after = frameStats(tStop, tSharp);
    pans.add({
      'stopToSharpMs': sharpMs,
      'maxFrame': all['maxFrame'],
      'maxTotal': all['maxTotal'],
      'maxFrameStopToSharp': after['maxFrame'],
      'framesStopToSharp': after['frames'],
      'newTiles': tileState(c).tiles.keys.toSet().difference(before).length,
    });
    await sleep(800);
  }
  return {'pans': pans};
});

/// 场景 3（画一笔）开始前多等的毫秒数。用来区分「画笔期间每一帧变慢了」和「前面的场景变快以后，
/// 画笔撞上了还没做完的后台工作（缩略图等）」：后者多等一会儿就消失
final int _preStrokeWaitMs =
    (_cfg['preStrokeWaitMs'] as int?) ?? const int.fromEnvironment('S8_PRE_STROKE_WAIT_MS');

late ProviderContainer c;
final _timings = <ui.FrameTiming>[];

/// 渲染提交的 pass（`debugPassTrace`）：名字、提交、返回（Timeline 微秒）、宽、高
final _passes = <(String, int, int, int, int)>[];

/// 实时会话（`effect` / `mask`）在界面线程上提交 pass 一共用了多少微秒（累计；7d 开头的 a）
final _liveSlotUs = <String, int>{};

/// 一帧之前的 600 ms 里提交了哪些渲染工作、出过哪些帧（时间线）。Impeller 上 pass 返回时命令只是提交了，
/// GPU 还没有执行，之后的帧要等它们做完：长帧里是什么，看这里。时间相对这一帧开始栅格化（负 = 之前），毫秒。
/// `F a..b` 别的帧的栅格化；`S 笔画数/draw 数/中间 pass/中途栅格化次数 面积 a..b` 一次笔画光栅化（从开始录制到
/// `await` 返回）；`P 面积 a..b` 不小于 0.5 MP 的 pass；`U` 上传；`D` 按帧限量的等待。小的 pass 只计数
Map<String, Object?> _workBefore(ui.FrameTiming f) {
  int us(ui.FrameTiming t, ui.FramePhase p) => t.timestampInMicroseconds(p) + _clockOffset;
  final start = us(f, ui.FramePhase.rasterStart), end = us(f, ui.FramePhase.rasterFinish);
  final from = start - 600000;
  String at(int a, int b) => '${((a - start) / 1000).round()}..${((b - start) / 1000).round()}';
  final ev = <(int, String)>[];
  for (final p in _timings) {
    final a = us(p, ui.FramePhase.rasterStart), b = us(p, ui.FramePhase.rasterFinish);
    if (identical(p, f) || b < from || a > end) continue;
    ev.add((a, 'F ${at(a, b)}'));
  }
  var small = 0, smallPx = 0, tiny = 0;
  for (final e in _passes) {
    if (e.$3 < from || e.$2 > end) continue;
    final px = e.$4 * e.$5;
    final mp = (px / 1e6).toStringAsFixed(1);
    if (e.$1.startsWith('strokes')) {
      final n = RegExp(r'\d+').allMatches(e.$1).map((m) => m.group(0)).toList();
      if (n.isNotEmpty && int.parse(n.first!) <= 2 && px < 1000000) {
        tiny++;
      } else {
        ev.add((e.$2, 'S ${n.join('/')} ${mp}MP ${at(e.$2, e.$3)}'));
      }
    } else if (e.$1 == 'upload') {
      ev.add((e.$2, 'U ${mp}MP ${at(e.$2, e.$3)}'));
    } else if (e.$1 == 'drain') {
      ev.add((e.$2, 'D ${at(e.$2, e.$3)}'));
    } else if (px >= 500000) {
      ev.add((e.$2, 'P ${mp}MP ${at(e.$2, e.$3)}'));
    } else {
      small++;
      smallPx += px;
    }
  }
  ev.sort((x, y) => x.$1.compareTo(y.$1));
  return {
    'smallPasses': small,
    'smallPassMP': _r(smallPx / 1e6),
    'tinyStrokeRasters': tiny,
    'timeline': [for (final e in ev.skip(math.max(0, ev.length - 60))) e.$2],
  };
}

final _rss = <(int, int)>[]; // (Timeline 微秒, 字节)

/// 界面线程被占住的时段（Timeline 微秒）：一个 2 ms 的定时器两次回调之间隔了 12 ms 以上。帧的 build / raster
/// 时间里看不到它（那段时间里一帧也开始不了），但这期间来的输入、要显示的 tile 都得等
final _uiGaps = <(int, int)>[];
int _lastTick = 0;

void watchUiThread() {
  _lastTick = _now();
  Timer.periodic(const Duration(milliseconds: 2), (_) {
    final now = _now();
    if (now - _lastTick > 12000) _uiGaps.add((_lastTick, now));
    _lastTick = now;
  });
}

/// [t0, t1] 里界面线程被占住的时段：最长的一段、合计（毫秒）
Map<String, Object?> uiGapsBetween(int t0, int t1) {
  var longest = 0, total = 0;
  for (final (a, b) in _uiGaps) {
    if (b < t0 || a > t1) continue;
    final d = (b < t1 ? b : t1) - (a > t0 ? a : t0);
    total += d;
    if (d > longest) longest = d;
  }
  return {'uiGapMaxMs': (longest / 1000).round(), 'uiGapSumMs': (total / 1000).round()};
}

/// [t0, t1] 里的渲染工作，按时间排（毫秒，相对 t0）：`P 面积 a..b` 不小于 0.2 MP 的 pass，`p×n a..b` 连着的小 pass，
/// `S 笔画/draw/中间/中途/格 面积 a..b` 笔画光栅化，`U 面积 a..b` 上传，`D a..b` 按帧限量的等待，`G a..b` 界面线程
/// 被占住
/// 时刻 [t] 前后的明细（时间相对 t，ms）：每个 pass 的名字、大小、提交..返回；每一帧的构建和栅格化。
/// 用来看「抬笔 → 清晰」这一段花在哪里（同样的 pass，时间不一样时）
List<String> traceAround(int t, {int beforeMs = 30, int afterMs = 260}) {
  final from = t - beforeMs * 1000, to = t + afterMs * 1000;
  String ms(int a) => ((a - t) / 1000).toStringAsFixed(1);
  final ev = <(int, String)>[];
  for (final e in _passes) {
    if (e.$3 < from || e.$2 > to) continue;
    ev.add((e.$2, '${e.$1} ${e.$4}x${e.$5} ${ms(e.$2)}..${ms(e.$3)}'));
  }
  for (final f in _timings) {
    int us(ui.FramePhase p) => f.timestampInMicroseconds(p) + _clockOffset;
    final b0 = us(ui.FramePhase.buildStart), r1 = us(ui.FramePhase.rasterFinish);
    if (r1 < from || b0 > to) continue;
    ev.add((b0, 'F build ${ms(b0)}..${ms(us(ui.FramePhase.buildFinish))} raster ${ms(us(ui.FramePhase.rasterStart))}..${ms(r1)}'));
  }
  ev.sort((a, b) => a.$1.compareTo(b.$1));
  return [for (final e in ev.take(200)) e.$2];
}

List<String> eventsBetween(int t0, int t1) {
  String at(int a, int b) => '${((a - t0) / 1000).round()}..${((b - t0) / 1000).round()}';
  final ev = <(int, int, String)>[];
  for (final e in _passes) {
    if (e.$3 < t0 || e.$2 > t1) continue;
    final px = e.$4 * e.$5;
    final mp = (px / 1e6).toStringAsFixed(1);
    if (e.$1.startsWith('strokes')) {
      final n = RegExp(r'\d+').allMatches(e.$1).map((m) => m.group(0)).toList();
      if (n.isEmpty || n.first == '0') continue;
      ev.add((e.$2, e.$3, 'S ${n.join('/')} ${mp}MP'));
    } else if (e.$1 == 'upload') {
      ev.add((e.$2, e.$3, 'U ${mp}MP'));
    } else if (e.$1 == 'wait' || e.$1 == 'drain') {
      ev.add((e.$2, e.$3, 'D'));
    } else if (px >= 200000) {
      ev.add((e.$2, e.$3, 'P ${mp}MP'));
    } else {
      ev.add((e.$2, e.$3, 'p'));
    }
  }
  for (final (a, b) in _uiGaps) {
    if (b < t0 || a > t1) continue;
    ev.add((a, b, 'G'));
  }
  ev.sort((x, y) => x.$1.compareTo(y.$1));
  final outList = <String>[];
  var i = 0;
  while (i < ev.length) {
    if (ev[i].$3 != 'p') {
      outList.add('${ev[i].$3} ${at(ev[i].$1, ev[i].$2)}');
      i++;
      continue;
    }
    var j = i;
    while (j + 1 < ev.length && ev[j + 1].$3 == 'p') {
      j++;
    }
    outList.add('p×${j - i + 1} ${at(ev[i].$1, ev[j].$2)}');
    i = j + 1;
  }
  return outList.length > 80 ? outList.sublist(0, 80) : outList;
}

/// [t0, t1]（Timeline 微秒）里提交的渲染工作的小结：pass 数和面积、笔画光栅化（次数、笔画数、draw 数、分的格数、
/// 中途栅格化的次数）、上传、按帧限量等了多久。回答「这一步重算了什么」
Map<String, Object?> workBetween(int t0, int t1) {
  var passes = 0, passPx = 0, rasters = 0, strokes = 0, draws = 0, cells = 0, flushes = 0;
  var uploads = 0, uploadPx = 0, waits = 0, waitUs = 0, rasterUs = 0;
  for (final e in _passes) {
    if (e.$2 < t0 || e.$2 > t1) continue;
    if (e.$1.startsWith('strokes')) {
      final n = [for (final m in RegExp(r'\d+').allMatches(e.$1)) int.parse(m.group(0)!)];
      if (n.isEmpty || n[0] == 0) continue;
      rasters++;
      strokes += n[0];
      if (n.length > 1) draws += n[1];
      if (n.length > 3) flushes += n[3];
      if (n.length > 4) cells += n[4];
      rasterUs += e.$3 - e.$2;
    } else if (e.$1 == 'upload') {
      uploads++;
      uploadPx += e.$4 * e.$5;
    } else if (e.$1 == 'wait' || e.$1 == 'drain') {
      waits++;
      waitUs += e.$3 - e.$2;
    } else {
      passes++;
      passPx += e.$4 * e.$5;
    }
  }
  return {
    'passes': passes,
    'passMP': _r(passPx / 1e6),
    'strokeRasters': rasters,
    'strokesDrawn': strokes,
    'strokeDraws': draws,
    'strokeCells': cells,
    'strokeFlushes': flushes,
    'strokeRasterMs': (rasterUs / 1000).round(),
    'uploads': uploads,
    'uploadMP': _r(uploadPx / 1e6),
    'paceWaits': waits,
    'paceWaitMs': (waitUs / 1000).round(),
  };
}

/// 与 FrameTiming 同一个单调时钟（微秒）；calibrateClock 核对过
int _now() => Timeline.now;

/// [t]（Timeline 微秒）之后开始构建的第一帧栅格化完成的时刻；这一帧还没有报上来时为 null（帧的时间是成批报的，
/// 要等几百毫秒）。「上屏」的时刻：tile 的状态换了之后，显示它们的那一帧画完。
/// 为什么不只看状态：tile 一提交给 GPU 就换状态的代码（子步骤 h 之前）里，GPU 还在画这批 tile，显示它们的那一帧
/// 要替它等（一个长帧）；等 GPU 做完才换状态的代码里这一帧很短。只比状态的话前者白占 GPU 那段时间的便宜
int? firstFrameDoneAfter(int t) {
  int? best;
  for (final f in _timings) {
    if (f.timestampInMicroseconds(ui.FramePhase.buildStart) + _clockOffset < t) continue;
    final r = f.timestampInMicroseconds(ui.FramePhase.rasterFinish) + _clockOffset;
    if (best == null || r < best) best = r;
  }
  return best;
}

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

/// 整图预览每次更新的时刻（Timeline 微秒）
final _previewAt = <int>[];

/// 这一个场景里要算「上屏」的预览更新：名字 → (起点, 看到预览更新的时刻)。场景结束、帧的时间报上来之后算
final _screenMarks = <String, (int, int)>{};

/// 从 [t0] 到「在 [seen] 之前最后一次更新的那份预览上屏」（显示它的那一帧栅格化完成）的毫秒数
int? previewShownMs(int t0, int seen) {
  int? at;
  for (final t in _previewAt) {
    if (t >= t0 && t <= seen) at = t;
  }
  if (at == null) return null;
  final r = firstFrameDoneAfter(at);
  return r == null ? null : ((r - t0) / 1000).round();
}

/// [t0, t1] 里画了不少于 5 笔的笔画光栅化：`笔画/draw/中间/中途/格 面积 a..b`（毫秒，相对 [origin]）
List<String> strokeRastersBetween(int t0, int t1, int origin) => [
  for (final e in _passes)
    if (e.$1.startsWith('strokes') && e.$2 >= t0 && e.$2 <= t1)
      if (RegExp(r'\d+').allMatches(e.$1).map((m) => int.parse(m.group(0)!)).toList() case final n when n.isNotEmpty && n[0] >= 5)
        '${n.join('/')} ${(e.$4 * e.$5 / 1e6).toStringAsFixed(1)}MP ${((e.$2 - origin) / 1000).round()}..${((e.$3 - origin) / 1000).round()}',
];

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
/// [t0]–[t1] 之间（与这一段有重叠的）上传、等待和 0.25 MP 以上的 pass，以及这一段里的每一帧，时间都从 [origin] 算
/// （ms）：看一件事落在另一件事的哪一段（例如拖动的第一次更新在等什么）
Map<String, Object?> timelineBetween(int t0, int t1, int origin) {
  double ms(int t) => _r((t - origin) / 1000);
  final events = [
    for (final e in _passes)
      if (e.$2 < t1 && e.$3 > t0 && (e.$1 == 'upload' || e.$1 == 'wait' || e.$1 == 'drain' || e.$4 * e.$5 >= 250000))
        [e.$1, ms(e.$2), _r((e.$3 - e.$2) / 1000), _r(e.$4 * e.$5 / 1e6)],
  ];
  final frames = [
    for (final f in _timings)
      if (f.timestampInMicroseconds(ui.FramePhase.vsyncStart) + _clockOffset >= t0 &&
          f.timestampInMicroseconds(ui.FramePhase.vsyncStart) + _clockOffset <= t1)
        [
          ms(f.timestampInMicroseconds(ui.FramePhase.vsyncStart) + _clockOffset),
          _r(f.buildDuration.inMicroseconds / 1000),
          _r(f.rasterDuration.inMicroseconds / 1000),
          _r(f.vsyncOverhead.inMicroseconds / 1000),
          _r((f.timestampInMicroseconds(ui.FramePhase.rasterStart) - f.timestampInMicroseconds(ui.FramePhase.buildFinish)) / 1000),
        ],
  ];
  // 界面线程被占住 12 ms 以上的时段（[watchUiThread] 的 2 ms 定时器没有按时跑）
  final gaps = [
    for (final (a, b) in _uiGaps)
      if (b > t0 && a < t1) [ms(a), _r((b - a) / 1000)],
  ];
  return {
    'events[name,startMs,durMs,MP]': events.length > 80 ? events.sublist(0, 80) : events,
    'eventsTotal': events.length,
    'frames[vsyncMs,build,raster,vsyncLag,rasterWait]': frames,
    'uiGaps[startMs,durMs]': gaps,
  };
}

Map<String, Object?> frameStats(int t0, int t1) {
  final fs = _timings.where((f) {
    final v = f.timestampInMicroseconds(ui.FramePhase.vsyncStart) + _clockOffset;
    return v >= t0 && v <= t1;
  }).toList();
  final build = [for (final f in fs) f.buildDuration.inMicroseconds / 1000.0];
  final raster = [for (final f in fs) f.rasterDuration.inMicroseconds / 1000.0];
  final total = [for (final f in fs) f.totalSpan.inMicroseconds / 1000.0];
  // vsync → 开始 build（界面线程在忙别的）、build 结束 → 开始栅格化（栅格线程在忙别的）
  final lag = [for (final f in fs) f.vsyncOverhead.inMicroseconds / 1000.0];
  final rasterWait = [
    for (final f in fs)
      (f.timestampInMicroseconds(ui.FramePhase.rasterStart) - f.timestampInMicroseconds(ui.FramePhase.buildFinish)) / 1000.0,
  ];
  final budget = 1000 / _refreshRate;
  int over(double ms) => [for (var i = 0; i < fs.length; i++) if (math.max(build[i], raster[i]) > ms) 1].length;
  return {
    'frames': fs.length,
    'build_p50': _r(_pct(build, .5)), 'build_p90': _r(_pct(build, .9)), 'build_p99': _r(_pct(build, .99)),
    'raster_p50': _r(_pct(raster, .5)), 'raster_p90': _r(_pct(raster, .9)), 'raster_p99': _r(_pct(raster, .99)),
    'total_p50': _r(_pct(total, .5)), 'total_p90': _r(_pct(total, .9)), 'total_p99': _r(_pct(total, .99)),
    'vsyncLag_p50': _r(_pct(lag, .5)), 'vsyncLag_p90': _r(_pct(lag, .9)), 'vsyncLag_max': fs.isEmpty ? null : _r(lag.reduce(math.max)),
    'rasterWait_p50': _r(_pct(rasterWait, .5)), 'rasterWait_p90': _r(_pct(rasterWait, .9)),
    'over16_7': fs.isEmpty ? null : _r(over(16.7) / fs.length),
    'overBudget': fs.isEmpty ? null : _r(over(budget) / fs.length),
    'maxFrame': fs.isEmpty ? null : _r([for (var i = 0; i < fs.length; i++) math.max(build[i], raster[i])].reduce(math.max)),
    // 帧的总跨度（vsync → 栅格化结束）的最大值：界面线程、栅格线程被渲染占住时帧开始得晚，build / raster 里看不出来
    'maxTotal': fs.isEmpty ? null : _r(total.reduce(math.max)),
    // 最长的那几帧各自是界面线程（build）还是栅格线程（raster）慢、发生在这一段开始之后多久（ms）
    'longFrames': [
      for (final i in ([for (var i = 0; i < fs.length; i++) i]
            ..sort((x, y) => math.max(build[y], raster[y]).compareTo(math.max(build[x], raster[x]))))
          .take(3))
        {
          'atMs': ((fs[i].timestampInMicroseconds(ui.FramePhase.vsyncStart) + _clockOffset - t0) / 1000).round(),
          'build': _r(build[i]),
          'raster': _r(raster[i]),
          ..._workBefore(fs[i]),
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

/// 1:1（物理像素）的缩放倍数；给了 [times] 时是它的这么多倍
double _oneToOne([double? times]) {
  final doc = c.read(documentProvider).doc!;
  // 输出尺寸按 S0（全尺寸源图）的像素：1:1 指全尺寸源图的像素
  final out = doc.chain.sizeOf(GeoSpace.output);
  final box = c.read(hiResDisplaySizeProvider)!;
  final dpr = ui.PlatformDispatcher.instance.views.first.devicePixelRatio;
  final one = out.width / (box.width * dpr);
  if (times == null) return one.clamp(1.0, 8.0);
  return (one * times).clamp(1.0, math.max(8.0, 8 * one));
}

/// 当前缩放对应的层级下，视口里可见的 tile 都已渲染（阶段 6 子步骤 c 之前：这一层整层渲染完）
bool _hiResReady() => tileState(c).complete;

// ── 场景 ──

Future<Map<String, Object?>> scenario(String name, Future<Map<String, Object?>> Function() body) async {
  await frames(3);
  await sleep(300);
  final timerBefore = await timerProbe();
  final t0 = _now();
  final wallStart = DateTime.now().millisecondsSinceEpoch;
  final extra = await body();
  final t1 = _now();
  final timerAfter = await timerProbe();
  await sleep(1200); // FrameTiming 批量送达
  final shown = {for (final e in _screenMarks.entries) e.key: previewShownMs(e.value.$1, e.value.$2)};
  _screenMarks.clear();
  return {'scenario': name, 'wallStart': wallStart, 'ms': ((t1 - t0) / 1000).round(), 'timer1ms': [timerBefore, timerAfter], ...frameStats(t0, t1), 'rssPeakMB': peakRss(t0, t1) >> 20, 'work': workBetween(t0, t1), if (shown.isNotEmpty) 'previewOnScreen': shown, ...extra};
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
  final tRelease = _now();
  exposure(0.3);
  c.read(isUserDraggingSliderProvider.notifier).set(false);
  final settle = await nextPreview(gRelease);
  _screenMarks['release'] = (tRelease, _now());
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
  final tCommit = _now();
  c.read(documentProvider.notifier).apply((d) => d.copyWith(geometry: d.geometry.withCropParams(draft)));
  c.read(cropEditModeProvider.notifier).set(false);
  final commit = await nextPreview(g2);
  _screenMarks['commit'] = (tCommit, _now());
  return {'enterCropEditMs': enter, 'rotateRerenderMs': rotate, 'commitToPreviewMs': commit, 'workCommit': workBetween(tCommit, _now())};
});

Future<Map<String, Object?>> s2ZoomPan() => scenario('2_zoom_1to1_pan_3s', () async {
  final (tc, vp) = _viewer()!;
  final s = _oneToOne(_sceneZoom);
  final sw = Stopwatch()..start();
  var lastTileChange = 0;
  final stopTileWatch = listenTiles(c, (_) => lastTileChange = _now());
  // 7d 第二个会话：蒙版提示的 tile 换了的时刻（7d 之前没有这一项：不记）
  final maskChanges = <int>[];
  final stopMaskWatch = c.listen(viewportRenderProvider, (prev, next) {
    final a = prev == null ? null : _maskTilesOf(prev), b = _maskTilesOf(next);
    if (b != null && !identical(a, b)) maskChanges.add(_now());
  });
  final tZoom = _now();
  tc.value = _zoomAbout(vp, s);
  final sharp = await waitFor(_hiResReady);
  final sharpChange = lastTileChange;
  stopTileWatch();
  await frames(2);
  final sharpMs = sw.elapsedMilliseconds;
  await sleep(400);
  stopMaskWatch.close();
  final sharpShown = sharpChange == 0 ? null : firstFrameDoneAfter(sharpChange);
  // 7d 第二个会话：放大之后的那几批（蒙版提示 tile、效果 tile 各一段）和整图的蒙版提示
  final batches = _vpBatches(tZoom, _now());
  final maskShown = [for (final t in maskChanges) firstFrameDoneAfter(t)];
  final sw2 = Stopwatch()..start();
  while (sw2.elapsedMilliseconds < 3000) {
    final t = sw2.elapsedMilliseconds / 1000;
    final pan = Offset(math.sin(2 * math.pi * t / 3) * vp.width * 0.8, math.sin(4 * math.pi * t / 3) * vp.height * 0.4);
    tc.value = _zoomAbout(vp, s, pan: pan);
    await SchedulerBinding.instance.endOfFrame;
    SchedulerBinding.instance.scheduleFrame();
  }
  return {'zoom': _r(s), 'firstZoomIncludesHiResSource': true, 'zoomToHiResLevelMs': sharp, 'zoomToSharpFrameMs': sharpMs,
    'viewport': viewportPerf(c),
    'zoomToSharpOnScreenMs': sharpShown == null ? null : ((sharpShown - tZoom) / 1000).round(), 'hiResLevels': tileState(c).levels, 'hiResTiles': tileState(c).tiles.length,
    // 7d 第二个会话：放大 → 蒙版提示的 tile 每次换上的那一帧上屏（ms）、最后那一刻有几个
    'zoomToMaskTilesOnScreenMs': [for (final t in maskShown) t == null ? null : ((t - tZoom) / 1000).round()],
    'maskTiles': _maskTilesOf(c.read(viewportRenderProvider))?.length,
    'vp': batches};
});

/// 视口状态里蒙版提示的 tile（7d 起有；之前的产品代码没有这个字段：null）
Map<Object?, Object?>? _maskTilesOf(ViewportRenderState s) {
  final dynamic d = s;
  try {
    return d.maskTiles as Map<Object?, Object?>;
  } on NoSuchMethodError {
    return null;
  }
}

/// 120 Hz 合成触摸事件画一笔（压力递增）。返回每个事件的延迟（事件时间 → 包含它的帧上屏）
Future<Map<String, Object?>> s3Stroke() => _stroke('3_1to1_draw_stroke_2s_120hz', 0, _preStrokeWaitMs);

/// `"strokeOtherAfterIdleMs": 8000`（阶段 6 审查的收尾，第 10 项的真机核对）：场景 3 画完（那个组件成了「正在画的」）
/// 之后空闲这么久——预加载把源图区域、粗一层的中间结果、视口外那一圈都做完——再在**另一个**局部调整的画笔组件上
/// 画一笔。它的覆盖率在缓存里是最先淘汰的一档，预加载的东西不该把它挤出去：挤出去的话这一笔要把那个组件从头
/// 重画（`bigStrokeRasters` 里看得到，抬笔 → 清晰从 0.15 s 变成 0.7 s）
final int _strokeOtherAfterIdleMs = (_cfg['strokeOtherAfterIdleMs'] as int?) ?? 0;

Future<Map<String, Object?>> s3bStrokeOther() =>
    _stroke('3b_stroke_other_component_after_idle', 1, _strokeOtherAfterIdleMs);

Future<Map<String, Object?>> _stroke(String name, int localIndex, int waitMs) => scenario(name, () async {
  if (waitMs > 0) await sleep(waitMs);
  // 场景 2 停在哪个倍数就在哪个倍数上画
  final zoom = _sceneZoom == null ? null : _viewer()?.$1.value.getMaxScaleOnAxis();
  final local = _brushLocal(localIndex);
  if (local == null) return {'error': 'no brush local'};
  // 局部调整的 overlay 只在局部调整页上显示（5c 手测 D4）：先切到那一页，结束时切回
  final toolBefore = c.read(developToolProvider);
  c.read(developToolProvider.notifier).set(DevelopTool.local);
  final tSelect = _now();
  c.read(selectedLocalIdProvider.notifier).set(local);
  await frames(3);
  int strokeCount() => _strokeCount(local);

  final strokesBefore = strokeCount();
  // 落笔前超清的状态：画的过程中又渲染了 tile（数量变了、complete 变过）说明有别的东西触发了超清
  final hiAtDown = tileState(c);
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
  var lastTileChange = 0;
  final tileChanges = <int>[];
  final stopTileWatch = listenTiles(c, (_) {
    lastTileChange = _now();
    tileChanges.add(lastTileChange);
  });
  final hiBefore = tileState(c);
  final hiChangedDuringStroke = !identical(hiBefore.tiles, hiAtDown.tiles);
  final up = _now();
  GestureBinding.instance.handlePointerEvent(PointerUpEvent(
      pointer: pointer, position: pos(n - 1), kind: PointerDeviceKind.touch, timeStamp: Duration(microseconds: up)));
  await frames(2);
  final committed = strokeCount() == strokesBefore + 1;
  int? sinceUp(int? waited) => waited == null ? null : ((_now() - up) / 1000).round();
  // 两个同时等：放大之后整图预览让超清先画（6g），预览可以比 tile 晚出来
  final previewWait = committed ? nextPreview(g0).then(sinceUp) : Future<int?>.value();
  final sharpWait = committed
      ? waitFor(() => !identical(tileState(c).tiles, hiBefore.tiles) && _hiResReady()).then(sinceUp)
      : Future<int?>.value();
  final commitSharp = await sharpWait;
  final sharpChange = lastTileChange;
  stopTileWatch();
  final workUpToSharp = workBetween(up, _now());
  final commitPreview = await previewWait;
  if (commitPreview != null) _screenMarks['strokeUp'] = (up, _now());
  await sleep(1200);
  // 抬笔 → 直方图按包含这一笔的文档算完（直方图不在画面上时没有这个数）
  int? upToHistogram;
  for (final (t, doc) in _histAt) {
    if (t < up || doc is! EditDocument) continue;
    final l = doc.localById(local);
    final n = l == null ? -1 : l.components.whereType<BrushComponent>().fold(0, (n, b) => n + b.strokes.length);
    if (n == strokesBefore + 1) {
      upToHistogram = ((t - up) / 1000).round();
      break;
    }
  }
  final sharpShown = commitSharp == null || sharpChange == 0 ? null : firstFrameDoneAfter(sharpChange);
  // 从选中到这里，哪些光栅化重画了一个组件的大半笔画（时间相对抬笔）
  final bigRasters = strokeRastersBetween(tSelect, _now(), up);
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
    if (zoom != null) 'zoom': _r(zoom),
    'events': eventTimes.length, 'dispatchLag_p50': _r(_pct(lagMs, .5)), 'dispatchLag_p90': _r(_pct(lagMs, .9)),
    'latency_p50': _r(_pct(lat, .5)), 'latency_p90': _r(_pct(lat, .9)), 'latency_p99': _r(_pct(lat, .99)),
    'upToPreviewMs': commitPreview, 'upToHiResMs': commitSharp, 'workUpToSharp': workUpToSharp,
    'upToHistogramMs': upToHistogram, 'histogramsAfterUp': _histAt.where((e) => e.$1 >= up).length,
    'upToHiResOnScreenMs': sharpShown == null ? null : ((sharpShown - up) / 1000).round(),
    'selectToUpMs': ((up - tSelect) / 1000).round(), 'bigStrokeRasters': bigRasters,
    'hiResTilesAtDown': hiAtDown.tiles.length, 'hiResCompleteAtDown': hiAtDown.complete,
    'hiResTilesAtUp': hiBefore.tiles.length, 'hiResChangedDuringStroke': hiChangedDuringStroke,
    'strokeCommitted': strokeCount() == strokesBefore + 1, 'area': '${area.left.round()},${area.top.round()} ${area.width.round()}x${area.height.round()}',
    // 抬笔前后的明细（相对抬笔，ms）：tile 状态每次变化的时刻、每个 pass、每一帧
    'tileChangesAfterUpMs': [for (final t in tileChanges) _r((t - up) / 1000)],
    'afterUp': traceAround(up),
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

  // 每次 sharpAfter：做事的时刻、tile 的表最后一次变的时刻（0 = 没变过 / 超时）。「上屏」的时间最后一起算
  final shots = <(int, int)>[];
  // 每次 sharpAfter 的细节：从做事到状态说清晰之间的渲染工作（时间线）、界面线程被占住的时间
  final shotDetail = <Map<String, Object?>>[];

  /// 做一件事，量到「可见区域重新清晰」的毫秒数。状态一直没变（要的 tile 本来就在画面上）时记 0
  Future<int?> sharpAfter(void Function() act) async {
    final before = tileState(c).tiles;
    var lastChange = 0;
    final stop = listenTiles(c, (_) => lastChange = _now());
    final sw = Stopwatch()..start();
    final t0 = _now();
    act();
    var changed = false;
    final ok = await waitFor(() {
      if (!identical(tileState(c).tiles, before)) changed = true;
      return _hiResReady() && (changed || sw.elapsedMilliseconds > 600);
    }, timeoutMs: 60000);
    stop();
    shots.add((t0, ok == null || !changed ? 0 : lastChange));
    final t1 = _now();
    shotDetail.add({'ms': ((t1 - t0) / 1000).round(), ...uiGapsBetween(t0, t1), 'events': eventsBetween(t0, t1)});
    if (ok == null) return null;
    await frames(1);
    return changed ? sw.elapsedMilliseconds : 0;
  }

  // 平移到没看过的地方（每次更远）、再回到正中（看过）
  // 每次平移之后视口仍然整个在图像里（原来第三次平移出了图像，没有可见的 tile，等满 60 秒超时）
  final box = c.read(hiResDisplaySizeProvider)!;
  final maxX = math.max(0.0, (box.width * s - vp.width) / 2), maxY = math.max(0.0, (box.height * s - vp.height) / 2);
  final stepX = math.min(vp.width * 0.9, maxX / 3), stepY = math.min(vp.height * 0.3, maxY);
  final panNew = <int?>[], panBack = <int?>[];
  for (var i = 1; i <= 3; i++) {
    final pan = Offset(-stepX * i, (i.isEven ? 1 : -1) * stepY);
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

  // 拖曝光 2 s：超清的画面换了几次（tile 的图换了才算）、整图预览更新了几次。
  // 先停 2.5 s：空闲时把粗一层的中间结果备好（之前紧跟在撤销 / 重做后面开始拖，备不上——用户也总要先找到滑块）
  // 7b 第八段探针：拖动前 2.5 s 里视口在忙什么（每 10 ms 看一次，记变化）、各 pass 的次数和时间
  final tPause = _now();
  final vpn = c.read(viewportRenderProvider.notifier);
  final busyLog = <String>[];
  var lastBusy = '?';
  final busyTimer = Timer.periodic(const Duration(milliseconds: 10), (_) {
    // ignore: invalid_use_of_visible_for_testing_member
    final b = vpn.debugBusy;
    if (b != lastBusy) {
      busyLog.add('${((_now() - tPause) / 1000).round()} ${b.isEmpty ? "-" : b}');
      lastBusy = b;
    }
  });
  await sleep(2500);
  busyTimer.cancel();
  final tPause1 = _now();
  final pauseByName = <String, List<int>>{};
  for (final e in _passes) {
    if (e.$2 < tPause || e.$2 > tPause1) continue;
    final k = e.$1.replaceAll(RegExp(r"\d+"), "#");
    final v = pauseByName.putIfAbsent(k, () => [0, 0, 1 << 40, 0]);
    v[0]++;
    v[1] += e.$3 - e.$2;
    if (e.$2 < v[2]) v[2] = e.$2;
    if (e.$3 > v[3]) v[3] = e.$3;
  }
  final pauseProbe = {
    'busy': busyLog,
    'passes': [
      for (final MapEntry(:key, :value) in pauseByName.entries)
        '$key ×${value[0]} ${(value[1] / 1000).round()}ms @${((value[2] - tPause) / 1000).round()}..${((value[3] - tPause) / 1000).round()}',
    ],
    'events': eventsBetween(tPause, tPause1),
  };
  final viewportBeforeDrag = {...viewportPerf(c), 'pauseProbe': pauseProbe};
  final g0 = _gen;
  var hiUpdates = 0;
  var lastTiles = tileState(c).tiles;
  // 拖动开始 → tile 第一次换（拖滑块时粗一层的话，第一批要把粗一层的中间结果现算出来）；各次更新之间的间隔
  int? firstUpdateMs;
  final updateAt = <int>[];
  final dragLevels = <int>{};
  final tDrag = _now();
  final closeSub = listenTiles(c, (tiles) {
    if (tiles.isNotEmpty && !identical(tiles, lastTiles)) {
      hiUpdates++;
      firstUpdateMs ??= ((_now() - tDrag) / 1000).round();
      updateAt.add(_now());
      dragLevels.addAll(tileState(c).levels);
    }
    lastTiles = tiles;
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
  final emptyDuringDrag = tileState(c).tiles.isEmpty;
  final firstDragUpdateMs = firstUpdateMs;
  final levelsDuringDrag = dragLevels.toList()..sort();
  final dragGaps = [for (var i = 1; i < updateAt.length; i++) (updateAt[i] - updateAt[i - 1]) / 1000.0];
  final dragFrames = frameStats(tDrag, _now());
  // 拖动开始前这一刻视口的状态（粗一层备好了没有）、拖动途中的渲染工作（时间线只留开头的一段）
  final dragWork = workBetween(tDrag, _now());
  final dragEvents = eventsBetween(tDrag, tDrag + 1500000);
  final release = await sharpAfter(() {
    docs.edit((d) => d.copyWith(develop: dev.copyWith(exposure: 0.1)));
    c.read(isUserDraggingSliderProvider.notifier).set(false);
  });
  closeSub();

  // 预加载：停够久（预加载做完了）再平移不到一个 tile——应当马上清晰；预加载进行中（停 800 ms）平移回去、
  // 改一次曝光——预加载要让路，多等的就是它的代价
  await sleep(3000);
  final near = Offset(-math.min(vp.width * 0.35, maxX), 0);
  await sharpAfter(() => tc.value = _zoomAbout(vp, s, pan: near));
  await sleep(800);
  await sharpAfter(() => tc.value = _zoomAbout(vp, s));
  await sleep(800);
  await sharpAfter(() => docs.apply((d) => d.copyWith(develop: d.develop.copyWith(exposure: base.exposure + 0.27))));

  int? med(List<int?> v) {
    final x = [for (final e in v) ?e]..sort();
    return x.isEmpty ? null : x[x.length ~/ 2];
  }

  // 「上屏」：帧的时间报上来之后算。顺序与上面的调用相同：平移（新、回）×3、滑块 ×3、滑块改回、撤销 ×3、重做 ×3、松手
  await sleep(500);
  final screen = <int?>[
    for (final (t0, change) in shots)
      if (change == 0) 0 else switch (firstFrameDoneAfter(change)) { final int r => ((r - t0) / 1000).round(), null => null },
  ];
  List<int?> shown(int from, int n, [int step = 1]) => [for (var i = 0; i < n; i++) screen[from + i * step]];

  return {
    'panNewToSharpMs': panNew, 'panNewToSharp_med': med(panNew),
    'panBackToSharpMs': panBack, 'panBackToSharp_med': med(panBack),
    'sliderToSharpMs': slider, 'sliderToSharp_med': med(slider), 'sliderBackToSharpMs': sliderBack,
    'undoToSharpMs': undo, 'undoToSharp_med': med(undo),
    'redoToSharpMs': redo, 'redoToSharp_med': med(redo),
    'dragMs': dragMs, 'hiResUpdatesDuringDrag': hiDuringDrag, 'previewRendersDuringDrag': previewsDuringDrag,
    'hiResEmptyAtDragEnd': emptyDuringDrag, 'releaseToSharpMs': release,
    'dragFirstUpdateMs': firstDragUpdateMs, 'dragLevels': levelsDuringDrag,
    'dragUpdateGap_p50': _r(_pct(dragGaps, .5)), 'dragUpdateGap_p90': _r(_pct(dragGaps, .9)),
    'dragMaxFrame': dragFrames['maxFrame'], 'dragMaxTotal': dragFrames['maxTotal'], 'dragTotal_p90': dragFrames['total_p90'],
    'dragWork': dragWork, 'dragEvents': dragEvents, 'viewportBeforeDrag': viewportBeforeDrag,
    'onScreen': {
      'panNew': shown(0, 3, 2), 'panBack': shown(1, 3, 2), 'slider': shown(6, 3), 'sliderBack': screen[9],
      'undo': shown(10, 3), 'redo': shown(13, 3), 'release': screen[16],
      'panPrefetched': screen[17], 'panBackDuringPrefetch': screen[18], 'sliderDuringPrefetch': screen[19],
    },
    // 顺序同上：0–5 平移（新、回交替），6–8 滑块，9 滑块改回，10–12 撤销，13–15 重做，16 松手，
    // 17 预加载过的地方，18 / 19 预加载进行中平移回去 / 改曝光
    'shots': shotDetail,
    'hiResTiles': tileState(c).tiles.length,
    'viewport': viewportPerf(c),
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
    if (_uiProbe) startUiProbe();
    await sleep(50);
    final t0 = _now();
    // 撤销 / 重做这一下同步占了界面线程多久（文档换了、各处的监听跑完）
    final syncMs = <double>[];
    for (var i = 0; i < 20; i++) {
      final g0 = _gen;
      final a = _now();
      c.read(documentProvider.notifier).undo();
      syncMs.add((_now() - a) / 1000);
      undo.add(await nextPreview(g0));
      if (_undoGapMs > 0) await sleep(_undoGapMs);
    }
    for (var i = 0; i < 20; i++) {
      final g0 = _gen;
      final a = _now();
      c.read(documentProvider.notifier).redo();
      syncMs.add((_now() - a) / 1000);
      redo.add(await nextPreview(g0));
      if (_undoGapMs > 0) await sleep(_undoGapMs);
    }
    List<double> ms(List<int?> v) => [for (final x in v) if (x != null) x.toDouble()];
    final tEnd = _now();
    Map<String, Object?> causes = const {};
    if (_uiProbe) {
      // 帧的时间是成批报的：等它们到了再归因，然后停掉探针
      await sleep(1500);
      causes = lagCauses(t0, tEnd);
      stopUiProbe();
    }
    return {
      'undoSync_p50': _r(_pct(syncMs, .5)), 'undoSync_p90': _r(_pct(syncMs, .9)), 'undoGapMs': _undoGapMs,
      ...uiGapsBetween(t0, tEnd), ...causes,
      'undo_p50': _r(_pct(ms(undo), .5)), 'undo_p90': _r(_pct(ms(undo), .9)), 'undo_max': _r(ms(undo).fold(0.0, math.max)),
      'redo_p50': _r(_pct(ms(redo), .5)), 'redo_p90': _r(_pct(ms(redo), .9)), 'redo_max': _r(ms(redo).fold(0.0, math.max)),
      'timeouts': undo.where((x) => x == null).length + redo.where((x) => x == null).length,
    };
  });
}

Future<void> runFor(String label) async {
  // `r<N>`：更像真实使用的文档（realisticDocument），N 是笔数的上限
  final realistic = label.startsWith('r');
  final n = label == 'empty' ? 0 : int.parse(realistic ? label.substring(1) : label);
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
      : realistic
      ? realisticDocument(strokes: n, srcW: sw, srcH: sh)
      // `"cloneStrokes": 0`：修饰层里已有几笔仿制（默认 100；仿制的场景要「没有别的修饰」和「已有 100 笔」各一份）
      : syntheticDocument(strokes: n, srcW: sw, srcH: sh, cloneStrokes: (_cfg['cloneStrokes'] as int?) ?? 100);
  sidecar.writeAsStringSync(jsonEncode({'version': kSidecarVersion, 'params': doc.toJson(), 'rating': 0, 'flag': 'none'}));
  final sidecarMB = sidecar.existsSync() ? sidecar.lengthSync() / (1 << 20) : 0.0;

  final t0 = _now();
  final g0 = _gen;
  final sw0 = Stopwatch()..start();
  await c.read(shotsNotifierProvider.notifier).addFiles([path]);
  final addFilesMs = sw0.elapsedMilliseconds;
  // 「打开 → 预览」原来的口径：预览更新过（_gen 变了）而且图已经是新的。_gen 可以在解码完成之前就变（切图时
  // 旧图的预览再画了一次），那时这个数其实是「解码完成」。另记两个不含糊的：图换成新的那一刻、之后第一次预览更新
  var tDecoded = 0;
  int? oldStyleMs;
  final firstPreview = await waitFor(() {
    if (c.read(imageNotifierProvider).value?.path != path) return false;
    if (tDecoded == 0) tDecoded = _now();
    if (_gen > g0) oldStyleMs ??= sw0.elapsedMilliseconds;
    return _previewAt.any((t) => t >= tDecoded);
  }, timeoutMs: 300000);
  final openMs = oldStyleMs ?? sw0.elapsedMilliseconds;
  final firstPreviewMs = sw0.elapsedMilliseconds;
  final tOpened = _now();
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
  if (_heal40) {
    final g = _gen;
    final cur = c.read(documentProvider).doc!;
    c.read(documentProvider.notifier).applyLoaded(cur.copyWith(
      geometry: const DocumentGeometry(orient: OrientGeometry(quarterTurns: 1, straighten: 0.5)),
      retouch: RetouchStack(layers: [RetouchLayer(id: const NodeId('r_heal'), strokes: _heal40Strokes(sw, sh))]),
    ));
    await nextPreview(g);
  }
  await sleep(1500);
  out({'n': label, 'event': 'open', 'docLoaded': docLoaded, 'loadedLocals': loaded?.locals.length, 'loadedMarks': gotMarks, 'sidecarMB': _r(sidecarMB), 'addFilesMs': addFilesMs, 'openToPreviewMs': firstPreview == null ? null : openMs,
    'openToDecodedMs': tDecoded == 0 ? null : ((tDecoded - t0) / 1000).round(),
    'openToFirstPreviewMs': firstPreview == null ? null : firstPreviewMs,
    'openToPreviewOnScreenMs': firstPreview == null ? null : previewShownMs(t0, tOpened),
    'rssPeakMB': peakRss(t0, _now()) >> 20, 'work': workBetween(t0, _now()),
    'img': '${c.read(imageNotifierProvider).value?.width}x${c.read(imageNotifierProvider).value?.height}'});

  if (_heal40 || _panOnly) {
    if (label != 'empty') out({'n': label, ...await sPanNew(), ...?cacheStats(c)});
    return;
  }
  // 快照子文档在可见区域上冷算（s8_snapshot_prep.dart）
  if (_snapshotPrep) {
    if (label != 'empty') await runSnapshotPrep(label);
    return;
  }
  // 文档里真放一个恢复历史画面（s8_restore_prep.dart）
  if (_restorePrep) {
    if (label != 'empty') await runRestorePrep(label);
    return;
  }
  // 阶段 7 的基线（s7_brush_scenarios.dart）
  if (_s7) {
    await runS7(label);
    return;
  }
  final skip = _skip.split(',').where((e) => e.isNotEmpty).toSet();
  if (_withLocal != null && label != 'empty') {
    final g = _gen;
    final cur = c.read(documentProvider).doc!;
    c.read(documentProvider.notifier).applyLoaded(switch (_withLocal) {
      'restore' => withHistoryRestore(cur, syntheticSnapshot(cur, SyntheticSnapshotKind.b, 0), 'h_perf', cover: 0.1),
      'exposure' => withExposureLocal(cur, 0.5, 'perf', cover: 0.1),
      _ => throw ArgumentError.value(_withLocal, 'withLocal'),
    });
    await nextPreview(g);
    await sleep(3000);
    out({'n': label, 'event': 'withLocal', 'withLocal': _withLocal,
      'locals': c.read(documentProvider).doc?.locals.length, ...?cacheStats(c)});
  }
  // 7b 第四段：原场景前先让画笔工具指着第一个带画笔的局部调整（`"armLocal": "on"` 蒙版提示开、`"off"` 关），
  // 量画笔工具指着时缓存里留着的覆盖率对平移回看、撤销、滑块拖回来的影响
  if (_armLocal != null && label != 'empty') {
    final armed = await _armTool(S7Tool.local);
    c.read(maskOverlayVisibleProvider.notifier).set(_armLocal == 'on');
    await sleep(3000);
    out({'n': label, 'event': 'armLocal', 'mask': _armLocal, 'armed': armed != null, 'cache': _cacheStats()});
  }
  for (final (id, s) in [
    ('1', s1Static),
    ('4', s4Slider),
    ('5', s5RotateStraighten),
    ('2', s2ZoomPan),
    ('3', s3Stroke),
    if (_strokeOtherAfterIdleMs > 0) ('3b', s3bStrokeOther),
    ('7', s7Resharpen),
  ]) {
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

/// Windows 的定时器默认 15.6 ms 一格（别的程序把系统的定时器精度调高时才是 1 ms）：脚本里「等到……」是每 5 ms
/// 看一次，一格 15.6 ms 的时候所有短于它的时间都量成 15–16 ms（2026-11-23：同一份代码的「撤销 → 预览」一次量到
/// 6–7 ms、一次 15 ms，只因为后台开没开着调高精度的程序）。这里把精度固定调到 1 ms
void raiseTimerResolution() {
  if (!Platform.isWindows) return;
  try {
    ffi.DynamicLibrary.open('winmm.dll').lookupFunction<ffi.Uint32 Function(ffi.Uint32), int Function(int)>(
      'timeBeginPeriod',
    )(1);
  } catch (_) {}
  // Windows 11：窗口不可见（被别的窗口整个挡住、最小化）时系统不理进程自己的定时器精度请求，后台进程还会被降速
  // （EcoQoS）。量的时候有人在用这台电脑，窗口随时可能被挡住：请求对这个进程两样都不做
  // （SetProcessInformation / ProcessPowerThrottling：ControlMask = 执行速度 | 忽略定时器精度，StateMask = 0）
  try {
    final k32 = ffi.DynamicLibrary.open('kernel32.dll');
    final current = k32.lookupFunction<ffi.IntPtr Function(), int Function()>('GetCurrentProcess');
    final setInfo = k32.lookupFunction<
      ffi.Int32 Function(ffi.IntPtr, ffi.Int32, ffi.Pointer<ffi.Uint32>, ffi.Uint32),
      int Function(int, int, ffi.Pointer<ffi.Uint32>, int)
    >('SetProcessInformation');
    final state = pkg_ffi.calloc<ffi.Uint32>(3);
    state[0] = 1; // PROCESS_POWER_THROTTLING_CURRENT_VERSION
    state[1] = 0x1 | 0x4; // EXECUTION_SPEED | IGNORE_TIMER_RESOLUTION
    state[2] = 0;
    _timerThrottlingOff = setInfo(current(), 4 /* ProcessPowerThrottling */, state, 12) != 0;
    pkg_ffi.calloc.free(state);
  } catch (_) {}
}

/// [raiseTimerResolution] 里「不受节流」的请求成功了没有（写进 start 事件）
bool _timerThrottlingOff = false;

/// 定时器现在有多准：连着等 5 次 1 ms，实际用的毫秒数的中位数（1–2 = 正常；15–16 = 系统定时器是粗的那一档）
Future<double> timerProbe() async {
  final v = <double>[];
  for (var i = 0; i < 5; i++) {
    final a = _now();
    await Future<void>.delayed(const Duration(milliseconds: 1));
    v.add((_now() - a) / 1000);
  }
  v.sort();
  return _r(v[2]);
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // 画笔场景读预览区的时间线（`debugSelEvents`）：产品里不记
  ViewportRenderNotifier.debugRecordSelEvents = true;
  raiseTimerResolution();
  applyPerfSwitches(_cfg);
  if (_orient != null) {
    await SystemChrome.setPreferredOrientations(
      _orient == 'landscape'
          ? const [DeviceOrientation.landscapeLeft, DeviceOrientation.landscapeRight]
          : const [DeviceOrientation.portraitUp],
    );
  }
  await EasyLocalization.ensureInitialized();
  await DebugLogService.instance.ensureLoaded();
  await NotificationManager.instance.init();
  // 触控笔模式的偏好跟着包留在设备上（之后装上的 app 也读）：默认的轮次先删掉（关、没提示过，合成的是触摸事件，不会
  // 提示）；[_s7Stylus] 的轮次写上开、已经提示过（不弹第一次用笔的提示）。没有这个设置的代码不读这两个键
  await _restorePrefs();
  await _setStylusPrefs(_s7Stylus);
  await _setPressurePrefs(_s7Pressure);
  await _setSmoothingPref(_s7Smooth);
  // sidecar 一律开着（与 app 默认值相同），不读、也不改用户保存的偏好：
  // 两个平台都走同样的读写路径（PLK110 上用户关掉了自动保存）
  c = ProviderContainer(overrides: [sidecarEnabledProvider.overrideWith(_SidecarOn.new)]);
  // 局部画笔的大小钉在 0.03（`"brushRadius"` 可以改）：场景 3 和画笔场景（s7）的局部画笔都经 overlay 落笔，用的是 app 的
  // 画笔设置。笔的宽度决定覆盖率的面积和一笔碰到几个 tile，默认值变了（0.03 → 0.015）之后的数要和之前的可比
  c.read(brushSettingsProvider.notifier).setRadius(_perfBrushRadius);
  final spotWorkers = _spotWorkers;
  if (spotWorkers != null) setSpotWorkers(spotWorkers);
  c.listen(renderedPreviewGenerationProvider, (_, _) => _previewAt.add(_now()));
  SchedulerBinding.instance.addTimingsCallback(_timings.addAll);
  watchUiThread();
  debugPassTrace = (what, t0, t1, w, h) {
    _passes.add((what, t0, t1, w, h));
    // 7b 第六段 b：实时会话的 pass 按会话记
    final slot = ViewportRenderNotifier.debugLiveSlotNow;
    if (slot != null && !what.startsWith('strokes') && what != 'wait') {
      final work = c.read(viewportRenderProvider.notifier).debugLiveWork[slot]!;
      work[1]++;
      work[2] += w * h;
    }
    // 7d 开头的 a：实时会话在界面线程上提交它的 pass（含笔画光栅化）一共用了多久，按会话记
    if (slot != null && what != 'wait') _liveSlotUs[slot] = (_liveSlotUs[slot] ?? 0) + (t1 - t0);
  };
  hookHistogram((doc) => _histAt.add((_now(), doc)));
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
    'source': p.basename(_source), 'clockOffsetUs': _clockOffset, 'clockMedianUs': _clockMedianUs,
    'timerThrottlingOff': _timerThrottlingOff, 'timer1ms': await timerProbe(),
    'brushRadius': c.read(brushSettingsProvider).radius, 'stylus': _s7Stylus, 'pressure': _s7Pressure ?? 'none', 'smooth': _s7Smooth});

  // 先打开一次原图（不带 sidecar）拿到解码尺寸，合成文档按它生成
  await runFor('empty');
  for (final label in _ns.split(',').where((s) => s.isNotEmpty && s != 'empty')) {
    try {
      await runFor(label);
    } catch (e, st) {
      out({'n': label, 'error': '$e', 'stack': '$st'.split('\n').take(6).join(' | ')});
    }
  }
  // 跑的过程中可能也改过（录屏的第一次用笔）
  await _restorePrefs();
  out({'event': 'done', 'maxRssMB': ProcessInfo.maxRss >> 20});
  await sleep(2000);
  exit(0);
}

class _SidecarOn extends SidecarEnabledNotifier {
  @override
  bool build() => true;
}
