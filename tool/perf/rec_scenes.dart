part of 's8_perf_main.dart';

// ---- Screen recordings and frame grabs (`"rec": "d3,d9,d10,d12,d13,cur"`) ----
//
// Each scene is set up first (document, zoom, tool). On a phone it then writes `rec_ready_<scene>`
// and waits until the host has started screenrecord and written `rec_go_<scene>`; Windows does not
// wait. The input is the synthetic events of the perf scripts.
//
// A frame callback grabs the preview area at fixed moments:
// - Strokes: before the down event, frames 1–3 after it, +100 ms, the frame in which the real
//   result replaces the trace and the trace frame before it, every [_Rec.everyMs] while painting,
//   before the up event, frame 1 and +100 / 300 / 500 / 700 / 1000 ms after it, the frame whose
//   document first contains the stroke, and once idle.
// - Dragging and panning: at the start, every 100 ms, and after the stop as above.
//
// Every grab is saved at half resolution, once with the pointer marker (root layer) and, when the
// layer of the preview is found, once without. The end writes `rec/<scene>/frames/*.png` and
// `timeline.json`, with the times of events and grabs.
//
// The pointer marker is drawn only while recording: a filled circle on down, a short trail on move,
// and a hollow circle for 300 ms after up. A line in the top right corner shows the scene name, the
// milliseconds since down and the state.

final Set<String> _recScenes = ((_cfg['rec'] as String?) ?? '').split(',').where((e) => e.isNotEmpty).toSet();

/// Called by [_synthStroke] before it sends an event of the synthetic pointer, with down / move /
/// up and the position in global logical pixels.
void Function(String phase, Offset pos)? _recPointer;

typedef _Shot = ({Uint8List px, int w, int h});

class _Rec {
  _Rec(this.name) : t0 = _now();

  final String name;
  final int t0;

  /// Interval between grabs while painting, in milliseconds.
  int everyMs = 250;

  /// Whether to grab the whole window, for toasts and the settings page outside the preview. There
  /// is then no grab without the marker.
  bool fullWindow = false;
  final events = <Map<String, Object?>>[];
  final _shots = <({String label, int t, String state, Future<_Shot?> marked, Future<_Shot?> clean})>[];
  final _due = <(int, String)>[];
  int _framesAfter = -1;
  String _frameTag = '';
  int? _downAt, _upAt, _lastEvery;
  bool _down = false;
  String state = 'still';
  Object? _shownDoc;
  bool _shownAfterUp = false, _stillAfterUp = false;

  /// Trace frames while painting; only the last one is kept when the real result replaces it.
  int _traceShots = 0;

  int ms(int t) => ((t - t0) / 1000).round();

  void event(String e) => events.add({'t': ms(_now()), 'e': e});

  void shot(String label) {
    final r = fullWindow ? Offset.zero & WidgetsBinding.instance.renderViews.first.size : _viewerGlobalRect();
    if (r == null) return;
    final t = _now();
    Future<_Shot?> safe(Future<_Shot?> Function() f) => f().catchError((Object e) {
      event('shot failed: $e');
      return null;
    });
    _shots.add((
      label: label,
      t: t,
      state: state,
      marked: safe(() => _recGrab(r, 0.5)),
      clean: fullWindow ? Future<_Shot?>.value() : safe(() => _recGrabClean(r, 0.5)),
    ));
  }

  void pointer(String phase, Offset pos) {
    _recMarks.value = _recMarks.value.next(phase, pos, _now());
    switch (phase) {
      case 'down':
        shot('pre-down');
        event('down');
        _down = true;
        _downAt = _now();
        _lastEvery = _downAt;
        _framesAfter = 0;
        _frameTag = 'down';
        _due.add((_downAt! + 100000, 'down+100ms'));
        _shownAfterUp = false;
        _stillAfterUp = false;
      case 'up':
        shot('pre-up');
        event('up');
        _down = false;
        _upAt = _now();
        _framesAfter = 0;
        _frameTag = 'up';
        for (final d in const [100, 300, 500, 700, 1000]) {
          _due.add((_upAt! + d * 1000, 'up+${d}ms'));
        }
        _shownDoc = c.read(viewportRenderProvider).shownDoc;
    }
  }

