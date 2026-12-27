// Performance baseline: starts the real app, runs its scenarios on synthetic documents and prints
// JSON.
//
// On Android, start the watchdog on the host first (tool/perf/android_watchdog.ps1). On Windows,
// tool/perf/gpu_sampler.ps1 samples GPU memory.
//
//   flutter run --profile -t tool/perf/s8_perf_main.dart \
//     --dart-define=S8_SOURCE=<RAW or standard image> --dart-define=S8_WORK=<writable folder> \
//     [--dart-define=S8_N=empty,0,100,500,1000,2000] [--dart-define=S8_SKIP=2,3]
//
// The ProviderContainer of the script always turns sidecars on, without reading or changing the
// preference of the user, and checks that the opened document is the one written to the sidecar
// (docLoaded in the output). The sidecar has the v1 format, so "open → preview" includes the
// migration to v2. Edits go through DocumentNotifier.
//
// For each N it copies the source to a new file, writes the v1 sidecar of the synthetic document
// beside it, opens it like a user (ShotsNotifier.addFiles) and runs the scenarios in this order:
//   1  idle in fit view for 3 s
//   4  drag exposure in fit view for 2 s
//   5  rotate by 90°, then drag straighten
//   2  zoom to 1:1 (time until sharp) and pan for 3 s
//   3  paint for 2 s at 1:1 with synthetic pointer events at 120 Hz
//   7  at 1:1: time until sharp again after panning to new and seen areas, an exposure change, and
//      undo / redo; tile updates while dragging exposure for 2 s; size of the render cache
//   6  undo and redo 20 times each
//
// Frame times come from FrameTiming (addTimingsCallback). Every scenario also records its own
// latencies and the peak RSS. Each result is a line `S8PERF|<json>` on the console, appended to
// S8_WORK/perf.jsonl.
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

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/geometry_chain.dart';
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:lightkiln/core/geometry/view_transform.dart';
import 'package:lightkiln/core/models/lens_correction_params.dart';
import 'package:lightkiln/core/models/perspective_params.dart';
import 'package:lightkiln/core/models/v1_document_interop.dart';
import 'package:lightkiln/core/registry/retouch_tools.dart';
import 'package:lightkiln/main.dart' show LightkilnApp;
import 'package:lightkiln/persistence/migrations/v1_to_v2.dart';
import 'package:lightkiln/persistence/sidecar_envelope.dart';
import 'package:lightkiln/render/graph/intermediate_format.dart' show debugPassTrace;
import 'package:lightkiln/render/graph/v2/doc_executor.dart'
    show CanonicalSource, DocRenderExecutor, DocRenderRequest, LiveSession, TileBatchStats;
import 'package:lightkiln/render/graph/v2/doc_lod.dart' show wholeImageLod;
import 'package:lightkiln/render/graph/v2/doc_purposes.dart' show DocPurpose;
import 'package:lightkiln/render/hi_res/hi_res_tiles.dart' show visibleTiles;
import 'package:lightkiln/render/raster/stroke_rasterizer.dart' show StrokeRasterizer;
import 'package:lightkiln/render/tiles/tile_cache.dart' show CacheKind, CachePriority, TileCache;
import 'package:lightkiln/render/tiles/tile_id.dart' show TileId, TileLayer;
import 'package:image/image.dart' as img;
import 'package:lightkiln/utils/monotonic.dart';
import 'package:lightkiln/retouch/retouch_overlay.dart';
import 'package:lightkiln/retouch/retouch_tool_state.dart';
import 'package:lightkiln/screens/settings_screen.dart';
import 'package:lightkiln/services/debug/debug_log_service.dart';
import 'package:lightkiln/services/notifications/notification_manager.dart';
import 'package:lightkiln/state/providers.dart';
import 'package:lightkiln/widgets/develop/sections/local/local_mask_overlay.dart';
import 'package:lightkiln/widgets/preview/viewport_base_layer.dart';

import 'exec_trace.dart';
import 's8_cache_stats.dart';
import 'spot_probe.dart';
import 'synthetic_doc.dart';

part 's7_brush_scenarios.dart';
part 'rec_scenes.dart';
part 's8_restore_prep.dart';
part 's8_snapshot_prep.dart';

const _work = String.fromEnvironment('S8_WORK');

/// Runtime configuration: values in `S8_WORK/config.json`, if it exists, take precedence over
/// `--dart-define`.
///
/// On a phone, build the APK once (`flutter build apk --profile -t tool/perf/s8_perf_main.dart
/// --dart-define=S8_WORK=…`), then for each run replace only this file (`adb push`) and call `am
/// start`. The host needs no flutter tool while measuring, and changing N or a switch needs no new
/// build. Keys: `source`, `n`, `skip`, `zoom`, `preStrokeWaitMs`, and those of `applyPerfSwitches`
/// in `s8_cache_stats.dart`.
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

