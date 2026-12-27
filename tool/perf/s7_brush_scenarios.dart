// Brush interaction scenarios: with `"s7": true`, s8_perf_main.dart opens the synthetic document
// and runs these instead of its scenarios 1 / 4 / 7. Scenarios 5, 2 and 6 still run, so the
// document is first rotated by 90° and straightened.
//
// Uses only public providers and the fields that overlay painters expose for tests. The local brush
// draws no hint of its own, because the live session of the preview shows the real effect. Its
// "hint" values therefore measure the real result, by the number of points of the stroke it
// contains (`ViewportRenderNotifier.debugLiveShownPoints`). The field names (hintLatency…,
// downToFirstHintFrameMs, strokeFirstHintFrameMs) stay the same, so results compare by name with a
// baseline that draws hints.
//
// Measures:
// - Latency of a stroke: pointer event → a hint or real result that contains this point is on
//   screen, not merely the next frame.
// - Frame times of the UI and raster threads while painting.
// - Up → final picture on screen (local brush, clone, heal, spot heal; the search of spot heal on
//   its own).
// - Difference between the last hint before up and the final picture after the commit (`"s7Diff":
//   true`, by screenshots).
// - How far the mask hint lags behind the handle when dragging a gradient.
// - Preparation on the UI thread: a CPU profile by function for quick strokes, holding undo and
//   continuous panning.
// - First step at the coarser level when dragging a slider: right after panning, right after an
//   edit, and after idling.
// - 10 quick strokes, and holding undo.
part of 's8_perf_main.dart';

final bool _s7 = (_cfg['s7'] as bool?) ?? const bool.fromEnvironment('S7');

/// `"s7Only": "stroke,gradient"` runs only the named groups.
///
/// The default groups are stroke, gradient, coarse, multi, undo, ready, clone, prep and fit. The
/// others run only when named, so that the order of the default rows and the document at the start
/// of each stroke stay the same:
/// - pan, diff, afterpan, hold, clonepan, heal, healpan, fitb, fitprep, rel, m3inv, maskshot.
/// - spot: spot heal with the usual stroke, at 1:1 and in fit view.
/// - spotmax: at maximum zoom with a radius of at most 8 C pixels, where the search frame is full
///   size; a short and a usual stroke.
/// - spotdrag: drags exposure right after up at 1:1, compared with a drag without a pending search.
/// - spot5: 5 quick spot heal strokes at 1:1.
/// - spotgeom: spot heal with geometry correction (`"s7Geom"`), at 1:1 and 4×, 5 taps and 5 strokes
///   of 0.5 s each.
/// - history: history brush, with the first stroke after selecting, ready strokes and 10 quick
///   strokes, at 1:1 and in fit view. Its source is the history entry before an exposure change
///   made at the start.
/// - restore: brush of a history restore ([_restore1to1], [_restoreFit]), to compare with stroke,
///   multi and ready.
/// - resize: next stroke after a size change ([_resizeGroup]); `"s7ResizeTools": "dodge,local"`
///   limits the brushes.
/// - long: very long strokes, with frame times per 200 points ([_longGroup]).
/// - range: drags the sliders of range components ([s7Range]).
/// - restroke: changes the size of a painted stroke, compared with dragging Amount ([s7Restroke],
///   `"s7RestrokeReps"` times, 3 by default).
/// - gate: the same strokes with Auto Mask off and on ([_gateGroup]).
///
/// Spot strokes are undone after each measurement.
final Set<String> _s7Only = ((_cfg['s7Only'] as String?) ?? '').split(',').where((e) => e.isNotEmpty).toSet();
bool _s7Has(String k) => _s7Only.isEmpty
    ? !const {'diff', 'pan', 'afterpan', 'fitb', 'fitprep', 'clonepan', 'heal', 'healpan', 'history', 'restore'}
          .contains(k)
    : _s7Only.contains(k);

/// `"s7Geom"`: `"none"` skips the default rotation by 90° + straighten, `"persp"` uses perspective
/// (vertical and horizontal 25), and `"lens"` a lens distortion correction (k1 = −0.08).
final String _s7Geom = (_cfg['s7Geom'] as String?) ?? 's8';

/// `"s7ArmWaitMs": 1000`: extra wait between selecting a tool and the down event in the stroke
/// scenarios (`s7_stroke_*`).
///
/// By default the stroke starts 4 frames after selecting, which measures the first stroke after a
/// tool change, while the UI thread still prepares for the selection. Keep this default; a run with
/// the wait measures a settled stroke and is reported separately.
final int _s7ArmWaitMs = (_cfg['s7ArmWaitMs'] as int?) ?? 0;

// ---- Hook per frame: what the painter holds after the frame is drawn ----

void Function(int t)? _frameHook;
bool _frameHookInstalled = false;

void _installFrameHook() {
  if (_frameHookInstalled) return;
  _frameHookInstalled = true;
  // Runs after the persistent callback of WidgetsBinding (build / layout / paint), so the painter
  // of this frame is in place.
  SchedulerBinding.instance.addPersistentFrameCallback((_) => _frameHook?.call(_now()));
}

/// Time when the frame that contains the frame callback time [t] finished rasterizing, or null when
/// it was not reported (built but dropped before rasterizing).
///
/// The frame callback runs after `drawFrame`, while buildFinish of the engine is the time of
/// `render()`, before flushSemantics and finalizeTree. When widgets unmount in a frame, the gap can
/// be several milliseconds, so matching [t] against [buildStart, buildFinish] misses it. This takes
/// the last frame whose buildStart is not later than [t], and treats it as not reported only when
/// its buildFinish is more than [_frameTailMaxUs] earlier. [tailUs] receives t − buildFinish.
int? _rasterDoneOfFrameAt(int t, {void Function(int tailUs)? tailUs}) {
  ui.FrameTiming? best;
  var bestStart = -1 << 62;
  for (final f in _timings) {
    final b = f.timestampInMicroseconds(ui.FramePhase.buildStart) + _clockOffset;
    if (b <= t + 300 && b > bestStart) {
      best = f;
      bestStart = b;
    }
  }
  if (best == null) return null;
  final tail = t - (best.timestampInMicroseconds(ui.FramePhase.buildFinish) + _clockOffset);
  tailUs?.call(tail);
  if (tail > _frameTailMaxUs) return null;
  return best.timestampInMicroseconds(ui.FramePhase.rasterFinish) + _clockOffset;
}

/// Largest delay of the frame callback after buildFinish that still counts as the same frame, in
/// microseconds. At 120 Hz adjacent frames are 8.3 ms apart.
const _frameTailMaxUs = 4000;

// ── overlay ──

/// Render object of the CustomPaint in the overlay of local adjustments or retouch tools. Its local
/// coordinates are the display coordinates of the overlay.
RenderCustomPaint? _overlayPaint({required bool retouch}) {
  RenderCustomPaint? found;
  void inner(Element e) {
    if (found != null) return;
    final ro = e.renderObject;
    if (e.widget is CustomPaint && ro is RenderCustomPaint) {
      final p = ro.painter;
      if (retouch ? p is RetouchOverlayPainter : p is LocalMaskOverlayPainter) {
        found = ro;
        return;
      }
    }
    e.visitChildren(inner);
  }

  void outer(Element e) {
    if (found != null) return;
    final w = e.widget;
    if (retouch ? w is RetouchOverlay : w is LocalMaskOverlay) {
      e.visitChildren(inner);
      return;
    }
    e.visitChildren(outer);
  }

  WidgetsBinding.instance.rootElement?.visitChildren(outer);
  return found;
}

Rect _globalRectOf(RenderBox box) => MatrixUtils.transformRect(box.getTransformTo(null), Offset.zero & box.size);

/// Converts global coordinates to canonical space C, like `_toC` of the overlay.
Vec2? _globalToCanon(RenderBox paintBox, Offset global) {
  final chain = c.read(documentProvider).doc!.chain;
  final view = ViewTransform(outputSize: chain.sizeOf(GeoSpace.output), displaySize: paintBox.size);
  return chain.toCanonical(view.displayToOutput(paintBox.globalToLocal(global)));
}

/// Largest x, in local overlay coordinates, that the feedback of this frame covers, or null without
/// feedback. The x of synthetic strokes increases monotonically.
///
/// Like [_hintMaxX], but for the local brush it takes the feedback on screen (real result or
/// trace): the number of points it contains gives the x of that event in [localX].
double? _feedbackMaxX(CustomPainter? painter, List<double> localX) {
  if (painter is LocalMaskOverlayPainter || _retouchIsLive(painter)) {
    final n = c.read(viewportRenderProvider.notifier).debugFeedbackShownPoints;
    return n <= 0 || localX.isEmpty ? null : localX[math.min(n, localX.length) - 1];
  }
  return _hintMaxX(painter, localX);
}

/// Whether the live session of the preview shows the current stroke of the retouch tool.
///
/// It then holds the live lane from down to up, and the overlay draws no hint. Otherwise the hint
/// drawn by the overlay counts.
bool _retouchIsLive(CustomPainter? painter) =>
    // ignore: invalid_use_of_visible_for_testing_member
    painter is RetouchOverlayPainter && c.read(viewportRenderProvider.notifier).debugHoldsLiveLane;

/// Milliseconds from [down] until the first frame of [recs] with content is drawn.
double? _firstFrameMs(List<(int, double?)> recs, int down) {
  for (final r in recs) {
    if (r.$2 == null) continue;
    final done = _rasterDoneOfFrameAt(r.$1);
    if (done != null) return _r((done - down) / 1000);
  }
  return null;
}

double? _hintMaxX(CustomPainter? painter, List<double> localX) {
  if (painter is LocalMaskOverlayPainter || _retouchIsLive(painter)) {
    final n = c.read(viewportRenderProvider.notifier).debugLiveShownPoints;
    return n <= 0 || localX.isEmpty ? null : localX[math.min(n, localX.length) - 1];
  }
  // The overlay of retouch tools does not draw the stroke itself, so there is no hint unless the
  // preview draws it.
  return null;
}

// ---- Synthetic pointer events ----

typedef _Synth = ({List<int> at, List<double> lagMs, int down, int up});

PointerDeviceKind get _strokeKind => _s7Stylus ? PointerDeviceKind.stylus : PointerDeviceKind.touch;

/// Paints a stroke with synthetic touch events at 120 Hz, or pen events with `"s7Stylus": true`:
/// [n] events, event i at global position [pos]`(i)`, moving right after down.
///
/// [beforeUp] runs after the last event and before up, with the finger still down.
Future<_Synth> _synthStroke(
  Offset Function(int i) pos,
  int n, {
  int pointer = 7,
  Future<void> Function()? beforeUp,
}) async {
  final at = <int>[], lag = <double>[];
  // Pressure scenario (`"s7Pressure"`): 0.2 → 0.8 → 0.2 within a stroke, range [0, 1]. Otherwise
  // always 1 with range [1, 1], a device without pressure.
  final pressed = _s7Pressure != null;
  final pMin = pressed ? 0.0 : 1.0;
  double pressure(int i) => pressed ? 0.2 + 0.6 * (1 - (2 * i / math.max(1, n - 1) - 1).abs()) : 1.0;
  _recPointer?.call('down', pos(0));
  final down = _now();
  GestureBinding.instance.handlePointerEvent(PointerDownEvent(
      pointer: pointer, position: pos(0), kind: _strokeKind, pressure: pressure(0), pressureMin: pMin, pressureMax: 1,
      timeStamp: Duration(microseconds: down)));
  at.add(down);
  final start = _now();
  var sent = 1;
  final done = Completer<void>();
  Timer.periodic(const Duration(milliseconds: 2), (timer) {
    final now = _now();
    while (sent < n && start + (sent * 1e6 / 120).round() <= now) {
      final want = start + (sent * 1e6 / 120).round();
      final prev = pos(sent - 1), cur = pos(sent);
      _recPointer?.call('move', cur);
      GestureBinding.instance.handlePointerEvent(PointerMoveEvent(
          pointer: pointer, position: cur, delta: cur - prev, kind: _strokeKind,
          pressure: pressure(sent), pressureMin: pMin, pressureMax: 1, timeStamp: Duration(microseconds: want)));
      at.add(_now());
      lag.add((_now() - want) / 1000);
      sent++;
    }
    if (sent >= n) {
      timer.cancel();
      done.complete();
    }
  });
  await done.future;
  if (beforeUp != null) await beforeUp();
  _recPointer?.call('up', pos(n - 1));
  final up = _now();
  GestureBinding.instance.handlePointerEvent(PointerUpEvent(
      pointer: pointer, position: pos(n - 1), kind: _strokeKind, timeStamp: Duration(microseconds: up)));
  return (at: at, lagMs: lag, down: down, up: up);
}

/// Latency from each event until a hint that contains it is on screen: the first frame in [recs]
/// (time, x covered by the hint) that is later than the event and covers its point.
List<double> _hintLatency(List<int> eventAt, List<double> localX, List<(int, double?)> recs) {
  final out = <double>[];
  var j = 0;
  for (var i = 0; i < eventAt.length; i++) {
    while (j < recs.length) {
      final (t, x) = recs[j];
      if (t >= eventAt[i] && x != null && x >= localX[i] - 0.05) break;
      j++;
    }
    if (j >= recs.length) break;
    // That frame was dropped before rasterizing, so the point appeared with the next frame that was
    // really drawn.
    int? done;
    for (var k = j; k < recs.length && done == null; k++) {
      final x = recs[k].$2;
      if (x == null || x < localX[i] - 0.05) continue;
      done = _rasterDoneOfFrameAt(recs[k].$1);
    }
    if (done == null) break;
    out.add((done - eventAt[i]) / 1000);
  }
  return out;
}

/// Latency from each event until the frame of the first vsync after it is rasterized, whether or
/// not the hint contains the point.
List<double> _nextFrameLatency(List<int> eventAt) {
  final fs = [..._timings]..sort((a, b) => a.timestampInMicroseconds(ui.FramePhase.vsyncStart)
      .compareTo(b.timestampInMicroseconds(ui.FramePhase.vsyncStart)));
  final lat = <double>[];
  var j = 0;
  for (final te in eventAt) {
    while (j < fs.length && fs[j].timestampInMicroseconds(ui.FramePhase.vsyncStart) + _clockOffset < te) {
      j++;
    }
    if (j >= fs.length) break;
    lat.add((fs[j].timestampInMicroseconds(ui.FramePhase.rasterFinish) + _clockOffset - te) / 1000);
  }
  return lat;
}

// ---- Whether the document has the stroke ----

enum S7Tool { local, clone, heal, spotHeal, history, restore, dodge }

/// Whether [t] paints into the mask of a local adjustment: the local brush, history restore and
/// dodge share one path and one overlay.
bool _paintsLocal(S7Tool t) => t == S7Tool.local || t == S7Tool.restore || t == S7Tool.dodge;

RetouchToolKind _kindOf(S7Tool t) => switch (t) {
  S7Tool.clone => RetouchToolKind.clone,
  S7Tool.heal => RetouchToolKind.heal,
  S7Tool.spotHeal => RetouchToolKind.spotHeal,
  S7Tool.history => RetouchToolKind.history,
  S7Tool.local || S7Tool.restore || S7Tool.dodge => throw StateError(t.name),
};

int _retouchCount(EditDocument? d) => d == null ? -1 : d.retouchStrokes.length;

int _localStrokes(EditDocument? d, NodeId id) {
  if (id == _byTool) {
    final made = _madeByTool(d);
    return made == null ? 0 : _localStrokes(d, made);
  }
  final l = d?.localById(id);
  if (l == null) return -1;
  return l.components.whereType<BrushComponent>().fold(0, (n, b) => n + b.strokes.length);
}

/// Whether the last retouch stroke is a spot heal without a source.
bool _lastSpotPending(EditDocument? d) {
  if (d == null) return false;
  RetouchStroke? last;
  for (final s in d.retouchStrokes) {
    last = s;
  }
  return last != null && last.data == SpotHealData.pending;
}

/// Waits until the fully shown document (`shownDoc`) satisfies [has]. Returns the time of that
/// state in Timeline microseconds, or 0 on timeout.
Future<int> _whenShown(bool Function(EditDocument d) has, {int timeoutMs = 60000}) async {
  bool ok() {
    final d = c.read(viewportRenderProvider).shownDoc;
    return d != null && has(d);
  }

  if (ok()) return _now();
  var at = 0;
  final sub = c.listen(viewportRenderProvider.select((s) => s.shownDoc), (_, d) {
    if (at == 0 && d != null && has(d)) at = _now();
  });
  await waitFor(() => at != 0, timeoutMs: timeoutMs);
  sub.close();
  return at;
}

int? _msFrom(int t0, int? t) => t == null || t == 0 ? null : ((t - t0) / 1000).round();

/// Milliseconds from [t0] until the frame that shows the state change at [change] is drawn.
int? _onScreenMs(int t0, int change) {
  if (change == 0) return null;
  final r = firstFrameDoneAfter(change);
  return r == null ? null : ((r - t0) / 1000).round();
}

// ---- Painting a stroke ----

/// Selects a tool and computes the area that can be painted.
///
/// The local brush selects local adjustment number [localIndex] among those with a brush; clone /
/// heal also set their source.
Future<({RenderCustomPaint paint, Rect area, NodeId? local, DevelopTool toolBefore})?> _armTool(
  S7Tool tool, {
  int localIndex = 0,
}) async {
  final toolBefore = c.read(developToolProvider);
  NodeId? local;
  if (_paintsLocal(tool)) {
    final page = tool == S7Tool.restore && _placeByToolNext ? _restoreTool : null;
    if (tool == S7Tool.dodge) {
      // Dodge without a selected item: every stroke makes the tool create a local adjustment.
      final st = c.read(documentProvider);
      _placed = (local: local = _byTool, index: st.index, before: st.doc!);
      c.read(developToolProvider.notifier).set(DevelopTool.dodgeBurn);
      c.read(selectedLocalIdProvider.notifier).set(null);
    } else if (page != null) {
      local = _sourceForTool();
      c.read(developToolProvider.notifier).set(page);
      c.read(selectedLocalIdProvider.notifier).set(null);
    } else {
      local = tool == S7Tool.restore || _placeParamsNext ? _placeLocal(tool) : _brushLocal(localIndex);
      if (local == null) return null;
      c.read(developToolProvider.notifier).set(DevelopTool.local);
      c.read(selectedLocalIdProvider.notifier).set(local);
    }
  } else {
    if (tool == S7Tool.history) _ensureHistorySource();
    c.read(developToolProvider.notifier).set(_kindOf(tool).tool);
  }
  await frames(4);
  final paint = _overlayPaint(retouch: !_paintsLocal(tool));
  final vr = _viewerGlobalRect();
  if (paint == null || vr == null) {
    _disarmTool(toolBefore);
    return null;
  }
  return (paint: paint, area: _globalRectOf(paint).intersect(vr).deflate(40), local: local, toolBefore: toolBefore);
}

/// Sets the source of the history brush if there is none yet.
///
/// Changes exposure by +0.5 as a history entry and takes the entry before it, so that painting
/// shows a visible difference. The change stays, because the `history` group runs last in its view.
void _ensureHistorySource() {
  if (c.read(historyPanelProvider).brushSource != null) return;
  final docs = c.read(documentProvider.notifier);
  docs.apply((d) => d.copyWith(develop: d.develop.copyWith(exposure: d.develop.exposure + 0.5)));
  final n = c.read(documentProvider).history.length;
  c.read(historyPanelProvider.notifier).selectBrushSource(n - 2);
}

void _disarmTool(DevelopTool before) {
  c.read(selectedLocalIdProvider.notifier).set(null);
  c.read(developToolProvider.notifier).set(before);
}

/// Sets the clone / heal source a few C pixels from the stroke, towards the inside of the image.
void _setSourceNear(RenderCustomPaint paint, Offset firstGlobal) {
  final c0 = _globalToCanon(paint, firstGlobal);
  final doc = c.read(documentProvider).doc!;
  if (c0 == null) return;
  final w = doc.source.width.toDouble(), h = doc.source.height.toDouble();
  final dx = c0.x < w / 2 ? 0.06 * w : -0.06 * w, dy = c0.y < h / 2 ? 0.05 * h : -0.05 * h;
  c.read(retouchToolProvider.notifier).setSource(Vec2(c0.x + dx, c0.y + dy));
}

/// Current cache size in MB: budget, total, brush coverage, and the blocks held for the component
/// that the brush tool points at.
Map<String, Object?> _cacheStats() {
  final cache = c.read(renderCacheProvider);
  double mb(int b) => _r(b / (1 << 20));
  return {
    'budgetMb': mb(cache.budgetBytes),
    'mb': mb(cache.bytes),
    'coverageMb': mb(cache.bytesOf(CacheKind.coverage)),
    'heldMb': mb(cache.heldCoverageBytes),
    // Checkpoints held while the brush tool points at a component: the `warp` results of the live
    // session targets and the coverage of other components in output space.
    'heldCkMb': mb(cache.heldEntryBytes),
  };
}

/// Targets of the effect session that is ready or in use whose checkpoints are not prepared, as
/// `[missing, total]`, or null without a session.
List<int>? _unpinned() {
  final s = c.read(viewportRenderProvider.notifier).debugLiveSession;
  return s == null ? null : [s.debugUnpinnedTargets, s.debugTargets];
}

Future<Map<String, Object?>> s7Stroke(
  S7Tool tool, {
  required double seconds,
  required double span,
  bool waitReady = false,
  String suffix = '',
  Offset shift = Offset.zero,
}) => scenario('s7_stroke_${tool.name}$suffix', () async {
  final arm = await _armTool(tool);
  if (arm == null) return {'error': 'overlay not found'};
  final row = await _strokeOnce(tool, arm, seconds: seconds, span: span, waitReady: waitReady, shift: shift);
  _disarmTool(arm.toolBefore);
  return row;
});

typedef _Armed = ({RenderCustomPaint paint, Rect area, NodeId? local, DevelopTool toolBefore});

/// Measures the parts between up and the final picture for a spot heal stroke.
///
/// Undoes the stroke afterwards, so that every stroke starts from the original document and no
/// patch of an earlier stroke is cached for the same place. With [shortRadii] the stroke is a short
/// horizontal line in the center of the picture, that many brush radii long on screen; without it,
/// the usual sine curve of `_strokeOnce` over [span] of the area. If the radius in the document
/// would exceed [maxRadiusC] C pixels, the spot heal brush is made smaller for the measurement.
///
/// Extra fields:
/// - `zoom`, `brushRadius` (relative to the output width), `strokeRadiusC` (radius in the
///   document).
/// - `searchToFinalOnScreenMs`: from writing the source back to the final picture on screen.
/// - `spotSearches`: start and end of each search relative to up, its frame, and the time for
///   render / readback / scoring, read through `spot_probe.dart`.
/// - `undone`.
/// - `searchFrames`: frames between up and the final picture on screen, with count, p90 of build /
///   raster / total, and the longest frame.
Future<Map<String, Object?>> s7SpotStroke(
  String suffix, {
  required double seconds,
  double span = 0.15,
  double? shortRadii,
  double? maxRadiusC,
}) => scenario('s7_stroke_spotHeal$suffix', () async {
  final arm = await _armTool(S7Tool.spotHeal);
  if (arm == null) return {'error': 'overlay not found'};
  final tools = c.read(retouchToolProvider.notifier);
  final brush0 = c.read(retouchToolProvider).brushOf(RetouchToolKind.spotHeal);
  var brush = brush0;
  final zoom = c.read(zoomScaleProvider);
  final doc = c.read(documentProvider).doc!;
  final chain = doc.chain;
  // Radius in the document, as the overlay computes it: relative to the output width ÷ zoom →
  // output pixels → C pixels, with the local scale at the center of the picture.
  final mid = _globalToCanon(arm.paint, arm.area.center);
  final scale = mid == null ? 1.0 : (chain.similarityAt(mid)?.scale ?? 1.0);
  double radiusC(RetouchBrush b) => b.radius / zoom * chain.outputSize.width / math.max(scale, 1e-9);
  final want = maxRadiusC;
  if (want != null && radiusC(brush) > want) {
    brush = brush.copyWith(radius: math.max(0.002, brush.radius * 0.94 * want / radiusC(brush)));
    tools.setBrush(RetouchToolKind.spotHeal, brush);
    await frames(2);
  }
  final box = c.read(hiResDisplaySizeProvider)!;
  final probe0 = spotSearchProbe().length;
  final layer0 = spotLayerProbe().length;
  Map<String, Object?> row;
  Map<String, Object?>? searchFrames;
  bool? undone;
  try {
    row = await _strokeOnce(
      S7Tool.spotHeal,
      arm,
      seconds: seconds,
      span: span,
      waitReady: false,
      // Brush radius on screen = relative size × width of the image in the picture before zoom; the
      // zoom cancels out.
      shortPx: shortRadii == null ? null : shortRadii * brush.radius * box.width,
    );
    // Frames between up and the final picture on screen, which includes the search, the write-back
    // and the render after it.
    final up0 = row['upUs'] as int?, fin0 = row['upToFinalOnScreenMs'] as int?;
    if (up0 != null && fin0 != null) {
      final fs = frameStats(up0, up0 + fin0 * 1000);
      searchFrames = {
        for (final k in ['frames', 'build_p90', 'raster_p90', 'total_p90', 'maxFrame', 'maxTotal', 'overBudget', 'longFrames'])
          k: fs[k],
        // Frames, large passes, uploads and blocked periods of the UI thread in this period,
        // relative to up, to see what the longest frames do.
        'timeline': timelineBetween(up0, up0 + fin0 * 1000, up0),
      };
    }
    // Searches started by other render loops (histogram, thumbnails, …) may still run. Wait until
    // none is recorded for 1.5 s, at most 20 s.
    var seen = spotSearchProbe().length, quietSince = _now();
    final limit = _now() + 20000000;
    while (_now() < limit && _now() - quietSince < 1500000) {
      await sleep(100);
      final n = spotSearchProbe().length;
      if (n != seen) {
        seen = n;
        quietSince = _now();
      }
    }
    if (row['strokeCommitted'] == true) undone = await _undoStroke(S7Tool.spotHeal, null);
  } finally {
    if (!identical(brush, brush0)) tools.setBrush(RetouchToolKind.spotHeal, brush0);
    _disarmTool(arm.toolBefore);
  }
  final up = row['upUs'] as int?;
  final done = row['upToSearchDoneMs'] as int?, fin = row['upToFinalOnScreenMs'] as int?;
  RetouchStroke? last;
  for (final s in doc.retouchStrokes) {
    last = s;
  }
  // The stroke is already undone, so the radius comes from the brush settings with the same formula
  // as the overlay.
  return {
    ...row,
    'zoom': _r(zoom),
    'brushRadius': brush.radius,
    'brushRadiusDefault': brush0.radius,
    'strokeRadiusC': _r(radiusC(brush)),
    'retouchStrokesBelow': doc.retouchStrokes.length,
    'lastStrokeBelowTool': last?.toolId,
    'searchToFinalOnScreenMs': done == null || fin == null ? null : fin - done,
    'spotSearches': [
      for (final e in spotSearchProbe().skip(probe0))
        {
          for (final k in e.keys)
            if (k != 't0Us' && k != 't1Us') k: e[k],
          if (up != null && e['t0Us'] is int) 'startMs': _r(((e['t0Us'] as int) - up) / 1000),
          if (up != null && e['t1Us'] is int) 'endMs': _r(((e['t1Us'] as int) - up) / 1000),
        },
    ],
    'undone': undone,
    'searchFrames': searchFrames,
    // How the retouched whole layer was composed after the write-back, one entry each for the base
    // in fit view, the histogram, ….
    'layerReuses': spotLayerProbe().skip(layer0).toList(),
  };
});

/// Drags exposure for 1 s like [_dragAfter], but starts at once without waiting for a sharp
/// picture.
///
/// Measures the time until the first picture update (visible tiles change), the number of updates
/// in 1 s, and the frames.
Future<Map<String, Object?>> _dragNow(String what, {int? since}) async {
  final docs = c.read(documentProvider.notifier);
  var updates = 0;
  int? first;
  var lastTiles = tileState(c).tiles;
  final tDrag = _now();
  final close = listenTiles(c, (tiles) {
    if (tiles.isNotEmpty && !identical(tiles, lastTiles)) {
      updates++;
      first ??= _now();
    }
    lastTiles = tiles;
  });
  c.read(isUserDraggingSliderProvider.notifier).set(true);
  final dev = c.read(documentProvider).doc!.develop;
  final sw = Stopwatch()..start();
  while (sw.elapsedMilliseconds < 1000) {
    final t = sw.elapsedMilliseconds / 1000;
    docs.edit((d) => d.copyWith(develop: dev.copyWith(exposure: dev.exposure + 0.5 * math.sin(2 * math.pi * t))));
    await SchedulerBinding.instance.endOfFrame;
    SchedulerBinding.instance.scheduleFrame();
  }
  final tEnd = _now();
  docs.edit((d) => d.copyWith(develop: dev));
  c.read(isUserDraggingSliderProvider.notifier).set(false);
  close();
  final firstTime = first;
  final fs = frameStats(tDrag, tEnd);
  return {
    'case': what,
    'firstUpdateMs': _msFrom(tDrag, firstTime),
    'firstUpdateOnScreenMs': firstTime == null ? null : _onScreenMs(tDrag, firstTime),
    'updatesIn1s': updates,
    'frames': fs['frames'], 'raster_p90': fs['raster_p90'], 'total_p90': fs['total_p90'],
    'maxFrame': fs['maxFrame'], 'maxTotal': fs['maxTotal'],
    'work': workBetween(tDrag, tEnd),
    // Timeline from [since] (up) to 100 ms after the first update, relative to the start of the
    // drag.
    if (since != null) 'timeline': timelineBetween(since, (firstTime ?? tEnd) + 100000, tDrag),
  };
}

/// Returns to history entry [index], before these strokes, and waits until the shown document has
/// [count] retouch strokes again and the visible area is sharp.
Future<void> _backTo(int index, int count) async {
  final docs = c.read(documentProvider.notifier);
  if (c.read(documentProvider).index != index) docs.jumpTo(index);
  await _whenShown((d) => _retouchCount(d) == count, timeoutMs: 30000);
  if (tileState(c).tiles.isNotEmpty) await waitFor(_hiResReady, timeoutMs: 30000);
  await frames(2);
}

/// Whether the spot heal with [id] in [d] has a source.
bool _spotResolvedIn(EditDocument d, NodeId id) {
  for (final s in d.retouchStrokes) {
    if (s.id == id) return !(s.data is SpotHealData && (s.data as SpotHealData).isPending);
  }
  return false;
}