  /// Marks the start of a drag or pan without a pointer.
  void begin(String what) {
    shot('pre-$what');
    event('$what-start');
    _down = true;
    _downAt = _now();
    _lastEvery = _downAt;
  }

  void end(String what) {
    event('$what-stop');
    shot('$what-stop');
    _down = false;
    _upAt = _now();
    _shownDoc = c.read(viewportRenderProvider).shownDoc;
    _shownAfterUp = false;
    _stillAfterUp = false;
    for (final d in const [100, 300, 500, 700, 1000]) {
      _due.add((_upAt! + d * 1000, '$what+${d}ms'));
    }
  }

  void onFrame(int t) {
    final st = c.read(viewportRenderProvider);
    final vpn = c.read(viewportRenderProvider.notifier);
    final live = st.liveTiles.isNotEmpty || st.liveBase != null;
    final next = st.liveTraces.isNotEmpty
        ? 'trace'
        : live
        ? 'real'
        // ignore: invalid_use_of_visible_for_testing_member
        : vpn.debugIdle
        ? 'still'
        : 'busy';
    if (next != state) {
      event('state $next');
      if (state == 'trace' && next == 'real') {
        state = next;
        shot('trace->real');
      }
      state = next;
    }
    if (state == 'trace' && _down && _traceShots < 6) {
      _traceShots++;
      shot('trace#$_traceShots');
    }
    if (_framesAfter >= 0) {
      _framesAfter++;
      if (_framesAfter <= (_frameTag == 'down' ? 3 : 1)) shot('$_frameTag+f$_framesAfter');
      if (_framesAfter >= 3) _framesAfter = -1;
    }
    final every = _lastEvery;
    if (_down && every != null && t - every >= everyMs * 1000) {
      _lastEvery = t;
      shot('every+${ms(t) - ms(_downAt!)}ms');
    }
    for (final d in [..._due]) {
      if (d.$1 <= t) {
        _due.remove(d);
        shot(d.$2);
      }
    }
    if (_upAt != null && !_shownAfterUp && !identical(st.shownDoc, _shownDoc)) {
      _shownAfterUp = true;
      event('shown');
      shot('shown');
    }
    if (_upAt != null && !_stillAfterUp && state == 'still') {
      _stillAfterUp = true;
      shot('still');
    }
    _recMarks.value = _recMarks.value.label('$name  ${_downAt == null ? '' : '+${ms(t) - ms(_downAt!)}ms'}  $state');
  }