/// Scenario numbers to skip, separated by commas, such as `2,3` on phones where the system kills
/// the process at 1:1 with many strokes.
final String _skip = (_cfg['skip'] as String?) ?? const String.fromEnvironment('S8_SKIP');

/// `"undoGapMs": 33`: wait between two undo / redo steps in scenario 6. By default 0, where the
/// next step follows as soon as the preview of the last is there; holding the shortcut repeats
/// about every 33 ms.
final int _undoGapMs = (_cfg['undoGapMs'] as int?) ?? const int.fromEnvironment('S8_UNDO_GAP_MS');

/// `"zoom": 8`: runs scenarios 2 and 3 at this multiple of 1:1 (1:1 by default), at most the
/// maximum zoom of the preview (8 times 1:1, and at least 8 times fit view). [_oneToOne] computes
/// the limit itself, because this script also runs on older versions.
final double? _sceneZoom = (_cfg['zoom'] as num?)?.toDouble();

/// Time and document of every finished histogram.
final _histAt = <(int, Object)>[];

/// `"uiProbe": true` (for investigation, only during scenario 6): measures how long each task
/// blocks the UI thread, with a chain of zero-delay timers.
///
/// The 2 ms timer of [watchUiThread] depends on the system timer resolution on Windows, so it
/// cannot tell a busy UI thread from a late timer. Zero-delay timers do not go through the system
/// timer, but keep the UI thread spinning, so this is normally off.
final bool _uiProbe = (_cfg['uiProbe'] as bool?) ?? const bool.fromEnvironment('S8_UI_PROBE');

/// `"orient": "landscape"` / `"portrait"`: screen orientation requested by the app for its own
/// window, without changing the device settings.
///
/// Use it for tablets, where the number of visible tiles at 1:1 and the output level of the base in
/// fit view depend on how the device is held. `window` at the start of the output records the
/// actual orientation.
final String? _orient = _cfg['orient'] as String?;

/// `"brushRadius": 0.03`: size of the local brush (radius ÷ output width). The default stays at
/// 0.03 whatever the default of the app, so that results stay comparable; `brushRadius` at the
/// start of the output records it.
final double _perfBrushRadius = (_cfg['brushRadius'] as num?)?.toDouble() ?? 0.03;

/// `"s7Stylus": true`: turns pen mode on and paints with synthetic stylus events in the brush
/// scenarios. Off by default, with touch events.
final bool _s7Stylus = (_cfg['s7Stylus'] as bool?) ?? (_s7Pressure != null);

/// `"s7Pressure": "off" | "size" | "both"`: paints with pen events (as with `"s7Stylus"`) and a
/// pressure of 0.2 → 0.8 → 0.2 within a stroke, and writes the pressure options to the preferences
/// (both off / size only / size and flow, defaults for the rest).
///
/// Without it the pressure of synthetic events is always 1. See [_setPref] for how preferences
/// change.
final String? _s7Pressure = _cfg['s7Pressure'] as String?;

/// Preference that holds the original values of changed preferences (JSON, null for one that did
/// not exist).
///
/// They may be settings of the user of this device and are put back at the end ([_restorePrefs]).
/// In memory they would be lost when a run is stopped.
const _prefsBeforeKey = 'perf_prefs_before';

Map<String, Object?> _prefsBefore(SharedPreferences prefs) =>
    jsonDecode(prefs.getString(_prefsBeforeKey) ?? '{}') as Map<String, Object?>;

/// Sets preference [key] to [value] for this run, or deletes it with null to use the default. Saves
/// the original value before the first change.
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

/// Puts all changed preferences back. Also runs at the start, or values left by a stopped run would
/// be saved as the originals.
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

/// `"s7Smooth"`: brush smoothing, 0..100, by default 0 (off).
final double _s7Smooth = ((_cfg['s7Smooth'] as num?) ?? 0).toDouble();

Future<void> _setSmoothingPref(double percent) => _setPref('stroke_smoothing', percent > 0 ? percent / 100 : null);

Future<void> _setStylusPrefs(bool on) async {
  await _setPref('stylus_mode', on ? true : null);
  await _setPref('stylus_mode_prompted', on ? true : null);
}

/// `"spotWorkers": n`: number of workers for spot heal scoring
/// (`DocRenderExecutor.spotScoreWorkers`, by default from the number of cores), to compare the
/// frames during a search.
final int? _spotWorkers = _cfg['spotWorkers'] as int?;

/// Periods in which a single task blocked the UI thread for more than 2 ms, in Timeline
/// microseconds.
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