/// Drags exposure at 1:1 between the up event of a spot heal and the write-back of its source, and
/// measures the time until the first picture update.
///
/// A second drag after the stroke is resolved, without a pending search, serves for comparison. A
/// pending search must not delay the first update by more than one frame. `resolvedAfterDrag` tells
/// whether the resolved picture appears within 15 s, as a write-back rejected during the drag must
/// not lose the source. Returns to the earlier document at the end.
Future<Map<String, Object?>> s7SpotDrag() => scenario('s7_spot_drag', () async {
  final arm = await _armTool(S7Tool.spotHeal);
  if (arm == null) return {'error': 'overlay not found'};
  final i0 = c.read(documentProvider).index;
  final before = _retouchCount(c.read(documentProvider).doc);
  final brush = c.read(retouchToolProvider).brushOf(RetouchToolKind.spotHeal);
  final box = c.read(hiResDisplaySizeProvider)!;
  final len = 5 * brush.radius * box.width;
  final area = arm.area;
  Offset pos(int i) => Offset(area.center.dx - len / 2 + len * i / 19, area.center.dy);
  Map<String, Object?>? withSearch, without;
  bool? resolvedAfter;
  int? upToResolvedOnScreenMs;
  bool? committed;
  try {
    await waitFor(_hiResReady, timeoutMs: 30000);
    await sleep(800);
    final synth = await _synthStroke(pos, 20, pointer: 61);
    committed = _retouchCount(c.read(documentProvider).doc) > before;
    // Start dragging in the next frame after up.
    SchedulerBinding.instance.scheduleFrame();
    await SchedulerBinding.instance.endOfFrame;
    final probe0 = spotSearchProbe().length;
    withSearch = await _dragNow('with pending search', since: synth.up - 50000);
    bool resolved(EditDocument d) => _retouchCount(d) > before && !_lastSpotPending(d);
    final at = await _whenShown(resolved, timeoutMs: 15000);
    resolvedAfter = at != 0;
    upToResolvedOnScreenMs = at == 0 ? null : _onScreenMs(synth.up, at);
    // Parts of the search for this stroke, relative to up.
    withSearch['spotSearches'] = [
      for (final e in spotSearchProbe().skip(probe0))
        {
          for (final k in e.keys)
            if (k != 't0Us' && k != 't1Us') k: e[k],
          if (e['t0Us'] is int) 'startFromUpMs': _r(((e['t0Us'] as int) - synth.up) / 1000),
          if (e['t1Us'] is int) 'endFromUpMs': _r(((e['t1Us'] as int) - synth.up) / 1000),
        },
    ];
    await waitFor(_hiResReady, timeoutMs: 30000);
    await sleep(1300);
    without = await _dragNow('no search', since: _now() - 50000);
    await waitFor(_hiResReady, timeoutMs: 30000);
    await sleep(800);
  } finally {
    await _backTo(i0, before);
    _disarmTool(arm.toolBefore);
  }
  final a = withSearch['firstUpdateOnScreenMs'] as int?, b = without['firstUpdateOnScreenMs'] as int?;
  return {
    'strokeCommitted': committed,
    'withSearch': withSearch,
    'withoutSearch': without,
    'firstUpdateDiffMs': a == null || b == null ? null : a - b,
    'resolvedAfterDrag': resolvedAfter,
    'upToResolvedOnScreenMs': upToResolvedOnScreenMs,
  };
});

/// Paints 5 quick spot heal strokes at 1:1 at separate places, 20 events (0.17 s) each and 200 ms
/// apart.
///
/// Records for each stroke the time from up until its resolved picture is on screen
/// (`upToResolvedOnScreenMs`, in painting order) and the order in which they are resolved
/// (`order`). Returns to the earlier document at the end.
Future<Map<String, Object?>> s7Spot5() => scenario('s7_spot5', () async {
  final arm = await _armTool(S7Tool.spotHeal);
  if (arm == null) return {'error': 'overlay not found'};
  final i0 = c.read(documentProvider).index;
  final before = _retouchCount(c.read(documentProvider).doc);
  final brush = c.read(retouchToolProvider).brushOf(RetouchToolKind.spotHeal);
  final box = c.read(hiResDisplaySizeProvider)!;
  final len = 5 * brush.radius * box.width;
  final area = arm.area;
  final ids = <NodeId>[];
  final ups = <int>[];
  final shownAt = <NodeId, int>{};
  final probe0 = spotSearchProbe().length;
  final sub = c.listen(viewportRenderProvider.select((s) => s.shownDoc), (_, d) {
    if (d == null) return;
    for (final id in ids) {
      if (!shownAt.containsKey(id) && _spotResolvedIn(d, id)) shownAt[id] = _now();
    }
  });
  var allShown = false;
  try {
    await waitFor(_hiResReady, timeoutMs: 30000);
    await sleep(800);
    const centers = [Offset(0.22, 0.38), Offset(0.4, 0.62), Offset(0.56, 0.36), Offset(0.72, 0.64), Offset(0.86, 0.45)];
    for (var k = 0; k < centers.length; k++) {
      final o = Offset(area.left + area.width * centers[k].dx, area.top + area.height * centers[k].dy);
      Offset pos(int i) => Offset(o.dx - len / 2 + len * i / 19, o.dy);
      final n0 = _retouchCount(c.read(documentProvider).doc);
      final synth = await _synthStroke(pos, 20, pointer: 81 + k);
      ups.add(synth.up);
      final d = c.read(documentProvider).doc!;
      if (_retouchCount(d) > n0) ids.add(d.retouchStrokes.last.id);
      if (k < centers.length - 1) await sleep(200);
    }
    allShown = await waitFor(() => ids.every(shownAt.containsKey), timeoutMs: 60000) != null;
    if (tileState(c).tiles.isNotEmpty) await waitFor(_hiResReady, timeoutMs: 30000);
    await sleep(1300);
  } finally {
    sub.close();
    await _backTo(i0, before);
    _disarmTool(arm.toolBefore);
  }
  final order = [...ids.where(shownAt.containsKey)]..sort((a, b) => shownAt[a]!.compareTo(shownAt[b]!));
  final orderIdx = [for (final id in order) ids.indexOf(id) + 1];
  return {
    'strokes': ids.length,
    'allShown': allShown,
    'upToResolvedOnScreenMs': [
      for (var k = 0; k < ids.length; k++) shownAt[ids[k]] == null ? null : _onScreenMs(ups[k], shownAt[ids[k]]!),
    ],
    'upToResolvedStateMs': [for (var k = 0; k < ids.length; k++) _msFrom(ups[k], shownAt[ids[k]])],
    'order': orderIdx,
    'inOrder': orderIdx.length == ids.length && [for (var k = 0; k < orderIdx.length; k++) orderIdx[k] == k + 1].every((e) => e),
    'lastUpToAllShownMs': ups.isEmpty || !allShown
        ? null
        : _onScreenMs(ups.last, [for (final id in ids) shownAt[id]!].reduce(math.max)),
    // Searches of the strokes, in search order and relative to the first up: whether the source
    // level is cached from the second stroke on at the same zoom, and the time of each part.
    'spotSearches': [
      for (final e in spotSearchProbe().skip(probe0))
        {
          for (final k in e.keys)
            if (k != 't0Us' && k != 't1Us') k: e[k],
          if (ups.isNotEmpty && e['t0Us'] is int) 'startMs': _r(((e['t0Us'] as int) - ups.first) / 1000),
          if (ups.isNotEmpty && e['t1Us'] is int) 'endMs': _r(((e['t1Us'] as int) - ups.first) / 1000),
        },
    ],
  };
});

/// Spot heal with geometry correction: 5 strokes at different places at the same zoom. Each waits
/// until the previous one is resolved on screen and another 0.8 s, so that their parts stay
/// separate. Returns to the earlier document at the end.
///
/// [seconds] 0.1 is a tap (a short line of 4 radii), 0.5 a usual stroke (5 radii). `"s7Geom"` sets
/// the geometry: `persp`, `lens`, or rotation + straighten by default.
///
/// Records for each stroke:
/// - The radius in the document, the search frame, and whether its level was cached before the
///   search.
/// - The time for render (of which the source level, and the number of patches), readback and
///   scoring, and from up until resolved on screen.
/// - Count and bytes of the source levels for searches in the cache (source entries whose size is
///   not a pyramid level) and the evictions.
/// - Misses and stores by kind of entry until resolved on screen, to see whether evicted viewport
///   tiles are computed again.
/// - Available memory.
Future<Map<String, Object?>> s7SpotGeom(String tag, {required double seconds}) => scenario('s7_spotgeom_$tag', () async {
  final arm = await _armTool(S7Tool.spotHeal);
  if (arm == null) return {'error': 'overlay not found'};
  final i0 = c.read(documentProvider).index;
  final before = _retouchCount(c.read(documentProvider).doc);
  final brush = c.read(retouchToolProvider).brushOf(RetouchToolKind.spotHeal);
  final box = c.read(hiResDisplaySizeProvider)!;
  final len = (seconds < 0.3 ? 4 : 5) * brush.radius * box.width;
  final n = seconds < 0.3 ? 6 : 20;
  final area = arm.area;
  final cache = c.read(renderCacheProvider);
  final src = c.read(documentProvider).doc!.source;
  // Sizes of the pyramid levels. A source entry of another size belongs to a search, whose frame
  // depends on the radius.
  final levels = <(int, int)>{
    for (var m = 0, w = src.width, h = src.height; m < 12; m++, w = (w + 1) ~/ 2, h = (h + 1) ~/ 2) (w, h),
  };
  Map<String, Object?> searchLevels() {
    final l = [
      // ignore: invalid_use_of_visible_for_testing_member
      for (final e in cache.sizesOf(CacheKind.sourceLevel))
        if (!e.region && !levels.contains((e.width, e.height))) e,
    ];
    return {
      'count': l.length,
      'MB': _r(l.fold(0, (a, e) => a + e.bytes) / (1 << 20)),
      'sizes': [for (final e in l) '${e.width}x${e.height} ${e.priority.name}'],
    };
  }

  int? memMB() {
    try {
      final m = RegExp(r'MemAvailable:\s+(\d+)').firstMatch(File('/proc/meminfo').readAsStringSync());
      return m == null ? null : int.parse(m.group(1)!) ~/ 1024;
    } catch (_) {
      return null;
    }
  }

  Map<String, int> diff(Map<CacheKind, int> a, Map<CacheKind, int> b) => {
    for (final k in CacheKind.values)
      if ((a[k] ?? 0) != (b[k] ?? 0)) k.name: (a[k] ?? 0) - (b[k] ?? 0),
  };
  final rows = <Map<String, Object?>>[];
  // Time of up and of the state with the resolved picture for each stroke. The frame on screen is
  // known only after the frame timings arrive, so it is computed at the end.
  final shownAt = <(int, int)>[];
  try {
    await waitFor(_hiResReady, timeoutMs: 30000);
    await sleep(800);
    const centers = [Offset(0.22, 0.32), Offset(0.4, 0.66), Offset(0.58, 0.34), Offset(0.74, 0.68), Offset(0.86, 0.42)];
    for (var k = 0; k < centers.length; k++) {
      final o = Offset(area.left + area.width * centers[k].dx, area.top + area.height * centers[k].dy);
      Offset pos(int i) => Offset(o.dx - len / 2 + len * i / (n - 1), o.dy);
      final n0 = _retouchCount(c.read(documentProvider).doc);
      final probe0 = spotSearchProbe().length;
      final ev0 = cache.evictions;
      final synth = await _synthStroke(pos, n, pointer: 91 + k);
      final d = c.read(documentProvider).doc!;
      if (_retouchCount(d) <= n0) {
        rows.add({'k': k, 'error': 'not committed'});
        continue;
      }
      final rs = d.retouchStrokes.last;
      final id = rs.id;
      // Misses and stores of the viewport redraw, from the end of the search (source written back)
      // until the resolved picture is on screen.
      var resolvedAt = 0;
      Map<CacheKind, int>? miss0, put0;
      final sub = c.listen(documentProvider.select((s) => s.doc), (_, doc) {
        if (resolvedAt == 0 && doc != null && _spotResolvedIn(doc, id)) {
          resolvedAt = _now();
          miss0 = Map.of(cache.misses);
          put0 = Map.of(cache.puts);
        }
      });
      final shown = await _whenShown((doc) => _spotResolvedIn(doc, id), timeoutMs: 30000);
      shownAt.add((synth.up, shown));
      sub.close();
      final miss1 = Map.of(cache.misses), put1 = Map.of(cache.puts);
      if (tileState(c).tiles.isNotEmpty) await waitFor(_hiResReady, timeoutMs: 30000);
      final searches = [
        for (final e in spotSearchProbe().skip(probe0))
          {
            for (final key in ['radius', 'frameW', 'frameH', 'windowW', 'windowH', 'wholeLayer', 'levelFits',
                'levelCachedBefore', 'levelCachedAfter', 'renderMs', 'sourceMs', 'patchesComputed', 'readbackMs',
                'scoreMs', 'found'])
              key: e[key],
          },
      ];
      rows.add({
        'k': k,
        'radiusC': _r(rs.stroke.radius),
        'searches': searches,
        'upToFinalStateMs': _msFrom(synth.up, shown),
        'searchLevels': searchLevels(),
        'evictions': cache.evictions - ev0,
        'cacheMB': _r(cache.bytes / (1 << 20)),
        'missesAfterWriteBack': miss0 == null ? null : diff(miss1, miss0!),
        'putsAfterWriteBack': put0 == null ? null : diff(put1, put0!),
        'memAvailMB': memMB(),
      });
      await sleep(800);
    }
  } finally {
    await _backTo(i0, before);
    _disarmTool(arm.toolBefore);
  }
  await sleep(1200);
  var j = 0;
  for (final r in rows) {
    if (r.containsKey('error') || j >= shownAt.length) continue;
    final (up, shown) = shownAt[j++];
    r['upToFinalOnScreenMs'] = shown == 0 ? null : _onScreenMs(up, shown);
  }
  return {'zoom': _r(c.read(zoomScaleProvider)), 'seconds': seconds, 'strokes': rows, 'geom': _s7Geom};
});

/// `"s7ReadyStrokes": 8`: number of ready strokes per run (`s7_stroke_local_ready` / `_ready_fit`).
final int _s7ReadyStrokes = (_cfg['s7ReadyStrokes'] as int?) ?? 8;

/// Paints [count] ready strokes: wait until the session is ready and stays so for two frames → down
/// → paint → wait for the final picture on screen.
///
/// Every stroke except the last is undone after its measurement and once its preparation is over,
/// so all strokes start from the same document and the scenario ends with the original document +
/// one stroke. The plain fields of the row (`downToFirstHintFrameMs`, `during`, `ms`, `work`, frame
/// statistics, …) are those of stroke 1.
///
/// Strokes 2 and later shift by a few pixels ([_readyShift]). Otherwise a repeated stroke often has
/// the same fingerprint as the undone one, and storing its coverage after up
/// (`LivePromotion.coverageStored`) would hit the cache, which never happens in real use. `storeMs`
/// is the time from the first `promoted` after up to the next `liveEnd`, and `storeWork` the render
/// work submitted in it; both are about 0 on such a hit.
///
/// `readyStrokes` summarizes all strokes: the first frame with the real result, the latency of the
/// first 6 events, whether the session was ready at down, what the viewport was busy with
/// (preparation / prefetch / promotion), GPU work in the 100 ms before down, time since each idle
/// task last started or ended, and median, maximum and counts of the first frame.
///
/// [tool] can be `S7Tool.clone` with a known source offset, which is then not set again. When the
/// session never becomes ready, the stroke starts anyway after [_readyTimeoutMs] and the values are
/// those of the hint. [base] shifts the whole group, in global logical pixels.
Future<Map<String, Object?>> s7ReadyStrokes({
  required String suffix,
  int? count,
  S7Tool tool = S7Tool.local,
  Offset base = Offset.zero,
}) async {
  final total = math.max(1, count ?? _s7ReadyStrokes);
  _Armed? arm;
  final first = await scenario('s7_stroke_${tool.name}$suffix', () async {
    arm = await _armTool(tool);
    if (arm == null) return {'error': 'overlay not found'};
    return _strokeOnce(tool, arm!, seconds: 2, span: 0.7, waitReady: true, sample: false, shift: base);
  });
  final a = arm;
  if (a == null) return first;
  final rows = [first];
  // Whether each stroke was undone (null for the last one, which stays).
  final undone = <bool?>[];
  // Which stroke count the effect and the mask hint on screen have after an undo, one entry per
  // state update: undo → effect swapped, undo → mask hint swapped.
  final undoAt = <(int, int)>[];
  final shownLog = <(int, int?, int?)>[];
  final vpn = c.read(viewportRenderProvider.notifier);
  final sub = c.listen(viewportRenderProvider, (_, s) {
    if (!_paintsLocal(tool)) return;
    final t = _now();
    void note() =>
        shownLog.add((t, _strokesOrNull(tool, s.shownDoc, a.local), _strokesOrNull(tool, _maskShownDoc(vpn, s), a.local)));
    note();
    // The document of the mask tiles is recorded in the same synchronous code after the
    // notification that swaps them, without another notification. Read once more after that code;
    // the time is still that of the notification.
    scheduleMicrotask(note);
  });
  try {
    for (var k = 1; k < total; k++) {
      undone.add(rows.last['strokeCommitted'] == true && await _undoStroke(tool, a.local, log: undoAt));
      rows.add(await _strokeOnce(
          tool, a,
          seconds: 2, span: 0.7, waitReady: true, sample: false, pointer: 70 + k, shift: base + _readyShift(k)));
    }
    undone.add(null);
  } finally {
    sub.close();
    _disarmTool(a.toolBefore);
  }
  await sleep(1200);
  // For every undo, in ms: until the effect / mask hint of the document after the undo is on screen
  // (null when not before the next down), and until the session of the next stroke is ready without
  // reopening in the next two frames.
  final undoEffect = <int?>[], undoMask = <int?>[], undoReady = <int?>[];
  for (final (tU, want) in undoAt) {
    final next = rows.map((r) => r['tDownUs'] as int?).whereType<int>().where((t) => t > tU).firstOrNull;
    final ready = rows.map((r) => r['tReadyUs'] as int?).whereType<int>().where((t) => t > tU).firstOrNull;
    undoReady.add(ready == null ? null : ((ready - tU) / 1000).round());
    final win = [for (final e in shownLog) if (e.$1 >= tU && (next == null || e.$1 < next)) e];
    final te = win.where((e) => e.$2 == want).map((e) => e.$1).firstOrNull;
    final tm = win.where((e) => e.$3 == want).map((e) => e.$1).firstOrNull;
    undoEffect.add(te == null ? null : _onScreenMs(tU, te));
    undoMask.add(tm == null ? null : _onScreenMs(tU, tm));
  }
  return {
    ...first,
    'readyStrokes': {
      ..._readySummary(rows),
      'undoneAfter': undone,
      if (_paintsLocal(tool)) 'undoToEffectOnScreenMs': undoEffect,
      if (_paintsLocal(tool)) 'undoToMaskOnScreenMs': undoMask,
      'undoToReadyMs': undoReady,
    },
  };
}

int? _strokesOrNull(S7Tool tool, EditDocument? d, NodeId? local) => d == null ? null : _strokesOf(tool, d, local);

/// Document of the mask hint on screen, or null for a promoted or live one, or when this version of
/// the app does not expose it.
///
/// Zoomed in with mask tiles shown, it is the document for which all tiles were last up to date;
/// otherwise that of the base.
EditDocument? _maskShownDoc(ViewportRenderNotifier vpn, ViewportRenderState s) {
  if (_noMaskApi) return null;
  try {
    final dynamic d = vpn, st = s;
    if (st.maskLocal == null) return null;
    final tiles = (st.maskTiles as Map).isNotEmpty;
    return (tiles && d.debugMaskWhole != true ? d.debugMaskTilesDoc : d.debugMaskBaseDoc) as EditDocument?;
  } on NoSuchMethodError {
    _noMaskApi = true;
    return null;
  }
}

/// Whether this version of the app lacks the mask hint structure. After the first failure it is not
/// tried again, because an exception on every state update would disturb the measured strokes.
bool _noMaskApi = false;

/// Shift of ready stroke [k] (from 0) relative to the first, in global logical pixels: 3 to the
/// right and 2 down per stroke.
///
/// The points in C, and so the fingerprints, are all different. The shift is far smaller than the
/// margin of the stroke in the paintable area of [_armTool], so it stays in the visible area and in
/// the block prepared before down.
Offset _readyShift(int k) => Offset(3.0 * k, 2.0 * k);

/// `"s7OverLocals": 1` / `2`: before the ready strokes, adds a stroke to this many local
/// adjustments after the first one with a brush, covering the path of the ready strokes. The patch
/// of the stroke then lies below that many other local adjustments. Done once per view and not
/// timed.
final int _s7OverLocals = (_cfg['s7OverLocals'] as int?) ?? 0;

/// Points (in C) and radius of a stroke that covers the path of the ready strokes.
///
/// Ready strokes follow a sine from 15 to 85 % of the width of the paintable area and ±0.3 of its
/// height ([_strokeOnce]), plus [_readyShift]. This stroke follows the center line from 10 to 90 %,
/// with a radius of 0.45 times the height.
Future<({List<Vec2> points, double radius, String? error})> _readyPathCover() async {
  final arm = await _armTool(S7Tool.local);
  if (arm == null) return (points: const <Vec2>[], radius: 0.0, error: 'overlay not found');
  final area = arm.area;
  final pts = <Vec2>[
    for (var i = 0; i <= 32; i++)
      ?_globalToCanon(arm.paint, Offset(area.left + area.width * (0.1 + 0.8 * i / 32), area.center.dy + 7)),
  ];
  final mid = _globalToCanon(arm.paint, area.center);
  final top = _globalToCanon(arm.paint, Offset(area.center.dx, area.center.dy - 0.45 * area.height));
  _disarmTool(arm.toolBefore);
  await frames(2);
  if (pts.length < 2 || mid == null || top == null) {
    return (points: const <Vec2>[], radius: 0.0, error: 'path outside the image');
  }
  return (points: pts, radius: mid.distanceTo(top), error: null);
}

/// Adds a stroke to each of the next [_s7OverLocals] local adjustments ([_readyPathCover]).
Future<Map<String, Object?>> _overReadyPath() async {
  final (points: pts, :radius, :error) = await _readyPathCover();
  if (error != null) return {'error': error};
  final added = <String>[];
  for (var k = 1; k <= _s7OverLocals; k++) {
    final local = _brushLocal(k);
    if (local == null) break;
    final stroke = Stroke(id: NodeId.generate(NodeId.stroke), radius: radius, points: StrokePoints.fromVecs(pts));
    c.read(documentProvider.notifier).apply((d) => d.updateLocal(local, (l) {
      final b = l.components.whereType<BrushComponent>().first;
      return l.updateComponent(b.id, (_) => b.copyWith(strokes: [...b.strokes, stroke]));
    }));
    added.add(local.value);
  }
  await frames(2);
  await waitFor(() => _hiResReady() || c.read(viewportRenderProvider).tiles.isEmpty, timeoutMs: 60000);
  await sleep(2000);
  return {'overLocals': added, 'overRadiusC': _r(radius), 'overPoints': pts.length};
}

/// Longest wait for a ready session: 30 s for a local brush, whose committed coverage takes seconds
/// with many strokes, and 3 s for retouch tools, which prepare only a composite. After one timeout
/// it is 300 ms, for versions where retouch tools have no live session.
int _readyTimeoutMs(S7Tool tool) => _paintsLocal(tool) ? 30000 : (_retouchNeverReady ? 300 : 3000);
bool _retouchNeverReady = false;

int _strokesOf(S7Tool tool, EditDocument? d, NodeId? local) =>
    _paintsLocal(tool) ? _localStrokes(d, local!) : _retouchCount(d);

/// Undoes the last stroke after its preparation is over, and waits until the picture shows the
/// document without it.
///
/// Returns whether the document lost the stroke. [log] receives the time of the undo and the stroke
/// count after it.
Future<bool> _undoStroke(S7Tool tool, NodeId? local, {List<(int, int)>? log}) async {
  final vpn = c.read(viewportRenderProvider.notifier);
  final ready = await waitFor(() => vpn.debugLiveReady, timeoutMs: _readyTimeoutMs(tool));
  if (!_paintsLocal(tool) && ready == null) _retouchNeverReady = true;
  final n = _strokesOf(tool, c.read(documentProvider).doc, local);
  log?.add((_now(), n - 1));
  c.read(documentProvider.notifier).undo();
  final ok = _strokesOf(tool, c.read(documentProvider).doc, local) == n - 1;
  await _whenShown((d) => _strokesOf(tool, d, local) == n - 1, timeoutMs: 30000);
  if (tileState(c).tiles.isNotEmpty) await waitFor(_hiResReady, timeoutMs: 30000);
  await frames(2);
  return ok;
}

double? _median(Iterable<double> values) {
  final s = values.toList()..sort();
  if (s.isEmpty) return null;
  return _r(s.length.isOdd ? s[s.length ~/ 2] : (s[s.length ~/ 2 - 1] + s[s.length ~/ 2]) / 2);
}

Map<String, Object?> _readySummary(List<Map<String, Object?>> rows) {
  final first = [for (final r in rows) (r['downToFirstHintFrameMs'] as num?)?.toDouble()];
  final got = [for (final v in first) ?v];
  List<Object?> col(String k) => [for (final r in rows) r[k]];
  return {
    'count': rows.length,
    // Down → first frame with the real result on screen, per stroke; null when the stroke never
    // showed one.
    'firstFrameMs': first,
    'median': _median(got), 'max': got.isEmpty ? null : _r(got.reduce(math.max)),
    'le33': got.where((v) => v <= 33).length, 'le50': got.where((v) => v <= 50).length,
    'gt50': first.where((v) => v == null || v > 50).length, 'gt66': first.where((v) => v == null || v > 66).length,
    'missing': first.where((v) => v == null).length,
    'firstFeedbackMs': col('downToFirstFeedbackMs'),
    'firstEvents': col('firstEventsHintLatency'),
    'latency_p50': col('hintLatency_p50'), 'latency_p90': col('hintLatency_p90'),
    'frameTime_p90': [
      for (final r in rows)
        switch (r['during']) {
          {'build_p90': final num b, 'raster_p90': final num ra} => math.max(b, ra),
          _ => null,
        },
    ],
    'traceFrames': col('traceFrames'),
    'readyAtDown': col('liveReadyAtDown'), 'readyWaitMs': col('readyWaitMs'), 'unpinnedAtDown': col('unpinnedAtDown'),
    'underlayWaitMs': col('underlayWaitMs'), 'underlaysAtDown': col('underlaysAtDown'),
    // Unfinished work of the viewport at down (`debugBusy`): preparation (coverage of the selection
    // / live session), prefetch (also when only scheduled), promotion.
    'busyAtDown': col('busyAtDown'),
    'workBeforeDown': col('workBeforeDown'), 'lastWorkBeforeDownMs': col('lastWorkBeforeDownMs'),
    'sinceJobMs': col('sinceJobMs'),
    'eventsAroundDown': col('eventsAroundDown'),
    'upToFinalOnScreenMs': col('upToFinalOnScreenMs'), 'promotionMs': col('promotionMs'),
    'realAtUp': col('realAtUp'), 'upToNextReadyMs': col('upToNextReadyMs'),
    // Shift of each stroke ([_readyShift]), time and render work of storing the coverage after up,
    // and events after up.
    'shiftPx': col('shiftPx'), 'storeMs': col('storeMs'), 'storeWork': col('storeWork'),
    'eventsAfterUp': col('eventsAfterUp'),
    'realUpdates': col('realUpdates'),
    'realUpdateGap_p50': col('realUpdateGap_p50'), 'realUpdateGap_p90': col('realUpdateGap_p90'),
    'feedbackLatency_p50': col('feedbackLatency_p50'), 'feedbackLatency_p90': col('feedbackLatency_p90'),
    // Work of both sessions per frame for each stroke ([_frameWorkSummary]).
    'perFrame': col('perFrame'), 'maskShown': col('maskShown'), 'liveWork': col('liveWork'),
    if (_s7Only.contains('restore')) ...{'firstFrames': col('firstFrames'), 'cacheAtDown': col('cacheAtDown')},
  };
}

/// How often the real result on screen changed (frames of [recs] with more points of the stroke)
/// and the time between changes.
///
/// For strokes with a result per frame this is the frame interval, for heal, which starts the next
/// update after the last is done, the interval between two updates.
Map<String, Object?> _realUpdateStats(List<(int, double?)> recs) {
  final at = <int>[];
  double? last;
  for (final r in recs) {
    final x = r.$2;
    if (x == null || (last != null && x <= last)) continue;
    last = x;
    final done = _rasterDoneOfFrameAt(r.$1);
    if (done != null) at.add(done);
  }
  final gaps = [for (var i = 1; i < at.length; i++) (at[i] - at[i - 1]) / 1000];
  return {
    'realUpdates': at.length,
    'realUpdateGap_p50': _r(_pct(gaps, .5)), 'realUpdateGap_p90': _r(_pct(gaps, .9)),
    'realUpdateGap_max': gaps.isEmpty ? null : _r(gaps.reduce(math.max)),
  };
}

/// Measures the time from up until the next stroke can be ready.
///
/// From its creation right after the up event it checks `debugLiveReady` every 4 ms, that is,
/// whether a session reopened by the same tool at the same place would be `readyToStart`.
/// [stableAt] is the start of the first ready period that lasts two frames (34 ms). This is the
/// same criterion as before a ready stroke, but it requests no frames, so the frames after up stay
/// as they are.
class _ReadyWatch {
  _ReadyWatch(this.vpn) {
    _timer = Timer.periodic(const Duration(milliseconds: 4), (_) => _tick());
    _tick();
  }

  final ViewportRenderNotifier vpn;
  late final Timer _timer;
  int? _runStart;

  /// Start of the first stable ready period in Timeline microseconds, or null when there is none
  /// yet.
  int? stableAt;

  /// How often the session stopped being ready again, because it reopened.
  var flips = 0;

  /// Time and new value of each change of the reason for not being ready (`debugNotReadyWhy`).
  final trail = <(int, String?)>[];

  void _tick() {
    if (stableAt != null) return;
    final now = _now();
    final why = _notReadyWhy(vpn);
    if (trail.isEmpty || trail.last.$2 != why) trail.add((now, why));
    if (vpn.debugLiveReady) {
      final start = _runStart ??= now;
      if (now - start >= 34000) stableAt = start;
    } else {
      if (_runStart != null) flips++;
      _runStart = null;
    }
  }

  void stop() => _timer.cancel();
}

/// Why a stroke that starts now would not be ready (`ViewportRenderNotifier.debugNotReadyWhy`), or
/// `?` when this version of the app does not have it.
String? _notReadyWhy(ViewportRenderNotifier vpn) {
  try {
    final dynamic d = vpn;
    return d.debugNotReadyWhy as String?;
  } on NoSuchMethodError {
    return '?';
  }
}

/// Whether the underlays of all targets are prepared for a stroke that creates a local adjustment
/// (`LiveSession.lacksUnderlays`). Always true for a session that does not change its underlay.
///
/// Null without a ready session, or when this version of the app does not have the flag.
bool? _underlaysReady(ViewportRenderNotifier vpn) {
  try {
    final dynamic s = vpn.debugLiveSession;
    return s == null ? null : !(s.lacksUnderlays as bool);
  } on NoSuchMethodError {
    return null;
  }
}

/// Number of frames so far that kept the real result and drew the newer part of the stroke as a
/// trace (`ViewportRenderNotifier.debugTailFrames`), or null when this version of the app does not
/// have it.
int? _tailFramesNow(ViewportRenderNotifier vpn) {
  try {
    final dynamic d = vpn;
    return d.debugTailFrames as int?;
  } on NoSuchMethodError {
    return null;
  }
}

/// Number of targets that the effect / mask hint session in use has drawn in full because they had
/// no underlay (`LiveSession.debugFullTargets`), or null where this version of the app does not
/// have it.
(int?, int?) _fullTargetsNow(ViewportRenderNotifier vpn) {
  final e = vpn.debugLiveSession?.debugFullTargets;
  int? m;
  try {
    final dynamic d = vpn;
    m = (d.debugLiveMaskSession as LiveSession?)?.debugFullTargets;
  } on NoSuchMethodError {
    m = null;
  }
  return (e, m);
}