  Future<void> save() async {
    final dir = Directory('$_work/rec/$name/frames')..createSync(recursive: true);
    final out = <Map<String, Object?>>[];
    for (final (i, s) in _shots.indexed) {
      final base = '${i.toString().padLeft(3, '0')}_${s.label.replaceAll(RegExp(r'[^A-Za-z0-9+#\-]'), '_')}_${ms(s.t)}ms';
      final m = await s.marked, k = await s.clean;
      for (final (shot, suffix) in [(m, ''), (k, '_clean')]) {
        if (shot == null) continue;
        final png = img.encodePng(img.Image.fromBytes(width: shot.w, height: shot.h, bytes: shot.px.buffer, numChannels: 4));
        File('${dir.path}/$base$suffix.png').writeAsBytesSync(png);
      }
      out.add({'file': base, 't': ms(s.t), 'label': s.label, 'state': s.state, 'clean': k != null});
    }
    File('$_work/rec/$name/timeline.json').writeAsStringSync(
      const JsonEncoder.withIndent(' ').convert({'scene': name, 'events': events, 'shots': out}),
    );
  }
}

_Rec? _rec;
bool _recHookInstalled = false;

Future<_Shot?> _recGrab(Rect global, double scale) async {
  final view = WidgetsBinding.instance.renderViews.first;
  final dpr = view.flutterView.devicePixelRatio;
  // ignore: invalid_use_of_protected_member
  final layer = view.layer;
  if (layer is! OffsetLayer) return null;
  final r = Rect.fromLTRB(
    (global.left * dpr).floorToDouble(), (global.top * dpr).floorToDouble(),
    (global.right * dpr).ceilToDouble(), (global.bottom * dpr).ceilToDouble(),
  );
  final image = await layer.toImage(r, pixelRatio: scale);
  final bd = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
  final w = image.width, h = image.height;
  image.dispose();
  return bd == null ? null : (px: bd.buffer.asUint8List(), w: w, h: h);
}

/// Grabs the preview without the pointer marker, from its own layer (the closest repaint boundary
/// above InteractiveViewer, not the root).
///
/// Returns null when the layer is not found.
Future<_Shot?> _recGrabClean(Rect global, double scale) async {
  RenderObject? viewer;
  void visit(Element e) {
    if (viewer != null) return;
    if (e.widget is InteractiveViewer) {
      viewer = e.renderObject;
      return;
    }
    e.visitChildren(visit);
  }

  WidgetsBinding.instance.rootElement?.visitChildren(visit);
  RenderObject? o = viewer;
  RenderRepaintBoundary? boundary;
  while (o != null) {
    if (o is RenderRepaintBoundary) {
      boundary = o;
      break;
    }
    o = o.parent;
  }
  if (boundary == null || boundary.parent == null) return null;
  final dpr = WidgetsBinding.instance.renderViews.first.flutterView.devicePixelRatio;
  final origin = boundary.localToGlobal(Offset.zero);
  final image = await boundary.toImage(pixelRatio: dpr * scale);
  try {
    final k = dpr * scale;
    final x0 = ((global.left - origin.dx) * k).round().clamp(0, image.width);
    final y0 = ((global.top - origin.dy) * k).round().clamp(0, image.height);
    final x1 = ((global.right - origin.dx) * k).round().clamp(0, image.width);
    final y1 = ((global.bottom - origin.dy) * k).round().clamp(0, image.height);
    final bd = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
    if (bd == null || x1 <= x0 || y1 <= y0) return null;
    final src = bd.buffer.asUint8List();
    final w = x1 - x0, h = y1 - y0;
    final px = Uint8List(w * h * 4);
    for (var y = 0; y < h; y++) {
      px.setRange(y * w * 4, (y + 1) * w * 4, src, ((y0 + y) * image.width + x0) * 4);
    }
    return (px: px, w: w, h: h);
  } finally {
    image.dispose();
  }
}

/// State of the pointer marker: the last positions, the time of down / up, and the line in the top
/// right corner.
class _RecMarkState {
  const _RecMarkState({this.trail = const [], this.down = false, this.upAt, this.text = ''});

  final List<Offset> trail;
  final bool down;
  final int? upAt;
  final String text;

  _RecMarkState next(String phase, Offset pos, int t) => switch (phase) {
    'down' => _RecMarkState(trail: [pos], down: true, text: text),
    'up' => _RecMarkState(trail: [...trail, pos], upAt: t, text: text),
    _ => _RecMarkState(trail: [...trail.length > 7 ? trail.sublist(trail.length - 7) : trail, pos], down: down, text: text),
  };

  _RecMarkState label(String s) => _RecMarkState(trail: trail, down: down, upAt: upAt, text: s);
}

final _recMarks = ValueNotifier<_RecMarkState>(const _RecMarkState());

class _RecMarkPainter extends CustomPainter {
  _RecMarkPainter(this.s) : super(repaint: s);

  final ValueNotifier<_RecMarkState> s;

  @override
  void paint(Canvas canvas, Size size) {
    final v = s.value;
    final white = Paint()..color = Colors.white;
    final dark = Paint()
      ..color = Colors.black87
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2;
    if (v.trail.isNotEmpty) {
      final p = v.trail.last;
      if (v.down) {
        for (var i = 1; i < v.trail.length; i++) {
          canvas.drawLine(v.trail[i - 1], v.trail[i], Paint()
            ..color = Colors.white.withValues(alpha: 0.25 + 0.5 * i / v.trail.length)
            ..strokeWidth = 3);
        }
        canvas.drawCircle(p, 9, white);
        canvas.drawCircle(p, 9, dark);
      } else if (v.upAt != null && _now() - v.upAt! < 300000) {
        canvas.drawCircle(p, 9, dark..strokeWidth = 3);
        canvas.drawCircle(p, 9, Paint()
          ..color = Colors.white
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.5);
      }
    }
    if (v.text.isNotEmpty) {
      final tp = TextPainter(
        text: TextSpan(
          text: v.text,
          style: const TextStyle(color: Colors.white, fontSize: 12, backgroundColor: Color(0xAA000000)),
        ),
        textDirection: ui.TextDirection.ltr,
      )..layout();
      // Top right corner of the preview in global coordinates, as this layer fills the window.
      final r = _viewerGlobalRect() ?? Offset.zero & size;
      tp.paint(canvas, Offset(r.right - tp.width - 8, r.top + 8));
    }
  }