/// Classifies why frames in [t0, t1] started late (more than 4 ms from vsync to the start of
/// build).
///
/// `busy`: another task occupied the UI thread (overlaps [_uiBusy] by more than 2 ms). `idle`: the
/// UI thread was free and the frame was requested between two vsyncs. The engine assigns it to the
/// earlier vsync, so its span from vsync to the end of rasterization includes the time before the
/// request.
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

/// `"heal40": true`: replaces the opened document with one of 40 heal strokes + rotation by 90° +
/// straighten 0.5°, and runs only the scenario of panning to new areas ([sPanNew]).
final bool _heal40 = (_cfg['heal40'] as bool?) ?? const bool.fromEnvironment('S8_HEAL40');

/// `"panOnly": true`: opens the document with N strokes as usual, but runs only the scenario of
/// panning to new areas ([sPanNew]).
final bool _panOnly = (_cfg['panOnly'] as bool?) ?? false;

/// Whether the brush tool points at a local adjustment before the usual scenarios: `"on"` / `"off"`
/// for the mask hint, null for no selection.
final String? _armLocal = _cfg['armLocal'] as String?;

/// Adds a local adjustment to the end of the document before the usual scenarios, with a circular
/// mask over a tenth of the area: `"restore"` is a history restore (with other develop settings and
/// denoise in the snapshot), `"exposure"` an exposure change with the same mask, null adds nothing.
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

/// Zooms to 1:1, waits until sharp, then pans to three new areas (0.6 viewports right, 0.7 down,
/// 1.2 left), 250 ms each.
///
/// Requests a frame all the time while waiting, as if the user were still active, so that blocked
/// rendering shows as long frames. Records for each pan the time from the stop until the new area
/// is sharp, the longest frame from the start of the pan to 300 ms after that, and the longest
/// frame and frame count between stop and sharp.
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
    await sleep(1200); // FrameTimings arrive in batches.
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

/// Extra wait before scenario 3 (painting), in milliseconds. It tells slower frames while painting
/// apart from a collision with unfinished background work such as thumbnails, which disappears
/// after a longer wait.
final int _preStrokeWaitMs =
    (_cfg['preStrokeWaitMs'] as int?) ?? const int.fromEnvironment('S8_PRE_STROKE_WAIT_MS');

late ProviderContainer c;
final _timings = <ui.FrameTiming>[];

/// Submitted render passes (`debugPassTrace`): name, submission, return (Timeline microseconds),
/// width, height.
final _passes = <(String, int, int, int, int)>[];

/// Total microseconds the live sessions (`effect` / `mask`) spent on the UI thread to submit
/// passes.
final _liveSlotUs = <String, int>{};

/// Timeline of the render work and frames in the 600 ms before a frame, in ms relative to the start
/// of its rasterization (negative = before).
///
/// On Impeller a pass returns when its commands are submitted, and later frames wait until the GPU
/// has executed them, so this shows what is in a long frame:
/// - `F a..b`: rasterization of another frame.
/// - `S strokes/draws/intermediate passes/flushes area a..b`: a stroke rasterization, from the
///   start of recording until its `await` returns.
/// - `P area a..b`: a pass of at least 0.5 MP; smaller ones are only counted.
/// - `U`: an upload.
/// - `D`: a wait for GPU pacing.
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

final _rss = <(int, int)>[]; // (Timeline microseconds, bytes)

/// Periods in which the UI thread was blocked, in Timeline microseconds: more than 12 ms between
/// two callbacks of a 2 ms timer. Build and raster times do not show them, as no frame can start,
/// but input and finished tiles have to wait.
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

/// Longest and total time in ms that the UI thread was blocked in [t0, t1].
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

/// Details around time [t], in ms relative to it: name, size and submission..return of every pass,
/// and build and rasterization of every frame. Shows where the time between two events goes.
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

/// Summarizes the render work submitted in [t0, t1] (Timeline microseconds), to see what a step
/// computes again: passes and their area, stroke rasterizations (count, strokes, draws, cells,
/// flushes), uploads and waits for GPU pacing.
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

/// The monotonic clock of FrameTiming, in microseconds, as checked by calibrateClock.
int _now() => Timeline.now;

/// Time when the first frame that starts building after [t] (Timeline microseconds) is rasterized,
/// or null when it is not reported yet, as frame timings arrive in batches.
///
/// This is when a change of the tile state is on screen. The state alone is not enough: code that
/// changes it on submission makes the frame that shows the tiles wait for the GPU, while code that
/// waits for the GPU first has a short frame.
int? firstFrameDoneAfter(int t) {
  int? best;
  for (final f in _timings) {
    if (f.timestampInMicroseconds(ui.FramePhase.buildStart) + _clockOffset < t) continue;
    final r = f.timestampInMicroseconds(ui.FramePhase.rasterFinish) + _clockOffset;
    if (best == null || r < best) best = r;
  }
  return best;
}