Future<Map<String, Object?>> _strokeOnce(
  S7Tool tool,
  _Armed arm, {
  required double seconds,
  required double span,
  required bool waitReady,
  int pointer = 7,
  bool sample = true,
  double? shortPx,
  Offset shift = Offset.zero,
  Future<void> Function()? afterReady,
}) async {
  int? readyWaitMs, readyAtUs, underlayWaitMs;
  if (waitReady) {
    final vpn0 = c.read(viewportRenderProvider.notifier);
    final t0 = _now();
    final limit = _readyTimeoutMs(tool);
    // A frame may be waiting for the session at the moment it becomes ready, so go two frames
    // further. The session can reopen in these frames, when the overlay reports a new mask hint
    // image. Then wait again, because the stroke should start with a ready session.
    for (var i = 0; i < 40; i++) {
      final ready = await waitFor(() => vpn0.debugLiveReady, timeoutMs: limit);
      if (!_paintsLocal(tool) && ready == null) _retouchNeverReady = true;
      readyAtUs = _now();
      readyWaitMs = ((readyAtUs - t0) / 1000).round();
      await frames(2);
      if (vpn0.debugLiveReady || readyWaitMs >= limit) break;
    }
    // Underlays are prepared after the session is ready; wait for them at most 2 more seconds.
    if (_underlaysReady(vpn0) == false) {
      final t1 = _now();
      await waitFor(() => _underlaysReady(vpn0) != false, timeoutMs: 2000);
      underlayWaitMs = ((_now() - t1) / 1000).round();
    }
  }
  await afterReady?.call();
  final paint = arm.paint, area = arm.area, local = arm.local;
  final n = math.max(8, (seconds * 120).round());
  // [shift] moves the whole stroke ([_readyShift]).
  Offset pos(int i) {
    final t = i / (n - 1);
    // [shortPx]: a short line of this length in the center of the picture, in logical pixels on
    // screen, like removing a speck of dust.
    if (shortPx != null) return Offset(area.center.dx - shortPx / 2 + shortPx * t, area.center.dy) + shift;
    return Offset(
      area.left + area.width * (0.15 + span * t),
      area.center.dy + area.height * 0.3 * (span / 0.7) * math.sin(2 * math.pi * t),
    ) + shift;
  }

  // Without [sample] the source offset of clone is already set (aligned) and stays.
  if (sample && (tool == S7Tool.clone || tool == S7Tool.heal)) {
    _setSourceNear(paint, pos(0));
    await frames(2);
  }
  if (_s7ArmWaitMs > 0) await sleep(_s7ArmWaitMs);
  final docBefore = c.read(documentProvider).doc;
  final before = _paintsLocal(tool) ? _localStrokes(docBefore, local!) : _retouchCount(docBefore);
  bool has(EditDocument d) => (_paintsLocal(tool) ? _localStrokes(d, local!) : _retouchCount(d)) > before;

  final localX = [for (var i = 0; i < n; i++) paint.globalToLocal(pos(i)).dx];
  final recs = <(int, double?)>[];
  _installFrameHook();
  final fb = <(int, double?)>[];
  final vpnF = c.read(viewportRenderProvider.notifier);
  final frameWork = <_FrameWork>[];
  var workPrev = _liveWorkNow(vpnF);
  Object? rectsPrev = vpnF.debugLiveSession?.debugLastRects;
  // Number of targets that both sessions drew in full while painting. Takes the largest value over
  // all frames, because the session belongs to this stroke.
  int? fullEff, fullMask;
  _frameHook = (t) {
    recs.add((t, _hintMaxX(paint.painter, localX)));
    fb.add((t, _feedbackMaxX(paint.painter, localX)));
    final (fe, fm) = _fullTargetsNow(vpnF);
    if (fe != null) fullEff = math.max(fullEff ?? 0, fe);
    if (fm != null) fullMask = math.max(fullMask ?? 0, fm);
    // Work of each session in this frame, and the number of patches the effect drew this time
    // (targets touched by the dirty rectangle).
    final now = _liveWorkNow(vpnF);
    final rects = vpnF.debugLiveSession?.debugLastRects;
    final pieces = rects != null && !identical(rects, rectsPrev) ? rects.length : null;
    rectsPrev = rects;
    frameWork.add(_FrameWork(t, _minus(now.effect, workPrev.effect), _minus(now.mask, workPrev.mask), pieces));
    workPrev = now;
  };
  final hiAtDown = tileState(c);
  final vpn = c.read(viewportRenderProvider.notifier);
  final liveFrames0 = vpn.debugLiveFrames, liveLate0 = vpn.debugLiveLateFrames;
  final tip0 = vpn.debugTipBlockMs.length;
  final readyAtDown = vpn.debugLiveReady;
  final unpinnedAtDown = _unpinned();
  final underlaysAtDown = _underlaysReady(vpn);
  final cacheAtDown = _cacheStats();
  final trace0 = vpn.debugTraceFrames, tail0 = _tailFramesNow(vpn);
  final work0 = {for (final e in vpn.debugLiveWork.entries) e.key: List.of(e.value)};
  final asm0 = LiveSession.debugAssembles, asmPx0 = LiveSession.debugAssemblePixels;
  final skips0 = vpn.debugMaskSkips;
  final checks0 = LiveSession.debugKeptChecks, checkMs0 = LiveSession.debugKeptCheckMs;
  final marks0 = LiveSession.debugKeptMarks;
  vpn.debugLastPromotionMs = null;
  // At down: unfinished work of the viewport and the number of render tasks registered in the
  // scheduler.
  //
  // ignore: invalid_use_of_visible_for_testing_member
  final busyAtDown = vpn.debugBusy;
  // ignore: invalid_use_of_visible_for_testing_member
  final tasksAtDown = c.read(renderSchedulerProvider).debugActiveTasks;
  final whyAtDown = _notReadyWhy(vpn);
  final synth = await _synthStroke(pos, n, pointer: pointer);
  final up = synth.up;
  // Whether the picture shows the real result at up, after the up event is dispatched and the
  // overlay has called `liveCommit`: the stroke had frames of the live session and no trace is
  // left. Then the picture does not change at up, and "up → final picture" only measures the next
  // frame that happens to be built after the state contains the stroke. For such strokes, "up →
  // next stroke ready" is the value to look at.
  final tracesAtUp = c.read(viewportRenderProvider).liveTraces.length;
  final realAtUp = tracesAtUp == 0 && vpn.debugLiveFrames - liveFrames0 > 0;
  final nextReady = realAtUp ? _ReadyWatch(vpn) : null;
  final g0 = _gen;
  await frames(2);
  _frameHook = null;
  final committed = has(c.read(documentProvider).doc!);

  // After up: the fully shown document contains the stroke. A spot heal appears first without a
  // source and then resolved.
  int? resolvedAt;
  var shownPending = 0, shownFinal = 0;
  int? previewMs;
  if (committed) {
    final previewWait = nextPreview(g0, timeoutMs: 30000).then((w) => w == null ? null : ((_now() - up) / 1000).round());
    if (tool == S7Tool.spotHeal) {
      final pendingWait = _whenShown(has, timeoutMs: 30000);
      await waitFor(() => !_lastSpotPending(c.read(documentProvider).doc), timeoutMs: 30000);
      resolvedAt = _lastSpotPending(c.read(documentProvider).doc) ? null : _now();
      shownFinal = await _whenShown((d) => has(d) && !_lastSpotPending(d), timeoutMs: 30000);
      shownPending = await pendingWait;
    } else {
      shownFinal = await _whenShown(has, timeoutMs: 30000);
    }
    previewMs = await previewWait;
  }
  final work = workBetween(up, _now());
  await sleep(1300);
  // Up → next stroke ready is usually known within the 1.3 s above. Wait longer when the
  // preparation is slow, as with many strokes or in fit view.
  if (nextReady != null && committed && nextReady.stableAt == null) {
    final left = _readyTimeoutMs(tool) - ((_now() - up) / 1000).round();
    if (left > 0) await waitFor(() => nextReady.stableAt != null, timeoutMs: left);
  }
  nextReady?.stop();
  final hint = _hintLatency(synth.at, localX, recs);
  final next = _nextFrameLatency(synth.at);
  final during = frameStats(synth.down, up);
  // Frame of the up event: the longest frame in the 150 ms after it, which includes the promotion
  // and detaching whole images.
  final release = frameStats(up, up + 150000);
  final firstHint = recs.where((r) => r.$2 != null).map((r) => r.$1).firstOrNull;
  // The first frame that draws a hint is on screen, or the next one that is really drawn if it was
  // dropped.
  int? firstHintDone;
  final firstHintTails = <int>[];
  var hintFramesDropped = 0;
  for (final r in recs) {
    if (r.$2 == null) continue;
    firstHintDone = _rasterDoneOfFrameAt(r.$1, tailUs: firstHintTails.add);
    if (firstHintDone != null) break;
    hintFramesDropped++;
  }
  // GPU work submitted in the 100 ms before down, time since the last submission, and time since
  // each idle task in the timeline of the preview last started or ended: coverage of the selection
  // (`start` / `resume` / `done`), checkpoints (`ckstart` / `ckdone`), session opened (`open`),
  // promotion of the previous stroke (`promoted` / `liveEnd`). Also the events from 3 s before to
  // 0.3 s after down, in milliseconds relative to down.
  final before100 = workBetween(synth.down - 100000, synth.down);
  int? lastWork;
  for (final e in _passes) {
    if (e.$3 <= synth.down && (lastWork == null || e.$3 > lastWork)) lastWork = e.$3;
  }
  final off = _now() - monotonicNow().inMicroseconds;
  double rel(Duration at) => (at.inMicroseconds + off - synth.down) / 1000;
  final sinceJob = <String, int>{};
  final around = <String>[];
  for (final e in vpn.debugSelEvents) {
    final ms = rel(e.$2);
    if (ms <= 0) sinceJob[e.$1.split(' ').first] = (-ms).round();
    if (ms >= -3000 && ms <= 300) around.add('${e.$1}@${ms.toStringAsFixed(1)}');
  }
  // The first 24 events after up, in milliseconds. Storing the coverage lasts from the first
  // `promoted` (promotion swapped into the picture) to the next `liveEnd` (live lane released): a
  // local brush draws the stroke on the canonical layer and stores the coverage, a retouch tool
  // stores its side in canonical space (both `LivePromotion.coverageStored`). When the cache
  // already has it, this takes about 0 and `storeWork` has no stroke rasterization and no passes.
  final afterUp = <String>[];
  double? promotedAt, liveEndAt;
  for (final e in vpn.debugSelEvents) {
    final ms = (e.$2.inMicroseconds + off - up) / 1000;
    if (ms < 0) continue;
    if (afterUp.length < 24) afterUp.add('${e.$1}@${ms.toStringAsFixed(1)}');
    final name = e.$1.split(' ').first;
    if (name == 'promoted') promotedAt ??= ms;
    if (name == 'liveEnd' && promotedAt != null) liveEndAt ??= ms;
  }
  final storeWork = promotedAt == null || liveEndAt == null
      ? null
      : workBetween(up + (promotedAt * 1000).round(), up + (liveEndAt * 1000).round());
  return {
    'shiftPx': [_r(shift.dx), _r(shift.dy)],
    // Time of down in Timeline microseconds; [s7ReadyStrokes] uses it to delimit the swaps after an
    // undo.
    'tDownUs': synth.down,
    'eventsAfterUp': afterUp,
    'storeMs': promotedAt == null || liveEndAt == null ? null : _r(liveEndAt - promotedAt),
    'storeWork': storeWork == null
        ? null
        : {for (final k in ['passes', 'passMP', 'strokeRasters', 'strokesDrawn', 'uploads']) k: storeWork[k]},
    'tool': tool.name, 'events': n, 'seconds': seconds, 'strokeCommitted': committed, 'armWaitMs': _s7ArmWaitMs,
    'waitReady': waitReady, 'readyWaitMs': readyWaitMs, 'tReadyUs': readyAtUs, 'liveReadyAtDown': readyAtDown,
    'busyAtDown': busyAtDown, 'activeTasksAtDown': tasksAtDown,
    'workBeforeDown': {for (final k in ['passes', 'passMP', 'strokeRasters', 'uploads']) k: before100[k]},
    'lastWorkBeforeDownMs': lastWork == null ? null : _r((synth.down - lastWork) / 1000),
    'sinceJobMs': sinceJob, 'eventsAroundDown': around,
    // Targets whose checkpoints are missing at down, as [missing, total]. None should be missing
    // when the session is ready.
    'unpinnedAtDown': unpinnedAtDown,
    // Underlays: extra wait after the session was ready (null when they were done within the two
    // frames of that wait), and whether they were prepared at down.
    'underlayWaitMs': underlayWaitMs, 'underlaysAtDown': underlaysAtDown,
    'cacheAtDown': cacheAtDown,
    // Down → first frame with feedback (real result or trace), latency of the feedback, and number
    // of trace frames.
    'downToFirstFeedbackMs': _firstFrameMs(fb, synth.down),
    'feedbackLatency_p50': _r(_pct(_hintLatency(synth.at, localX, fb), .5)),
    'feedbackLatency_p90': _r(_pct(_hintLatency(synth.at, localX, fb), .9)),
    'traceFrames': vpn.debugTraceFrames - trace0,
    // Frames after the first real result in which only the last part is a trace (not included in
    // traceFrames).
    'tailFrames': tail0 == null ? null : _tailFramesNow(vpn)! - tail0,
    'release': {for (final k in ['frames', 'maxFrame', 'maxTotal']) k: release[k]},
    'promotionMs': vpn.debugLastPromotionMs == null ? null : _r(vpn.debugLastPromotionMs!),
    // Checks of kept images for rasterization failure: number of waits at up and their
    // milliseconds, and marks queued without waiting when settling underlays while painting.
    'keptChecks': LiveSession.debugKeptChecks - checks0, 'keptCheckMs': _r(LiveSession.debugKeptCheckMs - checkMs0),
    'keptMarks': LiveSession.debugKeptMarks - marks0,
    'areaPx': '${area.width.round()}x${area.height.round()}',
    'dispatchLag_p50': _r(_pct(synth.lagMs, .5)), 'dispatchLag_p90': _r(_pct(synth.lagMs, .9)),
    // A hint that contains the point is on screen.
    'hintLatency_p50': _r(_pct(hint, .5)), 'hintLatency_p90': _r(_pct(hint, .9)),
    'hintLatency_max': hint.isEmpty ? null : _r(hint.reduce(math.max)), 'hintLatencyEvents': hint.length,
    // Next frame after the event, for the cursor ring.
    'latency_p50': _r(_pct(next, .5)), 'latency_p90': _r(_pct(next, .9)),
    // Down → first hint on screen (drag threshold, first rasterization).
    'downToFirstHintMs': firstHint == null ? null : _onScreenMs(synth.down, firstHint - 1),
    // The same, exactly: the frame that first draws a hint is rasterized. The value above takes the
    // first frame that starts building after it, which is one frame more, and stays for comparison
    // with older baselines. Also the latency of the first events.
    'downToFirstHintFrameMs': firstHintDone == null ? null : _r((firstHintDone - synth.down) / 1000),
    // Frames dropped (built but not rasterized) before the first hint, and how much later than
    // buildFinish the frame callback ran, in ms (see [_rasterDoneOfFrameAt]).
    'firstHintFramesDropped': hintFramesDropped,
    'firstHintFrameTailMs': firstHintTails.isEmpty ? null : _r(firstHintTails.first / 1000),
    'firstEventsHintLatency': [for (final v in hint.take(6)) _r(v)],
    'during': {
      for (final k in ['frames', 'build_p50', 'build_p90', 'raster_p50', 'raster_p90', 'total_p90', 'maxFrame', 'maxTotal', 'overBudget'])
        k: during[k],
    },
    'hiResTilesAtDown': hiAtDown.tiles.length, 'hiResCompleteAtDown': hiAtDown.complete,
    // Local brush: frames of the live session, and how many missed the frame that started them and
    // appeared one frame later.
    'liveFrames': vpn.debugLiveFrames - liveFrames0, 'liveLateFrames': vpn.debugLiveLateFrames - liveLate0,
    // Milliseconds each frame waited to prepare a block of committed coverage around the tip.
    'tipBlockMs': [for (final v in vpn.debugTipBlockMs.skip(tip0)) _r(v)],
    'upToFinalStateMs': _msFrom(up, shownFinal), 'upToFinalOnScreenMs': _onScreenMs(up, shownFinal),
    // Whether the picture shows the real result at up, and the number of traces then. For such
    // strokes: up → a session reopened by the same tool at the same place is ready for two frames
    // (null when that never happened or the stroke was not committed), and how often it stopped
    // being ready.
    'realAtUp': realAtUp, 'tracesAtUp': tracesAtUp,
    'upToNextReadyMs': !committed || nextReady?.stableAt == null ? null : _r((nextReady!.stableAt! - up) / 1000),
    'nextReadyFlips': nextReady?.flips,
    'upToPreviewMs': previewMs,
    if (tool == S7Tool.spotHeal) ...{
      'upToSearchDoneMs': _msFrom(up, resolvedAt),
      'upToPendingOnScreenMs': _onScreenMs(up, shownPending),
      // Time of up in Timeline microseconds; [s7SpotStroke] uses it to give search times relative
      // to up.
      'upUs': up,
    },
    'workUpToFinal': work,
    // For each session: updates, submitted passes and MP (including the assembly of the whole
    // image), number and MP of the assemblies, and the work while painting.
    'liveWork': {
      for (final e in vpn.debugLiveWork.entries)
        e.key: [e.value[0] - work0[e.key]![0], e.value[1] - work0[e.key]![1], _r((e.value[2] - work0[e.key]![2]) / 1e6)],
    },
    'assembles': LiveSession.debugAssembles - asm0,
    'assembleMP': _r((LiveSession.debugAssemblePixels - asmPx0) / 1e6),
    'workDuring': workBetween(synth.down, up),
    ..._realUpdateStats(recs),
    'maskSkips': vpn.debugMaskSkips - skips0,
    'maskShown': c.read(maskOverlayVisibleProvider),
    'perFrame': _frameWorkSummary(frameWork, synth.down, up),
    // Why the session was not ready at down; targets each session drew in full (effect, mask hint);
    // passes of both sides in the first frames and the UI thread time to submit them; changes of
    // the reason for not being ready after up, in ms; every batch of the viewport around down and
    // after up.
    'notReadyAtDown': whyAtDown,
    'fullTargets': [fullEff, fullMask],
    'firstFrames': [
      for (final f in frameWork.where((f) => f.t >= synth.down && (f.effect[0] > 0 || f.mask[0] > 0)).take(3))
        '@${_r((f.t - synth.down) / 1000)} e${f.effect[1]}p/${_r(f.effect[3] / 1000)}ms '
            'm${f.mask[1]}p/${_r(f.mask[3] / 1000)}ms',
    ],
    'notReadyTrail': [for (final (t, w) in nextReady?.trail ?? const <(int, String?)>[]) '$w@${_r((t - up) / 1000)}'],
    'vpAroundDown': _vpBatches(synth.down - 1500000, synth.down + 500000),
    'vpAfterUp': _vpBatches(up, nextReady?.stableAt ?? up + 1000000),
  };
}

/// Work of the live sessions in one frame, as the difference to the previous frame callback.
///
/// `effect` / `mask` are [updates, passes, pixels, microseconds on the UI thread to submit the
/// passes]. [pieces] is the number of blocks the effect session drew in this frame
/// (`LiveSession.debugLastRects`), or null without a new update.
class _FrameWork {
  final int t;
  final List<int> effect, mask;
  final int? pieces;
  const _FrameWork(this.t, this.effect, this.mask, this.pieces);
}

({List<int> effect, List<int> mask}) _liveWorkNow(ViewportRenderNotifier vpn) {
  List<int> of(String slot) => [...vpn.debugLiveWork[slot]!, _liveSlotUs[slot] ?? 0];
  return (effect: of('effect'), mask: of('mask'));
}

List<int> _minus(List<int> a, List<int> b) => [for (var i = 0; i < a.length; i++) a[i] - b[i]];

/// `FrameTiming` of the frame that contains the frame callback time [t], found like in
/// [_rasterDoneOfFrameAt], or null when it was not reported.
ui.FrameTiming? _frameTimingAt(int t) {
  ui.FrameTiming? best;
  var bestStart = -1 << 62;
  for (final f in _timings) {
    final b = f.timestampInMicroseconds(ui.FramePhase.buildStart) + _clockOffset;
    if (b <= t + 300 && b > bestStart) {
      best = f;
      bestStart = b;
    }
  }
  if (best == null) return null;
  final tail = t - (best.timestampInMicroseconds(ui.FramePhase.buildFinish) + _clockOffset);
  return tail > _frameTailMaxUs ? null : best;
}

/// Summarizes the frames between down and up: passes of both sessions (per update, MP, time on the
/// UI thread to submit them), patches of the effect per frame (targets touched by the dirty
/// rectangle), and raster times separately for frames with and without a mask update.
Map<String, Object?> _frameWorkSummary(List<_FrameWork> fw, int t0, int t1) {
  final frames = [for (final f in fw) if (f.t >= t0 && f.t <= t1) f];
  Map<String, Object?> side(List<int> Function(_FrameWork f) of) {
    final up = [for (final f in frames) if (of(f)[0] > 0) of(f)];
    final passes = [for (final w in up) w[1].toDouble()];
    final mp = [for (final w in up) w[2] / 1e6];
    final ms = [for (final w in up) w[3] / 1000];
    return {
      'frames': up.length,
      'passes_p50': _r(_pct(passes, .5)), 'passes_p90': _r(_pct(passes, .9)),
      'passes_max': passes.isEmpty ? null : _r(passes.reduce(math.max)),
      'mp_p50': _r(_pct(mp, .5)), 'submitMs_p50': _r(_pct(ms, .5)), 'submitMs_p90': _r(_pct(ms, .9)),
    };
  }

  final pieces = [for (final f in frames) if (f.pieces != null && f.effect[0] > 0) f.pieces!.toDouble()];
  final hist = <String, int>{};
  for (final p in pieces) {
    final k = p >= 4 ? '4+' : '${p.round()}';
    hist[k] = (hist[k] ?? 0) + 1;
  }
  List<double> raster(bool maskUpdated) => [
    for (final f in frames)
      if (f.effect[0] > 0 && (f.mask[0] > 0) == maskUpdated)
        if (_frameTimingAt(f.t) case final ft?) ft.rasterDuration.inMicroseconds / 1000,
  ];
  final rm = raster(true), re = raster(false);
  return {
    'effect': side((f) => f.effect),
    'mask': side((f) => f.mask),
    'pieces_p50': _r(_pct(pieces, .5)), 'pieces_max': pieces.isEmpty ? null : _r(pieces.reduce(math.max)),
    'piecesHist': hist,
    'rasterWithMask_p50': _r(_pct(rm, .5)), 'rasterWithMask_p90': _r(_pct(rm, .9)), 'framesWithMask': rm.length,
    'rasterEffectOnly_p50': _r(_pct(re, .5)), 'rasterEffectOnly_p90': _r(_pct(re, .9)), 'framesEffectOnly': re.length,
  };
}

// ---- Probe at up: whether every frame shows the stroke between up and the promotion ----

/// Runs only with `"s7Only": "rel"` (`"s7RelReps"` times). Reads the state and does not change the
/// app.
///
/// [where] is `1to1` (tiles) or `fit` (base only). With [secondAfterMs] a second stroke starts that
/// many milliseconds after up, while the first is still being promoted. `hiddenFramesOnScreen`, the
/// frames shown in the 500 ms after up without the stroke, must be 0. Such frames appear when the
/// live picture is removed before the promoted one replaces it.
///
/// Records the state at the end of each frame (persistent frame callback after build / paint) and
/// at every state change, with these codes:
/// - L: `liveBase` is not null (the live image, or the one kept after promotion; both contain the
///   stroke).
/// - B: the document of the base contains the stroke.
/// - T: `liveTiles` is not empty.
/// - A: `tiles` was replaced after down (promotion swapped in).
/// - S: `shownDoc` contains the stroke.
/// - M: `liveMask` is not null.
/// - t: there is a trace.
/// - `p<n>`: the feedback on screen (trace or real result) contains the first n points of the
///   stroke.
///
/// The picture shows the stroke with L or B in fit view, and with T, A or S at 1:1.
Future<Map<String, Object?>> s7ReleaseProbe(String where, bool mask, int rep, {int? secondAfterMs}) => scenario(
  's7_release_probe_${where}_${mask ? 'm' : 'e'}${secondAfterMs == null ? '' : '_2nd$secondAfterMs'}_$rep',
  () async {
    final maskBefore = c.read(maskOverlayVisibleProvider);
    c.read(maskOverlayVisibleProvider.notifier).set(mask);
    await frames(3);
    final arm = await _armTool(S7Tool.local);
    if (arm == null) return {'error': 'overlay not found'};
    final vpn = c.read(viewportRenderProvider.notifier);
    final readyWaitMs = await waitFor(() => vpn.debugLiveReady, timeoutMs: 30000);
    await frames(2);
    final area = arm.area, local = arm.local!;
    const n = 72; // 0.6 s
    Offset pos(int i) {
      final t = i / (n - 1);
      return Offset(
        area.left + area.width * (0.2 + 0.4 * t),
        area.center.dy + area.height * 0.2 * math.sin(2 * math.pi * t),
      );
    }

    final before = _localStrokes(c.read(documentProvider).doc, local);
    bool has(EditDocument? d) => d != null && _localStrokes(d, local) > before;
    final tilesAtDown = c.read(viewportRenderProvider).tiles;
    String code(ViewportRenderState s) =>
        '${s.liveBase != null ? 'L' : ''}${has(s.baseDoc) ? 'B' : ''}${s.liveTiles.isNotEmpty ? 'T' : ''}'
        '${identical(s.tiles, tilesAtDown) ? '' : 'A'}${has(s.shownDoc) ? 'S' : ''}'
        '${s.liveMask != null ? 'M' : ''}${s.liveTraces.isNotEmpty ? 't' : ''}p${vpn.debugFeedbackShownPoints}';
    final fit = where == 'fit';
    bool vis(String k) => fit ? (k.contains('L') || k.contains('B')) : (k.contains('T') || k.contains('A') || k.contains('S'));
    final states = <(int, String)>[];
    final sub = c.listen(viewportRenderProvider, (_, s) {
      final k = code(s);
      if (states.isEmpty || states.last.$2 != k) states.add((_now(), k));
    });
    final recs = <(int, String)>[];
    _installFrameHook();
    _frameHook = (t) => recs.add((t, code(c.read(viewportRenderProvider))));
    final clockOff = _now() - monotonicNow().inMicroseconds;
    final m0 = monotonicNow();
    final readyAtDown = vpn.debugLiveReady;
    final hiAtDown = tileState(c);
    vpn.debugLastPromotionMs = null;
    final synth = await _synthStroke(pos, n);
    final up = synth.up;
    int? secondDown;
    if (secondAfterMs != null) {
      if (secondAfterMs > 0) await sleep(secondAfterMs);
      final s2 = await _synthStroke((i) => pos(i * 2) + const Offset(0, 36), 24, pointer: 8);
      secondDown = s2.down;
    }
    // Do not request frames; look only at those of the app.
    await sleep(600);
    _frameHook = null;
    sub.close();
    final promotionMs = vpn.debugLastPromotionMs;
    await sleep(1500); // FrameTimings arrive in batches.
    String rel(int t) => ((t - up) / 1000).toStringAsFixed(1);
    final events = [
      for (final e in vpn.debugSelEvents)
        if (e.$2 >= m0 && e.$1.length < 12) '${e.$1}@${rel(e.$2.inMicroseconds + clockOff)}',
    ];
    final frameLog = <String>[];
    var hidden = 0, hiddenShown = 0;
    int? hiddenFrom, hiddenTo;
    var lastVisBeforeUp = false;
    for (final r in recs) {
      if (r.$1 < up) {
        lastVisBeforeUp = vis(r.$2);
        if (r.$1 < up - 40000) continue;
      }
      final done = _rasterDoneOfFrameAt(r.$1);
      frameLog.add('${rel(r.$1)}${done == null ? 'x' : '>${rel(done)}'}:${r.$2.isEmpty ? '-' : r.$2}');
      if (r.$1 < up || r.$1 > up + 500000) continue;
      if (!vis(r.$2)) {
        hidden++;
        if (done != null) {
          hiddenShown++;
          hiddenFrom ??= done;
        }
      } else if (hiddenFrom != null && hiddenTo == null && done != null) {
        hiddenTo = done;
      }
    }
    // Second stroke: milliseconds from its down to the first frame that shows its points (trace or
    // real result), or shows them without a trace (real result).
    double? secondFirst({required bool real}) {
      if (secondDown == null) return null;
      for (final r in recs) {
        if (r.$1 < secondDown) continue;
        final m = RegExp(r'p(\d+)$').firstMatch(r.$2);
        if (m == null || int.parse(m.group(1)!) <= 0 || (real && r.$2.contains('t'))) continue;
        final done = _rasterDoneOfFrameAt(r.$1);
        if (done != null) return _r((done - secondDown) / 1000);
      }
      return null;
    }

    _disarmTool(arm.toolBefore);
    c.read(maskOverlayVisibleProvider.notifier).set(maskBefore);
    return {
      'where': where, 'mask': mask, 'rep': rep, 'secondAfterMs': secondAfterMs,
      'secondDownAfterUpMs': secondDown == null ? null : _r((secondDown - up) / 1000),
      'secondFirstFeedbackMs': secondFirst(real: false), 'secondFirstRealMs': secondFirst(real: true),
      'readyWaitMs': readyWaitMs, 'liveReadyAtDown': readyAtDown,
      'hiResTilesAtDown': hiAtDown.tiles.length, 'hiResCompleteAtDown': hiAtDown.complete,
      'strokeCommitted': has(c.read(documentProvider).doc),
      'promotionMs': promotionMs == null ? null : _r(promotionMs),
      'visibleBeforeUp': lastVisBeforeUp,
      // Frames built without the stroke in the 500 ms after up, how many of them were rasterized
      // (on screen), and how long this lasted on screen.
      'hiddenFrames': hidden, 'hiddenFramesOnScreen': hiddenShown,
      'hiddenOnScreenMs': hiddenFrom == null || hiddenTo == null ? null : _r((hiddenTo - hiddenFrom) / 1000),
      'selEvents': events,
      // State changes (ms relative to up: code), and frames (time of the frame callback > time when
      // the frame was rasterized: code; x = not rasterized).
      'states': [for (final s in states) if (s.$1 >= up - 40000) '${rel(s.$1)}:${s.$2.isEmpty ? '-' : s.$2}'],
      'framesAroundUp': frameLog.take(60).toList(),
    };
  },
);