  @override
  bool shouldRepaint(_RecMarkPainter old) => false;
}

/// Records one scene, whose input comes from [body]. The caller does the setup.
Future<void> _recScene(String name, Future<void> Function() body, {int everyMs = 250, bool fullWindow = false}) async {
  if (!_recHookInstalled) {
    _recHookInstalled = true;
    SchedulerBinding.instance.addPersistentFrameCallback((_) => _rec?.onFrame(_now()));
  }
  OverlayEntry? entry;
  final ctx = _anyContextUnderNavigator();
  final overlay = ctx == null ? null : Overlay.maybeOf(ctx, rootOverlay: true);
  if (overlay != null) {
    entry = OverlayEntry(
      builder: (_) => IgnorePointer(child: CustomPaint(painter: _RecMarkPainter(_recMarks), size: Size.infinite)),
    );
    overlay.insert(entry);
  }
  _recMarks.value = const _RecMarkState();
  await frames(3);
  if (Platform.isAndroid) {
    // The host writes go after it has started screenrecord; wait at most 30 s.
    final go = File('$_work/rec_go_$name');
    File('$_work/rec_ready_$name').writeAsStringSync('${DateTime.now().millisecondsSinceEpoch}');
    await waitFor(() => go.existsSync(), timeoutMs: 30000);
    await sleep(600);
  }
  final r = _rec = _Rec(name)
    ..everyMs = everyMs
    ..fullWindow = fullWindow;
  r.event('start');
  try {
    await body();
    await sleep(1200);
  } finally {
    r.event('end');
    _rec = null;
    entry?.remove();
    await r.save();
    out({'rec': name, 'shots': r._shots.length, 'events': r.events.length});
  }
}

BuildContext? _anyContextUnderNavigator() {
  BuildContext? found;
  void visit(Element e) {
    if (found != null) return;
    if (e.widget is InteractiveViewer) {
      found = e;
      return;
    }
    e.visitChildren(visit);
  }

  WidgetsBinding.instance.rootElement?.visitChildren(visit);
  return found;
}

/// Pans for [steps] frames by [delta] logical pixels each.
Future<void> _recPan(TransformationController tc, Offset delta, int steps) async {
  for (var i = 0; i < steps; i++) {
    tc.value = Matrix4.translationValues(delta.dx, delta.dy, 0) * tc.value;
    await frames(1);
  }
}

/// Records the requested scenes. The view is already at 1:1, and [recenter] returns to the center
/// at 1:1.
Future<void> runRec(TransformationController tc, Size vp, double oneToOne, Future<void> Function() recenter) async {
  _recPointer = (phase, pos) => _rec?.pointer(phase, pos);
  final docs = c.read(documentProvider.notifier);
  // Time from undo / redo until the effect and the mask hint of that document are on screen. There
  // is no input in the 1.1 s that follow.
  final vpn = c.read(viewportRenderProvider.notifier);
  Future<void> undoRedo(String where) async {
    for (final what in const ['undo', 'undo', 'redo', 'redo']) {
      _rec?.begin(what);
      final t0 = _now();
      what == 'undo' ? docs.undo() : docs.redo();
      final target = c.read(debouncedDocumentProvider);
      int? te, tm;
      void check(ViewportRenderState s, int t) {
        if (te == null && identical(s.shownDoc, target)) te = t;
        if (tm == null && identical(_maskShownDoc(vpn, s), target)) tm = t;
      }

      check(c.read(viewportRenderProvider), _now());
      final sub = c.listen(viewportRenderProvider, (_, s) {
        final t = _now();
        check(s, t);
        // The document of the mask tiles is recorded in the same synchronous code after the
        // notification that swaps them, without another notification. Read once more after that
        // code; the time is still that of the notification.
        scheduleMicrotask(() => check(s, t));
      });
      await frames(1);
      _rec?.end(what);
      await sleep(1100);
      sub.close();
      out({
        'scenario': 'rec_undo_redo', 'where': where, 'what': what,
        'effectOnScreenMs': te == null ? null : _onScreenMs(t0, te!),
        'maskOnScreenMs': tm == null ? null : _onScreenMs(t0, tm!),
        // Timeline of the viewport in the 1.1 s after this step: event@milliseconds.
        'selEvents': () {
          final off = _now() - monotonicNow().inMicroseconds;
          return [
            for (final e in vpn.debugSelEvents)
              if (e.$2.inMicroseconds + off >= t0) '${e.$1}@${((e.$2.inMicroseconds + off - t0) / 1000).round()}',
          ];
        }(),
      });
    }
  }

  for (final name in _recScenes) {
    switch (name) {
      // Drag a gradient handle at 1:1.
      case 'd3':
        await _recScene(name, () async => await s7Gradient('1to1_rec'), everyMs: 100);
      // Pan at 1:1: newly visible areas show the base first and then become sharp.
      case 'd9':
        await recenter();
        await _recScene(name, () async {
          for (final d in const [Offset(-8, 0), Offset(0, -8), Offset(8, 4)]) {
            _rec?.begin('pan');
            await _recPan(tc, d, 60);
            _rec?.end('pan');
            await sleep(1300);
          }
        }, everyMs: 100);
      // The hint follows the pen while painting; after several quick strokes and a pause of 0.5 s
      // the mask hint becomes sharp.
      case 'd10':
        await recenter();
        await _recScene(name, () async => await s7Multi(S7Tool.local, count: 6, suffix: '_rec'));
      // Undo / redo changes hint and picture at the same time, at 1:1 and then in fit view.
      case 'd12':
        await recenter();
        await _recScene(name, () async {
          await s7Multi(S7Tool.local, count: 2, suffix: '_rec12');
          // The brush tool was put away after the quick strokes. Take it up again for undo / redo,
          // because the mask hint shows only on the page of local adjustments.
          final arm = await _armTool(S7Tool.local, localIndex: 1);
          await sleep(1500);
          await undoRedo('1to1');
          tc.value = Matrix4.identity();
          await sleep(1500);
          await undoRedo('fit');
          if (arm != null) _disarmTool(arm.toolBefore);
        }, everyMs: 100);
        await recenter();
      // Paint right after selecting, with the down event 4 frames later.
      case 'd13':
        await recenter();
        await _recScene(name, () async => await s7Stroke(S7Tool.local, seconds: 2, span: 0.7, suffix: '_rec'));
      // Cursor, retouch trace and source point: one stroke each with the local brush, clone and
      // spot heal. `"s7Geom"` sets the geometry; perspective shows the shape of the brush tip.
      case 'cur':
        await recenter();
        await _recScene(name, () async {
          await s7Stroke(S7Tool.local, seconds: 1, span: 0.4, suffix: '_rec');
          await sleep(800);
          await s7Stroke(S7Tool.clone, seconds: 1, span: 0.4, suffix: '_rec');
          await sleep(800);
          await s7Stroke(S7Tool.spotHeal, seconds: 0.6, span: 0.2, suffix: '_rec');
        });
      // First use of a pen, with default preferences (off, not told yet): the pen hovers over the
      // picture and a toast appears; then open the settings page to see the switch.
      case 'e1':
        await _recScene(name, () async {
          final r = _viewerGlobalRect()!;
          _rec?.shot('pre-pen');
          _rec?.event('pen hover');
          await _recPenHover(r.center + const Offset(-80, -20), r.center + const Offset(40, 10), ms: 900);
          for (final (wait, label) in const [(300, 'pen+300ms'), (700, 'pen+1000ms'), (1500, 'pen+2500ms')]) {
            await sleep(wait);
            _rec?.shot(label);
          }
          final ctx = _anyContextUnderNavigator();
          if (ctx == null || !ctx.mounted) return;
          _rec?.event('open settings');
          unawaited(Navigator.of(ctx).push(MaterialPageRoute<void>(builder: (_) => const SettingsScreen())));
          await sleep(900);
          await _recReveal(const ValueKey('settingsStylusMode'));
          await sleep(700);
          _rec?.shot('settings');
          await sleep(2000);
          if (ctx.mounted) Navigator.of(ctx).pop();
          await sleep(800);
        }, fullWindow: true);
      // After the first use of a pen the brush panel shows the pressure options, and the toast
      // mentions them (default preferences: not told yet, no pen recorded). Then turn on both
      // switches to see the sensitivity and the two minimum values.
      case 'f1':
        final arm = await _armTool(S7Tool.local);
        if (arm == null) break;
        await sleep(1200);
        await _recScene(name, () async {
          _rec?.shot('pre-pen');
          final r = _viewerGlobalRect()!;
          _rec?.event('pen hover');
          await _recPenHover(r.center + const Offset(-80, -20), r.center + const Offset(40, 10), ms: 900);
          await sleep(500);
          await _recReveal(const ValueKey('pressureControls'));
          await sleep(500);
          _rec?.shot('pen+1000ms');
          for (final key in const ['pressureSize', 'pressureFlow']) {
            _rec?.event('tap $key');
            await _recTapKey(ValueKey(key));
            await sleep(700);
            await _recReveal(const ValueKey('pressureControls'));
            await sleep(300);
            _rec?.shot(key);
          }
          await sleep(2500);
        }, fullWindow: true);
        _disarmTool(arm.toolBefore);
      // Pen mode on (`"s7Stylus": true`), local brush, 1:1: panning with one finger, zooming with
      // two and resetting with a double tap make no strokes; the pen paints on contact.
      case 'e2':
        await recenter();
        final arm = await _armTool(S7Tool.local);
        if (arm == null) break;
        await sleep(1200);
        await _recScene(name, () async {
          final r = arm.area;
          _rec?.event('finger pan');
          await _recTouchDrag(r.center, const Offset(-140, -60), steps: 40);
          await sleep(1200);
          // Pinch in to zoom out. 1:1 can already be the maximum zoom on some screens, where
          // spreading would show nothing.
          _rec?.event('pinch');
          await _recPinch(r.center, -140, start: 200);
          await sleep(1200);
          _rec?.event('double tap');
          await _recDoubleTap(r.center);
          await sleep(1500);
          _rec?.event('pen stroke');
          final c0 = r.center;
          await _synthStroke((i) => c0 + Offset(-120 + 8.0 * i, 20 * math.sin(i / 5)), 30, pointer: 95);
          await sleep(1500);
        }, everyMs: 200);
        _disarmTool(arm.toolBefore);
      // Palm first (pen mode, local brush, 1:1): a finger drags the picture, the pen hovers and the
      // picture moves back; the pen paints while the palm is still down; 0.3 s after the palm is up
      // and the last pen event, a finger can pan again.
      case 'e3':
        await recenter();
        final arm = await _armTool(S7Tool.local);
        if (arm == null) break;
        await sleep(1200);
        await _recScene(name, () async {
          final r = arm.area;
          final palm = ++_recTouchId;
          var at = r.bottomRight - const Offset(60, 60);
          _rec?.event('palm down');
          _recSend(PointerDownEvent(pointer: palm, device: palm, kind: PointerDeviceKind.touch, position: at, timeStamp: _ts()));
          _rec?.pointer('down', at);
          Future<void> palmMoves(int n) async {
            for (var i = 0; i < n; i++) {
              await sleep(8);
              const d = Offset(-3, -2);
              at += d;
              _recSend(PointerMoveEvent(
                  pointer: palm, device: palm, kind: PointerDeviceKind.touch, position: at, delta: d, timeStamp: _ts()));
              _rec?.pointer('move', at);
            }
          }

          await palmMoves(40);
          await sleep(700);
          _rec?.event('pen hover');
          await _recPenHover(r.center - const Offset(80, 30), r.center - const Offset(40, 20), ms: 500);
          await sleep(800);
          _rec?.event('pen stroke, palm still down');
          final c0 = r.center;
          await _synthStroke((i) => c0 + Offset(-100 + 7.0 * i, 15 * math.sin(i / 4)), 28, pointer: 96);
          await sleep(400);
          _rec?.event('palm moves again');
          await palmMoves(20);
          await sleep(400);
          _rec?.event('palm up');
          _recSend(PointerUpEvent(pointer: palm, device: palm, kind: PointerDeviceKind.touch, position: at, timeStamp: _ts()));
          _rec?.pointer('up', at);
          await sleep(900);
          _rec?.event('finger pan');
          await _recTouchDrag(r.center, const Offset(-120, -40), steps: 30);
          await sleep(1500);
        }, everyMs: 150);
        _disarmTool(arm.toolBefore);
      // Leave the app in the middle of a stroke (phone only; an injector on the host holds the
      // stroke, presses Home or pulls down the notification shade, and returns). The stroke keeps
      // the points it has, and the same pointer does not continue it afterwards. This scene only
      // records real pointers, the lifecycle and committed strokes.
      case 'e4' || 'e5':
        if (!Platform.isAndroid) break;
        await recenter();
        final arm = await _armTool(S7Tool.local);
        if (arm == null) break;
        final local = arm.local!;
        final before = _localStrokes(c.read(documentProvider).doc, local);
        await sleep(1200);
        final watch = _RecSysWatch();
        await _recScene(name, () async {
          final r = arm.area;
          final dpr = WidgetsBinding.instance.renderViews.first.flutterView.devicePixelRatio;
          final at = Offset(r.left + r.width * 0.25, r.center.dy);
          watch.start();
          File('$_work/rec_at_$name').writeAsStringSync('${(at.dx * dpr).round()} ${(at.dy * dpr).round()}');
          await waitFor(() => File('$_work/rec_done_$name').existsSync(), timeoutMs: 60000);
          await sleep(1000);
          watch.stop();
        });
        final strokes = [
          for (final b in c.read(documentProvider).doc?.localById(local)?.components.whereType<BrushComponent>() ??
              const <BrushComponent>[])
            ...b.strokes,
        ];
        out({
          'rec': name,
          'strokesBefore': before,
          'strokesAfter': strokes.length,
          'lastStrokePoints': strokes.isEmpty ? null : strokes.last.points.length,
        });
        _disarmTool(arm.toolBefore);
    }
    await sleep(1500);
  }
  _recPointer = null;
}

// ---- Synthetic input: touch and pen hover ([_synthStroke] sends the strokes of the brush scenes, with the kind set by `"s7Stylus"`) ----

int _recTouchId = 300;

Duration _ts() => Duration(microseconds: _now());

void _recSend(PointerEvent e) => GestureBinding.instance.handlePointerEvent(e);

/// Hovers the pen from [from] to [to] in [ms] milliseconds at 60 Hz.
///
/// Sends no exit event, because the system sends none when the pen leaves its range.
Future<void> _recPenHover(Offset from, Offset to, {int ms = 600}) async {
  final id = ++_recTouchId;
  _recSend(PointerAddedEvent(pointer: id, device: id, kind: PointerDeviceKind.stylus, position: from, timeStamp: _ts()));
  final n = math.max(1, ms ~/ 16);
  for (var i = 0; i <= n; i++) {
    final pos = Offset.lerp(from, to, i / n)!;
    _recSend(PointerHoverEvent(pointer: id, device: id, kind: PointerDeviceKind.stylus, position: pos, timeStamp: _ts()));
    _rec?.pointer('move', pos);
    await sleep(16);
  }
}

/// Drags one finger from [from] by [delta] in [steps] steps at 120 Hz and lifts it.
Future<void> _recTouchDrag(Offset from, Offset delta, {int steps = 30}) async {
  final id = ++_recTouchId;
  _recSend(PointerDownEvent(pointer: id, device: id, kind: PointerDeviceKind.touch, position: from, timeStamp: _ts()));
  _rec?.pointer('down', from);
  var prev = from;
  for (var i = 1; i <= steps; i++) {
    await sleep(8);
    final pos = from + delta * (i / steps);
    _recSend(PointerMoveEvent(
        pointer: id, device: id, kind: PointerDeviceKind.touch, position: pos, delta: pos - prev, timeStamp: _ts()));
    _rec?.pointer('move', pos);
    prev = pos;
  }
  _recSend(PointerUpEvent(pointer: id, device: id, kind: PointerDeviceKind.touch, position: prev, timeStamp: _ts()));
  _rec?.pointer('up', prev);
}

/// Puts two fingers [start] apart around [center], spreads them by [spread] logical pixels
/// (negative pinches in) and lifts them.
Future<void> _recPinch(Offset center, double spread, {double start = 80, int steps = 40}) async {
  final a = ++_recTouchId, b = ++_recTouchId;
  var pa = center - Offset(start / 2, 0), pb = center + Offset(start / 2, 0);
  _recSend(PointerDownEvent(pointer: a, device: a, kind: PointerDeviceKind.touch, position: pa, timeStamp: _ts()));
  _recSend(PointerDownEvent(pointer: b, device: b, kind: PointerDeviceKind.touch, position: pb, timeStamp: _ts()));
  _rec?.pointer('down', pa);
  final d = Offset(spread / 2 / steps, 0);
  for (var i = 0; i < steps; i++) {
    await sleep(8);
    pa -= d;
    pb += d;
    _recSend(PointerMoveEvent(pointer: a, device: a, kind: PointerDeviceKind.touch, position: pa, delta: -d, timeStamp: _ts()));
    _recSend(PointerMoveEvent(pointer: b, device: b, kind: PointerDeviceKind.touch, position: pb, delta: d, timeStamp: _ts()));
    _rec?.pointer('move', pa);
  }
  _recSend(PointerUpEvent(pointer: a, device: a, kind: PointerDeviceKind.touch, position: pa, timeStamp: _ts()));
  _recSend(PointerUpEvent(pointer: b, device: b, kind: PointerDeviceKind.touch, position: pb, timeStamp: _ts()));
  _rec?.pointer('up', pa);
}

/// Double-taps with one finger at [at], 80 ms apart.
Future<void> _recDoubleTap(Offset at) async {
  for (var k = 0; k < 2; k++) {
    final id = ++_recTouchId;
    final pos = at + Offset(2.0 * k, 0);
    _recSend(PointerDownEvent(pointer: id, device: id, kind: PointerDeviceKind.touch, position: pos, timeStamp: _ts()));
    _rec?.pointer('down', pos);
    await sleep(40);
    _recSend(PointerUpEvent(pointer: id, device: id, kind: PointerDeviceKind.touch, position: pos, timeStamp: _ts()));
    _rec?.pointer('up', pos);
    if (k == 0) await sleep(80);
  }
}

/// Taps the center of the widget with [key], or does nothing when there is none.
Future<void> _recTapKey(Key key) async {
  RenderBox? box;
  void visit(Element e) {
    if (box != null) return;
    if (e.widget.key == key && e.renderObject is RenderBox) {
      box = e.renderObject as RenderBox;
      return;
    }
    e.visitChildren(visit);
  }

  WidgetsBinding.instance.rootElement?.visitChildren(visit);
  final b = box;
  if (b == null || !b.attached || !b.hasSize) return;
  final at = b.localToGlobal(b.size.center(Offset.zero));
  final id = ++_recTouchId;
  _recSend(PointerDownEvent(pointer: id, device: id, kind: PointerDeviceKind.touch, position: at, timeStamp: _ts()));
  _rec?.pointer('down', at);
  await sleep(60);
  _recSend(PointerUpEvent(pointer: id, device: id, kind: PointerDeviceKind.touch, position: at, timeStamp: _ts()));
  _rec?.pointer('up', at);
}

/// Scrolls the widget with [key] into view, such as a row of the settings page.
Future<void> _recReveal(Key key) async {
  BuildContext? found;
  void visit(Element e) {
    if (found != null) return;
    if (e.widget.key == key) {
      found = e;
      return;
    }
    e.visitChildren(visit);
  }

  WidgetsBinding.instance.rootElement?.visitChildren(visit);
  final ctx = found;
  if (ctx != null && ctx.mounted) await Scrollable.ensureVisible(ctx, alignment: 0.5);
}

/// Watches real pointers injected by the host and the lifecycle while recording, for the marker and
/// the timeline.
class _RecSysWatch with WidgetsBindingObserver {
  void start() {
    GestureBinding.instance.pointerRouter.addGlobalRoute(_route);
    WidgetsBinding.instance.addObserver(this);
  }

  void stop() {
    GestureBinding.instance.pointerRouter.removeGlobalRoute(_route);
    WidgetsBinding.instance.removeObserver(this);
  }

  void _route(PointerEvent e) {
    if (e.kind != PointerDeviceKind.touch && e.kind != PointerDeviceKind.stylus) return;
    switch (e) {
      case PointerDownEvent():
        _rec?.pointer('down', e.position);
        _rec?.event('pointer down ${e.pointer}');
      case PointerMoveEvent():
        _rec?.pointer('move', e.position);
      case PointerUpEvent():
        _rec?.pointer('up', e.position);
        _rec?.event('pointer up ${e.pointer}');
      case PointerCancelEvent():
        _rec?.event('pointer cancel ${e.pointer}');
      default:
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) => _rec?.event('lifecycle ${state.name}');
}