/// Replaces NaN / Infinity with null, as JSON cannot encode them (quantiles of a scenario without
/// frames).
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

/// Waits until [check] is true. Returns the elapsed milliseconds, or null on timeout.
Future<int?> waitFor(bool Function() check, {int timeoutMs = 120000}) async {
  final sw = Stopwatch()..start();
  while (!check()) {
    if (sw.elapsedMilliseconds > timeoutMs) return null;
    await sleep(5);
  }
  return sw.elapsedMilliseconds;
}

int get _gen => c.read(renderedPreviewGenerationProvider);

/// Time of every update of the whole-image preview, in Timeline microseconds.
final _previewAt = <int>[];

/// Preview updates of this scenario to convert to the time on screen: name → (start, time the
/// update was seen). Computed after the scenario, when the frame timings have arrived.
final _screenMarks = <String, (int, int)>{};

/// Milliseconds from [t0] until the last preview update before [seen] is on screen, that is, the
/// frame that shows it is rasterized.
int? previewShownMs(int t0, int seen) {
  int? at;
  for (final t in _previewAt) {
    if (t >= t0 && t <= seen) at = t;
  }
  if (at == null) return null;
  final r = firstFrameDoneAfter(at);
  return r == null ? null : ((r - t0) / 1000).round();
}

/// Stroke rasterizations with at least 5 strokes in [t0, t1]: `strokes/draws/intermediate
/// passes/flushes/cells area a..b`, in ms relative to [origin].
List<String> strokeRastersBetween(int t0, int t1, int origin) => [
  for (final e in _passes)
    if (e.$1.startsWith('strokes') && e.$2 >= t0 && e.$2 <= t1)
      if (RegExp(r'\d+').allMatches(e.$1).map((m) => int.parse(m.group(0)!)).toList() case final n when n.isNotEmpty && n[0] >= 5)
        '${n.join('/')} ${(e.$4 * e.$5 / 1e6).toStringAsFixed(1)}MP ${((e.$2 - origin) / 1000).round()}..${((e.$3 - origin) / 1000).round()}',
];

/// Waits for the next finished preview render (renderedPreviewGeneration increases).
Future<int?> nextPreview(int since, {int timeoutMs = 120000}) =>
    waitFor(() => _gen > since, timeoutMs: timeoutMs);

double _pct(List<double> v, double q) {
  if (v.isEmpty) return double.nan;
  final s = [...v]..sort();
  return s[((s.length - 1) * q).round()];
}

double _r(double v) => v.isNaN ? v : double.parse(v.toStringAsFixed(2));

/// Uploads, waits and passes of at least 0.25 MP that overlap [t0]–[t1], and every frame in it, in
/// ms relative to [origin]. Shows what an event waits for, such as the first update of a drag.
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
  // Periods in which the UI thread was blocked for more than 12 ms (the 2 ms timer of
  // [watchUiThread] was late).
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
  // vsync → start of build (the UI thread is busy), and end of build → start of rasterization (the
  // raster thread is busy).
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
    // Longest span of a frame (vsync → end of rasterization). Frames start late when rendering
    // occupies the UI or raster thread, which build / raster times do not show.
    'maxTotal': fs.isEmpty ? null : _r(total.reduce(math.max)),
    // For the longest frames: whether build or raster was slow, and when they happened, in ms from
    // the start of the period.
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

/// Checks that Timeline.now and FrameTiming use the same clock, by comparing Timeline.now in frame
/// callbacks with the closest buildStart.
///
/// A median difference below 5 ms counts as the same clock (offset 0); otherwise the median is the
/// offset.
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
  await sleep(1200); // FrameTimings arrive in batches.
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

// ---- View: transform of InteractiveViewer ----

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
      // Below the zoom of InteractiveViewer, so the full transform is needed, not only an offset of
      // the top left corner.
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

/// Zoom factor of 1:1 in physical pixels, or [times] that factor.
double _oneToOne([double? times]) {
  final doc = c.read(documentProvider).doc!;
  // Output size in pixels of S0, the full-size source, as 1:1 refers to its pixels.
  final out = doc.chain.sizeOf(GeoSpace.output);
  final box = c.read(hiResDisplaySizeProvider)!;
  final dpr = ui.PlatformDispatcher.instance.views.first.devicePixelRatio;
  final one = out.width / (box.width * dpr);
  if (times == null) return one.clamp(1.0, 8.0);
  return (one * times).clamp(1.0, math.max(8.0, 8 * one));
}