/// Taps three times in a row with the local brush at 1:1, after waiting for a ready session. Each
/// tap lasts about 60 ms, moves less than 3 px, and the next follows [gapMs] after up.
///
/// Records for each tap the milliseconds from down to the first frame that shows its points, and
/// whether that frame is a trace (null when it does not appear before the next down). Runs at the
/// end of `"s7Only": "rel"`, for the record only.
Future<Map<String, Object?>> s7TripleTap(int rep, {int gapMs = 60}) => scenario('s7_triple_tap_$rep', () async {
  await frames(3);
  final arm = await _armTool(S7Tool.local);
  if (arm == null) return {'error': 'overlay not found'};
  final vpn = c.read(viewportRenderProvider.notifier);
  final readyWaitMs = await waitFor(() => vpn.debugLiveReady, timeoutMs: 30000);
  await frames(2);
  final readyAtDown = vpn.debugLiveReady;
  final area = arm.area;
  final before = _localStrokes(c.read(documentProvider).doc, arm.local!);
  final recs = <(int, int, bool)>[];
  _installFrameHook();
  _frameHook = (t) => recs.add((t, vpn.debugFeedbackShownPoints, c.read(viewportRenderProvider).liveTraces.isNotEmpty));
  final downs = <int>[];
  for (var k = 0; k < 3; k++) {
    final p = Offset(area.left + area.width * (0.3 + 0.15 * k), area.center.dy + area.height * (0.1 * rep - 0.05));
    downs.add((await _synthStroke((i) => p + Offset(0.4 * i, 0), 8, pointer: 50 + k)).down);
    if (k < 2) await sleep(gapMs);
  }
  await sleep(600);
  _frameHook = null;
  await sleep(1500); // FrameTimings arrive in batches.
  final first = <double?>[], trace = <bool?>[];
  for (var k = 0; k < 3; k++) {
    final from = downs[k], to = k < 2 ? downs[k + 1] : null;
    (double, bool)? hit;
    for (final r in recs) {
      if (r.$1 < from || (to != null && r.$1 >= to) || r.$2 <= 0) continue;
      final done = _rasterDoneOfFrameAt(r.$1);
      if (done == null) continue;
      hit = (_r((done - from) / 1000), r.$3);
      break;
    }
    first.add(hit?.$1);
    trace.add(hit?.$2);
  }
  _disarmTool(arm.toolBefore);
  return {
    'rep': rep, 'gapMs': gapMs, 'readyWaitMs': readyWaitMs, 'liveReadyAtDown': readyAtDown,
    'strokesCommitted': _localStrokes(c.read(documentProvider).doc, arm.local!) - before,
    'tapFirstFeedbackMs': first, 'tapFirstIsTrace': trace,
  };
});

/// Measures how long the next session takes to be ready after all visible mask tiles change, at 1:1
/// with the mask hint on.
///
/// Paints one ready stroke with the local brush. Then, [count] times: waits for a ready session,
/// inverts the local adjustment and gives its first brush component a new opacity, so that every
/// visible mask tile gets a key that is not cached, records the time until the next session is
/// ready (by the same criterion as undo → next stroke ready), and paints that stroke, which is
/// undone afterwards. Runs only with `"s7Only": "m3inv"`.
Future<Map<String, Object?>> s7InvertThenReady({int count = 6}) => scenario('s7_invert_then_ready', () async {
  final maskBefore = c.read(maskOverlayVisibleProvider);
  c.read(maskOverlayVisibleProvider.notifier).set(true);
  await frames(3);
  final arm = await _armTool(S7Tool.local);
  if (arm == null) return {'error': 'overlay not found'};
  final local = arm.local!;
  final vpn = c.read(viewportRenderProvider.notifier);
  final docs = c.read(documentProvider.notifier);
  final editToReady = <int?>[], first = <double?>[], readyAtDown = <bool?>[];
  try {
    var row = await _strokeOnce(S7Tool.local, arm, seconds: 1, span: 0.5, waitReady: true, sample: false, pointer: 110);
    if (row['strokeCommitted'] == true) await _undoStroke(S7Tool.local, local);
    for (var k = 1; k <= count; k++) {
      await waitFor(() => vpn.debugLiveReady, timeoutMs: 30000);
      await frames(2);
      await sleep(500);
      final tEdit = _now();
      docs.apply((d) => d.updateLocal(local, (l) {
        final i = l.components.indexWhere((x) => x is BrushComponent);
        return l.copyWith(
          invert: !l.invert,
          components: [
            for (final (j, x) in l.components.indexed)
              j == i ? (x as BrushComponent).copyWith(opacity: 1 - 0.02 * k) : x,
          ],
        );
      }));
      row = await _strokeOnce(
          S7Tool.local, arm, seconds: 1, span: 0.5, waitReady: true, sample: false, pointer: 110 + k, shift: _readyShift(k));
      final tr = row['tReadyUs'] as int?;
      editToReady.add(tr == null ? null : ((tr - tEdit) / 1000).round());
      first.add((row['downToFirstHintFrameMs'] as num?)?.toDouble());
      readyAtDown.add(row['liveReadyAtDown'] as bool?);
      if (row['strokeCommitted'] == true) await _undoStroke(S7Tool.local, local);
    }
  } finally {
    _disarmTool(arm.toolBefore);
    c.read(maskOverlayVisibleProvider.notifier).set(maskBefore);
  }
  return {'count': count, 'editToReadyMs': editToReady, 'downToFirstHintFrameMs': first, 'liveReadyAtDown': readyAtDown};
});

// ---- Next stroke after a size change (`"s7Only"`: `resize`) ----

double _toolRadius(S7Tool tool) => _paintsLocal(tool)
    ? c.read(brushSettingsProvider).radius
    : c.read(retouchToolProvider).brushes[_kindOf(tool)]!.radius;

void _setToolRadius(S7Tool tool, double radius) {
  if (_paintsLocal(tool)) {
    c.read(brushSettingsProvider.notifier).setRadius(radius);
  } else {
    final kind = _kindOf(tool);
    c.read(retouchToolProvider.notifier).setBrush(kind, c.read(retouchToolProvider).brushes[kind]!.copyWith(radius: radius));
  }
}

/// Paints [count] strokes each without and with a size step (×1.2 / ÷1.2, then two frames) before
/// down, alternating, with [tool] in hand and ready.
///
/// Each stroke is undone, the size is restored, and the next one waits until ready. Records whether
/// the session still counts as ready at down, the time from down to the first feedback, and the
/// trace frames. An uncounted stroke at the start sets the source offset for clone and heal.
Future<Map<String, Object?>> s7ResizeThenStroke(S7Tool tool, String view, {int count = 5}) =>
    scenario('s7_resize_${tool.name}_$view', () async {
      _retouchNeverReady = false;
      final maskBefore = c.read(maskOverlayVisibleProvider);
      c.read(maskOverlayVisibleProvider.notifier).set(true);
      await frames(3);
      final arm = await _armTool(tool);
      if (arm == null) return {'error': 'overlay not found'};
      final vpn = c.read(viewportRenderProvider.notifier);
      final base = _toolRadius(tool);
      final rows = {'same': <Map<String, Object?>>[], 'resized': <Map<String, Object?>>[]};
      final undone = <bool>[], localsAfterUndo = <int>{};
      try {
        Future<Map<String, Object?>> stroke(int k, {bool resize = false}) async {
          await waitFor(() => vpn.debugLiveReady, timeoutMs: 30000);
          final row = await _strokeOnce(
            tool,
            arm,
            seconds: 0.5,
            span: 0.4,
            waitReady: true,
            sample: k == 0,
            pointer: 130 + k,
            shift: _readyShift(k),
            afterReady: resize
                ? () async {
                    _setToolRadius(tool, k.isOdd ? base * 1.2 : base / 1.2);
                    await frames(2);
                  }
                : null,
          );
          undone.add(row['strokeCommitted'] == true && await _undoStroke(tool, arm.local));
          localsAfterUndo.add(c.read(documentProvider).doc!.locals.length);
          _setToolRadius(tool, base);
          await frames(2);
          return row;
        }

        await stroke(0);
        for (var k = 1; k <= 2 * count; k++) {
          final resize = (k - 1) % 4 == 1 || (k - 1) % 4 == 2;
          rows[resize ? 'resized' : 'same']!.add(await stroke(k, resize: resize));
        }
      } finally {
        _setToolRadius(tool, base);
        _disarmTool(arm.toolBefore);
        if (tool == S7Tool.dodge) _placed = null;
        c.read(maskOverlayVisibleProvider.notifier).set(maskBefore);
      }
      return {
        'tool': tool.name, 'view': view, 'count': count, 'radius': base,
        'undone': undone.every((v) => v), 'localsAfterUndo': localsAfterUndo.toList(),
        for (final e in rows.entries)
          e.key: {
            for (final (name, key) in const [
              ('liveReadyAtDown', 'liveReadyAtDown'),
              ('notReadyAtDown', 'notReadyAtDown'),
              ('firstFeedbackMs', 'downToFirstFeedbackMs'),
              ('firstHintFrameMs', 'downToFirstHintFrameMs'),
              ('traceFrames', 'traceFrames'),
              ('readyWaitMs', 'readyWaitMs'),
              ('underlayWaitMs', 'underlayWaitMs'),
              ('underlaysAtDown', 'underlaysAtDown'),
              ('firstFrames', 'firstFrames'),
            ])
              name: [for (final r in e.value) r[key]],
            'maxFrame': [for (final r in e.value) (r['during'] as Map)['maxFrame']],
          },
      };
    });

/// Changes the size continuously once [tool] is ready: [steps] steps of ×1.2, one every 33 ms,
/// turning back at the limit, [reps] times.
///
/// Records the frames (the longer of build and raster; `maxTotal` is from vsync to the end of
/// rasterization), how often the session reopened, and how long it takes to be ready again after
/// the last step.
Future<Map<String, Object?>> s7ResizeContinuous(S7Tool tool, String view, {int steps = 25, int reps = 3}) =>
    scenario('s7_resize_run_${tool.name}_$view', () async {
      _retouchNeverReady = false;
      final arm = await _armTool(tool);
      if (arm == null) return {'error': 'overlay not found'};
      final vpn = c.read(viewportRenderProvider.notifier);
      final base = _toolRadius(tool);
      const maxRadius = kRetouchRadiusMax;
      final out = <Map<String, Object?>>[];
      try {
        for (var rep = 0; rep < reps; rep++) {
          _setToolRadius(tool, base);
          await frames(2);
          final ready = await waitFor(() => vpn.debugLiveReady, timeoutMs: 30000) != null;
          await sleep(500);
          var r = base, up = true;
          final t0 = _now();
          for (var i = 0; i < steps; i++) {
            if (up && r * 1.2 > maxRadius) up = false;
            r = up ? r * 1.2 : r / 1.2;
            _setToolRadius(tool, r);
            final left = t0 + (i + 1) * 33000 - _now();
            if (left > 0) await Future<void>.delayed(Duration(microseconds: left));
          }
          final t1 = _now();
          final again = await waitFor(() => vpn.debugLiveReady, timeoutMs: 30000) != null;
          final tReady = _now();
          await sleep(800);
          double maxOf(ui.FrameTiming f) => math.max(f.buildDuration.inMicroseconds, f.rasterDuration.inMicroseconds) / 1000;
          bool within(ui.FrameTiming f, int a, int b) {
            final v = f.timestampInMicroseconds(ui.FramePhase.vsyncStart) + _clockOffset;
            return v >= a && v <= b;
          }

          final during = [for (final f in _timings) if (within(f, t0, t1)) maxOf(f)];
          final fs = frameStats(t0, t1), after = frameStats(t1, tReady + 100000);
          final off = _now() - monotonicNow().inMicroseconds;
          out.add({
            'readyBefore': ready, 'ms': _r((t1 - t0) / 1000), 'lastRadius': _r3(r),
            'frames': during.length, 'p90': _r(_pct(during, .9)), 'maxFrame': fs['maxFrame'], 'maxTotal': fs['maxTotal'],
            'over33': during.where((v) => v > 33).length, 'longFrames': fs['longFrames'],
            'opens': vpn.debugSelEvents.where((e) {
              final at = e.$2.inMicroseconds + off;
              return e.$1 == 'open' && at >= t0 && at <= tReady;
            }).length,
            'toReadyMs': again ? _r((tReady - t1) / 1000) : null,
            'afterMaxFrame': after['maxFrame'], 'afterMaxTotal': after['maxTotal'],
          });
        }
      } finally {
        _setToolRadius(tool, base);
        _disarmTool(arm.toolBefore);
      }
      return {'tool': tool.name, 'view': view, 'steps': steps, 'reps': out};
    });

/// Size change group: the next stroke with local brush, clone, heal, and dodge without a selected
/// item; continuous changes with heal, and with clone for comparison, which does not reopen its
/// session.
///
/// An earlier stroke has set the source offset of heal and clone.
Future<void> _resizeGroup(String view, Future<void> Function(Future<Map<String, Object?>> Function() s) run) async {
  final only = (_cfg['s7ResizeTools'] as String?)?.split(',');
  bool wanted(S7Tool t) => only == null || only.contains(t.name);
  for (final tool in const [S7Tool.local, S7Tool.clone, S7Tool.heal, S7Tool.dodge].where(wanted)) {
    await run(() => s7ResizeThenStroke(tool, view));
    await sleep(800);
  }
  for (final tool in const [S7Tool.heal, S7Tool.clone].where(wanted)) {
    await run(() => s7ResizeContinuous(tool, view));
    await sleep(800);
  }
}

// ---- Very long strokes (`"s7Only"`: `long`) ----

/// `"s7LongBox": 110`: edge of the area to scribble in, in logical pixels (300 by default; the wide
/// stroke ignores it). With the same number of points, a smaller area or a larger brush
/// (`"brushRadius"`) leaves more of the stroke below the tip.
final double _s7LongBox = ((_cfg['s7LongBox'] as num?) ?? 300).toDouble();

/// Returns [n] points that scribble in [box]: each pass has [sweep] events, slow at the ends and
/// fast in the middle, and moves down by [gap] (or slightly less to fit). At the bottom a straight
/// line returns to the top without lifting. Starts at the edge of a middle row.
List<Offset> _scrubPath(Rect box, int n, {required double gap, required int sweep}) {
  final rows = math.max(2, (box.height / gap).ceil()), down = rows * sweep;
  Offset at(double row) =>
      Offset(box.left + box.width * (1 - math.cos(math.pi * row)) / 2, box.top + box.height * row / rows);
  final bottom = at(rows.toDouble()), start = rows ~/ 2 * sweep;
  return [
    for (var i = 0; i < n; i++)
      switch ((start + i) % (down + sweep)) {
        final k when k <= down => at(k / sweep),
        final k => Offset.lerp(bottom, box.topLeft, (k - down) / sweep)!,
      },
  ];
}

/// Summarizes the frames that start in [t0, t1): frame time (the longer of build and raster),
/// frames over budget, and p90 of build and raster.
///
/// [passes] has the time of each frame callback and how many intermediate stroke passes were added
/// since the previous frame; the result has their total and the number per frame.
Map<String, Object?> _longSegment(int t0, int t1, List<(int, int)> passes) {
  final fs = [
    for (final f in _timings)
      if (f.timestampInMicroseconds(ui.FramePhase.vsyncStart) + _clockOffset case final v when v >= t0 && v < t1) f,
  ];
  final build = [for (final f in fs) f.buildDuration.inMicroseconds / 1000];
  final raster = [for (final f in fs) f.rasterDuration.inMicroseconds / 1000];
  final frame = [for (var i = 0; i < fs.length; i++) math.max(build[i], raster[i])];
  final perFrame = [for (final (t, k) in passes) if (t >= t0 && t < t1) k.toDouble()];
  return {
    'ms': _r((t1 - t0) / 1000), 'frames': fs.length,
    'p50': _r(_pct(frame, .5)), 'p90': _r(_pct(frame, .9)), 'max': frame.isEmpty ? null : _r(frame.reduce(math.max)),
    'over': frame.where((v) => v > 1000 / _refreshRate).length, 'over16_7': frame.where((v) => v > 16.7).length,
    'build_p90': _r(_pct(build, .9)), 'raster_p90': _r(_pct(raster, .9)),
    'passes': perFrame.fold(0.0, (a, b) => a + b).round(),
    'passesPerFrame_p50': _r(_pct(perFrame, .5)),
    'passesPerFrame_max': perFrame.isEmpty ? null : perFrame.reduce(math.max).round(),
  };
}

/// Paints [count] strokes of [points] points each (120 Hz, never lifting) once [tool] is ready,
/// undoing each and waiting until ready again.
///
/// Scribbles in an area of 300 × 300 logical pixels ([_s7LongBox]) in the center of the picture, or
/// with [wide] 900 × 600 at twice the speed, limited to the picture; passes are one brush radius
/// apart. Reports every 200 points ([_longSegment]), and the last 200 as `last200`. There is no
/// latency, because x is not monotonic.
Future<Map<String, Object?>> s7LongStroke(
  S7Tool tool,
  String view, {
  required int points,
  int count = 1,
  bool mask = true,
  bool wide = false,
  String suffix = '',
}) => scenario('s7_long_${tool.name}_${view}_$points${wide ? '_wide' : ''}${mask ? '' : '_nomask'}$suffix', () async {
  _retouchNeverReady = false;
  final maskBefore = c.read(maskOverlayVisibleProvider);
  c.read(maskOverlayVisibleProvider.notifier).set(mask);
  await frames(3);
  _Armed? arm;
  try {
    arm = await _armTool(tool);
    if (arm == null) return {'error': 'overlay not found'};
    final local = arm.local, area = arm.area;
    final vpn = c.read(viewportRenderProvider.notifier);
    // An uncounted stroke at the start sets the source offset of clone.
    if (!_paintsLocal(tool)) {
      final row = await _strokeOnce(tool, arm, seconds: 0.5, span: 0.4, waitReady: false, pointer: 160);
      if (row['strokeCommitted'] == true) await _undoStroke(tool, local);
    }
    final radius = _toolRadius(tool) * arm.paint.size.width;
    final box = Rect.fromCenter(
      center: area.center,
      width: math.min(wide ? 900 : _s7LongBox, area.width),
      height: math.min(wide ? 600 : _s7LongBox, area.height),
    );
    // About 1500 logical pixels per second, 3000 for the wide stroke.
    final sweep = math.max(8, (box.width / (wide ? 25 : 12.5)).round());
    List<int> lengths(EditDocument d) => [
      if (_paintsLocal(tool))
        for (final b in d.localById(local!)!.components.whereType<BrushComponent>())
          for (final s in b.strokes) s.points.length
      else
        for (final s in d.retouchStrokes) s.stroke.points.length,
    ];
    final strokes = <Map<String, Object?>>[];
    for (var k = 0; k < count; k++) {
      final path = _scrubPath(box.shift(_readyShift(k)), points, gap: radius, sweep: sweep);
      for (var i = 0; i < 40; i++) {
        if (await waitFor(() => vpn.debugLiveReady, timeoutMs: 30000) == null) break;
        await frames(2);
        if (vpn.debugLiveReady) break;
      }
      final before = _strokesOf(tool, c.read(documentProvider).doc, local);
      bool has(EditDocument d) => _strokesOf(tool, d, local) > before;
      final ready = vpn.debugLiveReady, why = _notReadyWhy(vpn);
      final live0 = vpn.debugLiveFrames, late0 = vpn.debugLiveLateFrames, trace0 = vpn.debugTraceFrames;
      final tail0 = _tailFramesNow(vpn);
      final passes = <(int, int)>[];
      // ignore: invalid_use_of_visible_for_testing_member
      var total = StrokeRasterizer.debugTotalIntermediatePasses;
      _installFrameHook();
      _frameHook = (t) {
        // ignore: invalid_use_of_visible_for_testing_member
        final now = StrokeRasterizer.debugTotalIntermediatePasses;
        passes.add((t, now - total));
        total = now;
      };
      final synth = await _synthStroke((i) => path[i], points, pointer: 161 + k);
      final live = vpn.debugLiveFrames - live0, late = vpn.debugLiveLateFrames - late0;
      final trace = vpn.debugTraceFrames - trace0, tail = tail0 == null ? null : _tailFramesNow(vpn)! - tail0;
      await frames(2);
      _frameHook = null;
      final doc = c.read(documentProvider).doc!;
      final committed = has(doc);
      final shown = committed ? await _whenShown(has) : 0;
      await sleep(1300);
      int from(int i) => i >= points ? synth.up : synth.at[i];
      strokes.add({
        'strokeCommitted': committed,
        // Points of the committed stroke (the longest in the document). Fewer than the events when
        // some points have no preimage.
        'pointsCommitted': committed ? lengths(doc).reduce(math.max) : null,
        'liveReadyAtDown': ready, 'notReadyAtDown': why,
        'liveFrames': live, 'liveLateFrames': late, 'traceFrames': trace, 'tailFrames': tail,
        'seconds': _r((synth.up - synth.down) / 1e6),
        'dispatchLag_p90': _r(_pct(synth.lagMs, .9)), 'dispatchLag_max': _r(synth.lagMs.reduce(math.max)),
        'segments': [for (var i = 0; i < points; i += 200) _longSegment(from(i), from(i + 200), passes)],
        'last200': _longSegment(from(math.max(0, points - 200)), synth.up, passes),
        'upToFinalOnScreenMs': _onScreenMs(synth.up, shown),
        'undone': committed && await _undoStroke(tool, local),
      });
    }
    return {
      'tool': tool.name, 'view': view, 'points': points, 'mask': mask, 'budgetMs': _r(1000 / _refreshRate),
      'boxPx': '${box.width.round()}x${box.height.round()}', 'radiusPx': _r(radius), 'sweepEvents': sweep,
      'strokes': strokes,
    };
  } finally {
    _frameHook = null;
    if (arm != null) _disarmTool(arm.toolBefore);
    c.read(maskOverlayVisibleProvider.notifier).set(maskBefore);
  }
});

/// Group of very long strokes: two each of 500 and 2000 points with the mask hint on.
///
/// With N = 0 also: two of 2000 points without the mask hint, at 1:1 one of 5000 points and one
/// clone stroke of 2000, and in fit view one wide stroke of 2000.
Future<void> _longGroup(
  String label,
  String view,
  Future<void> Function(Future<Map<String, Object?>> Function() s) run,
) async {
  final fit = view == 'fit';
  for (final s in [
    () => s7LongStroke(S7Tool.local, view, points: 500, count: 2),
    () => s7LongStroke(S7Tool.local, view, points: 2000, count: 2),
    if (label == '0') ...[
      () => s7LongStroke(S7Tool.local, view, points: 2000, count: 2, mask: false),
      if (fit) () => s7LongStroke(S7Tool.local, view, points: 2000, wide: true),
      if (!fit) () => s7LongStroke(S7Tool.local, view, points: 5000),
      if (!fit) () => s7LongStroke(S7Tool.clone, view, points: 2000),
    ],
  ]) {
    await run(s);
    await sleep(800);
  }
}

// ---- Cost per frame in fit view, by part ----

/// Paints a ready stroke in fit view with one part switched by [variant] (only when `fitb` is
/// named), and the mask hint on or off by [mask].
///
/// - `n`: as usual.
/// - `na`: whole-layer targets are neither assembled nor shown (`LiveSession.debugNoAssemble`; the
///   picture is wrong).
/// - `lf`: the base is drawn with `FilterQuality.low`, without mipmaps, so the picture differs.
/// - `nx`: the mask hint updates every frame instead of every other one
///   (`ViewportRenderNotifier.maskEveryOtherFrame` = false).
Future<Map<String, Object?>> s7FitVariant(bool mask, String variant) async {
  final maskBefore = c.read(maskOverlayVisibleProvider);
  c.read(maskOverlayVisibleProvider.notifier).set(mask);
  LiveSession.debugNoAssemble = variant == 'na';
  ViewportBaseLayer.debugFilterQuality = variant == 'lf' ? FilterQuality.low : null;
  ViewportRenderNotifier.maskEveryOtherFrame = variant != 'nx';
  await frames(3);
  try {
    return await s7Stroke(S7Tool.local, seconds: 2, span: 0.7, waitReady: true, suffix: '_fitb_${mask ? 'm' : 'e'}_$variant');
  } finally {
    LiveSession.debugNoAssemble = false;
    ViewportBaseLayer.debugFilterQuality = null;
    ViewportRenderNotifier.maskEveryOtherFrame = true;
    c.read(maskOverlayVisibleProvider.notifier).set(maskBefore);
    await frames(3);
  }
}

/// Median time of one GPU pass in ms. Draws it [reps] times and reads back a pixel after each,
/// because on Impeller `toImage` returns on submission.
Future<double> _gpuMs(int reps, ui.Image? Function() make) async {
  final ts = <double>[];
  for (var i = 0; i < reps; i++) {
    final sw = Stopwatch()..start();
    final img = make();
    if (img == null) return -1;
    final rec = ui.PictureRecorder();
    ui.Canvas(rec).drawImageRect(img, const Rect.fromLTWH(0, 0, 1, 1), const Rect.fromLTWH(0, 0, 1, 1), Paint());
    final pic = rec.endRecording();
    final one = pic.toImageSync(1, 1);
    await one.toByteData();
    ts.add(sw.elapsedMicroseconds / 1000);
    one.dispose();
    pic.dispose();
    img.dispose();
    await frames(1);
  }
  ts.sort();
  return _r(ts[ts.length ~/ 2]);
}

/// Measures GPU time in fit view for one assembly of the base image ([w]×[h], copied byte for byte
/// like `LiveSession._merge`), and for drawing a new copy reduced with medium (which generates
/// mipmaps) or low quality.
///
/// The round trip of a 1×1 pass + readback is subtracted from each.
Future<Map<String, Object?>> s7FitProbes() => scenario('s7_fit_gpu_probes', () async {
  final base = c.read(viewportRenderProvider).base;
  if (base == null) return {'error': 'no base'};
  final w = base.width, h = base.height;
  final vr = _viewerGlobalRect();
  if (vr == null) return {'error': 'no viewer'};
  final dpr = ui.PlatformDispatcher.instance.views.first.devicePixelRatio;
  final fit = math.min(vr.width * dpr / w, vr.height * dpr / h);
  final sw = (w * fit).round(), sh = (h * fit).round();
  final copy = Paint()
    ..blendMode = BlendMode.src
    ..filterQuality = FilterQuality.none;
  ui.Image draw(int ow, int oh, void Function(Canvas c) f) {
    final rec = ui.PictureRecorder();
    f(Canvas(rec));
    final pic = rec.endRecording();
    final img = pic.toImageSync(ow, oh);
    pic.dispose();
    return img;
  }

  ui.Image assemble() => draw(w, h, (cv) => cv.drawImage(base, Offset.zero, copy));
  ui.Image shownWith(FilterQuality q, {required bool fresh}) {
    final src = fresh ? assemble() : base;
    final img = draw(sw, sh, (cv) {
      cv.drawImageRect(src, Rect.fromLTWH(0, 0, w.toDouble(), h.toDouble()),
          Rect.fromLTWH(0, 0, sw.toDouble(), sh.toDouble()), Paint()..filterQuality = q);
    });
    if (fresh) src.dispose();
    return img;
  }

  const reps = 15;
  final rt = await _gpuMs(reps, () => draw(1, 1, (cv) => cv.drawRect(const Rect.fromLTWH(0, 0, 1, 1), Paint())));
  final asm = await _gpuMs(reps, assemble);
  final medFresh = await _gpuMs(reps, () => shownWith(FilterQuality.medium, fresh: true));
  final lowFresh = await _gpuMs(reps, () => shownWith(FilterQuality.low, fresh: true));
  final medSame = await _gpuMs(reps, () => shownWith(FilterQuality.medium, fresh: false));
  final lowSame = await _gpuMs(reps, () => shownWith(FilterQuality.low, fresh: false));
  return {
    'layer': '${w}x$h', 'screen': '${sw}x$sh', 'roundTripMs': rt,
    'assembleMs': asm, 'freshMediumMs': medFresh, 'freshLowMs': lowFresh, 'sameMediumMs': medSame, 'sameLowMs': lowSame,
  };
});

/// Measures on Windows in fit view how long preparing the coverage of the whole layer occupies the
/// raster thread after a tool is selected, and in how many parts it is submitted.
///
/// Clears the cached coverage first. Every 4 ms it sends a 1×1 readback (`toImageSync` +
/// `toByteData`) to the raster thread; its wait is the work queued at that moment.
Future<Map<String, Object?>> s7FitPrepOccupancy() => scenario('s7_fit_prep_occupancy', () async {
  final cache = c.read(renderCacheProvider);
  cache.clearKind(CacheKind.coverage);
  await sleep(1500);
  final vpn = c.read(viewportRenderProvider.notifier);
  final pings = <(int, double)>[];
  var stop = false;
  Future<void> pinger() async {
    while (!stop) {
      final t = _now();
      final rec = ui.PictureRecorder();
      ui.Canvas(rec).drawRect(const Rect.fromLTWH(0, 0, 1, 1), Paint());
      final pic = rec.endRecording();
      final img = pic.toImageSync(1, 1);
      await img.toByteData();
      pings.add((t, (_now() - t) / 1000));
      img.dispose();
      pic.dispose();
      await sleep(4);
    }
  }

  final ping = pinger();
  await sleep(300);
  final armAt = monotonicNow();
  final t0 = _now();
  final arm = await _armTool(S7Tool.local);
  if (arm == null) {
    stop = true;
    await ping;
    return {'error': 'overlay not found'};
  }
  await waitFor(() => vpn.debugSelEvents.any((e) => e.$2 >= armAt && e.$1 == 'done'), timeoutMs: 30000);
  final tDone = _now();
  await sleep(400);
  stop = true;
  await ping;
  final t1 = _now();
  _disarmTool(arm.toolBefore);
  final mine = [for (final p in pings) if (p.$1 >= t0) p];
  final busy = mine.where((p) => p.$2 > 8).fold<double>(0, (a, p) => a + p.$2);
  var rasters = 0, strokes = 0, hostUs = 0;
  final sizes = <String>[];
  for (final e in _passes) {
    if (e.$2 < t0 || e.$2 > t1 || !e.$1.startsWith('strokes')) continue;
    final n = [for (final m in RegExp(r'\d+').allMatches(e.$1)) int.parse(m.group(0)!)];
    if (n.isEmpty || n[0] == 0) continue;
    rasters++;
    strokes += n[0];
    hostUs += e.$3 - e.$2;
    if (sizes.length < 12) sizes.add('${n[0]}s ${(e.$4 * e.$5 / 1e6).toStringAsFixed(1)}MP ${((e.$2 - t0) / 1000).round()}..${((e.$3 - t0) / 1000).round()}');
  }
  final ev = [for (final e in vpn.debugSelEvents) if (e.$2 >= armAt) '${e.$1}@${(e.$2 - armAt).inMilliseconds}'];
  return {
    'armToDoneMs': _r((tDone - t0) / 1000), 'selEvents': ev,
    'strokeRasters': rasters, 'strokesDrawn': strokes, 'rasterHostMs': _r(hostUs / 1000), 'rasterFirst': sizes,
    'pings': mine.length, 'pingMaxMs': mine.isEmpty ? null : _r(mine.map((p) => p.$2).reduce(math.max)),
    'pingOver16': mine.where((p) => p.$2 > 16).length, 'pingBusyMs': _r(busy),
    'pingTop': [for (final p in (List.of(mine)..sort((a, b) => b.$2.compareTo(a.$2))).take(8)) '${_r(p.$2)}@${((p.$1 - t0) / 1000).round()}'],
    ...frameStats(t0, t1),
  };
});

// ---- Stroke right after panning to a new area ----

/// Starts a stroke right after panning to a new area, before all sharp tiles are there, and
/// measures the time from down to the first frame with the real result. For the record only.
///
/// The live session then has targets without an image, which the first frame must draw in full.
/// Each stroke jumps to another area, the four corners and the middle of the four edges, whose
/// viewports do not overlap unless the window is large (see `missingAtDown`). It starts after two
/// frames and lasts 0.4 s. Records the time to the first real result, the tiles missing in the
/// viewport at down, and the time until the view is sharp.
///
/// [tool] can be `S7Tool.clone` with a known source offset, in row `s7_stroke_after_pan_clone_x8`.
Future<Map<String, Object?>> s7StrokeAfterPan({S7Tool tool = S7Tool.local}) =>
    scenario('s7_stroke_after_pan_${tool == S7Tool.local ? '' : '${tool.name}_'}x8', () async {
  final (tc, vp) = _viewer()!;
  final s = _oneToOne();
  final arm = await _armTool(tool);
  if (arm == null) return {'error': 'overlay not found'};
  final paint = arm.paint, local = arm.local;
  final box = c.read(hiResDisplaySizeProvider)!;
  // Farthest pan positions, in viewport coordinates.
  final mx = math.max(0.0, (box.width * s - vp.width) / 2), my = math.max(0.0, (box.height * s - vp.height) / 2);
  // Neighbors in the list are far apart: corners, opposite corners and middles of edges alternate.
  final spots = [
    Offset(mx, my), Offset(-mx, -my), Offset(mx, -my), Offset(-mx, my),
    Offset(0, my), Offset(0, -my), Offset(mx, 0), Offset(-mx, 0),
  ];
  const n = 48;
  final first = <double?>[], sharp = <int?>[], firstFeedback = <double?>[], traces = <int>[];
  final missing = <int>[], visible = <int>[];
  final completeAtDown = <bool>[];
  final events = <List<String>>[];
  final vpn = c.read(viewportRenderProvider.notifier);
  final liveFrames0 = vpn.debugLiveFrames, liveLate0 = vpn.debugLiveLateFrames;
  _installFrameHook();
  var maxFrame = 0.0;
  for (var k = 0; k < spots.length; k++) {
    final docBefore = c.read(documentProvider).doc;
    final before = _strokesOf(tool, docBefore, local);
    bool has(EditDocument d) => _strokesOf(tool, d, local) > before;
    tc.value = _zoomAbout(vp, s, pan: spots[k]);
    await frames(2);
    final area = _globalRectOf(paint).intersect(_viewerGlobalRect()!).deflate(40);
    Offset pos(int i) {
      final t = i / (n - 1);
      return Offset(area.left + area.width * (0.3 + 0.3 * t), area.center.dy + area.height * 0.05 * math.sin(2 * math.pi * t));
    }

    final localX = [for (var i = 0; i < n; i++) paint.globalToLocal(pos(i)).dx];
    final recs = <(int, double?)>[];
    final fb = <(int, double?)>[];
    _frameHook = (t) {
      recs.add((t, _hintMaxX(paint.painter, localX)));
      fb.add((t, _feedbackMaxX(paint.painter, localX)));
    };
    final trace0 = vpn.debugTraceFrames;
    final evFrom = monotonicNow();
    final atDown = tileState(c);
    final keysAtDown = atDown.tiles.keys.toSet();
    completeAtDown.add(atDown.complete);
    final synth = await _synthStroke(pos, n, pointer: 40 + k);
    await frames(2);
    _frameHook = null;
    await _whenShown(has, timeoutMs: 30000);
    await waitFor(_hiResReady, timeoutMs: 30000);
    final tSharp = _now();
    await sleep(1200); // FrameTimings arrive in batches.
    int? firstDone;
    for (final r in recs) {
      if (r.$2 == null) continue;
      firstDone = _rasterDoneOfFrameAt(r.$1);
      if (firstDone != null) break;
    }
    first.add(firstDone == null ? null : _r((firstDone - synth.down) / 1000));
    firstFeedback.add(_firstFrameMs(fb, synth.down));
    traces.add(vpn.debugTraceFrames - trace0);
    // Events of this stroke (down, first point, first trace frame, …) in ms relative to down,
    // converted by the current difference between the two clocks.
    final off = _now() - monotonicNow().inMicroseconds;
    events.add([
      for (final e in vpn.debugSelEvents) if (e.$2 >= evFrom)
        if (e.$2.inMicroseconds + off - synth.down < 400000) '${e.$1}@${((e.$2.inMicroseconds + off - synth.down) / 1000).toStringAsFixed(1)}',
    ]);
    sharp.add(((tSharp - synth.down) / 1000).round());
    final keysSharp = tileState(c).tiles.keys.toSet();
    visible.add(keysSharp.length);
    missing.add(keysSharp.difference(keysAtDown).length);
    final fs = frameStats(synth.down, synth.up);
    final mf = fs['maxFrame'];
    if (mf is num && mf > maxFrame) maxFrame = mf.toDouble();
  }
  _disarmTool(arm.toolBefore);
  final got = [for (final v in first) ?v];
  return {
    'strokes': spots.length, 'events': n,
    // Down → the frame with the first real result is drawn, per stroke.
    'downToFirstFrameMs': first,
    // Down → first frame with feedback (real result or trace), and trace frames per stroke.
    'downToFirstFeedbackMs': firstFeedback, 'traceFrames': traces, 'strokeEvents': events,
    'first_p50': _r(_pct(got, .5)), 'first_p90': _r(_pct(got, .9)),
    'first_max': got.isEmpty ? null : _r(got.reduce(math.max)),
    // Tiles missing at down / tiles in the viewport, and whether it was already sharp at down
    // (should always be false).
    'missingAtDown': missing, 'visibleTiles': visible, 'completeAtDown': completeAtDown,
    'downToSharpMs': sharp,
    'maxFrameDuringStrokes': _r(maxFrame),
    'liveFrames': vpn.debugLiveFrames - liveFrames0, 'liveLateFrames': vpn.debugLiveLateFrames - liveLate0,
  };
});

// ---- 10 quick strokes, holding undo ----

/// Paints [count] quick strokes of 0.3 s, 150 ms apart and at different places, and measures for
/// each the time from up until the picture contains it.
///
/// Without [sample] the source offset of clone is already set (aligned) and stays, so a session can
/// be ready before every stroke. [shift] moves the whole group, in global logical pixels.
Future<Map<String, Object?>> s7Multi(
  S7Tool tool, {
  int count = 10,
  String suffix = '',
  bool sample = true,
  Offset shift = Offset.zero,
}) =>
    scenario('s7_multi_${tool.name}_x$count$suffix${_profiling ? '_prof' : ''}', () async {
  final vpn0 = c.read(viewportRenderProvider.notifier);
  final armAt = monotonicNow();
  final arm = await _armTool(tool, localIndex: 1);
  if (arm == null) return {'error': 'overlay not found'};
  final paint = arm.paint, area = arm.area, local = arm.local;
  const n = 36;
  Offset pos(int k, int i) {
    final col = k % 5, row = k ~/ 5;
    final x0 = area.left + area.width * (0.08 + 0.17 * col), y0 = area.top + area.height * (0.25 + 0.3 * row);
    final t = i / (n - 1);
    return Offset(x0 + area.width * 0.12 * t, y0 + area.height * 0.10 * t) + shift;
  }

  if (sample && (tool == S7Tool.clone || tool == S7Tool.heal)) {
    _setSourceNear(paint, pos(0, 0));
    await frames(2);
  }
  int countOf(EditDocument? d) => _paintsLocal(tool) ? _localStrokes(d, local!) : _retouchCount(d);
  final base = countOf(c.read(documentProvider).doc);
  // Time of each change of the fully shown document, and its stroke count.
  final shownLog = <(int, int)>[];
  final sub = c.listen(viewportRenderProvider.select((s) => s.shownDoc), (_, d) => shownLog.add((_now(), countOf(d))));
  final recs = <(int, double?)>[];
  final allX = [
    for (var k = 0; k < count; k++) [for (var i = 0; i < n; i++) paint.globalToLocal(pos(k, i)).dx],
  ];
  var cur = 0;
  _installFrameHook();
  final fbRecs = <(int, double?)>[];
  // Late live frames (`debugLiveLateFrames` rose before this frame): time of the frame and stroke
  // number.
  var late0 = vpn0.debugLiveLateFrames;
  final lateAt = <(int, int)>[];
  _frameHook = (t) {
    recs.add((t, _hintMaxX(paint.painter, allX[cur])));
    fbRecs.add((t, _feedbackMaxX(paint.painter, allX[cur])));
    final l = vpn0.debugLiveLateFrames;
    if (l != late0) {
      late0 = l;
      lateAt.add((t, cur));
    }
  };
  // Times when the mask hint shows sharp mask tiles (not only the base) and the picture shows all
  // strokes: last up → sharp mask tiles on screen.
  final sharpLog = <int>[];
  final subSharp = c.listen(viewportRenderProvider, (_, s) {
    if (_maskTilesShown(s) && !_maskWholeOf(vpn0) && countOf(s.shownDoc) >= base + count) sharpLog.add(_now());
  });
  final trace0 = vpn0.debugTraceFrames;
  final firstFeedback = <double?>[];
  final ups = <int>[];
  final hint = <double>[], next = <double>[];
  final firstHint = <double?>[];
  final vpn = c.read(viewportRenderProvider.notifier);
  final liveFrames0 = vpn.debugLiveFrames, liveLate0 = vpn.debugLiveLateFrames;
  final tip0 = vpn.debugTipBlockMs.length;
  final t0 = _now();
  final allAt = <List<int>>[];
  final readyAtDown = <bool>[];
  final realAtUp = <bool>[];
  final unpinnedAtDown = <int?>[];
  final downAt = <int>[];
  for (var k = 0; k < count; k++) {
    cur = k;
    readyAtDown.add(vpn.debugLiveReady);
    unpinnedAtDown.add(_unpinned()?.first);
    downAt.add((monotonicNow() - armAt).inMilliseconds);
    final lf0 = vpn.debugLiveFrames;
    final synth = await _synthStroke((i) => pos(k, i), n, pointer: 20 + k);
    // Whether the picture shows the real result at up (see [_strokeOnce]).
    realAtUp.add(c.read(viewportRenderProvider).liveTraces.isEmpty && vpn.debugLiveFrames - lf0 > 0);
    ups.add(synth.up);
    allAt.add(synth.at);
    await sleep(150);
  }
  final tLastUp = ups.last;
  await waitFor(() => countOf(c.read(viewportRenderProvider).shownDoc) >= base + count, timeoutMs: 60000);
  final tAll = _now();
  await frames(2);
  _frameHook = null;
  sub.close();
  await sleep(1300);
  subSharp.close();
  final sharpAt = sharpLog.where((t) => t >= tLastUp).firstOrNull;
  // The late frames: stroke number, time since its down, and the viewport timeline and submitted
  // passes from 50 ms before to 20 ms after the frame.
  final offLate = _now() - monotonicNow().inMicroseconds;
  final lateFrames = [
    for (final (t, k) in lateAt)
      {
        'stroke': k + 1,
        'sinceDownMs': allAt[k].isEmpty ? null : ((t - allAt[k].first) / 1000).round(),
        'events': [
          for (final e in vpn.debugSelEvents)
            if (e.$2.inMicroseconds + offLate >= t - 50000 && e.$2.inMicroseconds + offLate <= t + 20000)
              '${e.$1}@${((e.$2.inMicroseconds + offLate - t) / 1000).toStringAsFixed(1)}',
        ],
        'passes': [
          for (final p in _passes)
            if (p.$2 >= t - 50000 && p.$2 <= t + 20000 && p.$1 != 'wait')
              '${p.$1}@${((p.$2 - t) / 1000).toStringAsFixed(1)}',
        ],
      },
  ];
  for (var k = 0; k < count; k++) {
    // Every stroke looks only at the frames of its own period, before the next down.
    final until = k + 1 < count ? allAt[k + 1].first : tAll;
    final mine = [for (final r in recs) if (r.$1 >= allAt[k].first && r.$1 <= until) r];
    final lat = _hintLatency(allAt[k], allX[k], mine);
    final fbLat = _hintLatency(allAt[k], allX[k], [for (final r in fbRecs) if (r.$1 >= allAt[k].first && r.$1 <= until) r]);
    firstFeedback.add(fbLat.isEmpty ? null : _r(fbLat.first));
    hint.addAll(lat);
    // Down → first hint of this stroke, exactly: the frame that draws the first point is
    // rasterized.
    firstHint.add(lat.isEmpty ? null : _r(lat.first));
    next.addAll(_nextFrameLatency(allAt[k]));
  }
  final perStroke = <int?>[];
  for (var k = 0; k < count; k++) {
    final change = shownLog.where((e) => e.$1 >= ups[k] - 2000000 && e.$2 >= base + k + 1).map((e) => e.$1).firstOrNull;
    perStroke.add(change == null ? null : _onScreenMs(ups[k], math.max(change, ups[k])));
  }
  final fs = frameStats(t0, tAll);
  _disarmTool(arm.toolBefore);
  // Preparation of coverage for the selected local adjustment: time from selecting until it is
  // first done, and how long after each up (end of the live lane) the paused preparation continues.
  // Selects by time instead of index, because a full list drops its first half.
  final ev = [for (final e in vpn.debugSelEvents) if (e.$2 >= armAt) e];
  int ms(Duration d) => (d - armAt).inMilliseconds;
  final doneAt = [for (final e in ev) if (e.$1 == 'done') ms(e.$2)];
  final upToLiveEnd = <int>[], liveEndToResume = <int?>[];
  for (var i = 0; i < ev.length; i++) {
    if (ev[i].$1 == 'up') {
      final end = ev.skip(i).where((e) => e.$1 == 'liveEnd').firstOrNull;
      if (end != null) upToLiveEnd.add((end.$2 - ev[i].$2).inMilliseconds);
    }
    if (ev[i].$1 == 'liveEnd') {
      final next = ev.skip(i + 1).where((e) => e.$1 != 'done').firstOrNull;
      liveEndToResume.add(next != null && next.$1 == 'resume' ? (next.$2 - ev[i].$2).inMilliseconds : null);
    }
  }
  final readyFrom = readyAtDown.indexOf(true);
  return {
    'tool': tool.name, 'strokes': count, 'committed': countOf(c.read(documentProvider).doc) - base,
    'downAtMs': downAt, 'selDoneMs': doneAt, 'selEvents': [for (final e in ev) '${e.$1}@${ms(e.$2)}'],
    'upToLiveEndMs': upToLiveEnd, 'liveEndToResumeMs': liveEndToResume,
    'readyAtDown': readyAtDown, 'readyFromStroke': readyFrom < 0 ? null : readyFrom + 1,
    'unpinnedAtDown': unpinnedAtDown,
    // Whether the picture shows the real result at up for each stroke. If so, "up → on screen"
    // below does not mean a change of the picture. For quick strokes, `readyAtDown` tells whether
    // the next stroke was ready, since it starts 150 ms later.
    'realAtUp': realAtUp,
    'upToOnScreenMs': perStroke,
    'upToOnScreen_p50': _r(_pct([for (final v in perStroke) if (v != null) v.toDouble()], .5)),
    'upToOnScreen_max': perStroke.whereType<int>().fold<int>(0, math.max),
    'lastUpToAllOnScreenMs': _onScreenMs(tLastUp, shownLog.isEmpty ? 0 : shownLog.lastWhere((e) => e.$2 >= base + count, orElse: () => (0, 0)).$1),
    'hintLatency_p50': _r(_pct(hint, .5)), 'hintLatency_p90': _r(_pct(hint, .9)),
    // Down → first hint of each stroke (exact). Stroke 1 is the first after selecting a tool. From
    // stroke 2 on (`steady` in the field names) the tool has long been selected, frames keep
    // coming, and prefetch, which starts after 500 ms of idling, does not interfere, but the final
    // render of the previous stroke still runs.
    //
    // Do not measure settled strokes with `"s7ArmWaitMs"`: a wait of 1 s collides with prefetch,
    // and a wait of several seconds measures the first frame after idling.
    'strokeFirstHintFrameMs': firstHint,
    // Down → first feedback of each stroke (real result or trace), and the total number of trace
    // frames.
    'strokeFirstFeedbackMs': firstFeedback, 'traceFrames': vpn.debugTraceFrames - trace0,
    'steadyFirstHint_p50': _r(_pct([for (final v in firstHint.skip(1)) ?v], .5)),
    'steadyFirstHint_max': firstHint.skip(1).whereType<double>().fold<double>(0, math.max),
    'latency_p50': _r(_pct(next, .5)), 'latency_p90': _r(_pct(next, .9)),
    'liveFrames': vpn.debugLiveFrames - liveFrames0, 'liveLateFrames': vpn.debugLiveLateFrames - liveLate0,
    'lateFrames': lateFrames,
    // Last up → sharp mask tiles of the document with all strokes on screen; null when not within
    // 1.3 s after up (fit view has no tiles).
    'lastUpToSharpMaskMs': sharpAt == null ? null : _onScreenMs(tLastUp, sharpAt),
    'tipBlockMs': [for (final v in vpn.debugTipBlockMs.skip(tip0)) _r(v)],
    'build_p50': fs['build_p50'], 'build_p90': fs['build_p90'], 'raster_p50': fs['raster_p50'], 'raster_p90': fs['raster_p90'],
    'maxFrame': fs['maxFrame'], 'maxTotal': fs['maxTotal'], 'frames': fs['frames'],
    ...uiGapsBetween(t0, tAll),
    if (_profiling) 'cpu': await _cpuProfile(t0, tAll),
  };
});

// ---- Brush of a history restore (`"s7Only"`: `restore`) ----
//
// In the first strokes after setting a source (`s7_stroke_restore`, `_2`, `_3`) the tool places the
// history restore itself: leave a history entry with another exposure, set it as the source, switch
// to the page of the tool and paint without a selection (`placedBy: tool`). In versions without
// this tool the script places it as below (`placedBy: script`).
//
// In the other groups the script adds a local adjustment with an empty brush component at the end
// in one edit. The effect is a history restore, written together with the snapshot it refers to
// (synthetic snapshot a: the current document with exposure −0.5; a new snapshot every time, 0.01
// apart, never prepared). From there it takes the same path as a local brush. For comparison, the
// same is placed with a parametric effect of exposure +0.5. Each group returns to the earlier
// history entry at the end.
//
// The strokes of the groups are shifted a little (`shift` / `base`), because brush coverage is
// keyed by content and the same stroke would hit the coverage stored by another group.

/// `"s7RestoreFirst": true`: runs the history restore before its comparison in groups that have
/// one; by default the comparison runs first.
final bool _s7RestoreFirst = (_cfg['s7RestoreFirst'] as bool?) ?? false;

/// Whether the next selection of the local brush ([_armTool]) first places and selects a parametric
/// local adjustment, for comparison.
bool _placeParamsNext = false;

/// History restore in the toolbar; older versions do not have it.
final DevelopTool? _restoreTool = DevelopTool.values.where((t) => t.name == 'historyRestore').firstOrNull;

/// Whether the tool places the item itself, instead of the script, when history restore is selected
/// next ([_armTool]). No effect in versions without this tool.
bool _placeByToolNext = false;

/// Stands for the item that the tool creates with its first stroke, whose id is known only after
/// the commit ([_madeByTool]).
const _byTool = NodeId('l_by_tool');

/// The placed local adjustment ([_byTool]: placed by the tool), with the history index and the
/// document before it.
({NodeId local, int index, EditDocument before})? _placed;
var _placedSnapshots = 0;

/// Preparation time per snapshot (`subRuns` of `installExecTrace`): snapshot number, whether it is
/// used for the first time, synchronous and total microseconds, number of child executions, and
/// whether the snapshot picture is read. First use lasts until the first stroke is measured
/// (undone, or the second one committed).
final _placedPrep = <(int, bool, int, int, int, bool)>[];
var _placedFirstUse = false;

/// Places a new local adjustment and returns its id: for [tool] `restore` a history restore with
/// its snapshot, otherwise the one for comparison.
///
/// [strokes] are already on its mask.
NodeId _placeLocal(S7Tool tool, {List<Stroke> strokes = const []}) {
  _placeParamsNext = false;
  final st = c.read(documentProvider);
  final doc = st.doc!;
  final id = NodeId.generate(NodeId.local);
  final restore = tool == S7Tool.restore;
  final snapshotId = NodeId.generate(NodeId.snapshot);
  final local = LocalAdjustment(
    id: id,
    components: [BrushComponent(id: NodeId.generate(NodeId.component), strokes: strokes)],
    effect: restore ? HistoryRestoreEffect(snapshotId) : ParamsEffect(LocalParamValues(const {'exposure': 0.5})),
  );
  if (restore) {
    _placedSnapshots++;
    _placedFirstUse = true;
  }
  final snapshot = restore ? syntheticSnapshot(doc, SyntheticSnapshotKind.a, _placedSnapshots) : null;
  _placed = (local: id, index: st.index, before: doc);
  c.read(documentProvider.notifier).apply(
    (d) => (snapshot == null ? d : d.withSnapshot(snapshotId, snapshot)).addLocal(local),
  );
  return id;
}

/// The item created by the tool (the first that was not in the document before), or null before the
/// commit.
NodeId? _madeByTool(EditDocument? d) {
  final before = _placed?.before;
  if (d == null || before == null) return null;
  for (final l in d.locals) {
    if (before.localById(l.id) == null) return l.id;
  }
  return null;
}

/// Leaves a history entry with exposure −0.5 (0.01 further each time), restores the current
/// document and sets that entry as the source. Both edits happen in the same synchronous code, so
/// nothing renders in between.
NodeId _sourceForTool() {
  _placeByToolNext = false;
  final st = c.read(documentProvider);
  final doc = st.doc!;
  _placedSnapshots++;
  _placedFirstUse = true;
  final develop = syntheticSnapshot(doc, SyntheticSnapshotKind.a, _placedSnapshots).develop;
  _placed = (local: _byTool, index: st.index, before: doc);
  final docs = c.read(documentProvider.notifier);
  docs.apply((d) => d.copyWith(develop: develop));
  final at = c.read(documentProvider).index;
  docs.apply((d) => d.copyWith(develop: doc.develop));
  c.read(historyPanelProvider.notifier).selectBrushSource(at);
  return _byTool;
}

/// Returns to the history entry before the item was placed and waits for the picture; also clears
/// the source for one placed by the tool.
///
/// Returns whether the document is the same object as before.
Future<bool> _unplace() async {
  final p = _placed;
  if (p == null) return false;
  _placed = null;
  final docs = c.read(documentProvider.notifier);
  if (c.read(documentProvider).index != p.index) docs.jumpTo(p.index);
  if (p.local == _byTool) c.read(historyPanelProvider.notifier).clearBrushSource();
  await _whenShown((d) => d.locals.every((l) => p.before.localById(l.id) != null), timeoutMs: 30000);
  if (tileState(c).tiles.isNotEmpty) await waitFor(_hiResReady, timeoutMs: 30000);
  await sleep(1500);
  return identical(c.read(documentProvider).doc, p.before);
}

Map<String, Object?> _prepStats(Iterable<(int, bool, int, int, int, bool)> rows) {
  final sync = [for (final r in rows) r.$3 / 1000], total = [for (final r in rows) r.$4 / 1000];
  return {
    'requests': sync.length,
    'used': rows.where((r) => r.$6).length,
    if (sync.isNotEmpty) ...{
      'syncMs_p50': _r3(_pct(sync, .5)), 'syncMs_p90': _r3(_pct(sync, .9)), 'syncMs_max': _r3(sync.reduce(math.max)),
      'totalMs_p90': _r3(_pct(total, .9)),
    },
  };
}

double? _r3(double? v) => v == null ? null : (v * 1000).round() / 1000;

/// Runs the groups of a view in [body] with the hooks installed, and prints a summary of the time
/// to prepare snapshots.
Future<void> _restoreGroup(String label, String view, Future<void> Function() body) async {
  _placedPrep.clear();
  final traced = installExecTrace(
    subRuns: (sync, total, subs, used) =>
        _placedPrep.add((_placedSnapshots, _placedFirstUse, sync, total, subs, used)),
  );
  var strokes = 0;
  final sub = c.listen(documentProvider, (_, s) {
    final p = _placed;
    final n = p == null ? -1 : _localStrokes(s.doc, p.local);
    if (n >= 2 || (n >= 0 && n < strokes)) _placedFirstUse = false;
    strokes = math.max(0, n);
  });
  try {
    await body();
  } finally {
    sub.close();
    installExecTrace();
  }
  out({
    'n': label, 'event': 'restoreSubRuns', 'view': view, 'traced': traced,
    'firstUse': _prepStats(_placedPrep.where((r) => r.$2)),
    'subs0': _prepStats(_placedPrep.where((r) => !r.$2 && r.$5 == 0)),
    'subsN': _prepStats(_placedPrep.where((r) => !r.$2 && r.$5 > 0)),
    'raw': [for (final r in _placedPrep) [r.$1, r.$2 ? 1 : 0, r.$3, r.$4, r.$5, r.$6 ? 1 : 0]],
  });
}

typedef _RunRow = Future<void> Function(Future<Map<String, Object?>> Function() s);

/// Ready strokes of the comparison (`s7_stroke_local_ready_new`) and of the history restore
/// (`s7_stroke_restore_ready`), one right after the other.
Future<void> _restoreReadyPair(String fit, _RunRow run) async {
  for (final restore in [_s7RestoreFirst, !_s7RestoreFirst]) {
    await run(() async {
      _placeParamsNext = !restore;
      final row = await s7ReadyStrokes(
        suffix: restore ? '_ready$fit' : '_ready_new$fit',
        tool: restore ? S7Tool.restore : S7Tool.local,
        base: restore ? const Offset(0, 1) : const Offset(1, 0),
      );
      return {...row, 'docBack': await _unplace()};
    });
  }
}

/// At 1:1: the first stroke 4 frames after setting the source (or placing and selecting), three
/// times; ready strokes with their comparison; 10 quick strokes; and ready strokes of the plain
/// local brush below a history restore whose mask covers their path (`s7_stroke_local_ready_over`).
Future<void> _restore1to1(String label, _RunRow run) => _restoreGroup(label, '1to1', () async {
  for (var k = 1; k <= 3; k++) {
    await run(() async {
      _placeByToolNext = true;
      final row = await s7Stroke(S7Tool.restore,
          seconds: 2, span: 0.7, suffix: k == 1 ? '' : '_$k', shift: Offset(0, -1.0 * k));
      _placeByToolNext = false;
      final by = _placed?.local == _byTool ? 'tool' : 'script';
      return {...row, 'placedBy': by, 'docBack': await _unplace()};
    });
  }
  await _restoreReadyPair('', run);
  await run(() async {
    final row = await s7Multi(S7Tool.restore, shift: const Offset(0, 1));
    return {...row, 'docBack': await _unplace()};
  });
  await run(() async {
    final (:points, :radius, :error) = await _readyPathCover();
    if (error != null) return {'scenario': 's7_stroke_local_ready_over', 'error': error};
    final id = _placeLocal(S7Tool.restore, strokes: [
      Stroke(id: NodeId.generate(NodeId.stroke), radius: radius, points: StrokePoints.fromVecs(points)),
    ]);
    await _whenShown((d) => d.localById(id) != null, timeoutMs: 60000);
    await waitFor(_hiResReady, timeoutMs: 60000);
    await sleep(2000);
    _placedFirstUse = false;
    final row = await s7ReadyStrokes(suffix: '_ready_over', base: const Offset(1, 1));
    return {...row, 'overRadiusC': _r(radius), 'docBack': await _unplace()};
  });
});

/// In fit view: ready strokes and 10 quick strokes, each right after its comparison
/// (`s7_multi_local_x10_new_fit`).
Future<void> _restoreFit(String label, _RunRow run) => _restoreGroup(label, 'fit', () async {
  await _restoreReadyPair('_fit', run);
  for (final restore in [_s7RestoreFirst, !_s7RestoreFirst]) {
    await run(() async {
      _placeParamsNext = !restore;
      final row = restore
          ? await s7Multi(S7Tool.restore, suffix: '_fit', shift: const Offset(0, 1))
          : await s7Multi(S7Tool.local, suffix: '_new_fit', shift: const Offset(1, 0));
      return {...row, 'docBack': await _unplace()};
    });
  }
});

/// Holds undo: one undo every 33 ms, [count] times, without waiting for the picture, then redo in
/// the same way.
///
/// Records for each step when its document, or that of a later step, is on screen.
Future<Map<String, Object?>> s7HoldUndo({int count = 10}) => scenario('s7_hold_undo_x$count${_profiling ? '_prof' : ''}', () async {
  final docs = c.read(documentProvider.notifier);
  Future<Map<String, Object?>> run(void Function() step, String name) async {
    final shownLog = <(int, EditDocument?)>[];
    final sub = c.listen(viewportRenderProvider.select((s) => s.shownDoc), (_, d) => shownLog.add((_now(), d)));
    final at = <int>[];
    final target = <EditDocument?>[];
    final syncMs = <double>[];
    final t0 = _now();
    for (var i = 0; i < count; i++) {
      final a = _now();
      step();
      syncMs.add((_now() - a) / 1000);
      at.add(a);
      target.add(c.read(documentProvider).doc);
      await sleep(33);
    }
    final last = target.last;
    await waitFor(() => identical(c.read(viewportRenderProvider).shownDoc, last), timeoutMs: 30000);
    final tEnd = _now();
    await frames(2);
    sub.close();
    await sleep(1300);
    // Time when the picture changes to the document of step i or a later one.
    final per = <int?>[];
    for (var i = 0; i < count; i++) {
      int? change;
      for (final (t, d) in shownLog) {
        if (t < at[i]) continue;
        if (target.sublist(i).any((x) => identical(x, d))) {
          change = t;
          break;
        }
      }
      per.add(change == null ? null : _onScreenMs(at[i], change));
    }
    final fs = frameStats(t0, tEnd);
    return {
      '${name}ToOnScreenMs': per,
      '${name}ToOnScreen_p50': _r(_pct([for (final v in per) if (v != null) v.toDouble()], .5)),
      '${name}ToOnScreen_max': per.whereType<int>().fold<int>(0, math.max),
      '${name}Sync_p50': _r(_pct(syncMs, .5)), '${name}Sync_max': _r(syncMs.reduce(math.max)),
      '${name}ScreenUpdates': shownLog.length,
      '${name}MaxFrame': fs['maxFrame'], '${name}MaxTotal': fs['maxTotal'],
      '${name}Build_p90': fs['build_p90'], '${name}Raster_p90': fs['raster_p90'],
      '${name}UiGaps': uiGapsBetween(t0, tEnd),
      if (_profiling) '${name}Cpu': await _cpuProfile(t0, tEnd),
    };
  }

  final canUndo = c.read(documentProvider).index;
  if (canUndo < count) return {'error': 'history too short: $canUndo'};
  final u = await run(docs.undo, 'undo');
  await sleep(500);
  final r = await run(docs.redo, 'redo');
  return {...u, ...r, 'hiResComplete': tileState(c).complete, 'hiResTiles': tileState(c).tiles.length};
});

// ---- UI thread during viewport events (2 s of continuous panning) ----

Future<Map<String, Object?>> s7PanProfile() => scenario('s7_pan_2s_profile', () async {
  final (tc, vp) = _viewer()!;
  final s = _oneToOne();
  final t0 = _now();
  final sw = Stopwatch()..start();
  var events = 0;
  while (sw.elapsedMilliseconds < 2000) {
    final t = sw.elapsedMilliseconds / 1000;
    tc.value = _zoomAbout(vp, s, pan: Offset(math.sin(math.pi * t) * vp.width * 0.5, 0));
    events++;
    await SchedulerBinding.instance.endOfFrame;
    SchedulerBinding.instance.scheduleFrame();
  }
  final t1 = _now();
  tc.value = _zoomAbout(vp, s);
  await waitFor(_hiResReady, timeoutMs: 30000);
  return {'viewEvents': events, ...uiGapsBetween(t0, t1), 'cpu': await _cpuProfile(t0, t1)};
});

// ---- CPU profile (VM service; the script connects to itself) ----

VmService? _vm;
String? _vmIsolate;
String? _vmError;

Future<bool> _profilerReady() async {
  if (_vm != null) return true;
  if (_vmError != null) return false;
  try {
    var info = await Service.getInfo();
    if (info.serverWebSocketUri == null) info = await Service.controlWebServer(enable: true);
    final uri = info.serverWebSocketUri;
    if (uri == null) {
      _vmError = 'no VM service';
      return false;
    }
    final vm = await vmServiceConnectUri(uri.toString());
    final isolates = (await vm.getVM()).isolates ?? const [];
    if (isolates.isEmpty) {
      _vmError = 'no isolate';
      return false;
    }
    _vmIsolate = isolates.firstWhere((i) => i.name == 'main', orElse: () => isolates.first).id;
    _vm = vm;
    return true;
  } catch (e) {
    _vmError = '$e';
    return false;
  }
}