/// Whether all visible tiles of the level for the current zoom are rendered.
bool _hiResReady() => tileState(c).complete;

// ---- Scenarios ----

Future<Map<String, Object?>> scenario(String name, Future<Map<String, Object?>> Function() body) async {
  await frames(3);
  await sleep(300);
  final timerBefore = await timerProbe();
  final t0 = _now();
  final wallStart = DateTime.now().millisecondsSinceEpoch;
  final extra = await body();
  final t1 = _now();
  final timerAfter = await timerProbe();
  await sleep(1200); // FrameTimings arrive in batches.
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
  // Updates of the preview per second during a drag. Frame times alone would accept a frozen
  // preview with a smooth UI.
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
  // Times when the tiles of the mask hint change.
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
  // Batches after the zoom (mask tiles and effect tiles separately) and the base mask hint.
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
    // Zoom → the frame with each change of the mask tiles is on screen (ms), and the number of
    // tiles at the end.
    'zoomToMaskTilesOnScreenMs': [for (final t in maskShown) t == null ? null : ((t - tZoom) / 1000).round()],
    'maskTiles': _maskTilesOf(c.read(viewportRenderProvider))?.length,
    'vp': batches};
});

/// Tiles of the mask hint in the viewport state, or null for versions without this field.
Map<Object?, Object?>? _maskTilesOf(ViewportRenderState s) {
  final dynamic d = s;
  try {
    return d.maskTiles as Map<Object?, Object?>;
  } on NoSuchMethodError {
    return null;
  }
}

/// Paints a stroke with synthetic touch events at 120 Hz and increasing pressure. Returns the
/// latency of every event until the frame that contains it is on screen.
Future<Map<String, Object?>> s3Stroke() => _stroke('3_1to1_draw_stroke_2s_120hz', 0, _preStrokeWaitMs);

/// `"strokeOtherAfterIdleMs": 8000`: idles this long after scenario 3, so that prefetch finishes
/// source regions, intermediate results of the coarser level and the ring around the viewport, and
/// then paints on the brush component of another local adjustment.
///
/// Its coverage has the lowest priority in the cache, and prefetch must not evict it, or this
/// stroke draws the whole component again (visible in `bigStrokeRasters`).
final int _strokeOtherAfterIdleMs = (_cfg['strokeOtherAfterIdleMs'] as int?) ?? 0;

Future<Map<String, Object?>> s3bStrokeOther() =>
    _stroke('3b_stroke_other_component_after_idle', 1, _strokeOtherAfterIdleMs);

Future<Map<String, Object?>> _stroke(String name, int localIndex, int waitMs) => scenario(name, () async {
  if (waitMs > 0) await sleep(waitMs);
  // Paint at the zoom where scenario 2 stopped.
  final zoom = _sceneZoom == null ? null : _viewer()?.$1.value.getMaxScaleOnAxis();
  final local = _brushLocal(localIndex);
  if (local == null) return {'error': 'no brush local'};
  // The overlay of local adjustments shows only on their page, so switch there first and back at
  // the end.
  final toolBefore = c.read(developToolProvider);
  c.read(developToolProvider.notifier).set(DevelopTool.local);
  final tSelect = _now();
  c.read(selectedLocalIdProvider.notifier).set(local);
  await frames(3);
  int strokeCount() => _strokeCount(local);

  final strokesBefore = strokeCount();
  // State of the sharp tiles before down. If the tiles or `complete` change while painting,
  // something else has triggered them.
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

  final eventTimes = <int>[]; // Dispatch time.
  final lagMs = <double>[]; // Dispatch time − planned time (queueing of the synthetic input itself, not included in the latency).
  final down = _now();
  GestureBinding.instance.handlePointerEvent(PointerDownEvent(
      pointer: pointer, position: pos(0), kind: PointerDeviceKind.touch, pressure: 0.0, pressureMax: 1,
      timeStamp: Duration(microseconds: down)));
  // Move right after down.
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
  // Wait for both at once: when zoomed in, the whole-image preview lets sharp tiles render first
  // and can come after them.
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
  // Up → the histogram of the document with the stroke is computed (absent when the histogram is
  // not shown).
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
  // Rasterizations since selecting that drew most strokes of a component again, relative to up.
  final bigRasters = strokeRastersBetween(tSelect, _now(), up);
  // For every event: rasterFinish of the first frame whose vsync is later than the event − event
  // time.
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
    // Details around up, in ms relative to it: every change of the tile state, pass and frame.
    'tileChangesAfterUpMs': [for (final t in tileChanges) _r((t - up) / 1000)],
    'afterUp': traceAround(up),
  };
});