/// Whether the profiler is on. It runs only in the separate `prep` runs of [runS7], because it
/// interrupts the UI thread every millisecond.
bool _profiling = false;

Future<void> _setProfiler(bool on) async {
  if (!await _profilerReady()) return;
  try {
    await _vm!.setFlag('profiler', on ? 'true' : 'false');
    _profiling = on;
  } catch (e) {
    _vmError = '$e';
    _profiling = false;
  }
}

/// CPU profile of the main isolate (UI thread) in [t0, t1]: total busy time, top functions of Lightkiln
/// by inclusive time, and top functions overall by self time.
Future<Map<String, Object?>> _cpuProfile(int t0, int t1) async {
  if (!_profiling) return {'off': true, if (_vmError != null) 'error': _vmError};
  try {
    final s = await _vm!.getCpuSamples(_vmIsolate!, t0, t1 - t0);
    final fns = s.functions ?? const <ProfileFunction>[];
    final incl = List<int>.filled(fns.length, 0), self = List<int>.filled(fns.length, 0);
    var total = 0;
    for (final smp in s.samples ?? const <CpuSample>[]) {
      final st = smp.stack ?? const <int>[];
      if (st.isEmpty) continue;
      total++;
      self[st.first]++;
      final seen = <int>{};
      for (final i in st) {
        if (seen.add(i)) incl[i]++;
      }
    }
    String nameOf(int i) {
      final f = fns[i].function;
      if (f is FuncRef) {
        final o = f.owner;
        return o is ClassRef ? '${o.name}.${f.name}' : '${f.name}';
      }
      if (f is NativeFunction) return '[native] ${f.name}';
      return '$f';
    }

    // Library of a function, found by following owner upwards (a closure is owned by its outer
    // function). resolvedUrl is empty in AOT.
    String libOf(int i) {
      Object? o = fns[i].function;
      for (var d = 0; d < 8 && o is FuncRef; d++) {
        o = o.owner;
      }
      if (o is ClassRef) return o.library?.uri ?? '';
      if (o is LibraryRef) return o.uri ?? '';
      return fns[i].resolvedUrl ?? '';
    }

    final period = s.samplePeriod ?? 1000;
    double ms(int n) => _r(n * period / 1000);
    final all = [for (var i = 0; i < fns.length; i++) i];
    final ours = all.where((i) => incl[i] > 0 && libOf(i).startsWith('package:lightkiln/')).toList()
      ..sort((a, b) => incl[b].compareTo(incl[a]));
    // Time of the perf script itself (timers, synthetic events), reported separately from the busy
    // time.
    var harness = 0;
    for (var i = 0; i < fns.length; i++) {
      final n = nameOf(i);
      if (n.startsWith('_EventHandler.') || n.startsWith('_Timer.') || n == '_getTraceClock') harness += self[i];
    }
    final bySelf = all.where((i) => self[i] > 0).toList()..sort((a, b) => self[b].compareTo(self[a]));
    return {
      'windowMs': ((t1 - t0) / 1000).round(),
      'samples': total,
      'periodUs': period,
      'busyMs': ms(total),
      'harnessTimersMs': ms(harness),
      // Name, inclusive / self (ms).
      'lightkilnInclusive': [
        for (final i in ours.take(45)) '${libOf(i).split('/').last.replaceAll('.dart', '')}:${nameOf(i)} ${ms(incl[i])} / ${ms(self[i])}',
      ],
      'topSelf': [for (final i in bySelf.take(18)) '${nameOf(i)} ${ms(self[i])}'],
    };
  } catch (e) {
    return {'error': '$e'};
  }
}

// ---- First step at the coarser level when dragging a slider ----

/// Runs [prepare] at 1:1 and drags exposure for 1 s as soon as the visible area is sharp. Measures
/// the time until the first picture update and the number of updates.
Future<Map<String, Object?>> _dragAfter(String what, Future<void> Function() prepare, {int idleMs = 0}) async {
  final docs = c.read(documentProvider.notifier);
  await prepare();
  await waitFor(_hiResReady, timeoutMs: 30000);
  if (idleMs > 0) await sleep(idleMs);
  final before = viewportPerf(c);
  var updates = 0;
  int? first;
  final levels = <int>{};
  var lastTiles = tileState(c).tiles;
  final tDrag = _now();
  final close = listenTiles(c, (tiles) {
    if (tiles.isNotEmpty && !identical(tiles, lastTiles)) {
      updates++;
      first ??= _now();
      levels.addAll(tileState(c).levels);
    }
    lastTiles = tiles;
  });
  c.read(isUserDraggingSliderProvider.notifier).set(true);
  final dev = c.read(documentProvider).doc!.develop;
  final sw = Stopwatch()..start();
  while (sw.elapsedMilliseconds < 1000) {
    final t = sw.elapsedMilliseconds / 1000;
    docs.edit((d) => d.copyWith(develop: dev.copyWith(exposure: dev.exposure + 0.5 * math.sin(2 * math.pi * t))));
    await SchedulerBinding.instance.endOfFrame;
    SchedulerBinding.instance.scheduleFrame();
  }
  final tEnd = _now();
  docs.edit((d) => d.copyWith(develop: dev));
  c.read(isUserDraggingSliderProvider.notifier).set(false);
  close();
  final firstTime = first;
  await waitFor(_hiResReady, timeoutMs: 30000);
  await sleep(1300);
  final fs = frameStats(tDrag, tEnd);
  return {
    'case': what,
    'firstUpdateMs': _msFrom(tDrag, firstTime),
    'firstUpdateOnScreenMs': firstTime == null ? null : _onScreenMs(tDrag, firstTime),
    'updatesIn1s': updates,
    'levels': levels.toList()..sort(),
    'maxFrame': fs['maxFrame'], 'maxTotal': fs['maxTotal'],
    'coarsePrewarmBefore': before['coarsePrewarm'],
    'work': workBetween(tDrag, tEnd),
  };
}

Future<Map<String, Object?>> s7CoarseFirstStep() => scenario('s7_coarse_first_step', () async {
  final (tc, vp) = _viewer()!;
  final s = _oneToOne();
  final docs = c.read(documentProvider.notifier);
  final box = c.read(hiResDisplaySizeProvider)!;
  final maxX = math.max(0.0, (box.width * s - vp.width) / 2);
  final step = math.min(vp.width * 0.9, maxX / 2);
  final cases = <Map<String, Object?>>[];
  // After idling for 3 s, for comparison with everything prepared.
  cases.add(await _dragAfter('idle3s', () async {}, idleMs: 3000));
  await sleep(300);
  // Right after panning to a new area, as soon as it is sharp.
  cases.add(await _dragAfter('afterPanNew', () async {
    tc.value = _zoomAbout(vp, s, pan: Offset(-step, 0));
    await sleep(50);
  }));
  await sleep(300);
  // Right after panning back to an area already seen.
  cases.add(await _dragAfter('afterPanBack', () async {
    tc.value = _zoomAbout(vp, s);
    await sleep(50);
  }));
  await sleep(300);
  // Right after committing an edit (contrast), as soon as it is sharp.
  cases.add(await _dragAfter('afterEdit', () async {
    docs.apply((d) => d.copyWith(develop: d.develop.copyWith(contrast: d.develop.contrast + 7)));
    await sleep(50);
  }));
  await sleep(300);
  // After a pause of 500 ms, when prefetch is about to start.
  cases.add(await _dragAfter('idle500ms', () async {}, idleMs: 500));
  return {'cases': cases, 'dragCoarse': ViewportRenderNotifier.dragCoarserTiles};
});

// ---- Screenshot of the mask hint, to compare versions (`"s7Only": "maskshot"`) ----

/// Selects the first local adjustment with a brush with the mask hint on, waits until picture and
/// hint are idle, and saves a screenshot of the preview as `S8_WORK/maskshot_<name>.png`.
Future<Map<String, Object?>> s7MaskShot(String name) => scenario('s7_maskshot_$name', () async {
  final arm = await _armTool(S7Tool.local);
  if (arm == null) return {'error': 'no brush local'};
  final maskBefore = c.read(maskOverlayVisibleProvider);
  c.read(maskOverlayVisibleProvider.notifier).set(true);
  await waitFor(() => _maskParts(_overlayPaint(retouch: false)) != null, timeoutMs: 20000);
  await waitFor(_hiResReady, timeoutMs: 60000);
  // The mask hint of the base is drawn 500 ms late when tiles cover it; wait for that and other
  // final work.
  await sleep(2500);
  final rect = _viewerGlobalRect();
  final shot = rect == null ? null : await _grab(rect);
  String? file;
  if (shot != null) {
    final png = img.encodePng(img.Image.fromBytes(width: shot.w, height: shot.h, bytes: shot.px.buffer, numChannels: 4));
    file = '$_work/maskshot_$name.png';
    File(file).writeAsBytesSync(png);
  }
  c.read(maskOverlayVisibleProvider.notifier).set(maskBefore);
  _disarmTool(arm.toolBefore);
  await sleep(500);
  return {'shot': file, 'w': shot?.w, 'h': shot?.h, 'maskParts': _maskParts(arm.paint)?.length};
});

// ---- Dragging a gradient handle ----

/// Adds a horizontal linear gradient (exposure +1) and drags its middle sideways for 1.5 s.
///
/// Records for each frame where the handle is drawn (document of the painter) and which image the
/// mask hint shows. Afterwards it reads back the middle row of each mask image and finds the 50%
/// position. The pointer moves at constant speed, so distance ÷ speed = time the hint lags behind.
Future<Map<String, Object?>> s7Gradient(String name) => scenario('s7_gradient_drag_$name', () async {
  final docs = c.read(documentProvider.notifier);
  final toolBefore = c.read(developToolProvider);
  final vr = _viewerGlobalRect()!;
  // Select an existing local adjustment first, so that the overlay shows and gives the display
  // coordinates.
  final any = _brushLocal(0);
  if (any == null) return {'error': 'no local'};
  c.read(developToolProvider.notifier).set(DevelopTool.local);
  c.read(selectedLocalIdProvider.notifier).set(any);
  await frames(4);
  var paint = _overlayPaint(retouch: false);
  if (paint == null) {
    _disarmTool(toolBefore);
    return {'error': 'overlay not found'};
  }
  final area = _globalRectOf(paint).intersect(vr).deflate(40);
  final y = area.center.dy;
  // Both ends must be farther from the middle than the hit radius of a handle (14 px in local
  // overlay coordinates, independent of zoom), or pressing the middle hits an end.
  final zoomNow = _globalRectOf(paint).width / paint.size.width;
  final half = math.max(area.width * 0.10, 22 * zoomNow);
  final mid0 = area.left + area.width * 0.36;
  final g0 = Offset(mid0 - half, y), g1 = Offset(mid0 + half, y);
  final cs = _globalToCanon(paint, g0), ce = _globalToCanon(paint, g1);
  if (cs == null || ce == null) {
    _disarmTool(toolBefore);
    return {'error': 'no preimage'};
  }
  final id = NodeId.generate(NodeId.local), comp = NodeId.generate(NodeId.component);
  docs.apply((d) => d.addLocal(LocalAdjustment(
    id: id,
    components: [LinearGradientComponent(id: comp, start: cs, end: ce)],
    effect: ParamsEffect(LocalParamValues(const {'exposure': 1.0})),
  )));
  final maskBefore = c.read(maskOverlayVisibleProvider);
  c.read(maskOverlayVisibleProvider.notifier).set(true);
  c.read(selectedLocalIdProvider.notifier).set(id);
  await frames(4);
  await waitFor(() => _maskParts(_overlayPaint(retouch: false)) != null, timeoutMs: 20000);
  await _whenShown((d) => d.localById(id) != null, timeoutMs: 30000);
  await sleep(600);
  paint = _overlayPaint(retouch: false)!;
  final box = paint;
  final w = box.size.width;
  // Normalized output x: display coordinate ÷ display width.
  double uOf(Offset global) => box.globalToLocal(global).dx / w;
  final rowV = box.globalToLocal(g0).dy / box.size.height;

  const n = 180; // 1.5 s
  final from = Offset((g0.dx + g1.dx) / 2, y);
  final travel = area.width * 0.28;
  Offset pos(int i) => Offset(from.dx + travel * i / (n - 1), y);
  final u0 = uOf(pos(0)), u1 = uOf(pos(n - 1));

  // Per frame: time, u of the middle of the handle, and index of the mask image.
  final frameLog = <(int, double?, int)>[];
  // Time of each change of the mask image (frame callback) and its size, which identifies the pass
  // of the base mask hint; times of tile changes.
  (int, int)? maskSize;
  final maskTimes = <int>[], tileTimes = <int>[];
  final strips = <ui.Image>[];
  List<ui.Image>? lastViz;
  _installFrameHook();
  _frameHook = (t) {
    final p = paint!.painter;
    if (p is! LocalMaskOverlayPainter) return;
    double? uHandle;
    final l = p.locals.where((l) => l.id == id).firstOrNull;
    final g = l?.components.whereType<LinearGradientComponent>().firstOrNull;
    if (g != null) {
      final a = p.chain.toOutput(g.start), b = p.chain.toOutput(g.end);
      if (a != null && b != null) uHandle = (a.x + b.x) / 2 / p.view.outputSize.width;
    }
    final parts = _maskParts(paint);
    final viz = parts == null ? null : [for (final q in parts) q.$1];
    if (parts != null && !_sameImages(viz!, lastViz)) {
      lastViz = viz;
      final whole = parts.length == 1 && parts.single.$2 == _unitRect;
      if (whole) maskSize ??= (parts.single.$1.width, parts.single.$1.height);
      maskTimes.add(t);
      // Keep the middle row and read it back after the drag: 512×1 for a single base image, 2048×1
      // with tiles, as a tile at 1:1 covers only a short part of the output width. Coarse images
      // are drawn first and fine ones on top, as on screen.
      final sw = whole ? 512.0 : 2048.0;
      final rec = ui.PictureRecorder();
      final canvas = Canvas(rec);
      for (final (img, r) in parts) {
        if (rowV < r.top || rowV >= r.bottom) continue;
        final row = ((rowV - r.top) / r.height * img.height).clamp(0.0, img.height - 1.0).floorToDouble();
        canvas.drawImageRect(
          img,
          Rect.fromLTWH(0, row, img.width.toDouble(), 1),
          Rect.fromLTWH(r.left * sw, 0, r.width * sw, 1),
          // Replace what is below, because on screen each pixel comes from one image only. Blending
          // would let the covered base, which is not updated, show through where the opacity of a
          // tile is below 1.
          Paint()
            ..filterQuality = FilterQuality.low
            ..blendMode = BlendMode.src,
        );
      }
      final pic = rec.endRecording();
      strips.add(pic.toImageSync(sw.round(), 1));
      pic.dispose();
    }
    frameLog.add((t, uHandle, strips.length - 1));
  };
  var hiUpdates = 0;
  final closeTiles = listenTiles(c, (_) {
    hiUpdates++;
    tileTimes.add(_now());
  });
  final gPrev = _gen;
  // `"s7DragShot": true`: takes a screenshot of the preview in the middle of the drag and one after
  // up, to compare the base mask hint with the sharp one. The first is queued in the frame callback
  // without waiting. Files: maskshot_drag_<zoom>_mid / _after.
  final dragShot = _cfg['s7DragShot'] == true;
  Future<({Uint8List px, int w, int h})?>? midShot;
  final shotRect = _viewerGlobalRect();
  final hook = _frameHook;
  final t0 = _now();
  if (dragShot && shotRect != null) {
    _frameHook = (t) {
      hook?.call(t);
      if (midShot == null && t - t0 > 900000) midShot = _grab(shotRect);
    };
  }
  final synth = await _synthStroke(pos, n, pointer: 9);
  final previews = _gen - gPrev;
  await frames(3);
  _frameHook = null;
  closeTiles();
  await sleep(1300);
  if (dragShot && shotRect != null) {
    void save(({Uint8List px, int w, int h})? shot, String tag) {
      if (shot == null) return;
      final png = img.encodePng(img.Image.fromBytes(width: shot.w, height: shot.h, bytes: shot.px.buffer, numChannels: 4));
      File('$_work/maskshot_drag_${name}_$tag.png').writeAsBytesSync(png);
    }

    save(await midShot, 'mid');
    save(await _grab(shotRect), 'after');
  }

  // 50% position of each mask image.
  final uMask = <double?>[];
  for (final s in strips) {
    final bd = await s.toByteData(format: ui.ImageByteFormat.rawRgba);
    s.dispose();
    if (bd == null) {
      uMask.add(null);
      continue;
    }
    final sw = bd.lengthInBytes ~/ 4;
    double a(int i) => bd.getUint8(i * 4 + 3) / 255;
    double? cross;
    final rising = a(sw - 1) > a(0);
    for (var i = 1; i < sw; i++) {
      final lo = a(i - 1), hi = a(i);
      if ((lo - 0.5) * (hi - 0.5) <= 0 && lo != hi) {
        cross = (i - 1 + (0.5 - lo) / (hi - lo) + 0.5) / sw;
        if (rising) break;
      }
    }
    uMask.add(cross);
  }

  // Time when the pointer passes position u, at constant speed.
  final tStart = synth.at[1], tEnd = synth.at.last;
  double timeAt(double u) => tStart + (u - u0) / (u1 - u0) * (tEnd - tStart);
  final handleLag = <double>[], maskLag = <double>[], behind = <double>[];
  for (final (t, uH, strip) in frameLog) {
    if (t < tStart || t > synth.up) continue;
    final shown = _rasterDoneOfFrameAt(t);
    if (shown == null) continue;
    double? hl, ml;
    if (uH != null && uH > u0 + 1e-4) hl = (shown - timeAt(uH)) / 1000;
    final uM = strip >= 0 ? uMask[strip] : null;
    if (uM != null && uM > u0 + 1e-3) ml = (shown - timeAt(uM)) / 1000;
    if (hl != null) handleLag.add(hl);
    if (ml != null) maskLag.add(ml);
    if (hl != null && ml != null) behind.add(ml - hl);
  }
  final fs = frameStats(synth.down, synth.up);
  // Timeline of each batch during the drag (mask tiles and effect tiles separately) and of the base
  // mask hint.
  final vp = _vpBatches(synth.down, synth.up + 300000);
  final probe = _cfg['s7MaskProbe'] == true ? await _wholeMaskProbe(id, comp) : null;
  // Restore the document by deleting this local adjustment.
  docs.apply((d) => d.removeLocal(id));
  _disarmTool(toolBefore);
  c.read(maskOverlayVisibleProvider.notifier).set(maskBefore);
  await sleep(300);
  return {
    'zoom': name, 'events': n, 'gradientHalfLocalPx': _r(half / zoomNow), 'maskImages': strips.length, 'maskUpdatesPerSec': _r(strips.length / 1.5),
    'pointerToHandle_p50': _r(_pct(handleLag, .5)), 'pointerToHandle_p90': _r(_pct(handleLag, .9)),
    'pointerToMask_p50': _r(_pct(maskLag, .5)), 'pointerToMask_p90': _r(_pct(maskLag, .9)),
    'maskBehindHandle_p50': _r(_pct(behind, .5)), 'maskBehindHandle_p90': _r(_pct(behind, .9)),
    'maskBehindHandle_max': behind.isEmpty ? null : _r(behind.reduce(math.max)), 'samples': behind.length,
    'tileUpdates': hiUpdates, 'previewRenders': previews,
    ..._dragTimeline(synth.down, synth.up, maskSize, maskTimes, tileTimes),
    'build_p90': fs['build_p90'], 'raster_p90': fs['raster_p90'], 'maxFrame': fs['maxFrame'], 'maxTotal': fs['maxTotal'],
    'frames': fs['frames'],
    'vp': vp,
    'wholeMaskProbe': ?probe,
  };
});

// ---- Dragging a range slider ----

/// Adds a local adjustment with only a range component (exposure +1) and drags one of its values at
/// constant speed for 2 s with the mask hint on, in steps of 0.01 like the panel.
///
/// [kind] is `lum` for the upper end of a luminance range (0.30 → 0.90), or `color1` / `color4` for
/// the range of a color range (0.20 → 0.80) with 1 / 4 colors sampled in the visible area.
///
/// The image tells which value the mask hint shows. After the drag, still marked as dragging, the
/// value stops at 13 positions, each waits until the hint no longer changes, and the mean of the
/// visible mask is recorded. The mean of every frame during the drag maps back to a value, and from
/// there to the time when that value was written to the document. Ranges where the mean hardly
/// depends on the value cannot be mapped and do not count (`samples` is the number of counted
/// frames).
Future<Map<String, Object?>> s7Range(String name, String kind) => scenario('s7_range_drag_${kind}_$name', () async {
  const seconds = 2.0, steps = 12;
  final v0 = kind == 'lum' ? 0.30 : 0.20, v1 = v0 + 0.60;
  final docs = c.read(documentProvider.notifier);
  final toolBefore = c.read(developToolProvider);
  final vr = _viewerGlobalRect()!;
  // Select an existing local adjustment first, so that the overlay shows and gives the display
  // coordinates.
  final any = _brushLocal(0);
  if (any == null) return {'error': 'no local'};
  c.read(developToolProvider.notifier).set(DevelopTool.local);
  c.read(selectedLocalIdProvider.notifier).set(any);
  await frames(4);
  var paint = _overlayPaint(retouch: false);
  final out = c.read(documentProvider).doc?.chain.outputSize;
  if (paint == null || out == null) {
    _disarmTool(toolBefore);
    return {'error': 'overlay not found'};
  }
  // Visible area in normalized output coordinates.
  Rect visibleOf(RenderCustomPaint box) {
    final g = _globalRectOf(box).intersect(vr);
    Offset n(Offset p) {
      final l = box.globalToLocal(p);
      return Offset(l.dx / box.size.width, l.dy / box.size.height);
    }

    return Rect.fromPoints(n(g.topLeft), n(g.bottomRight));
  }

  final id = NodeId.generate(NodeId.local), comp = NodeId.generate(NodeId.component);
  MaskComponent first = LuminanceRangeComponent(
    id: comp,
    op: MaskOp.add,
    curve: LumCustomCurve(lo: 0, hi: v0, feather: 0.1),
  );
  if (kind != 'lum') {
    var color = ColorRangeComponent(id: comp, op: MaskOp.add, range: v0);
    final vis = visibleOf(paint);
    const places = [Offset(0.30, 0.40), Offset(0.70, 0.30), Offset(0.50, 0.72), Offset(0.22, 0.78)];
    for (final q in places.take(kind == 'color4' ? 4 : 1)) {
      final rgb = await c
          .read(viewportRenderProvider.notifier)
          .sampleDeveloped(
            Offset((vis.left + vis.width * q.dx) * out.width, (vis.top + vis.height * q.dy) * out.height),
          );
      if (rgb == null) {
        _disarmTool(toolBefore);
        return {'error': 'sample failed'};
      }
      color = withSampledColor(color, rgb);
    }
    first = color;
  }
  docs.apply(
    (d) => d.addLocal(
      LocalAdjustment(
        id: id,
        components: [first],
        effect: ParamsEffect(LocalParamValues(const {'exposure': 1.0})),
      ),
    ),
  );
  final maskBefore = c.read(maskOverlayVisibleProvider);
  c.read(maskOverlayVisibleProvider.notifier).set(true);
  c.read(selectedLocalIdProvider.notifier).set(id);
  c.read(selectedComponentIdProvider.notifier).set(comp);
  await frames(4);
  await waitFor(() => _maskParts(_overlayPaint(retouch: false)) != null, timeoutMs: 20000);
  await _whenShown((d) => d.localById(id) != null, timeoutMs: 30000);
  await sleep(600);
  paint = _overlayPaint(retouch: false)!;
  final vis = visibleOf(paint);

  void set(double v) => docs.edit(
    (d) => d.updateLocal(
      id,
      (l) => l.updateComponent(
        comp,
        (x) => switch (x) {
          LuminanceRangeComponent(curve: final LumCustomCurve k) => x.copyWith(
            curve: LumCustomCurve(lo: k.lo, hi: v, feather: k.feather),
          ),
          ColorRangeComponent() => x.copyWith(range: v),
          _ => x,
        },
      ),
    ),
    labelKeys: const ['local'],
  );

  /// The visible area of these mask images, reduced to 128 × 128 and read back after the drag for
  /// the mean. Coarse images are drawn first and fine ones on top, as on screen.
  ui.Image shot(List<(ui.Image, Rect)> parts) {
    const n = 128.0;
    final rec = ui.PictureRecorder();
    final canvas = Canvas(rec)
      ..scale(n / vis.width, n / vis.height)
      ..translate(-vis.left, -vis.top);
    for (final (img, r) in parts) {
      canvas.drawImageRect(
        img,
        Rect.fromLTWH(0, 0, img.width.toDouble(), img.height.toDouble()),
        r,
        Paint()
          ..filterQuality = FilterQuality.medium
          ..blendMode = BlendMode.src,
      );
    }
    final pic = rec.endRecording();
    final small = pic.toImageSync(n.round(), n.round());
    pic.dispose();
    return small;
  }

  Future<double?> meanOf(ui.Image small) async {
    final bd = await small.toByteData(format: ui.ImageByteFormat.rawRgba);
    small.dispose();
    if (bd == null) return null;
    var sum = 0;
    for (var i = 3; i < bd.lengthInBytes; i += 4) {
      sum += bd.getUint8(i);
    }
    return sum / (bd.lengthInBytes ~/ 4) / 255;
  }

  // Per frame: time and index of the mask image.
  final frameLog = <(int, int)>[];
  (int, int)? maskSize;
  final maskTimes = <int>[], tileTimes = <int>[];
  final shots = <ui.Image>[];
  List<ui.Image>? lastViz;
  _installFrameHook();
  _frameHook = (t) {
    final parts = _maskParts(paint);
    final viz = parts == null ? null : [for (final q in parts) q.$1];
    if (parts != null && !_sameImages(viz!, lastViz)) {
      lastViz = viz;
      if (parts.length == 1 && parts.single.$2 == _unitRect) {
        maskSize ??= (parts.single.$1.width, parts.single.$1.height);
      }
      maskTimes.add(t);
      shots.add(shot(parts));
    }
    frameLog.add((t, shots.length - 1));
  };
  var hiUpdates = 0;
  final closeTiles = listenTiles(c, (_) {
    hiUpdates++;
    tileTimes.add(_now());
  });
  final gPrev = _gen;
  // Time when each value was written to the document.
  final setAt = <(int, double)>[(_now(), v0)];
  c.read(isUserDraggingSliderProvider.notifier).set(true);
  final tDrag = _now();
  final sw = Stopwatch()..start();
  while (sw.elapsedMicroseconds < seconds * 1e6) {
    final v = ((v0 + (v1 - v0) * sw.elapsedMicroseconds / (seconds * 1e6)) * 100).round() / 100;
    if (v != setAt.last.$2) {
      set(v);
      setAt.add((_now(), v));
    }
    await SchedulerBinding.instance.endOfFrame;
    SchedulerBinding.instance.scheduleFrame();
  }
  final tEnd = _now();
  final previews = _gen - gPrev;
  await frames(3);
  _frameHook = null;
  closeTiles();
  final dragShots = shots.length;

  // Lookup table, still marked as dragging so that drawing is the same: at each position wait until
  // the mask hint has changed and then stayed for 500 ms.
  Future<void> maskSettled() async {
    final before = lastViz;
    var seen = before;
    var changed = false;
    final from = _now();
    var since = from;
    while (_now() - from < 8000000) {
      await frames(1);
      final parts = _maskParts(paint);
      final viz = parts == null ? <ui.Image>[] : [for (final q in parts) q.$1];
      if (!_sameImages(viz, seen)) {
        seen = viz;
        changed = true;
        since = _now();
      } else if (_now() - since > (changed ? 500000 : 1500000)) {
        break;
      }
    }
    lastViz = seen;
  }

  final table = <(double, ui.Image?)>[];
  for (var k = 0; k <= steps; k++) {
    final v = ((v0 + (v1 - v0) * k / steps) * 100).round() / 100;
    set(v);
    await maskSettled();
    final parts = _maskParts(paint);
    table.add((v, parts == null ? null : shot(parts)));
  }
  c.read(isUserDraggingSliderProvider.notifier).set(false);
  await sleep(1300);

  final means = <double?>[for (final s in shots.take(dragShots)) await meanOf(s)];
  final calib = <(double, double)>[];
  for (final (v, s) in table) {
    final m = s == null ? null : await meanOf(s);
    if (m != null) calib.add((v, m));
  }
  // Mean → value, only in monotonic parts of the table with enough difference between neighbors.
  double? valueOf(double m) {
    for (var k = 1; k < calib.length; k++) {
      final (va, ma) = calib[k - 1];
      final (vb, mb) = calib[k];
      if ((mb - ma).abs() < 0.002) continue;
      final f = (m - ma) / (mb - ma);
      if (f >= 0 && f <= 1) return va + (vb - va) * f;
    }
    return null;
  }

  // Time when a value was written to the document, linear between two writes.
  double? timeOf(double v) {
    for (var k = 1; k < setAt.length; k++) {
      final (ta, va) = setAt[k - 1];
      final (tb, vb) = setAt[k];
      if (v >= va && v <= vb) return vb == va ? tb.toDouble() : ta + (tb - ta) * (v - va) / (vb - va);
    }
    return null;
  }

  final lag = <double>[];
  for (final (t, i) in frameLog) {
    if (t < tDrag || t > tEnd || i < 0 || i >= means.length) continue;
    final shown = _rasterDoneOfFrameAt(t);
    final m = means[i];
    if (shown == null || m == null) continue;
    final v = valueOf(m);
    final at = v == null || v < v0 + 0.005 ? null : timeOf(v);
    if (at != null) lag.add((shown - at) / 1000);
  }
  final fs = frameStats(tDrag, tEnd);
  final vp = _vpBatches(tDrag, tEnd + 300000);
  // Restore the document by deleting this local adjustment.
  docs.apply((d) => d.removeLocal(id));
  _disarmTool(toolBefore);
  c.read(maskOverlayVisibleProvider.notifier).set(maskBefore);
  await sleep(300);
  return {
    'zoom': name, 'kind': kind, 'from': v0, 'to': v1, 'seconds': seconds,
    'valueSteps': setAt.length - 1, 'maskImages': dragShots, 'maskUpdatesPerSec': _r(dragShots / seconds),
    'valueToMask_p50': _r(_pct(lag, .5)), 'valueToMask_p90': _r(_pct(lag, .9)),
    'valueToMask_max': lag.isEmpty ? null : _r(lag.reduce(math.max)), 'samples': lag.length,
    'calib': [for (final (v, m) in calib) [v, double.parse(m.toStringAsFixed(4))]],
    'tileUpdates': hiUpdates, 'previewRenders': previews,
    ..._dragTimeline(tDrag, tEnd, maskSize, maskTimes, tileTimes),
    'build_p90': fs['build_p90'], 'raster_p90': fs['raster_p90'], 'total_p90': fs['total_p90'],
    'maxFrame': fs['maxFrame'], 'maxTotal': fs['maxTotal'], 'frames': fs['frames'],
    'vp': vp,
  };
});

// ---- Changing a painted stroke ----

/// Brush component whose strokes are changed: that of the first local adjustment with a brush.
/// Without any stroke, it first paints one across the middle of the photo.
Future<({NodeId local, BrushComponent brush})?> _restrokeTarget() async {
  final local = _brushLocal(0);
  if (local == null) return null;
  BrushComponent brush() =>
      c.read(documentProvider).doc!.localById(local)!.components.whereType<BrushComponent>().first;
  if (brush().strokes.isEmpty) {
    final SourceInfo(:width, :height) = c.read(documentProvider).doc!.source;
    final stroke = Stroke(
      id: NodeId.generate(NodeId.stroke),
      radius: 0.02 * width,
      points: StrokePoints.fromVecs([
        for (var k = 0; k <= 40; k++)
          Vec2(width * (0.3 + 0.01 * k), height * (0.5 + 0.03 * math.sin(2 * math.pi * k / 40))),
      ]),
    );
    c
        .read(documentProvider.notifier)
        .apply((d) => d.updateLocal(local, (l) => l.updateComponent(brush().id, (_) => brush().copyWith(strokes: [stroke]))));
    await _whenShown((d) => d.localById(local)?.componentById(brush().id) == brush());
  }
  return (local: local, brush: brush());
}

/// Number of strokes the preview has drawn on the coverage so far.
int _strokesDrawn() {
  final ex = c.read(viewportRenderProvider.notifier).debugExecutor; // ignore: invalid_use_of_visible_for_testing_member
  return ex?.debugStrokesDrawn ?? 0; // ignore: invalid_use_of_visible_for_testing_member
}

/// Positions of the points of [s] in the output, normalized to 0..1.
List<Offset> _strokeOnOutput(Stroke s) {
  final chain = c.read(documentProvider).doc!.chain, out = chain.sizeOf(GeoSpace.output);
  return [
    for (var i = 0; i < s.points.length; i++)
      if (chain.toOutput(Vec2(s.points.x(i), s.points.y(i))) case final o?) Offset(o.x / out.width, o.y / out.height),
  ];
}

/// At 1:1, moves the picture to where the strokes of [brush] are densest. Returns the visible area
/// in normalized output coordinates.
Future<Rect> _restrokeView(BrushComponent brush) async {
  final (tc, vp) = _viewer()!;
  final box = c.read(hiResDisplaySizeProvider)!, s = _oneToOne();
  final centers = [
    for (final stroke in brush.strokes)
      if (_strokeOnOutput(stroke) case final at when at.isNotEmpty) at.reduce((a, b) => a + b) / at.length.toDouble(),
  ];
  final mean = centers.reduce((a, b) => a + b) / centers.length.toDouble();
  final maxX = math.max(0.0, (box.width * s - vp.width) / 2), maxY = math.max(0.0, (box.height * s - vp.height) / 2);
  final pan = Offset(
    ((0.5 - mean.dx) * box.width * s).clamp(-maxX, maxX),
    ((0.5 - mean.dy) * box.height * s).clamp(-maxY, maxY),
  );
  tc.value = _zoomAbout(vp, s, pan: pan);
  await waitFor(_hiResReady, timeoutMs: 60000);
  await sleep(800);
  return Rect.fromCenter(
    center: Offset(0.5 - pan.dx / (box.width * s), 0.5 - pan.dy / (box.height * s)),
    width: vp.width / (box.width * s),
    height: vp.height / (box.height * s),
  );
}

/// Pauses for 3 s with the mask hint on, then drags a value for 2 s with one write per frame.
///
/// [what] is `amount` for comparison, `tolerance` for that of Auto Mask (the component must have
/// its parameters), or `last` / `middle` for the size of the last / middle stroke in [visible],
/// which is selected and goes 100 → 200 → 50 → 100 %, evenly in the logarithm and in steps of 1 %.
/// It ends at a value not used during the drag and is undone afterwards. Repetitions differ by a
/// thousandth, so that they do not hit the cache by content. `"s7RestrokeSelect": false` leaves the
/// stroke unselected, without its outline in the picture.
Future<Map<String, Object?>> s7Restroke(
  String zoom,
  String what,
  int rep, {
  required NodeId local,
  required BrushComponent brush,
  required List<int> visible,
}) => scenario('s7_restroke_${what}_${zoom}_$rep', () async {
  const seconds = 2.0;
  final fit = zoom.startsWith('fit'), tolerance = what == 'tolerance', amount = what == 'amount' || tolerance;
  if (visible.isEmpty) return {'error': 'no visible stroke'};
  if (what == 'middle' && visible.length < 2) return {'skipped': 'only one stroke'};
  final index = what == 'middle' ? visible[(visible.length - 1) ~/ 2] : visible.last;
  final stroke = brush.strokes[index];
  final docs = c.read(documentProvider.notifier);
  final toolBefore = c.read(developToolProvider), maskBefore = c.read(maskOverlayVisibleProvider);
  c.read(developToolProvider.notifier).set(DevelopTool.local);
  c.read(selectedLocalIdProvider.notifier).set(local);
  c.read(selectedComponentIdProvider.notifier).set(brush.id);
  c.read(maskOverlayVisibleProvider.notifier).set(true);
  final select = !amount && ((_cfg['s7RestrokeSelect'] as bool?) ?? true);
  await frames(2);
  if (select) c.read(strokeSelectionProvider.notifier).select(brush.id, stroke.id);
  await waitFor(() => _maskParts(null) != null, timeoutMs: 20000);
  await sleep(3000);
  if (!fit) await waitFor(_hiResReady, timeoutMs: 60000);

  /// The value being changed.
  double valueIn(EditDocument d) {
    final l = d.localById(local)!, comp = l.componentById(brush.id)! as BrushComponent;
    if (tolerance) return comp.refine!.tolerance;
    return amount ? l.amount : comp.strokeById(stroke.id)!.radius;
  }

  final off = 1 + rep / 1000;
  void set(double v) => tolerance
      ? docs.edit(
          (d) => d.updateLocal(
            local,
            (l) => l.updateComponent(brush.id, (c) => (c as BrushComponent).withRefine(_gateRefine(0.4 * v / off))),
          ),
          labelKeys: const ['local'],
        )
      : amount
      ? docs.edit((d) => d.updateLocal(local, (l) => l.copyWith(amount: v / off)), labelKeys: const ['local'])
      : LocalAdjustmentActions.reading(
          c.read,
        ).editStroke(local, brush.id, stroke.id, (s) => s.copyWith(radius: stroke.radius * v * off));

  /// Value at drag position [t] (0..1).
  double at(double t) {
    final x = t < 0.25 ? 4 * t : (t < 0.75 ? 2 - 4 * t : 4 * t - 4);
    return amount ? 0.6 + 0.4 * x : (100 * math.pow(2, x)).round() / 100;
  }

  List<ui.Image> maskNow() => [for (final (image, _) in _maskParts(null) ?? const <(ui.Image, Rect)>[]) image];
  final selected = c.read(strokeSelectionProvider).stroke?.id == stroke.id;
  final before = valueIn(c.read(documentProvider).doc!);
  final maskAt = <int>[], tilesAt = <int>[];
  var mask = maskNow();
  _installFrameHook();
  _frameHook = (t) {
    final now = maskNow();
    if (!_sameImages(now, mask)) maskAt.add(t);
    mask = now;
  };
  final closeTiles = listenTiles(c, (tiles) {
    if (tiles.isNotEmpty) tilesAt.add(_now());
  });
  final drawn0 = _strokesDrawn();
  var writes = 0;
  double? last;
  c.read(isUserDraggingSliderProvider.notifier).set(true);
  final tDrag = _now();
  final sw = Stopwatch()..start();
  while (sw.elapsedMicroseconds < seconds * 1e6) {
    final v = at(sw.elapsedMicroseconds / (seconds * 1e6));
    if (v != last) {
      set(v);
      last = v;
      writes++;
    }
    await SchedulerBinding.instance.endOfFrame;
    SchedulerBinding.instance.scheduleFrame();
  }
  final tUp = _now();
  final drawn = _strokesDrawn() - drawn0;
  _frameHook = null;
  closeTiles();
  set(amount ? 0.9 : 1.125);
  final end = valueIn(c.read(documentProvider).doc!);
  c.read(isUserDraggingSliderProvider.notifier).set(false);
  final shown = await _whenShown((d) => valueIn(d) == end, timeoutMs: 30000);
  if (!fit) await waitFor(_hiResReady, timeoutMs: 30000);
  final sharpMs = shown == 0 ? null : _msFrom(tUp, _now());
  await sleep(1300); // FrameTimings arrive in batches.
  final fs = frameStats(tDrag, tUp);

  docs.undo();
  final restored = await _whenShown((d) => valueIn(d) == before, timeoutMs: 30000) != 0;
  c.read(strokeSelectionProvider.notifier).close();
  _disarmTool(toolBefore);
  c.read(maskOverlayVisibleProvider.notifier).set(maskBefore);
  await sleep(300);

  final updates = [for (final t in fit ? _previewAt : tilesAt) if (t >= tDrag && t <= tUp) t];
  final edges = [tDrag, ...updates, tUp];
  final gaps = [for (var i = 1; i < edges.length; i++) (edges[i] - edges[i - 1]) / 1000];
  return {
    'zoom': zoom, 'what': what, 'rep': rep, 'strokes': brush.strokes.length, 'visibleStrokes': visible.length,
    'index': amount ? null : index, 'radius': amount ? null : _r(stroke.radius), 'selected': !amount && selected,
    'writes': writes, 'updates': updates.length, 'updatesPerSec': _r(updates.length / seconds),
    'firstUpdateMs': updates.isEmpty ? null : _msFrom(tDrag, updates.first), 'maxGapMs': _r(gaps.reduce(math.max)),
    'maskUpdatesPerSec': _r(maskAt.length / seconds),
    'strokesDrawn': drawn, 'strokesPerUpdate': updates.isEmpty ? null : _r(drawn / updates.length),
    'releaseToSharpMs': sharpMs, 'restored': restored,
    'build_p90': fs['build_p90'], 'raster_p90': fs['raster_p90'], 'total_p90': fs['total_p90'],
    'maxFrame': fs['maxFrame'], 'maxTotal': fs['maxTotal'], 'frames': fs['frames'],
  };
});

/// Runs the three kinds of [s7Restroke] [reps] times in rotating order, first at 1:1 and then in
/// fit view.
Future<void> _restrokeGroup(int reps, Future<void> Function(Future<Map<String, Object?>> Function() s) run) async {
  final target = await _restrokeTarget();
  if (target == null) return run(() async => {'scenario': 's7_restroke', 'error': 'no brush'});
  final (:local, :brush) = target;
  const kinds = ['amount', 'last', 'middle'];
  for (final zoom in const ['1to1', 'fit']) {
    final all = [for (var i = 0; i < brush.strokes.length; i++) i];
    var visible = all;
    if (zoom == '1to1') {
      final view = await _restrokeView(brush);
      visible = [for (final i in all) if (_strokeOnOutput(brush.strokes[i]).any(view.contains)) i];
    } else {
      _viewer()!.$1.value = Matrix4.identity();
      await sleep(1500);
    }
    for (var rep = 0; rep < reps; rep++) {
      for (var k = 0; k < kinds.length; k++) {
        await run(
          () => s7Restroke(zoom, kinds[(rep + k) % kinds.length], rep, local: local, brush: brush, visible: visible),
        );
        await sleep(800);
      }
    }
  }
}

// ---- Auto Mask ----

EdgeRefine _gateRefine(double tolerance) => EdgeRefine(tolerance: tolerance, edgeStrength: 0.5);

/// Adds the Auto Mask parameters (tolerance 0.15) to every brush component, or removes them, and
/// waits for the picture.
Future<void> _setGate(bool on) async {
  c.read(documentProvider.notifier).apply((d) {
    var next = d;
    for (final l in d.locals) {
      for (final b in l.components.whereType<BrushComponent>()) {
        next = next.updateLocal(
          l.id,
          (l) => l.updateComponent(b.id, (b) => (b as BrushComponent).withRefine(on ? _gateRefine(0.15) : null)),
        );
      }
    }
    return next;
  });
  final doc = c.read(documentProvider).doc;
  await _whenShown((d) => identical(d, doc));
  await sleep(1500);
}

/// Runs with Auto Mask off and on (`_nogate` / `_gate`), at 1:1 and in fit view: the first stroke
/// right after selecting (also with denoise), ready strokes, 10 quick strokes, dragging Amount and,
/// when on, tolerance, and scribbles of 500 and 2000 points.
///
/// Every row also records how often the level for reference colors was read back, and for how many
/// points a reference color was taken.
Future<void> _gateGroup(
  Future<void> Function() recenter,
  Future<void> Function(Future<Map<String, Object?>> Function() s) run,
) async {
  try {
    for (final on in [false, if (hasAutoMask) true]) {
      await _setGate(on);
      final tag = on ? '_gate' : '_nogate';
      Future<void> row(Future<Map<String, Object?>> Function() s) async {
        // ignore: invalid_use_of_visible_for_testing_member
        Map<String, int> now() => gateCounters(c.read(viewportRenderProvider.notifier).debugExecutor);
        final before = now();
        await run(() async => {...await s(), for (final e in now().entries) e.key: e.value - before[e.key]!});
        await sleep(1500);
      }

      for (final zoom in const ['1to1', 'fit']) {
        Future<void> view() async {
          if (zoom == '1to1') return recenter();
          _viewer()!.$1.value = Matrix4.identity();
          await sleep(1500);
        }

        await view();
        await row(() => s7Stroke(S7Tool.local, seconds: 2, span: 0.7, suffix: '_$zoom$tag'));
        final docs = c.read(documentProvider.notifier);
        docs.edit((d) => d.copyWith(develop: d.develop.copyWith(denoiseLuma: 40, denoiseColor: 40)), labelKeys: const ['denoise']);
        await sleep(3000);
        await row(() => s7Stroke(S7Tool.local, seconds: 2, span: 0.7, suffix: '_${zoom}_denoise$tag'));
        docs.edit((d) => d.copyWith(develop: d.develop.copyWith(denoiseLuma: 0, denoiseColor: 0)), labelKeys: const ['denoise']);
        await sleep(1500);
        await row(() => s7ReadyStrokes(suffix: '_ready_$zoom$tag'));
        await row(() => s7Multi(S7Tool.local, suffix: '_$zoom$tag'));
        for (final points in const [500, 2000]) {
          await row(() => s7LongStroke(S7Tool.local, zoom, points: points, suffix: tag));
        }
        final target = await _restrokeTarget();
        if (target == null) continue;
        final (:local, :brush) = target;
        if (zoom == '1to1') await _restrokeView(brush);
        final all = [for (var i = 0; i < brush.strokes.length; i++) i];
        for (final what in ['amount', if (on) 'tolerance']) {
          await row(() => s7Restroke('$zoom$tag', what, 0, local: local, brush: brush, visible: all));
        }
      }
    }
  } finally {
    await _setGate(false);
  }
}

// ---- Last hint before up against the final picture after the commit (screenshots) ----

/// Screenshot of the preview (physical pixels, RGBA).
const _unitRect = Rect.fromLTWH(0, 0, 1, 1);

bool _sameImages(List<ui.Image> a, List<ui.Image>? b) {
  if (b == null || a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (!identical(a[i], b[i])) return false;
  }
  return true;
}

/// Images of the current mask hint and the part of output space each covers (normalized to 0..1),
/// coarse before fine with the base first, or null when no hint shows.
///
/// The hint is in the viewport state (base `maskBase`, `liveMask` while painting; tiles
/// `maskTiles`, `liveMaskTiles` for those changed by the stroke). In older versions it is the
/// `maskViz` image of the overlay painter. Dynamic reads let one script compile for both.
List<(ui.Image, Rect)>? _maskParts(RenderCustomPaint? paint) {
  final dynamic st = c.read(viewportRenderProvider);
  try {
    if (st.maskLocal == null) return null;
    final base = (st.liveMask ?? st.maskBase) as ui.Image?;
    final tiles = <TileId, ui.Image>{
      ...(st.maskTiles as Map<TileId, ui.Image>),
      ...(st.liveMaskTiles as Map<TileId, ui.Image>),
    };
    final doc = c.read(debouncedDocumentProvider);
    if (doc == null) return null;
    final out = doc.chain.outputSize;
    final parts = <(ui.Image, Rect)>[if (base != null) (base, _unitRect)];
    final ids = tiles.keys.toList()..sort((a, b) => b.lod.compareTo(a.lod));
    for (final id in ids) {
      final r = TileLayer.output(out, id.lod).rectOf(id);
      final k = (1 << id.lod).toDouble();
      parts.add((
        tiles[id]!,
        Rect.fromLTWH(r.left * k / out.width, r.top * k / out.height, r.width * k / out.width, r.height * k / out.height),
      ));
    }
    return parts.isEmpty ? null : parts;
  } on NoSuchMethodError {
    final dynamic p = paint?.painter;
    final viz = p == null ? null : p.maskViz as ui.Image?;
    return viz == null ? null : [(viz, _unitRect)];
  }
}

/// Whether tiles of the mask hint are on screen; false for versions without them.
bool _maskTilesShown(ViewportRenderState s) {
  if (_noMaskApi) return false;
  try {
    final dynamic d = s;
    return (d.maskTiles as Map).isNotEmpty;
  } on NoSuchMethodError {
    _noMaskApi = true;
    return false;
  }
}

/// Whether the mask hint currently shows only its base; false for versions without this.
bool _maskWholeOf(ViewportRenderNotifier vpn) {
  if (_noMaskApi) return false;
  try {
    final dynamic d = vpn;
    return d.debugMaskWhole == true;
  } on NoSuchMethodError {
    _noMaskApi = true;
    return false;
  }
}

/// Whether the live tiles of the mask hint are all released; true for versions without them.
bool _noLiveMaskTiles(ViewportRenderState s) {
  final dynamic d = s;
  try {
    return (d.liveMaskTiles as Map).isEmpty;
  } on NoSuchMethodError {
    return true;
  }
}

/// Times of tile changes and mask hint changes from down to 300 ms after up when dragging a handle
/// (ms relative to down), the time between tile updates, which is about the time of each batch, and
/// when passes of the size of the base mask hint were submitted.
Map<String, Object?> _dragTimeline(int down, int up, (int, int)? maskSize, List<int> maskTimes, List<int> tileTimes) {
  final end = up + 300000;
  double rel(int t) => _r((t - down) / 1000);
  final tiles = [for (final t in tileTimes) if (t >= down && t <= end) t];
  final gaps = [for (var i = 1; i < tiles.length; i++) (tiles[i] - tiles[i - 1]) / 1000];
  final maskPasses = maskSize == null
      ? const <double>[]
      : [
          for (final e in _passes)
            if (e.$2 >= down && e.$2 <= end && e.$4 == maskSize.$1 && e.$5 == maskSize.$2 && e.$1 != 'wait') rel(e.$2),
        ];
  final other = [
    for (final e in _passes)
      if (e.$2 >= down && e.$2 <= end && e.$1 != 'wait' && !e.$1.startsWith('strokes') &&
          !(maskSize != null && e.$4 == maskSize.$1 && e.$5 == maskSize.$2))
        e,
  ];
  return {
    'tileShownMs': [for (final t in tiles) rel(t)],
    'tileGap_p50': _r(_pct(gaps, .5)), 'tileGap_p90': _r(_pct(gaps, .9)),
    'maskShownMs': [for (final t in maskTimes) if (t >= down && t <= end) rel(t)],
    'maskSize': maskSize == null ? null : [maskSize.$1, maskSize.$2],
    'maskPassMs': maskPasses,
    'otherPasses': other.length, 'otherPassMP': _r(other.fold<int>(0, (a, e) => a + e.$4 * e.$5) / 1e6),
  };
}

/// Batches of visible tiles and renders of the base mask hint in [from]..[to] (Timeline
/// microseconds) of the viewport timeline (`debugSelEvents`).
///
/// Events: `vb` a batch starts, `vbm` its mask tiles are done, `vbe` its effect tiles are done,
/// `vbx` it ends; `mb0` / `mb1` the base mask hint starts / is swapped in. Each batch has a line
/// with its start (ms relative to [from]), the time to its first pass, the mask part (ms, tiles
/// drawn / cached, passes), the effect part (likewise) and the rest. Empty for versions without
/// these events.
Map<String, Object?> _vpBatches(int from, int to) {
  final vpn = c.read(viewportRenderProvider.notifier);
  final off = _now() - monotonicNow().inMicroseconds;
  final ev = <(int, String)>[
    for (final e in vpn.debugSelEvents)
      if (e.$2.inMicroseconds + off >= from && e.$2.inMicroseconds + off <= to) (e.$2.inMicroseconds + off, e.$1),
  ];
  bool real(String what) => what != 'wait' && !what.startsWith('strokes');
  int passesIn(int a, int b) => _passes.where((p) => p.$2 >= a && p.$2 < b && real(p.$1)).length;
  int? firstPassIn(int a, int b) {
    int? best;
    for (final p in _passes) {
      if (p.$2 >= a && p.$2 < b && real(p.$1) && (best == null || p.$2 < best)) best = p.$2;
    }
    return best;
  }

  String ms(int a, int b) => ((b - a) / 1000).toStringAsFixed(1);
  String counts(String name) {
    final r = RegExp(r'r=(\d+)').firstMatch(name)?.group(1), h = RegExp(r'h=(\d+)').firstMatch(name)?.group(1);
    return 'r$r h$h';
  }

  final lines = <String>[];
  final maskPart = <double>[], effectPart = <double>[], whole = <double>[];
  int? b0, bm, be;
  String? head, mName, eName;
  for (final (t, name) in ev) {
    final w = name.split(' ').first;
    if (w == 'vb') {
      b0 = t;
      bm = be = null;
      mName = eName = null;
      head = name.substring(2).trim();
    } else if (w == 'vbm' && b0 != null) {
      bm = t;
      mName = name;
    } else if (w == 'vbe' && b0 != null) {
      be = t;
      eName = name;
    } else if (w == 'vbx' && b0 != null) {
      final s = b0, fp = firstPassIn(s, t);
      final mEnd = bm ?? s;
      final parts = <String>['@${ms(from, s)} [$head]', 'first ${fp == null ? '-' : ms(s, fp)}'];
      if (bm != null) {
        parts.add('mask ${ms(s, bm)} ${counts(mName!)} p${passesIn(s, bm)}');
        maskPart.add((bm - s) / 1000);
      }
      if (be != null) {
        parts.add('eff ${ms(mEnd, be)} ${counts(eName!)} p${passesIn(mEnd, be)}');
        effectPart.add((be - mEnd) / 1000);
      }
      parts.add('end ${ms(be ?? mEnd, t)} p${passesIn(be ?? mEnd, t)}');
      lines.add(parts.join(' | '));
      b0 = null;
    }
  }
  final wholes = <String>[];
  int? m0;
  for (final (t, name) in ev) {
    final w = name.split(' ').first;
    if (w == 'mb0') {
      m0 = t;
    } else if (w == 'mb1' && m0 != null) {
      wholes.add('@${ms(from, m0)} ${ms(m0, t)} p${passesIn(m0, t)}');
      whole.add((t - m0) / 1000);
      m0 = null;
    }
  }
  return {
    'batches': lines, 'batchMaskMs_p50': _r(_pct(maskPart, .5)), 'batchEffectMs_p50': _r(_pct(effectPart, .5)),
    'wholeMasks': wholes, 'wholeMaskMs_p50': _r(_pct(whole, .5)),
  };
}

/// Measures the base mask hint (`maskView`, a layer with a long edge of at most 1024 px): moves the
/// gradient by [k] steps, draws each, and records passes and time until a 1×1 readback. Also
/// measures the UI thread time to compute the content keys of the visible mask tiles once
/// (`DocRenderExecutor.tileKeys`, without rendering).
///
/// Uses the cache of the viewport with a separate executor, while idle after the drag, and only
/// with `"s7MaskProbe": true`.
Future<Map<String, Object?>> _wholeMaskProbe(NodeId id, NodeId comp, {int k = 8}) async {
  final shaders = c.read(shaderRegistryProvider).value;
  final src = c.read(previewSourceProvider);
  final d0 = c.read(documentProvider).doc;
  final g = d0?.localById(id)?.components.whereType<LinearGradientComponent>().firstOrNull;
  if (shaders == null || src == null || d0 == null || g == null) return {'error': 'not ready'};
  final ex = DocRenderExecutor(shaders, cache: c.read(renderCacheProvider));
  final tiles = c.read(viewportRenderProvider).tiles.keys.toList();
  final fineLod = tiles.isEmpty ? null : tiles.map((t) => t.lod).reduce(math.min);
  final visible = [for (final t in tiles) if (t.lod == fineLod) t];
  final passes = <int>[], ms = <double>[], submitMs = <double>[], keysMs = <double>[];
  for (var i = 1; i <= k; i++) {
    final dx = 3.0 * i;
    final d = d0.updateLocal(
      id,
      (l) => l.copyWith(components: [g.copyWith(start: g.start + Vec2(dx, 0), end: g.end + Vec2(dx, 0))]),
    );
    final p0 = _passes.length;
    final sw = Stopwatch()..start();
    final r = await ex.render(DocRenderRequest(
      document: d,
      purpose: DocPurpose.maskView,
      maskLocal: id,
      source: CanonicalSource(src, d.source),
      outputLod: wholeImageLod(d, DocPurpose.maskView, 1024),
      transient: true,
    ));
    submitMs.add(sw.elapsedMicroseconds / 1000);
    final rec = ui.PictureRecorder();
    ui.Canvas(rec).drawImageRect(r.image, const Rect.fromLTWH(0, 0, 1, 1), const Rect.fromLTWH(0, 0, 1, 1), Paint());
    final pic = rec.endRecording();
    final one = pic.toImageSync(1, 1);
    await one.toByteData();
    ms.add(sw.elapsedMicroseconds / 1000);
    passes.add(_passes.skip(p0).where((p) => p.$1 != 'wait' && !p.$1.startsWith('strokes')).length);
    one.dispose();
    pic.dispose();
    r.dispose();
    if (visible.isNotEmpty) {
      final kw = Stopwatch()..start();
      await ex.tileKeys(
        DocRenderRequest(
          document: d,
          purpose: DocPurpose.maskView,
          maskLocal: id,
          source: CanonicalSource(src, d.source),
          outputLod: fineLod!,
        ),
        visible,
      );
      keysMs.add(kw.elapsedMicroseconds / 1000);
    }
    await frames(2);
  }
  return {
    'passes': passes, 'ms': [for (final v in ms) _r(v)], 'submitMs': [for (final v in submitMs) _r(v)],
    'ms_p50': _r(_pct(ms, .5)), 'tileKeysMs': [for (final v in keysMs) _r(v)], 'visibleTiles': visible.length,
  };
}

Future<({Uint8List px, int w, int h})?> _grab(Rect global) async {
  final view = WidgetsBinding.instance.renderViews.first;
  final dpr = view.flutterView.devicePixelRatio;
  // ignore: invalid_use_of_protected_member
  final layer = view.layer;
  if (layer is! OffsetLayer) return null;
  final r = Rect.fromLTRB(
    (global.left * dpr).floorToDouble(), (global.top * dpr).floorToDouble(),
    (global.right * dpr).ceilToDouble(), (global.bottom * dpr).ceilToDouble(),
  );
  final img = await layer.toImage(r, pixelRatio: 1.0);
  final bd = await img.toByteData(format: ui.ImageByteFormat.rawRgba);
  final w = img.width, h = img.height;
  img.dispose();
  return bd == null ? null : (px: bd.buffer.asUint8List(), w: w, h: h);
}

/// Pixels that differ between two screenshots of the same size by more than [thr] in any channel,
/// without the circles in [skip] (cursor ring, source marker).
Uint8List _changed(Uint8List a, Uint8List b, int w, int h, List<(Offset, double)> skip, {int thr = 10}) {
  final m = Uint8List(w * h);
  for (var y = 0; y < h; y++) {
    for (var x = 0; x < w; x++) {
      final i = (y * w + x) * 4;
      var d = (a[i] - b[i]).abs();
      d = math.max(d, (a[i + 1] - b[i + 1]).abs());
      d = math.max(d, (a[i + 2] - b[i + 2]).abs());
      if (d > thr) m[y * w + x] = 1;
    }
  }
  for (final (c0, r) in skip) {
    final x0 = math.max(0, (c0.dx - r).floor()), x1 = math.min(w - 1, (c0.dx + r).ceil());
    final y0 = math.max(0, (c0.dy - r).floor()), y1 = math.min(h - 1, (c0.dy + r).ceil());
    for (var y = y0; y <= y1; y++) {
      for (var x = x0; x <= x1; x++) {
        final dx = x - c0.dx, dy = y - c0.dy;
        if (dx * dx + dy * dy <= r * r) m[y * w + x] = 0;
      }
    }
  }
  return m;
}

/// Distance to the closest set pixel of [m], as a two-pass 3-4 chamfer divided by 3 to give pixels.
Float32List _distanceTo(Uint8List m, int w, int h) {
  const inf = 1 << 28;
  final d = Int32List(w * h);
  for (var i = 0; i < d.length; i++) {
    d[i] = m[i] != 0 ? 0 : inf;
  }
  for (var y = 0; y < h; y++) {
    for (var x = 0; x < w; x++) {
      final i = y * w + x;
      var v = d[i];
      if (x > 0) v = math.min(v, d[i - 1] + 3);
      if (y > 0) {
        v = math.min(v, d[i - w] + 3);
        if (x > 0) v = math.min(v, d[i - w - 1] + 4);
        if (x < w - 1) v = math.min(v, d[i - w + 1] + 4);
      }
      d[i] = v;
    }
  }
  for (var y = h - 1; y >= 0; y--) {
    for (var x = w - 1; x >= 0; x--) {
      final i = y * w + x;
      var v = d[i];
      if (x < w - 1) v = math.min(v, d[i + 1] + 3);
      if (y < h - 1) {
        v = math.min(v, d[i + w] + 3);
        if (x < w - 1) v = math.min(v, d[i + w + 1] + 4);
        if (x > 0) v = math.min(v, d[i + w - 1] + 4);
      }
      d[i] = v;
    }
  }
  final out = Float32List(w * h);
  for (var i = 0; i < d.length; i++) {
    out[i] = d[i] >= inf ? 1e6 : d[i] / 3;
  }
  return out;
}

/// Compares the area of the hint [mh] with the final area [mf], and the screenshots [hint] and
/// [fin].
Map<String, Object?> _compare(Uint8List mh, Uint8List mf, Uint8List hint, Uint8List fin, int w, int h, double dpr) {
  var ah = 0, af = 0, inter = 0;
  var sxh = 0.0, syh = 0.0, sxf = 0.0, syf = 0.0;
  var maxDiff = 0, sumDiff = 0, big = 0;
  for (var y = 0; y < h; y++) {
    for (var x = 0; x < w; x++) {
      final i = y * w + x;
      final a = mh[i] != 0, b = mf[i] != 0;
      if (a) {
        ah++;
        sxh += x;
        syh += y;
      }
      if (b) {
        af++;
        sxf += x;
        syf += y;
      }
      if (a || b) {
        final k = i * 4;
        var d = (hint[k] - fin[k]).abs();
        d = math.max(d, (hint[k + 1] - fin[k + 1]).abs());
        d = math.max(d, (hint[k + 2] - fin[k + 2]).abs());
        if (a && b) inter++;
        maxDiff = math.max(maxDiff, d);
        sumDiff += d;
        if (d > 16) big++;
      }
    }
  }
  if (ah == 0 || af == 0) return {'hintPx': ah, 'finalPx': af, 'error': 'empty footprint'};
  final union = ah + af - inter;
  // Distance from pixels of one area to the other area. It is 0 inside, so only the parts that
  // stick out count.
  final dToF = _distanceTo(mf, w, h), dToH = _distanceTo(mh, w, h);
  final outH = <double>[], outF = <double>[];
  for (var i = 0; i < w * h; i++) {
    if (mh[i] != 0 && mf[i] == 0) outH.add(dToF[i]);
    if (mf[i] != 0 && mh[i] == 0) outF.add(dToH[i]);
  }
  double mx(List<double> v) => v.isEmpty ? 0 : v.reduce(math.max);
  final cx = sxh / ah - sxf / af, cy = syh / ah - syf / af;
  return {
    'hintPx': ah, 'finalPx': af, 'iou': _r(inter / union),
    // Position: distance between the centroids, and how far one area sticks out of the other
    // (physical pixels; ÷ dpr gives logical pixels).
    'centroidShiftPx': _r(math.sqrt(cx * cx + cy * cy)),
    'hintBeyondFinal_max': _r(mx(outH)), 'hintBeyondFinal_p95': _r(_pct(outH, .95)),
    'finalBeyondHint_max': _r(mx(outF)), 'finalBeyondHint_p95': _r(_pct(outF, .95)),
    // Color: difference per pixel between hint and final in levels (largest of the three channels),
    // in the union of both areas.
    'maxDiff': maxDiff, 'meanDiff': _r(sumDiff / union), 'over16Share': _r(big / union),
    'dpr': dpr,
  };
}