/// Scenario 7: time until sharp again at 1:1, which measures the render cache. Uses only public
/// providers, so that the same script runs on older versions as a baseline.
Future<Map<String, Object?>> s7Resharpen() => scenario('7_1to1_resharpen', () async {
  final (tc, vp) = _viewer()!;
  final s = _oneToOne();
  final docs = c.read(documentProvider.notifier);
  tc.value = _zoomAbout(vp, s);
  await waitFor(_hiResReady, timeoutMs: 60000);
  await sleep(500);

  // For every sharpAfter: time of the action and of the last change of the tile table (0 = no
  // change / timeout). The time on screen is computed at the end.
  final shots = <(int, int)>[];
  // Details of every sharpAfter: timeline of the render work from the action until the state is
  // sharp, and time the UI thread was blocked.
  final shotDetail = <Map<String, Object?>>[];

  /// Runs an action and returns the milliseconds until the visible area is sharp again, or 0 when
  /// the state does not change because the needed tiles are already shown.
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

  // Pan to areas not seen yet, farther each time, and back to the center, already seen. The
  // viewport stays inside the image.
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

  // Change exposure as single commits instead of a drag: a new value each time, and the first value
  // again at the end.
  final base = c.read(documentProvider).doc!.develop;
  final slider = <int?>[];
  for (final v in [0.35, 0.5, 0.2]) {
    slider.add(await sharpAfter(() => docs.apply((d) => d.copyWith(develop: d.develop.copyWith(exposure: base.exposure + v)))));
    await sleep(300);
  }
  final sliderBack = await sharpAfter(() => docs.apply((d) => d.copyWith(develop: d.develop.copyWith(exposure: base.exposure + 0.35))));
  await sleep(300);

  // Undo / redo of these four commits.
  final undo = <int?>[], redo = <int?>[];
  for (var i = 0; i < 3; i++) {
    undo.add(await sharpAfter(docs.undo));
    await sleep(200);
  }
  for (var i = 0; i < 3; i++) {
    redo.add(await sharpAfter(docs.redo));
    await sleep(200);
  }

  // Drag exposure for 2 s: count the changes of the sharp picture (only when tile images change)
  // and the updates of the whole-image preview. First pause for 2.5 s, so that the intermediate
  // results of the coarser level are prepared while idle, as a user also needs time to find the
  // slider. During the pause, record every 10 ms what the viewport is busy with, and the count and
  // time of the passes.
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
  // Start of the drag → first tile change. At the coarser level the first batch may have to compute
  // its intermediate results. Also the time between updates.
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
  // State of the viewport right before the drag (whether the coarser level is prepared) and render
  // work during the drag. The timeline keeps only the first part.
  final dragWork = workBetween(tDrag, _now());
  final dragEvents = eventsBetween(tDrag, tDrag + 1500000);
  final release = await sharpAfter(() {
    docs.edit((d) => d.copyWith(develop: dev.copyWith(exposure: 0.1)));
    c.read(isUserDraggingSliderProvider.notifier).set(false);
  });
  closeSub();

  // Prefetch: after a pause long enough for prefetch to finish, pan by less than a tile, which
  // should be sharp at once. While prefetch is running (800 ms pause), pan back and change
  // exposure; prefetch must give way, and the extra wait is its cost.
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

  // Time on screen, computed once the frame timings have arrived. Same order as the calls above:
  // pan (new, back) ×3, slider ×3, slider back, undo ×3, redo ×3, up.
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
    // Same order: 0–5 pan (new and back alternating), 6–8 slider, 9 slider back, 10–12 undo, 13–15
    // redo, 16 up, 17 prefetched area, 18 / 19 pan back / change exposure while prefetch is
    // running.
    'shots': shotDetail,
    'hiResTiles': tileState(c).tiles.length,
    'viewport': viewportPerf(c),
    ...?cacheStats(c),
  };
});