DocumentGeometry _diffGeometry(String g) => switch (g) {
  'straighten' => const DocumentGeometry(orient: OrientGeometry(straighten: 5)),
  'perspective' => const DocumentGeometry(
    perspective: PerspectiveParams(topLeftX: 0.08, topRightX: -0.08, topLeftY: 0.03, topRightY: 0.03),
  ),
  'lens' => const DocumentGeometry(
    lens: LensCorrectionParams(enabled: true, distortionEnabled: true, distortionK1: -0.12, distortionK2: 0.02),
  ),
  _ => DocumentGeometry.identity,
};

/// One geometry, tool and zoom: paint a stroke and hold it → screenshot of the hint; lift, wait for
/// the final picture → final screenshot; compare with the screenshot before down.
Future<Map<String, Object?>> _diffCase(String geom, S7Tool tool, bool oneToOne, EditDocument clean) async {
  final docs = c.read(documentProvider.notifier);
  docs.applyLoaded(clean.copyWith(geometry: _diffGeometry(geom)));
  await sleep(400);
  final v = _viewer();
  if (v == null) return {'error': 'no viewer'};
  final (tc, vp) = v;
  if (oneToOne) {
    final s = _oneToOne();
    final box = c.read(hiResDisplaySizeProvider)!;
    // Near the top left corner, where the local scale of lens and perspective differs most from the
    // center.
    final pan = Offset(math.max(0.0, (box.width * s - vp.width) / 2) * 0.8, math.max(0.0, (box.height * s - vp.height) / 2) * 0.8);
    tc.value = _zoomAbout(vp, s, pan: pan);
    await waitFor(_hiResReady, timeoutMs: 30000);
  } else {
    tc.value = Matrix4.identity();
  }
  await sleep(900);
  final arm = await _armTool(tool);
  if (arm == null) return {'error': 'overlay not found'};
  final maskBefore = c.read(maskOverlayVisibleProvider);
  c.read(maskOverlayVisibleProvider.notifier).set(true);
  final paint = arm.paint, area = arm.area, local = arm.local;
  const n = 120;
  Offset pos(int i) {
    final t = i / (n - 1);
    return Offset(area.left + area.width * (0.12 + 0.76 * t), area.top + area.height * (0.2 + 0.6 * t * t));
  }

  Offset? srcStart;
  if (!_paintsLocal(tool)) {
    _setSourceNear(paint, pos(0));
    await frames(3);
    final st = c.read(retouchToolProvider).source;
    final chain = c.read(documentProvider).doc!.chain;
    final o = st == null ? null : chain.toOutput(st);
    if (o != null) {
      final view = ViewTransform(outputSize: chain.sizeOf(GeoSpace.output), displaySize: paint.size);
      srcStart = paint.localToGlobal(view.outputToDisplay(o));
    }
  }
  await sleep(700);
  final docBefore = c.read(documentProvider).doc;
  final before = _paintsLocal(tool) ? _localStrokes(docBefore, local!) : _retouchCount(docBefore);
  bool has(EditDocument d) => (_paintsLocal(tool) ? _localStrokes(d, local!) : _retouchCount(d)) > before;
  final clip = area.inflate(30).intersect(_viewerGlobalRect()!);
  final s0 = await _grab(clip);
  ({Uint8List px, int w, int h})? sHint;
  final radius = switch (paint.painter) {
    final LocalMaskOverlayPainter p => p.paintRadius,
    final RetouchOverlayPainter p => p.radius,
    _ => 20.0,
  };
  final synth = await _synthStroke(pos, n, pointer: 11, beforeUp: () async {
    // Hold still, so that the hint gets the last points.
    await sleep(350);
    await frames(2);
    sHint = await _grab(clip);
  });
  await _whenShown(has, timeoutMs: 30000);
  // The hint is cleared: a retouch stroke is replaced by its result, a local brush by a mask that
  // contains the stroke.
  await waitFor(() {
    final p = paint.painter;
    // Normal rendering has replaced the live picture: live tiles, and the base and mask hint kept
    // after up, are released. Applies to local brush and retouch tools.
    if (p is LocalMaskOverlayPainter || p is RetouchOverlayPainter) {
      final s = c.read(viewportRenderProvider);
      return s.liveTiles.isEmpty && s.liveBase == null && s.liveMask == null && _noLiveMaskTiles(s);
    }
    return true;
  }, timeoutMs: 30000);
  await sleep(500);
  await frames(2);
  final sFin = await _grab(clip);
  c.read(maskOverlayVisibleProvider.notifier).set(maskBefore);
  _disarmTool(arm.toolBefore);
  final h0 = s0, hh = sHint, hf = sFin;
  if (h0 == null || hh == null || hf == null || hh.w != h0.w || hf.w != h0.w || hh.h != h0.h || hf.h != h0.h) {
    return {'geom': geom, 'tool': tool.name, 'zoom': oneToOne ? '1:1' : 'fit', 'error': 'grab failed'};
  }
  final dpr = WidgetsBinding.instance.renderViews.first.flutterView.devicePixelRatio;
  // Coordinates in the screenshot: global logical pixels → physical pixels − top left corner of the
  // screenshot.
  Offset inGrab(Offset g) => Offset(g.dx * dpr - (clip.left * dpr).floorToDouble(), g.dy * dpr - (clip.top * dpr).floorToDouble());
  // Radius in display coordinates → physical pixels on screen, as the overlay is below the zoom.
  final scale = _globalRectOf(paint).width / paint.size.width;
  // The cursor ring is drawn below the zoom, so its line width (1.2 display units) grows with it.
  // Exclude the whole ring, or its outer edge counts as a hint that sticks out of the final area.
  final rPx = (radius + 1.0) * scale * dpr + 6;
  final end = pos(n - 1);
  final skip = <(Offset, double)>[
    (inGrab(end), rPx),
    if (srcStart != null) ...[
      (inGrab(srcStart), rPx),
      (inGrab(srcStart + (end - pos(0))), rPx),
    ],
  ];
  final mh = _changed(hh.px, h0.px, h0.w, h0.h, skip), mf = _changed(hf.px, h0.px, h0.w, h0.h, skip);
  // Look only near the stroke (path extended by 1.5 times the radius + 14 px), as other parts of
  // the picture also change, such as the histogram and hints of other local adjustments.
  final band = Uint8List(h0.w * h0.h);
  final rb = radius * scale * dpr * 1.5 + 14;
  for (var i = 0; i < n; i++) {
    final c0 = inGrab(pos(i));
    final x0 = math.max(0, (c0.dx - rb).floor()), x1 = math.min(h0.w - 1, (c0.dx + rb).ceil());
    final y0 = math.max(0, (c0.dy - rb).floor()), y1 = math.min(h0.h - 1, (c0.dy + rb).ceil());
    for (var y = y0; y <= y1; y++) {
      for (var x = x0; x <= x1; x++) {
        final dx = x - c0.dx, dy = y - c0.dy;
        if (dx * dx + dy * dy <= rb * rb) band[y * h0.w + x] = 1;
      }
    }
  }
  for (var i = 0; i < band.length; i++) {
    if (band[i] == 0) {
      mh[i] = 0;
      mf[i] = 0;
    }
  }
  // `"s7DiffDump": true`: saves the three screenshots and both images of changed pixels (after
  // limiting the area) as raw bytes, for difference images on the host. The file name is
  // zoom_geometry_tool.
  if ((_cfg['s7DiffDump'] as bool?) ?? false) {
    final stem = p.join(_work, 'diff_${oneToOne ? 'one' : 'fit'}_${geom}_${tool.name}');
    File('${stem}_s0.rgba').writeAsBytesSync(h0.px);
    File('${stem}_hint.rgba').writeAsBytesSync(hh.px);
    File('${stem}_fin.rgba').writeAsBytesSync(hf.px);
    File('${stem}_mh.gray').writeAsBytesSync(mh);
    File('${stem}_mf.gray').writeAsBytesSync(mf);
    final endG = inGrab(end), startG = inGrab(pos(0));
    File('$stem.json').writeAsStringSync(jsonEncode({
      'w': h0.w, 'h': h0.h, 'dpr': dpr, 'radiusPx': radius * scale * dpr, 'bandPx': rb,
      'start': [startG.dx, startG.dy], 'end': [endG.dx, endG.dy],
      'path': [for (var i = 0; i < n; i += 4) [inGrab(pos(i)).dx, inGrab(pos(i)).dy]],
    }));
  }
  return {
    'geom': geom, 'tool': tool.name, 'zoom': oneToOne ? '1:1' : 'fit',
    'grab': '${h0.w}x${h0.h}', 'radiusPx': _r(radius * scale * dpr), 'bandPx': _r(rb), 'strokeMs': ((synth.up - synth.down) / 1000).round(),
    ..._compare(mh, mf, hh.px, hf.px, h0.w, h0.h, dpr),
  };
}

Future<void> s7Diff(String label) async {
  final clean = c.read(documentProvider).doc!;
  for (final oneToOne in [false, true]) {
    for (final geom in ['none', 'straighten', 'perspective', 'lens']) {
      for (final tool in [S7Tool.local, S7Tool.clone, S7Tool.heal]) {
        final only = ((_cfg['s7DiffCases'] as String?) ?? '').split(',').where((e) => e.isNotEmpty).toSet();
        if (only.isNotEmpty && !only.contains('${oneToOne ? 'one' : 'fit'}/${tool.name}')) continue;
        try {
          out({'n': label, 'scenario': 's7_diff', ...await _diffCase(geom, tool, oneToOne, clean)});
        } catch (e, st) {
          out({'n': label, 'scenario': 's7_diff', 'geom': geom, 'tool': tool.name, 'error': '$e', 'stack': '$st'.split('\n').take(4).join(' | ')});
        }
      }
    }
  }
  c.read(documentProvider.notifier).applyLoaded(clean);
  await sleep(500);
}

// ---- Entry ----

/// Pans in small steps at 1:1 and paints a few strokes at each of [places] places (`"s7Only":
/// "hold"`), to see how much committed coverage the cache holds for the component that the brush
/// tool points at (`TileCache.heldCoverageBytes`).
///
/// At each place it waits until the view is sharp and the session is ready (at most [readyMs]),
/// then paints [per] strokes.
Future<Map<String, Object?>> s7StepPanHold({int places = 14, int per = 3, int readyMs = 8000}) =>
    scenario('s7_step_pan_hold_x$places', () async {
      final (tc, vp) = _viewer()!;
      final s = _oneToOne();
      final arm = await _armTool(S7Tool.local);
      if (arm == null) return {'error': 'overlay not found'};
      final paint = arm.paint, local = arm.local;
      final box = c.read(hiResDisplaySizeProvider)!;
      final mx = math.max(0.0, (box.width * s - vp.width) / 2);
      // A step is a fifth of the viewport, so neighboring places overlap for the most part; stops
      // at the farthest position.
      final step = math.min(vp.width * 0.2, mx <= 0 ? 0.0 : 2 * mx / (places - 1));
      final vpn = c.read(viewportRenderProvider.notifier);
      final cache = c.read(renderCacheProvider);
      double mb(int b) => _r(b / (1 << 20));
      const n = 24;
      final held = <double>[], coverage = <double>[], total = <double>[];
      final readyAt = <bool>[], traces = <int>[];
      final readyWait = <int>[], readyAtStroke = <bool>[], unpinnedAtStroke = <int?>[];
      var pointer = 60;
      for (var k = 0; k < places; k++) {
        tc.value = _zoomAbout(vp, s, pan: Offset((-mx + step * k).clamp(-mx, mx), 0));
        await waitFor(_hiResReady, timeoutMs: 30000);
        final w0 = _now();
        await waitFor(() => vpn.debugLiveReady, timeoutMs: readyMs);
        readyWait.add(((_now() - w0) / 1000).round());
        readyAt.add(vpn.debugLiveReady);
        final area = _globalRectOf(paint).intersect(_viewerGlobalRect()!).deflate(40);
        final trace0 = vpn.debugTraceFrames;
        for (var j = 0; j < per; j++) {
          final before = _localStrokes(c.read(documentProvider).doc, local!);
          bool has(EditDocument d) => _localStrokes(d, local) > before;
          final y = area.top + area.height * (0.3 + 0.2 * j);
          Offset pos(int i) => Offset(area.left + area.width * (0.3 + 0.4 * i / (n - 1)), y);
          readyAtStroke.add(vpn.debugLiveReady);
          unpinnedAtStroke.add(_unpinned()?.first);
          await _synthStroke(pos, n, pointer: pointer++);
          await _whenShown(has, timeoutMs: 30000);
          await frames(4);
        }
        traces.add(vpn.debugTraceFrames - trace0);
        held.add(mb(cache.heldCoverageBytes));
        coverage.add(mb(cache.bytesOf(CacheKind.coverage)));
        total.add(mb(cache.bytes));
      }
      _disarmTool(arm.toolBefore);
      return {
        'places': places, 'strokesPerPlace': per, 'stepPx': _r(step),
        // After the strokes of each place: held coverage, total coverage and total cache (MB).
        'heldMbAt': held, 'coverageMbAt': coverage, 'cacheMbAt': total,
        'heldMb_max': held.isEmpty ? null : held.reduce(math.max),
        'heldMb_last': held.isEmpty ? null : held.last,
        // Whether the session was ready before the strokes of each place, and how many trace frames
        // they had.
        'readyBeforeStrokes': readyAt, 'traceFrames': traces,
        // Wait for a ready session at each place (ms), and for each stroke whether it was ready at
        // down and how many targets had missing checkpoints. From the second stroke of a place on
        // there is no wait; it starts 4 frames after the previous one is on screen.
        'readyWaitMsAt': readyWait, 'readyAtStrokes': readyAtStroke, 'unpinnedAtStrokes': unpinnedAtStroke,
      };
    });

Future<void> runS7(String label) async {
  if (label == 'empty') return;
  // `"s7TipMargin": 256`: margin of the block of committed coverage that the live session prepares
  // around the tip, in canonical layer pixels (LiveSession.kTipMargin by default).
  final tip = _cfg['s7TipMargin'] as int?;
  if (tip != null) LiveSession.debugTipMargin = tip;
  // `"s7KeptCheck": true`: also checks the images kept by the live session for rasterization
  // failure on Impeller, where this is off by default (`LiveSession.checkKeptOnImpeller`), to
  // measure the cost of the check.
  LiveSession.checkKeptOnImpeller = (_cfg['s7KeptCheck'] as bool?) ?? false;
  // `"s7SkipKeptCheck": true`: skips this check on every backend; on Skia it is on by default.
  LiveSession.debugSkipKeptCheck = (_cfg['s7SkipKeptCheck'] as bool?) ?? false;
  // `"s7SkipFrameInputs": true`: only drops the intermediate images of patches; kept images and
  // patches are still checked.
  LiveSession.debugSkipFrameInputs = (_cfg['s7SkipFrameInputs'] as bool?) ?? false;
  // `"spotWholeLayer": false` forces the search of spot heal to run by region, true by whole layer;
  // by default the rule decides. Compares both paths in the app.
  setSpotWholeLayer(_cfg['spotWholeLayer'] as bool?);
  // `"s7Mask": false`: turns the mask hint off in the brush scenarios (default of the app: on), to
  // compare the same strokes with and without it.
  final mask = _cfg['s7Mask'] as bool?;
  if (mask != null) c.read(maskOverlayVisibleProvider.notifier).set(mask);
  Future<void> run(Future<Map<String, Object?>> Function() s) async {
    try {
      out({'n': label, ...await s(), ...?cacheStats(c)});
    } catch (e, st) {
      out({'n': label, 'error': '$e', 'stack': '$st'.split('\n').take(6).join(' | ')});
    }
  }

  if (_s7Only.contains('diff')) {
    await s7Diff(label);
    return;
  }
  if (_s7Geom == 'persp' || _s7Geom == 'lens') {
    // Spot heal with geometry correction (`spotgeom`): perspective (vertical and horizontal 25) or
    // lens distortion correction (k1 = −0.08) instead of rotation + straighten.
    await run(() => scenario('5_geometry_$_s7Geom', () async {
      final g0 = _gen;
      c.read(documentProvider.notifier).apply(
        (d) => d.copyWith(
          geometry: _s7Geom == 'persp'
              ? d.geometry.copyWith(perspective: PerspectiveParams.fromKeystone(vertical: 25, horizontal: 25))
              : d.geometry.copyWith(lens: const LensCorrectionParams(distortionEnabled: true, distortionK1: -0.08)),
        ),
      );
      return {'commitToPreviewMs': await nextPreview(g0)};
    }));
  } else if (_s7Geom != 'none') {
    await run(s5RotateStraighten);
  }
  await run(s2ZoomPan);
  final (tc, vp) = _viewer()!;
  final s = _oneToOne();
  Future<void> recenter() async {
    tc.value = _zoomAbout(vp, s);
    await waitFor(_hiResReady, timeoutMs: 60000);
    await sleep(800);
  }

  if (_s7Has('pan')) await run(sPanNew);
  await recenter();
  if (_recScenes.isNotEmpty) {
    await runRec(tc, vp, s, recenter);
    return;
  }
  if (_s7Only.contains('maskshot')) {
    // Mask hint for comparing versions: one screenshot at 1:1 and one at maximum zoom.
    await run(() => s7MaskShot('1to1'));
    tc.value = _zoomAbout(vp, 8.0);
    await waitFor(_hiResReady, timeoutMs: 60000);
    await sleep(800);
    await run(() => s7MaskShot('max'));
    await recenter();
  }
  if (_s7Only.contains('spot')) {
    // Spot heal with the usual stroke at 1:1. The default set runs it after local brush, clone and
    // heal; here it runs alone.
    await run(() => s7SpotStroke('_1to1', seconds: 0.5));
    await sleep(1500);
  }
  if (_s7Only.contains('spotmax')) {
    // At the maximum zoom of the preview (8×, limit of `PreviewZoomView`) with a radius of at most
    // 8 C pixels, where the search frame is full size: a short stroke of 4 radii, like removing a
    // speck of dust, and a usual one (0.5 s, 0.15 of the width).
    tc.value = _zoomAbout(vp, 8.0);
    await waitFor(_hiResReady, timeoutMs: 60000);
    await sleep(800);
    await run(() => s7SpotStroke('_max_short', seconds: 0.15, shortRadii: 4, maxRadiusC: 8));
    await sleep(1500);
    await run(() => s7SpotStroke('_max', seconds: 0.5, maxRadiusC: 8));
    await sleep(1500);
    await recenter();
  }
  if (_s7Only.contains('spotdrag')) {
    // Drag exposure right after up of a spot heal, compared with a drag without a pending search
    // (1:1).
    await run(s7SpotDrag);
    await sleep(1500);
  }
  if (_s7Only.contains('spot5')) {
    // 5 quick spot heal strokes at 1:1.
    await run(s7Spot5);
    await sleep(1500);
  }
  if (_s7Only.contains('spotgeom')) {
    // Spot heal with geometry correction at 1:1 and at 4×, where the frame lies between the reduced
    // image at hand and full size: 5 taps and 5 strokes of 0.5 s each.
    for (final (tag, zoom) in [('1to1', 0.0), ('x4', 4.0)]) {
      tc.value = _zoomAbout(vp, zoom == 0 ? s : zoom);
      await waitFor(_hiResReady, timeoutMs: 60000);
      await sleep(800);
      await run(() => s7SpotGeom('${tag}_tap', seconds: 0.1));
      await sleep(1500);
      await run(() => s7SpotGeom('${tag}_05s', seconds: 0.5));
      await sleep(1500);
    }
    await recenter();
  }
  if (_s7Only.contains('m3inv')) {
    await recenter();
    await run(() => s7InvertThenReady());
    await sleep(1500);
  }
  if (_s7Only.contains('resize')) {
    await recenter();
    await _resizeGroup('1to1', run);
    tc.value = Matrix4.identity();
    await sleep(1500);
    await _resizeGroup('fit', run);
    await recenter();
  }
  if (_s7Only.contains('long')) {
    await recenter();
    await _longGroup(label, '1to1', run);
    tc.value = Matrix4.identity();
    await sleep(1500);
    await _longGroup(label, 'fit', run);
    await recenter();
  }
  if (_s7Only.contains('gate')) {
    await _gateGroup(recenter, run);
    await recenter();
  }
  if (_s7Only.contains('restroke')) {
    await _restrokeGroup((_cfg['s7RestrokeReps'] as int?) ?? 3, run);
    await recenter();
  }
  if (_s7Only.contains('rel')) {
    // Probe at up: whether the picture shows the stroke. First at 1:1, with a second stroke during
    // promotion, then in fit view, with the mask hint off / on, `"s7RelReps"` times each (5 by
    // default).
    final reps = (_cfg['s7RelReps'] as int?) ?? 5;
    for (final mask in const [false, true]) {
      for (var rep = 0; rep < reps; rep++) {
        await run(() => s7ReleaseProbe('1to1', mask, rep));
        await sleep(1200);
      }
    }
    for (final gap in const [0, 30]) {
      for (var rep = 0; rep < 2; rep++) {
        await run(() => s7ReleaseProbe('1to1', false, rep, secondAfterMs: gap));
        await sleep(1500);
      }
    }
    tc.value = Matrix4.identity();
    await sleep(1500);
    for (final mask in const [false, true]) {
      for (var rep = 0; rep < reps; rep++) {
        await run(() => s7ReleaseProbe('fit', mask, rep));
        await sleep(1200);
      }
    }
    for (var rep = 0; rep < 2; rep++) {
      await run(() => s7ReleaseProbe('fit', false, rep, secondAfterMs: 0));
      await sleep(1500);
    }
    // A second stroke while the coverage is being stored (60 / 90 ms after up), and three taps in a
    // row. At the end, so that the order of the earlier runs stays the same.
    await recenter();
    for (final gap in const [60, 90]) {
      for (var rep = 0; rep < 2; rep++) {
        await run(() => s7ReleaseProbe('1to1', false, rep, secondAfterMs: gap));
        await sleep(1500);
      }
    }
    for (var rep = 0; rep < 2; rep++) {
      await run(() => s7TripleTap(rep));
      await sleep(1500);
    }
    return;
  }
  if (_s7Has('stroke')) {
    await run(() => s7Stroke(S7Tool.local, seconds: 2, span: 0.7));
    await sleep(1500);
    await run(() => s7Stroke(S7Tool.clone, seconds: 2, span: 0.7));
    await sleep(1500);
    await run(() => s7Stroke(S7Tool.heal, seconds: 1, span: 0.35));
    await sleep(1500);
    await run(() => s7Stroke(S7Tool.spotHeal, seconds: 0.5, span: 0.15));
    await sleep(1500);
  }
  if (_s7Has('afterpan')) {
    await run(s7StrokeAfterPan);
    await recenter();
  }
  if (_s7Only.contains('hold')) {
    await run(s7StepPanHold);
    await recenter();
  }
  if (_s7Has('gradient')) {
    await run(() => s7Gradient('1to1'));
    await sleep(1000);
  }
  if (_s7Only.contains('range')) {
    for (final kind in const ['lum', 'color1', 'color4']) {
      await run(() => s7Range('1to1', kind));
      await sleep(1000);
    }
  }
  if (_s7Has('coarse')) {
    await recenter();
    await run(s7CoarseFirstStep);
    await recenter();
  }
  if (_s7Has('multi')) {
    await run(() => s7Multi(S7Tool.local));
    await sleep(1500);
    await run(() => s7Multi(S7Tool.clone));
    await sleep(1500);
  }
  if (_s7Has('undo')) {
    await run(s7HoldUndo);
    await sleep(1000);
  }
  if (_s7Has('ready')) {
    // Settled strokes at 1:1: wait for a ready session after selecting, 8 strokes per run
    // (s7ReadyStrokes).
    await recenter();
    if (_s7OverLocals > 0) out({'n': label, 'event': 'overLocals', 'view': '1to1', ...await _overReadyPath()});
    await run(() => s7ReadyStrokes(suffix: '_ready'));
    await sleep(1500);
  }
  if (_s7Has('clone')) {
    // Clone at 1:1: the first stroke after setting the source, whose offset is known only at down,
    // so nothing can be prepared (for the record only); 8 ready strokes with a known offset; quick
    // strokes. Strokes right after panning are a separate group (`clonepan`).
    await recenter();
    await run(() => s7Stroke(S7Tool.clone, seconds: 2, span: 0.7, suffix: '_sampled'));
    await sleep(1500);
    await run(() => s7ReadyStrokes(suffix: '_ready', tool: S7Tool.clone));
    await sleep(1500);
    await run(() => s7Multi(S7Tool.clone, suffix: '_aligned', sample: false));
    await sleep(1500);
  }
  if (_s7Has('clonepan')) {
    await recenter();
    await run(() => s7Stroke(S7Tool.clone, seconds: 1, span: 0.35, suffix: '_sampled_pan'));
    await sleep(1500);
    await run(() => s7StrokeAfterPan(tool: S7Tool.clone));
    await recenter();
  }
  if (_s7Has('heal')) {
    // Heal at 1:1, as for clone: the first stroke after setting the source, whose session opens at
    // down; 8 ready strokes with a known offset; quick strokes. The result does not update every
    // frame: a trace comes first, and each finished result replaces it (`realUpdateGap_*` is the
    // time between updates). In versions without a live session for heal, these rows measure the
    // hint of the overlay.
    await recenter();
    await run(() => s7Stroke(S7Tool.heal, seconds: 2, span: 0.7, suffix: '_sampled'));
    await sleep(1500);
    await run(() => s7ReadyStrokes(suffix: '_ready', tool: S7Tool.heal));
    await sleep(1500);
    await run(() => s7Multi(S7Tool.heal, suffix: '_aligned', sample: false));
    await sleep(1500);
  }
  if (_s7Has('healpan')) {
    await recenter();
    await run(() => s7Stroke(S7Tool.heal, seconds: 1, span: 0.35, suffix: '_sampled_pan'));
    await sleep(1500);
    await run(() => s7StrokeAfterPan(tool: S7Tool.heal));
    await recenter();
  }
  if (_s7Has('history')) {
    // History brush at 1:1: the first stroke after selecting, whose session may still be preparing
    // at down; 8 ready strokes; 10 quick strokes.
    await recenter();
    await run(() => s7Stroke(S7Tool.history, seconds: 2, span: 0.7, suffix: '_first'));
    await sleep(1500);
    await run(() => s7ReadyStrokes(suffix: '_ready', tool: S7Tool.history));
    await sleep(1500);
    await run(() => s7Multi(S7Tool.history, suffix: '_x', sample: false));
    await sleep(1500);
  }
  if (_s7Has('restore')) {
    await recenter();
    await _restore1to1(label, run);
  }
  if (_s7Has('prep')) {
    // Where the UI thread spends its time: runs quick strokes, holding undo and continuous panning
    // once more with the profiler on. Their latency values are not a baseline.
    await _setProfiler(true);
    await run(() => s7Multi(S7Tool.local));
    await sleep(1500);
    await run(s7HoldUndo);
    await sleep(1000);
    await run(s7PanProfile);
    await _setProfiler(false);
    await sleep(800);
  }
  // Back to fit view: dragging a gradient, undo / redo (scenario 6).
  tc.value = Matrix4.identity();
  await sleep(1200);
  if (_s7Only.contains('spot')) {
    // Spot heal in fit view.
    await sleep(1200);
    await run(() => s7SpotStroke('_fit', seconds: 0.5));
    await sleep(1500);
  }
  if (_s7Only.contains('range')) {
    for (final kind in const ['lum', 'color1', 'color4']) {
      await run(() => s7Range('fit', kind));
      await sleep(1000);
    }
  }
  if (_s7Has('fit')) {
    await run(() => s7Gradient('fit'));
    await sleep(800);
    await run(() => s7Stroke(S7Tool.local, seconds: 2, span: 0.7));
    await sleep(1200);
    await run(s6UndoRedo);
  }
  if (_s7Has('fitb')) {
    // Cost per frame in fit view by part, two alternating runs each.
    await sleep(1200);
    await run(s7FitProbes);
    for (var rep = 0; rep < 2; rep++) {
      for (final mask in [true, false]) {
        for (final v in (_cfg['s7FitVariants'] as String? ?? (mask ? 'n,nx,na,lf' : 'n,na,lf')).split(',')) {
          await run(() => s7FitVariant(mask, v));
          await sleep(1200);
        }
      }
    }
    await run(s7FitProbes);
  }
  if (_s7Has('fitprep')) {
    await sleep(1200);
    for (var rep = 0; rep < 3; rep++) {
      await run(s7FitPrepOccupancy);
      await sleep(1500);
    }
  }
  if (_s7Has('ready')) {
    // Fit view: settled strokes with a ready session, and quick strokes (down → first frame of
    // strokes 2–10, for the record only).
    await sleep(1200);
    if (_s7OverLocals > 0) out({'n': label, 'event': 'overLocals', 'view': 'fit', ...await _overReadyPath()});
    await run(() => s7ReadyStrokes(suffix: '_ready_fit'));
    await sleep(1500);
    await run(() => s7Multi(S7Tool.local, suffix: '_fit'));
    await sleep(1500);
  }
  if (_s7Has('clone')) {
    // Clone in fit view.
    await sleep(1200);
    await run(() => s7Stroke(S7Tool.clone, seconds: 2, span: 0.7, suffix: '_sampled_fit'));
    await sleep(1500);
    await run(() => s7ReadyStrokes(suffix: '_ready_fit', tool: S7Tool.clone));
    await sleep(1500);
    await run(() => s7Multi(S7Tool.clone, suffix: '_aligned_fit', sample: false));
    await sleep(1500);
  }
  if (_s7Has('heal')) {
    // Heal in fit view.
    await sleep(1200);
    await run(() => s7Stroke(S7Tool.heal, seconds: 2, span: 0.7, suffix: '_sampled_fit'));
    await sleep(1500);
    await run(() => s7ReadyStrokes(suffix: '_ready_fit', tool: S7Tool.heal));
    await sleep(1500);
    await run(() => s7Multi(S7Tool.heal, suffix: '_aligned_fit', sample: false));
    await sleep(1500);
  }
  if (_s7Has('history')) {
    // History brush in fit view.
    await sleep(1200);
    await run(() => s7Stroke(S7Tool.history, seconds: 2, span: 0.7, suffix: '_first_fit'));
    await sleep(1500);
    await run(() => s7ReadyStrokes(suffix: '_ready_fit', tool: S7Tool.history));
    await sleep(1500);
    await run(() => s7Multi(S7Tool.history, suffix: '_x_fit', sample: false));
    await sleep(1500);
  }
  if (_s7Has('restore')) {
    await sleep(1200);
    await _restoreFit(label, run);
  }
}