/// Local adjustment number [i] among those with a brush component. After the migration ids derive
/// from content.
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
  // First create 20 history entries, each with a small stroke on the second local adjustment with a
  // brush.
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
    // Time an undo / redo occupies the UI thread synchronously (document changed, all listeners
    // done).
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
      // Frame timings arrive in batches: wait for them before finding the causes, then stop the
      // probe.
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
  // `r<N>`: a document closer to real use (realisticDocument), where N is the maximum number of
  // strokes.
  final realistic = label.startsWith('r');
  final n = label == 'empty' ? 0 : int.parse(realistic ? label.substring(1) : label);
  final dir = Directory(p.join(_work, 'n_$label'))..createSync(recursive: true);
  final path = p.join(dir.path, p.basename(_source));
  if (!File(path).existsSync()) File(_source).copySync(path);

  // The document uses the decoded size of the source, known from opening it once.
  final probe = c.read(imageNotifierProvider).value;
  final (sw, sh) = probe == null ? (6000, 4000) : (probe.width, probe.height);
  final sidecar = File('$path.lightkiln.json');
  // empty: only 3 local adjustments with an empty brush, which scenarios 3 and 6 paint into; no
  // strokes, no clones.
  final doc = label == 'empty'
      ? syntheticDocument(strokes: 0, cloneStrokes: 0, srcW: sw, srcH: sh)
      : realistic
      ? realisticDocument(strokes: n, srcW: sw, srcH: sh)
      // `"cloneStrokes": 0`: clone strokes already in the retouch layer (100 by default). The clone
      // scenarios need runs both without other retouch and with 100 strokes.
      : syntheticDocument(strokes: n, srcW: sw, srcH: sh, cloneStrokes: (_cfg['cloneStrokes'] as int?) ?? 100);
  sidecar.writeAsStringSync(jsonEncode({'version': kSidecarVersion, 'params': doc.toJson(), 'rating': 0, 'flag': 'none'}));
  final sidecarMB = sidecar.existsSync() ? sidecar.lengthSync() / (1 << 20) : 0.0;

  final t0 = _now();
  final g0 = _gen;
  final sw0 = Stopwatch()..start();
  await c.read(shotsNotifierProvider.notifier).addFiles([path]);
  final addFilesMs = sw0.elapsedMilliseconds;
  // "Open → preview": the preview was updated (_gen changed) and the image is the new one. _gen can
  // change before decoding ends, when switching photos draws the old preview once more, and the
  // value is then the end of decoding. So also record two exact times: when the image is replaced,
  // and the first preview update after that.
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
  // Check that the opened document is the one written to the sidecar, by the number of local
  // adjustments and clone strokes. In v1 the marks of a stroke share createdAt, and migration turns
  // them into one retouch stroke.
  final loaded = c.read(documentProvider).doc;
  final wantClones = {for (final m in doc.brushMarks['spot_removal'] ?? const []) m.createdAt}.length;
  final gotClones = loaded?.retouchStrokes.length ?? -1;
  final docLoaded = loaded != null && loaded.locals.length == doc.locals.length && gotClones == wantClones;
  final gotMarks = gotClones;
  if (!docLoaded) {
    // Not read: load the same migrated document directly and record this, as the opening time is
    // then invalid for this N.
    final g1 = _gen;
    final src = c.read(activeSourceInfoProvider)!;
    c.read(documentProvider.notifier).applyLoaded(
      V1ToV2.toModel({'version': 1, 'params': doc.toJson()}, src, const {}).document,
    );
    await nextPreview(g1);
  }
  // A v1 brush mask without strokes and raster (the 3 local adjustments of empty) migrates to a
  // v1RasterNotSaved placeholder, because v1 does not save rasters and an empty brush looks like a
  // lost selection. Replace it with an empty brush component, so that scenarios 3 and 6 can paint
  // into it (not timed).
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
  // Cold render of the snapshot child document in the visible area (s8_snapshot_prep.dart).
  if (_snapshotPrep) {
    if (label != 'empty') await runSnapshotPrep(label);
    return;
  }
  // A real history restore in the document (s8_restore_prep.dart).
  if (_restorePrep) {
    if (label != 'empty') await runRestorePrep(label);
    return;
  }
  // Brush interaction scenarios (s7_brush_scenarios.dart).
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
  // Point the brush tool at the first local adjustment with a brush before the usual scenarios
  // (`"armLocal": "on"` with the mask hint, `"off"` without), to measure how the coverage held in
  // the cache affects panning back, undo and dragging a slider back.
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
    // Every scenario ends with the cache statistics. Hits / misses / stores are cumulative, so the
    // difference between two scenarios belongs to the second.
    out({'n': label, ...await s(), ...?cacheStats(c)});
  }
  // Back to fit view for undo and redo.
  final v = _viewer();
  if (v != null) v.$1.value = Matrix4.identity();
  await sleep(500);
  out({'n': label, ...await s6UndoRedo(), ...?cacheStats(c)});
}

/// Requests a timer resolution of 1 ms on Windows.
///
/// By default a timer tick is 15.6 ms unless another program raises the resolution. The script
/// polls every 5 ms, so every shorter time would be measured as 15–16 ms.
void raiseTimerResolution() {
  if (!Platform.isWindows) return;
  try {
    ffi.DynamicLibrary.open('winmm.dll').lookupFunction<ffi.Uint32 Function(ffi.Uint32), int Function(int)>(
      'timeBeginPeriod',
    )(1);
  } catch (_) {}
  // On Windows 11 the system ignores the timer resolution request of a process whose window is not
  // visible (covered or minimized) and slows down background processes (EcoQoS). Someone may be
  // using the computer during the measurement, so request neither for this process
  // (SetProcessInformation / ProcessPowerThrottling: ControlMask = execution speed | ignore timer
  // resolution, StateMask = 0).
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

/// Whether the request against throttling in [raiseTimerResolution] succeeded (written to the start
/// event).
bool _timerThrottlingOff = false;

/// Measures the current timer precision: the median of 5 waits of 1 ms, in ms (1–2 is normal, 15–16
/// means the coarse system timer).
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
  // The brush scenarios read the timeline of the preview (`debugSelEvents`), which the app does not
  // record.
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
  // The pen mode preferences stay on the device, where an app installed later also reads them.
  // Usual runs delete them first (off, not told yet; synthetic touch events show no toast).
  // [_s7Stylus] runs set them to on and already told, so that no toast for the first use of a pen
  // appears.
  await _restorePrefs();
  await _setStylusPrefs(_s7Stylus);
  await _setPressurePrefs(_s7Pressure);
  await _setSmoothingPref(_s7Smooth);
  // Sidecars are always on, like the default of the app, without reading or changing the preference
  // of the user, so that every platform takes the same path for reading and writing.
  c = ProviderContainer(
    overrides: [
      sidecarEnabledProvider.overrideWithBuild((_, _) => true),
      tourSeenProvider.overrideWithBuild((_, _) => true),
      // Always the title bar of the system, so that the photo has the same size on every platform.
      windowFrameProvider.overrideWithBuild((_, _) => const WindowFrameState()),
    ],
  );
  // The local brush has a fixed size of 0.03 (`"brushRadius"` changes it). Scenario 3 and the brush
  // scenarios paint through the overlay with the brush settings of the app. The width decides the
  // area of the coverage and how many tiles a stroke touches, so results stay comparable when the
  // default of the app changes.
  c.read(brushSettingsProvider.notifier).setRadius(_perfBrushRadius);
  final spotWorkers = _spotWorkers;
  if (spotWorkers != null) setSpotWorkers(spotWorkers);
  c.listen(renderedPreviewGenerationProvider, (_, _) => _previewAt.add(_now()));
  SchedulerBinding.instance.addTimingsCallback(_timings.addAll);
  watchUiThread();
  debugPassTrace = (what, t0, t1, w, h) {
    _passes.add((what, t0, t1, w, h));
    // Count the passes of the live sessions by session.
    final slot = ViewportRenderNotifier.debugLiveSlotNow;
    if (slot != null && !what.startsWith('strokes') && what != 'wait') {
      final work = c.read(viewportRenderProvider.notifier).debugLiveWork[slot]!;
      work[1]++;
      work[2] += w * h;
    }
    // Total time the live sessions spend on the UI thread to submit their passes, including stroke
    // rasterization, by session.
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
          child: const LightkilnApp(),
        ),
      ),
    ),
  );
  await frames(5);
  await c.read(shaderRegistryProvider.future);
  await sleep(3000); // Warm-up.
  _refreshRate = ui.PlatformDispatcher.instance.views.first.display.refreshRate;
  await calibrateClock();
  final view = ui.PlatformDispatcher.instance.views.first;
  out({'event': 'start', 'platform': Platform.operatingSystem, 'impeller': ui.ImageFilter.isShaderFilterSupported,
    'refreshRate': _refreshRate, 'dpr': view.devicePixelRatio, 'window': '${view.physicalSize.width.round()}x${view.physicalSize.height.round()}',
    'source': p.basename(_source), 'clockOffsetUs': _clockOffset, 'clockMedianUs': _clockMedianUs,
    'timerThrottlingOff': _timerThrottlingOff, 'timer1ms': await timerProbe(),
    'brushRadius': c.read(brushSettingsProvider).radius, 'stylus': _s7Stylus, 'pressure': _s7Pressure ?? 'none', 'smooth': _s7Smooth});

  // Open the photo once without a sidecar to get its decoded size, for which the synthetic
  // documents are made.
  await runFor('empty');
  for (final label in _ns.split(',').where((s) => s.isNotEmpty && s != 'empty')) {
    try {
      await runFor(label);
    } catch (e, st) {
      out({'n': label, 'error': '$e', 'stack': '$st'.split('\n').take(6).join(' | ')});
    }
  }
  // The run may have changed them too (recording of the first use of a pen).
  await _restorePrefs();
  out({'event': 'done', 'maxRssMB': ProcessInfo.maxRss >> 20});
  await sleep(2000);
  exit(0);
}
